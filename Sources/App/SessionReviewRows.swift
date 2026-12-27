import AppKit
import Core
import OverlayKit

struct SessionReviewRows {
    let timeline: [SessionReviewRow]
    let groups: [[SessionReviewRow]]

    init(_ review: SessionReview, pipeline: CapturePipeline) {
        let stamp = DateFormatter()
        stamp.locale = Locale(identifier: "en_US_POSIX")
        stamp.calendar = pipeline.calendar
        stamp.timeZone = pipeline.calendar.timeZone
        if let first = review.timeline.first, let last = review.timeline.last,
           !pipeline.calendar.isDate(first.createdAt, inSameDayAs: last.createdAt) {
            stamp.dateFormat = "MMM d, yyyy · HH:mm"
        } else {
            stamp.dateFormat = "HH:mm"
        }
        timeline = review.timeline.map { entry in
            let loader: (@MainActor () async -> NSImage?)?
            if let asset = entry.assetPath {
                loader = { await pipeline.reviewImage(asset) }
            } else { loader = nil }
            return SessionReviewRow(id: entry.id, source: entry.source, detail: entry.detail,
                                    time: stamp.string(from: entry.createdAt), excerpt: entry.excerpt,
                                    thought: entry.thought, sourceLabel: entry.sourceLabel,
                                    sourceLocation: entry.sourceURL.map { $0.isFileURL ? $0.path : $0.absoluteString },
                                    canEditThought: !entry.isNote, imageLoader: loader)
        }
        let byID = Dictionary(uniqueKeysWithValues: timeline.map { ($0.id, $0) })
        groups = review.groups.map { group in group.compactMap { byID[$0.id] } }
    }
}

extension SessionReview.Entry {
    fileprivate var sourceLabel: String? {
        guard let url = sourceURL else { return nil }
        if url.isFileURL { return sourcePage.map { "Page \($0) · Open PDF" } ?? "Open PDF" }
        return url.fragment == nil ? "Open source" : "Open passage"
    }

    func thoughtContent(pipeline: CapturePipeline) -> ThoughtEditorContent {
        let content: ThoughtEditorContent.Excerpt
        if let assetPath {
            content = .image { await pipeline.reviewImage(assetPath) }
        } else { content = .text(excerpt) }
        return ThoughtEditorContent(sourceTitle: source, sourceDetail: detail.isEmpty ? nil : detail, excerpt: content)
    }
}

private extension CapturePipeline {
    @MainActor
    func reviewImage(_ path: String) async -> NSImage? {
        guard !Task.isCancelled, let data = try? await assetData(path),
              let image = await AppMedia.thumbnail(pngData: data, maxPixelSize: 1200), !Task.isCancelled else { return nil }
        return NSImage(cgImage: image, size: .zero)
    }
}
