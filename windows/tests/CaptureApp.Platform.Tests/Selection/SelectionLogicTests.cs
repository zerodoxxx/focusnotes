using CaptureApp.Platform.Context;
using CaptureApp.Platform.Selection;
using Xunit;

namespace CaptureApp.Platform.Tests.Selection;

[CollectionDefinition("Selection", DisableParallelization = true)]
public sealed class SelectionCollection;

[Collection("Selection")]
public sealed class SelectionLogicTests
{
    private static readonly FrontmostContext Target = new(123, 42, "Target");

    [Fact]
    public async Task UiAutomationAndDisabledFallbackNeverTouchClipboard()
    {
        var examples = new[] { (Selected: true, Text: "selected"), (Selected: false, Text: (string?)null) };
        await Assert.AllAsync(examples, async example =>
        {
            var fake = new FakeServices { Text = example.Text, ModifiersHeld = example.Selected };
            var result = await new SelectionReader(fake).ReadAsync(context: Target, cancellationToken: TestContext.Current.CancellationToken);
            if (example.Selected)
            {
                Assert.Equal(SelectionMethod.UiAutomation, result.Capture?.Method);
                Assert.Equal("selected", result.Capture?.Text);
            }
            else
            {
                Assert.Equal(SelectionFailure.FallbackOff, result.Failure);
                Assert.Equal("No text selected", result.Message);
                Assert.Equal("This app doesn't share its selection; turn on the clipboard fallback in Settings", result.Hint);
            }
            Assert.Equal(0, fake.Snapshots);
            Assert.Equal(0, fake.Injections);
        });
    }

    [Fact]
    public async Task InvalidAndOwnTargetsAreRejected()
    {
        (int window, uint pid, SelectionFailure failure)[] examples =
        [
            (0, 42, SelectionFailure.NoSelection),
            (123, 0, SelectionFailure.NoSelection),
            (123, 7, SelectionFailure.OwnApp),
        ];
        await Assert.AllAsync(examples, async example =>
        {
            var (window, pid, failure) = example;
            var fake = new FakeServices();
            Assert.Equal(failure, (await new SelectionReader(fake).ReadAsync(true, new(window, pid), TestContext.Current.CancellationToken)).Failure);
            Assert.Equal(0, fake.Injections);
        });
    }

    [Fact]
    public async Task GateIsProcessWideAcrossReaderInstancesAndReleasedAfterCancellation()
    {
        var entered = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var release = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var fake = new FakeServices { Hook = async point => { if (point == SelectionCheckpoint.AfterUia) { entered.SetResult(); await release.Task; } } };
        using var token = CancellationTokenSource.CreateLinkedTokenSource(TestContext.Current.CancellationToken);
        var first = new SelectionReader(fake).ReadAsync(true, Target, token.Token);
        await entered.Task;
        Assert.Equal(SelectionFailure.Busy, (await new SelectionReader(new FakeServices()).ReadAsync(true, Target, TestContext.Current.CancellationToken)).Failure);
        token.Cancel(); release.SetResult();
        Assert.Equal(SelectionFailure.Cancelled, (await first).Failure);
        Assert.Equal(SelectionFailure.FallbackOff, (await new SelectionReader(new FakeServices()).ReadAsync(context: Target, cancellationToken: TestContext.Current.CancellationToken)).Failure);
    }

    [Fact]
    public async Task UnsafeFocusAndPasswordRechecksPreventInjection()
    {
        static Action<FakeServices> LoseFocusAt(SelectionCheckpoint checkpoint) => fake =>
            fake.Hook = point =>
            {
                if (point == checkpoint) fake.Frontmost = false;
                return Task.CompletedTask;
            };

        var examples = new (string Name, Action<FakeServices> Configure, SelectionFailure Failure, string? Message)[]
        {
            ("focus after UI Automation", LoseFocusAt(SelectionCheckpoint.AfterUia), SelectionFailure.TargetChanged, null),
            ("focus after modifiers", LoseFocusAt(SelectionCheckpoint.AfterModifiers), SelectionFailure.TargetChanged, null),
            ("focus after snapshot", LoseFocusAt(SelectionCheckpoint.AfterSnapshot), SelectionFailure.TargetChanged, null),
            ("focus before injection", LoseFocusAt(SelectionCheckpoint.BeforeInjection), SelectionFailure.TargetChanged, null),
            ("password check 1", fake => fake.PasswordAtCheck = 1, SelectionFailure.SecureField, null),
            ("password check 2", fake => fake.PasswordAtCheck = 2, SelectionFailure.SecureField, null),
            ("password check 3", fake => fake.PasswordAtCheck = 3, SelectionFailure.SecureField, null),
            ("password check 4", fake => fake.PasswordAtCheck = 4, SelectionFailure.SecureField, null),
            ("unknown field", fake => fake.Safety = FieldSafety.Unknown, SelectionFailure.SelectionUndetermined, "Couldn't capture selection"),
            ("foreign field", fake => fake.Safety = FieldSafety.WrongProcess, SelectionFailure.TargetChanged, null),
            ("unknown field with changed foreground", fake => { fake.Safety = FieldSafety.Unknown; fake.OnSafetyRead = () => fake.Frontmost = false; }, SelectionFailure.TargetChanged, null),
            ("unknown field with modifiers held", fake => { fake.Safety = FieldSafety.Unknown; fake.ModifiersHeld = true; }, SelectionFailure.ModifiersHeld, null),
        };
        await Assert.AllAsync(examples, async example =>
        {
            var fake = new FakeServices();
            example.Configure(fake);
            var result = await new SelectionReader(fake).ReadAsync(true, Target, TestContext.Current.CancellationToken);
            Assert.Equal(example.Failure, result.Failure);
            if (example.Message is not null) Assert.Equal(example.Message, result.Message);
            Assert.Equal(0, fake.Injections);
        });
    }

    [Fact]
    public async Task CopyAndRestoreRetriesHandleBusyClipboardAndLateCopies()
    {
        (string Name, Action<FakeServices> Configure, string? Text, int Restores, int Scheduled)[] cases =
        [
            ("busy clipboard", fake => fake.CopyScript.Enqueue(new(null, 0, false, NotOpened: true)), "copied", 1, 0),
            ("late copy", fake => fake.CopyFactory = remaining => remaining == TimeSpan.FromMilliseconds(100)
                ? new("late", 11, true) : new(null, 0, false, NotOpened: true), null, 1, 0),
            ("restore retries", fake => fake.FailRestores = 2, "copied", 3, 0),
            ("background retry", fake => fake.CopyFactory = _ => new(null, 0, false, NotOpened: true), null, 0, 1)
        ];
        await Assert.AllAsync(cases, async row =>
        {
            var fake = new FakeServices();
            row.Configure(fake);
            var reader = fake.CopyScript.Count > 0
                ? new SelectionReader(fake, copyDeadline: TimeSpan.FromSeconds(10))
                : new SelectionReader(fake);
            var result = await reader.ReadAsync(true, Target, TestContext.Current.CancellationToken);
            if (row.Text is null) Assert.Equal(SelectionFailure.NoSelection, result.Failure);
            else Assert.Equal(row.Text, result.Capture?.Text);
            Assert.Equal(row.Restores, fake.Restores);
            Assert.Equal(row.Scheduled, fake.RetriesScheduled);
            if (row.Restores > 0) Assert.True(fake.Restored);
        });
    }

    [Fact]
    public async Task NotOpenedWithCancellationBreaksToCleanup()
    {
        using var cancel = new CancellationTokenSource();
        var fake = new FakeServices { CopyFactory = _ => { cancel.Cancel(); return new(null, 0, false, NotOpened: true); } };
        var result = await new SelectionReader(fake).ReadAsync(true, Target, cancel.Token)
            .WaitAsync(TimeSpan.FromSeconds(30), TestContext.Current.CancellationToken);
        Assert.Equal(SelectionFailure.Cancelled, result.Failure);
        Assert.Equal(1, fake.RetriesScheduled);
    }

    [Fact]
    public async Task HeldModifiersHaveBoundedWaitAndExactMessage()
    {
        var fake = new FakeServices { ModifiersHeld = true };
        var clock = System.Diagnostics.Stopwatch.StartNew();
        var result = await new SelectionReader(fake).ReadAsync(true, Target, TestContext.Current.CancellationToken)
            .WaitAsync(TimeSpan.FromSeconds(30), TestContext.Current.CancellationToken);
        Assert.Equal(SelectionFailure.ModifiersHeld, result.Failure);
        Assert.Equal("Release the shortcut keys and try again", result.Message);
        Assert.True(clock.Elapsed >= TimeSpan.FromMilliseconds(1800), "Held modifiers must be allowed a natural key-release interval before refusing capture.");
        Assert.True(clock.Elapsed < TimeSpan.FromSeconds(10), "Held modifiers must not leave capture waiting indefinitely.");
        Assert.Equal(0, fake.Injections);
    }

    [Fact]
    public async Task NaturalShortcutReleaseRechecksTheFieldBeforeClipboardAccess()
    {
        var examples = new[]
        {
            (Name: "safe while held", Initial: FieldSafety.Safe, AfterRelease: FieldSafety.Safe),
            (Name: "unknown while held", Initial: FieldSafety.Unknown, AfterRelease: FieldSafety.Safe),
            (Name: "password after release", Initial: FieldSafety.Unknown, AfterRelease: FieldSafety.Password)
        };
        await Assert.AllAsync(examples, async example =>
        {
            var clock = System.Diagnostics.Stopwatch.StartNew();
            var fake = new FakeServices { Safety = example.Initial };
            var delay = example.AfterRelease == FieldSafety.Password ? 400 : 500;
            fake.ModifierState = () =>
            {
                var held = clock.Elapsed < TimeSpan.FromMilliseconds(delay);
                if (!held) fake.Safety = example.AfterRelease;
                return held;
            };
            var result = await new SelectionReader(fake).ReadAsync(true, Target, TestContext.Current.CancellationToken);
            if (example.AfterRelease == FieldSafety.Password)
            {
                Assert.Equal(SelectionFailure.SecureField, result.Failure);
                Assert.Equal(0, fake.Snapshots);
                Assert.Equal(0, fake.Injections);
            }
            else
            {
                Assert.Equal("copied", result.Capture?.Text);
                Assert.Equal(SelectionMethod.Clipboard, result.Capture?.Method);
                Assert.True(clock.Elapsed >= TimeSpan.FromMilliseconds(500));
                Assert.Equal(1, fake.Snapshots);
                Assert.Equal(1, fake.Injections);
                Assert.True(fake.Restored);
            }
        });
    }

    [Fact]
    public async Task FocusChangeDuringModifierWaitAbortsBeforeClipboardAccess()
    {
        bool[] examples = [false, true];
        await Assert.AllAsync(examples, async unknownWhileHeld =>
        {
            var clock = System.Diagnostics.Stopwatch.StartNew();
            var fake = new FakeServices { Safety = unknownWhileHeld ? FieldSafety.Unknown : FieldSafety.Safe };
            fake.ModifierState = () =>
            {
                if (clock.Elapsed >= TimeSpan.FromMilliseconds(100)) fake.Frontmost = false;
                return true;
            };
            var result = await new SelectionReader(fake).ReadAsync(true, Target, TestContext.Current.CancellationToken);
            Assert.Equal(SelectionFailure.TargetChanged, result.Failure);
            Assert.Equal(0, fake.Snapshots);
            Assert.Equal(0, fake.Injections);
        });
    }

    [Fact]
    public async Task CancellationDuringModifierWaitDoesNotTouchClipboardAndReleasesCaptureGate()
    {
        using var token = CancellationTokenSource.CreateLinkedTokenSource(TestContext.Current.CancellationToken);
        var clock = System.Diagnostics.Stopwatch.StartNew();
        var fake = new FakeServices();
        fake.ModifierState = () =>
        {
            if (clock.Elapsed >= TimeSpan.FromMilliseconds(100)) token.Cancel();
            return true;
        };
        var result = await new SelectionReader(fake).ReadAsync(true, Target, token.Token);
        Assert.Equal(SelectionFailure.Cancelled, result.Failure);
        Assert.Equal(0, fake.Snapshots);
        Assert.Equal(0, fake.Injections);
        Assert.Equal(SelectionFailure.FallbackOff, (await new SelectionReader(new FakeServices())
            .ReadAsync(context: Target, cancellationToken: TestContext.Current.CancellationToken)).Failure);
    }

    [Fact]
    public async Task UnsafeOrChangedSnapshotsPreventInjection()
    {
        var examples = new (string Name, Action<FakeServices> Configure, SelectionFailure Failure)[]
        {
            ("modifiers repressed", fake => fake.Hook = point => { if (point == SelectionCheckpoint.AfterSnapshot) fake.ModifiersHeld = true; return Task.CompletedTask; }, SelectionFailure.ModifiersHeld),
            ("clipboard changed after snapshot", fake => fake.Hook = point => { if (point == SelectionCheckpoint.AfterSnapshot) fake.ClipboardSequence++; return Task.CompletedTask; }, SelectionFailure.ClipboardUnsafe),
            ("too large", fake => fake.SnapshotFailure = SnapshotFailure.TooLarge, SelectionFailure.ClipboardTooLarge),
            ("timed out", fake => fake.SnapshotFailure = SnapshotFailure.TimedOut, SelectionFailure.ClipboardUnsafe),
            ("unavailable", fake => fake.SnapshotFailure = SnapshotFailure.Unavailable, SelectionFailure.ClipboardUnsafe),
            ("changed during snapshot", fake => fake.SnapshotFailure = SnapshotFailure.Changed, SelectionFailure.ClipboardUnsafe),
        };
        await Assert.AllAsync(examples, async example =>
        {
            var fake = new FakeServices();
            example.Configure(fake);
            Assert.Equal(example.Failure, (await new SelectionReader(fake).ReadAsync(true, Target, TestContext.Current.CancellationToken)).Failure);
            Assert.Equal(0, fake.Injections);
        });
    }

    [Fact]
    public async Task CancellationAtEveryCheckpointReleasesGateAndRestoresIfCopied()
    {
        SelectionCheckpoint[] checkpoints =
        [
            SelectionCheckpoint.AfterUia, SelectionCheckpoint.AfterModifiers, SelectionCheckpoint.AfterSnapshot,
            SelectionCheckpoint.BeforeInjection, SelectionCheckpoint.CopyObserved
        ];
        await Assert.AllAsync(checkpoints, async checkpoint =>
        {
            using var token = CancellationTokenSource.CreateLinkedTokenSource(TestContext.Current.CancellationToken);
            var fake = new FakeServices { Hook = point => { if (point == checkpoint) token.Cancel(); return Task.CompletedTask; } };
            Assert.Equal(SelectionFailure.Cancelled, (await new SelectionReader(fake).ReadAsync(true, Target, token.Token)).Failure);
            Assert.Equal(checkpoint == SelectionCheckpoint.CopyObserved ? 1 : 0, fake.Restores);
        });
    }

    [Fact]
    public async Task ANewerCopyOrForeignOwnerIsNeitherReturnedNorOverwritten()
    {
        string[] examples = ["newer copy", "foreign owner"];
        await Assert.AllAsync(examples, async example =>
        {
            var fake = new FakeServices();
            if (example == "newer copy")
                fake.Hook = point => { if (point == SelectionCheckpoint.CopyObserved) fake.ClipboardSequence++; return Task.CompletedTask; };
            else
                fake.TargetOwnsCopy = false;
            Assert.Equal(SelectionFailure.NoSelection, (await new SelectionReader(fake).ReadAsync(true, Target, TestContext.Current.CancellationToken)).Failure);
            Assert.Equal(example == "newer copy" ? 1 : 0, fake.Restores);
            if (example == "newer copy")
            {
                Assert.False(fake.Restored);
                Assert.Equal(12U, fake.ClipboardSequence);
            }
        });
    }

    [Fact]
    public void IntegrityComparisonIncludesInaccessibleTokens()
    {
        (uint? ours, uint? theirs, bool refuse)[] examples =
        [
            (0x2000U, 0x3000U, true),
            (0x3000U, 0x2000U, false),
            (0x2000U, 0x2000U, false),
            (null, 0x2000U, true),
            (0x2000U, null, true),
        ];
        Assert.All(examples, example =>
        {
            var (ours, theirs, refuse) = example;
            Assert.Equal(refuse, ElevationCheck.MustRefuse(ours, theirs));
        });
    }

    [Fact]
    public async Task ElevatedTargetRefusalHasCaptureAreaHint()
    {
        var fake = new FakeServices { Elevated = true };
        var result = await new SelectionReader(fake).ReadAsync(true, Target, TestContext.Current.CancellationToken);
        Assert.Equal("Can't capture from apps running as administrator", result.Message);
        Assert.Equal("Use Capture Area (Alt+Shift+S) instead", result.HintForCaptureArea("Alt+Shift+S"));
        Assert.Equal(0, fake.Injections);
    }

    [Fact]
    public void SnapshotClassificationSkipsOnlyConversionFamilies()
    {
        (uint format, uint earlier, bool synthesized)[] examples =
        [
            (13U, 1U, true),
            (7U, 13U, true),
            (2U, 8U, true),
            (9U, 17U, true),
            (3U, 14U, true),
            (49152U, 13U, false),
            (8U, 13U, false),
        ];
        Assert.All(examples, example =>
        {
            var (format, earlier, synthesized) = example;
            Assert.Equal(synthesized, ClipboardSnapshot.IsSynthesized(format, new HashSet<uint> { earlier }));
        });
    }

    [Fact]
    public void SourceHeadingUsesBrowserSuffixRulesAndDefaultsToUnknown()
    {
        (string? title, string expected)[] examples =
        [
            ("Page — Microsoft Edge", "Page"),
            ("Page - Google Chrome", "Page"),
            ("Page – Mozilla Firefox", "Page"),
            (null, "Example"),
        ];
        Assert.All(examples, example =>
        {
            var (title, expected) = example;
            Assert.Equal(expected, new FrontmostContext(1, 2, "Example", WindowTitle: title).SourceHeading);
        });
        var context = new FrontmostContext(0, 0);
        Assert.Equal("Unknown source", context.SourceHeading);
        Assert.Null(context.Source.Url);
    }

    private sealed class FakeServices : ISelectionServices
    {
        public uint OwnPid => 7;
        internal bool Frontmost = true;
        internal bool Elevated;
        internal string? Text;
        internal FieldSafety Safety = FieldSafety.Safe;
        internal int PasswordAtCheck;
        private int checks;
        internal int Snapshots, Injections, Restores;
        internal bool Restored;
        internal bool TargetOwnsCopy = true;
        internal SnapshotFailure SnapshotFailure;
        internal Queue<ClipboardCopy> CopyScript = new();
        internal Func<TimeSpan, ClipboardCopy?>? CopyFactory;
        internal int FailRestores, RetriesScheduled;
        internal Action? OnSafetyRead;
        internal Func<SelectionCheckpoint, Task>? Hook;
        internal Func<bool>? ModifierState;
        private bool modifiersHeld;
        public bool ModifiersHeld { get => ModifierState?.Invoke() ?? modifiersHeld; set => modifiersHeld = value; }
        public uint ClipboardSequence { get; set; } = 10;
        public long ClipboardSignal => 0;
        public bool IsFrontmost(FrontmostContext context) => Frontmost;
        public bool IsElevated(uint pid) => Elevated;
        public Task<UiaRead> ReadUiaAsync(uint pid, bool selection, CancellationToken token)
        {
            if (!selection) { checks++; OnSafetyRead?.Invoke(); }
            return Task.FromResult(new UiaRead(PasswordAtCheck == checks && checks > 0 ? FieldSafety.Password : Safety, selection ? Text : null));
        }
        public Task<SnapshotResult> SnapshotAsync(CancellationToken token)
        {
            Snapshots++;
            return Task.FromResult(SnapshotFailure == SnapshotFailure.None ? new SnapshotResult(new(ClipboardSequence, []), SnapshotFailure.None) : new(null, SnapshotFailure));
        }
        public bool InjectCopy() { Injections++; ClipboardSequence++; return true; }
        public Task<ClipboardCopy?> ReadCopyAsync(uint targetPid, TimeSpan remaining, ClipboardSnapshot snapshot) => Task.FromResult<ClipboardCopy?>(CopyFactory is not null ? CopyFactory(remaining) : CopyScript.Count > 0 ? CopyScript.Dequeue() : new("copied", ClipboardSequence, TargetOwnsCopy));
        public ClipboardRestore Restore(ClipboardSnapshot snapshot, uint sequence)
        {
            Restores++;
            var superseded = sequence != ClipboardSequence; // Distinct from a transient failure (FailRestores).
            Restored = !superseded && Restores > FailRestores;
            return new(Restored, TimeSpan.Zero, superseded);
        }
        public void ScheduleRestoreRetry(uint targetPid, ClipboardSnapshot snapshot) => RetriesScheduled++;
        public Task CheckpointAsync(SelectionCheckpoint checkpoint) => Hook?.Invoke(checkpoint) ?? Task.CompletedTask;
    }
}
