using System.Windows;
using System.Windows.Automation;
using System.Windows.Automation.Peers;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Media;
using System.Windows.Threading;

namespace CaptureApp.Overlay;

internal sealed record ReviewRow(Guid Id, string SourceKey, string Title, string? Detail, string Time,
    string Excerpt, string? Thought, Func<CancellationToken, Task<ImageSource?>>? Image, string? SourceLabel,
    string? Target, Action? OpenSource, Action? EditThought);

internal sealed class SessionReviewView : OverlaySurface
{
    private const double HeaderHeight = 74;
    private readonly TextBlock title = Ui.Text("Session review", "Input", accessible: true);
    private readonly TextBlock context;
    private readonly string folder;
    private readonly Button updateNotice;
    private readonly Button bySource, byTime;
    private readonly ScrollViewer scroll = new()
    {
        HorizontalScrollBarVisibility = ScrollBarVisibility.Disabled,
        VerticalScrollBarVisibility = ScrollBarVisibility.Auto
    };
    private readonly StackPanel document = new();
    private sealed record EntryState(ReviewRow Row, EntryBorder Frame, string Breadcrumb);
    private sealed class EntryBorder : Border
    {
        internal TextBlock? Heading { get; init; }
        protected override AutomationPeer OnCreateAutomationPeer() => new EntryPeer(this);

        // An inactive review can be clicked to resume keyboard navigation. Buttons handle their own clicks.
        protected override void OnMouseLeftButtonDown(MouseButtonEventArgs e)
        {
            base.OnMouseLeftButtonDown(e);
            if (!e.Handled && Window.GetWindow(this) is OverlayWindow window) window.ActivateForTyping(this);
        }
    }
    private sealed class EntryPeer(FrameworkElement owner) : FrameworkElementAutomationPeer(owner)
    {
        protected override AutomationControlType GetAutomationControlTypeCore() => AutomationControlType.ListItem;
    }
    private sealed class PreviewState(Grid frame, Func<CancellationToken, Task<ImageSource?>> load)
    {
        internal Grid Frame { get; } = frame;
        internal Func<CancellationToken, Task<ImageSource?>> Load { get; } = load;
        internal CancellationTokenSource? Request { get; set; }
        internal bool Active { get; set; }
    }
    private readonly List<EntryState> rendered = [];
    private readonly List<PreviewState> previews = [];
    private readonly HashSet<PreviewState> activePreviews = [];
    private bool rendering;
    private Func<bool, IEnumerable<ReviewRow>>? rows;
    private bool grouped = true;
    private Guid? target;

    internal SessionReviewView(Size size, string folder) : base(size.Width, size.Height)
    {
        this.folder = folder;
        var header = new DockPanel { Margin = new Thickness(18, 0, 14, 0) };
        bySource = ButtonFor("By source", () => SetGrouping(true));
        byTime = ButtonFor("By time", () => SetGrouping(false));
        var close = ButtonFor("Close session review", () => (Window.GetWindow(this) as OverlayWindow)?.Dismiss());
        close.Content = Ui.Icon("xmark", "Secondary", Tokens.QuickSymbolSize);
        close.ToolTip = "Close session review (Esc)";
        close.VerticalAlignment = VerticalAlignment.Center;
        close.Margin = new Thickness(8, 0, 0, 0);
        DockPanel.SetDock(close, Dock.Right);
        header.Children.Add(close);
        var switcher = new Border
        {
            CornerRadius = new CornerRadius(Tokens.SelectedRadius), Padding = new Thickness(3),
            VerticalAlignment = VerticalAlignment.Center,
            Child = new StackPanel { Orientation = Orientation.Horizontal, Children = { bySource, byTime } }
        };
        switcher.SetResourceReference(Border.BackgroundProperty, "QuickClusterFill");
        DockPanel.SetDock(switcher, Dock.Right);
        header.Children.Add(switcher);
        updateNotice = ButtonFor("Refresh session review", () => RefreshRequested?.Invoke());
        updateNotice.Visibility = Visibility.Collapsed;
        updateNotice.ToolTip = "Refresh session review (Ctrl+R)";
        AutomationProperties.SetHelpText(updateNotice, "Refresh session review (Ctrl+R)");
        updateNotice.VerticalAlignment = VerticalAlignment.Center;
        AutomationProperties.SetLiveSetting(updateNotice, AutomationLiveSetting.Polite);
        DockPanel.SetDock(updateNotice, Dock.Right);
        header.Children.Add(updateNotice);
        title.FontWeight = FontWeights.SemiBold;
        context = Ui.Text(folder, "Meta", "Secondary", accessible: true);
        context.TextTrimming = TextTrimming.CharacterEllipsis;
        context.ToolTip = folder;
        header.Children.Add(new StackPanel { VerticalAlignment = VerticalAlignment.Center, Margin = new Thickness(0, 0, 12, 0),
            Children = { context, title } });
        Ui.Place(Body, header, 0, 0, Width - header.Margin.Left - header.Margin.Right, HeaderHeight);
        Ui.Place(Body, Ui.Separator(), 1, HeaderHeight, Width - 2, Tokens.BorderWidth);
        scroll.Content = document;
        Ui.Place(Body, scroll, 2, HeaderHeight + 1, Width - 4, Height - HeaderHeight - 12);
        scroll.ScrollChanged += (_, _) => UpdateViewport();
        Loaded += (_, _) => UpdateViewport();
        Unloaded += (_, _) => ClearPreviews();
        PreviewKeyDown += (_, e) =>
        {
            var key = e.Key == Key.System ? e.SystemKey : e.Key;
            if (key == Key.R && Keyboard.Modifiers == ModifierKeys.Control)
                RefreshRequested?.Invoke();
            else if (key is Key.Down or Key.Up && Keyboard.Modifiers == ModifierKeys.Alt)
                NavigateCapture(key == Key.Down ? 1 : -1);
            else if (key == Key.PageDown) scroll.PageDown();
            else if (key == Key.PageUp) scroll.PageUp();
            else if (key == Key.Home) scroll.ScrollToTop();
            else if (key == Key.End) scroll.ScrollToBottom();
            else return;
            e.Handled = true;
        };
        ShowMessage("Reading session…");
    }

    internal IInputElement FocusTarget => scroll;
    internal Action? RefreshRequested { get; set; }

    internal void SetUpdateNotice(string? message)
    {
        if (updateNotice.Visibility == Visibility.Visible && Equals(AutomationProperties.GetName(updateNotice), message)) return;
        if (message is null && updateNotice.IsKeyboardFocused) Keyboard.Focus(scroll);
        updateNotice.Content = message is null ? null : message + " ↻";
        updateNotice.Visibility = message is null ? Visibility.Collapsed : Visibility.Visible;
        AutomationProperties.SetName(updateNotice, message ?? "Refresh session review");
        if (message is not null)
            UIElementAutomationPeer.FromElement(updateNotice)?.RaiseAutomationEvent(AutomationEvents.LiveRegionChanged);
    }

    internal void ShowMessage(string message)
    {
        rows = null;
        byTime.IsEnabled = bySource.IsEnabled = false;
        ClearPreviews();
        previews.Clear();
        rendered.Clear();
        context.Text = folder;
        document.Children.Clear();
        document.Children.Add(Message(message));
    }

    internal void Update(string name, Func<bool, IEnumerable<ReviewRow>> entries, Guid? selected, bool preservePosition = false)
    {
        var anchor = preservePosition ? CurrentAnchor() : null;
        title.Text = name;
        title.ToolTip = name;
        rows = entries;
        target = selected;
        byTime.IsEnabled = bySource.IsEnabled = true;
        Render(anchor);
    }

    private void SetGrouping(bool value)
    {
        if (grouped == value) return;
        var anchor = CurrentAnchor();
        grouped = value;
        Render(anchor);
    }

    private void Render((Guid Id, double Offset)? anchor)
    {
        if (rows is null) return;
        MarkSelected(bySource, grouped);
        MarkSelected(byTime, !grouped);
        var focused = rendered.FirstOrDefault(entry => entry.Frame.IsKeyboardFocusWithin);
        var focusInScroll = scroll.IsKeyboardFocusWithin;
        rendering = true;
        ClearPreviews();
        previews.Clear();
        rendered.Clear();
        document.Children.Clear();
        string? previous = null;
        string breadcrumb = folder;
        Border? selected = null;
        foreach (var row in rows(grouped))
        {
            var startsGroup = !grouped || row.SourceKey != previous;
            if (startsGroup)
            {
                var source = row.Detail is { Length: > 0 } detail ? row.Title + " · " + detail : row.Title;
                breadcrumb = source + " · " + folder;
            }
            if (previous is not null)
            {
                var separator = Ui.Separator();
                separator.Height = 1;
                if (!startsGroup) separator.Margin = new Thickness(18, 0, 18, 0);
                document.Children.Add(separator);
            }
            var item = Entry(row, startsGroup);
            rendered.Add(new EntryState(row, item, breadcrumb));
            if (row.Id == target)
            {
                selected = item;
                item.SetResourceReference(Border.BackgroundProperty, "QuickClusterFill");
                item.SetResourceReference(Border.BorderBrushProperty, "SelectedFill");
                AutomationProperties.SetItemStatus(item, "Selected");
            }
            document.Children.Add(item);
            previous = row.SourceKey;
        }
        if (target.HasValue && selected is null)
            document.Children.Insert(0, Message("That capture is no longer in this session."));
        else if (previous is null) document.Children.Add(Message("No captures in this session yet."));
        scroll.UpdateLayout();
        if (focusInScroll)
        {
            IInputElement? restore = focused is null ? null : rendered.FirstOrDefault(entry => entry.Row.Id == focused.Row.Id)?.Frame;
            if (!anchor.HasValue) restore ??= selected;
            Keyboard.Focus(restore ?? scroll);
        }
        var offset = selected is null ? 0 : Top(selected);
        if (anchor is { } position)
        {
            var anchored = rendered.FirstOrDefault(entry => entry.Row.Id == position.Id);
            offset = anchored is null ? scroll.VerticalOffset
                : Top(anchored.Frame) + Math.Min(position.Offset, Math.Max(0, anchored.Frame.ActualHeight - 1));
        }
        scroll.ScrollToVerticalOffset(offset);
        scroll.UpdateLayout();
        rendering = false;
        UpdateViewport();
        Dispatcher.BeginInvoke(DispatcherPriority.Loaded, UpdateViewport);
    }

    private static void MarkSelected(Button button, bool selected)
    {
        button.SetResourceReference(Button.BackgroundProperty, selected ? "CardFill" : "Transparent");
        button.SetResourceReference(Button.BorderBrushProperty, selected ? "CardBorder" : "Transparent");
        AutomationProperties.SetItemStatus(button, selected ? "Selected" : "");
    }

    private EntryBorder Entry(ReviewRow row, bool startsGroup)
    {
        var content = new StackPanel();
        TextBlock? heading = null;
        if (startsGroup)
        {
            heading = Paragraph(row.Title, "Title");
            heading.FontSize = 14;
            if (row.Detail is { } detail)
            {
                var hint = new System.Windows.Documents.Run("   " + detail) { FontSize = 12, FontWeight = FontWeights.Normal };
                hint.SetResourceReference(System.Windows.Documents.TextElement.ForegroundProperty, "Secondary");
                heading.Inlines.Add(hint);
            }
            content.Children.Add(heading);
        }
        var time = Ui.Text(row.Time, "Meta", "Secondary", accessible: true);
        time.Margin = new Thickness(0, startsGroup ? 9 : 0, 0, 6);
        content.Children.Add(time);
        if (row.Image is { } load)
        {
            var frame = new Grid { Height = 240 };
            frame.Children.Add(Message("Loading image…"));
            previews.Add(new PreviewState(frame, load));
            content.Children.Add(frame);
        }
        else content.Children.Add(Paragraph(row.Excerpt, "Message"));
        if (row.Thought is { } thought)
        {
            var note = new Border
            {
                Margin = new Thickness(0, 8, 0, 0), Padding = new Thickness(10, 7, 10, 7),
                CornerRadius = new CornerRadius(Tokens.SelectedRadius),
                Child = new StackPanel { Children = { Paragraph("My thought", "Title", "Secondary"), Paragraph(thought, "Message") } }
            };
            note.SetResourceReference(Border.BackgroundProperty, "QuickClusterFill");
            content.Children.Add(note);
        }
        var actions = new WrapPanel { Margin = new Thickness(-5, 5, 0, 0) };
        if (row.SourceLabel is { } label)
        {
            if (row.OpenSource is { } open)
            {
                var button = ButtonFor(label, open, isLink: true);
                button.Content = label + " ↗";
                button.ToolTip = row.Target;
                AutomationProperties.SetHelpText(button, row.Target);
                actions.Children.Add(button);
            }
            else actions.Children.Add(new Border { Padding = new Thickness(5, 3, 8, 3),
                Child = Ui.Text(label, "Meta", "Secondary", accessible: true) });
        }
        if (row.EditThought is { } edit)
            actions.Children.Add(ButtonFor(row.Thought is null ? "Add a thought" : "Edit thought", edit, isLink: true));
        if (actions.Children.Count > 0) content.Children.Add(actions);
        var entry = new EntryBorder { Tag = row.Id, Heading = heading, Focusable = true,
            BorderThickness = new Thickness(3, 0, 0, 0), Padding = new Thickness(15, 13, 18, 10), Child = content };
        KeyboardNavigation.SetIsTabStop(entry, false);
        AutomationProperties.SetName(entry, row.Title + ", " + row.Time);
        AutomationProperties.SetHelpText(entry, "Use Alt+Up and Alt+Down to move between captures.");
        entry.IsKeyboardFocusWithinChanged += (_, _) =>
        {
            if (entry.IsKeyboardFocusWithin || row.Id == target)
                entry.SetResourceReference(Border.BorderBrushProperty, "SelectedFill");
            else entry.ClearValue(Border.BorderBrushProperty);
        };
        return entry;
    }

    private double Top(FrameworkElement element) => element.TranslatePoint(new Point(), document).Y;

    // Entries and previews are in document order, so viewport queries need only a binary search
    // and the elements intersecting the viewport (plus overscan).
    private int FirstIntersecting<T>(IReadOnlyList<T> items, Func<T, FrameworkElement> element, double offset)
    {
        var low = 0;
        var high = items.Count;
        while (low < high)
        {
            var middle = low + (high - low) / 2;
            var frame = element(items[middle]);
            if (Top(frame) + frame.ActualHeight <= offset) low = middle + 1;
            else high = middle;
        }
        return low;
    }

    private (Guid Id, double Offset)? CurrentAnchor()
    {
        if (rendered.Count == 0 || !scroll.IsArrangeValid) return null;
        var index = FirstIntersecting(rendered, entry => entry.Frame, scroll.VerticalOffset);
        if (index == rendered.Count) index--;
        var entry = rendered[index];
        // Keep a visible search result in view. After the reader leaves it, anchor to the visible text.
        for (var i = index; target.HasValue && i < rendered.Count && Top(rendered[i].Frame) < scroll.VerticalOffset + scroll.ViewportHeight; i++)
        {
            if (rendered[i].Row.Id == target) { entry = rendered[i]; break; }
        }
        return (entry.Row.Id, scroll.VerticalOffset - Top(entry.Frame));
    }

    private void NavigateCapture(int direction)
    {
        if (rendered.Count == 0) return;
        var index = FirstIntersecting(rendered, entry => entry.Frame, scroll.VerticalOffset);
        for (var i = index; i < rendered.Count && Top(rendered[i].Frame) < scroll.VerticalOffset + scroll.ViewportHeight; i++)
        {
            if (rendered[i].Frame.IsKeyboardFocusWithin) { index = i; break; }
        }
        index = Math.Clamp(index + direction, 0, rendered.Count - 1);
        var frame = rendered[index].Frame;
        frame.BringIntoView();
        Keyboard.Focus(frame);
    }

    private void UpdateViewport()
    {
        if (rendering || !scroll.IsArrangeValid) return;
        var index = FirstIntersecting(rendered, entry => entry.Frame, scroll.VerticalOffset);
        if (index < rendered.Count)
        {
            var entry = rendered[index];
            var headerHidden = entry.Frame.Heading is not { } heading || Top(heading) + heading.ActualHeight <= scroll.VerticalOffset;
            context.Text = grouped && headerHidden ? entry.Breadcrumb : folder;
            context.ToolTip = context.Text;
        }
        else { context.Text = folder; context.ToolTip = folder; }

        if (!IsLoaded) return;
        var overscan = scroll.ViewportHeight;
        var start = Math.Max(0, scroll.VerticalOffset - overscan);
        var end = scroll.VerticalOffset + scroll.ViewportHeight + overscan;
        var needed = new HashSet<PreviewState>();
        for (var i = FirstIntersecting(previews, preview => preview.Frame, start); i < previews.Count; i++)
        {
            var preview = previews[i];
            if (Top(preview.Frame) > end) break;
            needed.Add(preview);
        }
        foreach (var preview in activePreviews.Except(needed).ToArray())
        {
            activePreviews.Remove(preview);
            ReleasePreview(preview);
        }
        foreach (var preview in needed)
        {
            if (!activePreviews.Add(preview)) continue;
            preview.Active = true;
            var request = new CancellationTokenSource();
            preview.Request = request;
            _ = LoadPreview(preview, request);
        }
    }

    private void ClearPreviews()
    {
        foreach (var preview in activePreviews) ReleasePreview(preview);
        activePreviews.Clear();
    }

    private static void ReleasePreview(PreviewState preview)
    {
        preview.Active = false;
        preview.Request?.Cancel();
        preview.Request = null;
        preview.Frame.Children.Clear();
        preview.Frame.Children.Add(Message("Loading image…"));
    }

    private async Task LoadPreview(PreviewState preview, CancellationTokenSource request)
    {
        try
        {
            var image = await preview.Load(request.Token);
            if (request.IsCancellationRequested || !preview.Active || preview.Request != request) return;
            preview.Frame.Children.Clear();
            if (image is null) preview.Frame.Children.Add(Message("Image unavailable"));
            else
            {
                var picture = new Image { Source = image, Stretch = Stretch.Uniform, HorizontalAlignment = HorizontalAlignment.Left };
                AutomationProperties.SetName(picture, "Captured image");
                preview.Frame.Children.Add(picture);
            }
        }
        catch (OperationCanceledException) when (request.IsCancellationRequested) { }
        catch (Exception)
        {
            if (!request.IsCancellationRequested && preview.Active && preview.Request == request)
            {
                preview.Frame.Children.Clear();
                preview.Frame.Children.Add(Message("Image unavailable"));
            }
        }
        finally
        {
            if (preview.Request == request) preview.Request = null;
            request.Dispose();
        }
    }

    private static TextBlock Message(string label)
    {
        var text = Paragraph(label, "Message", "Secondary");
        text.Margin = new Thickness(18, 20, 18, 20);
        text.TextAlignment = TextAlignment.Center;
        return text;
    }

    private static TextBlock Paragraph(string value, string style, string color = "TextPrimary")
    {
        var text = Ui.Text(value, style, color, accessible: true);
        text.TextWrapping = TextWrapping.Wrap;
        text.TextTrimming = TextTrimming.None;
        text.LineHeight = 20;
        return text;
    }

    private static Button ButtonFor(string label, Action action, bool isLink = false)
    {
        var button = new Button { Content = label };
        button.SetResourceReference(StyleProperty, "Overlay.ReviewButton");
        if (isLink)
        {
            button.Padding = new Thickness(4, 3, 4, 3);
            button.Margin = new Thickness(0, 0, 7, 0);
            button.SetResourceReference(Button.ForegroundProperty, "EditorLink");
        }
        AutomationProperties.SetName(button, label);
        button.Click += (_, _) => action();
        return button;
    }
}
