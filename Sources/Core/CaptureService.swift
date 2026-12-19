import Foundation

public struct PreparedCapture: Codable, Sendable, Equatable {
    public let capture: Capture
    public let destination: Destination
    // Optional for journals written before independent typed notes existed.
    public let createsNote: Bool?
    // Independent typed notes keep their identity marker when appending to an
    // existing file. Older journals used createsNote for the same purpose.
    public let noteMarkerIsIdentity: Bool?

    public init(capture: Capture, destination: Destination, createsNote: Bool = false, noteMarkerIsIdentity: Bool = false) {
        self.capture = capture
        self.destination = destination
        self.createsNote = createsNote ? true : nil
        self.noteMarkerIsIdentity = noteMarkerIsIdentity ? true : nil
    }
}

public struct SavedCapture: Sendable, Equatable {
    public var captureID: UUID
    public var destination: Destination
    public let section: String?

    public init(captureID: UUID, destination: Destination, section: String? = nil) {
        self.captureID = captureID
        self.destination = destination
        self.section = section
    }
}

public enum CaptureMoveError: Error, LocalizedError, Equatable {
    case notFound(noteTitle: String)
    case sourceChanged(noteTitle: String)
    case writeFailed(noteTitle: String)
    case conflict(noteTitle: String)

    public var errorDescription: String? {
        switch self {
        case .notFound(let title): return "This capture is no longer in \(title). It may have been edited or moved. Nothing was changed."
        case .sourceChanged(let title): return "\(title) changed while moving. Nothing was moved; try again."
        case .writeFailed(let title): return "Could not update \(title). Nothing was changed; try again."
        case .conflict(let title): return "\(title) already has a different copy of this capture. Nothing was moved; remove that copy and try again."
        }
    }
}

/// Note URLs reserved by unsaved typed notes. Locked so the editor can read it without awaiting.
final class ReservedNoteURLs: @unchecked Sendable {
    private let lock = NSLock()
    private var urls = Set<URL>()

    var snapshot: Set<URL> { lock.lock(); defer { lock.unlock() }; return urls }
    func contains(_ url: URL) -> Bool { Self.match(url, in: snapshot) != nil }
    /// The reserved URL naming the same file as `url`; APFS is case-insensitive, so compare folded paths.
    static func match(_ url: URL, in urls: Set<URL>) -> URL? {
        func key(_ u: URL) -> String { u.standardizedFileURL.path.lowercased() }
        let wanted = key(url)
        return urls.sorted { $0.path < $1.path }.first { key($0) == wanted }
    }
    func insert(_ url: URL) { lock.lock(); urls.insert(url); lock.unlock() }
    func remove(_ url: URL) { lock.lock(); urls.remove(url); lock.unlock() }
}

/// Single entry point for saving captures: routes, writes the asset if any, then appends the block.
public actor CaptureService {
    private let vault: Vault
    private let sessions: SessionStore
    private let writer: NoteWriter
    private let now: @Sendable () -> Date
    private let makeID: @Sendable () -> UUID
    private let preparedNoteURLs = ReservedNoteURLs()

    /// URLs reserved by typed notes that are prepared but not yet saved.
    public nonisolated var reservedNoteURLs: Set<URL> { preparedNoteURLs.snapshot }

    public init(
        vault: Vault,
        sessions: SessionStore,
        writer: NoteWriter,
        now: @escaping @Sendable () -> Date,
        makeID: @escaping @Sendable () -> UUID = UUID.init
    ) {
        self.vault = vault
        self.sessions = sessions
        self.writer = writer
        self.now = now
        self.makeID = makeID
    }

    public func saveText(_ text: String, source: CaptureSource, noteTitle: String?) async throws -> SavedCapture {
        let destination = try await route(noteTitle: noteTitle)
        try registerExternalLocation(for: destination)
        let capture = Capture(id: makeID(), createdAt: now(), content: .text(text), source: source)
        try await writer.append(capture, to: destination.url, title: destination.title)
        return SavedCapture(captureID: capture.id, destination: destination, section: try? await section(of: destination))
    }

    public func saveImage(png: Data, source: CaptureSource, noteTitle: String?) async throws -> SavedCapture {
        let destination = try await route(noteTitle: noteTitle)
        try registerExternalLocation(for: destination)
        let createdAt = now()
        let assetPath = try await writer.saveImage(png: png, createdAt: createdAt)
        let capture = Capture(id: makeID(), createdAt: createdAt, content: .image(assetPath: assetPath), source: source)
        try await writer.append(capture, to: destination.url, title: destination.title)
        return SavedCapture(captureID: capture.id, destination: destination, section: try? await section(of: destination))
    }

    /// Resolve once, before writing. A detached or unreadable vault volume must
    /// not prevent journaling a deterministic destination. Registry failures
    /// remain visible so a capture cannot be routed around unseen external notes.
    public func prepare(_ capture: Capture, noteTitle: String?) async throws -> PreparedCapture {
        let notes = try Self.loadNotesForRouting(
            registrySnapshot: {
                guard let snapshot = try vault.externalRegistrySnapshot() else { return nil }
                return (paths: snapshot.paths, value: snapshot)
            },
            loadNotes: { snapshot in
                try vault.listNotes(externalRegistrySnapshot: snapshot)
            }
        )
        let active = await sessions.current()
        return PreparedCapture(capture: capture, destination: try Router.destination(
            noteTitle: noteTitle, activeSession: active, notes: notes, vault: vault
        ))
    }

    /// Turns a capture intent into its destination, once; the single answer to "where does this capture go?".
    /// `.resolved` replays unchanged; `.pick` must still exist; `.title` is routed; `.automatic` uses the typed
    /// note's name, the session default or Inbox. Outside a session, non-note captures go to the fixed Inbox,
    /// independent of notes or sessions named Inbox.
    public func resolve(_ capture: Capture, intent: CaptureIntent, calendar: Calendar) async throws -> PreparedCapture {
        switch intent.target {
        case .resolved(let destination):
            return PreparedCapture(capture: capture, destination: destination)
        case .pick(let pick):
            return PreparedCapture(capture: capture, destination: try pickedDestination(noteID: pick.noteID, title: pick.title, kind: pick.kind))
        case .title(let title):
            return try await prepare(capture, noteTitle: title)
        case .automatic:
            break
        }
        guard case .note(let markdown) = capture.content else {
            if intent.outsideSession {
                return PreparedCapture(capture: capture, destination: .inbox(in: vault))
            }
            return try await prepare(capture, noteTitle: nil)
        }
        if intent.folder == nil, !intent.outsideSession, let active = await sessions.current() {
            return PreparedCapture(capture: capture, destination: try Router.destination(
                noteTitle: nil, activeSession: active, notes: [], vault: vault))
        }
        return try typedNote(capture, markdown: markdown, newNote: intent.newNote, folder: intent.folder, calendar: calendar)
    }

    public func sessionDestination() async throws -> Destination? {
        guard let active = await sessions.current() else { return nil }
        return try Router.destination(noteTitle: nil, activeSession: active, notes: [], vault: vault)
    }

    public func moveCapture(id: UUID, from source: Destination, to destination: Destination) async throws -> SavedCapture {
        if source.url.standardizedFileURL != destination.url.standardizedFileURL,
           !Self.isSameFile(source.url, destination.url) {
            try await writer.moveCapture(id: id, from: source, to: destination)
        }
        return SavedCapture(captureID: id, destination: destination, section: try? await section(of: destination))
    }

    /// Path aliases (case-insensitive volumes) name one note; moving onto it would delete the capture.
    private static func isSameFile(_ first: URL, _ second: URL) -> Bool {
        var a = stat(), b = stat()
        guard stat(first.path, &a) == 0, stat(second.path, &b) == 0 else { return false }
        return a.st_dev == b.st_dev && a.st_ino == b.st_ino
    }

    /// Returns the last level-two heading outside fenced code blocks.
    public nonisolated func section(of destination: Destination) async throws -> String? {
        let location = try vault.managedLocation(of: destination.url)
        guard let snapshot = try NoteFile.readManagedSnapshot(in: location.anchor, relativePath: location.relativePath,
                                                              includingContents: true),
              let contents = snapshot.contents else { return nil }
        guard let text = String(data: contents, encoding: .utf8) else {
            throw CocoaError(.fileReadInapplicableStringEncoding)
        }
        var fence: (marker: Character, length: Int)?
        var latest: String?
        for line in text.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if let marker = trimmed.first, marker == "`" || marker == "~" {
                let length = trimmed.prefix(while: { $0 == marker }).count
                if length >= 3 {
                    let rest = trimmed.dropFirst(length)
                    if let active = fence {
                        if marker == active.marker, length >= active.length,
                           rest.trimmingCharacters(in: .whitespaces).isEmpty { fence = nil }
                    } else if marker != "`" || !rest.contains("`") {
                        fence = (marker, length)
                    }
                    continue
                }
            }
            if fence == nil, line.hasPrefix("## ") {
                latest = String(line.dropFirst(3)).trimmingCharacters(in: .whitespaces)
            }
        }
        return latest
    }

    /// Where an untitled capture goes: the session note, else Inbox.
    public func defaultDestination() async throws -> Destination {
        try Router.destination(noteTitle: nil, activeSession: await sessions.current(), notes: [], vault: vault)
    }

    /// The exact note a picker or Browse chose. `noteLocation` covers HOME notes too; it fails when the
    /// note no longer exists, so the capture is kept for retry.
    public nonisolated func pickedDestination(noteID: String, title: String, kind: NoteKind) throws -> Destination {
        guard !noteID.isEmpty else { throw CocoaError(.fileNoSuchFile) }
        do {
            return Destination(url: try vault.noteLocation(forID: noteID).url, title: title, kind: kind)
        } catch {
            throw CocoaError(.fileNoSuchFile, userInfo: [NSUnderlyingErrorKey: error])
        }
    }

    /// A pick for a destination listed earlier (e.g. an ambiguous-title candidate). An unidentifiable
    /// destination gets an empty note ID, which fails `.pick` resolution and keeps the capture for retry.
    public nonisolated func pick(for destination: Destination) -> NotePick {
        NotePick(noteID: (try? vault.noteID(for: destination.url)) ?? "", title: destination.title, kind: destination.kind)
    }

    /// The quick note editor's live preview: the existing note a default typed save would append to.
    /// A chosen session or Browse note wins, so only `.automatic` intents match; errors are reported on save.
    /// This preview does not read the session: callers must pass an active session as `.resolved`, as the editor does.
    public nonisolated func existingTitle(forTypedNote markdown: String, intent: CaptureIntent, calendar: Calendar) -> String? {
        guard intent.target == .automatic else { return nil }
        let note = TypedNote(markdown: markdown, createdAt: now(), calendar: calendar)
        return (try? Self.appendTarget(for: note, reserved: reservedNoteURLs, vault: vault, folder: intent.folder))?.title
    }

    /// Chooses the note for a typed capture, once. Unless `newNote` is set or the title is a
    /// generated timestamp, a name whose exact path exists, or was reserved earlier in
    /// this process, appends to it. Otherwise a new path is reserved. Replay saves this
    /// preparation without routing again, even if a file with the same name or a different
    /// session now exists. `outsideSession` bypasses the active session for this preparation
    /// only; explicit Browse destinations still take precedence and session state is untouched.
    public func prepareNote(_ capture: Capture, destination: Destination? = nil, newNote: Bool = false, outsideSession: Bool = false, folder: NoteFolder? = nil, calendar: Calendar) async throws -> PreparedCapture {
        try await resolve(capture, intent: CaptureIntent(destination.map { .resolved($0) } ?? .automatic,
                                                          outsideSession: outsideSession, folder: folder, newNote: newNote),
                          calendar: calendar)
    }

    private func typedNote(_ capture: Capture, markdown: String, newNote: Bool, folder: NoteFolder?, calendar: Calendar) throws -> PreparedCapture {
        let note = TypedNote(markdown: markdown, createdAt: capture.createdAt, calendar: calendar)
        let pathName = try Self.resolvedPath(for: note, folder: folder)

        let noteCapture = Capture(id: capture.id, createdAt: capture.createdAt, content: .note(note.body), source: capture.source)
        // A title-only note has no body, so its text (the title line) is appended instead.
        let hasBody = !CaptureFormat.isBlank(note.body)
        let appendCapture = hasBody ? noteCapture : capture
        let appendsToMatch = !newNote && !note.isGeneratedTitle
        if appendsToMatch {
            if let target = try Self.appendTarget(for: note, reserved: preparedNoteURLs.snapshot, vault: vault, folder: folder) {
                return PreparedCapture(capture: appendCapture, destination: target, noteMarkerIsIdentity: true)
            }
        }

        var selectedName = pathName
        var location = try vault.resolveNoteName(selectedName)
        let locationExists = FileManager.default.fileExists(atPath: location.url.path)
        if !appendsToMatch, locationExists || preparedNoteURLs.contains(location.url) {
            var suffix = 2
            while true {
                let reservedName = try Self.numberedName(pathName, suffix: suffix)
                let candidate = try vault.resolveNoteName(reservedName)
                if !preparedNoteURLs.contains(candidate.url), !FileManager.default.fileExists(atPath: candidate.url.path) {
                    selectedName = reservedName
                    location = candidate
                    break
                }
                suffix += 1
            }
        }

        let destinationTitle = selectedName == pathName ? note.title : selectedName.displayTitle
        let destination = Destination(url: location.url, title: destinationTitle, kind: .note)
        preparedNoteURLs.insert(destination.url)
        return PreparedCapture(capture: noteCapture, destination: destination, createsNote: true, noteMarkerIsIdentity: true)
    }

    /// The typed note's path, confined to the chosen folder. A note without a usable name throws its own error.
    private static func resolvedPath(for note: TypedNote, folder: NoteFolder?) throws -> NotePathName {
        guard let parsedName = note.pathName else {
            throw note.pathNameError ?? NotePathNameError.invalidComponent
        }
        return try folder.map { try $0.scoped(parsedName) } ?? parsedName
    }

    /// `name` with ` suffix` appended to its leaf. `fileStem` caps a leaf at 120 characters and 220
    /// bytes, so a leaf at the cap is shortened (by grapheme, from the end) until the whole suffix
    /// survives; otherwise every candidate would equal the occupied path. A near-limit folder path
    /// can need a shorter leaf too. Throws `tooLong` once the leaf is exhausted.
    private static func numberedName(_ name: NotePathName, suffix: Int) throws -> NotePathName {
        let ending = " \(suffix)"
        let graphemes = Array(name.leafName)
        for length in stride(from: graphemes.count, to: 0, by: -1) {
            let leaf = String(graphemes[..<length]) + ending
            guard NoteTitle.fileStem(for: leaf) == leaf else { continue }
            var components = name.components
            components[components.count - 1] = leaf
            do {
                return try NotePathName.validated(scope: name.scope, components: components)
            } catch NotePathNameError.tooLong {
                continue
            }
        }
        throw NotePathNameError.tooLong
    }

    /// The destination a default (not Save as New) typed save would append to, if any: Inbox for a bare
    /// "Inbox", else the exact resolved path when it exists on disk or was reserved. Generated titles never match.
    public static func appendTarget(for note: TypedNote, reserved: Set<URL>, vault: Vault, folder: NoteFolder? = nil) throws -> Destination? {
        guard !note.isGeneratedTitle else { return nil }
        let pathName = try Self.resolvedPath(for: note, folder: folder)
        if folder == nil, pathName.scope == .vault, pathName.components.count == 1,
           Destination.isInboxTitle(note.title) {
            return .inbox(in: vault)
        }
        let location = try vault.resolveNoteName(pathName)
        if FileManager.default.fileExists(atPath: location.url.path) {
            return Destination(url: location.url, title: note.title, kind: .note)
        }
        guard let held = ReservedNoteURLs.match(location.url, in: reserved) else { return nil }
        return Destination(url: held, title: note.title, kind: .note)
    }

    /// Saves an existing identity to its fixed destination without re-routing. Replaying
    /// after an append succeeded but journal cleanup failed does not add another block.
    public func save(_ prepared: PreparedCapture, png: Data? = nil) async throws -> SavedCapture {
        try registerExternalLocation(for: prepared.destination)
        if prepared.createsNote == true { preparedNoteURLs.insert(prepared.destination.url) }
        try vault.prepare()
        try await writer.appendIfMissing(prepared.capture, to: prepared.destination, png: png,
                                         noteMarkerIsIdentity: prepared.noteMarkerIsIdentity == true || prepared.createsNote == true)
        preparedNoteURLs.remove(prepared.destination.url)
        return SavedCapture(captureID: prepared.capture.id, destination: prepared.destination,
                            section: try? await section(of: prepared.destination))
    }

    private func route(noteTitle: String?) async throws -> Destination {
        try vault.prepare()
        let notes = try vault.listNotes()
        let active = await sessions.current()
        return try Router.destination(noteTitle: noteTitle, activeSession: active, notes: notes, vault: vault)
    }

    private func registerExternalLocation(for destination: Destination) throws {
        let managed = try vault.managedLocation(of: destination.url)
        if managed.scope == .home { try vault.registerExternalNote(managed.note) }
    }

    /// Validates registry state before allowing the unavailable-volume fallback.
    @_spi(Checks)
    public static func loadNotesForRouting<Snapshot>(
        registrySnapshot: () throws -> (paths: [String], value: Snapshot)?,
        loadNotes: (Snapshot?) throws -> [NoteRef]
    ) throws -> [NoteRef] {
        let snapshot = try registrySnapshot()
        do {
            return try loadNotes(snapshot?.value)
        } catch let error as ExternalNoteRegistryError {
            throw error
        } catch let error as POSIXError where isUnavailableVaultVolume(error.code) {
            guard snapshot?.paths.isEmpty ?? true else { throw error }
            return []
        }
    }

    private static func isUnavailableVaultVolume(_ code: POSIXErrorCode) -> Bool {
        code == .EIO || code == .ENODEV || code == .ENXIO
    }
}
