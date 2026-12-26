import Core

struct SearchQuery {
    let index: SearchIndex
    let semantic: @Sendable (String) async -> SemanticHits

    @MainActor
    func run(_ query: String, publish: ([SearchHit]) -> Void) async throws {
        if CaptureFormat.isBlank(query) {
            let recent = try await index.recent(limit: 20)
            if !Task.isCancelled { publish(recent) }
            return
        }

        async let related = semantic(query)
        let words = try await index.search(query)
        guard !Task.isCancelled else { return }
        // Wait for both sources before announcing that nothing matched.
        if !words.isEmpty { publish(words) }

        let meaning = await related
        guard !Task.isCancelled else { return }
        if !words.isEmpty, meaning.text.isEmpty, meaning.images.isEmpty { return }
        let combined = SemanticIndexer.fuse(keyword: words, semantic: meaning)
        if words.isEmpty || !words.elementsEqual(combined, by: { $0.embeddingKey == $1.embeddingKey }) {
            publish(combined)
        }
    }
}
