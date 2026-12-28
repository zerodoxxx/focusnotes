using Xunit;

namespace CaptureApp.Embed.Tests;

public sealed class QueueAndDeadlineTests
{
    [Fact]
    public async Task DeadlineReturnsResultsOrFallbackAndCancelsTheLoser()
    {
        var fast = await SemanticDeadline.RunAsync(TimeSpan.FromSeconds(5), "fallback", _ => Task.FromResult("done"));
        Assert.Equal("done", fast);

        var observed = new TaskCompletionSource<bool>();
        var result = await SemanticDeadline.RunAsync(TimeSpan.FromMilliseconds(50), "fallback", async token =>
        {
            try
            {
                await Task.Delay(Timeout.Infinite, token);
            }
            catch (OperationCanceledException)
            {
                observed.SetResult(true);
                throw;
            }

            return "late";
        });
        Assert.Equal("fallback", result);
        Assert.True(await observed.Task.WaitAsync(TimeSpan.FromSeconds(5)));

        using var cancel = new CancellationTokenSource();
        var running = SemanticDeadline.RunAsync(TimeSpan.FromSeconds(30), "fallback", token => Task.Delay(Timeout.Infinite, token).ContinueWith(_ => "late", CancellationToken.None), cancel.Token);
        await cancel.CancelAsync();
        Assert.Equal("fallback", await running.WaitAsync(TimeSpan.FromSeconds(5)));
    }

    [Fact]
    public async Task DeadlineIsNotDelayedByUncancellableWork()
    {
        // Manual clock: the deadline is fired by hand while the operation is parked in an uncancellable
        // synchronous wait, so there is no wall-clock race with the runner's speed or thread-pool load.
        var clock = new ManualTimeProvider();
        using var started = new ManualResetEventSlim();
        using var release = new ManualResetEventSlim();
        var running = SemanticDeadline.RunAsync(TimeSpan.FromMilliseconds(100), -1, _ =>
        {
            started.Set();
            release.Wait(TimeSpan.FromSeconds(30));
            return Task.FromResult(1);
        }, timeProvider: clock);
        try
        {
            Assert.True(started.Wait(TimeSpan.FromSeconds(30)));
            clock.FireTimers();
            Assert.Equal(-1, await running.WaitAsync(TimeSpan.FromSeconds(30)));
            Assert.False(release.IsSet);
        }
        finally { release.Set(); }
    }

    private sealed class ManualTimeProvider : TimeProvider
    {
        private readonly List<ManualTimer> timers = [];

        public override ITimer CreateTimer(TimerCallback callback, object? state, TimeSpan dueTime, TimeSpan period)
        {
            var timer = new ManualTimer(callback, state);
            lock (timers) timers.Add(timer);
            return timer;
        }

        public void FireTimers()
        {
            ManualTimer[] snapshot;
            lock (timers) snapshot = [.. timers];
            foreach (var timer in snapshot) timer.Fire();
        }

        private sealed class ManualTimer(TimerCallback callback, object? state) : ITimer
        {
            private volatile bool disposed;
            public void Fire() { if (!disposed) callback(state); }
            public bool Change(TimeSpan dueTime, TimeSpan period) => !disposed;
            public void Dispose() => disposed = true;
            public ValueTask DisposeAsync() { Dispose(); return ValueTask.CompletedTask; }
        }
    }

    [Fact]
    public async Task CancelledAndSupersededQueriesNeverRunWhileTheActiveOneDrains()
    {
        await Assert.AllAsync(new[] { false, true }, async cancelPending =>
        {
            var queue = new LatestQueryQueue();
            var release = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
            var started = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
            var ran = new System.Collections.Concurrent.ConcurrentQueue<string>();
            var first = queue.SubmitAsync(async _ =>
            {
                ran.Enqueue("first");
                started.SetResult();
                await release.Task;
                return [1f];
            });
            await started.Task.WaitAsync(TimeSpan.FromSeconds(5));
            using var cancel = new CancellationTokenSource();
            var second = queue.SubmitAsync(_ =>
            {
                ran.Enqueue("second");
                return Task.FromResult(new[] { 2f });
            }, cancel.Token);
            Task<float[]> SubmitLatest() => queue.SubmitAsync(_ =>
            {
                ran.Enqueue("latest");
                return Task.FromResult(new[] { 3f });
            });

            Task<float[]>? latest = null;
            try
            {
                if (cancelPending) await cancel.CancelAsync();
                else latest = SubmitLatest();
                await Assert.ThrowsAnyAsync<OperationCanceledException>(() => first.WaitAsync(TimeSpan.FromSeconds(5)));
                await Assert.ThrowsAnyAsync<OperationCanceledException>(() => second.WaitAsync(TimeSpan.FromSeconds(5)));
            }
            finally { release.TrySetResult(); }

            latest ??= SubmitLatest();
            Assert.Equal(new[] { 3f }, await latest.WaitAsync(TimeSpan.FromSeconds(5)));
            Assert.Equal(["first", "latest"], ran.ToArray());
        });
    }
}
