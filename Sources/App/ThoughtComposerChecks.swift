import Core
import EmbedKit
import Foundation
import OverlayKit

private func checkThoughtRequestSize() throws {
    let thought = String(repeating: "\u{1}", count: 700_000)
    let input = SemanticIndexer.PendingEmbedding(key: "note#id", body: thought + "\n\nexcerpt", title: thought)
    let count = SemanticIndexer.embedBatchSize
    let empty = EmbedRequest(operation: "embedDocuments", texts: Array(repeating: "", count: count), title: "")
    let encoder = JSONEncoder()
    let envelope = try encoder.encode(empty).count + 1
    // Measure one escaped field and reuse its size to avoid allocating a 64 MiB fixture.
    let fieldBytes = try encoder.encode(input.body).count - 2
    let prefix = String(input.body.dropLast())
    let edge = SemanticIndexer.PendingEmbedding(key: "image#id#ocr", body: prefix + "🙂more", title: "Title")
    guard !input.body.isEmpty, thought.hasPrefix(input.body), input.title == input.body,
          envelope + (count + 1) * fieldBytes <= EmbedProtocol.maxMessageBytes,
          input.fingerprint == EmbeddingFingerprint.document(input.body, title: input.title),
          edge.body == prefix else { throw SelfTestFailure("Oversized thought exceeded the document request budget or split a scalar") }
}

/// Run without starting observation so a watcher event cannot mask a missing schedule.
func checkThoughtEmbeddingWithoutWatcher(models: URL) async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("thought-model-\(UUID())")
    defer { try? FileManager.default.removeItem(at: root) }
    let state = root.appendingPathComponent("State")
    let pipeline = try await CapturePipeline.open(vaultRoot: root.appendingPathComponent("Vault"),
                                                  stateDirectory: state, calendar: .current, modelsDirectory: models)
    let body = "Notes from the team meeting"
    let thought = "Token buckets allow bursts"
    // A normal commit schedules its own index work, which could mask a missing thought refresh.
    let capture = Capture(id: UUID(), createdAt: Date(), content: .text(body), source: CaptureSource())
    let writer = NoteWriter(vault: pipeline.vault, calendar: pipeline.calendar)
    try await writer.append(capture, to: pipeline.vault.inboxURL, title: Vault.inboxTitle)
    try await pipeline.setThought(thought, forCapture: capture.id, inNoteAt: pipeline.vault.inboxURL)
    await pipeline.semantic.waitForScheduledWorkForChecks()
    let hits = await pipeline.semantic.search("throttling API traffic", timeout: .seconds(5))
    await pipeline.semantic.stop()
    let vectors = try VectorStore(url: state.appendingPathComponent("vectors.sqlite"))
    guard let hit = hits.text.first, hit.captureID == capture.id, hit.body == body, hit.snippet == thought,
          try vectors.fingerprints()[hit.embeddingKey] == EmbeddingFingerprint.document(thought + "\n\n" + body, title: hit.title)
    else { throw SelfTestFailure("A saved thought did not reach semantic search with the watcher stopped") }
}

@MainActor
func checkThoughtComposer() async throws {
    try checkThoughtRequestSize()
    try await checkThoughtReadScope()
    try await checkThoughtRenameDestination()
    try await checkThoughtSaveDuringQuit()
    // Copies can contain the same capture ID; each review keeps its own draft and destination.
    let copiedID = UUID()
    let copyA = ThoughtComposer.Identity(captureID: copiedID, sessionPath: "A.md")
    let copyB = ThoughtComposer.Identity(captureID: copiedID, sessionPath: "B.md")
    let copyURLA = URL(fileURLWithPath: "/vault/A.md")
    let copyURLB = URL(fileURLWithPath: "/vault/B.md")
    var copyWrites: [(String, URL)] = []
    var releaseCopy: CheckedContinuation<Void, Never>?
    var copyStarted: CheckedContinuation<Void, Never>?
    let copies = ThoughtComposer { text, _, url in
        copyWrites.append((text, url))
        if url == copyURLA {
            await withCheckedContinuation { continuation in
                releaseCopy = continuation
                copyStarted?.resume()
                copyStarted = nil
            }
        }
    }
    _ = copies.begin(copyA, savedThought: "saved A", destination: { copyURLA })
    var savingCopy: Task<ThoughtComposer.SaveOutcome, Never>?
    await withCheckedContinuation { started in
        copyStarted = started
        savingCopy = Task { @MainActor in await copies.save(copyA, text: "submitted A") }
    }
    guard copies.begin(copyB, savedThought: "saved B", destination: { copyURLB }) == "saved B" else {
        throw SelfTestFailure("Copied capture inherited another file's thought")
    }
    copies.close(copyB, text: "submitted A")
    releaseCopy?.resume()
    guard await savingCopy?.value == .saved,
          copies.begin(copyB, savedThought: "saved B", destination: { copyURLB }) == "submitted A",
          copyWrites.count == 1, copyWrites[0].0 == "submitted A", copyWrites[0].1 == copyURLA else {
        throw SelfTestFailure("A copied capture save changed another file's draft or destination")
    }
    guard await copies.save(copyB, text: "submitted A") == .saved,
          copyWrites.count == 2, copyWrites[1].1 == copyURLB else {
        throw SelfTestFailure("Copied capture saved to the wrong file")
    }
    let a = UUID(), b = UUID()
    let noteA = URL(fileURLWithPath: "/vault/A.md"), noteB = URL(fileURLWithPath: "/vault/B.md")
    var writes: [(String, UUID, URL)] = []
    var failure: Error?
    let composer = ThoughtComposer { text, id, note in
        if let failure { throw failure }
        writes.append((text, id, note))
    }

    let deleted = UUID()
    _ = composer.begin(deleted, savedThought: "saved", destination: { noteA })
    guard await composer.save(deleted, text: "saved") == .saved,
          composer.begin(deleted, savedThought: nil, destination: { noteA }) == "saved",
          composer.begin(deleted, savedThought: nil, savedStateLoaded: true, destination: { noteA }) == "" else {
        throw SelfTestFailure("Confirmed disk absence restored a deleted thought from cache")
    }
    composer.close(deleted, text: "draft")
    guard composer.begin(deleted, savedThought: nil, savedStateLoaded: true, destination: { noteA }) == "draft" else {
        throw SelfTestFailure("Confirmed disk absence discarded an unsaved draft")
    }
    writes.removeAll()

    // Escape keeps a draft; reopening prefers it over the saved thought.
    guard composer.begin(a, savedThought: "saved", destination: { noteA }) == "saved" else {
        throw SelfTestFailure("Thought editor did not start from the saved thought")
    }
    composer.close(a, text: "draft")
    guard composer.begin(a, savedThought: "saved elsewhere", destination: { noteA }) == "draft" else {
        throw SelfTestFailure("Thought draft was not restored on reopen")
    }
    composer.close(a, text: "saved elsewhere")
    guard composer.drafts[a] == nil else { throw SelfTestFailure("Unchanged thought left a draft") }

    // A save stays bound to its own capture after another capture opens.
    _ = composer.begin(a, savedThought: nil, destination: { noteA })
    _ = composer.begin(b, savedThought: nil, destination: { noteB })
    composer.close(a, text: "for A")
    failure = CocoaError(.fileWriteNoPermission)
    guard await composer.save(a, text: "for A") == .failed(ThoughtComposer.saveFailedMessage),
          composer.drafts[a] == "for A", writes.isEmpty else {
        throw SelfTestFailure("Failed thought save did not keep the draft")
    }
    failure = ThoughtWriteError.captureNotFound
    guard await composer.save(a, text: "for A") == .failed(ThoughtComposer.captureMissingMessage) else {
        throw SelfTestFailure("Missing capture reported the wrong message")
    }
    failure = nil
    guard await composer.save(a, text: "for A") == .saved, composer.drafts[a] == nil,
          writes.count == 1, writes[0].0 == "for A", writes[0].1 == a, writes[0].2 == noteA else {
        throw SelfTestFailure("Thought save did not write to its own capture and clear the draft")
    }

    // Reopening the same capture after closing unsaved text offers that text again.
    let c = UUID()
    _ = composer.begin(c, savedThought: "s", destination: { noteA })
    composer.close(c, text: "abc")
    guard composer.begin(c, savedThought: "s", destination: { noteA }) == "abc" else {
        throw SelfTestFailure("Reopened capture lost its unsaved thought")
    }

    // The index answers first; the known note is only consulted when the index has none.
    var knownCalls = 0
    let indexedNote = try await ThoughtComposer.resolveNote(indexed: { noteB }, known: { knownCalls += 1; return noteA })
    guard indexedNote == noteB, knownCalls == 0 else {
        throw SelfTestFailure("Indexed note did not win over the known note")
    }
    let knownNote = try await ThoughtComposer.resolveNote(indexed: { nil }, known: { noteA })
    guard knownNote == noteA else { throw SelfTestFailure("Unindexed capture did not use the known note") }
    let commitError = CocoaError(.fileWriteNoPermission)
    var rethrown: Error?
    do { _ = try await ThoughtComposer.resolveNote(indexed: { nil }, known: { throw commitError }) } catch { rethrown = error }
    guard (rethrown as? CocoaError)?.code == CocoaError.Code.fileWriteNoPermission else {
        throw SelfTestFailure("Commit failure was not rethrown for an unindexed capture")
    }

    // Typing and closing while a save is in flight must not lose or overwrite the newer draft.
    let d = UUID()
    var writeEntered = false
    var resumeWrite: CheckedContinuation<Void, Never>?
    let asyncComposer = ThoughtComposer { _, _, _ in
        writeEntered = true
        await withCheckedContinuation { resumeWrite = $0 }
        if let failure { throw failure }
    }
    failure = nil
    _ = asyncComposer.begin(d, savedThought: nil, destination: { noteA })
    let firstSave = Task { @MainActor in await asyncComposer.save(d, text: "A") }
    try await waitUntil("the first thought write to start") { writeEntered }
    asyncComposer.close(d, text: "AB")
    resumeWrite?.resume()
    resumeWrite = nil
    guard await firstSave.value == .saved,
          asyncComposer.drafts[d] == "AB",
          asyncComposer.begin(d, savedThought: nil, destination: { noteA }) == "AB" else {
        throw SelfTestFailure("Successful thought save wiped a newer draft written while saving")
    }

    writeEntered = false
    failure = CocoaError(.fileWriteNoPermission)
    let secondSave = Task { @MainActor in await asyncComposer.save(d, text: "AB") }
    try await waitUntil("the second thought write to start") { writeEntered }
    asyncComposer.close(d, text: "ABC")
    resumeWrite?.resume()
    resumeWrite = nil
    guard await secondSave.value == .failed(ThoughtComposer.saveFailedMessage),
          asyncComposer.drafts[d] == "ABC",
          asyncComposer.begin(d, savedThought: nil, destination: { noteA }) == "ABC" else {
        throw SelfTestFailure("Failed thought save overwrote a newer draft written while saving")
    }

    let e = UUID()
    _ = asyncComposer.begin(e, savedThought: nil, destination: { noteA })
    asyncComposer.close(e, text: "old")
    failure = nil
    writeEntered = false
    let replaceSave = Task { @MainActor in await asyncComposer.save(e, text: "new") }
    try await waitUntil("the replacement thought write to start") { writeEntered }
    resumeWrite?.resume()
    resumeWrite = nil
    guard await replaceSave.value == .saved, asyncComposer.drafts[e] == nil else {
        throw SelfTestFailure("Saving edited text without closing left the old draft behind")
    }

    writeEntered = false
    failure = CocoaError(.fileWriteNoPermission)
    let revertSave = Task { @MainActor in await asyncComposer.save(e, text: "newer") }
    try await waitUntil("the reverting thought write to start") { writeEntered }
    asyncComposer.close(e, text: "new")
    resumeWrite?.resume()
    resumeWrite = nil
    guard await revertSave.value == .failed(ThoughtComposer.saveFailedMessage),
          asyncComposer.drafts[e] == nil,
          asyncComposer.begin(e, savedThought: nil, destination: { noteA }) == "new" else {
        throw SelfTestFailure("Failed thought save resurrected a draft that was reverted before failure")
    }

    for saved in ["original", ""] {
        let capture = UUID()
        _ = asyncComposer.begin(capture, savedThought: saved.isEmpty ? nil : saved, destination: { noteA })
        failure = nil
        writeEntered = false
        let save = Task { @MainActor in await asyncComposer.save(capture, text: "submitted") }
        try await waitUntil("the reverted thought write to start") { writeEntered }
        asyncComposer.close(capture, text: saved)
        resumeWrite?.resume()
        resumeWrite = nil
        guard await save.value == .saved,
              asyncComposer.begin(capture, savedThought: "submitted", savedStateLoaded: true, destination: { noteA }) == saved else {
            throw SelfTestFailure("Successful thought save lost a draft reverted to the previously saved value")
        }
    }

    // Failed save after the editor closed surfaces a warning toast instead of dropping the error.
    let toastRoot = FileManager.default.temporaryDirectory.appendingPathComponent("thought-toast-\(UUID())")
    defer { try? FileManager.default.removeItem(at: toastRoot) }
    let toastPipeline = try await CapturePipeline.open(vaultRoot: toastRoot.appendingPathComponent("Vault"),
                                                       stateDirectory: toastRoot.appendingPathComponent("State"),
                                                       calendar: .current)
    var toasts: [Toast] = []
    let controller = AppController(pipeline: toastPipeline, presentsUI: false, onToast: { toasts.append($0) })
    await controller.saveThought(UUID(), text: "unsaved thought", editorInstance: 0).value
    guard toasts.last?.style == .warning,
          toasts.last?.title == ThoughtComposer.captureMissingMessage else {
        throw SelfTestFailure("Failed thought save after closing editor did not show a warning toast")
    }
}

@MainActor
private func checkThoughtSaveDuringQuit() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("thought-quit-\(UUID())")
    defer { try? FileManager.default.removeItem(at: root) }
    let pipeline = try await CapturePipeline.open(vaultRoot: root.appendingPathComponent("Vault"), stateDirectory: root.appendingPathComponent("State"), calendar: .current)
    let controller = AppController(pipeline: pipeline, presentsUI: false)
    let pending = PendingCapture(trigger: .selection, content: .text("captured"), source: CaptureSource(appName: "Check"), subtitle: "captured")
    let prepared = try await pipeline.prepare(pending, intent: CaptureIntent(.title("Thought quit")))
    let saved = try await pipeline.commit(prepared)
    var release: CheckedContinuation<Void, Never>?
    defer { release?.resume() }
    var signalStarted: CheckedContinuation<Void, Never>?
    _ = controller.thoughtComposerForChecks.begin(pending.id, savedThought: nil) {
        await withCheckedContinuation {
            release = $0
            signalStarted?.resume()
            signalStarted = nil
        }
        return saved.destination.url
    }
    var save: Task<Void, Never>?
    await withCheckedContinuation { started in
        signalStarted = started
        save = controller.saveThought(pending.id, text: "submitted thought", editorInstance: 0)
    }
    controller.onThoughtDrainForChecks = {
        release?.resume()
        release = nil
    }
    let quit = controller.beginTermination()
    _ = await quit.value
    let contents = try String(contentsOf: saved.destination.url, encoding: .utf8)
    release?.resume()
    release = nil
    await save?.value
    guard contents.contains("submitted thought") else { throw SelfTestFailure("Shutdown did not wait for a submitted thought save") }
}

@MainActor
private func checkThoughtReadScope() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("thought-scope-\(UUID())")
    defer { try? FileManager.default.removeItem(at: root) }
    let pipeline = try await CapturePipeline.open(vaultRoot: root.appendingPathComponent("Vault"), stateDirectory: root.appendingPathComponent("State"), calendar: .current)
    let outside = root.appendingPathComponent("outside.md")
    try Data("private".utf8).write(to: outside)
    let link = pipeline.vault.root.appendingPathComponent("Swapped.md")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside)
    var rejected = false
    do { _ = try await pipeline.savedThought(forCapture: UUID(), inNoteAt: link) } catch { rejected = true }
    guard rejected else { throw SelfTestFailure("Thought read followed a link outside the vault") }
}

@MainActor
private func checkThoughtRenameDestination() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("thought-rename-\(UUID())")
    defer { try? FileManager.default.removeItem(at: root) }
    let state = root.appendingPathComponent("State")
    let pipeline = try await CapturePipeline.open(vaultRoot: root.appendingPathComponent("Vault"), stateDirectory: state, calendar: .current)
    let session = try await pipeline.startSession(name: "Standup")
    let oldURL = pipeline.vault.root.appendingPathComponent(session.notePath)
    let capture = Capture(id: UUID(), createdAt: Date(), content: .text("capture"), source: CaptureSource(appName: "Check"))
    let prepared = PreparedCapture(capture: capture, destination: Destination(url: oldURL, title: session.name, kind: .session), noteMarkerIsIdentity: true)
    _ = try await pipeline.commit(CaptureJob(prepared: prepared, png: nil, ocr: nil, noteDraft: nil))
    let stateFile = state.appendingPathComponent("session.json")
    try FileManager.default.removeItem(at: stateFile)
    try FileManager.default.createDirectory(at: stateFile, withIntermediateDirectories: false)
    let candidate = SessionCandidate(name: session.name, notePath: session.notePath, modifiedAt: .distantPast)
    let outcome = try await pipeline.renameSession(candidate, to: "Moved", followingCaptures: [])
    guard outcome.identityUpdatePending else { throw SelfTestFailure("Expected pending thought rename recovery") }
    let moved = pipeline.vault.root.appendingPathComponent(outcome.session.notePath)
    let before = try Data(contentsOf: moved)
    var rejected = false
    do { try await pipeline.setThought("blocked", forCapture: capture.id, inNoteAt: moved) } catch { rejected = true }
    guard rejected, try Data(contentsOf: moved) == before else { throw SelfTestFailure("Thought save bypassed pending rename recovery") }
    try FileManager.default.removeItem(at: stateFile)
    try await pipeline.setThought("recovered", forCapture: capture.id, inNoteAt: oldURL)
    guard try await pipeline.savedThought(forCapture: capture.id, inNoteAt: moved) == "recovered" else {
        throw SelfTestFailure("Thought save did not resolve recovered rename destination")
    }
}
