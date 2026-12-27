using CaptureApp.AppCore.Semantic;
using CaptureApp.Core;
using CaptureApp.Core.Index;
using Xunit;

namespace CaptureApp.AppCore.Tests;

public sealed class ProgressiveSearchTests
{
    private static void Populate(CapturePipeline pipeline)
    {
        pipeline.Service.SaveText("needle apple", new(), "Alpha");
        pipeline.Service.SaveText("meaning orange", new(), "Beta");
        pipeline.Index.Sync();
    }

    [Fact]
    public async Task PublishesKeywordsBeforeSemanticAndThenFusedResults()
    {
        using var temp = new TempDirectory();
        using var pipeline = TestPipeline.Open(temp);
        Populate(pipeline);
        var semantic = new TaskCompletionSource<SemanticHits>(TaskCreationOptions.RunContinuationsAsynchronously);
        var first = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var updates = new List<IReadOnlyList<SearchHit>>();
        var run = ProgressiveSearch.RunAsync("needle", pipeline.Index, _ => semantic.Task,
            (hits, _) => { updates.Add(hits); first.TrySetResult(); return Task.FromResult(true); }, CancellationToken.None);
        await first.Task.WaitAsync(TimeSpan.FromSeconds(5), TestContext.Current.CancellationToken);
        Assert.False(run.IsCompleted);
        Assert.Equal(["Alpha.md"], updates[0].Select(x => x.NotePath));
        semantic.SetResult(new(pipeline.Index.Search("meaning"), []));
        await run.WaitAsync(TimeSpan.FromSeconds(5), TestContext.Current.CancellationToken);
        Assert.Equal(2, updates.Count);
        Assert.Equal(["Alpha.md", "Beta.md"], updates[1].Select(x => x.NotePath));
    }

    [Fact]
    public async Task SynchronousSemanticSetupCannotBlockKeywordResults()
    {
        using var temp = new TempDirectory();
        using var pipeline = TestPipeline.Open(temp);
        Populate(pipeline);
        var release = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var first = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var run = Task.Run(() => ProgressiveSearch.RunAsync("needle", pipeline.Index, _ =>
        {
            release.Task.GetAwaiter().GetResult();
            return Task.FromResult(SemanticHits.Empty);
        }, (_, _) => { first.TrySetResult(); return Task.FromResult(true); }, CancellationToken.None),
            TestContext.Current.CancellationToken);
        try
        {
            await first.Task.WaitAsync(TimeSpan.FromSeconds(5), TestContext.Current.CancellationToken);
            Assert.False(run.IsCompleted);
        }
        finally { release.TrySetResult(); }
        await run.WaitAsync(TimeSpan.FromSeconds(5), TestContext.Current.CancellationToken);
    }

    [Fact]
    public async Task EmptyKeywordWaitsForSemanticAndBlankQueryUsesRecent()
    {
        using var temp = new TempDirectory();
        using var pipeline = TestPipeline.Open(temp);
        Populate(pipeline);
        var semantic = new TaskCompletionSource<SemanticHits>(TaskCreationOptions.RunContinuationsAsynchronously);
        var calls = new List<string>();
        var run = ProgressiveSearch.RunAsync("absent", pipeline.Index, _ => semantic.Task,
            (hits, _) => { calls.Add(string.Join(",", hits.Select(x => x.NotePath))); return Task.FromResult(true); }, CancellationToken.None);
        Assert.Empty(calls);
        semantic.SetResult(new(pipeline.Index.Search("meaning"), []));
        await run.WaitAsync(TimeSpan.FromSeconds(5), TestContext.Current.CancellationToken);
        Assert.Equal(["Beta.md"], calls);
        calls.Clear();
        await ProgressiveSearch.RunAsync("", pipeline.Index, _ => throw new Exception(),
            (hits, _) => { calls.AddRange(hits.Select(x => x.NotePath)); return Task.FromResult(true); }, CancellationToken.None);
        Assert.Equal(2, calls.Count);
        Assert.Contains("Alpha.md", calls);
    }

    [Fact]
    public async Task CancelledOrUnchangedRefinementDoesNotPublish()
    {
        using var temp = new TempDirectory();
        using var pipeline = TestPipeline.Open(temp);
        Populate(pipeline);
        using var cancel = new CancellationTokenSource();
        var semantic = new TaskCompletionSource<SemanticHits>(TaskCreationOptions.RunContinuationsAsynchronously);
        var calls = 0;
        var run = ProgressiveSearch.RunAsync("needle", pipeline.Index, _ => semantic.Task,
            (_, _) => { calls++; return Task.FromResult(true); }, cancel.Token);
        cancel.Cancel();
        semantic.SetResult(SemanticHits.Empty);
        await Assert.ThrowsAnyAsync<OperationCanceledException>(() => run);
        Assert.Equal(1, calls);
        calls = 0;
        await ProgressiveSearch.RunAsync("needle", pipeline.Index, _ => Task.FromResult(SemanticHits.Empty),
            (_, _) => { calls++; return Task.FromResult(true); }, CancellationToken.None);
        Assert.Equal(1, calls);
        await ProgressiveSearch.RunAsync("needle", pipeline.Index, _ => throw new InvalidOperationException(),
            (_, _) => { calls++; return Task.FromResult(true); }, CancellationToken.None);
        Assert.Equal(2, calls);
    }
}
