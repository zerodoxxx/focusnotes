using CaptureApp.Core;
using CaptureApp.Core.Index;
using Xunit;

namespace CaptureApp.AppCore.Tests;

public sealed class TargetedRefreshTests
{
    [Fact]
    public async Task WatcherChangeIsQueuedBeforeNotifyingObservers()
    {
        using var temp = new TempDirectory();
        var (root, state, vault, index) = TestPipeline.OpenIndexedVault(temp);
        using (index)
        {
            var entered = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
            var release = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
            var passes = 0;
            async Task AfterSync()
            {
                if (Interlocked.Increment(ref passes) == 1) { entered.SetResult(); await release.Task; }
            }

            using var monitor = new VaultMonitor(vault, index, state, afterIndexSyncForTesting: AfterSync);
            var startup = monitor.SyncAsync();
            await entered.Task.WaitAsync(TimeSpan.FromSeconds(5), TestContext.Current.CancellationToken);
            File.WriteAllText(Path.Combine(root, "During.md"), "# During\n\nqueuedbeforeobserver\n");
            monitor.ChangeReceived += _ =>
            {
                release.TrySetResult();
                startup.Wait(TimeSpan.FromSeconds(5));
            };
            monitor.OnChanged(new VaultChange(["During.md"], [], false));
            await startup.WaitAsync(TimeSpan.FromSeconds(5), TestContext.Current.CancellationToken);
            Assert.True(Volatile.Read(ref passes) >= 2);
            Assert.Single(index.Search("queuedbeforeobserver"));
        }
    }

    private static async Task<VaultRefreshRequest> Change(VaultMonitor monitor, VaultChange change)
    {
        var complete = new TaskCompletionSource<VaultRefreshRequest>(TaskCreationOptions.RunContinuationsAsynchronously);
        void OnRefresh(VaultRefreshRequest request) => complete.TrySetResult(request);
        monitor.RefreshRequested += OnRefresh;
        try
        {
            monitor.OnChanged(change);
            return await complete.Task.WaitAsync(TimeSpan.FromSeconds(5), TestContext.Current.CancellationToken);
        }
        finally { monitor.RefreshRequested -= OnRefresh; }
    }

    [Fact]
    public async Task AWatcherChangeRefreshesOnlyTheReportedNote()
    {
        using var temp = new TempDirectory();
        var (root, state, vault, index) = TestPipeline.OpenIndexedVault(temp);
        using (index)
        using (var monitor = new VaultMonitor(vault, index, state))
        {
            var first = Path.Combine(root, "First.md");
            var second = Path.Combine(root, "Second.md");
            File.WriteAllText(first, "# First\n\noldfirst\n");
            File.WriteAllText(second, "# Second\n\noldsecond\n");
            await monitor.SyncAsync();
            File.WriteAllText(first, "# First\n\nnewfirstlonger\n");
            File.WriteAllText(second, "# Second\n\nnewsecondlonger\n");
            await Change(monitor, new VaultChange(["First.md"], [], false));
            Assert.Single(index.Search("newfirstlonger"));
            Assert.Empty(index.Search("newsecondlonger"));
            Assert.Single(index.Search("oldsecond"));
        }
    }

    [Theory]
    [InlineData("Report", true)]
    [InlineData("Report", false)]
    [InlineData("/Desktop/Report", true)]
    public async Task WatcherRefreshDetectsEditsWithPreservedSizeAndModificationTime(string name, bool replace)
    {
        using var temp = new TempDirectory();
        var home = Path.Combine(temp.Path, "Home");
        Directory.CreateDirectory(home);
        var state = Path.Combine(temp.Path, "State");
        var vault = new Vault(Path.Combine(temp.Path, "Vault"), Path.Combine(state, "external-notes.json"), home);
        vault.Prepare();
        var note = vault.ResolveNoteName(name);
        Directory.CreateDirectory(Path.GetDirectoryName(note.Url)!);
        var modified = new DateTime(2026, 1, 1, 0, 0, 0, DateTimeKind.Utc);
        File.WriteAllText(note.Url, "originalword");
        File.SetLastWriteTimeUtc(note.Url, modified);
        vault.RegisterExternalNote(note);
        using var index = new SearchIndex(vault, Path.Combine(state, "index.sqlite"), TimeZoneInfo.Utc);
        using var monitor = new VaultMonitor(vault, index, state);
        await monitor.SyncAsync();
        Assert.Single(index.Search("originalword"));

        var target = replace ? note.Url + ".tmp" : note.Url;
        File.WriteAllText(target, "replacedword");
        File.SetLastWriteTimeUtc(target, modified);
        if (replace) { File.Move(target, note.Url, overwrite: true); }
        await Change(monitor, new VaultChange([note.Id], [], false));

        Assert.Empty(index.Search("originalword"));
        Assert.Equal(note.Id, Assert.Single(index.Search("replacedword")).NotePath);
    }

    [Fact]
    public async Task RenameAndLostEventsConverge()
    {
        using var temp = new TempDirectory();
        var (root, state, vault, index) = TestPipeline.OpenIndexedVault(temp);
        using (index)
        using (var monitor = new VaultMonitor(vault, index, state))
        {
            var original = Path.Combine(root, "First.md");
            File.WriteAllText(original, "# First\n\nrenameonly\n");
            await monitor.SyncAsync();
            File.Move(original, Path.Combine(root, "Renamed.md"));
            await Change(monitor, new VaultChange(["First.md", "Renamed.md"], [], false));
            Assert.Equal("Renamed.md", Assert.Single(index.Search("renameonly")).NotePath);
            File.WriteAllText(Path.Combine(root, "Renamed.md"), "# First\n\nrescanonly\n");
            await Change(monitor, new VaultChange([], [], true));
            Assert.Empty(index.Search("renameonly"));
            Assert.Single(index.Search("rescanonly"));
        }
    }

    [Fact]
    public async Task CaseAmbiguousEventsTriggerAFullReconciliation()
    {
        using var temp = new TempDirectory();
        var (root, state, vault, index) = TestPipeline.OpenIndexedVault(temp);
        using (index)
        using (var monitor = new VaultMonitor(vault, index, state))
        {
            File.WriteAllText(Path.Combine(root, "First.md"), "# First\n\noldfirst\n");
            File.WriteAllText(Path.Combine(root, "Other.md"), "# Other\n\noldother\n");
            await monitor.SyncAsync();
            File.WriteAllText(Path.Combine(root, "Other.md"), "# Other\n\nnewotherlonger\n");
            await Change(monitor, new VaultChange(["First.md", "first.md"], [], false));
            Assert.Single(index.Search("newotherlonger"));
        }
    }

    [Fact]
    public async Task OneExactEventReconcilesAnAlreadyIndexedCaseTwin()
    {
        using var temp = new TempDirectory();
        var (root, state, vault, index) = TestPipeline.OpenIndexedVault(temp);
        using (index)
        using (var monitor = new VaultMonitor(vault, index, state))
        {
            var original = Path.Combine(root, "Mixed.md");
            var renamed = Path.Combine(root, "mixed.md");
            File.WriteAllText(original, "# Mixed\n\ntwinneedle\n");
            await monitor.SyncAsync();
            await Change(monitor, new VaultChange(["Mixed.md"], [], false));
            File.Move(original, original + ".tmp");
            File.Move(original + ".tmp", renamed);
            index.Reindex(renamed);
            Assert.Equal(2, index.Search("twinneedle").Count);

            await Change(monitor, new VaultChange(["mixed.md"], [], false));
            Assert.Equal("mixed.md", Assert.Single(index.Search("twinneedle")).NotePath);
        }
    }

    [Fact]
    public async Task WatcherEchoKeepsTheBlocksAlreadyIndexedByCapture()
    {
        using var temp = new TempDirectory();
        using var pipeline = TestPipeline.Open(temp);
        var saved = pipeline.Commit(pipeline.PrepareText("echoedcapture", new()));
        var hit = Assert.Single(pipeline.Index.Search("echoedcapture"));
        // Keep a higher rowid in use so a delete and reinsert cannot reuse the original id.
        pipeline.Commit(pipeline.PrepareText("othercapture", new(), "Other"));
        await Change(pipeline.Monitor, new VaultChange([hit.NotePath], [], false));
        Assert.Equal(hit.BlockID, pipeline.Index.Capture(saved.CaptureId)?.BlockID);
    }

    [Fact]
    public async Task LockedNoteRetriesWithoutAnotherEventAndDoesNotBlockOtherNotes()
    {
        using var temp = new TempDirectory();
        var (root, state, vault, index) = TestPipeline.OpenIndexedVault(temp);
        var clock = new Semantic.ManualTime();
        using (index)
        using (var monitor = new VaultMonitor(vault, index, state) { RetryClock = clock })
        {
            var first = Path.Combine(root, "First.md");
            File.WriteAllText(first, "# First\n\noldlocked\n");
            await monitor.SyncAsync();
            File.WriteAllText(first, "# First\n\nupdatedafterunlock\n");
            File.WriteAllText(Path.Combine(root, "Other.md"), "# Other\n\notherready\n");
            using (new FileStream(first, FileMode.Open, FileAccess.ReadWrite, FileShare.None))
            {
                await Change(monitor, new VaultChange(["First.md", "Other.md"], [], false));
                Assert.Single(index.Search("oldlocked"));
                Assert.Single(index.Search("otherready"));
                Assert.Equal(1, clock.PendingTimers);
                await monitor.SyncAsync();
                Assert.Single(index.Search("oldlocked"));
                Assert.Equal(1, clock.PendingTimers);
            }

            var retried = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
            monitor.RefreshRequested += _ => retried.TrySetResult();
            clock.Advance(TimeSpan.FromSeconds(5));
            await retried.Task.WaitAsync(TimeSpan.FromSeconds(5), TestContext.Current.CancellationToken);
            Assert.Single(index.Search("updatedafterunlock"));
            Assert.Empty(index.Search("oldlocked"));
            Assert.Equal(0, clock.PendingTimers);
        }
    }

    [Fact]
    public async Task PersistentLockStopsAfterFiveRetriesAndOneReconciliation()
    {
        using var temp = new TempDirectory();
        var (root, state, vault, index) = TestPipeline.OpenIndexedVault(temp);
        var clock = new Semantic.ManualTime();
        using var passes = new SemaphoreSlim(0);
        using (index)
        using (var monitor = new VaultMonitor(vault, index, state) { RetryClock = clock })
        {
            var file = Path.Combine(root, "Locked.md");
            File.WriteAllText(file, "# Locked\n\nkeepme\n");
            await monitor.SyncAsync();
            File.WriteAllText(file, "# Locked\n\nchangedwhilelocked\n");
            using var held = new FileStream(file, FileMode.Open, FileAccess.ReadWrite, FileShare.None);
            await Change(monitor, new VaultChange(["Locked.md"], [], false));
            File.WriteAllText(Path.Combine(root, "Other.md"), "# Other\n\nfinalscan\n");
            monitor.RefreshRequested += _ => passes.Release();
            for (var i = 0; i < 5; i++)
            {
                Assert.Equal(1, clock.PendingTimers);
                clock.Advance(TimeSpan.FromSeconds(5));
                Assert.True(await passes.WaitAsync(TimeSpan.FromSeconds(5), TestContext.Current.CancellationToken));
            }

            Assert.True(await passes.WaitAsync(TimeSpan.FromSeconds(5), TestContext.Current.CancellationToken));
            Assert.Single(index.Search("finalscan"));
            Assert.Single(index.Search("keepme"));
            Assert.Equal(0, clock.PendingTimers);
        }
    }

    [Fact]
    public async Task RegisteredHomeNoteIsRefreshedAtItsExactPath()
    {
        using var temp = new TempDirectory();
        var home = Path.Combine(temp.Path, "Home");
        Directory.CreateDirectory(home);
        var state = Path.Combine(temp.Path, "State");
        var vault = new Vault(Path.Combine(temp.Path, "Vault"), Path.Combine(state, "external-notes.json"), home);
        vault.Prepare();
        var location = vault.ResolveNoteName("/Desktop/External");
        Directory.CreateDirectory(Path.GetDirectoryName(location.Url)!);
        File.WriteAllText(location.Url, "# External\n\noldoutside\n");
        vault.RegisterExternalNote(location);
        using var index = new SearchIndex(vault, Path.Combine(state, "index.sqlite"), TimeZoneInfo.Utc);
        using var monitor = new VaultMonitor(vault, index, state);
        await monitor.SyncAsync();
        File.WriteAllText(location.Url, "# External\n\nnewoutsidelonger\n");
        await Change(monitor, new VaultChange([location.Id], [], false));
        Assert.Empty(index.Search("oldoutside"));
        Assert.Equal(location.Id, Assert.Single(index.Search("newoutsidelonger")).NotePath);
    }

    [Fact]
    public async Task TargetedRefreshDoesNotRetryUnrelatedMissingOcr()
    {
        using var temp = new TempDirectory();
        var (root, state, vault, index) = TestPipeline.OpenIndexedVault(temp);
        using (index)
        using (var monitor = new VaultMonitor(vault, index, state))
        {
            var writer = new NoteWriter(vault, TimeZoneInfo.Utc);
            foreach (var name in new[] { "First", "Other" })
            {
                writer.Append(new Capture(Guid.NewGuid(), DateTimeOffset.UtcNow, CaptureContent.Image($"assets/{name}.png"), new()),
                    Path.Combine(root, name + ".md"), name);
            }
            await monitor.SyncAsync();
            var note = await Change(monitor, new VaultChange(["First.md"], [], false));
            Assert.Equal(["assets/First.png"], index.AssetsMissingText(note.RecheckingAssetPaths, note.CandidateAssetPaths));
            var image = await Change(monitor, new VaultChange([], ["assets/Other.png"], false));
            Assert.Equal(["assets/Other.png"], index.AssetsMissingText(image.RecheckingAssetPaths, image.CandidateAssetPaths));
            var full = await Change(monitor, new VaultChange([], [], true));
            Assert.Equal(["assets/First.png", "assets/Other.png"], index.AssetsMissingText(full.RecheckingAssetPaths, full.CandidateAssetPaths));
        }
    }

    [Fact]
    public async Task NoteEditsScopeAssetChecksAndRecheckNewLinks()
    {
        using var temp = new TempDirectory();
        var (root, state, vault, index) = TestPipeline.OpenIndexedVault(temp);
        using (index)
        using (var monitor = new VaultMonitor(vault, index, state))
        {
            var one = Path.Combine(root, "First.md");
            var two = Path.Combine(root, "Second.md");
            File.WriteAllBytes(Path.Combine(root, "assets", "a.png"), [1, 2, 3]);
            File.WriteAllBytes(Path.Combine(root, "assets", "b.png"), [4, 5, 6]);
            var writer = new NoteWriter(vault, TimeZoneInfo.Utc);
            File.WriteAllText(one, "# First\n\nno image\n");
            writer.Append(new Capture(Guid.NewGuid(), DateTimeOffset.UtcNow, CaptureContent.Image("assets/b.png"), new()), two, "Second");
            await monitor.SyncAsync();
            var b = File.ReadAllBytes(Path.Combine(root, "assets", "b.png"));
            Assert.True(index.SetImageText("assets/b.png", "otherimage", CaptureApp.Core.Index.SearchIndex.ImageFingerprint(b)));
            File.WriteAllBytes(Path.Combine(root, "assets", "b.png"), [4, 5, 6, 7]);
            writer.Append(new Capture(Guid.NewGuid(), DateTimeOffset.UtcNow, CaptureContent.Image("assets/a.png"), new()), one, "First");
            var request = await Change(monitor, new VaultChange(["First.md"], [], false));
            Assert.Contains("assets/a.png", request.RecheckingAssetPaths!);
            Assert.Contains("assets/a.png", request.CandidateAssetPaths!);
            Assert.DoesNotContain("assets/b.png", request.CandidateAssetPaths!);
            var scoped = index.AssetsMissingText(request.RecheckingAssetPaths, request.CandidateAssetPaths);
            Assert.Contains("assets/a.png", scoped);
            Assert.DoesNotContain("assets/b.png", scoped);
            Assert.Contains("assets/b.png", index.AssetsMissingText(request.RecheckingAssetPaths));
        }
    }
}
