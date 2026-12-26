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
    print("Progressive search checks passed (early actions, selection, cap and dismissal).")
}
