using System.Windows;
using System.Windows.Automation;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Media;
using System.Windows.Media.Animation;

namespace CaptureApp.Overlay;

public sealed class SearchPanelView : OverlaySurface, IDisposable
{
    public TextBox Field { get; } = new();
    private readonly Grid fieldHost;
    private readonly ScrollViewer scroll = new() { HorizontalScrollBarVisibility = ScrollBarVisibility.Disabled, VerticalScrollBarVisibility = ScrollBarVisibility.Auto };
    private readonly TextBlock spinner = Ui.Icon("arrow.triangle.2.circlepath", "Secondary", Tokens.SpinnerSize);
    private readonly RotateTransform rotation = new();
    private readonly List<ChoiceRowView> resultRows = [];
    private readonly List<(string Id, SearchRowKind Kind, double Top, bool CanReview)> resultInfo = [];
    private string? firstClickId;
    private CancellationTokenSource? thumbnails;
    private ChoiceRowView? selectedRow;
    private WrapPanel? footer;
    private KeycapView? thoughtHint, reviewHint;
    private double baseHeight;
    private bool loading;
    public event Action<int>? Selected;
    public event Action<int>? Primary;
    private readonly bool hasThought;
    public SearchPanelView(string query = "", bool hasThought = false) : base(Tokens.SearchWidth, Tokens.Padding * 2 + Tokens.SearchFieldHeight)
    {
        this.hasThought = hasThought;
        fieldHost = Ui.Field(Field, "Search notes"); Field.Text = query;
        spinner.RenderTransformOrigin = new Point(Tokens.Center, Tokens.Center); spinner.RenderTransform = rotation;
        AutomationProperties.SetName(spinner, "Searching");
        PreviewMouseLeftButtonDown += (_, e) => { if (e.ClickCount == 1) firstClickId = null; };
        Update([], null);
    }
    public void SetLoading(bool value, bool animate = true)
    {
        loading = value; spinner.Visibility = value ? Visibility.Visible : Visibility.Collapsed;
        if (value && animate && SystemParameters.ClientAreaAnimation) rotation.BeginAnimation(RotateTransform.AngleProperty, new DoubleAnimation(Tokens.Zero, Tokens.FullRotation, TimeSpan.FromSeconds(Tokens.SpinnerRotationSeconds)) { RepeatBehavior = RepeatBehavior.Forever });
        else rotation.BeginAnimation(RotateTransform.AngleProperty, null);
    }
    public void Select(int? value)
    {
        var next = value is { } index && index >= 0 && index < resultRows.Count ? resultRows[index] : null;
        if (selectedRow != next)
        {
            selectedRow?.SetSearchSelected(false);
            next?.SetSearchSelected(true);
            selectedRow = next;
        }
        UpdateActionHints(value);
        ScrollToSelection();
    }
    private void ScrollToSelection()
    {
        if (selectedRow is null) return;
        if (selectedRow == resultRows[0]) scroll.ScrollToTop();
        else selectedRow.BringIntoView();
    }
    public void Update(IReadOnlyList<SearchSection> value, int? selected)
        => Update(value, selected, refinement: false, navigated: false);

    internal void Update(IReadOnlyList<SearchSection> value, int? selected, bool refinement, bool navigated)
    {
        var anchor = refinement ? CaptureAnchor(value, navigated) : null;
        if (!refinement) firstClickId = null;
        thumbnails?.Cancel(); thumbnails?.Dispose(); thumbnails = new CancellationTokenSource();
        Rebuild(value, selected, anchor);
    }
    private readonly record struct ScrollAnchor(string? Id, double Offset);
    private ScrollAnchor? CaptureAnchor(IReadOnlyList<SearchSection> sections, bool navigated)
    {
        var offset = scroll.VerticalOffset;
        if (offset <= 0) return null;
        var surviving = sections.SelectMany(section => section.Rows).Select(row => row.Id).ToHashSet();
        // Prefer a visible user selection, then the first visible hit that survives the cap.
        var anchor = new ScrollAnchor(null, offset);
        for (var i = 0; i < resultRows.Count; i++)
        {
            var (id, _, top, _) = resultInfo[i];
            if (top >= offset + scroll.ViewportHeight) break;
            if (top + Tokens.ResultHeight <= offset || !surviving.Contains(id)) continue;
            var preferred = navigated && resultRows[i] == selectedRow;
            if (anchor.Id is null || preferred) anchor = new ScrollAnchor(id, offset - top);
            if (preferred || !navigated) break;
        }
        return anchor;
    }
    public async Task WaitForThumbnailsAsync()
    {
        await Task.WhenAll(thumbnailTasks);
    }
    private readonly List<Task> thumbnailTasks = [];
    private void Rebuild(IReadOnlyList<SearchSection> sections, int? selected, ScrollAnchor? anchor)
    {
        resultRows.Clear();
        resultInfo.Clear();
        selectedRow = null;
        thumbnailTasks.Clear(); Body.Children.Clear();
        var width = Width - Tokens.Padding * 2;
        var remaining = Tokens.MaxResults; var listHeight = Tokens.Zero;
        foreach (var section in sections.Where(s => s.Rows.Count > 0))
        {
            if (remaining == 0) break;
            var count = Math.Min(remaining, section.Rows.Count); remaining -= count;
            listHeight += Tokens.HeaderHeight + count * Tokens.ResultHeight;
        }
        if (listHeight == 0) listHeight = Tokens.NoResultsHeight;
        baseHeight = Tokens.Padding * 2 + Tokens.SearchFieldHeight + Tokens.BorderWidth * 2 + listHeight + Tokens.FooterHeight;
        Height = baseHeight;
        Ui.Place(Body, Ui.Icon("magnifyingglass"), Tokens.Padding, Tokens.Padding + (Tokens.SearchFieldHeight - Tokens.IconSize) / 2, Tokens.IconSize, Tokens.IconSize);
        var fieldX = Tokens.Padding + Tokens.IconSize + Tokens.IconGap;
        Ui.Place(Body, fieldHost, fieldX, Tokens.Padding, Width - fieldX - Tokens.Padding - Tokens.SpinnerSize - Tokens.IconGap, Tokens.SearchFieldHeight);
        Ui.Place(Body, spinner, Width - Tokens.Padding - Tokens.SpinnerSize, Tokens.Padding + (Tokens.SearchFieldHeight - Tokens.SpinnerSize) / 2, Tokens.SpinnerSize, Tokens.SpinnerSize);
        SetLoading(loading);
        double top = Tokens.Padding + Tokens.SearchFieldHeight;
        Ui.Place(Body, Ui.Separator(), Tokens.Padding, top, width, Tokens.BorderWidth);
        top += Tokens.BorderWidth;
        var document = new StackPanel();
        var documentTop = Tokens.Zero;
        foreach (var section in sections.Where(s => s.Rows.Count > 0))
        {
            var header = Ui.Text(section.Title.ToUpperInvariant(), "Header", "Secondary");
            header.Margin = new Thickness(Tokens.RowInset, Tokens.Zero, Tokens.RowInset, Tokens.Zero);
            document.Children.Add(new Grid { Height = Tokens.HeaderHeight, Children = { header } });
            documentTop += Tokens.HeaderHeight;
            foreach (var model in section.Rows)
            {
                var rowIndex = resultRows.Count;
                var row = new ChoiceRowView(model, selected == rowIndex) { Height = Tokens.ResultHeight };
                row.Click += (_, _) =>
                {
                    firstClickId = model.Id;
                    Selected?.Invoke(rowIndex);
                };
                row.MouseDoubleClick += (_, e) =>
                {
                    e.Handled = true;
                    var sameHit = firstClickId == model.Id;
                    firstClickId = null;
                    if (sameHit && e.ChangedButton == MouseButton.Left) Primary?.Invoke(rowIndex);
                };
                document.Children.Add(row);
                resultRows.Add(row);
                resultInfo.Add((model.Id, model.Kind, documentTop, model.Review is not null));
                documentTop += Tokens.ResultHeight;
                if (selected == rowIndex) selectedRow = row;
                if (model.ThumbnailLoader is { } loader && row.Thumbnail is { } image && thumbnails is not null)
                    thumbnailTasks.Add(LoadThumbnail(loader, image, thumbnails.Token));
            }
        }
        if (resultRows.Count > 0)
        {
            scroll.Content = document;
            Ui.Place(Body, scroll, Tokens.Padding, top, width, listHeight);
            if (anchor is { } saved)
            {
                scroll.UpdateLayout();
                var index = resultInfo.FindIndex(info => info.Id == saved.Id);
                var rowTop = index < 0 ? 0 : resultInfo[index].Top;
                scroll.ScrollToVerticalOffset(rowTop + saved.Offset);
            }
            else if (selectedRow is not null) { scroll.UpdateLayout(); ScrollToSelection(); }
        }
        else
        {
            scroll.Content = null;
            var message = Ui.Text(sections.Select(s => s.ErrorMessage).FirstOrDefault(s => s is not null) ?? $"No matches for “{Field.Text}”", "Message", "Secondary", accessible: true);
            message.TextAlignment = TextAlignment.Center;
            AutomationProperties.SetName(message, message.Text);
            Ui.Place(Body, message, Tokens.Padding, top + (listHeight - Tokens.TitleLineHeight) / 2, width, Tokens.TitleLineHeight);
        }
        top += listHeight;
        Ui.Place(Body, Ui.Separator(), Tokens.Padding, top, width, Tokens.BorderWidth);
        footer = new WrapPanel { Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };
        thoughtHint = reviewHint = null;
        var hints = new List<(string, string)> { ("Enter", "Copy"), ("Ctrl+Enter", "Open"), ("Alt+Enter", "Show in File Explorer") };
        hints.Add(("Esc", "Close"));
        foreach (var (key, label) in hints)
        {
            var hint = new KeycapView(key, label) { Margin = new Thickness(Tokens.Zero, Tokens.Zero, Tokens.FooterHintGap, Tokens.Zero) }; footer.Children.Add(hint);
        }
        Ui.Place(Body, footer, Tokens.Padding, top + Tokens.BorderWidth, width, Tokens.FooterHeight);
        UpdateActionHints(selected);
    }
    private void UpdateActionHints(int? selection)
    {
        if (footer is null) return;
        var index = selection ?? -1;
        var valid = index >= 0 && index < resultInfo.Count;
        var thought = valid && hasThought && resultInfo[index].Kind is SearchRowKind.Text or SearchRowKind.Image;
        var review = valid && resultInfo[index].CanReview;
        if (thought == (thoughtHint is not null) && review == (reviewHint is not null)) return;
        if (thoughtHint is not null) footer.Children.Remove(thoughtHint);
        if (reviewHint is not null) footer.Children.Remove(reviewHint);
        KeycapView Add(string key, string label)
        {
            var hint = new KeycapView(key, label) { Margin = new Thickness(0, 0, Tokens.FooterHintGap, 0) };
            footer.Children.Insert(footer.Children.Count - 1, hint);
            return hint;
        }
        thoughtHint = thought ? Add("Shift+Enter", "Thought") : null;
        reviewHint = review ? Add("Ctrl+R", "Review") : null;
        footer.Height = thought || review ? Tokens.FooterHeight * 2 : Tokens.FooterHeight;
        Height = baseHeight + (thought || review ? Tokens.FooterHeight : Tokens.Zero);
    }
    private static async Task LoadThumbnail(Func<CancellationToken, Task<ImageSource?>> loader, Image image, CancellationToken token)
    {
        try { var result = await loader(token); if (!token.IsCancellationRequested) image.Source = result; }
        catch (OperationCanceledException) when (token.IsCancellationRequested) { }
        catch (Exception) { /* A failed thumbnail leaves the placeholder; the result remains usable. */ }
    }
    public void Dispose() { thumbnails?.Cancel(); thumbnails?.Dispose(); thumbnails = null; SetLoading(false); thumbnailTasks.Clear(); }
}
internal delegate Task<bool> PublishSearchResults(IReadOnlyList<SearchSection> sections, bool refinement, Action commit);

public sealed class SearchPanelController
{
    private OverlayWindow? panel;
    private SearchPanelView? view;
    private SearchActions? actions;
    private Func<string, PublishSearchResults, CancellationToken, Task>? provider;
    private bool navigated;
    private CancellationTokenSource? query;
    private IReadOnlyList<SearchRow> rows = [];
    private int? selection;
    private int generation;
    private Action? pendingAction;
    internal SearchPanelView? ViewForChecks => view;
    public bool IsVisible => panel?.IsVisible == true;
    public void Present(Func<string, CancellationToken, Task<IReadOnlyList<SearchSection>>> provider, SearchActions actions, bool typingNeeded = true)
    {
        PresentProgressive(async (text, publish, token) =>
        {
            var result = await provider(text, token);
            await publish(result, false, () => { });
        }, actions, typingNeeded);
    }

    internal void PresentProgressive(
        Func<string, PublishSearchResults, CancellationToken, Task> provider,
        SearchActions actions, bool typingNeeded = true)
    {
        panel?.Dismiss(DismissReason.Replaced, false);
        this.provider = provider; this.actions = actions; rows = []; selection = null; pendingAction = null;
        var content = new SearchPanelView(hasThought: actions.Thought is not null); view = content;
        var window = new OverlayWindow(content); panel = window;
        content.Field.TextChanged += (_, _) => Schedule(true);
        content.Selected += Select;
        content.Primary += index => Perform(index, SearchAction.Primary);
        window.PreviewKeyDown += HandleKey;
        window.Dismissed += _ => CancelQuery();
        window.Closed += (_, _) =>
        {
            content.Dispose();
            if (panel != window) return;
            CancelQuery();
            var close = this.actions?.OnClose; var action = pendingAction;
            panel = null; view = null; this.provider = null; this.actions = null; rows = []; selection = null; pendingAction = null;
            close?.Invoke(); action?.Invoke();
        };
        window.Present(typingNeeded, content.Field); Schedule(false);
    }
    private void CancelQuery() { generation++; query?.Cancel(); query?.Dispose(); query = null; }
    private void Schedule(bool debounce)
    {
        CancelQuery(); query = new CancellationTokenSource(); navigated = false;
        view?.SetLoading(false);
        _ = RunQuery(debounce, generation, query.Token);
    }
    private async Task RunQuery(bool debounce, int version, CancellationToken token)
    {
        var currentProvider = provider;
        if (currentProvider is null || view is null) return;
        var dispatcher = view.Dispatcher;
        var text = view.Field.Text;
        try
        {
            if (debounce) await Task.Delay(Tokens.QueryDebounceMilliseconds, token);
            using var spinner = CancellationTokenSource.CreateLinkedTokenSource(token);
            var loadingTask = DelayedLoading(version, spinner.Token);
            async Task<bool> Publish(IReadOnlyList<SearchSection> result, bool refinement, Action commit)
            {
                return await dispatcher.InvokeAsync(() =>
                {
                    if (token.IsCancellationRequested || version != generation || view is null) return false;
                    var updated = result.SelectMany(section => section.Rows).ToArray();
                    if (!SelectAfterRefresh(rows, selection, navigated && refinement, updated, out var next)) return false;
                    commit();
                    if (!refinement) navigated = false;
                    spinner.Cancel();
                    view.SetLoading(false); rows = updated; selection = next;
                    view.Update(result, selection, refinement, navigated); panel?.ResizeVisible(view.SurfaceSize);
                    return true;
                });
            }
            try { await currentProvider(text, Publish, token); }
            catch (OperationCanceledException) when (token.IsCancellationRequested) { return; }
            catch (Exception) { await Publish([new SearchSection("", [], "Search unavailable. Try again.")], false, () => { }); }
            finally { spinner.Cancel(); await loadingTask; }
        }
        catch (OperationCanceledException) when (token.IsCancellationRequested) { }
    }
    internal static bool SelectAfterRefresh(IReadOnlyList<SearchRow> previous, int? selected, bool preserve,
        IReadOnlyList<SearchRow> updated, out int? next)
    {
        next = updated.Count == 0 ? null : 0;
        if (!preserve || selected is not { } oldIndex || oldIndex < 0 || oldIndex >= previous.Count) return true;
        var id = previous[oldIndex].Id;
        for (var i = 0; i < updated.Count; i++)
        {
            if (updated[i].Id == id) { next = i; return true; }
        }
        return false;
    }
    private async Task DelayedLoading(int version, CancellationToken token)
    {
        try
        {
            await Task.Delay(Tokens.LoadingDelayMilliseconds, token);
            if (!token.IsCancellationRequested && version == generation) view?.SetLoading(true);
        }
        catch (OperationCanceledException) when (token.IsCancellationRequested) { }
    }
    private void Select(int index)
    {
        if (index < 0 || index >= rows.Count) return;
        selection = index;
        navigated = true;
        view?.Select(index);
        if (view is not null) panel?.ResizeVisible(view.SurfaceSize);
    }
    private void HandleKey(object sender, KeyEventArgs e)
    {
        var key = e.Key == Key.System ? e.SystemKey : e.Key;
        if (TryReview(key, Keyboard.Modifiers)) { e.Handled = true; return; }
        if (key == Key.Down || key == Key.Up) { if (rows.Count > 0) Select(Math.Clamp((selection ?? 0) + (key == Key.Down ? 1 : -1), 0, rows.Count - 1)); e.Handled = true; }
        if (key == Key.Enter) { if (selection is { } index) Perform(index, Keyboard.Modifiers.HasFlag(ModifierKeys.Control) ? SearchAction.Open : Keyboard.Modifiers.HasFlag(ModifierKeys.Alt) ? SearchAction.Reveal : Keyboard.Modifiers.HasFlag(ModifierKeys.Shift) ? SearchAction.Thought : SearchAction.Primary); e.Handled = true; }
    }
    internal bool TryReview(Key key, ModifierKeys modifiers)
    {
        if (key != Key.R || modifiers != ModifierKeys.Control || selection is not { } selected
            || rows[selected].Review is not { } review || panel is null) return false;
        pendingAction = review;
        panel.Dismiss();
        return true;
    }
    internal static SearchAction ResolveAction(SearchAction kind, SearchRow row, bool hasThought)
        => kind == SearchAction.Thought && (!hasThought || row.Kind is not (SearchRowKind.Text or SearchRowKind.Image))
            ? SearchAction.Primary : kind;
    internal void PerformForChecks(int index, SearchAction kind) => Perform(index, kind);
    private void Perform(int index, SearchAction kind)
    {
        if (index < 0 || index >= rows.Count || actions is null) return;
        var row = rows[index]; var handlers = actions;
        var resolved = ResolveAction(kind, row, handlers.Thought is not null);
        pendingAction = handlers.Freeze is { } freeze ? freeze(row, resolved) : () => { switch (resolved) { case SearchAction.Thought: handlers.Thought?.Invoke(row); break; case SearchAction.Open: handlers.Open(row); break; case SearchAction.Reveal: handlers.Reveal(row); break; default: handlers.Primary(row); break; } };
        panel?.Dismiss();
    }
    public void Dismiss(DismissReason reason = DismissReason.Explicit) => panel?.Dismiss(reason);
}
