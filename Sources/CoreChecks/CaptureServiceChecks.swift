@_spi(Checks) import Core
import Foundation

func checkCaptureService() async throws {
    let base = try checkMakeDirectory("capture")
    defer { checkRemoveDirectory(base) }
    let calendar = checkCalendar()
    let vault = Vault(root: base.appendingPathComponent("Vault", isDirectory: true))
    let stateDirectory = base.appendingPathComponent("State", isDirectory: true)
    let now = checkDate(2026, 10, 13, 10, 0)
    let clock: @Sendable () -> Date = { now }
    let captureID = UUID(uuidString: "00000000-0000-4000-8000-0000000000AA")!
    let makeID: @Sendable () -> UUID = { captureID }

    let sessions = SessionStore(stateDirectory: stateDirectory, vault: vault, calendar: calendar, now: clock)
    let writer = NoteWriter(vault: vault, calendar: calendar)
    let service = CaptureService(vault: vault, sessions: sessions, writer: writer, now: clock, makeID: makeID)
    let png = Data([0x89, 0x50, 0x4E, 0x47])

    let sectionStore = SessionStore(stateDirectory: base.appendingPathComponent("SectionState"), vault: vault, calendar: calendar, now: clock)
    let sectionService = CaptureService(vault: vault, sessions: sectionStore, writer: writer, now: clock)
    _ = try await sectionStore.start(name: "Section Safety")
    let sectionURL = vault.sessionsURL.appendingPathComponent("Section Safety.md")
    let externalURL = base.appendingPathComponent("external-section.md")
    try checkWrite("## Outside\n", to: externalURL)
    try FileManager.default.removeItem(at: sectionURL)
    try FileManager.default.createSymbolicLink(at: sectionURL, withDestinationURL: externalURL)
    let sectionDestination = try await sectionService.sessionDestination()!
    let exposed = try? await sectionService.section(of: sectionDestination)
    try require(exposed == nil, "section lookup must not follow a substituted symlink")

    let unavailableRoot = base.appendingPathComponent("UnavailableVault", isDirectory: true)
    let unavailableVault = Vault(root: unavailableRoot)
    let unavailableSessions = SessionStore(stateDirectory: base.appendingPathComponent("UnavailableState"),
                                           vault: unavailableVault, calendar: calendar, now: clock)
    let unavailableWriter = NoteWriter(vault: unavailableVault, calendar: calendar)
    let unavailableService = CaptureService(vault: unavailableVault, sessions: unavailableSessions,
                                           writer: unavailableWriter, now: clock)
    let queuedCapture = Capture(id: UUID(), createdAt: now, content: .text("queue while vault is detached"),
                                source: CaptureSource())
    let queued = try await unavailableService.prepare(queuedCapture, noteTitle: "Queued Note")
    try require(queued.destination.url == unavailableRoot.appendingPathComponent("Queued Note.md") &&
                queued.destination.kind == .note,
                "capture preparation should preserve a deterministic destination while the vault is unavailable")
    try require(!FileManager.default.fileExists(atPath: unavailableRoot.path),
                "preparing a capture for an unavailable vault must not create the missing root")
    try checkCaptureRoutingUnavailableVaultCases(base: base)

    // A transient obstruction prevents enumeration. The destination can still be journaled.
    try checkWrite("obstruction", to: unavailableRoot)
    let automatic = try await unavailableService.resolve(queuedCapture, intent: CaptureIntent(), calendar: calendar)
    try require(automatic.destination.url == unavailableVault.inboxURL, "default routing must not need a vault listing")
    do {
        _ = try await unavailableService.save(automatic)
        throw CheckFailure.failed("saving must still validate the vault root")
    } catch is POSIXError {}
    try FileManager.default.removeItem(at: unavailableRoot)
    _ = try await unavailableService.save(automatic)
    let recovered = try checkRead(unavailableVault.inboxURL)
    try require(recovered.contains(checkCaptureMarker(queuedCapture.id)), "the same prepared capture must save after recovery")
    try await checkQualifiedCaptureRecovery(base: base, calendar: calendar, now: now)

    // No active session: text goes to Inbox.md.
    let inboxSave = try await service.saveText("Hello inbox", source: CaptureSource(appName: "Safari"), noteTitle: nil)
    try require(inboxSave.captureID == captureID, "saveText should return the capture id")
    try require(inboxSave.destination.kind == .inbox, "no active session should route to Inbox")
    try require(
        inboxSave.destination.url.path == vault.inboxURL.path,
        "Inbox destination path was \(inboxSave.destination.url.path)"
    )
    let inboxText = try checkRead(vault.inboxURL)
    try require(inboxText.contains("Hello inbox"), "Inbox.md should contain the capture text")
    try require(inboxText.contains(checkCaptureMarker(captureID)), "Inbox.md should contain the capture marker")

    // Active session: text goes to the session note, not Inbox.md.
    _ = try await sessions.start(name: "Design")
    let sessionURL = vault.sessionsURL.appendingPathComponent("Design.md")
    let sessionSave = try await service.saveText("Into session", source: CaptureSource(appName: "Xcode"), noteTitle: nil)
    try require(sessionSave.destination.kind == .session, "an active session should route to the session note")
    try require(
        sessionSave.destination.url.path == sessionURL.path,
        "session destination path was \(sessionSave.destination.url.path)"
    )
    let sessionText = try checkRead(sessionURL)
    try require(
        sessionText.contains("### Xcode\n"),
        "session note should hold the Xcode block heading"
    )
    try require(sessionText.contains("Into session"), "session note should contain the text")
    let inboxAfterSession = try checkRead(vault.inboxURL)
    try require(!inboxAfterSession.contains("Into session"), "session text must not go to Inbox.md")

    // An explicit note title overrides the active session.
    let titleSave = try await service.saveText("Heading wins", source: CaptureSource(), noteTitle: "Inbox")
    try require(titleSave.destination.kind == .inbox, "title Inbox should beat the active session")
    let inboxAfterTitle = try checkRead(vault.inboxURL)
    try require(inboxAfterTitle.contains("Heading wins"), "capture should land in Inbox.md")

    let nested = vault.root.appendingPathComponent("Science/Math", isDirectory: true)
    try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
    let existingNested = nested.appendingPathComponent("Trigonometry.md")
    try checkWrite("# Existing nested note\n\n", to: existingNested)
    let pathCapture = Capture(id: UUID(), createdAt: now, content: .text("Nested heading capture"), source: CaptureSource())
    let pathPrepared = try await service.prepare(pathCapture, noteTitle: "science/math/trigonometry")
    try require(pathPrepared.destination.url == existingNested && pathPrepared.destination.title == "trigonometry",
                "folder-qualified heading should resolve an existing file and directory case-insensitively")
    _ = try await service.save(pathPrepared)
    let nestedText = try checkRead(existingNested)
    try require(nestedText.hasPrefix("# Existing nested note\n\n") && nestedText.contains("Nested heading capture"),
                "folder-qualified heading should append to the existing nested note without replacing its contents")

    let newNestedCapture = Capture(id: UUID(), createdAt: now, content: .text("Create nested destination"), source: CaptureSource())
    let newNestedPrepared = try await service.prepare(newNestedCapture, noteTitle: "Science/New Folder/New Note")
    try require(newNestedPrepared.destination.url == vault.root.appendingPathComponent("Science/New Folder/New Note.md"),
                "unmatched folder-qualified heading should preserve its selected nested destination")
    _ = try await service.save(newNestedPrepared)
    _ = try await service.save(newNestedPrepared)
    let newNestedText = try checkRead(newNestedPrepared.destination.url)
    try require(checkCount(checkCaptureMarker(newNestedCapture.id), in: newNestedText) == 1,
                "replaying a queued nested destination should append its capture only once")

    do {
        _ = try await service.prepare(Capture(id: UUID(), createdAt: now, content: .text("unsafe"), source: CaptureSource()),
                                      noteTitle: "Science/../escape")
        throw CheckFailure.failed("capture heading traversal should be rejected")
    } catch is CheckFailure { throw CheckFailure.failed("capture heading traversal was accepted") }
    catch is NotePathNameError {}

    let nestedImage = try await service.saveImage(png: png, source: CaptureSource(), noteTitle: "science/new folder/new note")
    let nestedImageText = try checkRead(nestedImage.destination.url)
    try require(nestedImageText.contains("![](../../assets/"),
                "nested note image links should climb back to the vault assets directory")

    // An image in the session note links to ../assets/ and the PNG exists.
    let imageSave = try await service.saveImage(png: png, source: CaptureSource(appName: "Preview"), noteTitle: nil)
    try require(imageSave.destination.kind == .session, "an image with an active session should route to the session note")
    let sessionWithImage = try checkRead(sessionURL)
    guard let linkStart = sessionWithImage.range(of: "![](../assets/") else {
        throw CheckFailure.failed("session note has no ../assets image link")
    }
    guard let linkEnd = sessionWithImage[linkStart.lowerBound...].firstIndex(of: ")") else {
        throw CheckFailure.failed("image link in the session note is not closed")
    }
    let link = String(sessionWithImage[linkStart.lowerBound..<linkEnd])
    let linkPrefix = "![](../"
    let assetRelativePath = String(link.dropFirst(linkPrefix.count))
    try require(
        assetRelativePath.hasPrefix("assets/") && assetRelativePath.hasSuffix(".png"),
        "unexpected asset link \(assetRelativePath)"
    )
    let assetURL = vault.root.appendingPathComponent(assetRelativePath)
    try require(FileManager.default.fileExists(atPath: assetURL.path), "linked PNG should exist at \(assetURL.path)")
    let assetData = try Data(contentsOf: assetURL)
    try require(assetData == png, "saved PNG bytes differ from the input")

    // An image in Inbox.md links to assets/ directly.
    let inboxImage = try await service.saveImage(png: png, source: CaptureSource(), noteTitle: "Inbox")
    try require(inboxImage.destination.kind == .inbox, "title Inbox should route the image to Inbox.md")
    let inboxWithImage = try checkRead(vault.inboxURL)
    try require(inboxWithImage.contains("![](assets/"), "Inbox image link should point at assets/ directly")
    try require(!inboxWithImage.contains("![](../"), "Inbox image link must not use ../")
    // A failed write and replay both reuse the prepared identity and destination.
    let retryID = UUID()
    let retryCapture = Capture(id: retryID, createdAt: now, content: .text("retry identity"), source: CaptureSource(appName: "Test"))
    let prepared = try await service.prepare(retryCapture, noteTitle: "Retry Destination")
    try FileManager.default.createDirectory(at: prepared.destination.url, withIntermediateDirectories: false)
    try await expectRejection("a directory cannot be appended as a note", matching: isPOSIX(.EISDIR)) {
        _ = try await service.save(prepared)
    }
    try FileManager.default.removeItem(at: prepared.destination.url)
    _ = try await sessions.start(name: "Changed Session")
    let retried = try await service.save(prepared)
    let replayed = try await service.save(prepared)
    let retryText = try checkRead(prepared.destination.url)
    try require(retried.captureID == retryID && replayed == retried && retried.destination == prepared.destination,
                "retry must preserve ID, date, and destination after session changes")
    try require(checkCount(checkCaptureMarker(retryID), in: retryText) == 1,
                "replaying a prepared capture must not duplicate its marker")
    let parsedRetry = NoteParser.parse(contents: retryText, notePath: "Retry Destination.md", titleFallback: "", calendar: calendar)
    try require(parsedRetry.blocks.first?.createdAt == now, "retry must preserve the original timestamp")
    try await checkDirectCaptureMethodsRejectLinks(base: base, calendar: calendar, now: now, png: png)
    try await checkOutsideSessionWrites(base: base, calendar: calendar, now: now, png: png)
    print("CaptureService checks passed (including fixed-destination, idempotent retries).")
}

private func checkOutsideSessionWrites(base: URL, calendar: Calendar, now: Date, png: Data) async throws {
    let state = base.appendingPathComponent("OutsideSessionState", isDirectory: true)
    let home = base.appendingPathComponent("OutsideSessionHome", isDirectory: true)
    try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    let vault = Vault(root: home.appendingPathComponent("Vault", isDirectory: true),
                      externalNoteRegistryURL: state.appendingPathComponent("external-notes.json"),
                      homeDirectoryURL: home)
    try vault.prepare()
    let sessions = SessionStore(stateDirectory: state, vault: vault, calendar: calendar, now: { now })
    let service = CaptureService(vault: vault, sessions: sessions,
                                 writer: NoteWriter(vault: vault, calendar: calendar), now: { now })
    _ = try await sessions.start(name: "Thermo")
    let active = await sessions.current()
    let sessionURL = vault.sessionsURL.appendingPathComponent("Thermo.md")
    let originalSession = try checkRead(sessionURL)
    let originalSessionState = try Data(contentsOf: state.appendingPathComponent("session.json"))
    func typed(_ name: String, _ body: String) -> Capture {
        Capture(id: UUID(), createdAt: now, content: .note("\(name)\n\n\(body)"), source: CaptureSource())
    }

    // A one-off typed write uses the same exact-path rules as a standalone note.
    for name in ["Biology", "science/Biology", "/Desktop/Biology"] {
        let first = try await service.prepareNote(typed(name, "outside first"), outsideSession: true, calendar: calendar)
        let expected = try vault.resolveNoteName(name)
        try require(first.destination.url == expected.url && first.createsNote == true,
                    "detached typed note must create its exact path: \(name)")
        _ = try await service.save(first)
        let second = try await service.prepareNote(typed(name, "outside append"), outsideSession: true, calendar: calendar)
        try require(second.destination.url == first.destination.url && second.createsNote != true,
                    "detached typed note must append to an existing path: \(name)")
        _ = try await service.save(second)
        let text = try checkRead(first.destination.url)
        try require(text.contains("outside first") && text.contains("outside append"),
                    "detached append must retain both typed bodies: \(name)")
    }
    let numbered = try await service.prepareNote(typed("science/Biology", "separate note"), newNote: true,
                                                outsideSession: true, calendar: calendar)
    try require(numbered.destination.url == vault.root.appendingPathComponent("science/Biology 2.md"),
                "detached Save as New Note must number the leaf within its folder")
    _ = try await service.save(numbered)

    let inbox = try await service.prepareNote(typed("Inbox", "typed Inbox"), outsideSession: true, calendar: calendar)
    try require(inbox.destination.kind == .inbox, "detached typed Inbox must append to Inbox")
    _ = try await service.save(inbox)
    let browse = Destination(url: vault.root.appendingPathComponent("Biology.md"), title: "Biology", kind: .note)
    let browsedCapture = typed("Ignored title", "Browse body")
    let browsed = try await service.prepareNote(browsedCapture, destination: browse, newNote: true,
                                               outsideSession: true, calendar: calendar)
    try require(browsed.destination == browse && browsed.capture == browsedCapture,
                "Browse must retain its destination and full body while detached")
    _ = try await service.save(browsed)

    // Both choosing a title and cancelling the immediate picker resolve before saving.
    for title in ["Biology", "science/Capture", Vault.inboxTitle] {
        let capture = Capture(id: UUID(), createdAt: now, content: .text("outside selection \(title)"), source: CaptureSource())
        let prepared = try await service.prepare(capture, noteTitle: title)
        try require(prepared.destination.kind != .session, "chosen outside capture must not inherit the session")
        _ = try await service.save(prepared)
        _ = try await service.save(prepared)
        let text = try checkRead(prepared.destination.url)
        try require(checkCount(checkCaptureMarker(capture.id), in: text) == 1,
                    "outside capture replay must keep its destination without duplicating the block")
    }
    let region = try await service.saveImage(png: png, source: CaptureSource(), noteTitle: "science/Capture")
    let regionText = try checkRead(region.destination.url)
    try require(region.destination.url == vault.root.appendingPathComponent("science/Capture.md") &&
                regionText.contains("![](../assets/"), "outside region must link to its asset from the chosen folder")
    let cancelledRegion = try await service.saveImage(png: png, source: CaptureSource(), noteTitle: Vault.inboxTitle)
    try require(cancelledRegion.destination.kind == .inbox, "cancelled outside region picker must save to Inbox")

    let afterOutside = await sessions.current()
    let sessionAfterOutside = try checkRead(sessionURL)
    let stateAfterOutside = try Data(contentsOf: state.appendingPathComponent("session.json"))
    try require(afterOutside == active && sessionAfterOutside == originalSession && stateAfterOutside == originalSessionState,
                "one-off writes must leave the active session, its persisted state, and note untouched")
    let normalNote = try await service.prepareNote(typed("Ignored", "back in session"), calendar: calendar)
    try require(normalNote.destination.url == sessionURL && normalNote.destination.kind == .session,
                "the next ordinary typed note must return to the session")
    _ = try await service.save(normalNote)
    let normalCapture = try await service.saveText("normal selection", source: CaptureSource(), noteTitle: nil)
    try require(normalCapture.destination.url == sessionURL, "the next ordinary capture must return to the session")

    try await sessions.end()
    let withoutSession = try await service.prepare(Capture(id: UUID(), createdAt: now, content: .text("no session picker"),
                                                          source: CaptureSource()), noteTitle: Vault.inboxTitle)
    try require(withoutSession.destination.kind == .inbox, "outside capture cancellation must also work without a session")
}

private func checkQualifiedCaptureRecovery(base: URL, calendar: Calendar, now: Date) async throws {
    let root = base.resolvingSymlinksInPath().appendingPathComponent("QualifiedVault", isDirectory: true)
    let folder = root.appendingPathComponent("Science", isDirectory: true)
    let existing = folder.appendingPathComponent("Math.md")
    try checkWrite("# Math\n\nOriginal\n", to: existing)
    let registry = base.appendingPathComponent("QualifiedState/external-notes.json")
    try checkWrite(#"{"version":1,"paths":["Desktop/Registered.md"]}"#, to: registry)
    let vault = Vault(root: root, externalNoteRegistryURL: registry)
    let sessions = SessionStore(stateDirectory: registry.deletingLastPathComponent(), vault: vault,
                                calendar: calendar, now: { now })
    let service = CaptureService(vault: vault, sessions: sessions, writer: NoteWriter(vault: vault, calendar: calendar),
                                 now: { now })
    let capture = Capture(id: UUID(), createdAt: now, content: .text("Recovered"), source: CaptureSource())
    let note = Capture(id: UUID(), createdAt: now, content: .note("science/math\nBody"), source: CaptureSource())
    do {
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: folder.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path) }
        try await expectRejection("qualified capture must wait for filename lookup", matching: isPOSIX(.EACCES)) {
            try await service.prepare(capture, noteTitle: "science/math")
        }
        try await expectRejection("typed note must wait for filename lookup", matching: isPOSIX(.EACCES)) {
            try await service.prepareNote(note, calendar: calendar)
        }
    }
    let retry = try await service.prepare(capture, noteTitle: "science/math")
    try require(retry.destination.url == existing, "retry must recover the existing path casing")
    let typedRetry = try await service.prepareNote(note, calendar: calendar)
    try require(typedRetry.destination.url == existing && typedRetry.createsNote != true,
                "typed retry must append to the existing note")
    _ = try await service.save(retry)
    let text = try checkRead(existing)
    try require(text.contains("Original") && text.contains("Recovered"), "retry must append to the original note")
}

private func checkCaptureRoutingUnavailableVaultCases(base: URL) throws {
    let offlineRoot = base.appendingPathComponent("InvalidRegistryOfflineVault", isDirectory: true)
    let registryURL = base.appendingPathComponent("InvalidRegistryOfflineState/external-notes.json")
    try FileManager.default.createDirectory(at: registryURL.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(#"{"version":1,"paths":["Desktop/Registered.md"]}x"#.utf8).write(to: registryURL)
    let offlineVault = Vault(root: offlineRoot, externalNoteRegistryURL: registryURL,
                             homeDirectoryURL: base.appendingPathComponent("OfflineHome", isDirectory: true))

    var attemptedUnavailableScan = false
    let invalidRegistryError: Error?
    do {
        _ = try CaptureService.loadNotesForRouting(
            registrySnapshot: { () throws -> (paths: [String], value: String)? in
                try offlineVault.validateExternalNoteRegistry()
                return nil
            },
            loadNotes: { (_: String?) throws -> [NoteRef] in
                attemptedUnavailableScan = true
                throw POSIXError(.EIO)
            }
        )
        invalidRegistryError = nil
    } catch {
        invalidRegistryError = error
    }
    guard let registryError = invalidRegistryError as? ExternalNoteRegistryError else {
        throw CheckFailure.failed("invalid registry state must fail before an unavailable vault scan can trigger offline fallback")
    }
    try require(registryError == .malformedRegistry,
                "offline capture preparation should preserve the malformed-registry error")
    try require(!attemptedUnavailableScan && !FileManager.default.fileExists(atPath: offlineRoot.path),
                "registry validation must happen before scanning or creating an unavailable vault")

    let registeredPathError: Error?
    do {
        _ = try CaptureService.loadNotesForRouting(
            registrySnapshot: { (paths: ["Desktop/Registered.md"], value: ()) },
            loadNotes: { (_: ()?) throws -> [NoteRef] in throw POSIXError(.EIO) }
        )
        registeredPathError = nil
    } catch {
        registeredPathError = error
    }
    guard let scanError = registeredPathError as? POSIXError, scanError.code == .EIO else {
        throw CheckFailure.failed("an unavailable vault scan must not route against an empty list when HOME notes are registered")
    }

    let fallback = try CaptureService.loadNotesForRouting(
        registrySnapshot: { nil as (paths: [String], value: ())? },
        loadNotes: { (_: ()?) throws -> [NoteRef] in throw POSIXError(.EIO) }
    )
    try require(fallback.isEmpty, "an unavailable vault with no external registry should retain journal fallback")
}

private func checkDirectCaptureMethodsRejectLinks(base: URL, calendar: Calendar, now: Date, png: Data) async throws {
    let fm = FileManager.default
    let textRoot = base.appendingPathComponent("DirectTextVault", isDirectory: true)
    try fm.createDirectory(at: textRoot, withIntermediateDirectories: true)
    let outsideNote = base.appendingPathComponent("direct-outside.md")
    try checkWrite("outside text\n", to: outsideNote)
    let textVault = Vault(root: textRoot)
    try fm.createSymbolicLink(at: textVault.inboxURL, withDestinationURL: outsideNote)
    let textSessions = SessionStore(stateDirectory: base.appendingPathComponent("DirectTextState", isDirectory: true),
                                    vault: textVault, calendar: calendar, now: { now })
    let textWriter = NoteWriter(vault: textVault, calendar: calendar)
    let textService = CaptureService(vault: textVault, sessions: textSessions, writer: textWriter, now: { now })
    try await expectRejection("direct saveText must reject a linked Inbox.md", matching: isPOSIX(.ELOOP)) {
        _ = try await textService.saveText("must not escape", source: CaptureSource(), noteTitle: nil)
    }
    let outsideText = try checkRead(outsideNote)
    try require(outsideText == "outside text\n", "direct saveText changed the Inbox symlink target")

    let imageRoot = base.appendingPathComponent("DirectImageVault", isDirectory: true)
    try fm.createDirectory(at: imageRoot, withIntermediateDirectories: true)
    let outsideAssets = base.appendingPathComponent("direct-assets", isDirectory: true)
    try fm.createDirectory(at: outsideAssets, withIntermediateDirectories: true)
    let imageVault = Vault(root: imageRoot)
    try fm.createSymbolicLink(at: imageVault.assetsURL, withDestinationURL: outsideAssets)
    let imageSessions = SessionStore(stateDirectory: base.appendingPathComponent("DirectImageState", isDirectory: true),
                                     vault: imageVault, calendar: calendar, now: { now })
    let imageWriter = NoteWriter(vault: imageVault, calendar: calendar)
    let imageService = CaptureService(vault: imageVault, sessions: imageSessions, writer: imageWriter, now: { now })
    try await expectRejection("direct saveImage must reject a linked assets directory", matching: isPOSIX(.ENOTDIR)) {
        _ = try await imageService.saveImage(png: png, source: CaptureSource(), noteTitle: nil)
    }
    try await expectRejection("direct NoteWriter.saveImage must reject a linked assets directory", matching: isPOSIX(.ENOTDIR)) {
        _ = try await imageWriter.saveImage(png: png, createdAt: now)
    }
    let outsideAssetNames = try fm.contentsOfDirectory(atPath: outsideAssets.path)
    try require(outsideAssetNames.isEmpty, "image writes through a linked assets directory created an outside file")
}
