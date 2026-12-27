import Core
import Foundation

func checkSessionReview() async throws {
    let base = try checkMakeDirectory("session-review")
    defer { checkRemoveDirectory(base) }
    let calendar = checkCalendar()
    let start = checkDate(2026, 10, 13, 10, 0)
    let vault = Vault(root: base.appendingPathComponent("Vault"))
    let store = SessionStore(stateDirectory: base.appendingPathComponent("State"), vault: vault,
                             calendar: calendar, now: { start })
    let session = try await store.start(name: "Systems/Scheduling")
    let url = vault.url(forRelativePath: session.notePath)
    func review(_ focus: UUID? = nil) throws -> SessionReview {
        try SessionReview(vault: vault, notePath: session.notePath, calendar: calendar, focus: focus)
    }
    let empty = try review()
    try require(empty.timeline.isEmpty && empty.groups.isEmpty, "Empty session should be reviewable")

    let article = "https://example.org/post?id=3"
    let pdf = "file:///tmp/Lecture%204.pdf"
    func capture(_ minute: Int, _ content: CaptureContent, _ source: CaptureSource = CaptureSource()) -> Capture {
        Capture(id: UUID(), createdAt: start.addingTimeInterval(Double(minute * 60)), content: content, source: source)
    }
    let first = capture(4, .text("First clip"), CaptureSource(appName: "Safari", windowTitle: "Scheduling",
                                                            url: article + "#intro:~:text=First"))
    let image = capture(8, .image(assetPath: "assets/lecture.png"),
                        CaptureSource(appName: "Preview", windowTitle: "Lecture 4 (page 12)", documentURL: pdf, page: 12))
    let last = capture(12, .text("Second clip"), CaptureSource(appName: "Chrome", windowTitle: "Other title",
                                                             url: "https://EXAMPLE.org/post?id=3#:~:text=Second"))
    let nextPage = capture(12, .text("Second page"), CaptureSource(documentURL: pdf, page: 13))
    let other = capture(13, .text("Different article"), CaptureSource(windowTitle: "Scheduling", url: "https://example.org/post?id=4"))
    let partial = capture(14, .text("Offline"), CaptureSource(appName: "Reader", windowTitle: "Local notes"))
    let missing = capture(15, .text("Unattributed"))
    let note = capture(16, .note("Typed here"))
    func block(_ item: Capture) -> String {
        CaptureFormat.block(for: item, noteRelativeDir: "Sessions/Systems", calendar: calendar)
    }
    // A moved capture can appear out of timestamp order. Ties keep their Markdown order.
    let markdown = "# Scheduling\n\n" + [last, first, image, nextPage, other, partial, missing, note].map(block).joined(separator: "\n")
    try checkWrite(markdown, to: url)
    let writer = NoteWriter(vault: vault, calendar: calendar)
    try await writer.setThought("My reaction", forCapture: first.id, inNoteAt: url, at: start)
    let before = try checkRead(url)
    let active = try review(last.id)
    try require(active.timeline.map(\.id) == [first, image, last, nextPage, other, partial, missing, note].map(\.id),
                "By time lost a capture, changed tie order or used file order")
    try require(active.groups.map { $0.map(\.id) } == [[first.id, last.id], [image.id, nextPage.id], [other.id],
                                                       [partial.id], [missing.id], [note.id]], "By source grouped the wrong captures")
    try require(active.timeline[0].excerpt == "First clip" && active.timeline[0].thought == "My reaction" &&
                active.timeline[0].sourceURL?.absoluteString == first.source.url, "Lost passage, thought or excerpt")
    try require(active.timeline[1].assetPath == "assets/lecture.png" && active.timeline[1].sourcePage == 12 &&
                active.timeline[1].sourceURL?.absoluteString == pdf, "Image, PDF or page missing")
    try require(active.timeline[5].source == "Local notes" && active.timeline[5].detail == "Reader" &&
                active.timeline[6].source == "Unknown source" && active.timeline[6].sourceURL == nil &&
                active.timeline[7].isNote, "Partial sources, missing provenance or typed notes disappeared")
    let stillActive = await store.current()
    try require(stillActive == session, "Review changed the active session")
    try await store.end()
    let another = try await store.start(name: "Other/Scheduling")
    let choices = try await store.reviewCandidates()
    try require(Set(choices.map(\.notePath)) == [session.notePath, another.notePath], "Review picker lost duplicate session titles")
    let ended = try review(image.id)
    let current = await store.current()
    let after = try checkRead(url)
    try require(ended.timeline.map(\.id) == active.timeline.map(\.id) && current == another && after == before,
                "Reviewing an ended session resumed it or changed Markdown")
    try expectRejection("Missing search hit should not jump to a different capture", matching: { $0 is SessionReview.MissingCapture }) {
        try review(UUID())
    }
    try checkWrite(markdown, to: vault.inboxURL)
    try expectRejection("Review must stay under Sessions", matching: isPOSIX(.EPERM)) {
        try SessionReview(vault: vault, notePath: "Inbox.md", calendar: calendar)
    }
    for link in ["javascript:alert(1)", "file:///tmp/tool.app", "file://server/share/a.pdf", "file:///tmp/bad%00.pdf",
                 "https://", "https://example.org:99999", "file:///tmp/a.pdf?other"] {
        try checkWrite("# Test\n" + block(capture(0, .text("[Source](<\(link)>)\n\nKeep me"))), to: url)
        let entry = try review().timeline.first
        try require(entry?.sourceURL == nil && entry?.excerpt.contains("Keep me") == true,
                    "Untrusted source was actionable or hid the capture: \(link)")
    }
    // Shared synthetic input and expected projections also run in the Windows review suite.
    var fixtureRoot = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
    while !FileManager.default.fileExists(atPath: fixtureRoot.appendingPathComponent("Package.swift").path) {
        let parent = fixtureRoot.deletingLastPathComponent()
        guard parent != fixtureRoot else { throw CheckFailure.failed("Cannot find session review fixtures") }
        fixtureRoot = parent
    }
    let fixtures = fixtureRoot.appendingPathComponent("conformance/session-review")
    let expectedData = try Data(contentsOf: fixtures.appendingPathComponent("expected.json"))
    let expected = try JSONDecoder().decode(SharedReviewExpectations.self, from: expectedData)
    let fixtureNote = "Sessions/Shared review.md"
    try checkWrite(String(contentsOf: fixtures.appendingPathComponent("session.md"), encoding: .utf8),
                   to: vault.url(forRelativePath: fixtureNote))
    let shared = try SessionReview(vault: vault, notePath: fixtureNote, calendar: calendar)
    try require(shared.timeline.map(\.id) == expected.captureIDs, "Shared review capture identities differ")
    try require(shared.timeline.map(\.excerpt) == expected.timeline, "Shared review chronology or excerpts differ")
    try require(shared.groups.map { $0.map(\.excerpt) } == expected.groups, "Shared review grouping differs")
    try require(shared.timeline.map(\.sourceLabel) == expected.labels, "Shared review link labels differ")
    try require(shared.timeline.map(\.source) == expected.sources &&
                shared.timeline.map { $0.detail.isEmpty ? nil : $0.detail } == expected.details,
                "Shared review provenance differs")
    try require(shared.timeline.map(\.sourcePage) == expected.pages, "Shared review pages differ")
    try require(shared.timeline.map { $0.sourceURL?.absoluteString } == expected.links, "Shared review links differ")
    try require(shared.timeline[0].thought == expected.thought && shared.timeline[1].assetPath == expected.asset,
                "Shared review thought or image differs")

    for (fragment, label) in [("#:~:text=secret", "Open passage"), ("#%73ecret", "Open passage"),
                              ("#12345", "Open passage"), ("#" + String(repeating: "a", count: 81), "Open passage"),
                              ("", "Open source")] {
        try checkWrite("# Test\n" + block(capture(0, .text("Clip"), CaptureSource(url: "https://example.org/" + fragment))), to: url)
        let labelEntry = try review().timeline.first
        try require(labelEntry?.sourceLabel == label, "Unsuitable fragment label: \(fragment)")
    }
    print("PASS session review ordering, sources, images, thoughts, session identity and stale targets")
}

private struct SharedReviewExpectations: Decodable {
    let captureIDs: [UUID]
    let timeline: [String]
    let groups: [[String]]
    let labels: [String?]
    let sources: [String]
    let details: [String?]
    let pages: [Int?]
    let links: [String?]
    let thought: String
    let asset: String
}
