import AppKit

package struct SessionReviewRow: Sendable {
    package let id: UUID
    package let source: String
    package let detail: String
    package let time: String
    package let excerpt: String
    package let thought: String?
    package let sourceLabel: String?
    package let sourceLocation: String?
    package let canEditThought: Bool
    package let imageLoader: (@MainActor () async -> NSImage?)?

    package init(id: UUID, source: String, detail: String, time: String, excerpt: String, thought: String?,
                 sourceLabel: String?, sourceLocation: String? = nil, canEditThought: Bool, imageLoader: (@MainActor () async -> NSImage?)?) {
        self.id = id
        self.source = source
        self.detail = detail
        self.time = time
        self.excerpt = excerpt
        self.thought = thought
        self.sourceLabel = sourceLabel
        self.sourceLocation = sourceLocation
        self.canEditThought = canEditThought
        self.imageLoader = imageLoader
    }
}

@MainActor
package final class SessionReviewPanel {
    private var panel: OverlayPanel?
    private var temporarilyHidden = false
    package init() {}

    package func present(title: String, folder: String, groups: [[SessionReviewRow]], timeline: [SessionReviewRow],
                         focus: UUID?, onThought: @escaping (UUID) -> Void, onSource: @escaping (UUID) -> Void,
                         onRefresh: (() -> Void)? = nil, onClose: @escaping () -> Void) {
        dismiss()
        let screen = NSScreen.screens.first { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) } ?? NSScreen.main
        let height = (screen?.visibleFrame.height ?? 900) * (1 - OverlayTheme.panelTopFraction) - OverlayTheme.padding
        let view = SessionReviewView(title: title, folder: folder, maxHeight: height)
        view.onThought = onThought
        view.onSource = onSource
        view.onRefresh = onRefresh
        view.update(groups: groups, timeline: timeline, focus: focus)
        let panel = OverlayPanel(interactive: true, size: view.frame.size)
        self.panel = panel
        temporarilyHidden = false
        panel.title = title
        panel.isSticky = true
        panel.onKey = { [weak view] in view?.handleKey($0) ?? false }
        panel.onDismiss = { [weak view] in view?.stopLoading() }
        panel.onClose = { [weak self] in
            self?.panel = nil
            self?.temporarilyHidden = false
            onClose()
        }
        panel.present(content: view)
        view.focusInitialControl()
    }

    package func update(groups: [[SessionReviewRow]], timeline: [SessionReviewRow], focus: UUID?, title: String? = nil) {
        if let title { panel?.title = title }
        (panel?.contentView as? SessionReviewView)?.update(groups: groups, timeline: timeline, focus: focus, title: title)
    }

    package func setUpdateNotice(_ message: String?) {
        (panel?.contentView as? SessionReviewView)?.setUpdateNotice(message)
    }

    package func setTemporarilyHidden(_ hidden: Bool, below editor: ThoughtEditorPanel? = nil) {
        guard let panel, temporarilyHidden != hidden else { return }
        temporarilyHidden = hidden
        if hidden { panel.orderOut(nil) }
        else if let number = editor?.visibleWindowNumber { panel.order(.below, relativeTo: number) }
        else { panel.orderFrontRegardless() }
    }

    package func dismiss() { panel?.dismiss() }
}

/// Explicit Tab navigation also works when macOS's keyboard navigation setting is off.
private final class ReviewButton: NSButton {
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

private final class ReviewOrder: NSSegmentedControl {
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

@MainActor
final class SessionReviewView: OverlaySurface {
    private static let header: CGFloat = 72
    private static let noticeHeight: CGFloat = 32
    private let order = ReviewOrder(labels: ["By source", "By time"], trackingMode: .selectOne, target: nil, action: nil)
    private let close = ReviewButton()
    private let scroll = NSScrollView()
    private let document = FlippedView()
    private let folderLabel = NSTextField(labelWithString: "")
    private let heading = NSTextField(labelWithString: "")
    private let notice = FlippedView()
    private let noticeLabel = NSTextField(labelWithString: "")
    private let refresh = ReviewButton(title: "Refresh", target: nil, action: nil)
    private let folder: String
    private let maxHeight: CGFloat
    private var groups: [[SessionReviewRow]] = []
    private var timeline: [SessionReviewRow] = []
    private var rows: [ReviewEntry] = []
    private var focus: UUID?
    var onThought: ((UUID) -> Void)?
    var onSource: ((UUID) -> Void)?
    var onRefresh: (() -> Void)?

    init(title: String, folder: String, maxHeight: CGFloat = 620, byTime: Bool = false) {
        self.maxHeight = min(620, maxHeight)
        self.folder = folder
        super.init(size: NSSize(width: 620, height: self.maxHeight))
        close.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: "Close session review")
        close.isBordered = false
        close.contentTintColor = OverlayTheme.secondaryColor
        close.setAccessibilityLabel("Close session review")
        close.toolTip = "Close session review (Esc)"
        close.target = self
        close.action = #selector(closeReview)
        close.frame = NSRect(x: bounds.width - 38, y: 23, width: 26, height: 26)
        order.selectedSegment = byTime ? 1 : 0
        order.target = self
        order.action = #selector(changeOrder)
        order.setAccessibilityLabel("Group session by")
        order.setAccessibilityHelp("Use Option-Up and Option-Down to move between captures.")
        order.frame = NSRect(x: close.frame.minX - 160, y: 20, width: 152, height: 32)

        let width = order.frame.minX - 32
        folderLabel.stringValue = folder
        folderLabel.font = OverlayTheme.snippetFont
        folderLabel.textColor = OverlayTheme.secondaryColor
        folderLabel.frame = NSRect(x: 14, y: 14, width: width, height: 17)
        heading.stringValue = title
        heading.font = OverlayTheme.editorHeadingFonts[0]
        heading.frame = NSRect(x: 14, y: 32, width: width, height: 28)
        for field in [folderLabel, heading] {
            field.lineBreakMode = .byTruncatingTail
            field.toolTip = field.stringValue
        }
        let divider = SeparatorView()
        divider.frame = NSRect(x: 0, y: Self.header - OverlayTheme.borderWidth, width: bounds.width, height: OverlayTheme.borderWidth)
        scroll.frame = NSRect(x: 0, y: Self.header, width: bounds.width, height: bounds.height - Self.header)
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.documentView = document
        scroll.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(loadVisibleImages),
            name: NSView.boundsDidChangeNotification, object: scroll.contentView)
        notice.isHidden = true
        noticeLabel.font = OverlayTheme.snippetFont
        noticeLabel.textColor = OverlayTheme.secondaryColor
        noticeLabel.lineBreakMode = .byTruncatingTail
        noticeLabel.frame = NSRect(x: 14, y: 8, width: bounds.width - 110, height: 18)
        refresh.isBordered = false
        refresh.attributedTitle = attributed("Refresh", font: OverlayTheme.matchedSnippetFont, color: OverlayTheme.brandAccent)
        refresh.toolTip = "Refresh session (⌘R)"
        refresh.frame = NSRect(x: bounds.width - 82, y: 4, width: 68, height: 24)
        refresh.target = self
        refresh.action = #selector(refreshReview)
        notice.addSubview(noticeLabel)
        notice.addSubview(refresh)
        [folderLabel, heading, order, close, divider, notice, scroll].forEach(addSubview)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }

    @objc private func closeReview() { window?.close() }
    @objc private func changeOrder() { rebuild(jump: nil) }

    func update(groups: [[SessionReviewRow]], timeline: [SessionReviewRow], focus: UUID?, title: String? = nil) {
        if let title {
            heading.stringValue = title
            heading.toolTip = title
        }
        if window?.firstResponder === refresh { window?.makeFirstResponder(order) }
        noticeLabel.stringValue = ""
        notice.isHidden = true
        let jump = focus != nil && focus != self.focus ? focus : nil
        self.groups = groups
        self.timeline = timeline
        rebuild(jump: jump)
    }

    private func rebuild(jump: UUID?) {
        let viewport = scroll.documentVisibleRect
        let anchor = rows.first { $0.id == focus && $0.frame.intersects(viewport) }
            ?? rows.first { $0.frame.intersects(viewport) }
        let responder = window?.firstResponder as? NSView
        let activeRow = (responder as? ReviewEntry) ?? (responder?.superview as? ReviewEntry)
        let wasThought = activeRow?.thoughtButton === responder
        let wasEntry = activeRow === responder
        focus = jump ?? focus
        renderRows()
        // A legacy scrollbar takes space only after the document starts overflowing.
        if document.frame.width != scroll.contentSize.width { renderRows() }
        if let activeRow {
            let replacement = rows.first { $0.id == activeRow.id }
            let button = wasThought ? replacement?.thoughtButton : replacement?.sourceButton
            if wasEntry, let replacement { window?.makeFirstResponder(replacement) }
            else { window?.makeFirstResponder(button ?? order) }
        }
        if let jump, let target = rows.first(where: { $0.id == jump }) {
            scrollTo(target.frame.minY)
        } else if let anchor, let row = rows.first(where: { $0.id == anchor.id }) {
            let offset = min(viewport.minY - anchor.frame.minY, max(0, row.frame.height - 1))
            scrollTo(row.frame.minY + offset)
        } else {
            scrollTo(anchor == nil ? 0 : viewport.minY)
        }
        loadVisibleImages()
    }

    private func renderRows() {
        stopLoading()
        document.subviews = []
        rows.removeAll()
        let sections = order.selectedSegment == 0 ? groups : timeline.map { [$0] }
        let width = scroll.contentSize.width
        var y: CGFloat = 0
        for section in sections {
            guard let source = section.first else { continue }
            let breadcrumb = [source.source, source.detail, folder].filter { !$0.isEmpty }.joined(separator: " · ")
            for (index, item) in section.enumerated() {
                let row = ReviewEntry(item, width: width, breadcrumb: breadcrumb, heading: index == 0,
                                      first: rows.isEmpty, selected: item.id == focus)
                row.frame.origin.y = y
                row.sourceButton?.target = self
                row.sourceButton?.action = #selector(openSource(_:))
                row.thoughtButton?.target = self
                row.thoughtButton?.action = #selector(editThought(_:))
                rows.append(row)
                document.addSubview(row)
                y += row.frame.height
            }
        }
        if rows.isEmpty {
            let empty = NSTextField(labelWithString: "No captures in this session yet.")
            empty.font = OverlayTheme.messageFont
            empty.textColor = OverlayTheme.secondaryColor
            empty.alignment = .center
            empty.frame = NSRect(x: 0, y: 32, width: width, height: 20)
            document.addSubview(empty)
            y = OverlayTheme.noResultsHeight
        }
        layoutDocument(width: width, height: y)
    }

    private func layoutDocument(width: CGFloat, height: CGFloat) {
        let noticeHeight = notice.isHidden ? 0 : Self.noticeHeight
        let size = NSSize(width: bounds.width, height: min(maxHeight, Self.header + noticeHeight + height))
        if let panel = window as? OverlayPanel { panel.resizeContent(to: size, animated: false) }
        else { setFrameSize(size) }
        notice.frame = NSRect(x: 0, y: Self.header, width: size.width, height: noticeHeight)
        scroll.frame = NSRect(x: 0, y: Self.header + noticeHeight, width: size.width,
                              height: size.height - Self.header - noticeHeight)
        document.frame.size = NSSize(width: width, height: height)
        layoutSubtreeIfNeeded()
    }

    private func scrollTo(_ y: CGFloat) {
        let clip = scroll.contentView
        let target = NSRect(origin: NSPoint(x: 0, y: y), size: clip.bounds.size)
        clip.scroll(to: clip.constrainBoundsRect(target).origin)
        scroll.reflectScrolledClipView(clip)
    }

    func setUpdateNotice(_ message: String?) {
        let visible = message?.isEmpty == false
        guard noticeLabel.stringValue != (message ?? "") else { return }
        noticeLabel.stringValue = message ?? ""
        guard notice.isHidden == visible else { return }
        let offset = scroll.documentVisibleRect.minY
        if !visible && window?.firstResponder === refresh { window?.makeFirstResponder(order) }
        notice.isHidden = !visible
        refresh.isEnabled = onRefresh != nil
        layoutDocument(width: document.frame.width, height: document.frame.height)
        if document.frame.width != scroll.contentSize.width { rebuild(jump: nil) }
        else { scrollTo(offset) }
    }

    @objc private func refreshReview() { onRefresh?() }

    /// Keep a screenful of images ahead of the reader, even in a session with many screenshots.
    @objc private func loadVisibleImages() {
        let viewport = scroll.documentVisibleRect
        let context: String
        if order.selectedSegment == 0, let first = rows.first(where: { $0.frame.intersects(viewport) }),
           viewport.minY >= first.frame.minY + first.headingHeight {
            context = first.breadcrumb
        } else {
            context = folder
        }
        if folderLabel.stringValue != context {
            folderLabel.stringValue = context
            folderLabel.toolTip = context
        }
        let area = scroll.documentVisibleRect.insetBy(dx: 0, dy: -scroll.contentSize.height)
        for row in rows { row.updateImage(in: area) }
    }
    func stopLoading() { for row in rows { row.imageTask?.cancel() } }
    func waitForImages() async { for row in rows { await row.imageTask?.value } }

    @objc private func openSource(_ sender: NSButton) {
        guard let row = sender.superview as? ReviewEntry else { return }
        onSource?(row.id)
    }
    @objc private func editThought(_ sender: NSButton) {
        guard let row = sender.superview as? ReviewEntry else { return }
        window?.makeFirstResponder(sender)
        onThought?(row.id)
    }

    func focusInitialControl() {
        if let row = rows.first(where: { $0.id == focus }), scroll.documentVisibleRect.contains(row.frame),
           let action = row.thoughtButton ?? row.sourceButton {
            window?.makeFirstResponder(action)
        } else {
            window?.makeFirstResponder(order)
        }
    }

    private func navigateCapture(forward: Bool) {
        guard !rows.isEmpty else { return }
        let responder = window?.firstResponder as? NSView
        let viewport = scroll.documentVisibleRect
        let active = rows.firstIndex { ($0 === responder || responder?.superview === $0) && $0.frame.intersects(viewport) }
        let visible = rows.firstIndex { $0.frame.intersects(viewport) } ?? 0
        let index = min(max((active ?? visible) + (forward ? 1 : -1), 0), rows.count - 1)
        let row = rows[index]
        if let action = row.thoughtButton ?? row.sourceButton { window?.makeFirstResponder(action) }
        else { window?.makeFirstResponder(row) }
        row.scrollToVisible(row.bounds.insetBy(dx: 0, dy: -8))
    }

    func handleKey(_ event: NSEvent) -> Bool {
        guard let window else { return false }
        let flags = event.shortcutFlags
        if PanelShortcuts.reviewSession.matches(event), onRefresh != nil {
            onRefresh?()
            return true
        }
        if flags == .option, event.keyCode == OverlayKeyCode.downArrow || event.keyCode == OverlayKeyCode.upArrow {
            navigateCapture(forward: event.keyCode == OverlayKeyCode.downArrow)
            return true
        }
        guard flags.isEmpty || flags == .shift else { return false }
        let responder = window.firstResponder
        switch event.keyCode {
        case OverlayKeyCode.tab:
            var controls: [NSControl] = [order, close]
            if !notice.isHidden && refresh.isEnabled { controls.append(refresh) }
            for row in rows { controls += [row.sourceButton, row.thoughtButton].compactMap { $0 } }
            let index = controls.firstIndex { $0 === responder } ?? 0
            let delta = event.shortcutFlags == .shift ? -1 : 1
            let next = controls[(index + delta + controls.count) % controls.count]
            window.makeFirstResponder(next)
            next.scrollToVisible(next.bounds.insetBy(dx: 0, dy: -8))
        case 123, 124: // Left, right
            guard responder === order else { return false }
            order.selectedSegment = event.keyCode == 123 ? 0 : 1
            changeOrder()
        case OverlayKeyCode.returnKey, OverlayKeyCode.keypadEnter, 49:
            if let button = responder as? ReviewButton { button.performClick(nil) }
            else if responder === order { order.selectedSegment = 1 - order.selectedSegment; changeOrder() }
            else { return false }
        case OverlayKeyCode.downArrow: scrollTo(scroll.documentVisibleRect.minY + 36)
        case OverlayKeyCode.upArrow: scrollTo(scroll.documentVisibleRect.minY - 36)
        case 121: scrollTo(scroll.documentVisibleRect.maxY - 24) // Page Down
        case 116: scrollTo(scroll.documentVisibleRect.minY - scroll.contentSize.height + 24) // Page Up
        case 115: scrollTo(0) // Home
        case 119: scrollTo(document.frame.height) // End
        default: return false
        }
        return true
    }
}

@MainActor
private final class ReviewEntry: FlippedView {
    let id: UUID
    let breadcrumb: String
    private(set) var headingHeight: CGFloat = 0
    override var acceptsFirstResponder: Bool { true }
    override func becomeFirstResponder() -> Bool { needsDisplay = true; return super.becomeFirstResponder() }
    override func resignFirstResponder() -> Bool { needsDisplay = true; return super.resignFirstResponder() }
    private(set) var sourceButton: NSButton?
    private(set) var thoughtButton: NSButton?
    private(set) var imageTask: Task<Void, Never>?
    private let imageLoader: (@MainActor () async -> NSImage?)?
    private var imageView: NSImageView?
    private var placeholder: NSTextField?
    private var thoughtRect = NSRect.zero
    private let selected: Bool

    init(_ item: SessionReviewRow, width: CGFloat, breadcrumb: String, heading: Bool, first: Bool, selected: Bool) {
        id = item.id
        self.breadcrumb = breadcrumb
        self.selected = selected
        imageLoader = item.imageLoader
        super.init(frame: NSRect(x: 0, y: 0, width: width, height: 0))
        identifier = NSUserInterfaceItemIdentifier(item.id.uuidString)
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel("\(item.source), \(item.time)")
        setAccessibilityHelp("Use Option-Up and Option-Down to move between captures.")
        setAccessibilitySelected(selected)
        let inset: CGFloat = 16
        let contentWidth = width - 2 * inset
        if !first {
            let divider = SeparatorView()
            let x = heading ? 0 : inset
            divider.frame = NSRect(x: x, y: 0, width: width - 2 * x, height: OverlayTheme.borderWidth)
            addSubview(divider)
        }
        var y: CGFloat = heading ? 14 : 10
        func append(_ text: String, font: NSFont, color: NSColor = OverlayTheme.textColor,
                    x: CGFloat = 16, detail: String = "") {
            let field = NSTextField(wrappingLabelWithString: text)
            field.font = font
            field.textColor = color
            field.maximumNumberOfLines = 0
            if !detail.isEmpty {
                let value = NSMutableAttributedString(attributedString: field.attributedStringValue)
                value.append(attributed("  " + detail, font: OverlayTheme.snippetFont, color: OverlayTheme.secondaryColor))
                field.attributedStringValue = value
            }
            let available = NSRect(x: x - 2, y: y, width: width - 2 * x + 4, height: .greatestFiniteMagnitude)
            let height = ceil(field.cell?.cellSize(forBounds: available).height ?? field.intrinsicContentSize.height)
            field.frame = NSRect(origin: available.origin, size: NSSize(width: available.width, height: height))
            addSubview(field)
            y += height
        }
        if heading {
            append(item.source, font: OverlayTheme.editorStrongFont, detail: item.detail)
            y += 10
            headingHeight = y
        }
        append(item.time, font: OverlayTheme.snippetFont, color: OverlayTheme.secondaryColor)
        y += 7
        if imageLoader != nil {
            // A fixed slot keeps the reader's scroll position stable while the asset loads.
            let image = NSImageView(frame: NSRect(x: inset, y: y, width: contentWidth, height: 210))
            image.imageScaling = .scaleProportionallyDown
            image.setAccessibilityLabel("Captured image")
            let status = NSTextField(labelWithString: "Loading image…")
            status.font = OverlayTheme.messageFont
            status.textColor = OverlayTheme.secondaryColor
            status.alignment = .center
            status.frame = NSRect(x: inset, y: image.frame.midY - 10, width: contentWidth, height: 20)
            addSubview(image)
            addSubview(status)
            imageView = image
            placeholder = status
            y = image.frame.maxY
        } else if !item.excerpt.isEmpty {
            append(item.excerpt, font: OverlayTheme.editorFont)
        }
        if let thought = item.thought, !thought.isEmpty {
            let top = y + 6
            y = top + 8
            append("My thought", font: OverlayTheme.matchedSnippetFont, color: OverlayTheme.secondaryColor, x: inset + 10)
            y += 2
            append(thought, font: OverlayTheme.editorFont, x: inset + 10)
            y += 8
            thoughtRect = NSRect(x: inset, y: top, width: contentWidth, height: y - top)
        }
        func action(_ title: String) -> NSButton {
            let button = ReviewButton(title: title, target: nil, action: nil)
            button.isBordered = false
            button.attributedTitle = attributed(title, font: OverlayTheme.matchedSnippetFont, color: OverlayTheme.brandAccent)
            button.lineBreakMode = .byTruncatingTail
            button.toolTip = title
            button.frame.size = NSSize(width: ceil(button.attributedTitle.size().width) + 10, height: 24)
            addSubview(button)
            return button
        }
        if let label = item.sourceLabel, !label.isEmpty {
            sourceButton = action(label + " ↗")
            if let location = item.sourceLocation {
                sourceButton?.toolTip = location
                sourceButton?.setAccessibilityHelp(location)
            }
        }
        if item.canEditThought { thoughtButton = action(item.thought?.isEmpty == false ? "Edit thought" : "Add a thought") }
        if sourceButton != nil || thoughtButton != nil {
            y += 6
            let reserved = thoughtButton.map { $0.frame.width + 8 } ?? 0
            if let sourceButton {
                sourceButton.frame.size.width = min(sourceButton.frame.width, contentWidth - reserved)
                sourceButton.frame.origin = NSPoint(x: inset, y: y)
            }
            thoughtButton?.frame.origin = NSPoint(x: sourceButton.map { $0.frame.maxX + 8 } ?? inset, y: y)
            y += 24
        }
        frame.size.height = y + 12
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }

    func updateImage(in area: NSRect) {
        guard let imageLoader else { return }
        guard frame.intersects(area) else {
            guard imageTask != nil else { return }
            imageTask?.cancel()
            imageTask = nil
            imageView?.image = nil
            placeholder?.stringValue = "Loading image…"
            placeholder?.isHidden = false
            return
        }
        guard imageTask == nil else { return }
        imageTask = Task { @MainActor [weak self] in
            guard !Task.isCancelled else { return }
            let image = await imageLoader()
            guard !Task.isCancelled, let self else { return }
            imageView?.image = image
            placeholder?.isHidden = image != nil
            if image == nil { placeholder?.stringValue = "Image unavailable" }
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        if window?.firstResponder === self {
            OverlayTheme.brandAccent.setStroke()
            NSBezierPath(rect: bounds.insetBy(dx: 2, dy: 2)).stroke()
        }
        if selected {
            OverlayTheme.brandAccent.withAlphaComponent(0.1).setFill()
            bounds.fill()
            OverlayTheme.brandAccent.setFill()
            NSRect(x: 0, y: 0, width: 3, height: bounds.height).fill()
        }
        if !thoughtRect.isEmpty || imageView != nil {
            OverlayTheme.codeBackground.setFill()
            let radius = OverlayTheme.selectedRadius
            for rect in [thoughtRect, imageView?.frame ?? .zero] where !rect.isEmpty {
                NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
            }
        }
    }
}
