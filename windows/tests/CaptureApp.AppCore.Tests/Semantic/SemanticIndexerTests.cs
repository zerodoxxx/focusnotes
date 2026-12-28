using CaptureApp.AppCore.Semantic;
using CaptureApp.AppCore.Shell;
using CaptureApp.Core;
using CaptureApp.Core.Index;
using CaptureApp.Embed;
using Microsoft.Data.Sqlite;
using Xunit;

namespace CaptureApp.AppCore.Tests.Semantic;

public sealed class SemanticIndexerTests : IDisposable
{
    private const string VectorsFile = "vectors.sqlite";

    private readonly TempDirectory temp = new();
    private readonly FakeSource source = new();
    private readonly FakeEmbedder embedder = new();
    private readonly ManualTime time = new();
    private readonly List<VectorStore> stores = [];
    private bool gate = true;

    private SemanticIndexer Create(bool enabled = true, IReadOnlyList<TimeSpan>? retryDelays = null)
    {
        var path = Path.Combine(temp.Path, VectorsFile);
        return new SemanticIndexer(source, () => embedder, () => Store(path), enabled, () => gate, time, retryDelays);
    }

    private VectorStore Store(string path)
    {
        var store = new VectorStore(path);
        stores.Add(store);
        return store;
    }

    private VectorStore Inspect() => new(Path.Combine(temp.Path, VectorsFile));

    public void Dispose()
    {
        foreach (var store in stores)
        {
            store.Dispose();
        }

        temp.Dispose();
    }

    private static readonly TimeSpan Debounce = TimeSpan.FromSeconds(2);

    [Fact]
    public async Task EscapedThoughtsFitAFullRequestAndFingerprintTheSentPrefix()
    {
        var thought = new string('\u0001', 700_000);
        var body = thought + "\n\nexcerpt";
        for (var i = 0; i < SemanticIndexer.BatchSize - 1; i++)
            source.Blocks.Add(FakeSource.Text($"note.md#{i}", thought, body));
        source.Assets["assets/image.png"] = [1];
        source.Blocks.Add(FakeSource.Image("note.md#image", thought, "assets/image.png", body));
        source.Blocks.Add(FakeSource.Text("next.md#1", "Next", "still indexed"));
        var indexer = Create();
        try
        {
            await indexer.FlushAsync();
            var (prefix, count) = embedder.DocumentBatches[0];
            Assert.Equal(SemanticIndexer.BatchSize, count);
            Assert.NotEmpty(prefix);
            Assert.StartsWith(prefix, thought, StringComparison.Ordinal);
            var empty = new EmbedRequest { Operation = "embedDocuments", Texts = [.. Enumerable.Repeat("", count)], Title = "" };
            var fieldBytes = EmbedProtocol.EncodeLine(prefix).Length - 3; // quotes and newline
            Assert.True(EmbedProtocol.EncodeLine(empty).Length + (count + 1) * fieldBytes <= EmbedProtocol.MaxLineBytes);
            using var store = Inspect();
            var expected = EmbeddingFingerprint.Document(prefix, prefix);
            var fingerprints = store.Fingerprints();
            Assert.Equal(expected, fingerprints["note.md#0"]);
            Assert.Equal(expected, fingerprints["note.md#image#ocr"]);
            Assert.Contains("next.md#1", fingerprints.Keys);

            source.Blocks[0] = FakeSource.Text("note.md#0", thought, prefix[..^1] + "🙂more");
            await indexer.FlushAsync();
            Assert.Equal(EmbeddingFingerprint.Document(prefix[..^1], prefix), store.Fingerprints()["note.md#0"]);
        }
        finally { await indexer.StopAsync(); }
    }

    [Fact]
    public async Task ThoughtSaveSchedulesReconciliationWithoutAWatcher()
    {
        using var pipeline = TestPipeline.Open(temp);
        var saved = pipeline.Commit(pipeline.PrepareText("quiet capture", new()));
        var indexer = new SemanticIndexer(new VaultSemanticSource(pipeline.Index, pipeline.Vault), () => embedder,
            () => Store(Path.Combine(temp.Path, VectorsFile)), true, () => gate, time);
        var coordinator = new CaptureCoordinator(pipeline, new HeadlessCaptureHost()) { Semantic = indexer };
        try
        {
            Assert.False(pipeline.Monitor.IsRunning);
            await coordinator.SetThoughtAsync("first thought", saved.CaptureId, saved.Destination.Url);
            Assert.Equal(1, time.PendingTimers);
            await indexer.FlushAsync();
            var hit = Assert.Single((await indexer.SearchAsync("first thought", cancellationToken: TestContext.Current.CancellationToken)).Text);
            Assert.Equal("first thought", hit.Snippet);
            Assert.Equal("quiet capture", hit.Body);
            await coordinator.SetThoughtAsync(null, saved.CaptureId, saved.Destination.Url);
            Assert.Equal(1, time.PendingTimers);
        }
        finally { await indexer.StopAsync(); }
    }

    [Fact]
    public async Task ScheduleDebouncesTwoSecondsAndCoalesces()
    {
        source.Blocks.Add(FakeSource.Text("a.md#1", "A", "alpha"));
        var indexer = Create();
        indexer.Schedule();
        time.Advance(TimeSpan.FromSeconds(1.5));
        indexer.Schedule();
        time.Advance(TimeSpan.FromSeconds(1.5));
        Assert.Equal([TimeSpan.FromMilliseconds(500)], time.PendingDelays);
        Assert.Empty(embedder.DocumentBatches);

        time.Advance(TimeSpan.FromSeconds(0.6));
        await Wait.Until(() => embedder.DocumentBatches.Count == 1, "the debounced pass");
        await indexer.FlushAsync();
        Assert.Single(embedder.DocumentBatches);
        using var store = Inspect();
        Assert.Equal(new[] { "a.md#1" }, store.Keys());
    }

    [Fact]
    public async Task BatchesWithinANoteAndUpdatesOnlyChangedBlocks()
    {
        for (var i = 0; i < 20; i++)
        {
            source.Blocks.Add(FakeSource.Text($"a.md#{i:D2}", "A", $"text {i}"));
        }

        source.Blocks.Add(FakeSource.Text("b.md#1", "B", "other"));
        var indexer = Create();
        await indexer.FlushAsync();

        Assert.Equal(new[] { ("A", 16), ("A", 4), ("B", 1) }, embedder.DocumentBatches);
        using var store = Inspect();
        Assert.Equal(21, store.Keys().Count);
        await indexer.FlushAsync();
        Assert.Equal(3, embedder.DocumentBatches.Count);
        source.Blocks[0] = FakeSource.Text("a.md#00", "A", "edited");
        source.Blocks.RemoveAt(1);
        await indexer.FlushAsync();
        Assert.Equal(new[] { ("A", 16), ("A", 4), ("B", 1), ("A", 1) }, embedder.DocumentBatches);
        Assert.Equal(20, store.Keys().Count);
        Assert.DoesNotContain("a.md#01", store.Keys());
    }

    [Fact]
    public async Task FailedBatchRollsBackAndCanBeRetried()
    {
        source.Blocks.Add(FakeSource.Text("a.md#1", "A", "alpha"));
        source.Blocks.Add(FakeSource.Text("a.md#2", "A", "beta"));
        using var inspect = Inspect();
        using var writer = Inspect();
        using var connection = new SqliteConnection(new SqliteConnectionStringBuilder { DataSource = Path.Combine(temp.Path, VectorsFile), Pooling = false }.ToString());
        connection.Open();
        using var command = connection.CreateCommand();
        command.CommandText = "CREATE TRIGGER reject_second BEFORE INSERT ON embeddings WHEN NEW.key = 'a.md#2' BEGIN SELECT RAISE(ABORT, 'test failure'); END";
        command.ExecuteNonQuery();
        Assert.Empty(writer.Keys());
        Assert.Empty(inspect.Keys());

        var indexer = new SemanticIndexer(source, () => embedder, () => writer, true, () => gate, time);
        await indexer.FlushAsync();
        Assert.Empty(writer.Keys());
        Assert.Empty(inspect.Keys());

        command.CommandText = "DROP TRIGGER reject_second";
        command.ExecuteNonQuery();
        await indexer.FlushAsync();
        Assert.Equal(new[] { "a.md#1", "a.md#2" }, writer.Keys());
        Assert.Equal(new[] { "a.md#1", "a.md#2" }, inspect.Keys());
        Assert.Equal(new[] { ("A", 2), ("A", 2) }, embedder.DocumentBatches);
    }

    [Fact]
    public async Task LegacyMissingFingerprintsAreReembeddedOrRemoved()
    {
        source.Blocks.Add(FakeSource.Text("a.md#1", "A", "alpha"));
        using (var store = Inspect())
        {
            var vector = new float[256];
            vector[0] = 1;
            store.Upsert("a.md#1", vector);
            store.Upsert("stale", vector);
        }

        await Create().FlushAsync();
        using var after = Inspect();
        Assert.Equal(new[] { "a.md#1" }, after.Keys());
        Assert.Single(after.Fingerprints());
        Assert.Equal(new[] { ("A", 1) }, embedder.DocumentBatches);
    }

    [Fact]
    public async Task ImageThoughtIsSearchableWithoutOcr()
    {
        var (root, _, vault, index) = TestPipeline.OpenIndexedVault(temp);
        using (index)
        {
            var id = Guid.NewGuid();
            var url = Path.Combine(root, "Image.md");
            var writer = new NoteWriter(vault, TimeZoneInfo.Utc);
            File.WriteAllBytes(Path.Combine(vault.AssetsUrl, "missing.png"), [1, 2, 3]);
            writer.Append(new(id, DateTimeOffset.UtcNow, CaptureContent.Image("assets/missing.png"), new()), url, "Image");
            writer.SetThought("first reflection", id, url, DateTimeOffset.UtcNow);
            index.Reindex(url);
            var indexer = new SemanticIndexer(new VaultSemanticSource(index, vault), () => embedder,
                () => Store(Path.Combine(temp.Path, VectorsFile)), true, () => gate, time);
            await indexer.FlushAsync();
            var first = Assert.Single((await indexer.SearchAsync("first reflection", cancellationToken: TestContext.Current.CancellationToken)).Images);
            Assert.Equal(id, first.CaptureID);
            Assert.Equal("first reflection", first.Snippet);
            Assert.Contains("![](", first.Body, StringComparison.Ordinal);
            Assert.Single(embedder.Images);
            using (var vectors = Inspect())
                Assert.Contains(first.EmbeddingKey + "#ocr", vectors.Keys());

            writer.SetThought("second reflection", id, url, DateTimeOffset.UtcNow);
            index.Reindex(url);
            await indexer.FlushAsync();
            var changed = Assert.Single((await indexer.SearchAsync("second reflection", cancellationToken: TestContext.Current.CancellationToken)).Images);
            Assert.Equal("second reflection", changed.Snippet);
            writer.SetThought(null, id, url, DateTimeOffset.UtcNow);
            index.Reindex(url);
            await indexer.FlushAsync();
            using (var vectors = Inspect())
                Assert.DoesNotContain(first.EmbeddingKey + "#ocr", vectors.Keys());
            await indexer.StopAsync();
        }
    }

    [Fact]
    public async Task ImageGateStopsMidRunAndResumesOnFalseToTrue()
    {
        source.Assets["assets/one.png"] = new byte[11];
        source.Assets["assets/two.png"] = new byte[22];
        source.Blocks.Add(FakeSource.Text("a.md#t", "A", "alpha"));
        source.Blocks.Add(FakeSource.Image("a.md#i1", "A", "assets/one.png", "ocr one"));
        source.Blocks.Add(FakeSource.Image("a.md#i2", "A", "assets/two.png"));

        gate = false;
        var indexer = Create();
        await indexer.FlushAsync();
        Assert.Empty(embedder.Images);
        using var store = Inspect();
        Assert.Equal(new[] { "a.md#t" }, store.Keys());

        var embedded = 0;
        embedder.Gate = () =>
        {
            if (++embedded == 2) gate = false;
            return Task.CompletedTask;
        };
        gate = true;
        indexer.ImageEmbeddingAllowedChanged(this, true);
        Assert.Equal([Debounce], time.PendingDelays);
        time.Advance(Debounce);
        await Wait.Until(() => store.Keys().Contains("a.md#i1"), "the first image after the gate opened");
        await indexer.FlushAsync();
        Assert.Single(embedder.Images);

        indexer.ImageEmbeddingAllowedChanged(this, false);
        embedder.Gate = null;
        gate = true;
        indexer.ImageEmbeddingAllowedChanged(this, true);
        time.Advance(Debounce);
        await Wait.Until(() => store.Keys().Contains("a.md#i2"), "the second image after the gate reopened");
        await indexer.StopAsync();
        Assert.Equal([11, 22], embedder.Images);
        Assert.Equal(new[] { "a.md#i1", "a.md#i1#ocr", "a.md#i2", "a.md#t" }, store.Keys());
    }

    [Fact]
    public async Task FailuresRetryAtFiveFifteenSixtySecondsAndSuccessResetsTheBudget()
    {
        source.Blocks.Add(FakeSource.Text("a.md#1", "A", "alpha"));
        embedder.Failure = new InvalidOperationException("helper down");
        var indexer = Create();
        indexer.Schedule();
        time.Advance(Debounce);

        foreach (var seconds in new[] { 5, 15, 60 })
        {
            await Wait.Until(() => time.PendingTimers == 1, $"the {seconds}s retry timer");
            Assert.Equal([TimeSpan.FromSeconds(seconds)], time.PendingDelays);
            Assert.Empty(embedder.DocumentBatches);
            if (seconds == 60) embedder.Failure = null;
            time.Advance(TimeSpan.FromSeconds(seconds));
        }

        await Wait.Until(() => embedder.DocumentBatches.Count == 1, "the successful retry");
        await indexer.FlushAsync();
        using var store = Inspect();
        Assert.Equal(new[] { "a.md#1" }, store.Keys());

        source.Blocks.Add(FakeSource.Text("a.md#2", "A", "beta"));
        embedder.Failure = new InvalidOperationException("helper down again");
        await indexer.FlushAsync();
        Assert.Equal([TimeSpan.FromSeconds(5)], time.PendingDelays);
        await indexer.StopAsync();
        Assert.Empty(time.PendingDelays);
    }

    [Fact]
    public async Task DisablingCanBeReversedButStoppingPermanentlyClosesTheHelper()
    {
        source.Blocks.Add(FakeSource.Text("a.md#1", "A", "alpha"));
        var indexer = Create(enabled: false);
        Assert.Equal(SemanticHits.Empty, await indexer.SearchAsync("anything", cancellationToken: TestContext.Current.CancellationToken));
        indexer.Schedule();
        Assert.Empty(time.PendingDelays);
        time.Advance(Debounce);
        Assert.Empty(embedder.DocumentBatches);

        indexer.SetEnabled(true);
        time.Advance(Debounce);
        await Wait.Until(() => embedder.DocumentBatches.Count == 1, "the enabled pass");
        await indexer.FlushAsync();

        indexer.SetEnabled(false);
        Assert.Equal(1, embedder.ShutdownCalls);
        Assert.False(indexer.IsEnabled);
        Assert.Equal(SemanticHits.Empty, await indexer.SearchAsync("anything", cancellationToken: TestContext.Current.CancellationToken));

        indexer.SetEnabled(true);
        await indexer.FlushAsync();
        Assert.True(indexer.IsEnabled);
        await indexer.StopAsync();
        Assert.Equal(1, embedder.CloseCalls);
        indexer.Schedule();
        indexer.SetEnabled(true);
        Assert.False(indexer.IsEnabled);
        Assert.Empty(time.PendingDelays);
        time.Advance(Debounce);
        Assert.Single(embedder.DocumentBatches);
    }

    [Fact]
    public async Task NoClientIsCreatedOnceDisableHasReturned()
    {
        source.Blocks.Add(FakeSource.Text("a.md#1", "A", "alpha"));
        await Assert.AllAsync(new[] { false, true }, async flush =>
        {
            var clients = 0;
            var indexer = new SemanticIndexer(source, () =>
            {
                Interlocked.Increment(ref clients);
                return embedder;
            }, () => Store(Path.Combine(temp.Path, VectorsFile)), true, () => true, time);
            using var reached = new ManualResetEventSlim();
            using var release = new ManualResetEventSlim();
            indexer.BeforeAcquiringResources = () =>
            {
                reached.Set();
                release.Wait(TestContext.Current.CancellationToken);
            };

            Func<Task> use = flush ? indexer.FlushAsync : indexer.WarmAsync;
            var pending = Task.Run(use, TestContext.Current.CancellationToken);
            Assert.True(reached.Wait(TimeSpan.FromSeconds(10), TestContext.Current.CancellationToken), "the resource acquisition was never reached");
            indexer.SetEnabled(false);
            release.Set();
            await pending;
            await indexer.StopAsync();

            Assert.Equal(0, clients);
        });
    }

    [Fact]
    public async Task SemanticSearchReturnsRankedHitsOrAnEmptyResultAtTheDeadline()
    {
        source.Assets["assets/one.png"] = new byte[11];
        source.Blocks.Add(FakeSource.Text("a.md#t", "A", "alpha"));
        source.Blocks.Add(FakeSource.Image("a.md#i", "A", "assets/one.png", "alpha"));
        source.HitsByKey["a.md#t"] = FakeSource.Hit("a.md#t", BlockKind.Text);
        source.HitsByKey["a.md#i"] = FakeSource.Hit("a.md#i", BlockKind.Image);
        var indexer = Create();
        await indexer.FlushAsync();

        var result = await indexer.SearchAsync("alpha", cancellationToken: TestContext.Current.CancellationToken);
        Assert.Equal("a.md#t", Assert.Single(result.Text).EmbeddingKey);
        Assert.Equal("a.md#i", Assert.Single(result.Images).EmbeddingKey);

        var entered = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var release = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        embedder.Gate = () => { entered.TrySetResult(); return release.Task; };
        try
        {
            var search = indexer.SearchAsync("alpha", cancellationToken: TestContext.Current.CancellationToken);
            await entered.Task.WaitAsync(TimeSpan.FromSeconds(5), TestContext.Current.CancellationToken);
            Assert.Equal([TimeSpan.FromMilliseconds(350)], time.PendingDelays);
            time.Advance(TimeSpan.FromMilliseconds(349));
            Assert.False(search.IsCompleted);
            time.Advance(TimeSpan.FromMilliseconds(1));
            Assert.Equal(SemanticHits.Empty, await search.WaitAsync(TimeSpan.FromSeconds(5), TestContext.Current.CancellationToken));
        }
        finally { release.TrySetResult(); }
    }

    [Fact]
    public void FuseUsesReciprocalRankAndDeduplicates()
    {
        var a = FakeSource.Hit("a", BlockKind.Text);
        var b = FakeSource.Hit("b", BlockKind.Text);
        var c = FakeSource.Hit("c", BlockKind.Image);
        var fused = SemanticIndexer.Fuse([a, b], new SemanticHits([b, a], [c]));
        // a: 1/61 + 1/62, b: 1/62 + 1/61, tie broken by first appearance; c: 1/61 alone.
        Assert.Equal(new[] { "a", "b", "c" }, fused.Select(hit => hit.EmbeddingKey));
        Assert.Single(SemanticIndexer.Fuse([a, a], SemanticHits.Empty));
        Assert.Empty(SemanticIndexer.Fuse([a], SemanticHits.Empty, 0));
    }
}
