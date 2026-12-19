@_spi(Checks) import Core
import Foundation

func checkCaptureMoveParsing() async throws {
    func verify(_ value: Bool, _ message: String) throws { try require(value, message) }
    let base = try checkMakeDirectory("capture-move-parsing")
    defer { checkRemoveDirectory(base) }
    let vault = Vault(root: base.appendingPathComponent("Vault"))
    let calendar = checkCalendar()
    let now = checkDate(2026, 10, 13, 10, 0)
    let writer = NoteWriter(vault: vault, calendar: calendar)
    let sessions = SessionStore(stateDirectory: base.appendingPathComponent("State"), vault: vault,
                                calendar: calendar, now: { now })
    let service = CaptureService(vault: vault, sessions: sessions, writer: writer, now: { now })
    func note(_ path: String) -> Destination {
        Destination(url: vault.root.appendingPathComponent(path + ".md"), title: path, kind: .note)
    }
    func save(_ id: UUID, _ body: String, to destination: Destination) async throws {
        let capture = Capture(id: id, createdAt: now, content: .text(body), source: CaptureSource(appName: "Safari"))
        _ = try await service.save(PreparedCapture(capture: capture, destination: destination))
    }

    // Fenced code is text: a `# comment` inside the fence neither ends the block nor counts as a heading.
    let fenced = note("Fenced"), fencedTarget = note("Fenced target")
    let fencedID = UUID(), followingID = UUID()
    try await save(fencedID, "```swift\n# comment\n## not a heading\n```\nafter fence", to: fenced)
    try await save(followingID, "following capture", to: fenced)
    _ = try await service.moveCapture(id: fencedID, from: fenced, to: fencedTarget)
    let fencedRemaining = try checkRead(fenced.url), fencedMoved = try checkRead(fencedTarget.url)
    try verify(fencedMoved.contains("```swift\n# comment\n## not a heading\n```\nafter fence"), "moved block keeps the whole fenced code")
    try verify(!fencedRemaining.contains("# comment") && !fencedRemaining.contains("after fence") && fencedRemaining.contains("following capture"), "source keeps only the capture after the fence")

    // A heading-looking line inside a fence must not be taken as the governing source heading.
    let headed = note("Headed"), headedTarget = note("Headed target")
    let headedID = UUID()
    try checkWrite("### Real\n```md\n### fake\n```\n\(checkCaptureMarker(headedID)) -->\nheaded body\n", to: headed.url)
    _ = try await service.moveCapture(id: headedID, from: headed, to: headedTarget)
    let headedMoved = try checkRead(headedTarget.url)
    try verify(headedMoved.contains("### Real") && !headedMoved.contains("### fake"), "heading lookup skips fenced headings")

    // A failed append leaves a marker-only fragment before the complete occurrence; the complete body moves.
    let replay = note("Replay"), replayTarget = note("Replay target")
    let replayID = UUID()
    let replayMarker = checkCaptureMarker(replayID) + " -->"
    try checkWrite("### Safari\n\(replayMarker)\n\(replayMarker)\nreplayed body\n", to: replay.url)
    _ = try await service.moveCapture(id: replayID, from: replay, to: replayTarget)
    let replayRemaining = try checkRead(replay.url), replayMoved = try checkRead(replayTarget.url)
    try verify(replayMoved.contains("replayed body") && checkCount(replayMarker, in: replayMoved) == 1, "moved block is the complete occurrence")
    try verify(checkCount(replayMarker, in: replayRemaining) == 1 && !replayRemaining.contains("replayed body"), "fragment stays in the source")

    // A suffix-less marker is a fragment, not an occurrence, even when a body line follows it.
    let partial = note("Partial"), partialTarget = note("Partial target")
    let partialID = UUID()
    let partialMarker = checkCaptureMarker(partialID)
    try checkWrite("### Safari\n\(partialMarker) -->\ncomplete body\n\(partialMarker) --\nfragment body\n", to: partial.url)
    _ = try await service.moveCapture(id: partialID, from: partial, to: partialTarget)
    let partialRemaining = try checkRead(partial.url), partialMoved = try checkRead(partialTarget.url)
    try verify(partialMoved.contains("complete body") && !partialMoved.contains("fragment body"), "destination gets the complete occurrence")
    try verify(partialRemaining.contains("\(partialMarker) --\nfragment body"), "suffix-less fragment stays in the source")

    // Titled image links rewrite only the path; the title and alt text are kept byte-for-byte.
    let titled = note("Titled"), titledTarget = note("Sessions/Target")
    let titledID = UUID()
    try await save(titledID, "![one](assets/a.png \"Diagram\") ![two](<assets/b c.png> \"Second\") ![three](assets/c.png 'Single') ![four](assets/d.png (Paren))", to: titled)
    _ = try await service.moveCapture(id: titledID, from: titled, to: titledTarget)
    let titledMoved = try checkRead(titledTarget.url)
    try verify(titledMoved.contains("![one](../assets/a.png \"Diagram\")") && titledMoved.contains("![two](<../assets/b%20c.png> \"Second\")")
        && titledMoved.contains("![three](../assets/c.png 'Single')") && titledMoved.contains("![four](../assets/d.png (Paren))"), "titled image links keep their titles and rewrite only the path")
    let headingBody = note("Heading body"), headingTarget = note("Heading body target")
    let headingID = UUID()
    try await save(headingID, "## Heading\nbody text\npip install x\n# then run\npython main.py", to: headingBody)
    _ = try await service.moveCapture(id: headingID, from: headingBody, to: headingTarget)
    try verify(try checkRead(headingTarget.url).contains("## Heading\nbody text\npip install x\n# then run\npython main.py"), "headings within captures move with the body")

    let selection = note("Selection"), selectionTarget = note("Sessions/Selection")
    let selectionID = UUID()
    let body = "introduction\n\n## More\n![real](assets/demo.png)"
    try await save(selectionID, body, to: selection)
    _ = try await service.moveCapture(id: selectionID, from: selection, to: selectionTarget)
    try verify(try checkRead(selectionTarget.url).contains("introduction\n\n## More\n![real](../assets/demo.png)"),
               "a blank line before a captured heading must not split the selection")
    _ = try await service.moveCapture(id: selectionID, from: selectionTarget, to: selection)
    try verify(try checkRead(selection.url).contains(body), "a repeated move retains the entire rewritten selection")

    let ambiguous = note("Ambiguous"), ambiguousTarget = note("Ambiguous target")
    let ambiguousID = UUID()
    try await save(ambiguousID, "first\n\n## Title\nlast", to: ambiguous)
    let changed = try checkRead(ambiguous.url).replacingOccurrences(of: "first", with: "edited")
    try checkWrite(changed, to: ambiguous.url)
    do {
        _ = try await service.moveCapture(id: ambiguousID, from: ambiguous, to: ambiguousTarget)
        throw CheckFailure.failed("an edited selection with an ambiguous heading was split")
    } catch is CaptureMoveError {}
    try verify(try checkRead(ambiguous.url) == changed && !FileManager.default.fileExists(atPath: ambiguousTarget.url.path),
               "ambiguous move preserves both notes")

    for (suffix, heading, nextMarker) in [
        ("capture", "### Final step", checkCaptureMarker(UUID()) + " -->"),
        ("subheading", "## Final step", "<!-- subheading:\(UUID().uuidString.lowercased()) -->")
    ] {
        let source = note("Edited heading \(suffix)"), target = note("Edited heading target \(suffix)")
        let id = UUID()
        try await save(id, "before\n\(heading)", to: source)
        let edited = try checkRead(source.url).replacingOccurrences(of: "before", with: "edited")
            .trimmingCharacters(in: .newlines) + "\n\(nextMarker)\nfollowing\n"
        try checkWrite(edited, to: source.url)
        do {
            _ = try await service.moveCapture(id: id, from: source, to: target)
            throw CheckFailure.failed("edited heading before \(suffix) marker was split")
        } catch is CaptureMoveError {}
        try verify(try checkRead(source.url) == edited && !FileManager.default.fileExists(atPath: target.url.path),
                   "ambiguous heading before \(suffix) marker preserves both notes")
    }

    let privateNote = note("Private heading"), privateTarget = note("Private target")
    let privateID = UUID()
    try await save(privateID, "body", to: privateNote)
    try checkWrite(try checkRead(privateNote.url) + "\n  ## Private\nprivate body\n", to: privateNote.url)
    _ = try await service.moveCapture(id: privateID, from: privateNote, to: privateTarget)
    try verify(try checkRead(privateNote.url).contains("  ## Private\nprivate body"), "indented heading stays in the source")

    let crlf = note("CRLF"), crlfTarget = note("CRLF target")
    let crlfID = UUID(), nextID = UUID()
    try await save(crlfID, "CRLF body", to: crlf)
    try await save(nextID, "untouched body", to: crlf)
    let crlfOriginal = try checkRead(crlf.url).replacingOccurrences(of: "\n", with: "\r\n") + "\r\n"
    try checkWrite(crlfOriginal, to: crlf.url)
    _ = try await service.moveCapture(id: crlfID, from: crlf, to: crlfTarget)
    let crlfRest = try checkRead(crlf.url)
    try verify(crlfRest.contains("untouched body\r\n\r\n"), "CRLF source retains untouched line endings")
    try verify(try checkRead(crlfTarget.url).contains("CRLF body"), "CRLF capture moves")

    let code = note("Code links"), codeTarget = note("Sessions/Code links")
    let codeID = UUID()
    try await save(codeID, "inline `![x](assets/x.png)`\n```md\n![y](assets/y.png)\n```\n![real](assets/r.png)", to: code)
    _ = try await service.moveCapture(id: codeID, from: code, to: codeTarget)
    let codeText = try checkRead(codeTarget.url)
    try verify(codeText.contains("`![x](assets/x.png)`") && codeText.contains("```md\n![y](assets/y.png)\n```") && codeText.contains("![real](../assets/r.png)"), "only real image links are rewritten")

    let multiline = note("Multiline code"), multilineTarget = note("Sessions/Multiline code")
    let multilineID = UUID()
    try await save(multilineID, "Example `first line\n![example](assets/example.png)` and ![real](assets/real.png)", to: multiline)
    _ = try await service.moveCapture(id: multilineID, from: multiline, to: multilineTarget)
    let multilineText = try checkRead(multilineTarget.url)
    try verify(multilineText.contains("`first line\n![example](assets/example.png)`") &&
               multilineText.contains("![real](../assets/real.png)"), "multiline inline code keeps literal images")

    let nested = note("Nested code"), nestedTarget = note("Sessions/Nested code")
    let nestedID = UUID()
    let nestedBody = "> Example `first line\n> ![quote](assets/quote.png)` closes ![realQuote](assets/real.png)\n\n- Example `first line\n  ![list](assets/list.png)` closes ![realList](assets/list.png)"
    try await save(nestedID, nestedBody, to: nested)
    _ = try await service.moveCapture(id: nestedID, from: nested, to: nestedTarget)
    let nestedText = try checkRead(nestedTarget.url)
    try verify(nestedText.contains("`first line\n> ![quote](assets/quote.png)`") &&
               nestedText.contains("`first line\n  ![list](assets/list.png)`") &&
               nestedText.contains("![realQuote](../assets/real.png)") &&
               nestedText.contains("![realList](../assets/list.png)"), "multiline code in blockquotes and list items keeps literal images")

    let listBoundary = note("List boundary"), listBoundaryTarget = note("Sessions/List boundary")
    let listBoundaryID = UUID()
    try await save(listBoundaryID, "- Unmatched ` tick\n- ![real](assets/real.png) `another unmatched tick", to: listBoundary)
    _ = try await service.moveCapture(id: listBoundaryID, from: listBoundary, to: listBoundaryTarget)
    try verify(try checkRead(listBoundaryTarget.url).contains("![real](../assets/real.png)"), "code spans do not cross list items")

    let ticks = note("Unmatched ticks"), ticksTarget = note("Sessions/Unmatched ticks")
    let ticksID = UUID()
    try await save(ticksID, "Escaped \\` marker\n![escaped](assets/escaped.png)\n\nUnmatched ` marker\n![same](assets/same.png)\n\n![later](assets/later.png)\n\n``different` width\n![width](assets/width.png)\n\n``literal `![literal](assets/literal.png)` still code`` ![outside](assets/outside.png)", to: ticks)
    _ = try await service.moveCapture(id: ticksID, from: ticks, to: ticksTarget)
    let ticksText = try checkRead(ticksTarget.url)
    try verify(ticksText.contains("![escaped](../assets/escaped.png)") &&
               ticksText.contains("![same](../assets/same.png)") &&
               ticksText.contains("![later](../assets/later.png)") &&
               ticksText.contains("![width](../assets/width.png)") &&
               ticksText.contains("``literal `![literal](assets/literal.png)` still code``") &&
               ticksText.contains("![outside](../assets/outside.png)"), "escaped and unmatched backticks do not suppress image rewriting")
    print("Capture move parsing checks passed.")
}
