import AppKit

/// Match ranges are UTF-16 NSRanges, as used by NSAttributedString.
public struct SearchRow: Sendable {
    public enum Kind: Sendable { case text, image, note }
    public var id: String
    public var title: String
    public var titleMatches: [NSRange]
    public var snippet: String
    public var snippetMatches: [NSRange]
    public var meta: String
    public var kind: Kind
    public var thumbnailLoader: (@MainActor () async -> NSImage?)?
    package var reviewSession: (@MainActor () -> Void)?
    public init(id: String, title: String, titleMatches: [NSRange] = [], snippet: String = "",
                snippetMatches: [NSRange] = [], meta: String = "", kind: Kind = .text,
                thumbnailLoader: (@MainActor () async -> NSImage?)? = nil) {
        self.id = id; self.title = title; self.titleMatches = titleMatches; self.snippet = snippet
        self.snippetMatches = snippetMatches; self.meta = meta; self.kind = kind; self.thumbnailLoader = thumbnailLoader
    }
}

public struct SearchSection: Sendable {
    public var title: String
    public var rows: [SearchRow]
    public var errorMessage: String?
    public init(title: String, rows: [SearchRow], errorMessage: String? = nil) {
        self.title = title; self.rows = rows; self.errorMessage = errorMessage
    }
}

@MainActor
public struct SearchActions {
    public enum Action { case primary, open, reveal, thought }
    /// Resolve the selected model synchronously, before dismissal invalidates results.
    public var freeze: ((SearchRow, Action) -> (() -> Void)?)?
    public var primary: (SearchRow) -> Void
    public var open: (SearchRow) -> Void
    public var reveal: (SearchRow) -> Void
    public var onClose: () -> Void
    public init(primary: @escaping (SearchRow) -> Void, open: @escaping (SearchRow) -> Void,
                reveal: @escaping (SearchRow) -> Void, onClose: @escaping () -> Void = {},
                freeze: ((SearchRow, Action) -> (() -> Void)?)? = nil) {
        self.primary = primary; self.open = open; self.reveal = reveal; self.onClose = onClose
        self.freeze = freeze
    }
}

@MainActor
final class SearchPanelView: OverlaySurface {
    let field = OverlayTextField(placeholder: "Search notes")
    private let searchIcon = symbol(OverlayTheme.searchSymbol, color: OverlayTheme.secondaryColor)
    private let spinner = NSProgressIndicator()
    private let separator = SeparatorView()
    private let footerSeparator = SeparatorView()
    private let scroll = NSScrollView()
    private let document = FlippedView()
    private let message = label("", font: OverlayTheme.messageFont, color: OverlayTheme.secondaryColor)
    private let footer = FlippedView()
    private let thoughtHint = KeycapView(key: "⇧↵", caption: "Thought", color: OverlayTheme.tertiaryColor)
    private let reviewHint = KeycapView(key: PanelShortcuts.reviewSession.glyph, caption: "Review", color: OverlayTheme.tertiaryColor)
    private lazy var hints: [KeycapView] = [
        KeycapView(key: "↵", caption: "Copy", color: OverlayTheme.tertiaryColor),
        KeycapView(key: "⌘↵", caption: "Open", color: OverlayTheme.tertiaryColor),
        KeycapView(key: "⌥↵", caption: "Show in Finder", color: OverlayTheme.tertiaryColor),
        thoughtHint,
        reviewHint,
        KeycapView(key: "esc", caption: "Close", color: OverlayTheme.tertiaryColor)
    ]
    private var entries: [(view: NSView, height: CGFloat)] = []
    private var rowViews: [ChoiceRowView] = []
    private var rowModels: [SearchRow] = []
    private var thumbnailTasks: [Task<Void, Never>] = []
    private var thumbnails: [Int: NSImage] = [:]
    private var renderedSections: [SearchSection] = []
    private var errorMessage: String?
    private var renderGeneration = 0
    private var selection: Int?
    private var firstClickID: String?
    private var listHeight: CGFloat = 0
    var onSelect: ((Int) -> Void)?
    var onPrimary: ((Int) -> Void)?
    var desiredSize: NSSize {
        NSSize(width: OverlayTheme.searchWidth, height: OverlayTheme.padding * 2 + OverlayTheme.searchFieldHeight
               + OverlayTheme.borderWidth * 2 + listHeight + OverlayTheme.footerHeight)
    }
    init(query: String = "") {
        super.init(size: NSSize(width: OverlayTheme.searchWidth, height: OverlayTheme.searchFieldHeight + OverlayTheme.padding * 2))
        field.stringValue = query
        spinner.style = .spinning
        spinner.controlSize = OverlayTheme.spinnerControlSize
        spinner.isDisplayedWhenStopped = false
        spinner.isIndeterminate = true
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.documentView = document
        message.alignment = .center
        [field, searchIcon, spinner, separator, scroll, message, footerSeparator, footer].forEach { addSubview($0) }
        hints.forEach { footer.addSubview($0) }
        update(sections: [], selection: nil, query: query)
        setFrameSize(desiredSize)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }
    func setLoading(_ loading: Bool) {
        if loading { spinner.startAnimation(nil) } else { spinner.stopAnimation(nil) }
    }
    func stopLoading() {
        setLoading(false)
        thumbnailTasks.forEach { $0.cancel() }
        thumbnailTasks = []
        thumbnails = [:]
        renderedSections = []
        rowModels = []
    }
    private struct ScrollAnchor {
        let index: Int?
        let offset: CGFloat
    }
    private func scrollAnchor(in updated: [SearchRow], navigated: Bool) -> ScrollAnchor? {
        let viewport = scroll.documentVisibleRect
        guard viewport.minY > 0 else { return nil }
        // Prefer a visible user selection, then the first visible hit that survives the cap.
        var anchor = ScrollAnchor(index: nil, offset: viewport.minY)
        for (index, row) in rowViews.enumerated() where row.frame.intersects(viewport) {
            guard let next = updated.firstIndex(where: { $0.id == rowModels[index].id }) else { continue }
            let preferred = navigated && index == selection
            if anchor.index == nil || preferred {
                anchor = ScrollAnchor(index: next, offset: viewport.minY - row.frame.minY)
            }
            if preferred || !navigated { break }
        }
        return anchor
    }
    func update(sections: [SearchSection], selection: Int?, query: String, refining: Bool = false, navigated: Bool = false) {
        let updated = sections.flatMap(\.rows)
        let anchor = refining ? scrollAnchor(in: updated, navigated: navigated) : nil
        if !refining { firstClickID = nil }
        thumbnailTasks.forEach { $0.cancel() }; thumbnailTasks = []
        thumbnails = [:]
        renderGeneration += 1
        renderedSections = sections.filter { !$0.rows.isEmpty }
        errorMessage = sections.compactMap(\.errorMessage).first
        rowModels = updated
        self.selection = selection
        rebuildRows(query: query, anchor: anchor)
        let token = renderGeneration
        for (index, row) in rowModels.enumerated() where row.kind == .image {
            guard let loader = row.thumbnailLoader else { continue }
            // Capture the provider, never the view, across suspension.
            thumbnailTasks.append(Task { @MainActor [weak self] in
                let image = await loader()
                guard !Task.isCancelled, let self, self.renderGeneration == token, self.rowViews.indices.contains(index) else { return }
                if let image { self.thumbnails[index] = image }
                self.rowViews[index].icon.image = image
            })
        }
    }
    func waitForThumbnails() async {
        for task in thumbnailTasks { await task.value }
    }
    func select(_ selection: Int?) {
        let previous = self.selection
        self.selection = selection
        func updateRow(_ index: Int?) {
            guard let index, rowViews.indices.contains(index) else { return }
            let selected = index == selection
            let (title, snippet) = attributes(for: rowModels[index], selected: selected)
            rowViews[index].setSelected(selected, title: title, secondary: snippet)
        }
        updateRow(previous)
        if selection != previous { updateRow(selection) }
        updateSelectionPresentation()
    }
    private func updateSelectionPresentation(anchor: ScrollAnchor? = nil) {
        let selectedRow = selection.flatMap { rowModels.indices.contains($0) ? rowModels[$0] : nil }
        let hidden = !(selectedRow.map { $0.kind == .text || $0.kind == .image } ?? false)
        if thoughtHint.isHidden != hidden {
            thoughtHint.isHidden = hidden
            needsLayout = true
        }
        let hideReview = selectedRow?.reviewSession == nil
        if reviewHint.isHidden != hideReview {
            reviewHint.isHidden = hideReview
            needsLayout = true
        }
        layoutSubtreeIfNeeded()
        if let anchor {
            let top = anchor.index.map { rowViews[$0].frame.minY } ?? 0
            let clip = scroll.contentView
            let target = NSRect(x: 0, y: top + anchor.offset, width: clip.bounds.width, height: clip.bounds.height)
            clip.scroll(to: clip.constrainBoundsRect(target).origin)
            scroll.reflectScrolledClipView(clip)
        } else if let selection, rowViews.indices.contains(selection) {
            document.scrollToVisible(rowViews[selection].frame)
        }
    }
    private func attributes(for model: SearchRow, selected: Bool) -> (NSAttributedString, NSAttributedString) {
        (attributed(model.title, font: OverlayTheme.titleFont,
                    color: selected ? OverlayTheme.selectedText : OverlayTheme.textColor,
                    matches: model.titleMatches, matchFont: OverlayTheme.titleFont),
         attributed(model.snippet, font: OverlayTheme.snippetFont,
                    color: selected ? OverlayTheme.selectedSecondary : OverlayTheme.secondaryColor,
                    matches: model.snippetMatches, matchFont: OverlayTheme.matchedSnippetFont,
                    matchColor: selected ? OverlayTheme.selectedSecondary : OverlayTheme.textColor))
    }
    private func rebuildRows(query: String, anchor: ScrollAnchor?) {
        entries.forEach { $0.view.removeFromSuperview() }
        entries = []; rowViews = []
        var index = 0
        for section in renderedSections {
            let header = label("", font: OverlayTheme.headerFont, color: OverlayTheme.secondaryColor)
            header.attributedStringValue = NSAttributedString(string: section.title.uppercased(), attributes: [
                .font: OverlayTheme.headerFont, .foregroundColor: OverlayTheme.secondaryColor, .kern: OverlayTheme.headerTracking
            ])
            document.addSubview(header)
            entries.append((header, OverlayTheme.headerHeight))
            for model in section.rows {
                let rowIndex = index
                let selected = selection == rowIndex
                let (title, snippet) = attributes(for: model, selected: selected)
                let row = ChoiceRowView(title: title, secondary: snippet, meta: model.meta,
                                        iconName: model.kind == .image ? nil : (model.kind == .note ? OverlayTheme.noteSymbol : OverlayTheme.textSymbol),
                                        selected: selected, kind: model.kind == .image ? .image : .note)
                row.icon.image = model.kind == .image ? thumbnails[rowIndex] : row.icon.image
                let id = model.id
                row.onClick = { [weak self] count in
                    guard let self else { return }
                    if count == 2 {
                        let sameHit = self.firstClickID == id
                        self.firstClickID = nil
                        if sameHit { self.onPrimary?(rowIndex) }
                    } else {
                        self.firstClickID = count == 1 ? id : nil
                        self.onSelect?(rowIndex)
                    }
                }
                document.addSubview(row)
                entries.append((row, OverlayTheme.resultHeight))
                rowViews.append(row)
                index += 1
            }
        }
        if rowModels.isEmpty { listHeight = OverlayTheme.noResultsHeight }
        else {
            var remaining = OverlayTheme.maxResults
            listHeight = 0
            for section in renderedSections where remaining > 0 {
                listHeight += OverlayTheme.headerHeight + CGFloat(min(remaining, section.rows.count)) * OverlayTheme.resultHeight
                remaining -= min(remaining, section.rows.count)
            }
        }
        message.stringValue = errorMessage ?? "No matches for “\(query)”"
        message.isHidden = !rowModels.isEmpty
        scroll.isHidden = rowModels.isEmpty
        needsLayout = true
        updateSelectionPresentation(anchor: anchor)
    }
    override func layout() {
        super.layout()
        let p = OverlayTheme.padding
        let center = p + OverlayTheme.searchFieldHeight / 2
        searchIcon.frame = NSRect(x: p, y: center - OverlayTheme.iconSize / 2,
                                  width: OverlayTheme.iconSize, height: OverlayTheme.iconSize)
        let fieldX = p + OverlayTheme.iconSize + OverlayTheme.iconGap
        field.frame = NSRect(x: fieldX, y: center - field.intrinsicContentSize.height / 2,
                             width: bounds.width - fieldX - p - OverlayTheme.spinnerSize - OverlayTheme.iconGap,
                             height: field.intrinsicContentSize.height)
        spinner.frame = NSRect(x: bounds.width - p - OverlayTheme.spinnerSize, y: center - OverlayTheme.spinnerSize / 2,
                               width: OverlayTheme.spinnerSize, height: OverlayTheme.spinnerSize)
        let y = p + OverlayTheme.searchFieldHeight
        separator.frame = NSRect(x: p, y: y, width: bounds.width - p * 2, height: OverlayTheme.borderWidth)
        let listY = y + OverlayTheme.borderWidth
        let visibleHeight = max(0, bounds.height - listY - p - OverlayTheme.footerHeight - OverlayTheme.borderWidth)
        scroll.frame = NSRect(x: p, y: listY, width: bounds.width - p * 2, height: visibleHeight)
        message.frame = NSRect(x: p, y: listY + (visibleHeight - OverlayTheme.titleLineHeight) / 2,
                               width: bounds.width - p * 2, height: OverlayTheme.titleLineHeight)
        let documentHeight = entries.reduce(CGFloat.zero) { $0 + $1.height }
        document.frame = NSRect(x: 0, y: 0, width: scroll.contentSize.width, height: documentHeight)
        var offset: CGFloat = 0
        for entry in entries {
            let isHeader = entry.view is NSTextField
            entry.view.frame = NSRect(x: isHeader ? OverlayTheme.rowInset : 0,
                                      y: offset + (isHeader ? (OverlayTheme.headerHeight - OverlayTheme.metaLineHeight) / 2 : 0),
                                      width: document.bounds.width - (isHeader ? OverlayTheme.rowInset * 2 : 0),
                                      height: isHeader ? OverlayTheme.metaLineHeight : entry.height)
            offset += entry.height
        }
        footerSeparator.frame = NSRect(x: p, y: listY + visibleHeight,
                                       width: bounds.width - p * 2, height: OverlayTheme.borderWidth)
        footer.frame = NSRect(x: p, y: footerSeparator.frame.maxY, width: bounds.width - p * 2, height: OverlayTheme.footerHeight)
        var x: CGFloat = 0
        for hint in hints where !hint.isHidden {
            hint.frame = NSRect(x: x, y: 0, width: hint.desiredWidth, height: OverlayTheme.footerHeight)
            x += hint.desiredWidth + OverlayTheme.footerHintGap
        }
    }
}

@MainActor
public final class SearchPanelController: NSObject, NSTextFieldDelegate {
    package typealias Publish = @MainActor ([SearchSection]) -> Bool
    private var panel: OverlayPanel?
    private var content: SearchPanelView?
    private var provider: (@MainActor (String, Publish) async -> Void)?
    private var actions: SearchActions?
    private var pendingAction: (() -> Void)?
    private var queryTask: Task<Void, Never>?
    private var spinnerTask: Task<Void, Never>?
    private var generation = 0
    private var rows: [SearchRow] = []
    private var selection: Int?
    private var userSelection: String?
    public var isVisible: Bool { panel?.isVisible == true }
    public override init() { super.init() }

    public func present(query: @escaping @MainActor (String) async -> [SearchSection], actions: SearchActions) {
        present(progressiveQuery: { text, publish in
            _ = publish(await query(text))
        }, actions: actions)
    }

    package func present(progressiveQuery: @escaping @MainActor (String, Publish) async -> Void, actions: SearchActions) {
        panel?.dismiss(animated: false)
        provider = progressiveQuery; self.actions = actions
        rows = []; selection = nil
        let view = SearchPanelView()
        content = view
        view.field.delegate = self
        view.onSelect = { [weak self] index in self?.select(index) }
        view.onPrimary = { [weak self] index in self?.perform(index: index, modifiers: []) }
        let panel = OverlayPanel(interactive: true, size: view.desiredSize)
        self.panel = panel
        panel.onDismiss = { [weak self] in self?.cancelQueries() }
        panel.onClose = { [weak self] in self?.didClose() }
        panel.onKey = { [weak self] event in self?.handleKey(event) ?? false }
        panel.present(content: view)
        panel.makeFirstResponder(view.field)
        scheduleQuery(debounce: false)
    }
    public func dismiss() { panel?.dismiss() }
    private func cancelQueries() {
        generation += 1
        queryTask?.cancel(); queryTask = nil
        spinnerTask?.cancel(); spinnerTask = nil
    }
    public func controlTextDidChange(_ obj: Notification) { scheduleQuery(debounce: true) }
    private func scheduleQuery(debounce: Bool) {
        queryTask?.cancel(); spinnerTask?.cancel()
        generation += 1
        let token = generation
        guard let provider, let content else { return }
        let text = content.field.stringValue
        content.setLoading(false)
        // Start the loading clock when the provider starts, after the debounce.
        queryTask = Task { @MainActor [weak self] in
            if debounce {
                do { try await Task.sleep(for: OverlayTheme.queryDebounce) } catch { return }
            }
            guard !Task.isCancelled, self?.generation == token else { return }
            self?.startSpinner(token: token)
            // Do not hold the controller or its view hierarchy while awaiting a provider.
            var refining = false
            await provider(text) { [weak self] sections in
                guard self?.applyResults(sections, text: text, token: token, refining: refining) == true else { return false }
                refining = true
                return true
            }
            if self?.generation == token { self?.queryTask = nil }
        }
    }
    private func startSpinner(token: Int) {
        spinnerTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: OverlayTheme.loadingDelay) } catch { return }
            guard !Task.isCancelled, let self, self.generation == token else { return }
            self.content?.setLoading(true)
        }
    }
    private func applyResults(_ sections: [SearchSection], text: String, token: Int, refining: Bool) -> Bool {
        guard !Task.isCancelled, generation == token, let content else { return false }
        let updated = sections.flatMap(\.rows)
        if !refining { userSelection = nil }
        if let userSelection {
            // Keep the current page if the cap would evict the user's choice.
            guard let next = updated.firstIndex(where: { $0.id == userSelection }) else { return false }
            selection = next
        } else {
            selection = updated.indices.first
        }
        spinnerTask?.cancel(); spinnerTask = nil
        content.setLoading(false)
        rows = updated
        content.update(sections: sections, selection: selection, query: text, refining: refining, navigated: userSelection != nil)
        panel?.resizeContent(to: content.desiredSize)
        return true
    }
    private func select(_ index: Int) {
        guard rows.indices.contains(index), let content else { return }
        selection = index
        userSelection = rows[index].id
        content.select(index)
    }
    private func handleKey(_ event: NSEvent) -> Bool {
        if PanelShortcuts.reviewSession.matches(event) {
            guard let selection, let review = rows[selection].reviewSession else { return false }
            pendingAction = review
            dismiss()
            return true
        }
        guard let command = OverlayKeyCommand(event) else { return false }
        switch command {
        case .moveDown, .moveUp:
            guard !rows.isEmpty else { return true }
            select(min(rows.count - 1, max(0, (selection ?? 0) + (command == .moveDown ? 1 : -1))))
            return true
        case .submit:
            if let selection { perform(index: selection, modifiers: event.modifierFlags) }
            return true
        case .cancel, .complete, .toggleActions, .toggleBrowse:
            return false
        }
    }
    private func perform(index: Int, modifiers: NSEvent.ModifierFlags) {
        guard rows.indices.contains(index), let actions else { return }
        let row = rows[index]
        let thought = modifiers.contains(.shift) && (row.kind == .text || row.kind == .image)
        let action: SearchActions.Action = modifiers.contains(.command) ? .open : (modifiers.contains(.option) ? .reveal : (thought ? .thought : .primary))
        if let freeze = actions.freeze { pendingAction = freeze(row, action) }
        else {
            switch action {
            case .primary: pendingAction = { actions.primary(row) }
            case .open: pendingAction = { actions.open(row) }
            case .reveal: pendingAction = { actions.reveal(row) }
            case .thought: pendingAction = { }
            }
        }
        dismiss()
    }
    private func didClose() {
        generation += 1
        queryTask?.cancel(); queryTask = nil
        spinnerTask?.cancel(); spinnerTask = nil
        content?.stopLoading()
        content?.field.delegate = nil
        let onClose = actions?.onClose
        let action = pendingAction
        pendingAction = nil
        panel = nil; content = nil; provider = nil; actions = nil; rows = []; selection = nil
        onClose?()
        action?()
    }
}
