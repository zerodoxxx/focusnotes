import AppKit

enum ReviewSource {
    /// Build a Skim page link only for a validated local PDF whose chosen reader is Skim.
    static func pageLink(for pdf: URL, page: Int, bundleID: String?) -> URL? {
        guard bundleID == "net.sourceforge.skim-app.skim", pdf.isFileURL,
              pdf.pathExtension.lowercased() == "pdf", (1...999_999).contains(page),
              var parts = URLComponents(url: pdf, resolvingAgainstBaseURL: false) else { return nil }
        parts.scheme = "skim"
        parts.host = ""
        parts.fragment = "page=\(page)"
        return parts.url
    }

    @MainActor
    static func open(_ url: URL, page: Int?) async -> Bool {
        let workspace = NSWorkspace.shared
        if url.isFileURL {
            let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .isAliasFileKey, .volumeIsLocalKey])
            guard values?.isRegularFile == true, values?.isSymbolicLink != true,
                  values?.isAliasFile != true, values?.volumeIsLocal == true else { return false }
            if let page, let reader = workspace.urlForApplication(toOpen: url),
               let link = pageLink(for: url, page: page, bundleID: Bundle(url: reader)?.bundleIdentifier) {
                // Send directly to the selected reader, regardless of the registered scheme handler.
                if (try? await workspace.open([link], withApplicationAt: reader, configuration: .init())) != nil {
                    return true
                }
            }
        }
        return workspace.open(url)
    }
}
