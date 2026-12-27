import CaptureKit
import Core
import Foundation

/// Drives CaptureCommitQueue directly, without AppController or any UI.
@MainActor
func checkCaptureCommitQueue() async throws {
    try await checkStagedCapturesCommitInOrder()
    try await checkUnannouncedCommitIsRecorded()
    try await checkFailedChoiceHoldsCapture()
    try await checkClearedBrowseDestinationOnRetry()
    try await checkCleanupRetryKeepsWrittenNote()
    try await checkCleanupRetryAfterFolderChange()
    try await checkFreshNoteAfterFailedCleanup()
    try await checkQuitCleanupLeavesFreshDraft()
    try await checkRetypedSubheadingSavesOnce()
    try await checkQuitDrainSavesHeldCapture()
}

@MainActor
private func checkClearedBrowseDestinationOnRetry() async throws {
    try await withQueue("queue-browse-retry") { queue, _, pipeline, root in
        let picked = Destination(url: pipeline.vault.root.appendingPathComponent("Picked.md"), title: "Picked", kind: .note)
        let original = Data("# Picked\n".utf8)
        try original.write(to: picked.url)
        let link = root.appendingPathComponent("second-link.md")
        try FileManager.default.linkItem(at: picked.url, to: link)
        let draft = "# Automatic\n\nretrydestinationneedle"
        try pipeline.drafts.store(draft)
        try await expectRejection(POSIXError.self, "Queue: unsafe Browse destination accepted", matching: { $0.code == .EPERM }) {
            _ = try await queue.addNote(draft, destination: picked, pinOnSave: false, newNote: false,
                                        outsideSession: false, folder: nil) { _, _, _, _ in }
        }
        guard let record = try await pipeline.selfCheck.journal.recordURLs().first else {
            throw SelfTestFailure("Queue: expected a failed Browse save in the journal")
        }
        try await expectRejection(POSIXError.self, "Queue: retry ignored the blocked Browse choice", matching: { $0.code == .EPERM }) {
            _ = try await queue.addNote(draft, destination: picked, pinOnSave: false, newNote: false,
                                        outsideSession: false, folder: nil) { _, _, _, _ in }
        }
        guard try await pipeline.selfCheck.journal.recordURLs() == [record] else {
            throw SelfTestFailure("Queue: retrying the same Browse destination changed identity")
        }
        try FileManager.default.removeItem(at: link)
        let saved = try await queue.addNote(draft, destination: nil, pinOnSave: false, newNote: false,
                                            outsideSession: false, folder: nil) { _, _, _, _ in }
        queue.beginQuit()
        await queue.drainForQuit()
        guard saved?.destination.url.lastPathComponent == "Automatic.md",
              try Data(contentsOf: picked.url) == original,
              try await pipeline.index.search("retrydestinationneedle").map(\.notePath) == ["Automatic.md"],
              try await pipeline.selfCheck.journal.recordURLs().isEmpty else {
            throw SelfTestFailure("Queue: clearing Browse still retried the old destination")
        }
    }
}

@MainActor
private func failDraftCleanup(_ queue: CaptureCommitQueue, pipeline: CapturePipeline) async throws
    -> (Destination, String, Data, URL, UUID) {
    let picked = Destination(url: pipeline.vault.root.appendingPathComponent("Picked.md"), title: "Picked", kind: .note)
    let draft = "# Automatic\n\ncleanupneedle"
    // The writer can append, but completing the save cannot read the draft.
    try FileManager.default.createDirectory(at: pipeline.drafts.url, withIntermediateDirectories: true)
    try await expectRejection(CocoaError.self, "Queue: draft cleanup unexpectedly succeeded") {
        _ = try await queue.addNote(draft, destination: picked, pinOnSave: false, newNote: false,
                                    outsideSession: false, folder: nil) { _, _, _, _ in }
    }
    let original = try Data(contentsOf: picked.url)
    guard let record = try await pipeline.selfCheck.journal.recordURLs().first,
          let job = try? await pipeline.selfCheck.journal.load(record: record) else {
        throw SelfTestFailure("Queue: cleanup failure lost the written note's identity")
    }
    try FileManager.default.removeItem(at: pipeline.drafts.url)
    return (picked, draft, original, record, job.prepared.capture.id)
}

@MainActor
private func checkCleanupRetryKeepsWrittenNote() async throws {
    try await withQueue("queue-cleanup-retry") { queue, _, pipeline, _ in
        let (picked, draft, original, record, id) = try await failDraftCleanup(queue, pipeline: pipeline)
        try pipeline.drafts.store(draft)
        let blocked = picked.url.appendingPathExtension("link")
        try FileManager.default.linkItem(at: picked.url, to: blocked)
        try await expectRejection(POSIXError.self, "Queue: cleanup acknowledged an unsafe note", matching: { $0.code == .EPERM }) {
            _ = try await queue.addNote(draft, destination: nil, pinOnSave: false, newNote: false,
                                        outsideSession: false, folder: nil) { _, _, _, _ in }
        }
        guard try await pipeline.selfCheck.journal.recordURLs() == [record], try pipeline.drafts.loadSnapshot().text == draft else {
            throw SelfTestFailure("Queue: unsafe destination lost the recovery copy")
        }
        try FileManager.default.removeItem(at: blocked)
        let saved = try await queue.addNote(draft, destination: nil, pinOnSave: false, newNote: false,
                                            outsideSession: false, folder: nil) { _, _, _, _ in }
        guard saved?.captureID == id, saved?.destination == picked,
              try Data(contentsOf: picked.url) == original,
              !FileManager.default.fileExists(atPath: pipeline.vault.root.appendingPathComponent("Automatic.md").path),
              try await pipeline.selfCheck.journal.recordURLs().isEmpty, try pipeline.drafts.loadSnapshot().text.isEmpty else {
            throw SelfTestFailure("Queue: retrying cleanup wrote a second note")
        }
    }
}

@MainActor
private func checkCleanupRetryAfterFolderChange() async throws {
    try await withQueue("queue-cleanup-folder") { queue, _, pipeline, _ in
        let (picked, draft, original, _, id) = try await failDraftCleanup(queue, pipeline: pipeline)
        let folder = try NoteFolder(rawValue: "Work")
        try pipeline.drafts.store(draft, folder: folder)
        let saved = try await queue.addNote(draft, destination: nil, pinOnSave: false, newNote: false,
                                            outsideSession: true, folder: folder) { _, _, _, _ in }
        guard saved?.captureID == id, saved?.destination == picked,
              try Data(contentsOf: picked.url) == original, try pipeline.drafts.loadSnapshot().text.isEmpty,
              try await pipeline.selfCheck.journal.recordURLs().isEmpty else {
            throw SelfTestFailure("Queue: folder retry did not consume the submitted draft at the original capture")
        }
    }
}

@MainActor
private func checkFreshNoteAfterFailedCleanup() async throws {
    try await withQueue("queue-cleanup-fresh") { queue, _, pipeline, _ in
        let (picked, draft, original, _, id) = try await failDraftCleanup(queue, pipeline: pipeline)
        let other = Destination(url: pipeline.vault.root.appendingPathComponent("Other.md"), title: "Other", kind: .note)
        try pipeline.drafts.store("Unrelated")
        _ = try await queue.addNote("Unrelated", destination: nil, pinOnSave: false, newNote: false,
                                    outsideSession: false, folder: nil) { _, _, _, _ in }
        try pipeline.drafts.store(draft)
        let saved = try await queue.addNote(draft, destination: other, pinOnSave: false, newNote: false,
                                            outsideSession: false, folder: nil) { _, _, _, _ in }
        queue.beginQuit()
        await queue.drainForQuit()
        guard saved?.captureID != id, saved?.destination == other, try Data(contentsOf: picked.url) == original,
              try String(contentsOf: other.url, encoding: .utf8).contains("cleanupneedle"),
              try pipeline.drafts.loadSnapshot().text.isEmpty, try await pipeline.selfCheck.journal.recordURLs().isEmpty else {
            throw SelfTestFailure("Queue: an old cleanup claimed a fresh note with identical text")
        }
    }
}

@MainActor
private func checkQuitCleanupLeavesFreshDraft() async throws {
    try await withQueue("queue-cleanup-discard") { queue, _, pipeline, _ in
        let (picked, draft, _, _, _) = try await failDraftCleanup(queue, pipeline: pipeline)
        try pipeline.drafts.store("")
        try pipeline.drafts.store(draft, pinOnSave: true)
        queue.beginQuit()
        await queue.drainForQuit()
        let restored = try pipeline.drafts.loadSnapshot()
        guard restored.text == draft, restored.pinOnSave, !pipeline.pins.isPinned(picked.url.lastPathComponent),
              try await pipeline.selfCheck.journal.recordURLs().isEmpty else {
            throw SelfTestFailure("Queue: quit cleanup consumed the replacement draft or its pin")
        }
    }
}

/// Records host calls; `waitUntil` resumes once a recorded call satisfies its condition, or throws after a timeout.
@MainActor
private final class RecordingQueueHost: CaptureQueueHost {
    var calls: [String] = []
    var held: [UUID] = []
    private var waiters: [UUID: (condition: () -> Bool, continuation: CheckedContinuation<Bool, Never>)] = [:]

    func captureStaged(_ capture: PendingCapture, outsideSession: Bool, previousNotice: String?) async { record("staged") }
    func pendingCaptureReleased() { record("released") }
    func captureCommitted(_ saved: SavedCapture) async { record("committed") }
    func captureSaved(_ saved: SavedCapture, outsideSession: Bool) async { record("saved") }
    func captureHeldForChoice(_ capture: PendingCapture, error: Error) { held.append(capture.id); record("held") }
    func previousCaptureWillRetry(destination: Destination?) { record("willRetry") }
    func captureSaveFailed(_ error: Error) { record("saveFailed") }
    func captureJournalFailed(_ error: Error) { record("journalFailed") }
    func noteSaved(_ saved: SavedCapture, pinFailed: Bool) { record("noteSaved") }

    func waitUntil(_ description: String, timeout: Duration = .seconds(3), _ condition: @escaping () -> Bool) async throws {
        if condition() { return }
        let id = UUID()
        let timer = Task { [weak self] in
            try? await Task.sleep(for: timeout)
            self?.waiters.removeValue(forKey: id)?.continuation.resume(returning: false)
        }
        defer { timer.cancel() }
        let satisfied = await withCheckedContinuation { waiters[id] = (condition, $0) }
        guard satisfied else { throw SelfTestFailure("Queue: timed out waiting for \(description)") }
    }

    private func record(_ call: String) {
        calls.append(call)
        for (id, waiter) in waiters where waiter.condition() {
            waiters.removeValue(forKey: id)
            waiter.continuation.resume(returning: true)
        }
    }
}

@MainActor
private func withQueue(_ name: String, _ body: (CaptureCommitQueue, RecordingQueueHost, CapturePipeline, URL) async throws -> Void) async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("\(name)-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    let vaultRoot = root.appendingPathComponent("Vault")
    let pipeline = try await CapturePipeline.open(vaultRoot: vaultRoot, stateDirectory: root.appendingPathComponent("State"), calendar: .current)
    let queue = CaptureCommitQueue(pipeline: pipeline)
    let host = RecordingQueueHost()
    queue.host = host
    try await body(queue, host, pipeline, root)
}

private func queueCapture(_ text: String) -> PendingCapture {
    PendingCapture(trigger: .selection, content: .text(text), source: CaptureSource(appName: "Queue check"), subtitle: "check")
}

@MainActor
private func checkStagedCapturesCommitInOrder() async throws {
    try await withQueue("queue-order") { queue, _, pipeline, _ in
        await queue.stage(queueCapture("first queued capture"))
        await queue.stage(queueCapture("second queued capture"))
        guard let task = queue.commitPending() else { throw SelfTestFailure("Queue: second capture was not pending") }
        _ = try await task.value
        await queue.waitForCommits()
        let inbox = try String(contentsOf: pipeline.vault.inboxURL, encoding: .utf8)
        guard let first = inbox.range(of: "first queued capture"), let second = inbox.range(of: "second queued capture"),
              first.lowerBound < second.lowerBound, try await pipeline.selfCheck.journal.recordURLs().isEmpty else {
            throw SelfTestFailure("Queue: staged captures were not saved in order with a clean journal")
        }
    }
}

@MainActor
private func checkUnannouncedCommitIsRecorded() async throws {
    try await withQueue("queue-unannounced") { queue, host, _, _ in
        await queue.stage(queueCapture("unannounced capture"))
        guard let task = queue.commitPending() else { throw SelfTestFailure("Queue: unannounced capture was not pending") }
        _ = try await task.value
        try await host.waitUntil("the unannounced commit to reach the host") { host.calls.contains("committed") }
        guard !host.calls.contains("saved") else { throw SelfTestFailure("Queue: an unannounced commit was announced") }
    }
}

@MainActor
private func checkFailedChoiceHoldsCapture() async throws {
    try await withQueue("queue-held") { queue, host, pipeline, root in
        let vaultRoot = root.appendingPathComponent("Vault")
        let firstURL = vaultRoot.appendingPathComponent("Sessions/First.md")
        let secondURL = vaultRoot.appendingPathComponent("Sessions/Second.md")
        try FileManager.default.createDirectory(at: firstURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("# Target\n".utf8).write(to: firstURL)
        try Data("# Target\n".utf8).write(to: secondURL)
        try await pipeline.index.reindex(note: firstURL)
        try await pipeline.index.reindex(note: secondURL)
        let capture = queueCapture("held for an exact choice")
        await queue.stage(capture, outsideSession: true)
        try await expectRejection(RouterError.self, "Queue: an ambiguous title selected a destination", matching: { error in
            if case .ambiguous = error { return true }
            return false
        }) {
            _ = try await queue.commitPending(noteTitle: "Target")?.value
        }
        try await host.waitUntil("the failed choice to hold the capture") { host.held.contains(capture.id) }
        guard queue.pending?.id == capture.id, queue.needsRetryChoice else {
            throw SelfTestFailure("Queue: a failed chosen title did not hold the same capture for a retry choice")
        }
        let chosen = NotePick(noteID: "Sessions/Second.md", title: "Target", kind: .session)
        guard let task = queue.commitPending(pick: chosen) else { throw SelfTestFailure("Queue: held capture was not committable") }
        _ = try await task.value
        await queue.waitForCommits()
        let second = try String(contentsOf: secondURL, encoding: .utf8)
        let first = try String(contentsOf: firstURL, encoding: .utf8)
        guard second.components(separatedBy: "held for an exact choice").count - 1 == 1, !first.contains("held for an exact choice"),
              queue.pending == nil, try await pipeline.selfCheck.journal.recordURLs().isEmpty else {
            throw SelfTestFailure("Queue: an explicit destination did not save the held capture exactly once")
        }
    }
}

@MainActor
private func checkRetypedSubheadingSavesOnce() async throws {
    try await withQueue("queue-subheading") { queue, _, pipeline, root in
        let session = try await pipeline.selfCheck.sessions.start(name: "Linked")
        let noteURL = root.appendingPathComponent("Vault").appendingPathComponent(session.notePath)
        // A second hard link makes the session note unsafe to write, so the commit fails.
        let link = root.appendingPathComponent("second-link.md")
        try FileManager.default.linkItem(at: noteURL, to: link)
        try await expectRejection(POSIXError.self, "Queue: a subheading saved to an unsafe note", matching: { $0.code == .EPERM }) {
            _ = try await queue.addSubheading("Queue heading", destination: nil)
        }
        try FileManager.default.removeItem(at: link)
        guard try await queue.addSubheading("Queue heading", destination: nil) != nil else {
            throw SelfTestFailure("Queue: a retyped subheading did not save")
        }
        queue.beginQuit()
        await queue.drainForQuit()
        queue.close()
        let note = try String(contentsOf: noteURL, encoding: .utf8)
        guard note.components(separatedBy: "## Queue heading\n").count - 1 == 1,
              try await pipeline.selfCheck.journal.recordURLs().isEmpty else {
            throw SelfTestFailure("Queue: a retyped failed subheading was not written exactly once")
        }
    }
}

@MainActor
private func checkQuitDrainSavesHeldCapture() async throws {
    try await withQueue("queue-quit") { queue, host, pipeline, _ in
        let capture = queueCapture("held capture saved by quit")
        await queue.stage(capture, outsideSession: true)
        try await expectRejection(NotePathNameError.self, "Queue: an unsafe title was not rejected", matching: { $0 == .invalidComponent }) {
            _ = try await queue.commitPending(noteTitle: "../escape")?.value
        }
        try await host.waitUntil("the failed choice to hold the capture") { host.held.contains(capture.id) }
        guard queue.pending?.id == capture.id, queue.commitPending() == nil else {
            throw SelfTestFailure("Queue: a retry-held capture was committed implicitly")
        }
        queue.beginQuit()
        await queue.drainForQuit()
        queue.close()
        let inbox = try String(contentsOf: pipeline.vault.inboxURL, encoding: .utf8)
        guard queue.pending == nil, inbox.components(separatedBy: "held capture saved by quit").count - 1 == 1,
              try await pipeline.selfCheck.journal.recordURLs().isEmpty else {
            throw SelfTestFailure("Queue: the quit drain did not save a retry-held capture")
        }
    }
}
