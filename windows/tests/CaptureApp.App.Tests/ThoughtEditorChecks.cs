using System.IO;
using System.Runtime.CompilerServices;
using System.Windows;
using System.Windows.Automation;
using System.Windows.Controls;
using System.Windows.Threading;
using CaptureApp.App;
using CaptureApp.AppCore;
using CaptureApp.AppCore.Shell;
using CaptureApp.Core;
using CaptureApp.Core.Index;
using CaptureApp.Overlay;
using Xunit;

namespace CaptureApp.App.Tests;

// Runs on the existing Setup test's STA/Application, avoiding a second WPF Application instance.
internal static class ThoughtEditorChecks
{
    internal static void Run(Application app)
    {
        SaveCompletionKeepsNewerText();
        CopiedReviewEditorsKeepTheirDrafts(app);
        SearchAndReviewShareOneSessionDraft(app);
        AnotherPanelKeepsTheDraftOpen();
        IndexFailureFallsBackToCommitAndSearchHit(app);
        ClosedEditorFailureKeepsPendingCaptureRoutable(app, expire: false);
        ClosedEditorFailureKeepsPendingCaptureRoutable(app, expire: true);
        MissingReviewSourceKeepsPendingCaptureRoutable(app);
        NewerEditorWinsOverDelayedSearchRead(app, readFails: false);
        NewerEditorWinsOverDelayedSearchRead(app, readFails: true);
        DestinationDoesNotRetainScreenshot(app);
        TerminationWaitsForSubmittedThought(app);
    }

    private static void SaveCompletionKeepsNewerText()
    {
        var editor = new ThoughtEditorPanel();
        var capture = Guid.NewGuid();
        var content = new ThoughtEditorContent("Biology", null, "Cell respiration", null, "Saved");
        editor.Present(capture, content, _ => { }, _ => { });
        try
        {
            editor.ViewForChecks!.Editor.Text = "Saved and more";
            editor.SaveSucceeded("Saved");
            Assert.True(editor.IsVisible); // Text typed while the save was pending stays open.
            Assert.Equal("Saved and more", editor.CurrentText);
            editor.SaveSucceeded("Saved and more");
            Assert.Null(editor.CaptureId);

            // A reopened panel for the same capture is a new instance, so an older save cannot dismiss it.
            editor.Present(capture, content, _ => { }, _ => { });
            var stale = editor.InstanceId;
            editor.Dismiss();
            editor.Present(capture, content, _ => { }, _ => { });
            Assert.Equal(capture, editor.CaptureId);
            Assert.NotEqual(stale, editor.InstanceId);
        }
        finally { editor.Dismiss(); }
    }

    private static void CopiedReviewEditorsKeepTheirDrafts(Application app)
    {
        WithController(app, controller =>
        {
            var id = Guid.NewGuid();
            var content = new ThoughtEditorContent("Source", null, "capture", null, "");
            var editor = controller.ThoughtEditorForChecks;
            void Open(string path, string saved) => controller.PresentThought(id, content, saved,
                () => Task.FromResult(path), savedStateLoaded: true, notePath: "Sessions/" + path, followIndex: false);

            Open("a.md", "saved A");
            editor.ViewForChecks!.Editor.Text = "draft A";
            Open("b.md", "saved B");
            Assert.Equal("saved B", editor.CurrentText);
            editor.ViewForChecks!.Editor.Text = "draft B";
            Open("a.md", "saved A");
            Assert.Equal("draft A", editor.CurrentText);
            Open("b.md", "saved B");
            Assert.Equal("draft B", editor.CurrentText);
            editor.Dismiss();
        });
    }

    private static void SearchAndReviewShareOneSessionDraft(Application app)
    {
        var host = new UiHost(app.Dispatcher, _ => "Ctrl+Q", () => "", () => { });
        WithController(app, controller =>
        {
            Complete(controller.Coordinator.StartSessionAsync("Study"));
            var session = Assert.IsType<Session>(controller.Coordinator.ActiveSession);
            var capture = PendingCaptures.Selection("passage", new());
            Complete(app.Dispatcher.InvokeAsync(() => controller.Coordinator.StageAsync(capture)).Task.Unwrap());
            DrainDispatcher(app);
            var add = Assert.Single(app.Windows.OfType<OverlayWindow>().Where(w => w.IsVisible)
                .SelectMany(w => WpfTree.Descendants(w)).OfType<Button>(), b => AutomationProperties.GetName(b) == "Add a thought");
            add.RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
            Complete(controller.Coordinator.SettleCapturesAsync());
            DrainDispatcher(app);
            var hit = Assert.IsType<SearchHit>(controller.Pipeline.Index.Capture(capture.Id));
            var editor = controller.ThoughtEditorForChecks;
            void Review() => controller.PresentThought(capture.Id, new("Source", null, "passage", null), null,
                () => Task.FromResult(controller.Pipeline.Vault.ManagedUrl(session.NotePath)),
                savedStateLoaded: true, notePath: session.NotePath, followIndex: false);

            Assert.Equal(capture.Id, editor.CaptureId);
            editor.ViewForChecks!.Editor.Text = "from toast";
            Review();
            Assert.Equal("from toast", editor.CurrentText);
            editor.ViewForChecks!.Editor.Text = "from review";
            Complete(app.Dispatcher.InvokeAsync(() => controller.OpenThoughtAsync(hit, capture.Id)).Task.Unwrap());
            Assert.Equal("from review", editor.CurrentText);
            editor.ViewForChecks!.Editor.Text = "from search";
            Review();
            Assert.Equal("from search", editor.CurrentText);
            editor.Dismiss();
        }, host);
    }

    private static void AnotherPanelKeepsTheDraftOpen()
    {
        var editor = new ThoughtEditorPanel();
        var capture = Guid.NewGuid();
        var content = new ThoughtEditorContent("Biology", null, "Cell respiration", null, "Draft");
        editor.Present(capture, content, _ => { }, _ => { });
        var other = new OverlayWindow(ThoughtEditorPanel.Preview(content));
        try
        {
            editor.ViewForChecks!.Editor.Text = "Mid-thought";
            other.Present(); // Stands in for the session prompt: an interactive panel taking focus.
            Assert.True(editor.IsVisible);
            Assert.Equal(capture, editor.CaptureId);
            Assert.Equal("Mid-thought", editor.CurrentText);
        }
        finally
        {
            other.Dismiss(animated: false);
            editor.Dismiss();
        }
    }

    private static void IndexFailureFallsBackToCommitAndSearchHit(Application app)
    {
        var root = Path.Combine(Path.GetTempPath(), "thought-index-fallback-" + Guid.NewGuid().ToString("N"));
        Directory.CreateDirectory(root);
        try
        {
            using var pipeline = CapturePipeline.Open(Path.Combine(root, "vault"), Path.Combine(root, "state"), TimeZoneInfo.Utc);
            var saved = pipeline.Commit(pipeline.PrepareText("capture", new()));
            var notePath = pipeline.Vault.NoteId(saved.Destination.Url);
            using var controller = new AppController(app, pipeline.StateDirectory, pipeline);
            pipeline.Index.Dispose();

            var fromCommit = controller.ToastThoughtDestination(new(saved.CaptureId, "Source", null, "capture", null, Task.FromResult(saved)))()
                .GetAwaiter().GetResult();
            Assert.Equal(saved.Destination.Url, fromCommit);

            var hit = new SearchHit(notePath + "#0", 0, "capture", notePath, saved.Destination.Title, saved.Destination.Kind,
                saved.CaptureId, BlockKind.Text, DateTimeOffset.UtcNow, null, null, null, "capture", []);
            var fromHit = controller.SearchThoughtDestination(hit, saved.CaptureId)().GetAwaiter().GetResult();
            Assert.Equal(saved.Destination.Url, fromHit);
        }
        finally { Directory.Delete(root, true); }
    }

    private static void ClosedEditorFailureKeepsPendingCaptureRoutable(Application app, bool expire)
    {
        const string warning = ThoughtComposer.CaptureNotFoundMessage;
        var host = new UiHost(app.Dispatcher, _ => "Ctrl+Q", () => "", () => { });
        WithController(app, controller =>
        {
            var pending = PendingCaptures.Selection("Keep this capture staged", new());
            Stage(pending);

            // There is no destination for this dismissed editor, so the save fails.
            Complete(controller.SaveThoughtAsync(Guid.NewGuid(), "unsaved thought", -1));

            AssertStaged(pending);
            Assert.DoesNotContain(warning, VisibleToastNames(app));

            // Replacing the pending capture dismisses its toast before the next one shows.
            var next = PendingCaptures.Selection("Show this next capture", new());
            Stage(next);
            AssertStaged(next);
            Assert.DoesNotContain(warning, VisibleToastNames(app));

            if (expire)
            {
                // Drive the same callback as toast expiration without waiting for its timer.
                Complete(app.Dispatcher.InvokeAsync(() => host.OnExpire!.Invoke()).Task);
            }
            else
            {
                var commit = controller.Coordinator.CommitPending(noteTitle: "Chosen destination");
                Assert.NotNull(commit);
                Complete(commit);
                Assert.Equal("Chosen destination", commit.GetAwaiter().GetResult().Destination.Title);
            }
            DrainDispatcher(app);
            Assert.False(host.StagedToastVisible);
            Assert.Null(controller.Coordinator.Pending);
            Assert.Contains(warning, VisibleToastNames(app));
            Complete(controller.Coordinator.SettleCapturesAsync());

            void Stage(PendingCapture capture)
            {
                Complete(app.Dispatcher.InvokeAsync(() => controller.Coordinator.StageAsync(capture)).Task.Unwrap());
                DrainDispatcher(app);
            }

            void AssertStaged(PendingCapture capture)
            {
                Assert.True(host.StagedToastVisible);
                Assert.Equal(capture.Id, controller.Coordinator.PendingWithToast?.Id);
                Assert.Contains(VisibleToastNames(app), title => title.Contains(capture.Subtitle, StringComparison.Ordinal));
            }
        }, host);
    }

    private static void MissingReviewSourceKeepsPendingCaptureRoutable(Application app)
    {
        var host = new UiHost(app.Dispatcher, _ => "Ctrl+Q", () => "", () => { });
        WithController(app, controller =>
        {
            var pending = PendingCaptures.Selection("Still choosing where to save", new());
            Complete(controller.Coordinator.StageAsync(pending));
            DrainDispatcher(app);
            var missing = Path.Combine(controller.Pipeline.Vault.Root, "Moved.pdf");
            Assert.False(controller.TryOpenReviewSource(new ReviewLink("Open PDF", missing, true, null)));
            DrainDispatcher(app);
            Assert.Equal(pending.Id, controller.Coordinator.PendingWithToast?.Id);
            Assert.True(host.StagedToastVisible);
            Assert.DoesNotContain("Couldn't open that source", VisibleToastNames(app));
            var redirected = controller.Coordinator.CommitPending(noteTitle: "Chosen destination");
            Assert.NotNull(redirected);
            Complete(redirected);
            DrainDispatcher(app);
            Assert.Equal("Chosen destination", redirected.GetAwaiter().GetResult().Destination.Title);
            Assert.Contains("Couldn't open that source", VisibleToastNames(app));
        }, host);
    }

    private static void NewerEditorWinsOverDelayedSearchRead(Application app, bool readFails)
    {
        var host = new UiHost(app.Dispatcher, _ => "", () => "", () => { });
        WithController(app, controller =>
        {
            var older = Guid.NewGuid();
            var newer = Guid.NewGuid();
            var readStarted = new TaskCompletionSource();
            var delayed = new TaskCompletionSource<(string, string?)>(TaskCreationOptions.RunContinuationsAsynchronously);
            var first = app.Dispatcher.InvokeAsync(() => controller.OpenThoughtAsync(Hit(older), older, () =>
            {
                readStarted.SetResult();
                return delayed.Task;
            })).Task.Unwrap();
            Complete(readStarted.Task);

            var second = app.Dispatcher.InvokeAsync(() => controller.OpenThoughtAsync(Hit(newer), newer, () =>
                Task.FromResult<(string, string?)>(("Inbox.md", "newer thought")))).Task.Unwrap();
            Complete(second);
            Assert.Equal(newer, controller.ThoughtCaptureForChecks);

            if (readFails) { delayed.SetException(new IOException("Simulated note read failure.")); }
            else { delayed.SetResult(("Inbox.md", "older thought")); }
            Complete(first);
            DrainDispatcher(app);
            Assert.Equal(newer, controller.ThoughtCaptureForChecks);
            Assert.DoesNotContain("Couldn't read that capture's thought.", VisibleToastNames(app));
        }, host);

        static SearchHit Hit(Guid id) => new(id.ToString(), 0, "capture", "Inbox.md", "Inbox", NoteKind.Inbox,
            id, BlockKind.Text, DateTimeOffset.UtcNow, null, null, null, "capture", []);
    }

    private static void DestinationDoesNotRetainScreenshot(Application app)
    {
        WithController(app, controller =>
        {
            var saved = controller.Pipeline.Commit(controller.Pipeline.PrepareText("capture", new()));
            var (destination, reference) = ImageDestination(controller, saved);
            GC.Collect(GC.MaxGeneration, GCCollectionMode.Forced, blocking: true);
            Assert.False(reference.TryGetTarget(out _));
            Assert.Equal(saved.Destination.Url, destination().GetAwaiter().GetResult());
        });
    }

    private static void TerminationWaitsForSubmittedThought(Application app)
    {
        WithController(app, controller =>
        {
            var saved = controller.Pipeline.Commit(controller.Pipeline.PrepareText("capture", new()));
            var destination = new TaskCompletionSource<string>(TaskCreationOptions.RunContinuationsAsynchronously);
            controller.PresentThought(saved.CaptureId, new("Source", null, "capture", null, ""), null, () => destination.Task);
            var save = controller.SaveThoughtAsync(saved.CaptureId, "a submitted thought", -1);
            var drain = controller.BeginTerminationDrain();
            Complete(controller.Coordinator.BeginTermination());
            Assert.False(drain.IsCompleted);

            destination.SetResult(saved.Destination.Url);
            Complete(drain);
            Complete(save);
            Assert.Contains("a submitted thought", File.ReadAllText(saved.Destination.Url));
        });
    }

    [MethodImpl(MethodImplOptions.NoInlining)]
    private static (Func<Task<string>>, WeakReference<byte[]>) ImageDestination(AppController controller, SavedCapture saved)
    {
        byte[] png = [137, 80, 78, 71];
        var target = new ThoughtTarget(saved.CaptureId, "Source", null, null, png, Task.FromResult(saved));
        return (controller.ToastThoughtDestination(target), new(png));
    }

    private static void Complete(Task task)
    {
        UiWait.Pump(task, TimeSpan.FromSeconds(5));
        Assert.True(task.IsCompleted, "Thought check did not finish.");
        task.GetAwaiter().GetResult();
    }

    private static void DrainDispatcher(Application app) =>
        Complete(app.Dispatcher.InvokeAsync(() => { }, DispatcherPriority.Background).Task);

    private static IEnumerable<string> VisibleToastNames(Application app) =>
        app.Windows.OfType<OverlayWindow>().Where(window => window.IsVisible)
            .Select(window => window.Content).OfType<Panel>().SelectMany(panel => panel.Children.OfType<ToastView>())
            .Select(AutomationProperties.GetName);

    private static void WithController(Application app, Action<AppController> check, UiHost? host = null)
    {
        var root = Path.Combine(Path.GetTempPath(), "thought-controller-" + Guid.NewGuid().ToString("N"));
        Directory.CreateDirectory(root);
        try
        {
            using var pipeline = CapturePipeline.Open(Path.Combine(root, "vault"), Path.Combine(root, "state"), TimeZoneInfo.Utc);
            using var controller = new AppController(app, pipeline.StateDirectory, pipeline, host);
            check(controller);
        }
        finally { Directory.Delete(root, true); }
    }
}
