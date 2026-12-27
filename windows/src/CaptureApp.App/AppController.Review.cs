using System.Diagnostics;
using System.IO;
using System.Windows;
using System.Windows.Media;
using System.Windows.Media.Imaging;
using CaptureApp.AppCore;
using CaptureApp.AppCore.Shell;
using CaptureApp.Core;
using CaptureApp.Overlay;
using CaptureApp.Overlay.Interop;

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
            var sessionUrl = pipeline.Vault.UrlForRelativePath(path);
            var generation = 0;
            var changeGeneration = 0;
            SessionReview? displayed = null;
            var window = new OverlayWindow(view) { IsSticky = true, KeepsOpenOnHandoff = true };
            review = window;
            pipeline.Monitor.ChangeReceived += OnVaultChange;
            c.CaptureCommitted += OnCapture;
            window.Dismissed += _ =>
            {
                pipeline.Monitor.ChangeReceived -= OnVaultChange;
                c.CaptureCommitted -= OnCapture;
                if (review == window) review = null;
            };
            window.Present(true, view.FocusTarget);

            view.RefreshRequested = () => _ = Reload(target);
            bool Current(int request) => review == window && !c.IsTerminating && generation == request;

            void OnCapture(SavedCapture saved)
            {
                if (!string.Equals(saved.Destination.Url, sessionUrl, StringComparison.OrdinalIgnoreCase)) return;
                _ = dispatcher.InvokeAsync(() =>
                {
                    if (review != window || c.IsTerminating || displayed?.Find(saved.CaptureId) is not null) return;
                    ++changeGeneration;
                    view.SetUpdateNotice("New captures available");
                });
            }

            void OnVaultChange(VaultChange change)
            {
                if (change.NeedsFullSync || change.NotesChanged.Contains(path, StringComparer.OrdinalIgnoreCase))
                    _ = dispatcher.InvokeAsync(() => _ = CheckForChanges());
            }

            async Task CheckForChanges()
            {
                if (review != window || c.IsTerminating) return;
                var request = ++changeGeneration;
                if (displayed is not { } previous) return;
                string? notice;
                try
                {
                    notice = await Task.Run(() => SessionReview.Read(pipeline.Vault, path, pipeline.TimeZone)
                        .UpdateNoticeSince(previous));
                }
                catch (Exception) { notice = "Session unavailable"; }
                if (review == window && !c.IsTerminating && request == changeGeneration)
                    view.SetUpdateNotice(notice);
            }

            async Task Reload(Guid? selected, bool edit = false, ReviewLink? open = null)
            {
                if (review != window || c.IsTerminating) return;
                var request = ++generation;
                var beforeRead = changeGeneration;
                var thoughtRequest = edit ? Interlocked.Increment(ref latestThoughtRequest) : 0;
                SessionReview snapshot;
                try
                {
                    while (true)
                    {
                        snapshot = await Task.Run(() => SessionReview.Read(pipeline.Vault, path, pipeline.TimeZone));
                        if ((!edit && open is null) || !c.AcquisitionInProgress) break;
                        // Revalidate the link or thought after the region selector closes.
                        if (!await c.WaitForReviewActionAsync(() => Current(request))) return;
                    }
                }
                catch (Exception error)
                {
                    if (!Current(request)) return;
                    log.Error($"Reading session failed: {error.GetType().Name}");
                    if (displayed is null) view.ShowMessage("Couldn't read this session. Check that the Markdown file is still available.");
                    else view.SetUpdateNotice("Session unavailable");
                    return;
                }

                if (!Current(request)) return;
                var entry = selected is { } id ? snapshot.Find(id) : null;
                if (open is not null && entry?.Link == open)
                {
                    if (TryOpenReviewSource(open)) window.Dismiss(DismissReason.OpenExternal, false);
                    return;
                }

                if (open is not null && entry is not null)
                    ShowThoughtWarning("This source changed. Check it before opening.");
                if (selected.HasValue && entry is null && selected != target)
                    ShowThoughtWarning("That capture is no longer in this session.");
                if (edit && entry is { IsNote: false })
                {
                    if (!CanPresentThought(thoughtRequest)) return;
                    Func<Task<ImageSource?>>? image = entry.AssetPath is { } asset
                        ? () => LoadReviewImageAsync(asset, lifetime.Token) : null;
                    PresentThought(entry.Id, new(entry.Title, entry.Detail, image is null ? entry.Excerpt : null, image), entry.Thought,
                        ReviewDestination(path), savedStateLoaded: true, returnPanel: window,
                        refreshReview: () => _ = Reload(target), notePath: path, followIndex: false);
                    return;
                }

                var zone = pipeline.TimeZone;
                var dates = snapshot.ByTime.Select(item => TimeZoneInfo.ConvertTime(item.CreatedAt, zone).Date).Distinct().Take(2);
                var stamp = dates.Count() > 1 ? "MMM d, yyyy · HH:mm" : "HH:mm";
                ReviewRow RowFor(ReviewEntry item) => new(item.Id, item.SourceKey, item.Title, item.Detail,
                    Strings.Stamp(item.CreatedAt, stamp, zone), item.Excerpt, item.Thought,
                    item.AssetPath is { } asset ? token => LoadReviewImageAsync(asset, token) : null,
                    item.Link?.Label, item.Link?.Target,
                    item.Link?.Target is null ? null : () => _ = Reload(item.Id, open: item.Link),
                    item.IsNote ? null : () => _ = Reload(item.Id, edit: true));
                // If a commit or watcher event raced the read, compare again with the newly displayed snapshot.
                var needsRecheck = beforeRead != changeGeneration;
                ++changeGeneration;
                view.SetUpdateNotice(null);
                view.Update(snapshot.Title, grouped => (grouped ? snapshot.BySource : snapshot.ByTime).Select(RowFor),
                    target, preservePosition: displayed is not null);
                displayed = snapshot;
                if (needsRecheck) _ = CheckForChanges();
            }

            await Reload(target);
        });
    }

    // The composer retains destinations for drafts, so keep the window and snapshot out of this closure.
    private Func<Task<string>> ReviewDestination(string path) => () => Task.FromResult(pipeline.Vault.ManagedUrl(path));

    // Limit in-flight decodes too, including work already started before a fast scroll.
    private static readonly SemaphoreSlim ReviewDecodes = new(2);

    private async Task<ImageSource?> LoadReviewImageAsync(string asset, CancellationToken token)
    {
        try
        {
            await ReviewDecodes.WaitAsync(token).ConfigureAwait(false);
            try
            {
                return await Task.Run(() =>
                {
                    var bytes = pipeline.AssetData(asset);
                    token.ThrowIfCancellationRequested();
                    return DecodeReviewImage(bytes);
                }, token).ConfigureAwait(false);
            }
            finally { ReviewDecodes.Release(); }
        }
        catch (Exception) { return null; } // A missing or unreadable screenshot leaves its thought available.
    }

    internal static BitmapSource DecodeReviewImage(byte[] bytes)
    {
        const int limit = 1200;
        using var stream = new MemoryStream(bytes, writable: false);
        var frame = BitmapDecoder.Create(stream, BitmapCreateOptions.DelayCreation, BitmapCacheOption.None).Frames[0];
        var width = frame.PixelWidth;
        var height = frame.PixelHeight;
        stream.Position = 0;
        var image = new BitmapImage();
        image.BeginInit();
        image.CacheOption = BitmapCacheOption.OnLoad;
        if (width >= height && width > limit) image.DecodePixelWidth = limit;
        else if (height > limit) image.DecodePixelHeight = limit;
        image.StreamSource = stream;
        image.EndInit();
        image.Freeze();
        return image;
    }

    internal bool TryOpenReviewSource(ReviewLink link)
    {
        try
        {
            OpenReviewSource(link);
            return true;
        }
        catch (Exception error)
        {
            log.Error($"Opening review source failed: {error.GetType().Name}");
            // Coordinator.Report commits a staged capture before presenting the warning.
            ShowThoughtWarning("Couldn't open that source");
            return false;
        }
    }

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
            ReviewPdf.Open(path, link.Page);
        }
        else
        {
            Process.Start(new ProcessStartInfo { FileName = target, UseShellExecute = true });
        }
    }
}
