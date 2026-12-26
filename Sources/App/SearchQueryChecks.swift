import Core
import EmbedKit
import Foundation

@MainActor
func checkSearchQuery() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("search-query-\(UUID())")
    defer { try? FileManager.default.removeItem(at: root) }
    let vault = Vault(root: root.appendingPathComponent("Notes"))
    try vault.prepare()
    let index = try SearchIndex(vault: vault, databaseURL: root.appendingPathComponent("index.sqlite"), calendar: .current)
    let writer = NoteWriter(vault: vault, calendar: .current)
    for text in ["lemon", "citrus"] {
        try await writer.append(Capture(id: UUID(), createdAt: Date(), content: .text(text), source: CaptureSource()),
                                to: vault.inboxURL, title: "Inbox")
    }
    _ = try await index.sync()
    let other = try await index.search("citrus")
    guard other.count == 1 else { throw SelfTestFailure("Missing semantic search fixture") }

    // The external helper cannot finish until the app publishes the keyword hit.
    let (visible, signal) = AsyncStream.makeStream(of: Void.self)
    let search = SearchQuery(index: index) { _ in
        await SemanticDeadline.run(timeout: .seconds(3), fallback: SemanticHits()) {
            for await _ in visible { return SemanticHits(text: other) }
            return SemanticHits()
        }
    }
    var pages: [[String]] = []
    try await search.run("lemon") { hits in
        pages.append(hits.map(\.body))
        signal.yield()
    }
    signal.finish()
    guard pages == [["lemon"], ["lemon", "citrus"]] else {
        throw SelfTestFailure("Keywords must be published while semantic search is blocked, then refined. Got \(pages)")
    }

    let related = SearchQuery(index: index) { _ in SemanticHits(text: other) }
    pages = []
    try await related.run("fruit") { pages.append($0.map(\.body)) }
    guard pages == [["citrus"]] else { throw SelfTestFailure("Semantic-only results flashed an empty page") }
    pages = []
    try await related.run("citrus") { pages.append($0.map(\.body)) }
    guard pages == [["citrus"]] else { throw SelfTestFailure("Identical rankings triggered another render") }
    let unavailable = SearchQuery(index: index) { _ in SemanticHits() }
    pages = []
    try await unavailable.run("lemon") { pages.append($0.map(\.body)) }
    try await unavailable.run("absent") { pages.append($0.map(\.body)) }
    guard pages == [["lemon"], []] else { throw SelfTestFailure("Keyword-only and empty searches must each publish once") }
    pages = []
    try await related.run("  ") { pages.append($0.map(\.body)) }
    guard pages.count == 1, Set(pages[0]) == ["lemon", "citrus"] else { throw SelfTestFailure("Blank queries must show Recent") }
}
