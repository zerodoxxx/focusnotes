using System.Diagnostics;
using System.IO;
using System.Windows;
using System.Windows.Media;
using CaptureApp.AppCore;
using CaptureApp.AppCore.Shell;
using CaptureApp.Core;
using CaptureApp.Overlay;
using CaptureApp.Overlay.Interop;
using CaptureApp.Platform.Shell;

namespace CaptureApp.App;

internal sealed partial class AppController
{
    private OverlayWindow? review;

    private void OpenReviewPicker()
    {
        if (!RequireConsent()) return;
        Coordinator.Enqueue(async c =>
        {
            await c.SettleCapturesAsync();
            if (!await ClosePanelsAsync() || c.IsTerminating) return;
            try
            {
                var sessions = await Task.Run(() => SessionReview.Choices(pipeline.Vault));
                if (c.IsTerminating) return;
                if (sessions.Count == 0)
                {
                    c.ShowToast(new(AppToastStyle.Session, "No sessions to review yet"));
                    return;
                }

                var active = c.ActiveSession?.NotePath;
                var choices = sessions.Select(s => new Suggestion(s.Title,
                    s.NotePath == active ? "Active · " + s.NotePath : s.NotePath, Icons.Session, s.NotePath)).ToArray();
                var panel = new InputPanelController();
                input = panel;
                panel.Present(new InputRequest("Filter by name or folder…", prefix =>
                {
                    var key = NoteTitle.MatchKey(prefix);
                    return choices.Where(s => NoteTitle.MatchKey(s.Title).Contains(key, StringComparison.Ordinal)
                        || NoteTitle.MatchKey(s.Value!).Contains(key, StringComparison.Ordinal)).ToArray();
                }, path =>
                {
                    InputClosed();
                    OpenReview(path);
                }, InputClosed, Title: "Review Session", Secondary: "Enter to review · Your active session stays the same",
                    SelectionOnly: true, SelectedValue: active ?? choices[0].Value));
            }
            catch (Exception error) { c.Report(error, "Couldn't list sessions"); }
        });
    }

    private void OpenReview(string path, Guid? target = null)
    {
        Coordinator.Enqueue(async c =>
        {
            await c.SettleCapturesAsync();
            if (!await ClosePanelsAsync() || c.IsTerminating) return;
            var work = MonitorGeometry.UnderPointer().WorkArea;
            var folder = string.Join(" / ", path.Split('/').Skip(1).SkipLast(1));
            var view = new SessionReviewView(new Size(Math.Min(Tokens.SearchWidth, work.Width - 24),
                Math.Min(560, work.Height * 0.8)), folder.Length == 0 ? "Session review" : folder);
            var window = new OverlayWindow(view);
            review = window;
            window.Dismissed += _ => { if (review == window) review = null; };
            window.Present(true, view.FocusTarget);

            var generation = 0;
            bool Current(int request) => review == window && !c.IsTerminating && generation == request;

            async Task Reload(Guid? selected, bool edit = false, ReviewLink? open = null)
            {
                if (review != window || c.IsTerminating) return;
                var request = ++generation;
                var thoughtRequest = edit ? Interlocked.Increment(ref latestThoughtRequest) : 0;
                SessionReview snapshot;
                try { snapshot = await Task.Run(() => SessionReview.Read(pipeline.Vault, path, pipeline.TimeZone)); }
                catch (Exception error)
                {
                    if (!Current(request)) return;
                    log.Error($"Reading session failed: {error.GetType().Name}");
                    view.ShowMessage("Couldn't read this session. Check that the Markdown file is still available.");
                    return;
                }

                if (!Current(request)) return;
                var entry = selected is { } id ? snapshot.Find(id) : null;
                if (open is not null && entry?.Link == open)
                {
                    try
                    {
                        OpenReviewSource(open);
                        window.Dismiss(DismissReason.OpenExternal, false);
                    }
                    catch (Exception error) { c.Report(error, "Couldn't open that source"); }
                    return;
                }

                if (open is not null && entry is not null)
                    c.ShowToast(new(AppToastStyle.Warning, "This source changed. Check it before opening."));
                var zone = pipeline.TimeZone;
                var dates = snapshot.ByTime.Select(item => TimeZoneInfo.ConvertTime(item.CreatedAt, zone).Date).Distinct().Take(2);
                var stamp = dates.Count() > 1 ? "MMM d, yyyy · HH:mm" : "HH:mm";
                ReviewRow RowFor(ReviewEntry item) => new(item.Id, item.SourceKey, item.Title, item.Detail,
                    Strings.Stamp(item.CreatedAt, stamp, zone), item.Excerpt, item.Thought,
                    item.AssetPath is { } asset ? () => LoadThoughtImage(() => pipeline.AssetData(asset)) : null,
                    item.Link?.Label, item.Link?.Target,
                    item.Link?.Target is null ? null : () => _ = Reload(item.Id, open: item.Link),
                    item.IsNote ? null : () => _ = Reload(item.Id, edit: true));
                view.Update(snapshot.Title, grouped => (grouped ? snapshot.BySource : snapshot.ByTime).Select(RowFor), selected);
                if (!edit || !CanPresentThought(thoughtRequest) || entry is not { IsNote: false }) return;

                Func<Task<ImageSource?>>? image = entry.AssetPath is { } asset
                    ? () => LoadThoughtImage(() => pipeline.AssetData(asset)) : null;
                PresentThought(entry.Id, new(entry.Title, entry.Detail, image is null ? entry.Excerpt : null, image), entry.Thought,
                    ReviewDestination(path), savedStateLoaded: true,
                    returnPanel: window, refreshReview: () => _ = Reload(entry.Id));
            }

            await Reload(target);
        });
    }

    // The composer retains destinations for drafts, so keep the window and snapshot out of this closure.
    private Func<Task<string>> ReviewDestination(string path) => () => Task.FromResult(pipeline.Vault.ManagedUrl(path));

    private static void OpenReviewSource(ReviewLink link)
    {
        if (link.Target is not { } target) return;
        if (link.IsPdf)
        {
            // A drive-letter path can still lead to a network share through a mapping or a junction.
            var root = Path.GetPathRoot(target)!;
            if (new DriveInfo(root).DriveType is not (DriveType.Fixed or DriveType.Removable or DriveType.CDRom or DriveType.Ram))
                throw new IOException("The PDF is not on a local drive.");
            var path = NoteFile.SafePath(root, target[root.Length..].Replace('\\', '/'));
            if (!File.Exists(path)) throw new FileNotFoundException();
            ExplorerShell.Open(path);
        }
        else
        {
            Process.Start(new ProcessStartInfo { FileName = target, UseShellExecute = true });
        }
    }
}
