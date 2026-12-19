import Core
import Foundation

func checkNoteParser() throws {
    let calendar = checkCalendar()
    let minute = checkDate(2026, 10, 13, 10, 4)
    let id = UUID(uuidString: "0B3C0000-0000-4000-8000-000000000001")!
    let sources: [(CaptureSource, String?, String?)] = [
        (CaptureSource(), nil, "Unknown source"),
        (CaptureSource(appName: "  Safari\n Browser  "), "Safari Browser", "Safari Browser"),
        (CaptureSource(appName: " Safari · Beta ", windowTitle: "  Token\n bucket · Wikipedia  "), "Safari - Beta", "Token bucket - Wikipedia"),
        (CaptureSource(appName: "Preview", windowTitle: String(repeating: "x", count: 85)), "Preview", String(repeating: "x", count: 80) + "…")
    ]
    let contents: [CaptureContent] = [
        .text("\n  \nFirst paragraph\n\nSecond paragraph with Café 😀  \n\n"),
        .text("  \n\t"),
        .text("a\r\nb\n### ordinary body heading\nnot a marker"),
        .image(assetPath: "assets/my shot.png")
    ]
    for path in ["Root.md", "Sessions/Session.md"] {
        let directory = path.hasPrefix("Sessions/") ? "Sessions" : ""
        for (source, app, window) in sources {
            for content in contents {
                let capture = Capture(id: id, createdAt: minute.addingTimeInterval(42), content: content, source: source)
                let written = CaptureFormat.block(for: capture, noteRelativeDir: directory, calendar: calendar)
                let markdown = "#   Parsed\t title  \n\n" + written
                let parsed = NoteParser.parse(contents: markdown, notePath: path, titleFallback: "Fallback", calendar: calendar)
                try require(parsed.title == "Parsed title", "parser should clean the leading title")
                try require(parsed.blocks.count == 1, "round-trip should recover exactly one block")
                let block = parsed.blocks[0]
                try require(block.captureID == id && block.createdAt == minute.addingTimeInterval(42), "round-trip id or seconds changed")
                try require(block.sourceApp == app && block.windowTitle == window, "round-trip source parts changed")
                let separator = written.range(of: "\n\n")!
                let expectedBody = String(written[separator.upperBound...].dropLast())
                try require(block.body == expectedBody, "round-trip should preserve the body as written")
                switch content {
                case .subheading, .text, .note:
                    try require(block.kind == .text && block.assetPath == nil, "text round-trip kind changed")
                case .image(let assetPath):
                    try require(block.kind == .image && block.assetPath == assetPath, "image path should resolve from either note folder")
                }
                let crlf = NoteParser.parse(contents: markdown.replacingOccurrences(of: "\n", with: "\r\n"), notePath: path, titleFallback: "Fallback", calendar: calendar)
                try require(crlf == parsed, "CRLF should parse identically to LF")
            }
        }
    }

    let sourceURL = "https://example.test/page?a=1#part"
    let linkedImage = Capture(id: id, createdAt: minute, content: .image(assetPath: "assets/shot one.png"),
                              source: CaptureSource(url: sourceURL))
    let linkedImageMarkdown = CaptureFormat.block(for: linkedImage, noteRelativeDir: "", calendar: calendar)
    let linkedImageBlock = NoteParser.parse(contents: linkedImageMarkdown, notePath: "Root.md", titleFallback: "Root", calendar: calendar).blocks[0]
    let linkedImageBody = "[Source](<\(sourceURL)>)\n\n![](assets/shot%20one.png)"
    try require(linkedImageBlock.kind == .image && linkedImageBlock.assetPath == "assets/shot one.png",
                "a generated source link must not hide the following image asset")
    try require(linkedImageBlock.body == linkedImageBody, "image classification must preserve the complete linked body")

    let legacyImageBlock = NoteParser.parse(
        contents: "### 2026-10-13 10:04\n\(checkMarker(id))\n\n[Source](<https://example.test/a>)\n\n![](assets/x.png)",
        notePath: "Root.md", titleFallback: "Root", calendar: calendar
    ).blocks[0]
    try require(legacyImageBlock.kind == .image && legacyImageBlock.assetPath == "assets/x.png",
                "a hand-written legacy source link must not hide the following image asset")

    for url in ["https://en.wikipedia.org/wiki/Example_(film)", "https://en.wikipedia.org/wiki/Example_%28film%29"] {
        for alt in ["", "Screenshot"] {
            let block = sourceBlock("### 2026-10-13 10:04\n\(checkMarker(id))\n\n[Source](<\(url)>)\n\n![\(alt)](assets/shot.png)")
            try require(block.sourceURL == url && block.kind == .image && block.assetPath == "assets/shot.png",
                        "source \(url) must preserve the image asset with alt text '\(alt)'")
        }
    }

    for alt in ["", "Screenshot"] {
        for suffix in [" (annotated)", " extra)"] {
            let block = sourceBlock("### 2026-10-13 10:04\n\(checkMarker(id))\n\n![\(alt)](assets/shot.png)\(suffix)")
            try require(block.kind == .text && block.assetPath == nil,
                        "trailing prose must not be treated as an image destination")
        }
        for path in ["assets/shot(one.png", "assets/shot)one.png"] {
            let block = sourceBlock("### 2026-10-13 10:04\n\(checkMarker(id))\n\n![\(alt)](\(path))")
            try require(block.kind == .text && block.assetPath == nil,
                        "unbalanced image destinations must remain text")
        }
        for path in ["assets/shot(one(two)).png", "assets/shot%28one%29.png"] {
            let block = sourceBlock("### 2026-10-13 10:04\n\(checkMarker(id))\n\n![\(alt)](\(path))")
            try require(block.kind == .image && block.assetPath == path.removingPercentEncoding,
                        "balanced and encoded parentheses must remain valid in image paths")
        }
    }

    for line in ["[Source](<https://example.test/a>) trailing", "[Source](<https://example.test/<nested>>)"] {
        let block = sourceBlock("### 2026-10-13 10:04\n\(checkMarker(id))\n\n\(line)\n\n![](assets/shot.png)")
        try require(block.kind == .text && block.assetPath == nil,
                    "a malformed source line must not classify the following image")
    }

    let literalLink = "[Source](<\(sourceURL)>)"
    let linkedSelection = Capture(id: id, createdAt: minute, content: .text(literalLink), source: CaptureSource(url: sourceURL))
    let selectionBlock = NoteParser.parse(
        contents: CaptureFormat.block(for: linkedSelection, noteRelativeDir: "", calendar: calendar),
        notePath: "Root.md", titleFallback: "Root", calendar: calendar
    ).blocks[0]
    try require(selectionBlock.kind == .text && selectionBlock.body == "\(literalLink)\n\n\(literalLink)",
                "a selected literal source link must remain in the parsed text body")

    for invalidURL in ["javascript:alert(1)", "file:///tmp/page", "https://example.test/%GG"] {
        let malformedText = "[Source](<\(invalidURL)>)\n\n![](assets/shot.png)"
        let malformedCapture = Capture(id: id, createdAt: minute, content: .text(malformedText), source: CaptureSource())
        let malformedBlock = NoteParser.parse(
            contents: CaptureFormat.block(for: malformedCapture, noteRelativeDir: "", calendar: calendar),
            notePath: "Root.md", titleFallback: "Root", calendar: calendar
        ).blocks[0]
        try require(malformedBlock.kind == .text && malformedBlock.body == malformedText,
                    "a malformed or non-HTTP source-like line must remain ordinary text")
    }

    let first = Capture(id: id, createdAt: minute, content: .text("first body"), source: CaptureSource())
    let second = Capture(id: UUID(), createdAt: minute.addingTimeInterval(60), content: .text("second body"), source: CaptureSource())
    let markdown = "# Mixed\n\nLoose introduction\n### ordinary heading\nstill loose\n\nAnother loose paragraph\n\n"
        + CaptureFormat.block(for: first, noteRelativeDir: "", calendar: calendar)
        + "\nUser text between captures\n### another ordinary heading\n\n"
        + CaptureFormat.block(for: second, noteRelativeDir: "", calendar: calendar)
    let mixed = NoteParser.parse(contents: markdown, notePath: "Mixed.md", titleFallback: "Fallback", calendar: calendar)
    try require(mixed.blocks.count == 4, "two initial loose regions and two captures should be recovered")
    try require(mixed.blocks[0].kind == .loose && mixed.blocks[0].captureID == nil && mixed.blocks[0].createdAt == nil, "loose blocks should have no capture metadata")
    try require(mixed.blocks[0].body.contains("### ordinary heading"), "a heading without a marker is ordinary Markdown")
    // There is no closing capture marker: intervening edits belong to the preceding capture until the next pair.
    try require(mixed.blocks[2].body == "first body\n\nUser text between captures\n### another ordinary heading", "intervening loose edits must be preserved in the containing capture")
    try require(mixed.blocks[3].body == "second body", "the next valid pair should end the preceding capture")

    let long = String(repeating: "é", count: 5_000)
    let chunked = NoteParser.parse(contents: "# Long\n\n" + long + "\n\nShort paragraph", notePath: "Long.md", titleFallback: "Fallback", calendar: calendar)
    try require(chunked.blocks.map(\.body.count) == [2_000, 2_000, 1_000, 15], "long loose paragraphs should be chunked to at most 2,000 characters")
    try require(chunked.blocks.prefix(3).map(\.body).joined() == long, "chunking must preserve every character")

    let fallback = NoteParser.parse(contents: "No leading title\n\nparagraph", notePath: "Fallback.md", titleFallback: "Fallback", calendar: calendar)
    try require(fallback.title == "Fallback" && fallback.blocks[0].body == "No leading title", "missing title should use the file stem and preserve the first line")
    let bom = NoteParser.parse(contents: "\u{FEFF}# \t \n\nbody", notePath: "Stem.md", titleFallback: "Stem", calendar: calendar)
    try require(bom.title == "Stem", "BOM and empty cleaned titles should follow Vault's fallback rule")
    // U+200B is not Swift whitespace but Foundation trims it; the parser must keep Swift's definition.
    let zeroWidth = NoteParser.parse(contents: "# Fixture\n\nalpha\n\u{200B}\nbeta\n", notePath: "ZW.md", titleFallback: "ZW", calendar: calendar)
    try require(zeroWidth.blocks.map(\.body) == ["alpha\n\u{200B}\nbeta"], "a zero-width-space line must not split a loose paragraph")
    let zeroWidthCapture = NoteParser.parse(contents: "### 2026-10-13 10:04\n\(checkMarker(id))\n\u{200B}\nbody\n\u{200B}\n \n", notePath: "ZW.md", titleFallback: "ZW", calendar: calendar)
    try require(zeroWidthCapture.blocks.map(\.body) == ["\u{200B}\nbody\n\u{200B}"], "capture body trimming must only drop Swift-whitespace lines")
    let malformed = NoteParser.parse(contents: "# Malformed\n\n### 2026-02-30 10:04\n\(checkMarker(id))\n\nBad date\n\n### 2026-10-13 10:04\n<!-- capture:not-a-uuid -->\n\nBad marker", notePath: "Malformed.md", titleFallback: "Fallback", calendar: calendar)
    try require(malformed.blocks.allSatisfy { $0.kind == .loose }, "malformed dates and markers should degrade to loose Markdown")

    let extraParts = NoteParser.parse(contents: "# Parts\n\n### 2026-10-13 10:04 · Safari · One · Two\n\(checkMarker(id))\n\nbody", notePath: "Parts.md", titleFallback: "Fallback", calendar: calendar)
    try require(extraParts.blocks[0].sourceApp == "Safari" && extraParts.blocks[0].windowTitle == "One · Two", "extra header parts should remain in the window title")
    let windowOnly = Capture(id: id, createdAt: minute, content: .text("body"), source: CaptureSource(windowTitle: "Window only"))
    let ambiguous = NoteParser.parse(contents: CaptureFormat.block(for: windowOnly, noteRelativeDir: "", calendar: calendar), notePath: "Parts.md", titleFallback: "Fallback", calendar: calendar)
    try require(ambiguous.blocks[0].sourceApp == nil && ambiguous.blocks[0].windowTitle == "Window only", "new marker metadata must distinguish app from source title")
    let escaping = NoteParser.parse(contents: "### 2026-10-13 10:04\n\(checkMarker(id))\n\n![](../../outside.png)", notePath: "Root.md", titleFallback: "Fallback", calendar: calendar)
    try require(escaping.blocks[0].kind == .text, "an image outside the vault should degrade to text")
    let noteURL = URL(fileURLWithPath: "/Users/example/Desktop/typed note.md")
    let assetRootURL = URL(fileURLWithPath: "/Users/example/Vault/assets", isDirectory: true)
    let image = Capture(id: id, createdAt: minute, content: .image(assetPath: "assets/shot one.png"), source: CaptureSource())
    let externalBlock = CaptureFormat.block(
        for: image, noteRelativeDir: "", calendar: calendar,
        assetPathPrefix: "../Vault"
    )
    let external = NoteParser.parse(contents: externalBlock, notePath: noteURL.absoluteString, titleFallback: "typed note",
                                    calendar: calendar, assetRootURL: assetRootURL)
    try require(external.blocks.first?.kind == .image && external.blocks.first?.assetPath == "assets/shot one.png",
                "home-note image links should resolve to vault assets only")
    let externalEscape = NoteParser.parse(
        contents: "### 2026-10-13 10:04\n\(checkMarker(id))\n\n![](../outside.png)",
        notePath: noteURL.absoluteString, titleFallback: "typed note", calendar: calendar, assetRootURL: assetRootURL
    )
    try require(externalEscape.blocks.first?.kind == .text && externalEscape.blocks.first?.assetPath == nil,
                "external Markdown links outside the vault asset root must stay unindexed")
    let encodedTraversal = NoteParser.parse(
        contents: "### 2026-10-13 10:04\n\(checkMarker(id))\n\n![](%2E%2E/%2E%2E/outside.png)",
        notePath: noteURL.absoluteString, titleFallback: "typed note", calendar: calendar, assetRootURL: assetRootURL
    )
    try require(encodedTraversal.blocks.first?.kind == .text && encodedTraversal.blocks.first?.assetPath == nil,
                "percent-encoded traversal outside the asset root must stay unindexed")
    let vaultOverTraversal = NoteParser.parse(
        contents: "### 2026-10-13 10:04\n\(checkMarker(id))\n\n![](../../assets/shot.png)",
        notePath: "Nested/Root.md", titleFallback: "Root", calendar: calendar
    )
    try require(vaultOverTraversal.blocks.first?.kind == .text && vaultOverTraversal.blocks.first?.assetPath == nil,
                "vault-relative image paths must reject traversal above the vault root before re-entering assets")
    let legacy = "### 2026-10-13 10:04 · Safari · Page\n\(checkMarker(id))\n\nlegacy body\n"
    let newCapture = Capture(id: UUID(), createdAt: minute.addingTimeInterval(42), content: .text("new body"), source: CaptureSource(appName: "Safari", windowTitle: "Page"))
    let repeatedCapture = Capture(id: UUID(), createdAt: minute.addingTimeInterval(43), content: .text("repeat body"), source: newCapture.source)
    let mixedFormats = "# Formats\n\n" + legacy + "\n" + CaptureFormat.block(for: newCapture, noteRelativeDir: "", calendar: calendar)
        + "\n" + CaptureFormat.block(for: repeatedCapture, noteRelativeDir: "", calendar: calendar, includeSourceHeading: false)
    let both = NoteParser.parse(contents: mixedFormats, notePath: "Formats.md", titleFallback: "", calendar: calendar)
    try require(both.blocks.count == 3 && both.blocks.map(\.body) == ["legacy body", "new body", "repeat body"], "old and new captures must share a note")
    try require(both.blocks.allSatisfy { $0.windowTitle == "Page" && $0.sourceApp == "Safari" } && both.blocks[0].createdAt == minute && both.blocks[2].createdAt == repeatedCapture.createdAt,
                "mixed metadata and inherited source heading must survive")
    let oldInherited = NoteParser.parse(contents: legacy + "\n" + CaptureFormat.block(for: newCapture, noteRelativeDir: "", calendar: calendar, includeSourceHeading: false),
                                        notePath: "Formats.md", titleFallback: "", calendar: calendar)
    try require(oldInherited.blocks.count == 2 && oldInherited.blocks[1].windowTitle == "Page", "heading-less new capture must inherit the legacy source without its date/app")
    let fake = "\n````markdown\n### Fake\n" + CaptureFormat.block(for: repeatedCapture, noteRelativeDir: "", calendar: calendar) + "```\n````\n"
    let fenced = NoteParser.parse(contents: mixedFormats + fake, notePath: "Formats.md", titleFallback: "", calendar: calendar)
    try require(fenced.blocks.count == 3 && fenced.blocks[2].windowTitle == "Page", "markers and headings inside code fences must be ignored")

    func sourceBlock(_ markdown: String) -> ParsedBlock {
        NoteParser.parse(contents: markdown, notePath: "Source.md", titleFallback: "Fallback", calendar: calendar).blocks[0]
    }
    let passageURL = CaptureFormat.passageSourceURL("https://blog.example/post", selectedText: "Caching keeps   hot data\nclose to the CPU so reads stay fast")
    let passage = Capture(id: id, createdAt: minute, content: .text("Caching keeps   hot data\nclose to the CPU so reads stay fast"),
                          source: CaptureSource(url: passageURL))
    let passageBlock = sourceBlock(CaptureFormat.block(for: passage, noteRelativeDir: "", calendar: calendar))
    try require(passageBlock.sourceURL == "https://blog.example/post#:~:text=Caching%20keeps%20hot%20data,so%20reads%20stay%20fast" && passageBlock.sourcePage == nil,
                "a web passage capture must expose its full rendered source URL without a page")
    let pdfPage = Capture(id: id, createdAt: minute, content: .image(assetPath: "assets/paper shot.png"),
                          source: CaptureSource(documentURL: "file:///Users/me/Papers/Paper.pdf", page: 12))
    let pdfBlock = sourceBlock(CaptureFormat.block(for: pdfPage, noteRelativeDir: "", calendar: calendar))
    try require(pdfBlock.sourceURL == "file:///Users/me/Papers/Paper.pdf" && pdfBlock.sourcePage == 12
                && pdfBlock.kind == .image && pdfBlock.assetPath == "assets/paper shot.png",
                "a PDF page capture must expose its file URL and page while staying an image")
    let pdfNoPage = Capture(id: id, createdAt: minute, content: .image(assetPath: "assets/shot.png"),
                            source: CaptureSource(documentURL: "file:///Users/me/Papers/Paper.pdf"))
    let pdfNoPageBlock = sourceBlock(CaptureFormat.block(for: pdfNoPage, noteRelativeDir: "", calendar: calendar))
    try require(pdfNoPageBlock.kind == .image && pdfNoPageBlock.assetPath == "assets/shot.png"
                && pdfNoPageBlock.sourceURL == "file:///Users/me/Papers/Paper.pdf" && pdfNoPageBlock.sourcePage == nil,
                "a PDF capture without a page must stay an image and keep its file URL")
    let textFileLink = sourceBlock("### 2026-10-13 10:04 · Safari · Page\n\(checkMarker(id))\n\n[Source](<file:///Users/me/Papers/Notes.txt>)\n\n![](assets/shot.png)\n")
    try require(textFileLink.kind == .text && textFileLink.assetPath == nil,
                "a non-PDF file source line must not classify the following image")
    let webWithPageSuffix = sourceBlock("### 2026-10-13 10:04 · Safari · Page\n\(checkMarker(id))\n\n[Source](<https://example.test/a>) · page 3\n\n![](assets/x.png)\n")
    try require(webWithPageSuffix.kind == .text && webWithPageSuffix.assetPath == nil,
                "a web source line with a page suffix must not classify the following image")
    let legacyLinked = sourceBlock("### 2026-10-13 10:04 · Safari · Page\n\(checkMarker(id))\n\n[Source](<https://example.test/a>)\n\ntext\n")
    try require(legacyLinked.sourceURL == "https://example.test/a" && legacyLinked.sourcePage == nil,
                "a legacy source line after the marker must be recognized")
    let pastedLater = sourceBlock("### 2026-10-13 10:04 · Safari · Page\n\(checkMarker(id))\n[Source](<https://example.test/later>)\n\nold body\n")
    try require(pastedLater.sourceURL == "https://example.test/later" && pastedLater.sourcePage == nil,
                "a source link pasted under an old marker must be recognized")
    let unlinked = sourceBlock("### 2026-10-13 10:04 · Safari · Page\n\(checkMarker(id))\n\nplain body\n")
    let mentioned = sourceBlock("### 2026-10-13 10:04 · Safari · Page\n\(checkMarker(id))\n\nSee below\n[Source](<x>)\n")
    let noteWithLink = Capture(id: id, createdAt: minute, content: .note("[Source](<https://example.test/n>)\n\nnote text"), source: CaptureSource())
    let noteBlock = sourceBlock(CaptureFormat.block(for: noteWithLink, noteRelativeDir: "", calendar: calendar))
    try require(noteBlock.kind == .note && noteBlock.body.hasPrefix("[Source](<"), "the note fixture must start with a source-like line")
    try require(unlinked.sourceURL == nil && unlinked.sourcePage == nil && mentioned.sourceURL == nil && mentioned.sourcePage == nil
                && noteBlock.sourceURL == nil && noteBlock.sourcePage == nil,
                "captures without a leading source line and typed notes must have no source fields")
    for suffix in [" · page 0", " · page abc", " page 12"] {
        let malformed = sourceBlock("### 2026-10-13 10:04 · Safari · Page\n\(checkMarker(id))\n\n[Source](<https://example.test/f>)\(suffix)\n\nbody\n")
        try require(malformed.sourceURL == "https://example.test/f" && malformed.sourcePage == nil,
                    "a malformed page suffix '\(suffix)' must keep only the source URL")
    }
    print("NoteParser checks passed.")
}
