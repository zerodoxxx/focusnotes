@_spi(Checks) import Core
import Darwin
import Foundation

func checkThoughts() async throws {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(secondsFromGMT: 19_800)!
    let date = calendar.date(from: DateComponents(year: 2026, month: 10, day: 13, hour: 14, minute: 30))!
    let id = UUID(uuidString: "A1B2C3D4-0000-4000-8000-00000000000F")!
    let unknown = UUID(uuidString: "00000000-0000-4000-8000-000000000002")!
    let marker = "<!-- capture:a1b2c3d4-0000-4000-8000-00000000000f at=2026-10-13T14:30:00+05:30 app=\"Safari\" -->"
    let thought = "<!-- thought:a1b2c3d4-0000-4000-8000-00000000000f at=2026-10-13T14:30:00+05:30 -->\n**My thought**\n\n  Reflect é\nnext"
    func set(_ text: String?, _ contents: String, capture: UUID = id) -> String? {
        CaptureFormat.settingThought(text, forCapture: capture, in: contents, at: date, calendar: calendar)
    }
    func exact(_ actual: String?, _ expected: String, _ label: String) throws {
        try require(actual == expected, "thought \(label): got \(String(describing: actual?.debugDescription))")
        print("PASS thought \(label)")
    }
    let text = "  Reflect é\nnext \n\t"
    try exact(CaptureFormat.thoughtBlock(captureID: id, text: text, createdAt: date, calendar: calendar),
              thought + "\n", "1 exact block")
    let body = "# N\n\n### Safari\n" + marker + "\n\nHello é  "
    let next = "### Next\n<!-- capture:00000000-0000-4000-8000-000000000002 at=2026-10-13T14:31:00+05:30 app=\"\" -->\n\nOther\n"
    let middle = body + "\n\n\n" + next
    let inserted = body + "\n\n" + thought + "\n\n\n" + next
    try exact(set(text, middle), inserted, "2 middle heading")
    let last = body + "\n"
    let lastInserted = body + "\n\n" + thought + "\n"
    try exact(set(text, last), lastInserted, "3 final newline")
    try require(lastInserted.hasSuffix("\n") && !lastInserted.hasSuffix("\n\n"), "one final newline")
    let old = body + "\n\n\n<!-- thought:a1b2c3d4-0000-4000-8000-00000000000f at=old -->\n**My thought**\n\nOld\n\n\n" + next
    try exact(set(text, old), inserted, "4 replacement spacing")
    try exact(set(nil, inserted), middle, "5 insert remove round trip")
    try exact(set(" \n\t", lastInserted), last, "5 blank removes")
    try exact(set(nil, middle), middle, "6 absent removal")
    try require(set(text, middle, capture: unknown) != nil, "next capture exists")
    try require(set(text, body, capture: unknown) == nil, "unknown capture must return nil")
    let note = "<!-- note:a1b2c3d4-0000-4000-8000-00000000000f at=old -->\n\nNote\n"
    try require(set(text, note) == nil, "note marker must not match")
    try require(set(text, "## Title\n<!-- subheading:a1b2c3d4-0000-4000-8000-00000000000f -->\n") == nil,
                "subheading marker must not match")
    print("PASS thought 7 unknown and non-capture markers")
    try exact(set(text, last + "\n" + last), last + "\n" + lastInserted, "8 duplicate last occurrence")
    let image = marker + "\n\n![](assets/x.png)\n"
    try exact(set(text, image), marker + "\n\n![](assets/x.png)\n\n" + thought + "\n", "9 image")
    try exact(set(text, body), body + "\n\n" + thought, "no final newline")
    try exact(set(nil, body + "\n\n" + thought), body, "remove without final newline")
    let subheading = "## Section\n<!-- subheading:00000000-0000-4000-8000-000000000002 -->\n"
    try exact(set(text, body + "\n \n" + subheading), body + "\n\n" + thought + "\n \n" + subheading,
              "subheading and whitespace separator")

    for fenced in [false, true] {
        let example = "<!-- thought:\(id.uuidString.lowercased())" + (fenced ? " at=old -->" : " is an example -->")
        let excerpt = "start\n" + (fenced ? "```\n" : "") + example + "\nrest" + (fenced ? "\n```" : "")
        let original = marker + "\n\n" + excerpt + "\n"
        let parsed = NoteParser.parse(contents: original, notePath: "N.md", titleFallback: "N", calendar: calendar)
        try require(parsed.blocks.first?.body == excerpt, "marker example must remain capture text")
        try exact(set(nil, set("reflection", original)!), original, "marker example round trip")
    }

    let legacyThought = last + "\n<!-- thought:\(id.uuidString.lowercased()) at=old -->\n**My thought**\n\n\\# literal\n\\\\server\n"
    try require(NoteParser.parse(contents: legacyThought, notePath: "N.md", titleFallback: "N", calendar: calendar).blocks.first?.thought == "\\# literal\n\\\\server",
                "legacy thought backslashes must remain literal")
    let structuralText = marker + "\nreplacement\n" + marker.replacingOccurrences(of: id.uuidString.lowercased(), with: unknown.uuidString.lowercased())
        + "\nphantom\n<!-- note:\(id.uuidString.lowercased()) at=old -->\n\\<!-- capture:literal -->"
    let structuralNote = set(structuralText, last)!
    let structuralBlocks = NoteParser.parse(contents: structuralNote, notePath: "N.md", titleFallback: "N", calendar: calendar).blocks
    try require(structuralBlocks.count == 1 && structuralBlocks[0].body == "Hello é  " && structuralBlocks[0].thought == structuralText,
                "structural markers in thought must round trip without phantom captures")
    try exact(set(nil, structuralNote), last, "structural thought removal")

    let base = try checkMakeDirectory("thought")
    defer { checkRemoveDirectory(base) }
    let root = base.appendingPathComponent("Vault", isDirectory: true)
    let vault = Vault(root: root, homeDirectoryURL: base.appendingPathComponent("Home", isDirectory: true))
    try vault.prepare()
    let url = root.appendingPathComponent("Thought.md")
    try checkWrite(middle, to: url)
    let writer = NoteWriter(vault: vault, calendar: calendar)
    for fence in ["```", "~~~"] {
        let fenced = marker + "\n\nexample\n" + fence + "\ncode\n"
        try checkWrite(fenced, to: url)
        let original = try Data(contentsOf: url)
        try require(set("reflection", fenced) == nil, "unsafe thought format must not be returned")
        var rejected = false
        do {
            try await writer.setThought("reflection", forCapture: id, inNoteAt: url, at: date)
        } catch ThoughtWriteError.captureNotFound {
            throw CheckFailure.failed("open-fence capture was reported missing")
        } catch {
            rejected = true
        }
        try require(rejected, "thought save inside an open \(fence) fence must fail")
        let rejectedContents = try Data(contentsOf: url)
        try require(rejectedContents == original, "failed thought save changed capture bytes")
        try await writer.setThought(nil, forCapture: id, inNoteAt: url, at: date)
        let clearedContents = try Data(contentsOf: url)
        try require(clearedContents == original, "empty thought changed capture bytes")
    }
    try checkWrite(middle, to: url)
    try await writer.setThought(text, forCapture: id, inNoteAt: url, at: date)
    let written = try checkRead(url)
    try exact(written, inserted, "10 writer contents")
    let before = try Data(contentsOf: url)
    do {
        try await writer.setThought(text, forCapture: UUID(), inNoteAt: url, at: date)
        throw CheckFailure.failed("unknown writer capture must throw")
    } catch ThoughtWriteError.captureNotFound {}
    let after = try Data(contentsOf: url)
    try require(after == before, "unknown writer capture changed bytes")
    let missing = root.appendingPathComponent("Missing.md")
    do {
        try await writer.setThought(text, forCapture: id, inNoteAt: missing, at: date)
        throw CheckFailure.failed("missing file must throw a read error")
    } catch is POSIXError {}
    try require(!FileManager.default.fileExists(atPath: missing.path), "missing file was created")
    try await writer.setThought(nil, forCapture: id, inNoteAt: url, at: date)
    let removed = try checkRead(url)
    try exact(removed, middle, "10 writer removal")
    let capture = Capture(id: unknown, createdAt: date, content: .text("Appended"), source: CaptureSource(appName: "Safari"))
    try await writer.append(capture, to: url, title: "N")
    let appended = try checkRead(url)
    try require(appended.hasPrefix(middle) && appended.contains("Appended\n"), "append after rewrite failed")
    print("PASS thought 10 unknown unchanged, missing read error, append after rewrite")
    try checkThoughtParsing()
    try await checkThoughtSearch()
    try await checkThoughtFileMetadata()
    try await checkThoughtConcurrentEdit(.replacement)
    try await checkThoughtConcurrentEdit(.inPlace)
    try await checkThoughtConcurrentEdit(.replacement, followedBy: .inPlace)
    try await checkThoughtConcurrentEdit(.replacement, followedBy: .replacement)
    try await checkThoughtFormatRegressions()
}

private enum ThoughtExternalEdit: String {
    case replacement = "atomic replacement"
    case inPlace = "in-place edit"

    func apply(_ prepared: URL, to note: URL) {
        switch self {
        case .replacement:
            _ = rename(prepared.path, note.path)
        case .inPlace:
            // Consume the prepared edit so a retry sees a stable note.
            guard let edit = try? Data(contentsOf: prepared),
                  let handle = try? FileHandle(forWritingTo: note) else { return }
            defer { try? handle.close() }
            do {
                try handle.write(contentsOf: edit)
                try handle.truncate(atOffset: UInt64(edit.count))
                try FileManager.default.removeItem(at: prepared)
            } catch {}
        }
    }
}

private func checkThoughtConcurrentEdit(_ edit: ThoughtExternalEdit, followedBy followupEdit: ThoughtExternalEdit? = nil) async throws {
    let calendar = checkCalendar()
    let date = checkDate(2026, 10, 13, 14, 30)
    let id = UUID(uuidString: "A1B2C3D4-0000-4000-8000-00000000000F")!
    let marker = "<!-- capture:\(id.uuidString.lowercased()) at=2026-10-13T14:30:00+05:30 app=\"Safari\" -->"
    let original = "# Thought\n\n\(marker)\n\nHello body\n"
    let external = original.replacingOccurrences(of: "Hello body", with: "Edited in another app")
    let base = try checkMakeDirectory("thought-external-edit")
    defer { checkRemoveDirectory(base) }
    let vault = Vault(root: base.appendingPathComponent("Vault", isDirectory: true))
    try vault.prepare()
    let url = vault.root.appendingPathComponent("Thought.md")
    let replacement = vault.root.appendingPathComponent("External.tmp")
    let followupReplacement = vault.root.appendingPathComponent("Followup.tmp")
    try checkWrite(original, to: url)
    try checkWrite(external, to: replacement)
    let followup = original.replacingOccurrences(of: "Hello body", with: "Newer edit in another app")
    if followupEdit != nil { try checkWrite(followup, to: followupReplacement) }
    let writer = NoteWriter(vault: vault, calendar: calendar, beforeAppend: { note in
        edit.apply(replacement, to: note)
    }, afterAppend: { note in
        followupEdit?.apply(followupReplacement, to: note)
    })

    if let followupEdit {
        do {
            try await writer.setThought("Reflection", forCapture: id, inNoteAt: url, at: date)
            throw CheckFailure.failed("thought rewrite should report a second external edit")
        } catch let error as POSIXError where error.code == .EBUSY {}
        try require(!FileManager.default.fileExists(atPath: followupReplacement.path), "test did not make the follow-up edit")
        let current = try checkRead(url)
        try require(current == followup, "conflict changed the note after the follow-up edit")
        let backups = try FileManager.default.contentsOfDirectory(atPath: vault.root.path).filter { $0.hasPrefix(".note-") }
        try require(backups.count == 1, "expected one recovery file after the follow-up edit")
        let recovered = try checkRead(vault.root.appendingPathComponent(backups[0]))
        try require(recovered == external, "conflict lost the displaced external version")
        print("PASS thought rewrite preserves both versions after follow-up \(followupEdit.rawValue)")
        return
    }
    try await writer.setThought("Reflection", forCapture: id, inNoteAt: url, at: date)
    try require(!FileManager.default.fileExists(atPath: replacement.path), "test did not make the external \(edit.rawValue)")
    let saved = try checkRead(url)
    let expected = CaptureFormat.settingThought("Reflection", forCapture: id, in: external, at: date, calendar: calendar)
    try require(saved == expected, "thought save overwrote the external \(edit.rawValue)")
    let names = try FileManager.default.contentsOfDirectory(atPath: vault.root.path)
    try require(!names.contains { $0.hasPrefix(".note-") }, "thought save left a temporary file after retry")
    print("PASS thought rewrite keeps an external \(edit.rawValue) made at installation")
}

private func checkThoughtFormatRegressions() async throws {
    let calendar = checkCalendar()
    let date = checkDate(2026, 10, 13, 14, 30)
    let id = UUID(uuidString: "a1b2c3d4-0000-4000-8000-00000000000f")!
    let nextID = UUID(uuidString: "00000000-0000-4000-8000-000000000002")!
    let marker = "<!-- capture:\(id.uuidString.lowercased()) at=2026-10-13T14:30:00+05:30 app=\"Safari\" -->"
    let original = "# N\n\n### Safari\n\(marker)\n\nHello\n"
    func updating(_ text: String, in contents: String = original) -> String? {
        CaptureFormat.settingThought(text, forCapture: id, in: contents, at: date, calendar: calendar)
    }
    func parse(_ contents: String) -> [ParsedBlock] {
        NoteParser.parse(contents: contents, notePath: "N.md", titleFallback: "N", calendar: calendar).blocks
    }

    let base = try checkMakeDirectory("thought-format")
    defer { checkRemoveDirectory(base) }
    let vault = Vault(root: base.appendingPathComponent("Vault"))
    try vault.prepare()
    let writer = NoteWriter(vault: vault, calendar: calendar)
    let url = vault.root.appendingPathComponent("N.md")
    let reflected = updating("reflection")!
    try checkWrite(reflected, to: url)
    let next = Capture(id: nextID, createdAt: date, content: .text("Next"), source: CaptureSource(appName: "Safari"))
    try await writer.append(next, to: url, title: "N")
    let appended = try checkRead(url)
    let sameSourceHeading = appended.contains("reflection\n\n### Safari\n<!-- capture:\(nextID.uuidString.lowercased())")
        && NoteWriter.sourceGroupingMatchesFullParser(reflected, source: "Safari", calendar: calendar)

    let code = "```c\n#include <x.h>\n<!-- literal -->\n\\path\n```"
    let fencedText = "# heading\n\(code)\n\\# literal"
    let fenced = updating(fencedText)!
    let fencedCodeIsLiteral = fenced.contains("\n\(code)\n") && parse(fenced).first?.thought == fencedText

    let fragment = "\n### Safari\n\(marker)\n\n \t\n"
    let reflectedWithFragment = updating("reflection", in: original + fragment)!
    let thoughtOnly = marker + "\n\n" + CaptureFormat.thoughtBlock(captureID: id, text: "old", createdAt: date, calendar: calendar)
    let editsCompleteCapture = reflectedWithFragment == reflected + fragment
        && parse(reflectedWithFragment).first?.thought == "reflection"
        && updating("reflection", in: marker + "\n\n") == nil
        && updating("new", in: thoughtOnly + fragment).flatMap { parse($0).first?.thought } == "new"

    let openFence = "# heading\n~~~~c\n#include <x.h>"
    let nextBlock = CaptureFormat.block(for: next, noteRelativeDir: "", calendar: calendar)
    let withOpenFence = updating(openFence, in: original + "\n" + nextBlock)!
    let reopened = parse(withOpenFence)
    let closedFence = openFence + "\n~~~~"
    let automaticClosingFenceIsHidden = withOpenFence.contains("\n~~~~\n\n### Safari\n")
        && reopened.count == 2 && reopened.first?.thought == openFence
        && parse(updating(closedFence)!).first?.thought == closedFence

    let checks = [
        ("same-source append repeats the heading after a thought", sameSourceHeading),
        ("fenced thought code stays literal in Markdown and round-trips", fencedCodeIsLiteral),
        ("thought updates skip empty duplicate capture fragments", editsCompleteCapture),
        ("auto-closed thought fence stays out of the parsed thought", automaticClosingFenceIsHidden),
    ]
    for (label, passed) in checks {
        print("\(passed ? "PASS" : "FAIL") thought \(label)")
    }
    try require(checks.allSatisfy { $0.1 }, "thought Markdown regressions")
}

func checkThoughtParsing() throws {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(secondsFromGMT: 19_800)!
    let date = calendar.date(from: DateComponents(year: 2026, month: 10, day: 13, hour: 14, minute: 30))!
    let id = UUID(uuidString: "A1B2C3D4-0000-4000-8000-00000000000F")!
    let other = UUID(uuidString: "00000000-0000-4000-8000-000000000002")!
    let marker = "<!-- capture:a1b2c3d4-0000-4000-8000-00000000000f at=2026-10-13T14:30:00+05:30 app=\"Safari\" -->"
    let thought = CaptureFormat.thoughtBlock(captureID: id, text: "Reflect é\nnext", createdAt: date, calendar: calendar)
    func parse(_ contents: String) -> [ParsedBlock] {
        NoteParser.parse(contents: contents, notePath: "Thought.md", titleFallback: "Thought", calendar: calendar).blocks
    }
    func expect(_ blocks: [ParsedBlock], body: String, thought expected: String?, _ label: String) throws {
        try require(blocks.count == 1, "thought parse \(label): expected one block, got \(blocks.count)")
        let block = blocks[0]
        try require(block.body == body && block.thought == expected,
                    "thought parse \(label): body \(block.body.debugDescription), thought \(String(describing: expected?.debugDescription))")
        print("PASS thought parse \(label)")
    }
    try expect(parse("# Thought\n\n" + marker + "\n\nHello body\n\n" + thought),
               body: "Hello body", thought: "Reflect é\nnext", "text capture")
    let image = parse("# Thought\n\n" + marker + "\n\n![](assets/x.png)\n\n" + thought)
    try require(image.count == 1 && image[0].kind == .image && image[0].assetPath == "assets/x.png",
                "image capture with a thought must remain an image")
    try expect(image, body: "![](assets/x.png)", thought: "Reflect é\nnext", "image capture")
    let otherThought = CaptureFormat.thoughtBlock(captureID: other, text: "Elsewhere", createdAt: date, calendar: calendar)
    try expect(parse("# Thought\n\n" + marker + "\n\nHello body\n\n" + otherThought),
               body: "Hello body\n\n" + otherThought.dropLast(), thought: nil, "other capture's thought stays in body")
    try expect(parse("# Thought\n\n" + marker + "\n\nHello body\n"), body: "Hello body", thought: nil, "capture without thought")
    let labelless = "<!-- thought:a1b2c3d4-0000-4000-8000-00000000000f at=2026-10-13T14:30:00+05:30 -->\n\nPlain thought\n"
    try expect(parse("# Thought\n\n" + marker + "\n\nHello body\n\n" + labelless),
               body: "Hello body", thought: "Plain thought", "label-less thought")
}

func checkThoughtSearch() async throws {
    let base = try checkMakeDirectory("thought-search")
    defer { checkRemoveDirectory(base) }
    let vault = Vault(root: base.appendingPathComponent("Vault"))
    try vault.prepare()
    let calendar = checkCalendar()
    let date = checkDate(2026, 10, 13, 14, 30)
    let id = UUID(uuidString: "A1B2C3D4-0000-4000-8000-00000000000F")!
    let marker = "<!-- capture:\(id.uuidString.lowercased()) at=2026-10-13T14:30:00+05:30 app=\"Safari\" -->"
    let thought = CaptureFormat.thoughtBlock(captureID: id, text: "thoughtonlyneedle", createdAt: date, calendar: calendar)
    try checkWrite("# Thought\n\n\(marker)\n\nbodyonlyneedle\n\n\(thought)", to: vault.root.appendingPathComponent("Thought.md"))
    let index = try SearchIndex(vault: vault, databaseURL: base.appendingPathComponent("index.sqlite"), calendar: calendar)
    _ = try await index.sync()
    let hits = try await index.search("thoughtonlyneedle")
    try require(hits.count == 1 && hits[0].notePath == "Thought.md",
                "a word found only in a capture's thought must match that capture")
    let blocks = try await index.embeddableBlocks()
    guard let textBlock = blocks.first(where: { $0.key == hits[0].embeddingKey }) else {
        throw CheckFailure.failed("thought match missing from semantic inputs")
    }
    try require(textBlock.body == "thoughtonlyneedle\n\nbodyonlyneedle" && textBlock.ocrText.isEmpty,
                "semantic text must prioritize the thought without adding OCR")
    let semanticHit = try await index.hits(forEmbeddingKeys: [textBlock.key])[textBlock.key]
    try require(semanticHit?.body == "bodyonlyneedle" && semanticHit?.snippet.contains("thoughtonlyneedle") == true,
                "semantic result must preserve copied body and show thought")
    let imageID = UUID()
    let image = Capture(id: imageID, createdAt: date, content: .image(assetPath: "assets/image.png"), source: CaptureSource())
    let writer = NoteWriter(vault: vault, calendar: calendar)
    try await writer.setThought("updatedtextthought", forCapture: id, inNoteAt: vault.root.appendingPathComponent("Thought.md"), at: date)
    try await index.reindex(note: vault.root.appendingPathComponent("Thought.md"))
    let changedText = try await index.embeddableBlocks().first { $0.key == textBlock.key }
    try require(changedText?.body.hasPrefix("updatedtextthought") == true && changedText?.body.contains("thoughtonlyneedle") == false,
                "editing a thought must update the text vector input")
    try await writer.setThought(nil, forCapture: id, inNoteAt: vault.root.appendingPathComponent("Thought.md"), at: date)
    try await index.reindex(note: vault.root.appendingPathComponent("Thought.md"))
    let removedText = try await index.embeddableBlocks().first { $0.key == textBlock.key }
    try require(removedText?.body == "bodyonlyneedle", "removing a thought must restore the text vector input")
    let imageURL = vault.root.appendingPathComponent("Image.md")
    try await writer.append(image, to: imageURL, title: "Image")
    try await writer.setThought("imagethoughtneedle", forCapture: imageID, inNoteAt: imageURL, at: date)
    try await index.reindex(note: imageURL)
    guard let imageBlock = try await index.embeddableBlocks().first(where: { $0.key.contains(imageID.uuidString.lowercased()) }) else {
        throw CheckFailure.failed("image thought missing from semantic inputs")
    }
    try require(imageBlock.ocrText == "imagethoughtneedle" && imageBlock.body.contains("![]("),
                "image thought must be embedded without altering the image body")
    let imageHit = try await index.hits(forEmbeddingKeys: [imageBlock.key])[imageBlock.key]
    try require(imageHit?.snippet.contains("imagethoughtneedle") == true && imageHit?.body.contains("![](") == true,
                "image semantic hit must preserve body and show thought")
    let imageBytes = Data([1, 2, 3])
    try imageBytes.write(to: vault.assetsURL.appendingPathComponent("image.png"))
    try await index.setImageText(assetPath: "assets/image.png", text: "ocrneedle", fingerprint: SearchIndex.imageFingerprint(imageBytes))
    let withOCR = try await index.embeddableBlocks().first { $0.key == imageBlock.key }
    try require(withOCR?.ocrText == "imagethoughtneedle\n\nocrneedle", "image semantic text must retain thought and OCR")
    try await writer.setThought("updatedthoughtneedle", forCapture: imageID, inNoteAt: imageURL, at: date)
    try await index.reindex(note: imageURL)
    let updated = try await index.embeddableBlocks().first { $0.key == imageBlock.key }
    try require(updated?.ocrText.contains("updatedthoughtneedle") == true && updated?.ocrText.contains("imagethoughtneedle") == false,
                "editing image thought must update semantic text")
    try await writer.setThought(nil, forCapture: imageID, inNoteAt: imageURL, at: date)
    try await index.reindex(note: imageURL)
    let removed = try await index.embeddableBlocks().first { $0.key == imageBlock.key }
    try require(removed?.ocrText == "ocrneedle", "removing thought must retain OCR")
    print("PASS thought search finds thought-only word and refreshes text and image inputs")
}

func checkThoughtFileMetadata() async throws {
    let calendar = checkCalendar()
    let date = checkDate(2026, 10, 13, 14, 30)
    let id = UUID(uuidString: "A1B2C3D4-0000-4000-8000-00000000000F")!
    let marker = "<!-- capture:\(id.uuidString.lowercased()) at=2026-10-13T14:30:00+05:30 app=\"Safari\" -->"
    let note = "# Thought\n\n\(marker)\n\nHello body\n"
    let base = try checkMakeDirectory("thought-metadata")
    defer { checkRemoveDirectory(base) }
    let vault = Vault(root: base.appendingPathComponent("Vault", isDirectory: true))
    try vault.prepare()
    let writer = NoteWriter(vault: vault, calendar: calendar)

    let bomURL = vault.root.appendingPathComponent("Bom.md")
    try checkWrite("\u{FEFF}" + note, to: bomURL)
    try await writer.setThought("Bom thought", forCapture: id, inNoteAt: bomURL, at: date)
    let bomData = try Data(contentsOf: bomURL)
    try require(bomData.starts(with: [0xEF, 0xBB, 0xBF]), "setThought dropped the leading BOM")
    let bomText = try checkRead(bomURL)
    try require(bomText.contains("Bom thought"), "BOM note lost the inserted thought")
    print("PASS thought metadata keeps BOM")

    let modeURL = vault.root.appendingPathComponent("Mode.md")
    try checkWrite(note, to: modeURL)
    try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: modeURL.path)
    try await writer.setThought("Mode thought", forCapture: id, inNoteAt: modeURL, at: date)
    let mode = try FileManager.default.attributesOfItem(atPath: modeURL.path)[.posixPermissions] as? NSNumber
    try require(mode?.intValue == 0o644, "setThought changed the note mode to \(String(describing: mode))")

    let xattrURL = vault.root.appendingPathComponent("Xattr.md")
    try checkWrite(note, to: xattrURL)
    let attribute = "com.example.fn90"
    let payload: [UInt8] = Array("x".utf8)
    try require(setxattr(xattrURL.path, attribute, payload, payload.count, 0, 0) == 0, "test could not set the xattr")
    try await writer.setThought("Xattr thought", forCapture: id, inNoteAt: xattrURL, at: date)
    var stored = [UInt8](repeating: 0, count: 8)
    let count = getxattr(xattrURL.path, attribute, &stored, stored.count, 0, 0)
    try require(count == payload.count && Array(stored.prefix(count)) == payload, "xattr lost after setThought")
    print("PASS thought metadata keeps mode and xattr")
}
