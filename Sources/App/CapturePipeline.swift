import CaptureKit
import Core
import Foundation
import os

enum CaptureTrigger: Sendable {
    case selection, region

    var hotkey: Hotkey { self == .selection ? .captureSelection : .captureRegion }
}

struct PendingCapture: Sendable {
    enum Content: Sendable {
        case text(String)
        case image(png: Data, ocr: String?)
    }

    let id: UUID
    let createdAt: Date
    let trigger: CaptureTrigger
    let content: Content
    let source: CaptureSource
    let subtitle: String
    let deferredOCR: Task<OCRResult?, Never>?

    init(id: UUID = UUID(), createdAt: Date = Date(), trigger: CaptureTrigger, content: Content,
         source: CaptureSource, subtitle: String, deferredOCR: Task<OCRResult?, Never>? = nil) {
        self.id = id; self.createdAt = createdAt; self.trigger = trigger
        self.content = content; self.source = source; self.subtitle = subtitle; self.deferredOCR = deferredOCR
    }
}

struct CapturePipeline: Sendable {
    let vault: Vault
    private let sessions: SessionStore
    private let service: CaptureService
    private let writer: NoteWriter
    let index: SearchIndex
    let semantic: SemanticIndexer
    let monitor: VaultMonitor
    private let journal: CaptureJournal
    let drafts: NoteDraftStore
    let pins: NotePinStore
    let folderShortcuts: FolderShortcutStore
    let calendar: Calendar
    let logger: Logger
    private let renames: SessionRenameTransaction
    private let noteIDForPin: (@Sendable (URL) throws -> String)?

    /// Self-check access to the hidden collaborators; app code uses the operations below.
    struct SelfCheckAccess: Sendable {
        let sessions: SessionStore
        let service: CaptureService
        let writer: NoteWriter
        let journal: CaptureJournal
        let renames: SessionRenameTransaction
    }
    let selfCheck: SelfCheckAccess

    init(vault: Vault, sessions: SessionStore, service: CaptureService, writer: NoteWriter, index: SearchIndex,
         semantic: SemanticIndexer, monitor: VaultMonitor, journal: CaptureJournal,
         drafts: NoteDraftStore, pins: NotePinStore, folderShortcuts: FolderShortcutStore,
         calendar: Calendar, logger: Logger, noteIDForPin: (@Sendable (URL) throws -> String)? = nil) {
        self.vault = vault
        self.sessions = sessions
        self.service = service
        self.writer = writer
        self.index = index
        self.semantic = semantic
        self.monitor = monitor
        self.journal = journal
        self.drafts = drafts
        self.pins = pins
        self.folderShortcuts = folderShortcuts
        self.calendar = calendar
        self.logger = logger
        self.noteIDForPin = noteIDForPin
        renames = SessionRenameTransaction(vault: vault, stateDirectory: journal.stateDirectory, sessions: sessions,
                                           journal: journal, pins: pins, index: index, semantic: semantic, logger: logger)
        selfCheck = SelfCheckAccess(sessions: sessions, service: service, writer: writer, journal: journal, renames: renames)
    }

    @concurrent
    static func open(vaultRoot: URL, stateDirectory: URL, calendar: Calendar, modelsDirectory: URL? = nil) async throws -> Self {
        let vault = Vault(root: vaultRoot,
                          externalNoteRegistryURL: stateDirectory.appendingPathComponent("external-notes.json"))
        try vault.prepare()
        let index = try SearchIndex(vault: vault, databaseURL: stateDirectory.appendingPathComponent("index.sqlite"), calendar: calendar)
        let semantic = SemanticIndexer(index: index, vault: vault, stateDirectory: stateDirectory,
                                       modelsDirectory: modelsDirectory ?? stateDirectory.appendingPathComponent("models", isDirectory: true))
        let logger = Logger(subsystem: AppInfo.bundleIdentifier, category: "pipeline")
        let monitor = VaultMonitor(vault: vault) { request in
            var pending = Set<String>()
            var targetedAssets: NoteAssetChanges?
            if request.notes {
                let synced = await Self.syncIndex(index: index, semantic: semantic,
                                                  notePaths: request.notePaths, logger: logger)
                pending = synced.pending
                targetedAssets = synced.targetedAssets
            }
            if request.assets, !Task.isCancelled {
                let scope = VaultMonitor.assetValidationScope(recheckingAssetPaths: request.recheckingAssetPaths,
                                                              notesRan: request.notes, targetedNoteAssets: targetedAssets)
                await Self.backfillAssets(vault: vault, index: index, semantic: semantic,
                                          recheckingAssetPaths: scope.recheck, candidatePaths: scope.candidates,
                                          logger: logger)
            }
            return pending
        }
        let sessions = SessionStore(stateDirectory: stateDirectory, vault: vault, calendar: calendar, now: Date.init)
        let writer = NoteWriter(vault: vault, calendar: calendar)
        let pipeline = Self(
            vault: vault, sessions: sessions,
            service: CaptureService(vault: vault, sessions: sessions, writer: writer, now: Date.init),
            writer: writer,
            index: index,
            semantic: semantic, monitor: monitor,
            journal: CaptureJournal(stateDirectory: stateDirectory),
            drafts: NoteDraftStore(stateDirectory: stateDirectory),
            pins: NotePinStore(stateDirectory: stateDirectory),
            folderShortcuts: FolderShortcutStore(stateDirectory: stateDirectory),
            calendar: calendar, logger: logger
        )
        do {
            try await pipeline.recoverPendingRename(allowFileRename: true)
            try await pipeline.journal.discardPreviousProcessRedirects()
        } catch let error as CaptureJournal.RelocationReadError {
            logger.error("Session rename recovery deferred; journal record could not be read (\(AppErrorLog.summary(error.underlying), privacy: .public))")
        }
        return pipeline
    }

    func prepare(_ capture: PendingCapture, intent: CaptureIntent = CaptureIntent()) async throws -> CaptureJob {
        let content: CaptureContent
        let png: Data?
        let ocr: String?
        switch capture.content {
        case .text(let text):
            content = .text(text); png = nil; ocr = nil
        case .image(let data, let text):
            let formatter = DateFormatter()
            formatter.calendar = calendar; formatter.timeZone = calendar.timeZone
            formatter.locale = Locale(identifier: "en_US_POSIX"); formatter.dateFormat = "yyyy-MM-dd-HHmmss"
            content = .image(assetPath: "assets/\(formatter.string(from: capture.createdAt))-\(capture.id.uuidString.lowercased()).png")
            png = data; ocr = text
        }
        let value = Capture(id: capture.id, createdAt: capture.createdAt, content: content, source: capture.source)
        let prepared = try await resolve(value, intent: intent)
        return CaptureJob(prepared: prepared, png: png, ocr: ocr, deferredOCR: capture.deferredOCR)
    }

    func resolve(_ capture: Capture, intent: CaptureIntent) async throws -> PreparedCapture {
        try await recoverSessionIdentity()
        return try await service.resolve(capture, intent: intent, calendar: calendar)
    }

    func recoverSessionIdentity() async throws {
        try await recoverPendingRename(allowFileRename: false)
    }

    /// Only startup may rename files; `open` alone then discards earlier-process redirects.
    private func recoverPendingRename(allowFileRename: Bool) async throws {
        try await renames.recover(allowFileRename: allowFileRename)
    }

    func currentSession() async -> Session? { await sessions.current() }

    func sessionsForReview() async throws -> [SessionCandidate] {
        try await sessions.reviewCandidates()
    }

    @concurrent
    func sessionReview(notePath: String, focus: UUID? = nil) async throws -> SessionReview {
        try SessionReview(vault: vault, notePath: notePath, calendar: calendar, focus: focus)
    }

    @concurrent
    func reviewUpdateNotice(since previous: SessionReview) async -> String? {
        guard !Task.isCancelled else { return nil }
        guard let latest = try? await sessionReview(notePath: previous.notePath) else { return "Session unavailable" }
        if latest.title == previous.title, latest.timeline == previous.timeline { return nil }
        let known = Set(previous.timeline.map(\.id))
        return latest.timeline.contains { !known.contains($0.id) } ? "New captures available" : "Session changed"
    }

    func startSession(name: String, in folder: NoteFolder) async throws -> Session {
        try await recoverSessionIdentity()
        return try await sessions.start(name: name, in: folder)
    }

    func startSession(name: String) async throws -> Session {
        try await recoverSessionIdentity()
        return try await sessions.start(name: name)
    }

    func resumeSession(_ candidate: SessionCandidate) async throws -> Session {
        try await recoverSessionIdentity()
        return try await sessions.resume(candidate)
    }

    func endSession() async throws {
        try await recoverSessionIdentity()
        try await sessions.end()
    }

    func renameSession(_ candidate: SessionCandidate, to name: String,
                       followingCaptures: [CaptureJob]) async throws -> SessionRenameOutcome {
        try await renames.rename(candidate, to: name, followingCaptures: followingCaptures)
    }

    func pick(for destination: Destination) -> NotePick { service.pick(for: destination) }

    func sessionDestination() async throws -> Destination? { try await service.sessionDestination() }

    func section(of destination: Destination) async -> String? { try? await service.section(of: destination) }

    func defaultDestination() async throws -> Destination { try await service.defaultDestination() }

    func pickedDestination(noteID: String, title: String, kind: NoteKind) throws -> Destination {
        try service.pickedDestination(noteID: noteID, title: title, kind: kind)
    }

    func moveCapture(id: UUID, from source: Destination, to destination: Destination) async throws -> SavedCapture {
        try await service.moveCapture(id: id, from: source, to: destination)
    }

    func existingTitle(forTypedNote markdown: String, intent: CaptureIntent) -> String? {
        service.existingTitle(forTypedNote: markdown, intent: intent, calendar: calendar)
    }

    func stage(_ job: CaptureJob) async throws {
        try await recoverSessionIdentity()
        try await journal.store(job)
    }

    func unstage(id: UUID) async throws {
        try await recoverSessionIdentity()
        try await journal.remove(id: id)
    }

    func commit(_ originalJob: CaptureJob, pinOnSave: Bool? = nil,
                onNoteSaved: (@MainActor @Sendable (SavedCapture, Bool) -> Void)? = nil) async throws -> SavedCapture {
        try await recoverPendingRename(allowFileRename: false)
        let job = try await journal.redirected(originalJob)
        let saved = try await service.save(job.prepared, png: job.png)
        let writtenID = await job.submission?.markWritten(for: drafts.currentDraftID)
        monitor.refreshExternalRoots()
        // A cache failure must not retry an already appended capture. Startup sync repairs it.
        do {
            try await index.reindex(note: saved.destination.url)
            if let text = job.ocr, let png = job.png,
               let asset = try await index.capture(id: saved.captureID)?.assetPath {
                try await index.setImageText(assetPath: asset, text: text, fingerprint: SearchIndex.imageFingerprint(png))
            }
        } catch {
            logger.error("Capture saved; index update failed (\(AppErrorLog.summary(error), privacy: .public)): \(String(describing: error), privacy: .private)")
        }
        if let deferred = job.deferredOCR, let png = job.png, case .image(let asset) = job.prepared.capture.content {
            Task.detached(priority: .utility) {
                guard let result = await deferred.value else { return } // Missing text remains eligible for backfill.
                do {
                    try await index.setImageText(assetPath: asset, text: result.text, fingerprint: SearchIndex.imageFingerprint(png))
                    await semantic.schedule()
                } catch { logger.error("Deferred OCR cache update failed (\(AppErrorLog.summary(error), privacy: .public)): \(String(describing: error), privacy: .private)") }
            }
        }
        // A delayed cleanup must leave a newer draft and its pin intent alone.
        let pinFailed = writtenID == nil || writtenID == drafts.currentDraftID
            ? try completeNoteSave(job, saved: saved, pinOnSave: pinOnSave) : nil
        try await journal.remove(id: saved.captureID)
        Task.detached(priority: .utility) { await semantic.schedule() }
        if let pinFailed { await onNoteSaved?(saved, pinFailed) }
        return saved
    }

    /// Shared by interactive commits, shutdown retry and startup replay. Keep the
    /// journal identity until pin handling and matching-draft cleanup have completed.
    private func completeNoteSave(_ job: CaptureJob, saved: SavedCapture, pinOnSave: Bool?) throws -> Bool? {
        guard case .note(let text) = job.prepared.capture.content else { return nil }
        var pinFailed = false
        try drafts.completeSave(matching: job.noteDraft ?? text, pinOnSave: pinOnSave, folder: job.noteFolder) { intent in
            guard intent else { return }
            let noteID: String
            do { noteID = try (noteIDForPin ?? { try vault.noteID(for: $0) })(saved.destination.url) }
            catch {
                pinFailed = true
                logger.error("Couldn't resolve note to pin (\(AppErrorLog.summary(error), privacy: .public)): \(String(describing: error), privacy: .private)")
                return
            }
            do { try pins.set(noteID, pinned: true) }
            catch {
                pinFailed = true
                logger.error("Couldn't pin note (\(AppErrorLog.summary(error), privacy: .public)): \(String(describing: error), privacy: .private)")
            }
        }
        return pinFailed
    }

    @discardableResult
    func replayUnsaved() async -> Int {
        (try? await replayJournal()) ?? 0
    }

    @discardableResult
    func replayJournal(onNoteSaved: (@MainActor @Sendable (SavedCapture, Bool) -> Void)? = nil) async throws -> Int {
        var restored = 0
        do {
            try await recoverSessionIdentity()
            for url in try await journal.recordURLs() {
                do {
                    let job = try await journal.load(record: url)
                    // A missing image may have been recovered as OCR text. Persist that
                    // exact block before appending, including if cleanup later fails.
                    try await journal.store(job)
                    _ = try await commit(job, onNoteSaved: onNoteSaved)
                    restored += 1
                } catch {
                    logger.error("Journal replay failed for \(url.lastPathComponent, privacy: .private) (\(AppErrorLog.summary(error), privacy: .public)): \(String(describing: error), privacy: .private)")
                    if error is CaptureJournal.RecordError {
                        do { try await journal.quarantine(record: url) }
                        catch { logger.error("Journal quarantine failed (\(AppErrorLog.summary(error), privacy: .public)): \(String(describing: error), privacy: .private)") }
                    }
                }
            }
        } catch {
            logger.error("Journal read failed (\(AppErrorLog.summary(error), privacy: .public)): \(String(describing: error), privacy: .private)")
            throw error
        }
        logger.notice("Journal replay: restored=\(restored)")
        return restored
    }

    func sync() async { await monitor.sync() }

    private static func syncIndex(
        index: SearchIndex, semantic: SemanticIndexer, notePaths: Set<String>?, logger: Logger
    ) async -> (pending: Set<String>, targetedAssets: NoteAssetChanges?) {
        guard !Task.isCancelled else { return (notePaths ?? [], nil) }
        do {
            guard let notePaths else {
                let stats = try await index.sync()
                logger.notice("Index sync: scope=full added=\(stats.added) updated=\(stats.updated) removed=\(stats.removed) unchanged=\(stats.unchanged) skipped=\(stats.skipped)")
                await semantic.schedule()
                return ([], nil)
            }
            let result = try await index.sync(noteIDs: notePaths)
            let stats = result.stats
            let scope = result.fullScan ? "full-fallback" : "targeted"
            logger.notice("Index sync: scope=\(scope, privacy: .public) added=\(stats.added) updated=\(stats.updated) removed=\(stats.removed) unchanged=\(stats.unchanged) skipped=\(stats.skipped) pending=\(result.pendingNoteIDs.count)")
            await semantic.schedule()
            let targetedAssets = result.fullScan ? nil : NoteAssetChanges(
                referenced: result.referencedAssetPaths, newlyReferenced: result.newlyReferencedAssetPaths)
            return (result.pendingNoteIDs, targetedAssets)
        } catch {
            logger.error("Index sync failed (\(AppErrorLog.summary(error), privacy: .public)): \(String(describing: error), privacy: .private)")
            return (notePaths ?? [], nil)
        }
    }

    func backfill() async { await monitor.backfill() }

    private static func backfillAssets(vault: Vault, index: SearchIndex, semantic: SemanticIndexer,
                                      recheckingAssetPaths: Set<String>?, candidatePaths: Set<String>?,
                                      logger: Logger) async {
        do {
            for path in try await index.assetsMissingText(recheckingAssetPaths: recheckingAssetPaths,
                                                          limitingTo: candidatePaths) {
                guard !Task.isCancelled else { return }
                do {
                    let data = try assetData(path, vault: vault)
                    let fingerprint = SearchIndex.imageFingerprint(data)
                    let result = try await OCR.recognize(pngData: data)
                    guard !Task.isCancelled else { return }
                    try await index.setImageText(assetPath: path, text: result.text, fingerprint: fingerprint)
                } catch {
                    logger.error("OCR backfill failed for \(path, privacy: .private) (\(AppErrorLog.summary(error), privacy: .public)): \(String(describing: error), privacy: .private)")
                }
            }
            await semantic.schedule()
        } catch {
            logger.error("OCR backfill list failed (\(AppErrorLog.summary(error), privacy: .public)): \(String(describing: error), privacy: .private)")
        }
    }

    /// Where the capture lives now (it may have moved since the caller learned its note); `fallback` covers an unindexed capture.
    func noteURL(forCapture id: UUID, fallback: URL?) async -> URL? {
        if let path = try? await index.capture(id: id)?.notePath, let url = try? vault.noteLocation(forID: path).url { return url }
        return fallback
    }

    @concurrent
    func savedThought(forCapture id: UUID, inNoteAt url: URL) async throws -> String? {
        let noteID = try vault.noteID(for: url)
        guard let data = try vault.fileSnapshot(noteID: noteID)?.contents else { throw CocoaError(.fileReadNoSuchFile) }
        guard let contents = String(data: data, encoding: .utf8) else { throw CocoaError(.fileReadInapplicableStringEncoding) }
        let note = NoteParser.parse(contents: contents, notePath: url.path, titleFallback: "", calendar: calendar)
        return note.blocks.first { $0.captureID == id }?.thought
    }

    func setThought(_ text: String, forCapture id: UUID, inNoteAt url: URL, followIndex: Bool = true) async throws {
        try await recoverPendingRename(allowFileRename: false)
        let destination = followIndex ? await noteURL(forCapture: id, fallback: url) ?? url : url
        try await writer.setThought(text, forCapture: id, inNoteAt: destination, at: Date())
        do {
            try await index.reindex(note: destination)
            await semantic.schedule()
        } catch {
            logger.error("Thought saved; index update failed (\(AppErrorLog.summary(error), privacy: .public)): \(String(describing: error), privacy: .private)")
        }
    }

    @concurrent
    func assetData(_ path: String) async throws -> Data {
        try Self.assetData(path, vault: vault)
    }

    private static func assetData(_ path: String, vault: Vault) throws -> Data {
        guard let snapshot = try vault.fileSnapshot(relativePath: path), let contents = snapshot.contents else {
            throw CocoaError(.fileReadNoSuchFile)
        }
        return contents
    }

    static func assetURL(_ path: String, vault: Vault) throws -> URL {
        let url = vault.root.appendingPathComponent(path).standardizedFileURL.resolvingSymlinksInPath()
        guard !path.hasPrefix("/"), url.path.hasPrefix(vault.root.path + "/") else {
            throw CocoaError(.fileReadInvalidFileName)
        }
        return url
    }

    @concurrent
    func region(png: Data, context: FrontmostContext, id: UUID = UUID(), createdAt: Date = Date(),
                recognize: @escaping @Sendable (Data) async throws -> OCRResult = { try await OCR.recognize(pngData: $0) }) async -> PendingCapture {
        let recognition = Task.detached(priority: .userInitiated) { () -> OCRResult? in
            do { return try await recognize(png) }
            catch {
                logger.error("OCR failed; retaining image (\(AppErrorLog.summary(error), privacy: .public)): \(String(describing: error), privacy: .private)")
                return nil
            }
        }
        // Returns at the deadline without waiting for Vision to stop.
        guard let recognized = await withDeadline(.now + .milliseconds(1500), { await recognition.value }) else {
            return PendingCapture(id: id, createdAt: createdAt, trigger: .region, content: .image(png: png, ocr: nil),
                                  source: Self.source(context), subtitle: Self.imageSubtitle(), deferredOCR: recognition)
        }
        let result = recognized ?? OCRResult(text: "", lines: [], imageSize: .zero)
        let classification = CaptureClassifier.classify(result)
        logger.notice("Region classifier: decision=\(classification.decision.rawValue, privacy: .public) coverage=\(classification.metrics.textCoverage) confidence=\(classification.metrics.meanConfidence) lines=\(classification.metrics.lineCount)")
        let preview = Self.firstLine(result.text)
        return PendingCapture(
            id: id, createdAt: createdAt,
            trigger: .region,
            content: classification.decision == .text ? .text(result.text) : .image(png: png, ocr: recognized?.text),
            source: Self.source(context),
            subtitle: classification.decision == .text ? "Text · \(preview)" : Self.imageSubtitle(preview: preview)
        )
    }

    static func selection(text: String, context: FrontmostContext) -> PendingCapture {
        var captureSource = source(context)
        if let url = captureSource.url {
            captureSource.url = CaptureFormat.passageSourceURL(url, selectedText: text)
        }
        return PendingCapture(trigger: .selection, content: .text(text), source: captureSource, subtitle: firstLine(text))
    }

    static func source(_ context: FrontmostContext) -> CaptureSource {
        CaptureSource(appName: context.appName, windowTitle: context.windowTitle, url: context.url,
                      documentURL: context.documentURL, page: context.page)
    }

    static func imageSubtitle(preview: String? = nil) -> String {
        guard let preview, !preview.isEmpty else { return "Image" }
        return "Image · \(preview)"
    }

    static func firstLine(_ text: String) -> String {
        let line = text.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        return line.count > 100 ? String(line.prefix(99)) + "…" : line
    }
}
