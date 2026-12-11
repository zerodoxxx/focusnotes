using System.IO;
using System.Windows;
using CaptureApp.App;
using CaptureApp.AppCore;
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
        AnotherPanelKeepsTheDraftOpen();
        IndexFailureFallsBackToCommitAndSearchHit(app);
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
}
