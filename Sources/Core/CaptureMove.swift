import Foundation

/// Byte-preserving line slicing: only the removal boundary and final newline are normalized.
struct CaptureMoveBlock {
    let text: String
    let heading: String?
    let remainder: Data

    init?(id: UUID, contents: Data, originalBody: String? = nil) {
        guard let contents = String(data: contents, encoding: .utf8) else { return nil }
        var rawLines = contents.components(separatedBy: "\n")
        let lines = rawLines.map { $0.hasSuffix("\r") ? String($0.dropLast()) : $0 }
        let identity = CaptureFormat.markerPrefix + id.uuidString.lowercased()
        let visible = Set(CaptureFormat.unfencedLines(lines))
        func blank(_ line: String) -> Bool { line.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        func headingLevel(_ line: String) -> Int? {
            CaptureFormat.atxHeading(line)?.level
        }
        func marker(_ line: String) -> Bool {
            ["<!-- capture:", "<!-- note:", "<!-- subheading:"].contains { line.hasPrefix($0) }
        }
        // Ignore incomplete replay fragments. Never move a marker without a body.
        let occurrences = lines.indices.filter {
            visible.contains($0) && lines[$0].hasPrefix(identity + " ") && lines[$0].hasSuffix(CaptureFormat.markerSuffix)
        }
        guard let start = occurrences.last(where: { candidate in
            guard let first = ((candidate + 1)..<lines.count).first(where: { !blank(lines[$0]) }) else { return false }
            return !marker(lines[first])
        }) else { return nil }

        // Only the exact saved body distinguishes a selected heading from a later user section.
        let body = originalBody?.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        let known = body.map { lines[(start + 1)...].starts(with: $0) } ?? false
        let scanStart = start + 1 + (known ? body?.count ?? 0 : 0)
        var end = lines.count
        for index in scanStart..<lines.count where visible.contains(index) {
            if marker(lines[index]) { end = index; break }
            guard headingLevel(lines[index]) != nil else { continue }
            // Even a heading followed by a marker may be the end of an edited selection.
            guard known else { return nil }
            end = index
            break
        }
        guard lines[(start + 1)..<end].contains(where: { !blank($0) }) else { return nil }
        var textEnd = end
        while textEnd > start && blank(lines[textEnd - 1]) { textEnd -= 1 }
        text = lines[start..<textEnd].joined(separator: "\n") + "\n"
        var headingIndex: Int?
        if start > 0 {
            for i in (0..<start).reversed() where visible.contains(i) {
                if let level = headingLevel(lines[i]) {
                    if level == 3 { headingIndex = i; break }
                    if level <= 2 { break }
                }
            }
        }
        heading = headingIndex.flatMap { CaptureFormat.atxHeading(lines[$0])?.text }
        var lower = start
        if let h = headingIndex, lines[(h + 1)..<start].allSatisfy(blank) {
            // Later captures under the same heading may sit past note blocks or user text.
            let sectionEnd = (end..<lines.count).first { visible.contains($0) && headingLevel(lines[$0]) != nil } ?? lines.count
            if !(end..<sectionEnd).contains(where: { visible.contains($0) && lines[$0].hasPrefix(CaptureFormat.markerPrefix) }) { lower = h }
        }
        var upper = end == lines.count ? textEnd : end
        while lower > 0 && blank(lines[lower - 1]) { lower -= 1 }
        if end < lines.count {
            while upper < lines.count && blank(lines[upper]) { upper += 1 }
        }
        let separator = lower > 0 && rawLines[lower - 1].hasSuffix("\r") ? "\r" : ""
        rawLines.replaceSubrange(lower..<upper, with: lower > 0 && upper < lines.count ? [separator] : [])
        remainder = Data(rawLines.joined(separator: "\n").utf8)
    }

    func rewritingImages(from source: URL, to destination: URL) -> String {
        let regex = try! NSRegularExpression(pattern: #"!\[(?:\\.|[^\]\\])*\]\("#)
        let matches = regex.matches(in: text, range: NSRange(text.startIndex..., in: text))
        guard !matches.isEmpty else { return text }
        var result = text
        let textLines = text.components(separatedBy: "\n")
        let visibleLines = Set(CaptureFormat.unfencedLines(textLines))
        var paragraphs: [Range<String.Index>] = []
        var paragraphStart: String.Index?
        var paragraphQuoteDepth: Int?
        var lineStart = text.startIndex
        for (number, line) in textLines.enumerated() {
            let lineEnd = text.index(lineStart, offsetBy: line.count)
            var content = line.trimmingCharacters(in: .whitespacesAndNewlines)[...]
            var quoteDepth = 0
            while content.first == ">" {
                quoteDepth += 1
                content = content.dropFirst().drop(while: { $0 == " " || $0 == "\t" })
            }
            let body = String(content)
            let standalone = CaptureFormat.atxHeading(body) != nil || body.hasPrefix("<!--")
            let listItem = body.range(of: #"^(?:[-+*]|\d{1,9}[.)])(?:[ \t]+|$)"#, options: .regularExpression) != nil
            if !visibleLines.contains(number) || body.isEmpty || standalone {
                if let start = paragraphStart { paragraphs.append(start..<lineStart) }
                paragraphStart = nil
                paragraphQuoteDepth = nil
                if visibleLines.contains(number), !body.isEmpty, standalone { paragraphs.append(lineStart..<lineEnd) }
            } else {
                if let start = paragraphStart, paragraphQuoteDepth != quoteDepth || listItem {
                    paragraphs.append(start..<lineStart)
                    paragraphStart = nil
                }
                if paragraphStart == nil {
                    paragraphStart = lineStart
                    paragraphQuoteDepth = quoteDepth
                }
            }
            lineStart = lineEnd < text.endIndex ? text.index(after: lineEnd) : lineEnd
        }
        if let start = paragraphStart { paragraphs.append(start..<text.endIndex) }

        // Only a matching run closes a code span. Unmatched and escaped backticks are text.
        var codeSpans: [Range<String.Index>] = []
        for paragraph in paragraphs {
            var cursor = paragraph.lowerBound
            while cursor < paragraph.upperBound {
                if text[cursor] == "\\" {
                    cursor = text.index(after: cursor)
                    if cursor < paragraph.upperBound { cursor = text.index(after: cursor) }
                    continue
                }
                guard text[cursor] == "`" else { cursor = text.index(after: cursor); continue }
                let opening = cursor
                while cursor < paragraph.upperBound, text[cursor] == "`" { cursor = text.index(after: cursor) }
                let count = text.distance(from: opening, to: cursor)
                var search = cursor
                var closing: String.Index?
                while search < paragraph.upperBound {
                    guard text[search] == "`" else { search = text.index(after: search); continue }
                    let runStart = search
                    while search < paragraph.upperBound, text[search] == "`" { search = text.index(after: search) }
                    if text.distance(from: runStart, to: search) == count { closing = search; break }
                }
                if let closing {
                    codeSpans.append(opening..<closing)
                    cursor = closing
                }
            }
        }
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
        for match in matches.reversed() {
            guard let originalOpening = Range(match.range, in: text) else { continue }
            let prefix = text[..<originalOpening.lowerBound]
            let lineNumber = prefix.filter { $0 == "\n" }.count
            guard visibleLines.contains(lineNumber) else { continue }
            guard !codeSpans.contains(where: { $0.contains(originalOpening.lowerBound) }),
                  let opening = Range(match.range, in: result) else { continue }
            let start = opening.upperBound
            guard start < result.endIndex else { continue }
            let angle = result[start] == "<"
            let linkStart = angle ? result.index(after: start) : start
            var cursor = linkStart
            var depth = 0
            var escaped = false
            var end: String.Index?
            while cursor < result.endIndex {
                let character = result[cursor]
                if escaped { escaped = false }
                else if character == "\\" { escaped = true }
                else if character == "\n" { break }
                else if angle && character == ">" { end = cursor; break }
                else if !angle {
                    if character == "(" { depth += 1 }
                    else if character == ")" {
                        if depth == 0 { end = cursor; break }
                        depth -= 1
                    } else if character.isWhitespace {
                        if cursor > linkStart { end = cursor }
                        break
                    }
                }
                cursor = result.index(after: cursor)
            }
            guard let end else { continue }
            var close = angle ? result.index(after: end) : end
            while close < result.endIndex, result[close] == " " || result[close] == "\t" {
                close = result.index(after: close)
            }
            if close < result.endIndex, result[close] == "\"" || result[close] == "'" || result[close] == "(" {
                let titleCloser: Character = result[close] == "(" ? ")" : result[close]
                close = result.index(after: close)
                var titleEscaped = false
                var titleClosed = false
                while close < result.endIndex, result[close] != "\n", !titleClosed {
                    let character = result[close]
                    close = result.index(after: close)
                    if titleEscaped { titleEscaped = false }
                    else if character == "\\" { titleEscaped = true }
                    else if character == titleCloser { titleClosed = true }
                }
                guard titleClosed else { continue }
                while close < result.endIndex, result[close] == " " || result[close] == "\t" {
                    close = result.index(after: close)
                }
            }
            guard close < result.endIndex, result[close] == ")" else { continue }
            let link = String(result[linkStart..<end])
            guard !link.hasPrefix("/"), URLComponents(string: link)?.scheme == nil else { continue }
            let unescaped = link.replacingOccurrences(of: ##"\\([!"#$%&'()*+,\-./:;<=>?@\[\]\\^_`{|}~])"##,
                                                      with: "$1", options: .regularExpression)
            let decoded = unescaped.removingPercentEncoding ?? unescaped
            let asset = source.deletingLastPathComponent().appendingPathComponent(decoded).standardizedFileURL
            let relative = CaptureFormat.relativePath(from: destination.deletingLastPathComponent(), to: asset)
            let encoded = relative.split(separator: "/", omittingEmptySubsequences: false)
                .map { String($0).addingPercentEncoding(withAllowedCharacters: allowed) ?? String($0) }.joined(separator: "/")
            result.replaceSubrange(linkStart..<end, with: encoded)
        }
        return result
    }
}
