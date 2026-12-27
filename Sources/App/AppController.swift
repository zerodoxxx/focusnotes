import AppKit
import CaptureKit
import Core
import Foundation
import OverlayKit
import os

enum AppErrorLog {
    /// A public diagnostic that excludes localized descriptions and associated values.
    static func summary(_ error: Error) -> String {
        "\(String(reflecting: type(of: error))) code=\((error as NSError).code)"
    }
}

private extension NoteKind {
    var pickerLabel: String { self == .session ? "Session" : "Note" }
    var pickerSymbol: String { self == .session ? "record.circle" : "doc.text" }
}

@MainActor
final class ApplicationDelegate: NSObject, NSApplicationDelegate {
    private var controller: AppController?
    private var terminationRequested = false
    private let relaunchLifecycle = RelaunchLifecycle(launch: { ApplicationDelegate.launchRelaunchHelper() })

    func applicationDidFinishLaunching(_ notification: Notification) {
        Task {
            do {
                let home = FileManager.default.homeDirectoryForCurrentUser
                let base = home.appendingPathComponent("Library/Application Support").appendingPathComponent(AppInfo.bundleIdentifier, isDirectory: true)
                // Claim existing state before setup or recovery can select a different folder.
                _ = try NotesFolder.stateDirectory(for: NotesFolder.configuredRoot(), base: base)
                guard let root = NotesFolder.startupRoot() else { NSApp.terminate(nil); return }
                let state = try NotesFolder.stateDirectory(for: root, base: base)
                let pipeline = try await CapturePipeline.open(vaultRoot: root, stateDirectory: state, calendar: .current,
                                                            modelsDirectory: base.appendingPathComponent("models", isDirectory: true))
                let controller = AppController(pipeline: pipeline)
                connectRelaunchHandler(to: controller)
                self.controller = controller
                await controller.start()
            } catch {
                Logger(subsystem: AppInfo.bundleIdentifier, category: "startup")
                    .error("Startup failed (\(AppErrorLog.summary(error), privacy: .public)): \(String(describing: error), privacy: .private)")
                NSApp.terminate(nil)
            }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        relaunchLifecycle.applicationWillTerminate()
    }

    private func connectRelaunchHandler(to controller: AppController) {
        controller.onRelaunchRequested = { [weak self] in self?.requestRelaunch() }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let controller else { return .terminateNow }
        guard !terminationRequested else { return .terminateLater }
        terminationRequested = true
        let shutdown = controller.beginTermination()
        Task {
            let shouldTerminate = await shutdown.value
            if !shouldTerminate {
                relaunchLifecycle.terminationWasVetoed()
                terminationRequested = false
            }
            sender.reply(toApplicationShouldTerminate: shouldTerminate)
        }
        return .terminateLater
    }

    private func requestRelaunch() {
        relaunchLifecycle.request()
        NSApp.terminate(nil)
    }

    private static func launchRelaunchHelper() {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = [
            "-c",
            "parent_pid=\"$1\"; app_path=\"$2\"; while /bin/kill -0 \"$parent_pid\" 2>/dev/null; do /bin/sleep 0.1; done; exec /usr/bin/open -n \"$app_path\"",
            "relaunch-helper",
            String(ProcessInfo.processInfo.processIdentifier),
            Bundle.main.bundlePath,
        ]
        do { try process.run() } catch {
            Logger(subsystem: AppInfo.bundleIdentifier, category: "startup")
                .error("Relaunch helper failed to launch (\(AppErrorLog.summary(error), privacy: .public))")
        }
    }
}

/// Holds a relaunch request until AppKit confirms the app is actually terminating.
@MainActor
final class RelaunchLifecycle {
    private let launch: @MainActor () -> Void
    private var isRequested = false

    init(launch: @escaping @MainActor () -> Void) {
        self.launch = launch
    }

    func request() {
        isRequested = true
    }

    func terminationWasVetoed() {
        isRequested = false
    }

    func applicationWillTerminate() {
        guard isRequested else { return }
        isRequested = false
        launch()
    }
}

@MainActor
final class AppController: NSObject, NSMenuDelegate, NSMenuItemValidation {
    let pipeline: CapturePipeline
    let presentsUI: Bool
    private let onToast: ((Toast) -> Void)?
    private let logger = Logger(subsystem: AppInfo.bundleIdentifier, category: "app")
    private let hotkeys = HotkeyCenter()
    private let toast = ToastController()
    private var input: InputPanelController?
    private var search: SearchPanelController?
    private var review: (panel: SessionReviewPanel, model: SessionReview)?
    private var reviewChangeTask: Task<Void, Never>?
    private var reviewRevision = 0
    private var editor: NoteEditorPanel?
    // Not closed by closePanels(): captures and session changes continue while a thought is open.
    private let thoughtEditor = ThoughtEditorPanel()
    private var thoughtIdentity: ThoughtComposer.Identity?
    private var thoughtOpenGeneration = 0
    private var deferredThoughtWarning: String?
    private lazy var thoughts = ThoughtComposer { [pipeline] text, captureID, note in
        try await pipeline.setThought(text, forCapture: captureID, inNoteAt: note)
    }
    private var pendingThoughtSaves: [UUID: Task<Void, Never>] = [:]
    private var inputCloseWaiters: [CheckedContinuation<Void, Never>] = []
    private var searchCloseWaiters: [CheckedContinuation<Void, Never>] = []
    let captures: CaptureCommitQueue
    private var pendingToastID: UUID?
    private var retryWarningShown = false
    private var isChoosingDestination = false
    private var acquisitionTask: Task<Void, Never>?
    private var acquisitionGeneration = 0
    private var acquisitionFallback: PendingCapture?
    private var acquisitionOutsideSession = false
    private var isTerminating = false
    private var shutdownFinished = false
    private var shutdownDeadline: ContinuousClock.Instant?
    private var shutdownTask: Task<Bool, Never>?
    private enum PendingRecovery {
        case none, startupJournal, sessionIdentity
    }
    private var pendingRecovery: PendingRecovery = .none
    private var startupRecoveryArmed = false
    private var recoveryTask: Task<Int, Error>?
    private var startupIndexTask: Task<Void, Never>?
    private(set) var acquisitionInProgress = false
    private var actionTail: Task<Void, Never>?
    private var actionGeneration = 0
    private var activeSession: Session?
    private var statusItem: NSStatusItem?
    private var shortcutItems: [(item: NSMenuItem, hotkey: Hotkey)] = []
    private var hotkeyFailures: [Hotkey: HotkeyError] = [:]
    private var shortcutStatusItem: NSMenuItem?
    private var retryShortcutsItem: NSMenuItem?
    private var folderShortcuts: [FolderShortcut] = []
    private var folderShortcutsPanel: FolderShortcutsPanel?
    private var folderShortcutsMenu: NSMenu?
    private var recordingShortcut = false
    private var folderShortcutStore: FolderShortcutStore { pipeline.folderShortcuts }
    private var sessionItem: NSMenuItem?
    private var reviewCurrentItem: NSMenuItem?
    /// Kept in memory: Move Last Capture… targets the capture saved in this launch, so it is not persisted.
    private var lastCapture: (id: UUID, destination: Destination)?
    private var accessibilityItem: NSMenuItem?
    private var screenRecordingItem: NSMenuItem?
    private var semanticModels: SemanticModelsMenu?
    private var powerMonitor: PowerMonitor?
    private var reportedExternalRegistryWarnings = Set<String>()
    private var menuTracking = false
    private var menuAction: (@MainActor () -> Void)?
    private var requestedScreenCapture = false
    private let permissionGuide = PermissionGuide()
    private var appUpdater: AppUpdater?
    var onRelaunchRequested: (() -> Void)?

    init(pipeline: CapturePipeline, presentsUI: Bool = true, onToast: ((Toast) -> Void)? = nil) {
        self.pipeline = pipeline
        self.presentsUI = presentsUI
        self.onToast = onToast
        captures = CaptureCommitQueue(pipeline: pipeline)
        super.init()
        captures.host = self
        permissionGuide.onGranted = { [weak self] _ in self?.refreshStatus() }
        permissionGuide.onRelaunch = { [weak self] in self?.onRelaunchRequested?() }
        toast.onExpire = { [weak self] in
            guard let self, self.pendingToastID == self.captures.pending?.id else { return }
            _ = self.captures.commitPending()
        }
    }

    @discardableResult
    func start() async -> Int {
        let pipeline = pipeline
        if !startupRecoveryArmed {
            startupRecoveryArmed = true
            if let recoveryTask { _ = try? await recoveryTask.value }
            pendingRecovery = .startupJournal
        }
        let restored = (try? await recoverIfNeeded()) ?? 0
        activeSession = await pipeline.currentSession()
        guard !isTerminating else { return restored }
        if presentsUI {
            do { folderShortcuts = try folderShortcutStore.load() }
            catch { report(error, title: "Couldn't load folder shortcuts") }
            registerHotkeys()
            installStatusItem()
            // The guide replaces the system AX prompt, and only the first launch ever shows it.
            let guideKey = OnboardingDefaults.accessibilityGuideShown
            if !CapturePermissions.accessibilityTrusted, !UserDefaults.standard.bool(forKey: guideKey) {
                UserDefaults.standard.set(true, forKey: guideKey)
                permissionGuide.show(for: .accessibility)
            }
        }
        await pipeline.monitor.setExternalRegistryErrorHandler { [weak self] error in
            Task { @MainActor [weak self] in
                self?.reportExternalRegistryProblem(error, forSave: false)
            }
        }
        await pipeline.monitor.setExternalRegistryRecoveryHandler { [weak self] in
            Task { @MainActor [weak self] in
                self?.reportedExternalRegistryWarnings.removeAll()
            }
        }
        await pipeline.monitor.setNotesRefreshedHandler { [weak self] paths in
            Task { @MainActor [weak self] in self?.checkReviewChanges(in: paths) }
        }
        // Quit may have begun during the awaits above. It stops the monitor and cancels
        // startupIndexTask, which is not set yet, so the initial scan must not start now.
        guard !isTerminating else { return restored }
        do {
            try pipeline.vault.validateExternalNoteRegistry()
        } catch {
            reportExternalRegistryProblem(error, forSave: false)
        }
        let indexing = Task.detached(priority: .utility) {
            // Observe first: events received during the initial scan queue another pass.
            pipeline.monitor.start()
            await pipeline.sync()
            guard !Task.isCancelled else { return }
            await pipeline.backfill()
        }
        startupIndexTask = indexing
        if !presentsUI { await indexing.value }
        logger.notice("Ready: vault=\(pipeline.vault.root.path, privacy: .private) session=\(self.activeSession?.name ?? "none", privacy: .private)")
        return restored
    }

    /// Share pending recovery among callers; never replay live capture journal entries.
    private func recoverIfNeeded() async throws -> Int {
        if let recoveryTask { return try await recoveryTask.value }
        let recovery = pendingRecovery
        guard recovery != .none else { return 0 }
        let pipeline = pipeline
        let task = Task { [self] in
            defer { recoveryTask = nil }
            let restored: Int
            switch recovery {
            case .startupJournal:
                restored = try await pipeline.replayJournal { [weak self] saved, pinFailed in
                    self?.showNoteSaveFeedback(saved, pinFailed: pinFailed)
                }
            case .sessionIdentity:
                try await pipeline.recoverSessionIdentity()
                restored = 0
            case .none:
                return 0
            }
            pendingRecovery = .none
            return restored
        }
        recoveryTask = task
        return try await task.value
    }

    private func prepareForWrites() async throws {
        try Task.checkCancellation()
        _ = try await recoverIfNeeded()
        try Task.checkCancellation()
    }

    private func registerHotkeys(showFailures: Bool = true) {
        hotkeys.unregisterAll()
        guard !isTerminating, !recordingShortcut else { return }
        hotkeyFailures.removeAll()
        var bindings: [(Hotkey, @MainActor @Sendable () -> Void)] = [
            (.captureSelection, { [weak self] in self?.capture(.selection) }),
            (.captureRegion, { [weak self] in self?.capture(.region) }),
            (.captureSelectionOutsideSession, { [weak self] in self?.capture(.selection, outsideSession: true) }),
            (.captureRegionOutsideSession, { [weak self] in self?.capture(.region, outsideSession: true) }),
            (.search, { [weak self] in self?.openSearch() }),
            (.toggleSession, { [weak self] in self?.toggleSession() }),
            (.writeNote, { [weak self] in self?.openNoteEditor() }),
            (.writeNoteOutsideSession, { [weak self] in self?.openNoteEditor(outsideSession: true) }),
            (.addSubheading, { [weak self] in self?.openSubheading() }),
            (.openLibrary, { [weak self] in self?.openNotesFolder() })
        ]
        for binding in folderShortcuts {
            bindings.append((binding.hotkey, { [weak self] in self?.runFolderShortcut(binding) }))
        }
        for (offset, binding) in bindings.enumerated() {
            switch hotkeys.register(binding.0, id: UInt32(offset + 1), handler: binding.1) {
            case .success:
                logger.notice("Hotkey \(binding.0.displayString, privacy: .public): registered")
            case .failure(let error):
                hotkeyFailures[binding.0] = error
                logger.error("Hotkey \(binding.0.displayString, privacy: .public) failed (\(AppErrorLog.summary(error), privacy: .public)): \(String(describing: error), privacy: .private)")
            }
        }
        refreshShortcutStatus()
        if showFailures, !hotkeyFailures.isEmpty {
            showToast(Toast(style: .warning, title: "Some keyboard shortcuts are unavailable",
                            subtitle: "Use the menu bar commands, then choose Retry Shortcuts", duration: 6))
        }
    }

    private func openFolderShortcuts() {
        guard !isTerminating else { return }
        if let folderShortcutsPanel { folderShortcutsPanel.show(); return }
        do {
            // Never overwrite an unreadable or newer settings file with an empty list.
            let saved = try folderShortcutStore.load()
            let panel = FolderShortcutsPanel(bindings: saved, failures: hotkeyFailures,
                onSave: { [weak self] proposed in try self?.saveFolderShortcuts(proposed) },
                onRecordingChanged: { [weak self] recording in
                    guard let self else { return }
                    self.recordingShortcut = recording
                    self.registerHotkeys(showFailures: false)
                }, onClose: { [weak self] in self?.folderShortcutsPanel = nil })
            folderShortcutsPanel = panel
            panel.show()
        } catch { report(error, title: "Couldn't open folder shortcuts") }
    }

    private func saveFolderShortcuts(_ proposed: [FolderShortcut]) throws {
        try FolderShortcutStore.validate(proposed)
        let previous = folderShortcuts
        folderShortcuts = proposed
        registerHotkeys(showFailures: false)
        do {
            for binding in proposed where hotkeyFailures[binding.hotkey] != nil {
                throw FolderShortcutValidationError(message: "\(binding.hotkey.displayString) is unavailable. Release it in the other app or record another shortcut.")
            }
            try folderShortcutStore.save(proposed)
        } catch {
            folderShortcuts = previous
            registerHotkeys(showFailures: false)
            throw error
        }
        rebuildFolderShortcutsMenu()
    }

    func runFolderShortcut(_ binding: FolderShortcut) {
        guard !isTerminating else { return }
        do {
            let folder = try NoteFolder(rawValue: binding.folder)
            switch binding.action {
            case .quickNote: openNoteEditor(folder: folder)
            case .startSession:
                enqueueAfterPanelsClose { controller in
                    let suggestions = await controller.suggestionSnapshot(sessionsOnly: true)
                        .filter { Self.sessionPath($0.path, isIn: folder) }
                    guard await controller.waitForAcquisition() else { return }
                    controller.presentInput(placeholder: Self.sessionNamePlaceholder, title: "Start Session",
                        secondary: "In \(folder.sessionsRelativePath)", suggestions: suggestions,
                        suggestionValue: { Self.slashPath($0.path) },
                        onSubmit: { [weak controller] name in
                            guard !NoteTitle.cleanTitle(name).isEmpty else { return }
                            controller?.enqueue(runsDuringQuit: true) { controller in
                                _ = controller.captures.commitPending()
                                await controller.captures.waitForCommits()
                                do {
                                    if let selected = suggestions.first(where: { Self.slashPath($0.path) == name }) {
                                        _ = try await controller.resumeSession(SessionCandidate(name: selected.title,
                                            notePath: selected.path, modifiedAt: selected.modified))
                                    } else {
                                        _ = try await controller.startFolderSession(name: name, in: folder)
                                    }
                                }
                                catch SessionStoreError.ambiguous(let candidates) {
                                    if controller.isTerminating { controller.logger.warning("Session name was ambiguous during quit; not started") }
                                    else if await controller.waitForAcquisition() {
                                        controller.presentSessionCandidates(candidates.filter { Self.sessionPath($0.notePath, isIn: folder) })
                                    }
                                } catch { controller.report(error, title: "Couldn't start folder session") }
                            }
                        }, onCancel: {})
                }
            }
        } catch { report(error, title: "Couldn't use folder shortcut") }
    }

    @discardableResult
    func startFolderSession(name: String, in folder: NoteFolder) async throws -> Session {
        guard !NoteTitle.cleanTitle(name).isEmpty else { throw NotePathNameError.emptyPath }
        try await prepareForWrites()
        let session = try await pipeline.startSession(name: name, in: folder)
        return try await activateSession(session)
    }

    static func sessionPath(_ path: String, isIn folder: NoteFolder) -> Bool {
        let parent = (path as NSString).deletingLastPathComponent
        return parent.caseInsensitiveCompare(folder.sessionsRelativePath) == .orderedSame
    }

    /// UI commands run in order, while their context is snapshotted at hotkey/menu entry.
    /// `runsDuringQuit` keeps an already-queued user submission alive into the shutdown drain
    /// (until its deadline); new submissions are still refused once termination begins.
    private func enqueue(runsDuringQuit: Bool = false, _ action: @escaping @MainActor (AppController) async -> Void) {
        guard !isTerminating else { return }
        let previous = actionTail
        actionGeneration += 1
        let generation = actionGeneration
        actionTail = Task { [weak self] in
            await previous?.value
            guard let self else { return }
            // `shutdownFinished` flips only when the timeout task runs, so also compare the clock.
            let quitWindowOpen = !self.shutdownFinished && self.shutdownDeadline.map { ContinuousClock.now < $0 } == true
            guard !self.isTerminating || (runsDuringQuit && quitWindowOpen) else { return }
            await action(self)
            if self.actionGeneration == generation { self.actionTail = nil }
        }
    }

    private func enqueueAfterPanelsClose(_ body: @escaping @MainActor (AppController) async -> Void) {
        enqueue { controller in
            await controller.drainCaptures()
            guard await controller.closePanels() else { return }
            await controller.captures.waitForCommits()
            guard !controller.isTerminating else { return }
            await body(controller)
        }
    }

    func capture(_ trigger: CaptureTrigger, outsideSession: Bool = false, fromHotkey: Bool = true, context suppliedContext: FrontmostContext? = nil) {
        guard !isTerminating, !acquisitionInProgress else { return }
        let context = suppliedContext ?? FrontmostContext.capture()
        guard context.processIdentifier != ProcessInfo.processInfo.processIdentifier else { return }
        if !outsideSession, fromHotkey, let pending = captures.pending, pending.trigger == trigger, pendingToastID == pending.id, toast.isVisible {
            showTitlePicker(for: pending.id)
            return
        }
        if !outsideSession, fromHotkey, captures.needsRetryChoice, retryWarningShown, toast.isVisible, let pending = captures.pending, pending.trigger == trigger {
            showTitlePicker(for: pending.id)
            return
        }
        _ = captures.commitPending()
        beginAcquisition(outsideSession: outsideSession) { [self] in
            guard await closePanels(keepingReview: true) else { return nil }
            guard !Task.isCancelled else { return nil }
            let reading = review?.panel
            reading?.setTemporarilyHidden(true)
            defer { reading?.setTemporarilyHidden(false, below: thoughtEditor) }
            switch trigger {
            case .selection:
                if let supplied = acquiredSelectionForChecks { return supplied }
                switch await SelectionReader.read(context: context) {
                case .success(let capture):
                    return CapturePipeline.selection(text: capture.text, context: capture.context)
                case .failure(let error): selectionFailed(error)
                }
            case .region:
                do {
                    switch try await RegionCapturer.capture(context: context) {
                    case .captured(let capture):
                        let fallback = PendingCapture(trigger: .region, content: .image(png: capture.pngData, ocr: nil),
                                                      source: CapturePipeline.source(capture.context), subtitle: CapturePipeline.imageSubtitle())
                        recordAcquiredImage(fallback)
                        return fallback
                    case .cancelled: break
                    case .permissionNeeded:
                        if !requestedScreenCapture, !isTerminating {
                            requestedScreenCapture = true
                            permissionGuide.show(for: .screenCapture)
                        }
                        showToast(Toast(style: .warning, title: "Allow Screen Recording to capture areas",
                                                   subtitle: Self.permissionsHint))
                    }
                } catch {
                    report(error, title: "Couldn't capture area")
                }
            }
            return nil
        } postprocess: { [pipeline] acquired in
            guard case .image(let png, _) = acquired.content else { return acquired }
            return await pipeline.region(png: png, context: context, id: acquired.id, createdAt: acquired.createdAt)
        }
    }

    @discardableResult
    func beginAcquisition(outsideSession: Bool = false, _ operation: @escaping @MainActor () async -> PendingCapture?,
                          postprocess: (@Sendable (PendingCapture) async -> PendingCapture)? = nil) -> Bool {
        guard !isTerminating, !acquisitionInProgress else { return false }
        acquisitionInProgress = true
        acquisitionOutsideSession = outsideSession
        acquisitionGeneration += 1
        let generation = acquisitionGeneration
        let recoveryWasPending = pendingRecovery != .none
        acquisitionTask = Task { [self] in
            var mayAcquire = true
            if recoveryWasPending || pendingRecovery != .none {
                do { try await prepareForWrites() }
                catch {
                    mayAcquire = false
                    if !isTerminating, !Task.isCancelled {
                        let warning = Toast(style: .warning, title: "No capture was made",
                                            subtitle: "Check access to your notes and try again.")
                        onToast?(warning)
                        presentToast(warning)
                    }
                }
                if acquisitionGeneration != generation || isTerminating || Task.isCancelled {
                    mayAcquire = false
                }
            }
            let result: PendingCapture?
            if mayAcquire { result = await operation() }
            else { result = nil }
            guard acquisitionGeneration == generation, !shutdownFinished else { return }
            acquisitionFallback = nil
            acquisitionInProgress = false
            acquisitionTask = nil
            guard let result else { return }
            captures.journalAcquisition(result, outsideSession: outsideSession)
            let processed = Task { await postprocess?(result) ?? result }
            captures.enqueueProcessed(processed, outsideSession: outsideSession)
        }
        return true
    }

    func recordAcquiredImage(_ capture: PendingCapture) {
        acquisitionFallback = capture
        if isTerminating { captures.journalAcquisition(capture, outsideSession: acquisitionOutsideSession) }
    }

    private func selectionFailed(_ failure: SelectionFailure) {
        let warning: Toast
        switch failure {
        case .noSelection:
            warning = Toast(style: .warning, title: "No text selected", subtitle: "Select text first, or use ⌥⇧S for an area")
        case .secureInput:
            warning = Toast(style: .warning, title: "Can't capture from secure fields")
        case .accessibilityNotTrusted:
            warning = Toast(style: .warning, title: "Allow Accessibility to capture text", subtitle: Self.permissionsHint)
        case .ownApp: return
        }
        showToast(warning)
    }

    /// A selection capture can send ⌘C after closing panels, and a panel shown meanwhile would
    /// take it. Queued UI calls this after its last other await, right before presenting.
    /// Returns false once quitting.
    private func waitForAcquisition() async -> Bool {
        while acquisitionInProgress, !isTerminating, let acquisition = acquisitionTask { await acquisition.value }
        return !isTerminating
    }

    func drainCaptures() async {
        // Acquisition assigns the destination during staging. Drain it before
        // ending or starting a session so the active session cannot change first.
        let acquisition = acquisitionTask
        await acquisition?.value
        await captures.drain()
    }

    /// Quit waits at most this long for pending saves.
    static let quitDrainBudget: Duration = .seconds(5)

    /// Keep the main actor running while acquisitions and journaled writes drain.
    func beginTermination(timeout: Duration = AppController.quitDrainBudget) -> Task<Bool, Never> {
        if let shutdownTask { return shutdownTask }
        // A failed final draft write must leave the app and its services usable for retry.
        editor?.dismiss()
        guard editor?.isVisible != true else { return Task { false } }
        let deadline = ContinuousClock.now.advanced(by: timeout)
        shutdownDeadline = deadline
        isTerminating = true
        captures.beginQuit()
        folderShortcutsPanel?.close()
        permissionGuide.dismiss()
        startupIndexTask?.cancel()
        pipeline.monitor.stop()
        powerMonitor?.stop()
        powerMonitor = nil
        hotkeys.unregisterAll()
        // Interactive dismissal is synchronous; cancel commits the pending default first.
        input?.dismiss()
        search?.dismiss()
        review?.panel.dismiss()
        _ = captures.commitPending()
        let pipeline = pipeline
        // OCR already owns pixels. Keep those pixels in a fixed-destination recovery
        // record while waiting, so a deadline cannot discard an unfinished OCR result.
        if let fallback = acquisitionFallback {
            captures.journalAcquisition(fallback, outsideSession: acquisitionOutsideSession)
        }
        let acquisition = acquisitionTask
        let actions = actionTail
        let recovery = recoveryTask
        let thoughtSaves = Array(pendingThoughtSaves.values)
        semanticModels?.cancelDownload()
        let drain = Task { [self] in
            await pipeline.semantic.stop()
            _ = try? await recovery?.value
            await acquisition?.value
            await captures.waitForProcessing()
            await actions?.value
            await captures.drainForQuit()
            onThoughtDrainForChecks?()
            for save in thoughtSaves { await save.value }
        }
        let task = Task { [self] in
            let completed = await waitForShutdown(drain, until: deadline)
            shutdownFinished = true
            captures.close()
            if !completed {
                acquisitionGeneration += 1
                acquisitionTask?.cancel()
                drain.cancel()
                logger.warning("Shutdown reached its deadline; prepared captures remain in the recovery journal")
            }
            return true
        }
        shutdownTask = task
        return task
    }

    private func showTitlePicker(for id: UUID) {
        let outsideSession = captures.pendingOutsideSession
        pendingToastID = nil
        toast.dismiss(expire: false)
        enqueue { controller in
            guard await controller.closePanels() else { controller.settleBlockedPicker(id); return }
            guard controller.captures.isPending(id) else { return }
            let suggestions = await controller.suggestionSnapshot(sessionsOnly: false)
            guard await controller.waitForAcquisition(), controller.captures.isPending(id) else { return }
            // A picked suggestion names one exact note. Title routing only matches root notes, so a nested
            // or HOME note must be saved by destination, not by its title.
            controller.presentInput(placeholder: "Add to note…", suggestions: suggestions, suggestionValue: { $0.path },
                                    onAccept: { [weak controller] text in
                guard let controller, controller.captures.isPending(id) else { return }
                guard let picked = suggestions.first(where: { $0.path == text }) else {
                    _ = controller.captures.commitPending(noteTitle: text, announce: true)
                    return
                }
                // A note removed since the picker opened fails to resolve and keeps the capture.
                _ = controller.captures.commitPending(pick: NotePick(noteID: picked.path, title: picked.title, kind: picked.kind),
                                                      announce: true)
            }, onSubmit: { _ in }, onCancel: { [weak controller] in
                controller?.settleUnchosenCapture(id, announce: outsideSession)
            })
        }
    }

    /// A retry-pending capture shows its warning again (its hotkey reopens the picker);
    /// any other capture saves to its default destination.
    private func settleUnchosenCapture(_ id: UUID, announce: Bool, retryTitle: String = "Choose where to save") {
        guard captures.isPending(id) else { return }
        if captures.needsRetryChoice, let capture = captures.pending {
            showRetryChoice(capture: capture, title: retryTitle)
        } else {
            _ = captures.commitPending(announce: announce)
        }
    }

    /// closePanels() fails only when the editor can't save its draft. Its error toast has already
    /// saved an ordinary capture, but it replaced a retry-pending capture's warning, so without
    /// the warning back (naming that reason) the shortcut could not reopen the picker.
    private func settleBlockedPicker(_ id: UUID) {
        settleUnchosenCapture(id, announce: true, retryTitle: Self.draftKeptOpenTitle)
    }

    private static let draftKeptOpenTitle = "Couldn't keep draft; editor stays open"
    private static let draftKeptFailureTitle = "Couldn't add note; draft kept"
    private static let sessionNamePlaceholder = "Session name"
    private static let permissionsHint = "Open the menu bar icon → Permissions"
    private static let longDatePattern = "MMM d, yyyy"

    private static func slashPath(_ path: String) -> String { "/" + path }

    static func stillActive(_ name: String) -> String { "\(name) still active" }

    private func showAmbiguousDestinationPicker(_ candidates: [Destination], capture: PendingCapture) {
        enqueue { controller in
            guard await controller.closePanels() else { controller.settleBlockedPicker(capture.id); return }
            guard await controller.waitForAcquisition(), controller.captures.isPending(capture.id) else { return }
            let suggestions = candidates.map { candidate in
                let path = controller.pipeline.vault.relativePath(of: candidate.url) ?? candidate.url.path
                return Suggestion(title: candidate.title,
                                  secondary: "\(candidate.kind.pickerLabel) · \(path)",
                                  symbolName: candidate.kind.pickerSymbol,
                                  value: candidate.url.absoluteString)
            }
            let panel = InputPanelController()
            controller.input = panel
            controller.isChoosingDestination = true
            panel.present(placeholder: "Choose an exact note…", title: "Several notes have that name",
                          secondary: "Select the path to choose the destination", selectionOnly: true,
                          suggestions: { prefix in
                let key = NoteTitle.matchKey(prefix)
                return suggestions.filter {
                    key.isEmpty || NoteTitle.matchKey($0.title + " " + ($0.secondary ?? "")).contains(key)
                }
            }, onSubmit: { [weak controller] urlString in
                guard let controller else { return }
                controller.inputClosed()
                guard controller.captures.isPending(capture.id),
                      let candidate = candidates.first(where: { $0.url.absoluteString == urlString }) else { return }
                controller.enqueue { controller in
                    // An explicit choice saves even if the editor can't close; the save shows no panel.
                    await controller.closePanels()
                    guard controller.captures.isPending(capture.id) else { return }
                    _ = controller.captures.commitPending(pick: controller.pipeline.pick(for: candidate), announce: true)
                }
            }, onCancel: { [weak controller] in
                guard let controller else { return }
                controller.inputClosed()
                guard controller.captures.isPending(capture.id) else { return }
                controller.showRetryChoice(capture: capture, title: "Choose where to save")
            })
        }
    }

    private func suggestionSnapshot(sessionsOnly: Bool) async -> [NoteSuggestion] {
        do {
            // InputPanel's provider is synchronous. A sorted snapshot allows the same prefix
            // filtering as titleSuggestions, without blocking the main actor on SQLite.
            return try await pipeline.index.titleSuggestions(prefix: "", limit: Int.max)
                .filter { !sessionsOnly || $0.kind == .session }
        } catch {
            logger.error("Title suggestions failed (\(AppErrorLog.summary(error), privacy: .public)): \(String(describing: error), privacy: .private)")
            return []
        }
    }

    private func presentInput(placeholder: String, title: String? = nil, secondary: String? = nil,
                              suggestions: [NoteSuggestion],
                              suggestionValue: ((NoteSuggestion) -> String?)? = nil,
                              onAccept: ((String) -> Void)? = nil,
                              onSubmit: @escaping (String) -> Void, onCancel: @escaping () -> Void) {
        guard !isTerminating else { return }
        let panel = InputPanelController()
        input = panel
        let calendar = pipeline.calendar
        panel.present(placeholder: placeholder, title: title, secondary: secondary, suggestions: { prefix in
            let key = NoteTitle.matchKey(prefix)
            return suggestions.filter { key.isEmpty || NoteTitle.matchKey($0.title).hasPrefix(key) }.prefix(8).map {
                let session = $0.kind == .session
                let date = Self.stamp($0.modified, pattern: Self.longDatePattern, calendar: calendar)
                let detail = "\($0.kind.pickerLabel) · \(date)"
                let pathDetail = session ? "\(detail) · \($0.path)" : detail
                return Suggestion(title: $0.title,
                                  secondary: pathDetail,
                                  symbolName: $0.kind.pickerSymbol,
                                  value: suggestionValue?($0))
            }
        }, onAccept: onAccept, onSubmit: { [weak self] text in
            self?.inputClosed()
            onSubmit(text)
        }, onCancel: { [weak self] in
            self?.inputClosed()
            onCancel()
        })
    }

    private func inputClosed() {
        input = nil
        isChoosingDestination = false
        let waiters = inputCloseWaiters
        inputCloseWaiters = []
        waiters.forEach { $0.resume() }
    }

    @discardableResult
    private func closePanels(keepingReview: Bool = false) async -> Bool {
        if let editor {
            editor.dismiss()
            if editor.isVisible { return false }
        }
        if let input {
            await withCheckedContinuation { continuation in
                inputCloseWaiters.append(continuation)
                input.dismiss()
            }
        }
        if let search {
            await withCheckedContinuation { continuation in
                searchCloseWaiters.append(continuation)
                search.dismiss()
            }
        }
        if !keepingReview { review?.panel.dismiss() }
        return true
    }

    private func toggleSession() {
        enqueueAfterPanelsClose { controller in
            if let session = await controller.pipeline.currentSession() {
                do { _ = try await controller.endSession(session) }
                catch { controller.report(error, title: "Couldn't end session") }
            } else {
                let suggestions = await controller.suggestionSnapshot(sessionsOnly: true)
                guard await controller.waitForAcquisition() else { return }
                controller.presentInput(placeholder: Self.sessionNamePlaceholder, suggestions: suggestions, onSubmit: { [weak controller] name in
                    controller?.enqueue(runsDuringQuit: true) { controller in
                        _ = controller.captures.commitPending()
                        await controller.captures.waitForCommits()
                        do { _ = try await controller.startSession(name: name) }
                        catch SessionStoreError.ambiguous(let candidates) {
                            if controller.isTerminating { controller.logger.warning("Session name was ambiguous during quit; not started") }
                            else if await controller.waitForAcquisition() { controller.presentSessionCandidates(candidates) }
                        } catch { controller.report(error, title: "Couldn't start session") }
                    }
                }, onCancel: {})
            }
        }
    }

    @discardableResult
    func startSession(name: String) async throws -> Session {
        try await prepareForWrites()
        let session = try await pipeline.startSession(name: name)
        return try await activateSession(session)
    }

    private func resumeSession(_ candidate: SessionCandidate) async throws -> Session {
        try await prepareForWrites()
        let session = try await pipeline.resumeSession(candidate)
        return try await activateSession(session)
    }

    @discardableResult
    func renameSession(_ candidate: SessionCandidate, to name: String) async throws -> Session {
        try await prepareForWrites()
        let knownJobs = await captures.knownJobs()
        let outcome = try await pipeline.renameSession(candidate, to: name, followingCaptures: knownJobs)
        activeSession = outcome.session
        refreshStatus()
        if outcome.identityUpdatePending {
            pendingRecovery = .sessionIdentity
            showToast(Toast(style: .warning, title: "Session renamed · \(outcome.session.name)",
                            subtitle: "State updates will be retried before the next save."))
        } else {
            showToast(Toast(style: .session, title: "Session resumed · \(outcome.session.name)", subtitle: "Captures go here until ⌥⇧A"))
        }
        return outcome.session
    }

    private func activateSession(_ session: Session) async throws -> Session {
        activeSession = session
        refreshStatus()
        // The session is already active; an index failure must not report the start/resume as failed.
        do { try await pipeline.index.reindex(note: pipeline.vault.root.appendingPathComponent(session.notePath)) }
        catch { logger.error("Session activated; index update failed (\(AppErrorLog.summary(error), privacy: .public)): \(String(describing: error), privacy: .private)") }
        showToast(Toast(style: .session, title: "Session \(session.resumed == true ? "resumed" : "started") · \(session.name)", subtitle: "Captures go here until ⌥⇧A"))
        return session
    }

    var inputForChecks: InputPanelController? { input }
    var queuedActionForChecks: Task<Void, Never>? { actionTail }
    var isChoosingDestinationForChecks: Bool { isChoosingDestination }
    func showToastForChecks(_ value: Toast) { showToast(value) }
    func hideToastForChecks() { toast.dismiss(expire: false) }
    var thoughtEditorForChecks: ThoughtEditorPanel { thoughtEditor }
    var thoughtComposerForChecks: ThoughtComposer { thoughts }
    var onThoughtDrainForChecks: (() -> Void)?
    var isPendingToastVisibleForChecks: Bool { pendingToastID != nil && toast.isVisible }
    var acquiredSelectionForChecks: PendingCapture?

    func presentSessionCandidates(_ candidates: [SessionCandidate], selectedPath: String? = nil) {
        let calendar = pipeline.calendar
        let choices = candidates.map {
            Suggestion(title: $0.name,
                       secondary: "Modified \(Self.stamp($0.modifiedAt, pattern: Self.longDatePattern, calendar: calendar)) · \($0.notePath)",
                       symbolName: NoteKind.session.pickerSymbol,
                       value: $0.notePath)
        }
        let panel = InputPanelController()
        input = panel
        panel.present(placeholder: "Select a session…",
                      title: "Multiple sessions found with the given name",
                      secondary: "↩ Resume · ⌘↩ Rename and resume",
                      selectionOnly: true,
                      selectedValue: selectedPath,
                      suggestions: { prefix in
            let key = NoteTitle.matchKey(prefix)
            return choices.filter { key.isEmpty || NoteTitle.matchKey($0.title).hasPrefix(key) }
        }, onAlternateSubmit: { [weak self] path in
            self?.inputClosed()
            guard let self, let candidate = candidates.first(where: { $0.notePath == path }) else { return }
            self.presentSessionRename(candidate, candidates: candidates)
        }, onSubmit: { [weak self] path in
            self?.inputClosed()
            guard let self, let candidate = candidates.first(where: { $0.notePath == path }) else { return }
            self.enqueue(runsDuringQuit: true) { controller in
                _ = controller.captures.commitPending()
                await controller.captures.waitForCommits()
                do { _ = try await controller.resumeSession(candidate) }
                catch { controller.report(error, title: "Couldn't resume session") }
            }
        }, onCancel: { [weak self] in self?.inputClosed() })
    }

    private func presentSessionRename(_ candidate: SessionCandidate, candidates: [SessionCandidate],
                                      name: String? = nil, errorMessage: String? = nil) {
        guard !isTerminating else { return }
        let panel = InputPanelController()
        input = panel
        panel.present(placeholder: "New session name", initialText: name ?? candidate.name, selectInitialText: true, title: "Rename session",
                      secondary: errorMessage ?? candidate.notePath, allowEmptySubmission: true, suggestions: { _ in [] },
                      onEscape: { [weak self] in
            self?.inputClosed()
            self?.presentSessionCandidates(candidates, selectedPath: candidate.notePath)
        },
                      onSubmit: { [weak self] name in
            self?.inputClosed()
            self?.enqueue { controller in
                await controller.drainCaptures()
                guard !controller.isTerminating else { return }
                do { _ = try await controller.renameSession(candidate, to: name) }
                catch {
                    guard await controller.waitForAcquisition() else { return }
                    controller.presentSessionRename(candidate, candidates: candidates, name: name,
                                                    errorMessage: error.localizedDescription)
                }
            }
        }, onCancel: { [weak self] in self?.inputClosed() })
    }

    @discardableResult
    func endSession(_ session: Session) async throws -> Int? {
        try await prepareForWrites()
        try await pipeline.endSession()
        activeSession = nil
        refreshStatus()
        // The session has ended; an unreadable count only drops the toast subtitle.
        let count: Int?
        do { count = try await pipeline.index.captureCount(notePath: session.notePath) }
        catch {
            logger.error("Session ended; capture count unavailable (\(AppErrorLog.summary(error), privacy: .public)): \(String(describing: error), privacy: .private)")
            count = nil
        }
        showToast(Toast(style: .session, title: "Session ended · \(session.name)",
                        subtitle: count.map { $0 == 1 ? "1 capture" : "\($0) captures" }))
        return count
    }

    func openNoteEditor(folder requestedFolder: NoteFolder? = nil, outsideSession requestedOutside: Bool = false) {
        enqueue { controller in
            if requestedFolder == nil, !requestedOutside, let editor = controller.editor, editor.isVisible {
                if editor.isKey { editor.dismiss() } else { editor.focus() }
                return
            }
            // Earlier captures finish first. Each commit reports its own failure, which
            // must not keep the editor closed.
            guard await controller.captures.settleEarlierCaptures(beforeWaiting: { await controller.closePanels() }) else { return }
            guard !controller.isTerminating else { return }
            let pipeline = controller.pipeline
            do {
                try await controller.prepareForWrites()
                try await pipeline.recoverSessionIdentity()
            } catch { controller.report(error, title: "Couldn't restore session state"); return }
            guard await controller.waitForAcquisition() else { return }
            let restored: NoteDraftSnapshot
            do { restored = try pipeline.drafts.loadSnapshot() }
            catch { controller.report(error, title: "Couldn't restore draft"); return }
            let folder = requestedFolder ?? restored.folder
            let sessionDestination: Destination?
            do {
                sessionDestination = folder == nil ? try await pipeline.sessionDestination() : nil
            } catch {
                controller.report(error, title: "Couldn't resolve note destination")
                return
            }
            do {
                let draft = restored.text
                let editor = NoteEditorPanel()
                controller.editor = editor
                // Outside launch only matters with a session; otherwise it is a plain quick note.
                let state = QuickNoteState(destination: sessionDestination, pinOnSave: restored.pinOnSave, folder: folder,
                                           outsideSession: requestedOutside && sessionDestination != nil)
                let calendar = pipeline.calendar
                func noteID(_ destination: Destination?) -> String? {
                    guard let destination else { return nil }
                    do { return try pipeline.vault.noteID(for: destination.url) }
                    catch {
                        controller.logger.error("Note ID lookup failed (\(AppErrorLog.summary(error), privacy: .public)): \(String(describing: error), privacy: .private)")
                        return nil
                    }
                }
                @MainActor func save(_ text: String, controller: AppController, newNote: Bool = false) async throws -> SavedCapture? {
                    return try await controller.addNote(text, destination: state.destination, pinOnSave: state.pinOnSave, newNote: newNote, outsideSession: state.outsideSession, folder: state.folder)
                }
                let initiallyPinned = noteID(state.destination).map { pipeline.pins.isPinned($0) } ?? state.pinOnSave
                // Persist a shortcut's explicit destination before editing an existing draft.
                try pipeline.drafts.store(draft, pinOnSave: state.pinOnSave, folder: folder)
                let initialSection: String?
                if let destination = state.destination { initialSection = await pipeline.section(of: destination) } else { initialSection = nil }
                // A folder is not a chosen note: its label only titles the blank editor, so typed names still resolve.
                editor.present(destination: state.destinationLabel, fallbackTitle: state.folderLabel, saveLabel: state.saveLabel(section: initialSection), isPinned: initiallyPinned, draft: draft, handlers: NoteEditorHandlers(
                    onDraft: { [weak controller, weak editor] text in
                        let blank = CaptureFormat.isBlank(text)
                        try pipeline.drafts.flushScheduledStore(text, pinOnSave: state.pinOnSave(forDraft: text), folder: state.folder)
                        if blank {
                            state.dropPinOnSaveForBlankDraft()
                            controller?.applyDestination(editor: editor, state: state, isPinned: { noteID(state.destination).map { pipeline.pins.isPinned($0) } ?? false })
                        }
                    },
                    onSubmit: { [weak controller] text in
                        controller?.enqueue(runsDuringQuit: true) { controller in
                            do { _ = try await save(text, controller: controller) }
                            catch { controller.reportUserSaveFailure(error, title: AppController.draftKeptFailureTitle) }
                        }
                    },
                    onNew: { [weak controller, weak editor] text in
                        if CaptureFormat.isBlank(text) {
                            do { try state.restoreSessionDestination(sessionDestination, drafts: pipeline.drafts) }
                            catch { controller?.report(error, title: "Couldn't reset draft pin"); return }
                            controller?.applyDestination(editor: editor, state: state, isPinned: { noteID(state.destination).map { pipeline.pins.isPinned($0) } ?? false })
                            return
                        }
                        controller?.enqueue(runsDuringQuit: true) { controller in
                            do {
                                _ = try await save(text, controller: controller)
                                controller.openNoteEditor(folder: state.folder, outsideSession: requestedOutside)
                            } catch { controller.reportUserSaveFailure(error, title: AppController.draftKeptFailureTitle) }
                        }
                    },
                    onOpenAsNote: { [weak controller] text in
                        controller?.enqueue(runsDuringQuit: true) { controller in
                            do {
                                if !CaptureFormat.isBlank(text) {
                                    if let saved = try await save(text, controller: controller) {
                                        if !controller.isTerminating { controller.openNote(saved.destination.url) }
                                        return
                                    }
                                } else if let url = state.existingDestination?.url {
                                    if !controller.isTerminating { controller.openNote(url) }
                                    return
                                }
                                controller.showToast(Toast(style: .warning, title: "Nothing to open yet", subtitle: "Write something first"))
                            } catch { controller.reportUserSaveFailure(error, title: AppController.draftKeptFailureTitle) }
                        }
                    },
                    browseItems: {
                        let pinned = pipeline.pins.paths()
                        return state.suggestions.sorted { $0.modified > $1.modified }.map {
                            return BrowseItem(id: $0.path, title: $0.title,
                                              detail: "\($0.kind.pickerLabel) · \(Self.stamp($0.modified, pattern: "MMM d", calendar: calendar))",
                                              symbolName: $0.kind.pickerSymbol, isPinned: pinned.contains($0.path))
                        }
                    },
                    onBrowse: { [weak controller, weak editor] item, choice in
                        switch choice {
                        case .write:
                            do { try state.resetPinOnSave(in: pipeline.drafts) }
                            catch { controller?.report(error, title: "Couldn't reset draft pin"); return }
                            do {
                                state.destination = try pipeline.pickedDestination(noteID: item.id, title: item.title,
                                                                                   kind: state.kinds[item.id] ?? .note)
                            } catch { controller?.report(error, title: "Couldn't select note"); return }
                            controller?.applyDestination(editor: editor, state: state, isPinned: { pipeline.pins.isPinned(item.id) })
                        case .open:
                            do { controller?.openNote(try pipeline.vault.noteLocation(forID: item.id).url) }
                            catch { controller?.report(error, title: "Couldn't open note") }
                        case .reveal:
                            do { controller?.revealNote(try pipeline.vault.noteLocation(forID: item.id).url) }
                            catch { controller?.report(error, title: "Couldn't reveal note") }
                        }
                    },
                    onTogglePin: { [weak controller] in
                        do {
                            guard let destination = state.destination else { return try state.togglePinOnSave(in: pipeline.drafts) }
                            guard let path = noteID(destination) else { return false }
                            guard state.existingDestination != nil else { return try state.togglePinOnSave(in: pipeline.drafts) }
                            return try pipeline.pins.toggle(path)
                        } catch {
                            controller?.report(error, title: "Couldn't update Pinned")
                            return noteID(state.destination).map { pipeline.pins.isPinned($0) } ?? state.pinOnSave
                        }
                    },
                    onClose: { [weak controller] in controller?.editor = nil },
                    onError: { [weak controller] error in controller?.report(error, title: AppController.draftKeptOpenTitle) },
                    titleForText: { TypedNote(markdown: $0, createdAt: Date(), calendar: calendar).title },
                    onScheduleDraft: { [weak controller, weak editor] text in
                        let blank = CaptureFormat.isBlank(text)
                        pipeline.drafts.scheduleStore(text, pinOnSave: state.pinOnSave(forDraft: text), folder: state.folder) { [weak controller] error in
                            Task { @MainActor in controller?.report(error, title: AppController.draftKeptOpenTitle) }
                        }
                        if blank {
                            state.dropPinOnSaveForBlankDraft()
                            controller?.applyDestination(editor: editor, state: state, isPinned: { noteID(state.destination).map { pipeline.pins.isPinned($0) } ?? false })
                        }
                    },
                    existingTitleForText: { text in
                        pipeline.existingTitle(forTypedNote: text, intent: state.intent())
                    },
                    onSaveAsNew: { [weak controller] text in
                        controller?.enqueue(runsDuringQuit: true) { controller in
                            do { _ = try await save(text, controller: controller, newNote: true) }
                            catch { controller.reportUserSaveFailure(error, title: AppController.draftKeptFailureTitle) }
                        }
                    },
                    onWriteOutsideSession: sessionDestination.map { sessionDestination in
                        { [weak controller, weak editor] in
                            do { try state.toggleOutsideSession(sessionDestination: sessionDestination, drafts: pipeline.drafts) }
                            catch { controller?.report(error, title: "Couldn't change note destination"); return }
                            controller?.applyDestination(editor: editor, state: state, isPinned: { noteID(state.destination).map { pipeline.pins.isPinned($0) } ?? false })
                        }
                    }))
                Task { @MainActor [weak controller, weak state, weak editor] in
                    guard let controller else { return }
                    let list = await controller.suggestionSnapshot(sessionsOnly: false)
                    guard !controller.isTerminating, let state else { return }
                    state.suggestions = list
                    editor?.refreshBrowseItems()
                }
            } catch { controller.report(error, title: "Couldn't restore draft") }
        }
    }

    /// Shows the chosen note's label at once, then again with its section once the note has been read.
    private func applyDestination(editor: NoteEditorPanel?, state: QuickNoteState, isPinned: @escaping @MainActor () -> Bool) {
        editor?.setDestination(state.destinationLabel, saveLabel: state.saveLabel(section: nil), isPinned: isPinned())
        guard let destination = state.destination else { return }
        Task { @MainActor [weak self, weak state, weak editor] in
            let section = await self?.pipeline.section(of: destination)
            guard let state, let editor, state.destination == destination, self?.editor === editor else { return }
            editor.setDestination(state.destinationLabel, saveLabel: state.saveLabel(section: section), isPinned: isPinned())
        }
    }

    private func openNote(_ url: URL) { NSWorkspace.shared.open(url) }
    private func revealNote(_ url: URL) { NSWorkspace.shared.activateFileViewerSelecting([url]) }

    /// Used by both ⌥⇧N and the permission-free self-test. Persist text before any
    /// suspension; failed saves retain the draft and the exact journaled identity.
    /// `newNote` forces a new note (Save as New Note) even when the title names an existing one.
    @discardableResult
    func addNote(_ rawText: String, destination: Destination? = nil, pinOnSave: Bool = false, newNote: Bool = false, outsideSession: Bool = false, folder: NoteFolder? = nil) async throws -> SavedCapture? {
        try pipeline.drafts.store(rawText, pinOnSave: pinOnSave, folder: folder)
        try await prepareForWrites()
        let text = CaptureFormat.noteBody(rawText)
        return try await captures.addNote(rawText, destination: destination, pinOnSave: pinOnSave, newNote: newNote,
                                          outsideSession: outsideSession, folder: folder) { [weak self] saved, pinFailed, created, outsideSessionName in
            self?.showNoteSaveFeedback(saved, pinFailed: pinFailed, created: created, text: text, outsideSessionName: outsideSessionName)
        }
    }

    func openSubheading() {
        enqueueAfterPanelsClose { controller in
            let destination: Destination
            do {
                try await controller.prepareForWrites()
                try await controller.pipeline.recoverSessionIdentity()
                destination = try await controller.pipeline.defaultDestination()
            } catch {
                controller.report(error, title: "Couldn't resolve note destination")
                return
            }
            guard await controller.waitForAcquisition() else { return }
            controller.presentInput(placeholder: "Subheading", title: "Add subheading", secondary: "In \(destination.title)",
                                    suggestions: [], onSubmit: { [weak controller] text in
                controller?.enqueue(runsDuringQuit: true) { controller in
                    do { _ = try await controller.addSubheading(text, destination: destination) }
                    catch { controller.report(error, title: "Couldn't add subheading") }
                }
            }, onCancel: {})
        }
    }

    /// The hotkey's submit path is also callable by the permission-free self-test.
    @discardableResult
    func addSubheading(_ text: String, destination: Destination? = nil) async throws -> SavedCapture? {
        try await prepareForWrites()
        guard let saved = try await captures.addSubheading(text, destination: destination) else { return nil }
        showToast(Toast(style: .success, title: "Subheading added", subtitle: CaptureFormat.cleanSubheading(text)))
        return saved
    }

    func chooseSessionToReview() {
        enqueueAfterPanelsClose { controller in
            do {
                let active = await controller.pipeline.currentSession()?.notePath
                let candidates = try await controller.pipeline.sessionsForReview()
                guard await controller.waitForAcquisition() else { return }
                guard let first = candidates.first else {
                    controller.showToast(Toast(style: .session, title: "No sessions to review yet"))
                    return
                }
                let choices = candidates.map {
                    Suggestion(title: $0.name, secondary: $0.notePath == active ? "Active · \($0.notePath)" : $0.notePath,
                               symbolName: NoteKind.session.pickerSymbol, value: $0.notePath)
                }
                let panel = InputPanelController()
                controller.input = panel
                panel.present(placeholder: "Filter by name or folder…", title: "Review Session",
                              secondary: "↩ Review · Your active session stays the same",
                              selectionOnly: true, selectedValue: active ?? first.notePath, suggestions: { query in
                    let key = NoteTitle.matchKey(query)
                    return choices.filter { key.isEmpty || NoteTitle.matchKey($0.title + " " + ($0.value ?? "")).contains(key) }
                }, onSubmit: { [weak controller] path in
                    controller?.inputClosed()
                    controller?.openSessionReview(path)
                }, onCancel: { [weak controller] in controller?.inputClosed() })
            } catch { controller.report(error, title: "Couldn't list sessions") }
        }
    }

    func reviewCurrentSession() {
        openSessionReview(nil)
    }

    private func openSessionReview(_ requestedPath: String?, focus: UUID? = nil) {
        enqueueAfterPanelsClose { controller in
            do {
                let path: String
                if let requestedPath { path = requestedPath }
                else if let active = await controller.pipeline.currentSession() { path = active.notePath }
                else { return }
                let revision = controller.reviewRevision
                let model = try await controller.pipeline.sessionReview(notePath: path, focus: focus)
                guard await controller.waitForAcquisition() else { return }
                let panel = SessionReviewPanel()
                controller.review = (panel, model)
                let rows = SessionReviewRows(model, pipeline: controller.pipeline)
                let folder = path.split(separator: "/").dropFirst().dropLast().joined(separator: " / ")
                panel.present(title: model.title, folder: folder.isEmpty ? "Session review" : folder,
                              groups: rows.groups, timeline: rows.timeline, focus: focus,
                              onThought: { [weak controller] in controller?.editReviewedThought($0) },
                              onSource: { [weak controller] in controller?.openReviewedSource($0) },
                              onRefresh: { [weak controller] in controller?.refreshReview() },
                              onClose: { [weak controller] in
                                  controller?.reviewChangeTask?.cancel()
                                  controller?.reviewChangeTask = nil
                                  controller?.review = nil
                              })
                if revision != controller.reviewRevision { controller.checkReviewChanges(in: nil) }
            } catch is SessionReview.MissingCapture {
                controller.showThoughtWarning("That capture is no longer in this session")
            } catch { controller.report(error, title: "Couldn't open this session") }
        }
    }

    private func openReviewedSource(_ id: UUID) {
        guard let review, let original = review.model.timeline.first(where: { $0.id == id }),
              let url = original.sourceURL else { return }
        enqueue { controller in
            guard controller.review?.panel === review.panel else { return }
            do {
                let snapshot = try await controller.pipeline.sessionReview(notePath: review.model.notePath, focus: id)
                guard await controller.waitForAcquisition(), controller.review?.panel === review.panel else { return }
                let current = snapshot.timeline.first { $0.id == id }
                guard current?.sourceURL == url, current?.sourcePage == original.sourcePage else {
                    controller.refreshReview()
                    controller.showThoughtWarning("This source changed. Check it before opening.")
                    return
                }
                let opened = await ReviewSource.open(url, page: original.sourcePage)
                guard controller.review?.panel === review.panel else { return }
                if opened { review.panel.dismiss() }
                else { controller.showThoughtWarning(url.isFileURL ? "Couldn't open the original PDF" : "Couldn't open the original source") }
            } catch {
                if controller.review?.panel === review.panel { controller.showThoughtWarning("Couldn't find that capture in this session") }
            }
        }
    }

    private func editReviewedThought(_ id: UUID) {
        guard let review else { return }
        thoughtOpenGeneration += 1
        let generation = thoughtOpenGeneration
        enqueue { controller in
            do {
                let path = review.model.notePath
                let model = try await controller.pipeline.sessionReview(notePath: path, focus: id)
                guard let entry = model.timeline.first(where: { $0.id == id }), !entry.isNote,
                      await controller.waitForAcquisition(), controller.review?.panel === review.panel,
                      controller.thoughtOpenGeneration == generation else { return }
                let content = entry.thoughtContent(pipeline: controller.pipeline)
                let vault = controller.pipeline.vault
                controller.presentThought(id, content: content, savedThought: entry.thought, savedStateLoaded: true,
                                          sessionPath: path, followIndex: false) {
                    try vault.noteLocation(forID: path).url
                }
            } catch {
                if controller.review?.panel === review.panel, controller.thoughtOpenGeneration == generation {
                    controller.showThoughtWarning("Couldn't open that capture")
                }
            }
        }
    }

    private func checkReviewChanges(in paths: Set<String>?) {
        // A watch event can arrive while the initial snapshot or a refresh is still being read.
        if let review, paths?.contains(review.model.notePath) == false { return }
        reviewRevision += 1
        guard let review, !isTerminating else { return }
        reviewChangeTask?.cancel()
        reviewChangeTask = Task { [weak self, pipeline] in
            let notice = await pipeline.reviewUpdateNotice(since: review.model)
            guard !Task.isCancelled, self?.review?.panel === review.panel else { return }
            review.panel.setUpdateNotice(notice)
        }
    }

    private func refreshReview(afterSaving id: UUID? = nil, in path: String? = nil) {
        guard let review, path == nil || review.model.notePath == path else { return }
        if let id, !review.model.timeline.contains(where: { $0.id == id }) { return }
        enqueue { controller in
            guard controller.review?.panel === review.panel else { return }
            do {
                let revision = controller.reviewRevision
                let model = try await controller.pipeline.sessionReview(notePath: review.model.notePath)
                guard controller.review?.panel === review.panel, !controller.isTerminating else { return }
                controller.reviewChangeTask?.cancel()
                controller.review?.model = model
                let rows = SessionReviewRows(model, pipeline: controller.pipeline)
                review.panel.update(groups: rows.groups, timeline: rows.timeline, focus: nil, title: model.title)
                if revision != controller.reviewRevision { controller.checkReviewChanges(in: nil) }
            } catch {
                if controller.review?.panel === review.panel { controller.showThoughtWarning("Couldn't refresh this session") }
            }
        }
    }

    private func openSearch() {
        enqueue { controller in
            await controller.drainCaptures()
            guard await controller.closePanels() else { return }
            await controller.captures.waitForCommits()
            guard await controller.waitForAcquisition() else { return }
            let pipeline = controller.pipeline
            if !pipeline.monitor.isRunning {
                Task.detached(priority: .utility) { await pipeline.sync() }
            }
            Task.detached(priority: .utility) { await pipeline.semantic.warm() }
            let panel = SearchPanelController()
            controller.search = panel
            let search = SearchQuery(index: pipeline.index) { await pipeline.semantic.search($0) }
            var visibleHits: [String: SearchHit] = [:]
            panel.present(progressiveQuery: { [weak controller] query, publish in
                guard let controller else { return }
                do {
                    let title = CaptureFormat.isBlank(query) ? "Recent" : "Results"
                    try await search.run(query) { hits in
                        let rows = hits.map { controller.searchRow($0) }
                        if publish([SearchSection(title: title, rows: rows)]) {
                            visibleHits = Dictionary(hits.map { ($0.embeddingKey, $0) }, uniquingKeysWith: { first, _ in first })
                        }
                    }
                } catch {
                    guard !Task.isCancelled else { return }
                    controller.logger.error("Search failed (\(AppErrorLog.summary(error), privacy: .public)): \(String(describing: error), privacy: .private)")
                    if publish([SearchSection(title: "Results", rows: [], errorMessage: "Search failed. Try again.")]) {
                        visibleHits = [:]
                    }
                }
            }, actions: SearchActions(primary: { _ in }, open: { _ in }, reveal: { _ in }, onClose: { [weak controller] in
                guard let controller else { return }
                controller.search = nil
                let waiters = controller.searchCloseWaiters
                controller.searchCloseWaiters = []
                waiters.forEach { $0.resume() }
            }, freeze: { [weak controller] row, action in
                guard let hit = visibleHits[row.id] else { return nil }
                // Capture the full SearchHit now; query results cannot change the action.
                switch action {
                case .primary: return { [weak controller] in controller?.copy(hit) }
                case .open: return { [weak controller] in
                    do { controller?.openNote(try pipeline.vault.noteLocation(forID: hit.notePath).url) }
                    catch { controller?.report(error, title: "Couldn't open note") }
                }
                case .reveal: return { [weak controller] in
                    do { controller?.revealNote(try pipeline.vault.noteLocation(forID: hit.notePath).url) }
                    catch { controller?.report(error, title: "Couldn't reveal note") }
                }
                case .thought:
                    guard let captureID = hit.captureID, hit.blockKind == .text || hit.blockKind == .image else { return nil }
                    return { [weak controller] in controller?.openThought(for: hit, captureID: captureID) }
                }
            }))
        }
    }

    func searchRow(_ hit: SearchHit) -> SearchRow {
        var parts: [String] = []
        if let date = hit.createdAt {
            let pattern = pipeline.calendar.isDateInToday(date) ? "HH:mm" : (hit.blockKind == .note ? "MMM d · HH:mm" : "MMM d")
            parts.append(Self.stamp(date, pattern: pattern, calendar: pipeline.calendar))
        }
        if let app = hit.sourceApp, !app.isEmpty { parts.append(app) }
        let kind: SearchRow.Kind = switch hit.blockKind {
        case .text: .text
        case .image: .image
        case .loose, .note: .note
        }
        let loader: (@MainActor () async -> NSImage?)?
        if let assetPath = hit.assetPath {
            loader = {
                do {
                    let data = try await self.pipeline.assetData(assetPath)
                    guard let image = await AppMedia.thumbnail(pngData: data), !Task.isCancelled else { return nil }
                    return NSImage(cgImage: image, size: .zero)
                } catch {
                    if error is CancellationError { return nil }
                    self.logger.error("Search thumbnail failed (\(AppErrorLog.summary(error), privacy: .public)): \(String(describing: error), privacy: .private)")
                    return nil
                }
            }
        } else { loader = nil }
        var row = SearchRow(id: hit.embeddingKey, title: hit.title, snippet: hit.snippet,
                            snippetMatches: hit.snippetMatches.map { NSRange($0, in: hit.snippet) },
                            meta: parts.joined(separator: " · "), kind: kind, thumbnailLoader: loader)
        if hit.noteKind == .session, let id = hit.captureID {
            row.reviewSession = { [weak self, path = hit.notePath] in self?.openSessionReview(path, focus: id) }
        }
        return row
    }

    private static func stamp(_ date: Date, pattern: String, calendar: Calendar) -> String {
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = pattern
        return formatter.string(from: date)
    }

    private func copy(_ hit: SearchHit) {
        Task { [weak self] in
            guard let self else { return }
            do {
                let item = NSPasteboardItem()
                if hit.blockKind == .image, let path = hit.assetPath {
                    let data = try await pipeline.assetData(path)
                    let representations = try await AppMedia.imageRepresentations(pngData: data)
                    item.setData(representations.png, forType: .png)
                    item.setData(representations.tiff, forType: .tiff)
                } else {
                    item.setString(hit.body, forType: .string)
                }
                NSPasteboard.general.clearContents()
                guard NSPasteboard.general.writeObjects([item]) else { throw CocoaError(.fileWriteUnknown) }
                showToast(Toast(style: .copied, title: "Copied"))
            } catch { report(error, title: "Couldn't copy capture") }
        }
    }

    private func showNoteSaveFeedback(_ saved: SavedCapture, pinFailed: Bool, created: Bool? = nil, text: String = "", outsideSessionName: String? = nil) {
        if pinFailed {
            showToast(Toast(style: .warning, title: "Note saved, but not pinned", subtitle: saved.destination.title))
        } else if let outsideSessionName {
            showToast(Toast(style: .success, title: "Saved to \(saved.destination.title) · \(Self.stillActive(outsideSessionName))"))
        } else if let created {
            let appended = !created && saved.destination.kind == .session
            showToast(Toast(style: .success, title: created ? "Note created" : appended ? "Saved to \(saved.destination.title)" : "Note added",
                            subtitle: created ? saved.destination.title : CapturePipeline.firstLine(text)))
        }
    }

    /// From the confirmation toast: saves the capture now so the thought has a note to land in.
    func openThought(for capture: PendingCapture, sessionPath: String? = nil) {
        thoughtOpenGeneration += 1
        let commit = captures.pending?.id == capture.id ? captures.commitPending() : nil
        let excerpt: ThoughtEditorContent.Excerpt = switch capture.content {
        case .text(let text): .text(text)
        case .image(let png, _): .image { NSImage(data: png) }
        }
        let content = ThoughtEditorContent(sourceTitle: CaptureFormat.sourceHeading(capture.source),
                                           sourceDetail: Self.thoughtDetail(app: capture.source.appName, url: capture.source.url),
                                           excerpt: excerpt)
        presentThought(capture.id, content: content, savedThought: nil, sessionPath: sessionPath) { try await commit?.value.destination.url }
    }

    /// From search: revisits a saved capture, starting from its saved thought.
    @discardableResult
    func openThought(for hit: SearchHit, captureID: UUID,
                     readSavedThought: ((URL) async throws -> String?)? = nil) -> Task<Void, Never> {
        thoughtOpenGeneration += 1
        let generation = thoughtOpenGeneration
        let pipeline = pipeline
        let found = try? pipeline.vault.noteLocation(forID: hit.notePath).url
        return Task { [weak self] in
            let saved: String?
            let sessionPath: String?
            do {
                guard let url = await pipeline.noteURL(forCapture: captureID, fallback: found) else { throw ThoughtWriteError.captureNotFound }
                let noteID = try pipeline.vault.noteID(for: url)
                sessionPath = noteID.hasPrefix("\(Vault.sessionsDirectoryName)/") ? noteID : nil
                if let readSavedThought { saved = try await readSavedThought(url) }
                else { saved = try await pipeline.savedThought(forCapture: captureID, inNoteAt: url) }
            } catch {
                guard let self, thoughtOpenGeneration == generation, !isTerminating else { return }
                logger.error("Couldn't open that capture (\(AppErrorLog.summary(error), privacy: .public)): \(String(describing: error), privacy: .private)")
                showThoughtWarning("Couldn't open that capture")
                return
            }
            guard let self, thoughtOpenGeneration == generation, !isTerminating else { return }
            let excerpt: ThoughtEditorContent.Excerpt
            if hit.blockKind == .image, let path = hit.assetPath {
                excerpt = .image { (try? await pipeline.assetData(path)).flatMap(NSImage.init(data:)) }
            } else { excerpt = .text(hit.body) }
            let content = ThoughtEditorContent(sourceTitle: CaptureFormat.sourceHeading(CaptureSource(appName: hit.sourceApp, windowTitle: hit.windowTitle)),
                                               sourceDetail: Self.thoughtDetail(app: hit.sourceApp, url: nil), excerpt: excerpt)
            // Reaching here means the note was read, so a missing thought is confirmed deleted.
            presentThought(captureID, content: content, savedThought: saved, savedStateLoaded: true, sessionPath: sessionPath) { found }
        }
    }

    private func presentThought(_ captureID: UUID, content: ThoughtEditorContent, savedThought: String?, savedStateLoaded: Bool = false,
                                sessionPath: String? = nil, followIndex: Bool = true, knownNote: @escaping () async throws -> URL?) {
        guard presentsUI, !isTerminating else { return }
        let pipeline = pipeline
        var content = content
        // Close the old binding before loading the new file's saved state, even for the same UUID.
        if let previous = thoughtIdentity, let text = thoughtEditor.currentText {
            thoughts.close(previous, text: text)
            thoughtEditor.dismiss()
        }
        let identity = ThoughtComposer.Identity(captureID: captureID, sessionPath: sessionPath)
        thoughtIdentity = identity
        // Review targets a particular file, even when a copy of its capture is indexed elsewhere.
        let write: ThoughtComposer.Write? = followIndex ? nil : { text, id, note in
            try await pipeline.setThought(text, forCapture: id, inNoteAt: note, followIndex: false)
        }
        content.text = thoughts.begin(identity, savedThought: savedThought, savedStateLoaded: savedStateLoaded, write: write) {
            try await ThoughtComposer.resolveNote(
                indexed: { followIndex ? await pipeline.noteURL(forCapture: captureID, fallback: nil) : nil },
                known: {
                    guard let url = try await knownNote() else { throw ThoughtWriteError.captureNotFound }
                    return url
                })
        }
        thoughtEditor.present(captureID: captureID, content: content, handlers: .init(
            onSave: { [weak self] text in self?.saveThought(captureID, text: text, editorInstance: self?.thoughtEditor.instanceID ?? -1) },
            onClose: { [weak self] text in
                self?.thoughts.close(identity, text: text)
                self?.thoughtIdentity = nil
            }))
    }

    @discardableResult
    func saveThought(_ captureID: UUID, text: String, editorInstance: Int) -> Task<Void, Never> {
        guard !isTerminating else { return Task {} }
        let saveID = UUID()
        let composer = thoughts
        let sessionPath = thoughtEditor.captureID == captureID && thoughtEditor.instanceID == editorInstance ? thoughtIdentity?.sessionPath : nil
        let identity = ThoughtComposer.Identity(captureID: captureID, sessionPath: sessionPath)
        let task = Task { [weak self] in
            let outcome = await composer.save(identity, text: text)
            guard let self else { return }
            defer { pendingThoughtSaves[saveID] = nil }
            guard !isTerminating else { return }
            let showing = thoughtEditor.captureID == captureID && thoughtEditor.instanceID == editorInstance
            switch outcome {
            case .saved:
                if showing {
                    thoughtEditor.saveSucceeded(text)
                    if !thoughtEditor.isVisible { thoughtIdentity = nil }
                }
                refreshReview(afterSaving: captureID, in: sessionPath)
                // A newer capture's confirmation stays visible.
                if captures.pending == nil { showPreviousCaptureNotice("Thought saved") }
            case .failed(let message):
                if showing { thoughtEditor.saveFailed(message) }
                else { showThoughtWarning(message) }
            }
        }
        pendingThoughtSaves[saveID] = task
        return task
    }

    private func showThoughtWarning(_ message: String) {
        guard !isTerminating else { return }
        guard captures.pending == nil, !captures.isStagingCapture else {
            deferredThoughtWarning = message
            return
        }
        let warning = Toast(style: .warning, title: message)
        onToast?(warning)
        presentToast(warning)
    }

    private static func thoughtDetail(app: String?, url: String?) -> String? {
        let host = url.flatMap { URLComponents(string: $0)?.host }
        let parts = [app, host].compactMap { $0?.isEmpty == false ? $0 : nil }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private func showToast(_ value: Toast) {
        _ = captures.commitPending()
        retryWarningShown = false
        pendingToastID = nil
        onToast?(value)
        presentToast(value)
    }

    private func presentToast(_ value: Toast) {
        if presentsUI, !isTerminating { toast.show(value) }
    }

    private func report(_ error: Error, title: String) {
        logger.error("\(title, privacy: .public) (\(AppErrorLog.summary(error), privacy: .public)): \(String(describing: error), privacy: .private)")
        showToast(Toast(style: .warning, title: title))
    }

    private func reportUserSaveFailure(_ error: Error, title: String) {
        if let registryError = error as? ExternalNoteRegistryError {
            reportExternalRegistryProblem(registryError, forSave: true)
        } else {
            report(error, title: title)
        }
    }

    private func showRetrySaveFailure(_ error: Error, capture: PendingCapture) {
        logger.error("Couldn't save capture (\(AppErrorLog.summary(error), privacy: .public)): \(String(describing: error), privacy: .private)")
        showRetryChoice(capture: capture, title: "Couldn't save to that note")
    }

    private func showRetryChoice(capture: PendingCapture, title: String) {
        let warning = Toast(style: .warning, title: title, subtitle: "Capture kept · press \(capture.trigger.hotkey.displayString) to choose again",
                            hint: .init(key: capture.trigger.hotkey.displayString, label: "choose note"))
        onToast?(warning)
        retryWarningShown = true
        presentToast(warning)
    }

    private func showPreviousCaptureNotice(_ text: String) {
        let notice = Toast(style: .success, title: text)
        onToast?(notice)
        presentToast(notice)
    }

    private func showPreviousCaptureRecoveryNotice(destination: Destination?) {
        let location = destination.map { "Recovery will retry: \($0.title)." } ?? "Recovery will retry the staged capture."
        let warning = Toast(style: .warning, title: "Couldn't save the previous capture", subtitle: location)
        onToast?(warning)
        presentToast(warning)
    }

    private func reportExternalRegistryProblem(_ error: Error, forSave: Bool) {
        let key: String
        if let registryError = error as? ExternalNoteRegistryError {
            key = String(reflecting: registryError)
        } else {
            key = AppErrorLog.summary(error)
        }
        if !forSave, !reportedExternalRegistryWarnings.insert(key).inserted { return }

        let title = forSave ? "Couldn't save external note" : "External notes unavailable"
        let subtitle: String
        if let registryError = error as? ExternalNoteRegistryError {
            switch registryError {
            case .malformedRegistry:
                subtitle = forSave
                    ? "The registry is damaged. Its existing entries were preserved; this note was not saved."
                    : "The registry is damaged. Existing entries were preserved; external saves are paused. Vault notes still work."
            case .unsupportedVersion(let version):
                subtitle = forSave
                    ? "The registry uses version \(version). Its entries were preserved; this note was not saved."
                    : "The registry uses version \(version). Existing entries were preserved; update this app. Vault notes still work."
            case .unreadableRegistry:
                subtitle = forSave
                    ? "The registry could not be read safely. Its entries were preserved; this note was not saved."
                    : "The registry could not be read safely. Existing entries were preserved; external notes are unavailable. Vault notes still work."
            }
        } else {
            subtitle = forSave
                ? "The registry could not be read; its contents were left unchanged and this note was not saved."
                : "The registry could not be read. External notes are unavailable; vault notes still work."
        }
        logger.error("\(title, privacy: .public) (\(AppErrorLog.summary(error), privacy: .public)): \(String(describing: error), privacy: .private)")
        showToast(Toast(style: .warning, title: title, subtitle: subtitle))
    }

    private func installStatusItem() {
        let status = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem = status
        status.button?.toolTip = AppInfo.name
        let menu = NSMenu()
        menu.delegate = self
        menu.addItem(menuItem("Capture Selection", hotkey: .captureSelection, action: #selector(menuCaptureSelection)))
        menu.addItem(menuItem("Capture Area", hotkey: .captureRegion, action: #selector(menuCaptureRegion)))
        menu.addItem(menuItem("Capture Selection Outside Session…", hotkey: .captureSelectionOutsideSession, action: #selector(menuCaptureSelectionOutsideSession)))
        menu.addItem(menuItem("Capture Area Outside Session…", hotkey: .captureRegionOutsideSession, action: #selector(menuCaptureRegionOutsideSession)))
        menu.addItem(menuItem("Move Last Capture…", action: #selector(menuMoveLastCapture)))
        menu.addItem(menuItem("Search Notes…", hotkey: .search, action: #selector(menuSearch)))
        let session = menuItem("Start Session…", hotkey: .toggleSession, action: #selector(menuSession))
        sessionItem = session
        menu.addItem(session)
        let currentReview = menuItem("Review Current Session", action: #selector(menuReviewCurrentSession))
        reviewCurrentItem = currentReview
        menu.addItem(currentReview)
        menu.addItem(menuItem("Review Session…", action: #selector(menuReviewSession)))
        menu.addItem(menuItem("Quick-note", hotkey: .writeNote, action: #selector(menuWriteNote)))
        menu.addItem(menuItem("Quick-note Outside Session", hotkey: .writeNoteOutsideSession, action: #selector(menuWriteNoteOutsideSession)))
        menu.addItem(menuItem("Add Subheading…", hotkey: .addSubheading, action: #selector(menuSubheading)))
        menu.addItem(menuItem("Folder Shortcuts…", action: #selector(menuFolderShortcuts)))
        let folders = NSMenuItem(title: "Use Folder Shortcut", action: nil, keyEquivalent: "")
        let folderMenu = NSMenu()
        folderMenu.delegate = self
        folderShortcutsMenu = folderMenu
        folders.submenu = folderMenu
        menu.addItem(folders)
        rebuildFolderShortcutsMenu()
        let shortcuts = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        shortcuts.isEnabled = false
        shortcutStatusItem = shortcuts
        menu.addItem(shortcuts)
        let retry = menuItem("Retry Shortcuts", action: #selector(menuRetryShortcuts))
        retry.toolTip = "Release conflicting shortcuts in other apps, then retry. Menu commands remain available."
        retryShortcutsItem = retry
        menu.addItem(retry)
        menu.addItem(.separator())
        menu.addItem(menuItem("Open Notes Folder", hotkey: .openLibrary, action: #selector(menuOpenFolder)))
        menu.addItem(menuItem("Choose Notes Folder…", action: #selector(menuChooseFolder)))
        let models = SemanticModelsMenu(
            semantic: pipeline.semantic, target: self,
            download: #selector(menuSemanticModels), remove: #selector(menuRemoveSemanticModels),
            changed: { [weak self] in self?.refreshStatus() },
            failed: { [weak self] error, title in self?.report(error, title: title) },
            succeeded: { [weak self] in self?.showToast(Toast(style: .success, title: "Semantic search is ready")) })
        semanticModels = models
        menu.addItem(models.item)
        let permissions = NSMenuItem(title: "Permissions", action: nil, keyEquivalent: "")
        let submenu = NSMenu()
        submenu.delegate = self
        let accessibility = menuItem("Accessibility", action: #selector(menuAccessibility))
        let screen = menuItem("Screen Recording", action: #selector(menuScreenRecording))
        accessibilityItem = accessibility
        screenRecordingItem = screen
        submenu.addItem(accessibility)
        submenu.addItem(screen)
        permissions.submenu = submenu
        menu.addItem(permissions)
        let updater = AppUpdater()
        appUpdater = updater
        if let updateItem = updater.menuItem { menu.addItem(updateItem) }
        menu.addItem(.separator())
        menu.addItem(menuItem("Quit \(AppInfo.name)", action: #selector(menuQuit)))
        status.menu = menu
        refreshStatus()
    }

    private func menuItem(_ title: String, hotkey: Hotkey? = nil, action: Selector) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        if let hotkey {
            shortcutItems.append((item, hotkey))
            setMenuTitle(item, title: title, hotkey: hotkey)
        }
        return item
    }

    /// Shown natively in the menu's shortcut column. The Carbon hotkey consumes the keystroke system-wide, so the menu never handles it a second time.
    private func setMenuTitle(_ item: NSMenuItem, title: String, hotkey: Hotkey) {
        Self.configureShortcut(item, title: title, hotkey: hotkey, failure: hotkeyFailures[hotkey])
    }

    static func configureShortcut(_ item: NSMenuItem, title: String, hotkey: Hotkey, failure: HotkeyError?) {
        item.attributedTitle = nil
        item.title = title
        if let failure {
            item.keyEquivalent = ""
            item.keyEquivalentModifierMask = []
            let reason = failure == .conflict ? "Another app uses this shortcut." : "macOS could not register this shortcut."
            item.toolTip = "\(hotkey.displayString) unavailable. \(reason) Use this menu command, then choose Retry Shortcuts."
            return
        }
        item.toolTip = nil
        item.keyEquivalent = hotkey.menuKeyEquivalent
        var mask: NSEvent.ModifierFlags = []
        if hotkey.modifiers.contains(.control) { mask.insert(.control) }
        if hotkey.modifiers.contains(.option) { mask.insert(.option) }
        if hotkey.modifiers.contains(.shift) { mask.insert(.shift) }
        if hotkey.modifiers.contains(.command) { mask.insert(.command) }
        item.keyEquivalentModifierMask = mask
    }

    private func refreshShortcutStatus() {
        for entry in shortcutItems { setMenuTitle(entry.item, title: entry.item.title, hotkey: entry.hotkey) }
        for item in folderShortcutsMenu?.items ?? [] {
            guard let id = item.representedObject as? UUID,
                  let binding = folderShortcuts.first(where: { $0.id == id }) else { continue }
            setMenuTitle(item, title: item.title, hotkey: binding.hotkey)
        }
        shortcutStatusItem?.title = hotkeyFailures.count == 1 ? "1 keyboard shortcut unavailable" : "\(hotkeyFailures.count) keyboard shortcuts unavailable"
        shortcutStatusItem?.isHidden = hotkeyFailures.isEmpty
        retryShortcutsItem?.isHidden = hotkeyFailures.isEmpty
    }

    private func rebuildFolderShortcutsMenu() {
        guard let menu = folderShortcutsMenu else { return }
        menu.removeAllItems()
        for binding in folderShortcuts {
            let item = menuItem(binding.menuTitle, action: #selector(menuUseFolderShortcut(_:)))
            item.representedObject = binding.id
            setMenuTitle(item, title: item.title, hotkey: binding.hotkey)
            menu.addItem(item)
        }
        if folderShortcuts.isEmpty {
            let empty = NSMenuItem(title: "Add bindings in Folder Shortcuts…", action: nil, keyEquivalent: "")
            empty.isEnabled = false
            menu.addItem(empty)
        }
    }

    private func refreshStatus() {
        // Bundled template icons; the SF Symbol fallback covers unbundled `swift run` builds.
        let resource = activeSession == nil ? "MenuBarIcon" : "MenuBarIcon-active"
        let symbol = activeSession == nil ? "tray.and.arrow.down" : "tray.and.arrow.down.fill"
        let image = Bundle.main.url(forResource: resource, withExtension: "pdf").flatMap(NSImage.init(contentsOf:))
            ?? NSImage(systemSymbolName: symbol, accessibilityDescription: AppInfo.name)
        image?.isTemplate = true
        image?.accessibilityDescription = AppInfo.name
        statusItem?.button?.image = image
        reviewCurrentItem?.isHidden = activeSession == nil
        if let sessionItem {
            setMenuTitle(sessionItem, title: activeSession.map { "End Session “\($0.name)”" } ?? "Start Session…", hotkey: .toggleSession)
        }
        refreshShortcutStatus()
        let axGranted = CapturePermissions.accessibilityTrusted
        accessibilityItem?.title = axGranted ? "Accessibility" : "Accessibility…"
        accessibilityItem?.state = axGranted ? .on : .off
        let screenGranted = CapturePermissions.screenCaptureAllowed
        screenRecordingItem?.title = screenGranted ? "Screen Recording" : "Screen Recording…"
        screenRecordingItem?.state = screenGranted ? .on : .off
        let semantic = pipeline.semantic
        let enabled = SemanticIndexer.modelsInstalled(in: semantic.modelsDirectory)
        semanticModels?.refresh(installed: enabled)
        Task.detached(priority: .utility) { await semantic.setEnabled(enabled) }
        if enabled, !isTerminating, powerMonitor == nil {
            powerMonitor = PowerMonitor { Task { await semantic.schedule() } }
        } else if !enabled {
            powerMonitor?.stop()
            powerMonitor = nil
        }
    }

    func menuNeedsUpdate(_ menu: NSMenu) { refreshStatus() }
    func menuWillOpen(_ menu: NSMenu) {
        if menu === statusItem?.menu { menuTracking = true }
    }
    func menuDidClose(_ menu: NSMenu) {
        guard menu === statusItem?.menu else { return }
        menuTracking = false
        if let action = menuAction {
            menuAction = nil
            DispatchQueue.main.async(execute: action)
        }
    }

    private func afterMenu(_ action: @escaping @MainActor () -> Void) {
        if menuTracking { menuAction = action }
        else { DispatchQueue.main.async(execute: action) }
    }

    private func captureFromMenu(_ start: @escaping @MainActor (AppController, FrontmostContext) -> Void) {
        guard !isTerminating, !acquisitionInProgress else { return }
        let context = FrontmostContext.capture()
        afterMenu { [weak self] in
            guard let self else { return }
            start(self, context)
        }
    }

    @objc private func menuCaptureSelection() {
        captureFromMenu { controller, context in controller.capture(.selection, fromHotkey: false, context: context) }
    }
    @objc private func menuCaptureRegion() {
        captureFromMenu { controller, context in controller.capture(.region, fromHotkey: false, context: context) }
    }
    @objc private func menuCaptureSelectionOutsideSession() {
        captureFromMenu { controller, context in controller.capture(.selection, outsideSession: true, fromHotkey: false, context: context) }
    }
    @objc private func menuCaptureRegionOutsideSession() {
        captureFromMenu { controller, context in controller.capture(.region, outsideSession: true, fromHotkey: false, context: context) }
    }
    @objc private func menuMoveLastCapture() { afterMenu { [weak self] in self?.moveLastCapture() } }

    /// NSMenu autoenabling would overwrite a manually set isEnabled, so the item is validated on each open.
    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        guard item.action == #selector(menuMoveLastCapture) else { return true }
        return lastCapture != nil
    }

    /// A pending capture is still in its toast, so it takes the choose-note flow instead of a move.
    private func moveLastCapture() {
        if let pending = captures.pending {
            showTitlePicker(for: pending.id)
            return
        }
        guard let last = lastCapture else { return }
        enqueue { controller in
            guard await controller.closePanels() else { return }
            let suggestions = await controller.suggestionSnapshot(sessionsOnly: false)
            guard await controller.waitForAcquisition() else { return }
            controller.presentInput(placeholder: "Move capture to…", suggestions: suggestions, suggestionValue: { $0.path },
                                    onAccept: { [weak controller] text in
                guard let controller else { return }
                guard let picked = suggestions.first(where: { $0.path == text }) else {
                    // Typed titles resolve only inside CaptureService.route, which needs a Capture, so a move takes a picked note.
                    controller.showToast(Toast(style: .warning, title: "Choose a note from the list"))
                    return
                }
                controller.performMove(of: last, toNoteID: picked.path, noteTitle: picked.title, kind: picked.kind)
            }, onSubmit: { _ in }, onCancel: {})
        }
    }

    /// The picker callback returns before the move finishes, so the move runs in its own task.
    /// A failed move leaves the capture and `lastCapture` where they were.
    private func performMove(of last: (id: UUID, destination: Destination), toNoteID noteID: String, noteTitle: String, kind: NoteKind) {
        Task { [weak self] in
            guard let self else { return }
            do {
                let destination = try pipeline.pickedDestination(noteID: noteID, title: noteTitle, kind: kind)
                let moved = try await pipeline.moveCapture(id: last.id, from: last.destination, to: destination)
                try? await pipeline.index.reindex(note: last.destination.url)
                try? await pipeline.index.reindex(note: moved.destination.url)
                if lastCapture?.id == last.id { lastCapture = (last.id, moved.destination) }
                let session = await pipeline.currentSession()
                let title = "Moved to \(moved.destination.title)" + (moved.section.map { " › \($0)" } ?? "")
                    + (session.map { " · " + Self.stillActive($0.name) } ?? "")
                showToast(Toast(style: .success, title: title, duration: 1.6))
            } catch {
                logger.error("Move capture failed (\(AppErrorLog.summary(error), privacy: .public))")
                let recoveryContents = (error as NSError).userInfo["FocusNotesRecoveryContents"] as? () -> Data
                if let recovery = (error as NSError).userInfo[NSURLErrorKey] as? URL,
                   recovery.isFileURL, recovery.lastPathComponent.hasPrefix(".note-"),
                   recovery.lastPathComponent.hasSuffix(".pending"),
                   let validate = (error as NSError).userInfo["FocusNotesRecoveryValidator"] as? (URL) -> Bool,
                   validate(recovery) {
                    let alert = NSAlert()
                    alert.messageText = "Couldn't move capture"
                    alert.informativeText = "A recovery copy is available at:\n\(recovery.path)\nCheck both notes for copies."
                    alert.addButton(withTitle: "Reveal in Finder")
                    alert.addButton(withTitle: "Close")
                    let reveal = alert.runModal() == .alertFirstButtonReturn
                    if validate(recovery) {
                        if reveal { revealNote(recovery) }
                        return
                    }
                }
                if let recoveryContents {
                    saveCaptureRecovery(recoveryContents)
                    return
                }
                showToast(Toast(style: .warning, title: "Couldn't move capture",
                                subtitle: (error as? LocalizedError)?.errorDescription ?? error.localizedDescription))
            }
        }
    }

    private func saveCaptureRecovery(_ contents: () -> Data) {
        while true {
            let alert = NSAlert()
            alert.messageText = "Save the recovery copy"
            alert.informativeText = "The original note is still in memory. Save a copy to keep its contents."
            alert.addButton(withTitle: "Save As…")
            alert.addButton(withTitle: "Discard…")
            if alert.runModal() != .alertFirstButtonReturn {
                let confirm = NSAlert()
                confirm.messageText = "Discard the recovery copy?"
                confirm.informativeText = "The original note contents held in memory will be lost."
                confirm.addButton(withTitle: "Keep Recovery Copy")
                confirm.addButton(withTitle: "Discard")
                if confirm.runModal() == .alertSecondButtonReturn { return }
                continue
            }
            let panel = NSSavePanel()
            panel.title = "Save Recovery Copy"
            panel.nameFieldStringValue = "Recovered Note.md"
            guard panel.runModal() == .OK, let url = panel.url else { continue }
            do {
                try contents().write(to: url, options: .withoutOverwriting)
                return
            } catch {
                let failure = NSAlert()
                failure.messageText = "Couldn't save recovery copy"
                failure.informativeText = "Choose a new file name and try again."
                failure.addButton(withTitle: "OK")
                failure.runModal()
            }
        }
    }
    @objc private func menuSearch() { afterMenu { [weak self] in self?.openSearch() } }
    @objc private func menuWriteNote() { afterMenu { [weak self] in self?.openNoteEditor() } }
    @objc private func menuWriteNoteOutsideSession() { afterMenu { [weak self] in self?.openNoteEditor(outsideSession: true) } }
    @objc private func menuFolderShortcuts() { afterMenu { [weak self] in self?.openFolderShortcuts() } }
    @objc private func menuUseFolderShortcut(_ item: NSMenuItem) {
        guard let id = item.representedObject as? UUID,
              let binding = folderShortcuts.first(where: { $0.id == id }) else { return }
        afterMenu { [weak self] in self?.runFolderShortcut(binding) }
    }
    @objc private func menuSubheading() { afterMenu { [weak self] in self?.openSubheading() } }
    @objc private func menuRetryShortcuts() { afterMenu { [weak self] in self?.registerHotkeys() } }
    @objc private func menuSession() { afterMenu { [weak self] in self?.toggleSession() } }
    @objc private func menuReviewCurrentSession() { afterMenu { [weak self] in self?.reviewCurrentSession() } }
    @objc private func menuReviewSession() { afterMenu { [weak self] in self?.chooseSessionToReview() } }
    @objc private func menuOpenFolder() { afterMenu { [weak self] in self?.openNotesFolder() } }
    @objc private func menuChooseFolder() { afterMenu { [weak self] in self?.chooseNotesFolder() } }
    @objc private func menuSemanticModels() { afterMenu { [weak self] in self?.semanticModels?.activate() } }
    @objc private func menuRemoveSemanticModels() { afterMenu { [weak self] in self?.semanticModels?.confirmRemove() } }
    @objc private func menuAccessibility() {
        afterMenu { [weak self] in self?.handlePermissionMenu(.accessibility) }
    }
    @objc private func menuScreenRecording() {
        afterMenu { [weak self] in self?.handlePermissionMenu(.screenCapture) }
    }

    /// Not granted: the guide walks the user through it. Granted: open the pane only, so the user can revoke.
    private func handlePermissionMenu(_ permission: CapturePermission) {
        let granted = permission == .accessibility ? CapturePermissions.accessibilityTrusted : CapturePermissions.screenCaptureAllowed
        if granted {
            CapturePermissions.openSettings(for: permission)
        } else {
            permissionGuide.show(for: permission)
        }
    }
    /// A run-loop perform, not a main-queue block: terminate's terminate-later wait must leave the main queue free for the shutdown tasks.
    @objc private func menuQuit() { NSApp.perform(#selector(NSApplication.terminate(_:)), with: nil, afterDelay: 0) }
    private func openNotesFolder() { NSWorkspace.shared.open(pipeline.vault.root) }

    private func chooseNotesFolder() {
        guard !isTerminating, let selected = NotesFolder.choose(current: NotesFolder.configuredRoot()) else { return }
        guard selected != pipeline.vault.root.standardizedFileURL.resolvingSymlinksInPath() else {
            showToast(Toast(style: .success, title: "Notes folder saved", subtitle: selected.path))
            return
        }
        let alert = NSAlert()
        alert.messageText = "Restart to use the new notes folder"
        alert.informativeText = "\(selected.path) will be used after restart. Until then, captures continue in the current folder. Existing notes stay in place."
        alert.addButton(withTitle: "Restart Now")
        alert.addButton(withTitle: "Later")
        if alert.runModal() == .alertFirstButtonReturn { onRelaunchRequested?() }
    }
}

extension AppController: CaptureQueueHost {
    func captureStaged(_ capture: PendingCapture, outsideSession: Bool, previousNotice: String?) async {
        let session = await pipeline.currentSession()
        var sectionSuffix = ""
        if session != nil, let destination = try? await pipeline.sessionDestination(),
           let section = await pipeline.section(of: destination) {
            sectionSuffix = " › \(section)"
        }
        guard presentsUI, captures.isPending(capture.id), !isTerminating else { return }
        if outsideSession {
            showTitlePicker(for: capture.id)
            if let previousNotice { showPreviousCaptureNotice(previousNotice) }
            return
        }
        pendingToastID = capture.id
        // Fold the notice into this toast so it cannot hide it.
        let subtitle = [capture.subtitle, previousNotice].compactMap { $0 }.joined(separator: " · ")
        let saved = Toast(style: .success,
                          title: session.map { "Added to \($0.name)\(sectionSuffix)" } ?? "Saved to \(Vault.inboxTitle)",
                          subtitle: subtitle, hint: .init(key: capture.trigger.hotkey.displayString, label: "choose note"),
                          action: .init(title: "Add a thought") { [weak self, path = session?.notePath] in
                              self?.openThought(for: capture, sessionPath: path)
                          })
        if previousNotice != nil { onToast?(saved) }
        toast.show(saved)
    }

    func pendingCaptureReleased() {
        pendingToastID = nil
        retryWarningShown = false
        if presentsUI { toast.dismiss(expire: false) }
        if !captures.isStagingCapture, let message = deferredThoughtWarning {
            deferredThoughtWarning = nil
            showThoughtWarning(message)
        }
    }

    func captureCommitted(_ saved: SavedCapture) async {
        lastCapture = (saved.captureID, saved.destination)
        reviewRevision += 1
        if let review, !isTerminating,
           saved.destination.url.standardizedFileURL == pipeline.vault.url(forRelativePath: review.model.notePath).standardizedFileURL,
           !review.model.timeline.contains(where: { $0.id == saved.captureID }) {
            reviewChangeTask?.cancel()
            review.panel.setUpdateNotice("New captures available")
        }
    }

    func captureSaved(_ saved: SavedCapture, outsideSession: Bool) async {
        let session = outsideSession ? await pipeline.currentSession() : nil
        let title = "\(outsideSession ? "Added" : "Saved") to \(saved.destination.title)"
            + (saved.section.map { " › \($0)" } ?? "")
            + (session.map { " · " + Self.stillActive($0.name) } ?? "")
        if captures.pending == nil { showToast(Toast(style: .success, title: title, duration: 1.6)) }
    }

    func captureHeldForChoice(_ capture: PendingCapture, error: Error) {
        pendingToastID = nil
        if let routerError = error as? RouterError,
           case .ambiguous(let candidates) = routerError {
            showAmbiguousDestinationPicker(candidates, capture: capture)
        } else {
            showRetrySaveFailure(error, capture: capture)
        }
    }

    func previousCaptureWillRetry(destination: Destination?) {
        showPreviousCaptureRecoveryNotice(destination: destination)
    }

    func captureSaveFailed(_ error: Error) { reportUserSaveFailure(error, title: "Couldn't save capture") }

    func captureJournalFailed(_ error: Error) { report(error, title: "Couldn't journal capture") }

    func noteSaved(_ saved: SavedCapture, pinFailed: Bool) { showNoteSaveFeedback(saved, pinFailed: pinFailed) }
}
