import AppKit
@_spi(Checks) import OverlayKit

@MainActor
private func reviewSample() -> (groups: [[SessionReviewRow]], timeline: [SessionReviewRow]) {
    let blog = "A note on round-robin scheduling"
    let first = SessionReviewRow(id: UUID(), source: blog, detail: "example.org", time: "10:04",
        excerpt: "A shorter time slice improves responsiveness, but increases context-switch overhead.",
        thought: "A shorter slice helps interactive work, but frequent switching has a cost.",
        sourceLabel: "Choosing a time slice", sourceLocation: "https://example.org/post#choosing-a-time-slice",
        canEditThought: true, imageLoader: nil)
    let second = SessionReviewRow(id: UUID(), source: "Operating Systems · Lecture 4.pdf", detail: "PDF", time: "10:08",
        excerpt: "Each ready process gets one time quantum before moving to the back of the ready queue.",
        thought: nil, sourceLabel: "Page 12 · Open PDF", canEditThought: true, imageLoader: nil)
    let third = SessionReviewRow(id: UUID(), source: blog, detail: "example.org", time: "10:12",
        excerpt: "A single time slice can behave differently for interactive and CPU-bound jobs.",
        thought: nil, sourceLabel: "Open passage", sourceLocation: "https://example.org/post#:~:text=A%20single%20time%20slice",
        canEditThought: true, imageLoader: nil)
    return ([[first, third], [second]], [first, second, third])
}

@MainActor
private func reviewImages() -> [SessionReviewRow] {
    [SessionReviewRow(id: UUID(), source: "Lecture 4.pdf", detail: "PDF", time: "11:21", excerpt: "",
                      thought: nil, sourceLabel: "Page 18 · Open PDF", canEditThought: true, imageLoader: { excerptImage() }),
     SessionReviewRow(id: UUID(), source: "Lecture 4.pdf", detail: "PDF", time: "11:22", excerpt: "",
                      thought: "Compare this with the first example.", sourceLabel: nil, canEditThought: true, imageLoader: { nil })]
}

@MainActor
func saveSessionReviewPreviews(_ save: (NSView, String) throws -> Void) async throws {
    let review = reviewSample()
    try save(await OverlayPreview.sessionReview(title: "Scheduling", folder: "Operating Systems", groups: review.groups,
                                                 timeline: review.timeline), "session-review-source")
    try save(await OverlayPreview.sessionReview(title: "Scheduling", folder: "Operating Systems", groups: review.groups,
                                                 timeline: review.timeline, focus: review.timeline[1].id, byTime: true), "session-review-time")
    let images = reviewImages()
    try save(await OverlayPreview.sessionReview(title: "Scheduling", folder: "Operating Systems", groups: [images],
                                                 timeline: images, focus: images.last?.id), "session-review-images")
}

@MainActor
func checkSessionReview() async throws {
    let review = SessionReviewPanel()
    let editor = ThoughtEditorPanel()
    defer { editor.dismiss(); review.dismiss() }
    let sample = reviewSample()
    let first = sample.timeline[0]
    var source: UUID?
    var closes = 0
    var refreshes = 0
    review.present(title: "Scheduling", folder: "Operating Systems", groups: sample.groups, timeline: sample.timeline,
                   focus: nil, onThought: { id in
        editor.present(captureID: id, content: .init(sourceTitle: first.source, excerpt: .text(first.excerpt)),
                       handlers: .init(onSave: { _ in }, onClose: { _ in }))
    }, onSource: { source = $0 }, onRefresh: { refreshes += 1 }, onClose: { closes += 1 })
    let panel = try currentPanel()
    guard let root = panel.contentView,
          let mode = descendants(root).compactMap({ $0 as? NSSegmentedControl }).first,
          let scroll = descendants(root).compactMap({ $0 as? NSScrollView }).first,
          let document = scroll.documentView else { throw GalleryError("Missing review controls") }
    func times() -> [String] { labels(in: document).filter { $0.hasPrefix("10:") } }
    func buttons() -> [NSButton] { descendants(document).compactMap { $0 as? NSButton } }
    func switchView(to index: Int) throws {
        mode.selectedSegment = index
        try require(mode.sendAction(mode.action, to: mode.target), "Review mode was not clickable")
    }
    try require(mode.selectedSegment == 0 && times() == ["10:04", "10:12", "10:08"]
                && labels(in: document).filter { $0.hasPrefix(first.source) }.count == 1,
                "Review did not start grouped by source")
    try require(labels(in: root).contains("Scheduling") && labels(in: root).contains("Operating Systems")
                && labels(in: root).contains(where: { $0 == first.thought }) && buttons().filter { $0.title == "Add a thought" }.count == 2,
                "Review omitted session context, saved thought or add actions")
    try key(124)
    try require(mode.selectedSegment == 1, "Right arrow did not select By time")
    try key(123)
    try require(mode.selectedSegment == 0, "Left arrow did not select By source")
    try switchView(to: 1)
    try require(times() == ["10:04", "10:08", "10:12"], "By time ignored the timeline")
    guard let open = buttons().first(where: { $0.title.contains("Choosing a time slice") }) else {
        throw GalleryError("Source action missing")
    }
    open.performClick(nil)
    try require(source == first.id, "Source action used the wrong capture")
    panel.makeFirstResponder(open)
    try key(125, modifiers: .option)
    try require((panel.firstResponder as? NSView)?.superview?.identifier?.rawValue == sample.timeline[1].id.uuidString,
                "Option-Down did not focus the next capture")
    try key(126, modifiers: .option)
    try require((panel.firstResponder as? NSView)?.superview?.identifier?.rawValue == first.id.uuidString,
                "Option-Up did not focus the previous capture")
    panel.makeFirstResponder(open)
    try key(48)
    try require((panel.firstResponder as? NSButton)?.title == "Edit thought", "Tab missed the thought action")
    try key(36)
    try require(editor.captureID == first.id && panel.isVisible && closes == 0, "Editing dismissed the session or targeted another capture")
    review.update(groups: sample.groups, timeline: sample.timeline, focus: first.id)
    try require(mode.selectedSegment == 1 && !panel.isKeyWindow && editor.isVisible, "Refresh reset the mode or stole keyboard focus")
    editor.dismiss()
    panel.makeKey()

    let entries = (0..<36).map { i in
        SessionReviewRow(id: UUID(), source: "Journal", detail: "Notes", time: "11:\(i)", excerpt: "Entry \(i)",
                         thought: nil, sourceLabel: nil, canEditThought: false, imageLoader: nil)
    }
    let target = entries[12]
    let groups = [Array(entries.reversed())]
    review.update(groups: groups, timeline: entries, focus: target.id)
    func highlightedY() throws -> CGFloat {
        guard let item = descendants(document).first(where: { $0.identifier?.rawValue == target.id.uuidString }) else {
            throw GalleryError("Missing jump target")
        }
        let frame = document.convert(item.bounds, from: item)
        try require(item.isAccessibilitySelected() && scroll.documentVisibleRect.contains(frame),
                    "Jump target was not highlighted and visible (\(frame), viewport \(scroll.documentVisibleRect))")
        return frame.minY - scroll.documentVisibleRect.minY
    }
    try require(try highlightedY() >= 0 && scroll.documentVisibleRect.minY > 0, "Review failed to scroll to the requested capture")
    try require(buttons().isEmpty, "Unavailable source or non-capture thought actions were exposed")
    try switchView(to: 0)
    let before = try highlightedY()
    let expanded = [[first], groups[0]]
    review.update(groups: expanded, timeline: [first] + entries, focus: nil)
    try require(abs(try highlightedY() - before) < 1, "Refresh moved the visible capture when a preceding row changed")
    guard let middle = document.subviews.first(where: { $0.identifier?.rawValue == entries[10].id.uuidString }) else {
        throw GalleryError("Missing grouped capture")
    }
    scroll.contentView.scroll(to: NSPoint(x: 0, y: middle.frame.minY + 5))
    scroll.reflectScrolledClipView(scroll.contentView)
    try require(labels(in: root).contains(where: { $0.contains("Journal · Notes · Operating Systems") }),
                "Offscreen group heading was not shown in the breadcrumb")
    // The search highlight stays selected, but a reader who scrolls away keeps their place.
    scroll.contentView.scroll(to: NSPoint(x: 0, y: 30))
    scroll.reflectScrolledClipView(scroll.contentView)
    guard let anchor = document.subviews.first(where: { $0.frame.intersects(scroll.documentVisibleRect) }),
          let anchorID = anchor.identifier else { throw GalleryError("Missing visible capture") }
    let anchorOffset = anchor.frame.minY - scroll.documentVisibleRect.minY
    try switchView(to: 1)
    guard let movedAnchor = document.subviews.first(where: { $0.identifier == anchorID }) else {
        throw GalleryError("Visible capture disappeared after switching")
    }
    try require(abs(movedAnchor.frame.minY - scroll.documentVisibleRect.minY - anchorOffset) < 1,
                "Switching order lost the reader's capture and offset")
    let inserted = SessionReviewRow(id: UUID(), source: "Earlier source", detail: "Notes", time: "09:59",
                                    excerpt: "Earlier capture", thought: nil, sourceLabel: nil,
                                    canEditThought: false, imageLoader: nil)
    review.update(groups: [[inserted]] + expanded, timeline: [inserted, first] + entries, focus: nil)
    guard let refreshedAnchor = document.subviews.first(where: { $0.identifier == anchorID }) else {
        throw GalleryError("Visible capture disappeared after refresh")
    }
    try require(abs(refreshedAnchor.frame.minY - scroll.documentVisibleRect.minY - anchorOffset) < 1,
                "Refresh lost the reader's capture and offset")
    review.setUpdateNotice("New captures available")
    guard let noticedAnchor = document.subviews.first(where: { $0.identifier == anchorID }) else {
        throw GalleryError("Visible capture disappeared after showing notice")
    }
    try require(abs(noticedAnchor.frame.minY - scroll.documentVisibleRect.minY - anchorOffset) < 1,
                "Update notice moved the reader's capture")
    try require(labels(in: root).contains("New captures available"), "Update notice missing")
    guard let refresh = descendants(root).compactMap({ $0 as? NSButton }).first(where: { $0.title == "Refresh" }) else {
        throw GalleryError("Update notice has no refresh action")
    }
    refresh.performClick(nil)
    try key(15, modifiers: .command, characters: "r")
    try require(refreshes == 2, "Refresh action or shortcut failed")
    review.setUpdateNotice(nil)
    try require(!labels(in: root).contains("New captures available"), "Update notice did not clear")
    review.setTemporarilyHidden(true)
    try require(!panel.isVisible && closes == 0, "Temporary hide dismissed the review")
    review.setTemporarilyHidden(false)
    try require(panel.isVisible && !panel.isKeyWindow, "Restoring review stole focus or failed")
    panel.makeKey()
    try key(53)
    try require(!panel.isVisible && closes == 1, "Escape failed to close the session exactly once")

    let last = sample.timeline[2]
    var added: UUID?
    review.present(title: "Scheduling", folder: "", groups: [entries, [last]], timeline: entries + [last],
                   focus: last.id, onThought: { added = $0 }, onSource: { _ in }, onClose: { closes += 1 })
    let reopened = try currentPanel()
    guard let action = reopened.firstResponder as? NSButton else { throw GalleryError("Jump did not focus a capture action") }
    try require(action.title == "Add a thought" && !action.visibleRect.isEmpty, "Jump action was off screen or incorrect")
    try key(36)
    try require(added == last.id, "Return missed the jumped-to capture")
    review.dismiss()
    try require(!reopened.isVisible && closes == 2, "Programmatic dismissal did not close the review")
    review.setTemporarilyHidden(false)
    try require(!reopened.isVisible, "Temporary restore revived a dismissed review")

    let passage = (1...20).map { "Line \($0)" }.joined(separator: "\n")
    let long = SessionReviewRow(id: UUID(), source: "Lecture", detail: "PDF", time: "11:20", excerpt: passage,
                                thought: nil, sourceLabel: nil, canEditThought: false, imageLoader: nil)
    let rows = reviewImages() + [long]
    let preview = await OverlayPreview.sessionReview(title: "Lecture", folder: "", groups: [rows], timeline: rows)
    let fields = descendants(preview).compactMap { $0 as? NSTextField }
    try require(fields.contains { $0.stringValue == passage && $0.maximumNumberOfLines == 0 && $0.frame.height > 280 },
                "Multiline capture was truncated")
    try require(descendants(preview).compactMap { $0 as? NSImageView }.contains { $0.image?.size == NSSize(width: 440, height: 260) }
                && fields.contains { $0.stringValue == "Image unavailable" && !$0.isHidden }
                && labels(in: preview).contains(where: { $0 == rows[1].thought }), "Image, missing asset fallback or thought absent")
    let empty = await OverlayPreview.sessionReview(title: "New", folder: "", groups: [], timeline: [])
    try require(labels(in: empty).contains("No captures in this session yet."), "Missing empty session state")
    print("Session review checks passed (ordering, focus, actions, scrolling, refresh, images, excerpts and empty state).")
}
