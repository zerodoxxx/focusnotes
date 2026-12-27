using System.Windows;
using System.Windows.Automation;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Media;
using System.Windows.Threading;

namespace CaptureApp.Overlay;

internal sealed record ReviewRow(Guid Id, string SourceKey, string Title, string? Detail, string Time,
    string Excerpt, string? Thought, Func<Task<ImageSource?>>? Image, string? SourceLabel,
    string? Target, Action? OpenSource, Action? EditThought);

internal sealed class SessionReviewView : OverlaySurface
{
    private const double HeaderHeight = 74;
    private readonly TextBlock title = Ui.Text("Session review", "Input", accessible: true);
    private readonly Button bySource, byTime;
    private readonly ScrollViewer scroll = new()
    {
        HorizontalScrollBarVisibility = ScrollBarVisibility.Disabled,
        VerticalScrollBarVisibility = ScrollBarVisibility.Auto
    };
    private readonly StackPanel document = new();
    private readonly List<(Grid Frame, Func<Task<ImageSource?>> Load)> previews = [];
    private Func<bool, IEnumerable<ReviewRow>>? rows;
    private bool grouped = true;
    private Guid? target;

    internal SessionReviewView(Size size, string folder) : base(size.Width, size.Height)
    {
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
        title.FontWeight = FontWeights.SemiBold;
        var context = Ui.Text(folder, "Meta", "Secondary", accessible: true);
        context.ToolTip = folder;
        header.Children.Add(new StackPanel { VerticalAlignment = VerticalAlignment.Center, Margin = new Thickness(0, 0, 12, 0),
            Children = { context, title } });
        Ui.Place(Body, header, 0, 0, Width - header.Margin.Left - header.Margin.Right, HeaderHeight);
        Ui.Place(Body, Ui.Separator(), 1, HeaderHeight, Width - 2, Tokens.BorderWidth);
        scroll.Content = document;
        Ui.Place(Body, scroll, 2, HeaderHeight + 1, Width - 4, Height - HeaderHeight - 12);
        scroll.ScrollChanged += (_, _) => LoadVisiblePreviews();
        Loaded += (_, _) => LoadVisiblePreviews();
        PreviewKeyDown += (_, e) =>
        {
            if (e.Key == Key.PageDown) scroll.PageDown();
            else if (e.Key == Key.PageUp) scroll.PageUp();
            else if (e.Key == Key.Home) scroll.ScrollToTop();
            else if (e.Key == Key.End) scroll.ScrollToBottom();
            else return;
            e.Handled = true;
        };
        ShowMessage("Reading session…");
    }

    internal IInputElement FocusTarget => scroll;

    internal void ShowMessage(string message)
    {
        rows = null;
        byTime.IsEnabled = bySource.IsEnabled = false;
        previews.Clear();
        document.Children.Clear();
        document.Children.Add(Message(message));
    }

    internal void Update(string name, Func<bool, IEnumerable<ReviewRow>> entries, Guid? selected)
    {
        title.Text = name;
        title.ToolTip = name;
        rows = entries;
        target = selected;
        byTime.IsEnabled = bySource.IsEnabled = true;
        Render();
    }

    private void SetGrouping(bool value)
    {
        if (grouped == value) return;
        grouped = value;
        Render();
    }

    private void Render()
    {
        if (rows is null) return;
        MarkSelected(bySource, grouped);
        MarkSelected(byTime, !grouped);
        var focusEntry = scroll.IsKeyboardFocusWithin;
        previews.Clear();
        document.Children.Clear();
        string? previous = null;
        Border? selected = null;
        foreach (var row in rows(grouped))
        {
            var startsGroup = !grouped || row.SourceKey != previous;
            if (previous is not null)
            {
                var separator = Ui.Separator();
                separator.Height = 1;
                if (!startsGroup) separator.Margin = new Thickness(18, 0, 18, 0);
                document.Children.Add(separator);
            }
            var item = Entry(row, startsGroup);
            if (row.Id == target)
            {
                selected = item;
                item.SetResourceReference(Border.BackgroundProperty, "QuickClusterFill");
                item.SetResourceReference(Border.BorderBrushProperty, "SelectedFill");
                item.Focusable = true;
                KeyboardNavigation.SetIsTabStop(item, false);
                AutomationProperties.SetItemStatus(item, "Selected");
            }
            document.Children.Add(item);
            previous = row.SourceKey;
        }
        if (target.HasValue && selected is null)
            document.Children.Insert(0, Message("That capture is no longer in this session."));
        else if (previous is null) document.Children.Add(Message("No captures in this session yet."));
        scroll.UpdateLayout();
        if (focusEntry) Keyboard.Focus(selected ?? (IInputElement)scroll);
        scroll.ScrollToVerticalOffset(selected?.TranslatePoint(new Point(), document).Y ?? 0);
        Dispatcher.BeginInvoke(DispatcherPriority.Loaded, LoadVisiblePreviews);
    }

    private static void MarkSelected(Button button, bool selected)
    {
        button.SetResourceReference(Button.BackgroundProperty, selected ? "CardFill" : "Transparent");
        button.SetResourceReference(Button.BorderBrushProperty, selected ? "CardBorder" : "Transparent");
        AutomationProperties.SetItemStatus(button, selected ? "Selected" : "");
    }

    private Border Entry(ReviewRow row, bool startsGroup)
    {
        var content = new StackPanel();
        if (startsGroup)
        {
            var heading = Paragraph(row.Title, "Title");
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
            previews.Add((frame, load));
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
        return new Border { Tag = row.Id, BorderThickness = new Thickness(3, 0, 0, 0), Padding = new Thickness(15, 13, 18, 10), Child = content };
    }

    private void LoadVisiblePreviews()
    {
        if (!IsLoaded || !scroll.IsArrangeValid) return;
        foreach (var preview in previews.ToArray())
        {
            var top = preview.Frame.TranslatePoint(new Point(), scroll).Y;
            if (top > scroll.ViewportHeight || top + preview.Frame.Height < 0) continue;
            previews.Remove(preview);
            _ = LoadPreview(preview.Frame, preview.Load);
        }
    }

    private async Task LoadPreview(Grid frame, Func<Task<ImageSource?>> load)
    {
        var image = await load();
        if (!IsLoaded || !frame.IsDescendantOf(document)) return;
        frame.Children.Clear();
        if (image is null) frame.Children.Add(Message("Image unavailable"));
        else
        {
            var picture = new Image { Source = image, Stretch = Stretch.Uniform, HorizontalAlignment = HorizontalAlignment.Left };
            AutomationProperties.SetName(picture, "Captured image");
            frame.Children.Add(picture);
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
