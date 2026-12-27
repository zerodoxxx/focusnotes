using System.IO;
using System.Windows;
using System.Windows.Media;
using System.Windows.Media.Imaging;
using CaptureApp.AppCore;
using CaptureApp.AppCore.Shell;
using CaptureApp.Core;
using CaptureApp.Core.Index;
using CaptureApp.Overlay;
using CaptureApp.AppCore.Semantic;

namespace CaptureApp.App;

internal sealed partial class AppController
{
    private SearchPanelController? search;
    private readonly List<TaskCompletionSource> searchCloseWaiters = [];

    private void OpenSearch()
    {
        if (!RequireConsent()) { return; }
        Coordinator.Enqueue(async c =>
        {
            await c.SettleCapturesAsync();
            if (!await ClosePanelsAsync()) { return; }
            if (c.IsTerminating) { return; }
            if (!pipeline.Monitor.IsRunning) { _ = Task.Run(() => pipeline.SyncAsync()); }
            if (semantic is { } indexer) { _ = Task.Run(() => indexer.WarmAsync()); }
            var panel = new SearchPanelController();
            search = panel;
            Dictionary<string, SearchHit> hitsById = [];
            panel.PresentProgressive((query, publish, token) => Task.Run(async () =>
            {
                try
                {
                    var empty = string.IsNullOrWhiteSpace(query);
                    await ProgressiveSearch.RunAsync(query, pipeline.Index,
                        cancellation => semantic is { } indexer ? indexer.SearchAsync(query, null, cancellation) : Task.FromResult(SemanticHits.Empty),
                        (hits, refinement) =>
                        {
                            var snapshotHits = hits.ToDictionary(hit => hit.EmbeddingKey, StringComparer.Ordinal);
                            var rows = hits.Select(hit => Row(hit, hit.EmbeddingKey)).ToArray();
                            return publish([new SearchSection(empty ? Strings.RecentSection : Strings.ResultsSection, rows)],
                                refinement, () => hitsById = snapshotHits);
                        }, token);
                }
                catch (OperationCanceledException) when (token.IsCancellationRequested) { throw; }
                catch (Exception error)
                {
                    log.Error($"Search failed ({error.GetType().Name}): {error}");
                    await publish([new SearchSection(Strings.ResultsSection, [], Strings.SearchFailed)], false, () => hitsById = []);
                }
            }, token), new SearchActions(_ => { }, _ => { }, _ => { }, OnClose: () =>
            {
                search = null;
                var waiters = searchCloseWaiters.ToArray();
                searchCloseWaiters.Clear();
                foreach (var waiter in waiters) { waiter.TrySetResult(); }
            }, Freeze: (row, action) =>
            {
                var hit = hitsById.GetValueOrDefault(row.Id);
                if (hit is null) { return null; }
                // The full hit is captured now; later query results cannot change the action.
                return action switch
                {
                    SearchAction.Thought => hit.CaptureID is { } id && hit.BlockKind is BlockKind.Text or BlockKind.Image
                        ? () => _ = OpenThoughtAsync(hit, id) : null,
                    SearchAction.Primary => () => CopyHit(hit),
                    SearchAction.Open => () =>
                    {
                        try { OpenNote(pipeline.Vault.NoteLocation(hit.NotePath).Url); }
                        catch (Exception error) { Coordinator.Report(error, Strings.CouldNotOpenNote); }
                    },
                    _ => () =>
                    {
                        try { RevealNote(pipeline.Vault.NoteLocation(hit.NotePath).Url); }
                        catch (Exception error) { Coordinator.Report(error, Strings.CouldNotRevealNote); }
                    }
                };
            }, Thought: _ => { }));
        });
    }

    private SearchRow Row(SearchHit hit, string id)
    {
        var parts = new List<string>();
        if (hit.CreatedAt is { } date)
        {
            var today = TimeZoneInfo.ConvertTime(date, pipeline.TimeZone).Date == TimeZoneInfo.ConvertTime(DateTimeOffset.UtcNow, pipeline.TimeZone).Date;
            var pattern = today ? "HH:mm" : hit.BlockKind == BlockKind.Note ? "MMM d · HH:mm" : "MMM d";
            parts.Add(Strings.Stamp(date, pattern, pipeline.TimeZone));
        }

        if (!string.IsNullOrEmpty(hit.SourceApp)) { parts.Add(hit.SourceApp); }
        var kind = hit.BlockKind switch
        {
            BlockKind.Text => SearchRowKind.Text,
            BlockKind.Image => SearchRowKind.Image,
            _ => SearchRowKind.Note
        };
        Func<CancellationToken, Task<ImageSource?>>? loader = hit.AssetPath is { } asset ? token => LoadThumbnail(asset, token) : null;
        var matches = hit.SnippetMatches.Select(range =>
        {
            var (offset, length) = range.GetOffsetAndLength(hit.Snippet.Length);
            return new TextMatch(offset, length);
        }).ToArray();
        return new SearchRow(id, hit.Title, hit.Snippet, string.Join(" · ", parts), kind, SnippetMatches: matches, ThumbnailLoader: loader)
        {
            Review = SessionReview.Target(hit) is { } target ? () => OpenReview(hit.NotePath, target) : null
        };
    }

    private Task<ImageSource?> LoadThumbnail(string asset, CancellationToken token) => Task.Run<ImageSource?>(() =>
    {
        try
        {
            var data = pipeline.AssetData(asset);
            token.ThrowIfCancellationRequested();
            using var stream = new MemoryStream(data);
            var image = new BitmapImage();
            image.BeginInit();
            image.CacheOption = BitmapCacheOption.OnLoad;
            image.DecodePixelWidth = 72;
            image.StreamSource = stream;
            image.EndInit();
            image.Freeze();
            return image;
        }
        catch (Exception error) when (error is IOException or NotSupportedException or FileNotFoundException) { return null; }
    }, token);

    /// Text copies as text; images as PNG plus a bitmap, like the Mac's PNG and TIFF flavors.
    private void CopyHit(SearchHit hit)
    {
        Task.Run(() => hit.BlockKind == BlockKind.Image && hit.AssetPath is { } path ? pipeline.AssetData(path) : null).ContinueWith(task =>
        {
            try
            {
                var data = new DataObject();
                if (task.Result is { } png)
                {
                    data.SetData("PNG", new MemoryStream(png));
                    using var stream = new MemoryStream(png);
                    var bitmap = new BitmapImage();
                    bitmap.BeginInit();
                    bitmap.CacheOption = BitmapCacheOption.OnLoad;
                    bitmap.StreamSource = stream;
                    bitmap.EndInit();
                    data.SetImage(bitmap);
                }
                else
                {
                    data.SetText(hit.Body);
                }

                Clipboard.SetDataObject(data, true);
                Coordinator.ShowToast(new(AppToastStyle.Copied, Strings.Copied));
            }
            catch (Exception error) { Coordinator.Report(error.InnerException ?? error, Strings.CouldNotCopyCapture); }
        }, TaskScheduler.FromCurrentSynchronizationContext());
    }
}
