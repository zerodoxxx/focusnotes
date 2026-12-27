import Foundation

/// A snapshot of one Markdown session. Both views refer to the same capture identities.
package struct SessionReview: Sendable {
    package struct MissingCapture: Error {}

    package struct Entry: Sendable, Equatable {
        package let id: UUID
        package let createdAt: Date
        package let isNote: Bool
        package let excerpt: String
        package let assetPath: String?
        package let thought: String?
        package let source: String
        package let detail: String
        package let sourceURL: URL?
        package let sourcePage: Int?

        fileprivate init?(_ block: ParsedBlock) {
            guard let id = block.captureID, let createdAt = block.createdAt else { return nil }
            self.id = id
            self.createdAt = createdAt
            isNote = block.kind == .note
            assetPath = block.assetPath
            thought = block.thought
            let link = Self.sourceLink(in: block)
            sourceURL = link?.url
            sourcePage = block.sourcePage
            excerpt = link?.excerpt ?? block.body
            let heading = CaptureFormat.sourceHeading(CaptureSource(appName: block.sourceApp, windowTitle: block.windowTitle))
            if isNote {
                source = "Typed note"
                detail = ""
            } else if let url = sourceURL, url.isFileURL {
                source = url.lastPathComponent
                detail = "PDF"
            } else {
                let host = sourceURL?.host()
                source = (heading == "Unknown source" || heading == block.sourceApp) ? (host ?? heading) : heading
                let description = host ?? block.sourceApp
                detail = description == source ? "" : description ?? ""
            }
        }

        package var sourceLabel: String? {
            guard let url = sourceURL else { return nil }
            if url.isFileURL { return sourcePage.map { "Page \($0) · Open PDF" } ?? "Open PDF" }
            guard let fragment = URLComponents(url: url, resolvingAgainstBaseURL: false)?.percentEncodedFragment else {
                return "Open source"
            }
            let slug = String(fragment.components(separatedBy: ":~:")[0])
            let bytes = Array(slug.utf8)
            guard !bytes.isEmpty, bytes.count <= 80,
                  bytes.contains(where: { (65...90).contains($0) || (97...122).contains($0) }),
                  bytes.allSatisfy({ (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }),
                  bytes.first != 45, bytes.last != 45, !slug.contains("--") else { return "Open passage" }
            let title = slug.replacingOccurrences(of: "-", with: " ")
            return title.prefix(1).uppercased() + title.dropFirst()
        }

        /// Source lines can come from another Markdown editor. Never launch arbitrary file types or schemes.
        private static func sourceLink(in block: ParsedBlock) -> (url: URL, excerpt: String)? {
            guard let raw = block.sourceURL,
                  let parts = URLComponents(string: raw), let url = parts.url,
                  parts.user == nil, parts.password == nil else { return nil }
            let lines = block.body.split(separator: "\n", omittingEmptySubsequences: false)
            guard let index = lines.firstIndex(where: { !$0.allSatisfy(\.isWhitespace) }),
                  NoteParser.isSourceLine(String(lines[index])) else { return nil }
            if url.isFileURL {
                guard parts.port == nil, parts.query == nil, parts.fragment == nil,
                      let path = parts.percentEncodedPath.removingPercentEncoding,
                      !path.hasPrefix("//"), !path.contains("\0"), !path.contains("\\"),
                      url.pathExtension.lowercased() == "pdf" else { return nil }
            }
            let text = lines[(index + 1)...].drop(while: { $0.allSatisfy(\.isWhitespace) })
            return (url, text.joined(separator: "\n"))
        }

        fileprivate enum Group: Hashable {
            case article(String), document(String), heading(String, String), notes
        }

        fileprivate var group: Group {
            if isNote { return .notes }
            guard let url = sourceURL, var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
                return .heading(source, detail)
            }
            if url.isFileURL { return .document(url.standardizedFileURL.path) }
            // The fragment locates the passage. Keep the path and query that identify the article.
            parts.fragment = nil
            parts.scheme = parts.scheme?.lowercased()
            parts.host = parts.host?.lowercased()
            if parts.path.isEmpty { parts.path = "/" }
            return .article(parts.string ?? url.absoluteString)
        }
    }

    package let notePath: String
    package let title: String
    package let timeline: [Entry]
    package let groups: [[Entry]]

    package init(vault: Vault, notePath: String, calendar: Calendar, focus: UUID? = nil) throws {
        guard Vault.noteKind(for: notePath) == .session else { throw POSIXError(.EPERM) }
        guard let data = try vault.fileSnapshot(noteID: notePath)?.contents else { throw CocoaError(.fileReadNoSuchFile) }
        guard let text = String(data: data, encoding: .utf8) else { throw CocoaError(.fileReadInapplicableStringEncoding) }
        let fallback = ((notePath as NSString).lastPathComponent as NSString).deletingPathExtension
        let note = NoteParser.parse(contents: text, notePath: notePath, titleFallback: fallback, calendar: calendar)
        self.notePath = notePath
        title = note.title
        timeline = note.blocks.compactMap(Entry.init).sorted { $0.createdAt < $1.createdAt }
        if let focus, !timeline.contains(where: { $0.id == focus }) { throw MissingCapture() }
        var indices: [Entry.Group: Int] = [:]
        var ordered: [[Entry]] = []
        for entry in timeline {
            let key = entry.group
            if let index = indices[key] {
                ordered[index].append(entry)
            } else {
                indices[key] = ordered.count
                ordered.append([entry])
            }
        }
        groups = ordered
    }
}
