import AppKit
@_spi(Checks) import OverlayKit

@MainActor
func checkProgressiveSearch() async throws {
    let search = SearchPanelController()
    var frozen: String?
    let actions = SearchActions(primary: { _ in }, open: { _ in }, reveal: { _ in }, freeze: { row, _ in
        frozen = row.id
        return nil
    })
    func results(_ ids: String...) -> [SearchSection] {
        [SearchSection(title: "Results", rows: ids.map { SearchRow(id: $0, title: $0) })]
    }

    // Drive real key handling between the two publications, before the provider returns.
    for refine in [false, true] {
        frozen = nil
        try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, any Error>) in
            search.present(progressiveQuery: { _, publish in
                do {
                    try require(publish(results("one", "two")), "Keyword results were rejected")
                    try require(search.isVisible, "Keyword results closed the interactive panel")
                    try key(125)
                    if refine {
                        try require(publish(results("two", "one", "three")), "Refinement was rejected")
                        try require(!publish(results("one", "three")), "A refinement evicted the selected row")
                    }
                    try key(36)
                    try require(frozen == "two", "Refinement changed the selected action")
                    try require(!publish(results("late")), "A dismissed panel accepted late results")
                    done.resume()
                } catch { done.resume(throwing: GalleryError("Progressive search (refinement=\(refine)): \(error)")) }
            }, actions: actions)
        }
    }
    frozen = nil
    try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, any Error>) in
        search.present(progressiveQuery: { _, publish in
            do {
                try require(publish(results("one", "two")), "Missing first page")
                let panel = try currentPanel()
                @MainActor func click(_ count: Int) throws {
                    guard let root = panel.contentView, let row = views(named: "ChoiceRowView", in: root).first,
                          let event = NSEvent.mouseEvent(with: .leftMouseDown, location: .zero, modifierFlags: [],
                              timestamp: 0, windowNumber: panel.windowNumber, context: nil, eventNumber: count,
                              clickCount: count, pressure: 1) else { throw GalleryError("Missing search row or event") }
                    row.mouseDown(with: event)
                }
                try click(1)
                try require(publish(results("two", "one")), "Click held up refinement")
                try click(2)
                try require(frozen == nil && search.isVisible, "Double-click copied a replacement row")
                try click(1)
                try click(2)
                try require(frozen == "two", "Double-click on the same hit did not copy it")
                done.resume()
            } catch { done.resume(throwing: error) }
        }, actions: actions)
    }
    try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, any Error>) in
        search.present(progressiveQuery: { _, publish in
            do {
                let rows = (0..<20).map { SearchRow(id: String($0), title: String($0)) }
                try require(publish([SearchSection(title: "Results", rows: rows)]), "Missing scroll fixture")
                guard let root = try currentPanel().contentView,
                      let scroll = views(named: "ChoiceRowView", in: root).first?.enclosingScrollView else {
                    throw GalleryError("Missing search scroll view")
                }
                scroll.contentView.scroll(to: NSPoint(x: 0, y: 3 * OverlayTheme.resultHeight + 7))
                let offset = scroll.documentVisibleRect.minY
                let refined = [SearchRow(id: "new", title: "new")] + rows
                try require(publish([SearchSection(title: "Results", rows: refined)]), "Scrolling held up refinement")
                try require(offset > 0 && abs(scroll.documentVisibleRect.minY - offset - OverlayTheme.resultHeight) < 1,
                            "Refinement moved the visible search rows")
                search.dismiss()
                done.resume()
            } catch { done.resume(throwing: error) }
        }, actions: actions)
    }
    print("Progressive search checks passed (early actions, selection, double-click, scrolling, cap and dismissal).")
}
