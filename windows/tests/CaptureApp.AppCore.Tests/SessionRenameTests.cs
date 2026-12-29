using System.Text;
using System.Text.Json;
using CaptureApp.AppCore.Shell;
using CaptureApp.AppCore.Tests.Semantic;
using CaptureApp.Core;
using Xunit;

namespace CaptureApp.AppCore.Tests;

public sealed class SessionRenameTests
{
    [Fact]
    public async Task CoordinatorStartupFinishesPendingRenameEvenWhenNoCapturesNeedReplay()
    {
        using var temp = new TempDirectory();
        using var pipeline = TestPipeline.Open(temp);
        var original = pipeline.StartSession("Standup");
        pipeline.Pins.Set(original.NotePath, true);
        var backup = BlockPins(pipeline);
        var rename = pipeline.RenameSession(Candidate(original), "Daily sync");
        Assert.True(rename.IdentityUpdatePending);
        RepairPins(pipeline, backup);

        var coordinator = new CaptureCoordinator(pipeline, new HeadlessCaptureHost());
        Assert.Equal(0, await coordinator.StartAsync());

        Assert.Equal(rename.Session, coordinator.ActiveSession);
        Assert.True(pipeline.Pins.IsPinned(rename.Session.NotePath));
        Assert.False(pipeline.Pins.IsPinned(original.NotePath));
        Assert.False(File.Exists(IntentPath(pipeline.StateDirectory)));
    }

    [Fact]
    public async Task FailedStartupReadPreservesTheSessionAlreadySelectedByTheCoordinator()
    {
        using var temp = new TempDirectory();
        using var pipeline = TestPipeline.Open(temp);
        var host = new HeadlessCaptureHost(presentsUi: true);
        var coordinator = new CaptureCoordinator(pipeline, host);
        var original = pipeline.StartSession("Standup");
        pipeline.Pins.Set(original.NotePath, true);
        var backup = BlockPins(pipeline);
        var rename = await coordinator.RenameSessionAsync(Candidate(original), "Daily sync");
        Assert.True(rename.IdentityUpdatePending);
        Assert.Equal(rename.Session, coordinator.ActiveSession);

        Assert.Equal(0, await coordinator.StartAsync());
        Assert.Equal(rename.Session, coordinator.ActiveSession);
        Assert.True(File.Exists(IntentPath(pipeline.StateDirectory)));

        RepairPins(pipeline, backup);
        pipeline.EndSession();
        await coordinator.StageAsync(PendingCaptures.Selection("after end", new()));
        Assert.Null(coordinator.ActiveSession);
        Assert.Equal("Saved to Inbox", host.Toasts.Last().Title);
        Assert.Equal(NoteKind.Inbox, (await coordinator.CommitPending()!).Destination.Kind);
    }

    [Fact]
    public async Task FirstCaptureAfterStartupRecoveryRefreshesTheTraySession()
    {
        using var temp = new TempDirectory();
        using var pipeline = TestPipeline.Open(temp);
        var original = pipeline.StartSession("Standup");
        pipeline.Pins.Set(original.NotePath, true);
        var backup = BlockPins(pipeline);
        var rename = pipeline.RenameSession(Candidate(original), "Daily sync");
        Assert.True(rename.IdentityUpdatePending);
        var host = new SessionHost();
        var coordinator = new CaptureCoordinator(pipeline, host);
        await coordinator.StartAsync();
        Assert.Null(coordinator.ActiveSession);
        Assert.Equal(0, host.StatusChanges);

        RepairPins(pipeline, backup);
        await coordinator.StageAsync(PendingCaptures.Selection("after recovery", new()));
        Assert.Equal(rename.Session, coordinator.ActiveSession);
        Assert.Equal(1, host.StatusChanges);
        var saved = await coordinator.CommitPending()!;
        Assert.Equal(pipeline.Vault.ManagedUrl(rename.Session.NotePath), saved.Destination.Url);
        Assert.Equal(1, host.StatusChanges);
        Assert.False(File.Exists(IntentPath(pipeline.StateDirectory)));
    }

    [Fact]
    public async Task ACommitDuringToastPreparationCannotLeaveAStaleToast()
    {
        using var temp = new TempDirectory();
        using var pipeline = TestPipeline.Open(temp);
        var host = new SessionHost();
        var coordinator = new CaptureCoordinator(pipeline, host);
        Task<SavedCapture>? commit = null;
        host.OnBinding = () => commit = coordinator.CommitPending();

        await coordinator.StageAsync(PendingCaptures.Selection("dismiss before display", new()));
        Assert.NotNull(commit);
        await commit;
        Assert.False(host.StagedToastVisible);
        Assert.Null(coordinator.PendingWithToast);
    }

    [Fact]
    public async Task RenameBetweenDestinationLookupAndDisplaySuppressesTheOldTitle()
    {
        using var temp = new TempDirectory();
        using var pipeline = TestPipeline.Open(temp);
        var original = pipeline.StartSession("Standup");
        var host = new SessionHost();
        var coordinator = new CaptureCoordinator(pipeline, host);
        await coordinator.StartAsync();
        var token = TestContext.Current.CancellationToken;
        var earlier = pipeline.PrepareText("earlier", new());
        var ready = new TaskCompletionSource<CaptureJob>(TaskCreationOptions.RunContinuationsAsynchronously);
        var commit = pipeline.CommitQueue.Commit(earlier.Prepared.Capture.Id, ready.Task, job => pipeline.Commit(job));
        // The rename has settled pending captures and is waiting for the earlier commit.
        var rename = coordinator.RenameSessionAsync(Candidate(original), "Daily sync");
        using var published = new ManualResetEventSlim();
        using var dismiss = new ManualResetEventSlim();
        host.OnStatusChanged = () =>
        {
            published.Set();
            if (!dismiss.Wait(TimeSpan.FromSeconds(15), token)) throw new TimeoutException("Rename did not resume.");
        };
        host.OnBinding = () =>
        {
            ready.TrySetResult(earlier);
            Assert.True(published.Wait(TimeSpan.FromSeconds(5), token));
        };

        var capture = PendingCaptures.Selection("during rename", new());
        try
        {
            await coordinator.StageAsync(capture);
            Assert.Equal("Daily sync", coordinator.ActiveSession?.Name);
            Assert.Equal("Captured", host.StagedTitle);
        }
        finally
        {
            ready.TrySetResult(earlier);
            dismiss.Set();
            await commit;
            await rename;
            await coordinator.SettleCapturesAsync();
        }

        Assert.Equal("Sessions/Daily sync.md", pipeline.NotePathFor(capture.Id));
    }

    private sealed class SessionHost : ICaptureHost
    {
        public bool PresentsUi => true;
        public string? StagedTitle { get; private set; }
        public bool StagedToastVisible => StagedTitle is not null;
        public string SessionBinding => "session";
        public int StatusChanges { get; private set; }
        public Action? OnBinding { get; set; }
        public Action? OnStatusChanged { get; set; }
        public string BindingFor(CaptureTrigger trigger) { OnBinding?.Invoke(); return trigger.ToString(); }
        public void StatusChanged() { StatusChanges++; OnStatusChanged?.Invoke(); }
        public void ShowToast(AppToast toast) => StagedTitle = null;
        public void ShowStagedToast(AppToast toast) => StagedTitle = toast.Title;
        public void DismissStagedToast() => StagedTitle = null;
    }

    [Fact]
    public async Task BlockedRenameDuringStagingDoesNotAnnounceTheWrongDestination()
    {
        using var temp = new TempDirectory();
        using var pipeline = TestPipeline.Open(temp);
        var original = pipeline.StartSession("Standup");
        pipeline.Pins.Set(original.NotePath, true);
        var host = new HeadlessCaptureHost(presentsUi: true);
        var coordinator = new CaptureCoordinator(pipeline, host);
        var (stage, resume) = await PauseStagingAsync(coordinator);
        var backup = BlockPins(pipeline);
        var rename = pipeline.RenameSession(Candidate(original), "Daily sync");
        Assert.True(rename.IdentityUpdatePending);

        resume();
        await stage;
        var toast = Assert.Single(host.Toasts);
        Assert.NotNull(coordinator.PendingWithToast);
        Assert.NotNull(toast.Action);
        RepairPins(pipeline, backup);
        var saved = await coordinator.CommitPending()!;
        Assert.Equal(rename.Session.NotePath, pipeline.NotePathFor(saved.CaptureId));
        Assert.Equal("Captured", toast.Title);
        Assert.Equal(rename.Session, coordinator.ActiveSession);
    }

    [Fact]
    public async Task StagedToastFollowsTheRedirectedCaptureEvenAfterAnotherSessionStarts()
    {
        using var temp = new TempDirectory();
        using var pipeline = TestPipeline.Open(temp);
        var original = pipeline.StartSession("Standup");
        var host = new HeadlessCaptureHost(presentsUi: true);
        var coordinator = new CaptureCoordinator(pipeline, host);
        var (stage, resume) = await PauseStagingAsync(coordinator);
        var renamed = pipeline.RenameSession(Candidate(original), "Daily sync");
        var other = pipeline.StartSession("Other");

        resume();
        await stage;
        var saved = await coordinator.CommitPending()!;
        Assert.Equal(renamed.Session.NotePath, pipeline.NotePathFor(saved.CaptureId));
        Assert.Equal("Added to Daily sync", Assert.Single(host.Toasts).Title);
        Assert.Equal(other, coordinator.ActiveSession);
    }

    [Fact]
    public async Task StagingReleasesTheDispatcherWhileBusyAndSkipsAnAlreadyCommittedToast()
    {
        using var temp = new TempDirectory();
        using var pipeline = TestPipeline.Open(temp);
        var host = new HeadlessCaptureHost(presentsUi: true);
        var coordinator = new CaptureCoordinator(pipeline, host);
        var (stage, resume) = await PauseStagingAsync(coordinator);
        var note = pipeline.PrepareNote("Hold the capture gate", new());
        var entered = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        using var release = new ManualResetEventSlim();
        var token = TestContext.Current.CancellationToken;
        var writer = Task.Run(() => pipeline.Commit(note, onNoteSaved: (_, _) =>
        {
            entered.TrySetResult();
            if (!release.Wait(TimeSpan.FromSeconds(15), token)) throw new TimeoutException("Capture gate was not released.");
        }), token);
        Task<SavedCapture>? commit;
        try
        {
            await entered.Task.WaitAsync(TimeSpan.FromSeconds(5), token);
            await Task.Run(resume, token).WaitAsync(TimeSpan.FromSeconds(5), token);
            commit = coordinator.CommitPending();
        }
        finally
        {
            release.Set();
            await writer;
            await stage;
        }

        Assert.NotNull(commit);
        await commit;
        Assert.Empty(host.Toasts);
        Assert.Null(coordinator.PendingWithToast);
    }

    private sealed class StagingDispatcher : SynchronizationContext
    {
        public TaskCompletionSource<Action> Posted { get; } = new(TaskCreationOptions.RunContinuationsAsynchronously);
        public override void Post(SendOrPostCallback callback, object? state) => Posted.SetResult(() => callback(state));
    }

    private static async Task<(Task Stage, Action Resume)> PauseStagingAsync(CaptureCoordinator coordinator)
    {
        var pipeline = coordinator.Pipeline;
        var dispatcher = new StagingDispatcher();
        Task? stage = null;
        // Start staging under the capture gate so persistence must yield to the dispatcher.
        var note = pipeline.PrepareNote("Staging fixture", new(), outsideSession: true);
        pipeline.Commit(note, onNoteSaved: (_, _) =>
        {
            var previous = SynchronizationContext.Current;
            SynchronizationContext.SetSynchronizationContext(dispatcher);
            try { stage = coordinator.StageAsync(PendingCaptures.Selection("staged selection", new())); }
            finally { SynchronizationContext.SetSynchronizationContext(previous); }
        });
        var resume = await dispatcher.Posted.Task.WaitAsync(TimeSpan.FromSeconds(5), TestContext.Current.CancellationToken);
        Assert.NotNull(stage);
        Assert.Single(pipeline.JournalRecordPaths());
        return (stage, resume);
    }

    [Fact]
    public async Task BlockedRenameAfterCommitStillAnnouncesTheSaveWithoutASessionName()
    {
        using var temp = new TempDirectory();
        using var pipeline = TestPipeline.Open(temp);
        var host = new HeadlessCaptureHost();
        var coordinator = new CaptureCoordinator(pipeline, host);
        var original = pipeline.StartSession("Standup");
        pipeline.Pins.Set(original.NotePath, true);
        coordinator.CaptureCommitted += _ =>
        {
            BlockPins(pipeline);
            pipeline.RenameSession(Candidate(original), "Daily sync");
        };

        await coordinator.StageAsync(PendingCaptures.Selection("outside capture", new()) with { OutsideSession = true });
        var saved = await coordinator.CommitPending(announce: true)!;
        await Wait.Until(() => RetryHold.Toasts(host).Length > 0, "the outside capture announcement");

        Assert.True(File.Exists(IntentPath(pipeline.StateDirectory)));
        Assert.Contains("outside capture", File.ReadAllText(saved.Destination.Url), StringComparison.Ordinal);
        var toast = Assert.Single(RetryHold.Toasts(host));
        Assert.Equal(AppToastStyle.Success, toast.Style);
        Assert.Equal("Added to Inbox", toast.Title);
    }

    [Fact]
    public async Task SuccessfulRenameFeedbackDoesNotRepeatAFailedIndexCacheUpdate()
    {
        using var temp = new TempDirectory();
        using var pipeline = TestPipeline.Open(temp);
        var session = pipeline.StartSession("Standup");
        var coordinator = new CaptureCoordinator(pipeline, new HeadlessCaptureHost());
        pipeline.Index.Dispose(); // The pipeline treats search-cache failure as repairable.

        var outcome = await coordinator.RenameSessionAsync(Candidate(session), "Daily sync");

        Assert.False(outcome.IdentityUpdatePending);
        Assert.Equal(outcome.Session, coordinator.ActiveSession);
        Assert.True(File.Exists(pipeline.Vault.ManagedUrl(outcome.Session.NotePath)));
        Assert.False(File.Exists(IntentPath(pipeline.StateDirectory)));
    }

    [Fact]
    public void FailedMoveImmediatelyClearsIntentBeforeLaterSourceEdits()
    {
        using var temp = new TempDirectory();
        using var pipeline = TestPipeline.Open(temp);
        var session = pipeline.StartSession("Standup");
        var oldUrl = pipeline.Vault.ManagedUrl(session.NotePath);
        Assert.Throws<SessionStoreException>(() => pipeline.RenameSession(Candidate(session), "Daily sync", afterIntent: plan =>
        {
            File.WriteAllText(pipeline.Vault.ManagedUrl(plan.Target.NotePath), "# Occupied\nkeep\n");
        }));
        Assert.False(File.Exists(IntentPath(pipeline.StateDirectory)));
        File.AppendAllText(oldUrl, "user edit\n");
        Assert.Contains("user edit", File.ReadAllText(oldUrl), StringComparison.Ordinal);
        pipeline.Commit(pipeline.PrepareText("next capture", new CaptureSource()));
        Assert.Contains("next capture", File.ReadAllText(oldUrl), StringComparison.Ordinal);
    }

    [Fact]
    public void StartupRemovesOnlyTheRecordedStagingOrphan()
    {
        using var temp = new TempDirectory();
        string stagedPath;
        using (var pipeline = TestPipeline.Open(temp))
        {
            var session = pipeline.StartSession("Standup");
            SessionRenamePlan? recorded = null;
            var heldPath = Path.Combine(pipeline.StateDirectory, "held-staging.md");
            Assert.Throws<InvalidOperationException>(() => CrashService(pipeline).RenameSession(Candidate(session), "Daily sync", plan =>
            {
                recorded = plan;
                File.WriteAllBytes(IntentPath(pipeline.StateDirectory),
                    JsonSerializer.SerializeToUtf8Bytes(new { Plan = plan, CaptureIds = Array.Empty<Guid>() }));
                File.Move(pipeline.Vault.ManagedUrl(plan.Installation!.TemporaryPath), heldPath);
                throw new InvalidOperationException("simulated crash with a retained staging inode");
            }));
            Assert.NotNull(recorded);
            stagedPath = pipeline.Vault.ManagedUrl(recorded.Installation!.TemporaryPath);
            File.Move(heldPath, stagedPath); // Same inode, restored to the exact crash checkpoint name.
        }
        using var reopened = TestPipeline.Open(temp);
        Assert.False(File.Exists(stagedPath));
        Assert.False(File.Exists(IntentPath(reopened.StateDirectory)));
        Assert.True(File.Exists(reopened.Vault.ManagedUrl("Sessions/Standup.md")));
    }

    [Fact]
    public void StartupRecoversContentDriftOrAbandonsAnUncommittedRename()
    {
        var cases = new (bool replacementFinished, bool sourceUnmoved)[]
        {
            (false, false),
            (true, false),
            (false, true),
        };
        Assert.All(cases, caseData =>
        {
            var (replacementFinished, sourceUnmoved) = caseData;
            using var temp = new TempDirectory();
            string path;
            using (var pipeline = TestPipeline.Open(temp))
            {
                var session = pipeline.StartSession("Standup");
                SessionRenamePlan? plan = null;
                void SaveIntent(SessionRenamePlan value)
                {
                    plan = value;
                    File.WriteAllBytes(IntentPath(pipeline.StateDirectory),
                        JsonSerializer.SerializeToUtf8Bytes(new { Plan = value, CaptureIds = Array.Empty<Guid>() }));
                    if (!replacementFinished) throw new InvalidOperationException("interrupted before move");
                }
                if (replacementFinished) CrashService(pipeline).RenameSession(Candidate(session), "Daily sync", SaveIntent);
                else Assert.Throws<InvalidOperationException>(() => CrashService(pipeline).RenameSession(Candidate(session), "Daily sync", SaveIntent));
                Assert.NotNull(plan);
                path = sourceUnmoved ? session.NotePath : plan.Target.NotePath;
                if (!sourceUnmoved && !replacementFinished)
                    File.Move(pipeline.Vault.ManagedUrl(session.NotePath), pipeline.Vault.ManagedUrl(path));
                File.AppendAllText(pipeline.Vault.ManagedUrl(path), "external edit after interruption\n");
            }
            using var reopened = TestPipeline.Open(temp);
            Assert.False(File.Exists(IntentPath(reopened.StateDirectory)));
            Assert.Contains("external edit after interruption", File.ReadAllText(reopened.Vault.ManagedUrl(path)), StringComparison.Ordinal);
            Assert.Equal(path, reopened.CurrentSession()?.NotePath);
            reopened.Commit(reopened.PrepareText("works after recovery", new CaptureSource()));
            Assert.Contains("works after recovery", File.ReadAllText(reopened.Vault.ManagedUrl(path)), StringComparison.Ordinal);
        });
    }

    [Fact]
    public void UnrelatedTargetDoesNotBlockStartupOrChangeItsBytes()
    {
        using var temp = new TempDirectory();
        using (var pipeline = TestPipeline.Open(temp))
        {
            var session = pipeline.StartSession("Standup");
            CrashService(pipeline).RenameSession(Candidate(session), "Daily sync", plan =>
                File.WriteAllBytes(IntentPath(pipeline.StateDirectory),
                    JsonSerializer.SerializeToUtf8Bytes(new { Plan = plan, CaptureIds = Array.Empty<Guid>() })));
            var target = pipeline.Vault.ManagedUrl("Sessions/Daily sync.md");
            File.Move(target, target + ".backup");
            File.WriteAllText(target, "# Unrelated\nkeep these bytes\n");
        }
        using var reopened = TestPipeline.Open(temp);
        Assert.Equal("# Unrelated\nkeep these bytes\n", File.ReadAllText(reopened.Vault.ManagedUrl("Sessions/Daily sync.md")));
        Assert.False(File.Exists(IntentPath(reopened.StateDirectory)));
    }

    [Fact]
    public void FailedRollbackReturnsPendingOutcomeAndRecoveryKeepsTheOccupiedOldName()
    {
        using var temp = new TempDirectory();
        using var pipeline = TestPipeline.Open(temp);
        var session = pipeline.StartSession("Standup");
        var oldUrl = pipeline.Vault.ManagedUrl(session.NotePath);
        var job = pipeline.PrepareText("pending capture", new CaptureSource());
        pipeline.Stage(job);
        var outcome = pipeline.RenameSession(Candidate(session), "Daily sync", beforeReplace: () =>
        {
            File.WriteAllText(oldUrl, "# Other\noccupied old name\n");
            throw new IOException("injected replacement failure");
        });
        Assert.True(outcome.IdentityUpdatePending);
        var saved = pipeline.Commit(job);
        Assert.Equal(pipeline.Vault.ManagedUrl(outcome.Session.NotePath), saved.Destination.Url);
        Assert.Equal("# Other\noccupied old name\n", File.ReadAllText(oldUrl));
        Assert.StartsWith("# Daily sync\n", File.ReadAllText(saved.Destination.Url), StringComparison.Ordinal);
    }

    [Fact]
    public void CorruptRenameIntentIsQuarantinedAndDoesNotBlockStartupOrCaptures()
    {
        var cases = new string[]
        {
            "{\"Plan\":{\"OldP",
            "{\"Plan\":null,\"CaptureIds\":[]}",
            "{\"Unknown\":true}",
            "{\"Plan\":{\"OldPath\":\"a.md\",\"Target\":{\"Name\":\"A\",\"NotePath\":\"b.md\",\"StartedAt\":\"2026-01-01T00:00:00Z\"},\"Source\":{\"Device\":1,\"Inode\":2},\"Hashes\":{\"Original\":\"x\",\"Rewritten\":\"y\"},\"Installation\":{}},\"CaptureIds\":[]}",
        };
        Assert.All(cases, content =>
        {
            using var temp = new TempDirectory();
            var state = Path.Combine(temp.Path, "state");
            Directory.CreateDirectory(state);
            File.WriteAllText(IntentPath(state), content);

            using var pipeline = TestPipeline.Open(temp);
            Assert.False(File.Exists(IntentPath(state)));
            var corrupt = Path.Combine(pipeline.StateDirectory, "unsaved", "corrupt");
            Assert.Equal(content, File.ReadAllText(Path.Combine(corrupt, IntentFileName)));

            File.WriteAllText(IntentPath(state), content);
            var saved = pipeline.Commit(pipeline.PrepareText("after corruption", new CaptureSource()));
            Assert.Contains("after corruption", File.ReadAllText(saved.Destination.Url), StringComparison.Ordinal);
            Assert.Equal(2, Directory.GetFiles(corrupt, "session-rename*.json").Length);
        });
    }

    // Crash fixtures use their own collaborators to stop at a lower-level rename checkpoint.
    private static CaptureService CrashService(CapturePipeline pipeline) => new(pipeline.Vault,
        new SessionStore(pipeline.StateDirectory, pipeline.Vault), new NoteWriter(pipeline.Vault, pipeline.TimeZone));

    private const string IntentFileName = "session-rename.json";

    private static string IntentPath(string stateDirectory) => Path.Combine(stateDirectory, IntentFileName);

    private static SessionCandidate Candidate(Session session) => new(session.Name, session.NotePath, DateTimeOffset.UtcNow);

    [Fact]
    public async Task RenameMigratesPinsJournalPreparedCapturesAndIndexWithoutMovingImages()
    {
        using var temp = new TempDirectory();
        using var pipeline = TestPipeline.Open(temp);
        var original = pipeline.StartSession("archive/Standup");
        var oldUrl = pipeline.Vault.ManagedUrl(original.NotePath);
        File.AppendAllText(oldUrl, "![screen](../../assets/screen.png)\n\nrenamebodyneedle\n", new UTF8Encoding(false));
        var image = Path.Combine(pipeline.Vault.Root, "assets", "screen.png");
        Directory.CreateDirectory(Path.GetDirectoryName(image)!);
        File.WriteAllBytes(image, [1, 2, 3]);
        var durable = pipeline.PrepareText("durable capture", new CaptureSource());
        pipeline.Stage(durable);
        var prepared = pipeline.PrepareText("in-memory capture", new CaptureSource());
        pipeline.Pins.Set(original.NotePath, true);
        pipeline.Index.Sync();
        var coordinator = new CaptureCoordinator(pipeline, new HeadlessCaptureHost());

        var outcome = await coordinator.RenameSessionAsync(Candidate(original), "Daily sync");
        Assert.False(outcome.IdentityUpdatePending);
        var renamed = outcome.Session;

        Assert.Equal("Sessions/archive/Daily sync.md", renamed.NotePath);
        Assert.Equal(renamed, coordinator.ActiveSession);
        Assert.Equal(renamed.NotePath, pipeline.CurrentSession()?.NotePath);
        Assert.False(File.Exists(oldUrl));
        Assert.False(pipeline.Pins.IsPinned(original.NotePath));
        Assert.True(pipeline.Pins.IsPinned(renamed.NotePath));
        var newUrl = pipeline.Vault.ManagedUrl(renamed.NotePath);
        var record = pipeline.ReadJournalRecord(Assert.Single(pipeline.JournalRecordPaths()));
        Assert.Equal(newUrl, record.Prepared.Destination.Url);
        Assert.Equal("Daily sync", record.Prepared.Destination.Title);
        Assert.Equal(newUrl, pipeline.Commit(prepared).Destination.Url);
        Assert.Equal(newUrl, pipeline.Commit(durable).Destination.Url);
        var contents = File.ReadAllText(newUrl);
        Assert.StartsWith("# Daily sync\n", contents, StringComparison.Ordinal);
        Assert.Contains("![screen](../../assets/screen.png)", contents, StringComparison.Ordinal);
        Assert.Equal(image, Path.GetFullPath(Path.Combine(Path.GetDirectoryName(newUrl)!, "../../assets/screen.png")));
        Assert.Equal(new byte[] { 1, 2, 3 }, File.ReadAllBytes(image));
        Assert.DoesNotContain(pipeline.Index.TitleSuggestions("", 100), s => s.Path == original.NotePath);
        Assert.Contains(pipeline.Index.Search("renamebodyneedle"), hit => hit.NotePath == renamed.NotePath);

        // Capture-ID redirects apply only to work prepared before rename. A new independent note
        // can reuse the vacated name without being routed into the renamed session.
        pipeline.EndSession();
        var reused = pipeline.StartSession("archive/Standup");
        var independent = pipeline.PrepareText("independent capture", new CaptureSource());
        Assert.Equal(pipeline.Vault.ManagedUrl(reused.NotePath), pipeline.Commit(independent).Destination.Url);
        Assert.DoesNotContain("independent capture", File.ReadAllText(newUrl), StringComparison.Ordinal);
    }

    [Fact]
    public void CollisionPreservesOriginalSessionPinsAndJournal()
    {
        using var temp = new TempDirectory();
        using var pipeline = TestPipeline.Open(temp);
        var original = pipeline.StartSession("archive/Standup");
        var existing = pipeline.StartSession("archive/Daily sync");
        pipeline.ResumeSession(Candidate(original));
        var job = pipeline.PrepareText("keep this capture", new CaptureSource());
        pipeline.Stage(job);
        pipeline.Pins.Set(original.NotePath, true);
        var before = File.ReadAllBytes(pipeline.Vault.ManagedUrl(original.NotePath));

        Assert.ThrowsAny<IOException>(() => pipeline.RenameSession(Candidate(original), "daily SYNC"));

        Assert.Equal(before, File.ReadAllBytes(pipeline.Vault.ManagedUrl(original.NotePath)));
        Assert.True(File.Exists(pipeline.Vault.ManagedUrl(existing.NotePath)));
        Assert.Equal(original.NotePath, pipeline.CurrentSession()?.NotePath);
        Assert.True(pipeline.Pins.IsPinned(original.NotePath));
        Assert.Equal(job.Prepared.Destination, pipeline.ReadJournalRecord(Assert.Single(pipeline.JournalRecordPaths())).Prepared.Destination);
    }

    [Fact]
    public async Task StartupFinishesInterruptedRenameAndReplaysCaptureExactlyOnce()
    {
        var cases = new bool[]
        {
            false,
            true,
        };
        await Assert.AllAsync(cases, async rewriteAlreadyCompleted =>
        {
            using var temp = new TempDirectory();
            string oldPath, newPath;
            using (var pipeline = TestPipeline.Open(temp))
            {
                var original = pipeline.StartSession("archive/Standup");
                oldPath = original.NotePath;
                var job = pipeline.PrepareText("recoveredrenameneedle", new CaptureSource());
                pipeline.Stage(job);
                pipeline.Pins.Set(oldPath, true);
                SessionRenamePlan? plan = null;
                void BeforeRename(SessionRenamePlan value)
                {
                    plan = value;
                    File.WriteAllBytes(IntentPath(pipeline.StateDirectory),
                        JsonSerializer.SerializeToUtf8Bytes(new { Plan = value, CaptureIds = new[] { job.Prepared.Capture.Id } }));
                    if (!rewriteAlreadyCompleted) throw new InvalidOperationException("simulated interruption");
                }
                if (rewriteAlreadyCompleted) CrashService(pipeline).RenameSession(Candidate(original), "Daily sync", BeforeRename);
                else Assert.Throws<InvalidOperationException>(() => CrashService(pipeline).RenameSession(Candidate(original), "Daily sync", BeforeRename));
                Assert.NotNull(plan);
                newPath = plan.Target.NotePath;
                if (!rewriteAlreadyCompleted)
                    File.Move(pipeline.Vault.ManagedUrl(oldPath), pipeline.Vault.ManagedUrl(newPath));
            }

            using var reopened = TestPipeline.Open(temp);
            // CurrentSession and replay both retry recovery. Check what Open did first.
            Assert.False(File.Exists(IntentPath(reopened.StateDirectory)));
            Assert.False(reopened.Pins.IsPinned(oldPath));
            Assert.True(reopened.Pins.IsPinned(newPath));
            Assert.StartsWith("# Daily sync\n", File.ReadAllText(reopened.Vault.ManagedUrl(newPath)), StringComparison.Ordinal);
            Assert.Equal(reopened.Vault.ManagedUrl(newPath), reopened.ReadJournalRecord(Assert.Single(reopened.JournalRecordPaths())).Prepared.Destination.Url);
            Assert.Equal(newPath, reopened.CurrentSession()?.NotePath);
            Assert.Equal(1, await reopened.ReplayUnsavedAsync(TestContext.Current.CancellationToken));
            Assert.Equal(0, await reopened.ReplayUnsavedAsync(TestContext.Current.CancellationToken));
            Assert.False(File.Exists(reopened.Vault.ManagedUrl(oldPath)));
            Assert.Contains(reopened.Index.Search("recoveredrenameneedle"), hit => hit.NotePath == newPath);
            Assert.False(File.Exists(IntentPath(reopened.StateDirectory)));
        });
    }

    [Fact]
    public void PendingRenameBlocksStaleWritesUntilSessionStateOrPinsAreRepaired()
    {
        Assert.All(new[] { "session state", "pins" }, blocked =>
        {
            using var temp = new TempDirectory();
            using var pipeline = TestPipeline.Open(temp);
            var original = pipeline.StartSession("Standup");
            var job = pipeline.PrepareText("retainthroughfailure", new CaptureSource());
            pipeline.Stage(job);
            pipeline.Pins.Set(original.NotePath, true);
            var stateFile = Path.Combine(pipeline.StateDirectory, "session.json");
            string? pinBackup = null;
            if (blocked == "pins")
                pinBackup = BlockPins(pipeline);
            else
            {
                File.Delete(stateFile);
                Directory.CreateDirectory(stateFile);
            }

            var rename = pipeline.RenameSession(Candidate(original), "Daily sync");
            Assert.True(rename.IdentityUpdatePending);
            const string newPath = "Sessions/Daily sync.md";
            var intent = IntentPath(pipeline.StateDirectory);
            var oldFile = pipeline.Vault.ManagedUrl(original.NotePath);
            Assert.True(File.Exists(intent));
            Assert.False(File.Exists(oldFile));
            Assert.True(File.Exists(pipeline.Vault.ManagedUrl(newPath)));
            Assert.Equal(newPath, rename.Session.NotePath);
            if (blocked == "pins")
            {
                Assert.Throws<UnauthorizedAccessException>(() => pipeline.Commit(job));
                Assert.Throws<UnauthorizedAccessException>(() => pipeline.CurrentSession());
            }
            else
            {
                Assert.Throws<VaultFileException>(() => pipeline.Commit(job));
                Assert.Throws<VaultFileException>(() => pipeline.CurrentSession());
            }
            Assert.False(File.Exists(oldFile));
            Assert.Single(pipeline.JournalRecordPaths());

            if (pinBackup is not null) RepairPins(pipeline, pinBackup);
            else Directory.Delete(stateFile);

            var saved = pipeline.Commit(job);
            Assert.Equal(rename.Session, pipeline.CurrentSession());
            Assert.Equal(pipeline.Vault.ManagedUrl(newPath), saved.Destination.Url);
            Assert.False(File.Exists(oldFile));
            Assert.False(pipeline.Pins.IsPinned(original.NotePath));
            Assert.True(pipeline.Pins.IsPinned(newPath));
            Assert.False(File.Exists(intent));
            Assert.Empty(pipeline.JournalRecordPaths());
            Assert.Single(pipeline.Index.Search("retainthroughfailure"));
        });
    }

    [Fact]
    public async Task SessionTransitionsWaitForPendingRenameRecovery()
    {
        var cases = from transition in new[] { "start", "folder", "resume", "end" }
                    from failFirst in new[] { false, true }
                    select (transition, failFirst);
        await Assert.AllAsync(cases, async testCase =>
        {
            var (transition, failFirst) = testCase;
            using var temp = new TempDirectory();
            using var pipeline = TestPipeline.Open(temp);
            var coordinator = new CaptureCoordinator(pipeline, new HeadlessCaptureHost());
            var other = pipeline.StartSession("Other");
            var original = await coordinator.StartSessionAsync("Standup");
            var preparedBeforeRename = pipeline.PrepareText("prepared before rename", new CaptureSource());
            pipeline.Pins.Set(original.NotePath, true);
            var pinBackup = BlockPins(pipeline);
            var pending = await coordinator.RenameSessionAsync(Candidate(original), "Daily sync");
            Assert.True(pending.IdentityUpdatePending);
            Assert.Equal(pending.Session, coordinator.ActiveSession);
            if (failFirst)
            {
                await Assert.ThrowsAsync<UnauthorizedAccessException>(() => Transition(coordinator, transition, Candidate(other)));
                Assert.Throws<UnauthorizedAccessException>(() => pipeline.CurrentSession());
                AssertSessionPath(pending.Session, new SessionStore(pipeline.StateDirectory, pipeline.Vault).Current());
                Assert.Equal(pending.Session, coordinator.ActiveSession);
                Assert.True(File.Exists(IntentPath(pipeline.StateDirectory)));
                Assert.False(File.Exists(pipeline.Vault.ManagedUrl("Sessions/Requested.md")));
                Assert.False(File.Exists(pipeline.Vault.ManagedUrl("Sessions/Work/Requested.md")));
            }

            RepairPins(pipeline, pinBackup);
            var expected = await Transition(coordinator, transition, Candidate(other));

            Assert.False(File.Exists(IntentPath(pipeline.StateDirectory)));
            Assert.False(pipeline.Pins.IsPinned(original.NotePath));
            Assert.True(pipeline.Pins.IsPinned("Sessions/Daily sync.md"));
            Assert.Equal(expected, pipeline.CurrentSession());
            AssertSessionPath(expected, new SessionStore(pipeline.StateDirectory, pipeline.Vault).Current());
            Assert.Equal(expected, coordinator.ActiveSession);
            Assert.Equal(pipeline.Vault.ManagedUrl("Sessions/Daily sync.md"), pipeline.Commit(preparedBeforeRename).Destination.Url);
            var saved = pipeline.Commit(pipeline.PrepareText("after transition", new CaptureSource()));
            Assert.Equal(expected is null ? pipeline.Vault.InboxUrl : pipeline.Vault.ManagedUrl(expected.NotePath), saved.Destination.Url);
            AssertSessionPath(expected, new SessionStore(pipeline.StateDirectory, pipeline.Vault).Current());
        });
    }

    private static async Task<Session?> Transition(CaptureCoordinator coordinator, string transition, SessionCandidate other)
    {
        return transition switch
        {
            "start" => await coordinator.StartSessionAsync("Requested"),
            "folder" => await coordinator.StartFolderSessionAsync("Work", "Requested"),
            "resume" => await coordinator.ResumeSessionAsync(other),
            "end" => await EndAndReturnNull(coordinator),
            _ => throw new ArgumentOutOfRangeException(nameof(transition), transition, null)
        };
    }

    private static async Task<Session?> EndAndReturnNull(CaptureCoordinator coordinator)
    {
        var current = coordinator.ActiveSession ?? throw new InvalidOperationException("Expected active session.");
        await coordinator.EndSessionAsync(current);
        return null;
    }

    private static string BlockPins(CapturePipeline pipeline)
    {
        var pinBackup = Path.Combine(pipeline.StateDirectory, "pinned-backup.json");
        File.Move(pipeline.Pins.Url, pinBackup);
        Directory.CreateDirectory(pipeline.Pins.Url);
        return pinBackup;
    }

    private static void AssertSessionPath(Session? expected, Session? actual)
    {
        Assert.Equal(expected?.Name, actual?.Name);
        Assert.Equal(expected?.NotePath, actual?.NotePath);
    }

    private static void RepairPins(CapturePipeline pipeline, string pinBackup)
    {
        Directory.Delete(pipeline.Pins.Url);
        File.Move(pinBackup, pipeline.Pins.Url);
    }

    [Fact]
    public void UnrelatedCorruptJournalDoesNotBlockRenameAndCompletedRedirectsArePrunedOnStartup()
    {
        using var temp = new TempDirectory();
        using (var pipeline = TestPipeline.Open(temp))
        {
            var original = pipeline.StartSession("Standup");
            var job = pipeline.PrepareText("capture", new CaptureSource());
            pipeline.Stage(job);
            File.WriteAllText(Path.Combine(pipeline.StateDirectory, "unsaved", Guid.NewGuid().ToString("D") + ".json"), "invalid json");
            pipeline.RenameSession(Candidate(original), "Daily sync");
            pipeline.Commit(job);
            Assert.NotEmpty(JsonSerializer.Deserialize<Dictionary<Guid, Destination>>(
                File.ReadAllBytes(Path.Combine(pipeline.StateDirectory, "capture-destinations.json")),
                new JsonSerializerOptions { PropertyNamingPolicy = JsonNamingPolicy.CamelCase })!);
        }
        using var reopened = TestPipeline.Open(temp);
        Assert.Empty(JsonSerializer.Deserialize<Dictionary<Guid, Destination>>(
            File.ReadAllBytes(Path.Combine(reopened.StateDirectory, "capture-destinations.json")),
            new JsonSerializerOptions { PropertyNamingPolicy = JsonNamingPolicy.CamelCase })!);
    }
}
