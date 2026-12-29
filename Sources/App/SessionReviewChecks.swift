import AppKit
import CaptureKit
import Core
@_spi(Checks) import OverlayKit

@MainActor
func checkSessionReviewFlow() async throws {
    let pdf = URL(fileURLWithPath: "/tmp/Lecture #1.pdf")
    let skim = "net.sourceforge.skim-app.skim"
    guard ReviewSource.pageLink(for: pdf, page: 12, bundleID: skim)?.absoluteString == "skim:///tmp/Lecture%20%231.pdf#page=12",
          ReviewSource.pageLink(for: pdf, page: 12, bundleID: "com.apple.Preview") == nil,
          ReviewSource.pageLink(for: pdf, page: 0, bundleID: skim) == nil else {
        throw SelfTestFailure("Page links must preserve the PDF path and respect the default reader")
    }
    let previousFocus = OverlayPanel.simulatesFocus
    OverlayPanel.simulatesFocus = true
    defer { OverlayPanel.simulatesFocus = previousFocus }
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("review-flow-\(UUID())")
    defer { try? FileManager.default.removeItem(at: root) }
    let pipeline = try await CapturePipeline.open(vaultRoot: root.appendingPathComponent("Vault"),
                                                  stateDirectory: root.appendingPathComponent("State"), calendar: .current)
    let controller = AppController(pipeline: pipeline)
    func saveText(_ text: String, source: CaptureSource) async throws -> SavedCapture {
        let pending = PendingCapture(trigger: .selection, content: .text(text), source: source, subtitle: text)
        return try await pipeline.commit(pipeline.prepare(pending))
    }
    let inbox = try await saveText("Unrelated", source: CaptureSource())
    let session = try await pipeline.startSession(name: "Systems/Scheduling")
    let article = "https://example.org/study#:~:text=Target"
    let source = CaptureSource(appName: "Reader", windowTitle: "Course", url: article)
    _ = try await saveText("Nearby", source: source)
    let saved = try await saveText("Target", source: source)
    try await pipeline.endSession()
    let current = try await pipeline.startSession(name: "Other/Scheduling")
    try await pipeline.setThought("Original", forCapture: saved.captureID, inNoteAt: saved.destination.url)
    try await pipeline.index.reindex(note: inbox.destination.url)
    guard let hit = try await pipeline.index.capture(id: saved.captureID),
          let ordinary = try await pipeline.index.capture(id: inbox.captureID) else {
        throw SelfTestFailure("Missing review search fixtures")
    }

    func keyPanel() -> OverlayPanel? {
        NSApp.windows.compactMap { $0 as? OverlayPanel }.first { $0.isKeyWindow && $0.isVisible }
    }
    func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap { descendants($0) } }
    let search = SearchPanelController()
    defer { search.dismiss(); controller.hideToastForChecks(); controller.thoughtEditorForChecks.dismiss() }
    try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, any Error>) in
        search.present(progressiveQuery: { _, publish in
            do {
                let rows = [ordinary, hit].map { controller.searchRow($0) }
                guard publish([SearchSection(title: "Recent", rows: rows)]), let panel = keyPanel() else {
                    throw SelfTestFailure("Review search fixture was not displayed")
                }
                let shortcut = try keyDownEvent(15, modifiers: .command)
                _ = panel.performKeyEquivalent(with: shortcut)
                guard search.isVisible else { throw SelfTestFailure("Review hijacked an ordinary search hit") }
                panel.sendEvent(try keyDownEvent(125))
                guard let root = panel.contentView,
                      let hint = descendants(root).compactMap({ $0 as? NSTextField }).first(where: { $0.stringValue == "Review" }),
                      !hint.isHiddenOrHasHiddenAncestor, root.bounds.contains(hint.convert(hint.bounds, to: root)) else {
                    throw SelfTestFailure("Review shortcut is missing or clipped in search")
                }
                guard publish([SearchSection(title: "Results", rows: rows.reversed())]),
                      panel.performKeyEquivalent(with: shortcut), !search.isVisible else {
                    throw SelfTestFailure("Command-R did not review a session result after reordering")
                }
                done.resume()
            } catch { done.resume(throwing: error) }
        }, actions: SearchActions(primary: { _ in }, open: { _ in }, reveal: { _ in }))
    }
    await controller.queuedActionForChecks?.value
    guard let panel = keyPanel(), let rootView = panel.contentView else { throw SelfTestFailure("Review did not open") }
    defer { panel.dismiss() }
    let views = descendants(rootView)
    guard views.contains(where: { ($0 as? NSTextField)?.stringValue == "Nearby" }),
          let selected = views.first(where: { $0.identifier?.rawValue == saved.captureID.uuidString }),
          selected.isAccessibilitySelected(),
          descendants(selected).contains(where: { ($0 as? NSButton)?.toolTip == article }),
          let edit = views.compactMap({ $0 as? NSButton }).first(where: { $0.title == "Edit thought" }) else {
        throw SelfTestFailure("Review failed to select the exact search capture alongside its neighbors")
    }
    guard edit.sendAction(edit.action, to: edit.target) else { throw SelfTestFailure("Review thought action failed") }
    await controller.queuedActionForChecks?.value
    let editor = controller.thoughtEditorForChecks
    guard editor.captureID == saved.captureID, editor.currentText == "Original", panel.isVisible else {
        throw SelfTestFailure("Review opened the wrong thought or lost the session")
    }
    guard let editing = keyPanel(), let draft = editing.firstResponder as? NSTextView else {
        throw SelfTestFailure("Missing review thought editor")
    }
    draft.string = "Draft from review"
    editing.sendEvent(try keyDownEvent(53))
    await controller.openThought(for: hit, captureID: saved.captureID).value
    guard editor.currentText == "Draft from review", let searching = keyPanel(),
          let searchDraft = searching.firstResponder as? NSTextView else {
        throw SelfTestFailure("Search did not resume the draft from review")
    }
    searchDraft.string = "Draft from search"
    searching.sendEvent(try keyDownEvent(53))
    guard edit.sendAction(edit.action, to: edit.target) else { throw SelfTestFailure("Could not reopen the review thought") }
    await controller.queuedActionForChecks?.value
    guard editor.currentText == "Draft from search" else {
        throw SelfTestFailure("Review restored an older draft after editing in search")
    }
    // The cache can point to a different Markdown file containing a copy of the marker.
    let original = try Data(contentsOf: saved.destination.url)
    let copy = pipeline.vault.root.appendingPathComponent("Copy.md")
    try original.write(to: copy)
    try Data("# Scheduling\n".utf8).write(to: saved.destination.url)
    try await pipeline.index.reindex(note: saved.destination.url)
    try await pipeline.index.reindex(note: copy)
    try original.write(to: saved.destination.url)
    guard let text = keyPanel()?.firstResponder as? NSTextView else { throw SelfTestFailure("Missing thought editor") }
    text.string = "Updated"
    await controller.saveThought(saved.captureID, text: "Updated", editorInstance: editor.instanceID).value
    await controller.queuedActionForChecks?.value
    guard try Data(contentsOf: copy) == original else { throw SelfTestFailure("Review edited another note with the same capture ID") }
    guard descendants(rootView).contains(where: { ($0 as? NSTextField)?.stringValue == "Updated" }),
          await pipeline.currentSession() == current,
          try await pipeline.savedThought(forCapture: saved.captureID, inNoteAt: saved.destination.url) == "Updated" else {
        throw SelfTestFailure("Saving a thought did not refresh the reviewed session or disturbed the active session")
    }
    editor.dismiss()
    panel.dismiss()

    controller.chooseSessionToReview()
    await controller.queuedActionForChecks?.value
    guard let picker = controller.inputForChecks, picker.selectedValueForChecks == current.notePath else {
        throw SelfTestFailure("Review picker did not select the active session")
    }
    _ = picker.handleKeyForChecks(try keyDownEvent(36))
    await controller.queuedActionForChecks?.value
    guard let empty = keyPanel(), let view = empty.contentView,
          descendants(view).contains(where: { ($0 as? NSTextField)?.stringValue == "No captures in this session yet." }),
          await pipeline.currentSession() == current, current.notePath != session.notePath else {
        throw SelfTestFailure("Reviewing the active session did not open its exact path")
    }
    empty.dismiss()

    controller.reviewCurrentSession()
    await controller.queuedActionForChecks?.value
    guard let live = keyPanel(), let liveView = live.contentView,
          descendants(liveView).contains(where: { ($0 as? NSTextField)?.stringValue == "No captures in this session yet." }) else {
        throw SelfTestFailure("Review Current Session did not use the active file")
    }
    let unchanged = try await pipeline.sessionReview(notePath: current.notePath)
    guard await pipeline.reviewUpdateNotice(since: unchanged) == nil else {
        throw SelfTestFailure("Unchanged session requested a refresh")
    }
    let incoming = try await saveText("A new passage", source: source)
    guard await pipeline.reviewUpdateNotice(since: unchanged) == "New captures available" else {
        throw SelfTestFailure("Session comparison missed an appended capture")
    }
    await controller.captureCommitted(incoming)
    func visibleLabel(_ text: String) -> Bool {
        descendants(liveView).contains { ($0 as? NSTextField)?.stringValue == text && !$0.isHiddenOrHasHiddenAncestor }
    }
    guard visibleLabel("New captures available"), !visibleLabel("A new passage"),
          live.performKeyEquivalent(with: try keyDownEvent(15, modifiers: .command)) else {
        throw SelfTestFailure("New captures should wait for a reader-initiated refresh")
    }
    await controller.queuedActionForChecks?.value
    guard visibleLabel("A new passage"), !visibleLabel("New captures available"),
          await pipeline.currentSession() == current else {
        throw SelfTestFailure("Refresh did not update the open session in place")
    }
    live.dismiss()

    let pending = PendingCapture(trigger: .selection, content: .text("Toast excerpt"), source: source, subtitle: "Toast excerpt")
    await controller.captures.stage(pending)
    let buttons = NSApp.windows.filter(\.isVisible).compactMap(\.contentView).flatMap(descendants).compactMap { $0 as? NSButton }
    guard let add = buttons.first(where: { $0.title == "Add a thought" }), add.sendAction(add.action, to: add.target),
          let toastEditor = keyPanel(), let toastDraft = toastEditor.firstResponder as? NSTextView else {
        throw SelfTestFailure("Capture toast did not open its thought editor")
    }
    toastDraft.string = "Draft from toast"
    toastEditor.sendEvent(try keyDownEvent(53))
    await controller.drainCaptures()
    guard let toastHit = try await pipeline.index.capture(id: pending.id) else { throw SelfTestFailure("Missing toast capture") }
    await controller.openThought(for: toastHit, captureID: pending.id).value
    guard editor.currentText == "Draft from toast" else { throw SelfTestFailure("Search lost a session draft from the toast") }
    editor.dismiss()

    controller.chooseSessionToReview()
    await controller.queuedActionForChecks?.value
    guard let otherPicker = controller.inputForChecks, let pickerRoot = keyPanel()?.contentView,
          let filter = descendants(pickerRoot).compactMap({ $0 as? NSTextField }).first(where: \.isEditable) else {
        throw SelfTestFailure("Missing session picker")
    }
    filter.stringValue = "Systems/"
    otherPicker.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: filter))
    _ = otherPicker.handleKeyForChecks(try keyDownEvent(125))
    guard otherPicker.selectedValueForChecks == session.notePath else { throw SelfTestFailure("Missing ended session") }
    _ = otherPicker.handleKeyForChecks(try keyDownEvent(36))
    await controller.queuedActionForChecks?.value
    guard let ended = keyPanel(), let content = ended.contentView,
          descendants(content).contains(where: { ($0 as? NSTextField)?.stringValue == "Updated" }),
          await pipeline.currentSession() == current else {
        throw SelfTestFailure("Choosing an ended session opened a different file or resumed it")
    }
    guard let editOriginal = descendants(content).compactMap({ $0 as? NSButton }).first(where: { $0.title == "Edit thought" }),
          editOriginal.sendAction(editOriginal.action, to: editOriginal.target) else {
        throw SelfTestFailure("Missing thought action on the original session")
    }
    await controller.queuedActionForChecks?.value
    guard let editing = keyPanel(), let draft = editing.firstResponder as? NSTextView else {
        throw SelfTestFailure("Missing editor for original session")
    }
    draft.string = "Draft for original"
    editing.resignKey()
    controller.acquiredSelectionForChecks = PendingCapture(trigger: .selection, content: .text("Another passage"),
                                                           source: source, subtitle: "Another passage")
    controller.capture(.selection, context: FrontmostContext(appName: "Reader", bundleIdentifier: nil,
                                                           processIdentifier: 1, windowTitle: nil))
    await controller.drainCaptures()
    guard ended.isVisible, ended.simulatedOrderedBelow == editing.windowNumber,
          !ended.isKeyWindow, !editing.isKeyWindow, editor.currentText == "Draft for original" else {
        throw SelfTestFailure("Capture restored review above the open thought or took focus")
    }
    editing.makeKey()
    editing.sendEvent(try keyDownEvent(53))
    ended.dismiss()

    // A Markdown copy has the very same capture UUID but its own saved thought.
    let duplicate = "Sessions/Copy.md"
    try original.write(to: pipeline.vault.url(forRelativePath: duplicate))
    controller.chooseSessionToReview()
    await controller.queuedActionForChecks?.value
    guard let copyPicker = controller.inputForChecks, let copyRoot = keyPanel()?.contentView,
          let copyField = descendants(copyRoot).compactMap({ $0 as? NSTextField }).first(where: \.isEditable) else {
        throw SelfTestFailure("Missing review picker for the copied session")
    }
    copyField.stringValue = duplicate
    copyPicker.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: copyField))
    _ = copyPicker.handleKeyForChecks(try keyDownEvent(125))
    guard copyPicker.selectedValueForChecks == duplicate else { throw SelfTestFailure("Missing copied session") }
    _ = copyPicker.handleKeyForChecks(try keyDownEvent(36))
    await controller.queuedActionForChecks?.value
    guard let copiedPanel = keyPanel(), let copied = copiedPanel.contentView,
          let editCopy = descendants(copied).compactMap({ $0 as? NSButton }).first(where: { $0.title == "Edit thought" }),
          editCopy.sendAction(editCopy.action, to: editCopy.target) else {
        throw SelfTestFailure("Missing thought action on copied session")
    }
    defer { copiedPanel.dismiss() }
    await controller.queuedActionForChecks?.value
    guard editor.captureID == saved.captureID, editor.currentText == "Original" else {
        throw SelfTestFailure("The original session's draft hid a copied session's saved thought")
    }
}
