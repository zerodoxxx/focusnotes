using CaptureApp.Core.Index;

namespace CaptureApp.AppCore.Semantic;

internal static class ProgressiveSearch
{
    internal static async Task RunAsync(string query, SearchIndex index, Func<CancellationToken, Task<SemanticHits>> semantic,
        Func<IReadOnlyList<SearchHit>, bool, Task<bool>> publish, CancellationToken token)
    {
        if (string.IsNullOrWhiteSpace(query))
        {
            var hits = index.Recent(20);
            token.ThrowIfCancellationRequested();
            await publish(hits, false).ConfigureAwait(false);
            return;
        }

        // Both result sources use the same SQLite connection. Publish its keyword rows first.
        var words = index.Search(query);
        token.ThrowIfCancellationRequested();
        var published = words.Count > 0;
        if (published && !await publish(words, false).ConfigureAwait(false)) { return; }
        token.ThrowIfCancellationRequested();
        SemanticHits meaning;
        try { meaning = await semantic(token).ConfigureAwait(false); }
        catch (OperationCanceledException) when (token.IsCancellationRequested) { throw; }
        catch (Exception error) when (error is not OutOfMemoryException) { meaning = SemanticHits.Empty; }
        token.ThrowIfCancellationRequested();
        if (published && meaning.Text.Count == 0 && meaning.Images.Count == 0) { return; }
        var fused = SemanticIndexer.Fuse(words, meaning);
        if (!published || !words.Select(x => x.EmbeddingKey).SequenceEqual(fused.Select(x => x.EmbeddingKey)))
        {
            await publish(fused, published).ConfigureAwait(false);
        }
    }
}
