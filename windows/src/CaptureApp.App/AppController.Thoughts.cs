using System.IO;
using System.Windows.Media;
using System.Windows.Media.Imaging;
using CaptureApp.AppCore;
using CaptureApp.AppCore.Shell;
using CaptureApp.Core;
using CaptureApp.Core.Index;
using CaptureApp.Overlay;

namespace CaptureApp.App;

internal sealed partial class AppController
{
    private readonly ThoughtEditorPanel thoughtEditor = new();
    private ThoughtComposer thoughts = null!;
    private readonly object thoughtSavesGate = new();
    private readonly HashSet<Task> thoughtSaves = [];
    private int latestThoughtRequest;
    private int thoughtPresentation;
    private ThoughtComposer.Identity? thoughtIdentity;
    private (AppToast Toast, int? OpenRequest)? deferredThoughtWarning;

    internal Guid? ThoughtCaptureForChecks => thoughtEditor.CaptureId;
    internal ThoughtEditorPanel ThoughtEditorForChecks => thoughtEditor;

    private void WireThoughts()
    {
        thoughts = new ThoughtComposer(Coordinator.SetThoughtAsync);
        Coordinator.ThoughtRequested += OnThoughtRequested;
        if (host is not null) { host.StagedToastDismissed += FlushThoughtWarning; }
    }

    private void OnThoughtRequested(ThoughtTarget target)
    {
        var request = Interlocked.Increment(ref latestThoughtRequest);
        var sessionPath = Coordinator.ActiveSession?.NotePath;
        _ = dispatcher.BeginInvoke(() =>
        {
            if (!CanPresentThought(request)) { return; }
            // The PNG in hand, since the index may not have the asset until the queued commit runs.
            Func<Task<ImageSource?>>? image = target.ExcerptImagePng is { } png ? () => LoadThoughtImage(() => png) : null;
            PresentThought(target.CaptureId, new(target.SourceTitle, target.SourceDetail, target.ExcerptText, image), null,
                ToastThoughtDestination(target), notePath: sessionPath);
        });
    }

    internal Task OpenThoughtAsync(SearchHit hit, Guid id) =>
        OpenThoughtAsync(hit, id, () => pipeline.ReadThoughtAsync(id, pipeline.Vault.NoteLocation(hit.NotePath).Url));

    internal async Task OpenThoughtAsync(SearchHit hit, Guid id, Func<Task<(string NoteId, string? Thought)>> read)
    {
        var request = Interlocked.Increment(ref latestThoughtRequest);
        string noteId;
        string? saved;
        try
        {
            (noteId, saved) = await read().ConfigureAwait(true);
        }
        catch (Exception error)
        {
            if (CanPresentThought(request))
            {
                log.Error($"Reading capture thought failed: {error.GetType().Name}");
                ShowThoughtWarning("Couldn't read that capture's thought.", request);
            }
            return;
        }

        if (!CanPresentThought(request)) { return; }
        var title = string.IsNullOrWhiteSpace(hit.WindowTitle) && string.IsNullOrWhiteSpace(hit.SourceApp)
            ? hit.NoteTitle : CaptureFormat.SourceHeading(new(hit.SourceApp, hit.WindowTitle));
        Func<Task<ImageSource?>>? image = hit.BlockKind == BlockKind.Image && hit.AssetPath is { } asset
            ? () => LoadThoughtImage(() => pipeline.AssetData(asset)) : null;
        PresentThought(id, new(title, string.IsNullOrWhiteSpace(hit.SourceApp) ? null : hit.SourceApp,
            hit.BlockKind == BlockKind.Image ? null : hit.Body, image), saved,
            SearchThoughtDestination(hit, id), savedStateLoaded: true, notePath: noteId);
    }

    private bool CanPresentThought(int request) =>
        request == Volatile.Read(ref latestThoughtRequest) && !disposed && !quitting && !Coordinator.IsTerminating;

    private string? TryIndexedNoteUrl(Guid id)
    {
        try { return pipeline.NotePathFor(id) is { } note ? pipeline.Vault.NoteLocation(note).Url : null; }
        catch (Exception error)
        {
            log.Error($"Thought destination index lookup failed: {error.GetType().Name}");
            return null;
        }
    }

    internal Func<Task<string>> ToastThoughtDestination(ThoughtTarget target) =>
        ToastThoughtDestination(target.CaptureId, target.Commit);

    private Func<Task<string>> ToastThoughtDestination(Guid id, Task<SavedCapture>? commit) => async () =>
    {
        if (TryIndexedNoteUrl(id) is { } noteUrl) { return noteUrl; }
        if (commit is not null) { return (await commit.ConfigureAwait(false)).Destination.Url; }
        throw new ThoughtWriteException(ThoughtWriteError.CaptureNotFound);
    };

    internal Func<Task<string>> SearchThoughtDestination(SearchHit hit, Guid id) =>
        SearchThoughtDestination(hit.NotePath, id);

    private Func<Task<string>> SearchThoughtDestination(string notePath, Guid id) =>
        () => Task.FromResult(TryIndexedNoteUrl(id) ?? pipeline.Vault.NoteLocation(notePath).Url);

    internal void PresentThought(Guid id, ThoughtEditorContent content, string? saved, Func<Task<string>> destination,
        bool savedStateLoaded = false, OverlayWindow? returnPanel = null, Action? refreshReview = null,
        string? notePath = null, bool followIndex = true)
    {
        if (disposed || quitting || Coordinator.IsTerminating) { return; }
        // Present closes the old editor after Begin, so preserve it before invalidating its callback.
        if (thoughtIdentity is { } previous && thoughtEditor.CurrentText is { } text) { thoughts.Close(previous, text); }
        var presentation = ++thoughtPresentation;
        var identity = ThoughtComposer.Identity.ForNote(id, notePath);
        thoughtIdentity = identity;
        content = content with { Text = thoughts.Begin(identity, saved, destination, savedStateLoaded) };
        var editorInstance = 0;
        thoughtEditor.Present(id, content, text => _ = SaveThoughtAsync(identity, text, editorInstance, refreshReview, followIndex),
            text =>
            {
                if (thoughtPresentation != presentation) { return; }
                thoughts.Close(identity, text);
                thoughtIdentity = null;
            }, returnPanel);
        editorInstance = thoughtEditor.InstanceId;
    }

    internal Task SaveThoughtAsync(Guid id, string text, int editorInstance, Action? refreshReview = null) =>
        SaveThoughtAsync(new ThoughtComposer.Identity(id, null), text, editorInstance, refreshReview);

    private Task SaveThoughtAsync(ThoughtComposer.Identity identity, string text, int editorInstance, Action? refreshReview, bool followIndex = true)
    {
        var task = SaveThoughtCoreAsync(identity, text, editorInstance, refreshReview, followIndex);
        lock (thoughtSavesGate) { thoughtSaves.Add(task); }
        _ = task.ContinueWith(completed =>
        {
            lock (thoughtSavesGate) { thoughtSaves.Remove(completed); }
        }, TaskScheduler.Default);
        return task;
    }

    private async Task SaveThoughtCoreAsync(ThoughtComposer.Identity identity, string text, int editorInstance, Action? refreshReview, bool followIndex)
    {
        var outcome = await thoughts.SaveAsync(identity, text,
            followIndex ? Coordinator.SetThoughtAsync : Coordinator.SetReviewThoughtAsync).ConfigureAwait(false);
        await dispatcher.InvokeAsync(() =>
        {
            if (disposed || quitting) { return; }
            var showing = thoughtIdentity == identity && thoughtEditor.InstanceId == editorInstance;
            switch (outcome)
            {
                case ThoughtSaveOutcome.Saved:
                    if (showing)
                    {
                        thoughtEditor.SaveSucceeded(text);
                        if (thoughtEditor.CurrentText is null) { thoughtIdentity = null; }
                    }
                    refreshReview?.Invoke();
                    if (host is { StagedToastVisible: false } && Coordinator.Pending is null && !Coordinator.IsTerminating)
                    {
                        host.ShowToastNow(new(AppToastStyle.Success, "Thought saved"));
                    }
                    break;
                case ThoughtSaveOutcome.Failed failed:
                    if (showing) { thoughtEditor.SaveFailed(failed.Message); }
                    else { ShowThoughtWarning(failed.Message); }
                    break;
            }
        });
    }

    private void ShowThoughtWarning(string message, int? openRequest = null)
    {
        deferredThoughtWarning = (new(AppToastStyle.Warning, message), openRequest);
        FlushThoughtWarning();
    }

    private void FlushThoughtWarning()
    {
        if (deferredThoughtWarning is not { } warning) { return; }
        if (disposed || quitting || Coordinator.IsTerminating || (warning.OpenRequest is { } request && !CanPresentThought(request)))
        {
            deferredThoughtWarning = null;
            return;
        }
        // A warning may wait for a staged capture to expire or for the user to choose its destination.
        if (host is not { StagedToastVisible: false } || Coordinator.Pending is not null) { return; }
        deferredThoughtWarning = null;
        host.ShowToastNow(warning.Toast);
    }

    private static Task<ImageSource?> LoadThoughtImage(Func<byte[]> read) => Task.Run<ImageSource?>(() =>
    {
        try
        {
            var bytes = read();
            using var stream = new MemoryStream(bytes);
            var image = new BitmapImage();
            image.BeginInit();
            image.CacheOption = BitmapCacheOption.OnLoad;
            image.StreamSource = stream;
            image.EndInit();
            image.Freeze();
            return image;
        }
        catch (Exception) { return null; } // An unavailable excerpt must not block writing a thought.
    });
}
