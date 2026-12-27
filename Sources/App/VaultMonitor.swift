import Core
import Foundation

struct VaultRefreshRequest: Sendable {
    let notes: Bool
    /// `nil` runs a full note sync; a set re-reads only those note paths. Only meaningful when `notes` is true.
    let notePaths: Set<String>?
    let assets: Bool
    /// `nil` requests a full digest check; a set checks only those paths for
    /// same-size/same-mtime replacements. An empty set performs metadata checks.
    let recheckingAssetPaths: Set<String>?
}

/// Image paths touched by a targeted note pass, as reported by `SearchIndex.sync(noteIDs:)`.
struct NoteAssetChanges: Sendable {
    let referenced: Set<String>
    let newlyReferenced: Set<String>
}

/// Event-driven index and OCR work run on the utility actor task; no idle polling.
final class VaultMonitor: @unchecked Sendable {
    private let watcher: VaultWatcher
    private let refresh: VaultRefresh
    private let lock = NSLock()
    private var stopped = false

    init(
        vault: Vault,
        retryDelay: Duration = .milliseconds(250),
        operation: @escaping @Sendable (VaultRefreshRequest) async -> Set<String>
    ) {
        let refresh = VaultRefresh(retryDelay: retryDelay, operation: operation)
        self.refresh = refresh
        watcher = VaultWatcher(vault: vault) { [weak refresh] change in
            Task.detached(priority: .utility) { await refresh?.changed(change) }
        }
    }

    var isRunning: Bool { lock.withLock { !stopped && watcher.isRunning } }

    func start() {
        lock.withLock {
            guard !stopped else { return }
            watcher.start()
        }
    }

    /// Permanent for this pipeline, so a late launch sync cannot restart a terminating app.
    func stop() {
        lock.withLock {
            stopped = true
            watcher.stop()
        }
        Task.detached(priority: .utility) { [refresh] in await refresh.stop() }
    }

    func sync() async { await refresh.run(notes: true, assets: false) }
    func backfill() async { await refresh.run(notes: false, assets: true, fullAssetValidation: true) }

    func setExternalRegistryErrorHandler(
        _ handler: @escaping @Sendable (ExternalNoteRegistryError) -> Void
    ) async {
        await refresh.setExternalRegistryErrorHandler(handler)
    }

    func setExternalRegistryRecoveryHandler(_ handler: @escaping @Sendable () -> Void) async {
        await refresh.setExternalRegistryRecoveryHandler(handler)
    }

    func setNotesRefreshedHandler(_ handler: @escaping @Sendable (Set<String>?) -> Void) async {
        await refresh.setNotesRefreshedHandler(handler)
    }

    func refreshExternalRoots() {
        lock.withLock {
            guard !stopped else { return }
            watcher.refreshExternalRoots()
        }
    }

    /// Changes confined to known asset paths recheck only those paths; anything else rehashes every asset.
    static func needsFullAssetValidation(for change: VaultChange) -> Bool {
        let pathsAreKnownAssets = change.assetsChanged.allSatisfy(Vault.isAssetPath)
        return change.needsFullSync || (!change.assetsChanged.isEmpty && !pathsAreKnownAssets)
    }

    /// Canonicalizes the asset directory spelling so rechecks match the lowercase index keys.
    static func recheckAssetPaths(for change: VaultChange) -> Set<String> {
        Set(change.assetsChanged.map { path -> String in
            guard Vault.isAssetPath(path), let separator = path.firstIndex(of: "/") else { return path }
            return Vault.assetsDirectoryName + String(path[separator...])
        })
    }

    /// A targeted note pass widens validation to the images those notes reference, so a
    /// full note sync or a failed targeted pass keeps only the explicit recheck set.
    static func assetValidationScope(
        recheckingAssetPaths: Set<String>?,
        notesRan: Bool,
        targetedNoteAssets: NoteAssetChanges?
    ) -> (recheck: Set<String>?, candidates: Set<String>?) {
        guard let recheck = recheckingAssetPaths else { return (nil, nil) }
        guard notesRan else { return (recheck, recheck) }
        guard let targeted = targetedNoteAssets else { return (recheck, nil) }
        return (recheck.union(targeted.newlyReferenced), recheck.union(targeted.referenced))
    }
}

/// Accumulates note and asset work between passes. Kept out of the actor so the scoping rules are testable.
struct VaultRefreshQueue {
    static let maxNoteRetries = 5

    private var notesDirty = false
    private var fullNoteSync = false
    private var notePaths = Set<String>()
    private var assetsDirty = false
    private var fullAssetValidation = false
    private var changedAssetPaths = Set<String>()
    private var retryAttempts: [String: Int] = [:]

    var hasWork: Bool { notesDirty || assetsDirty }

    mutating func add(_ change: VaultChange) {
        // Registry recovery cannot be scoped to changed paths.
        let fullNotes = change.needsFullSync || change.externalRegistryRecovered
        let notes = fullNotes || !change.notesChanged.isEmpty
        // A new/edited note can introduce an image reference that also needs OCR.
        add(notes: notes,
            fullNotes: fullNotes,
            notePaths: change.notesChanged,
            assets: change.needsFullSync || notes || !change.assetsChanged.isEmpty,
            fullAssetValidation: VaultMonitor.needsFullAssetValidation(for: change),
            changedAssetPaths: VaultMonitor.recheckAssetPaths(for: change))
    }

    mutating func add(
        notes: Bool,
        fullNotes: Bool,
        notePaths: Set<String>,
        assets: Bool,
        fullAssetValidation: Bool,
        changedAssetPaths: Set<String>
    ) {
        notesDirty = notesDirty || notes
        if notes {
            if fullNotes {
                fullNoteSync = true
                self.notePaths.removeAll()
            } else if !fullNoteSync {
                self.notePaths.formUnion(notePaths)
            }
        }
        assetsDirty = assetsDirty || assets
        if assets {
            self.fullAssetValidation = self.fullAssetValidation || fullAssetValidation
            if !self.fullAssetValidation { self.changedAssetPaths.formUnion(changedAssetPaths) }
        }
    }

    mutating func take() -> VaultRefreshRequest {
        let request = VaultRefreshRequest(
            notes: notesDirty,
            notePaths: notesDirty && !fullNoteSync ? notePaths : nil,
            assets: assetsDirty,
            recheckingAssetPaths: fullAssetValidation ? nil : changedAssetPaths)
        resetDirtyState()
        return request
    }

    /// Returns the note paths to re-request. A path still mid-write past the cap is dropped here
    /// and a full note sync is queued instead, which re-reads it with full-scan rules.
    mutating func finish(_ request: VaultRefreshRequest, pendingNotePaths: Set<String>) -> Set<String> {
        guard request.notes else { return [] }
        if let paths = request.notePaths {
            for path in paths where !pendingNotePaths.contains(path) {
                retryAttempts[path] = nil
            }
        } else {
            retryAttempts.removeAll()
        }
        var retry = Set<String>()
        var exhausted = false
        for path in pendingNotePaths {
            let attempts = (retryAttempts[path] ?? 0) + 1
            if attempts > Self.maxNoteRetries {
                retryAttempts[path] = nil
                exhausted = true
            } else {
                retryAttempts[path] = attempts
                retry.insert(path)
            }
        }
        if exhausted {
            add(notes: true, fullNotes: true, notePaths: [], assets: true,
                fullAssetValidation: false, changedAssetPaths: [])
        }
        return retry
    }

    mutating func clear() {
        resetDirtyState()
        retryAttempts.removeAll()
    }

    private mutating func resetDirtyState() {
        notesDirty = false
        fullNoteSync = false
        notePaths.removeAll()
        assetsDirty = false
        fullAssetValidation = false
        changedAssetPaths.removeAll()
    }
}

private actor VaultRefresh {
    private let retryDelay: Duration
    private let operation: @Sendable (VaultRefreshRequest) async -> Set<String>
    private var externalRegistryErrorHandler: (@Sendable (ExternalNoteRegistryError) -> Void)?
    private var externalRegistryRecoveryHandler: (@Sendable () -> Void)?
    private var notesRefreshedHandler: (@Sendable (Set<String>?) -> Void)?
    private var worker: Task<Void, Never>?
    private var queue = VaultRefreshQueue()
    private var stopped = false

    init(retryDelay: Duration, operation: @escaping @Sendable (VaultRefreshRequest) async -> Set<String>) {
        self.retryDelay = retryDelay
        self.operation = operation
    }

    func setExternalRegistryErrorHandler(
        _ handler: @escaping @Sendable (ExternalNoteRegistryError) -> Void
    ) {
        externalRegistryErrorHandler = handler
    }

    func setExternalRegistryRecoveryHandler(_ handler: @escaping @Sendable () -> Void) {
        externalRegistryRecoveryHandler = handler
    }

    func setNotesRefreshedHandler(_ handler: @escaping @Sendable (Set<String>?) -> Void) {
        notesRefreshedHandler = handler
    }

    func changed(_ change: VaultChange) {
        if let error = change.externalRegistryError {
            externalRegistryErrorHandler?(error)
        }
        if change.externalRegistryRecovered {
            externalRegistryRecoveryHandler?()
        }
        guard !stopped else { return }
        queue.add(change)
        startWorker()
    }

    func run(notes: Bool, assets: Bool, fullAssetValidation: Bool = false) async {
        if !stopped {
            // Explicit syncs are always full, so launch and fallback callers never depend on note paths.
            queue.add(notes: notes, fullNotes: notes, notePaths: [], assets: assets,
                      fullAssetValidation: fullAssetValidation, changedAssetPaths: [])
            startWorker()
        }
        await worker?.value
    }

    private func retryNotes(_ paths: Set<String>) {
        guard !stopped else { return }
        queue.add(notes: true, fullNotes: false, notePaths: paths, assets: true,
                  fullAssetValidation: false, changedAssetPaths: [])
        startWorker()
    }

    private func startWorker() {
        guard worker == nil else { return }
        worker = Task.detached(priority: .utility) { [self] in await drain() }
    }

    private func drain() async {
        while !stopped, !Task.isCancelled, queue.hasWork {
            let request = queue.take()
            let pending = await operation(request)
            if !stopped, request.notes { notesRefreshedHandler?(request.notePaths) }
            let retry = queue.finish(request, pendingNotePaths: pending)
            if !retry.isEmpty { scheduleRetry(retry) }
            // Changes received during the await merge into one additional pass.
        }
        worker = nil
    }

    /// Pauses before re-requesting mid-write notes so the writer has time to finish.
    private func scheduleRetry(_ paths: Set<String>) {
        let delay = retryDelay
        Task.detached(priority: .utility) { [self] in
            try? await Task.sleep(for: delay)
            await retryNotes(paths)
        }
    }

    func stop() {
        stopped = true
        queue.clear()
        worker?.cancel()
    }
}
