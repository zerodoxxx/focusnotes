using System.Windows;
using System.Windows.Automation;
using System.Windows.Controls;
using System.Windows.Controls.Primitives;
using System.Windows.Documents;
using System.Windows.Input;
using System.Windows.Media;
using CaptureApp.Overlay;
using Xunit;
using static CaptureApp.App.Tests.WpfTree;

namespace CaptureApp.App.Tests;

[Collection("WPF application")]
public sealed class SearchPanelTests(WpfApplication wpf)
{
    [Fact]
    public void ReviewHintTracksEligibleRowsIndependentlyOfThought()
    {
        wpf.OnSta(() =>
        {
            using var view = new SearchPanelView(hasThought: true);
            view.Resources.MergedDictionaries.Add(new ResourceDictionary
            {
                Source = new Uri("/CaptureApp.Overlay;component/Tokens.xaml", UriKind.Relative)
            });
            view.Update([new("Recent", [
                new SearchRow("capture", "Text") { Review = () => { } },
                new SearchRow("note", "Typed", Kind: SearchRowKind.Note) { Review = () => { } },
                new SearchRow("other", "Elsewhere")
            ])], 0);
            bool Has(string label) => Descendants(view).OfType<TextBlock>().Any(text => text.Text == label);
            Assert.True(Has("Thought") && Has("Ctrl+R") && Has("Review"));
            view.Select(1);
            Assert.True(Has("Review"));
            Assert.False(Has("Thought"));
            view.Select(2);
            Assert.False(Has("Review"));
            Assert.True(Has("Thought"));
        });
    }

    [Fact]
    public void SelectionUpdatesThoughtFooterAndKeepsRowsAndThumbnails()
    {
        wpf.OnSta(() =>
        {
            using var view = new SearchPanelView(hasThought: true);
            view.Resources.MergedDictionaries.Add(new ResourceDictionary
            {
                Source = new Uri("/CaptureApp.Overlay;component/Tokens.xaml", UriKind.Relative)
            });
            var thumbnail = new DrawingImage();
            var loads = 0;
            var rows = new SearchRow[]
            {
                new("image", "Image", Kind: SearchRowKind.Image, ThumbnailLoader: _ =>
                {
                    loads++;
                    return Task.FromResult<ImageSource?>(thumbnail);
                }),
                new("note", "Note", Kind: SearchRowKind.Note),
                new("text", "Text", Kind: SearchRowKind.Text)
            };
            view.Update([new("Recent", rows)], 0);
            view.Measure(view.SurfaceSize);
            view.Arrange(new Rect(view.SurfaceSize));
            view.UpdateLayout();
            var buttons = Descendants(view).OfType<Button>().ToArray();
            var expandedHeight = view.SurfaceSize.Height;
            Assert.Contains(Descendants(view).OfType<TextBlock>(), text => text.Text == "Thought");
            Assert.Same(thumbnail, Assert.Single(Descendants(buttons[0]).OfType<Image>()).Source);

            view.Select(1);
            Assert.DoesNotContain(Descendants(view).OfType<TextBlock>(), text => text.Text == "Thought");
            Assert.Equal(expandedHeight - Tokens.FooterHeight, view.SurfaceSize.Height);
            view.Select(2);
            Assert.Contains(Descendants(view).OfType<TextBlock>(), text => text.Text == "Thought");
            Assert.Equal(expandedHeight, view.SurfaceSize.Height);
            view.Select(null);
            Assert.DoesNotContain(Descendants(view).OfType<TextBlock>(), text => text.Text == "Thought");
            Assert.Equal(expandedHeight - Tokens.FooterHeight, view.SurfaceSize.Height);
            Assert.Equal(buttons, Descendants(view).OfType<Button>().ToArray());
            Assert.Same(thumbnail, Assert.Single(Descendants(buttons[0]).OfType<Image>()).Source);
            Assert.Equal(1, loads);
        });
    }

    [Fact]
    public void SelectingAnotherResultKeepsRowsAndLoadedThumbnails()
    {
        wpf.OnSta(() =>
        {
            using var view = new SearchPanelView();
            view.Resources.MergedDictionaries.Add(new ResourceDictionary
            {
                Source = new Uri("/CaptureApp.Overlay;component/Tokens.xaml", UriKind.Relative)
            });
            var thumbnail = new DrawingImage();
            var loads = 0;
            var rows = Enumerable.Range(0, 10).Select(index => new SearchRow(
                index.ToString(), $"Result {index}", "A match", Kind: SearchRowKind.Image,
                SnippetMatches: [new(2, 5)], ThumbnailLoader: _ =>
                {
                    loads++;
                    return Task.FromResult<ImageSource?>(thumbnail);
                })).ToArray();
            view.Update([new("Recent", rows[..5]), new("Results", rows[5..])], 0);
            view.Measure(view.SurfaceSize);
            view.Arrange(new Rect(view.SurfaceSize));
            view.UpdateLayout();
            var buttons = Descendants(view).OfType<Button>().ToArray();
            var scroll = Assert.Single(Descendants(view).OfType<ScrollViewer>());
            Assert.All(buttons, button => Assert.False(button.Focusable));
            Assert.Same(thumbnail, Assert.Single(Descendants(buttons[0]).OfType<Image>()).Source);
            var firstMatch = MatchIn(buttons[0]);
            var lastMatch = MatchIn(buttons[^1]);

            view.Select(rows.Length - 1);
            view.Select(rows.Length - 1);
            view.UpdateLayout();

            Assert.Equal(rows.Length, loads);
            Assert.Equal(buttons, Descendants(view).OfType<Button>().ToArray());
            Assert.True(scroll.VerticalOffset > 0);
            Assert.Empty(AutomationProperties.GetItemStatus(buttons[0]));
            Assert.Equal("Selected", AutomationProperties.GetItemStatus(buttons[^1]));
            Assert.Equal("Result 9, A match", AutomationProperties.GetName(buttons[^1]));
            Assert.Equal(((SolidColorBrush)view.FindResource("TextPrimary")).Color, ((SolidColorBrush)firstMatch.Foreground).Color);
            Assert.Equal(((SolidColorBrush)view.FindResource("SelectedSecondary")).Color, ((SolidColorBrush)lastMatch.Foreground).Color);
            Assert.Same(thumbnail, Assert.Single(Descendants(buttons[^1]).OfType<Image>()).Source);

            int? clicked = null, activated = null;
            view.Selected += index => clicked = index;
            view.Primary += index => activated = index;
            buttons[^1].RaiseEvent(new RoutedEventArgs(ButtonBase.ClickEvent));
            buttons[^1].RaiseEvent(new MouseButtonEventArgs(Mouse.PrimaryDevice, 0, MouseButton.Left)
            {
                RoutedEvent = Control.MouseDoubleClickEvent
            });
            Assert.Equal(rows.Length - 1, clicked);
            Assert.Equal(rows.Length - 1, activated);

            view.Select(0);
            view.UpdateLayout();
            Assert.Equal(rows.Length, loads);
            Assert.Equal(0, scroll.VerticalOffset);
            Assert.Equal("Selected", AutomationProperties.GetItemStatus(buttons[0]));
            Assert.Empty(AutomationProperties.GetItemStatus(buttons[^1]));
        });
    }

    [Fact]
    public void DoubleClickRequiresTheSameHitAcrossRefinement()
    {
        wpf.OnSta(() =>
        {
            using var view = new SearchPanelView();
            SearchRow[] rows = [new("a", "A"), new("b", "B")];
            view.Update([new("Results", rows)], 0);
            int? activated = null;
            view.Primary += index => activated = index;
            Button FirstRow() => Descendants(view).OfType<Button>().First();
            void Click() => FirstRow().RaiseEvent(new RoutedEventArgs(ButtonBase.ClickEvent));
            void DoubleClick() => FirstRow().RaiseEvent(new MouseButtonEventArgs(Mouse.PrimaryDevice, 0, MouseButton.Left)
            {
                RoutedEvent = Control.MouseDoubleClickEvent
            });
            Click();
            view.Update([new("Results", [rows[1], rows[0]])], 1, refinement: true, navigated: true);
            DoubleClick();
            Assert.Null(activated);
            Click();
            DoubleClick();
            Assert.Equal(0, activated);
        });
    }

    [Fact]
    public void RefinementKeepsTheScrolledRowAtTheSameOffset()
    {
        wpf.OnSta(() =>
        {
            using var view = new SearchPanelView();
            view.Resources.MergedDictionaries.Add(new ResourceDictionary
            {
                Source = new Uri("/CaptureApp.Overlay;component/Tokens.xaml", UriKind.Relative)
            });
            var rows = Enumerable.Range(0, 20).Select(i => new SearchRow(i.ToString(), $"Row {i}")).ToArray();
            view.Update([new("Results", rows)], 0);
            view.Measure(view.SurfaceSize);
            view.Arrange(new Rect(view.SurfaceSize));
            view.UpdateLayout();
            var scroll = Assert.Single(Descendants(view).OfType<ScrollViewer>());
            scroll.ScrollToVerticalOffset(3 * Tokens.ResultHeight + 7);
            view.UpdateLayout();
            var offset = scroll.VerticalOffset;
            Assert.True(offset > 0);
            view.Update([new("Results", [new("new", "New"), .. rows])], 0, refinement: true, navigated: false);
            view.UpdateLayout();
            Assert.Equal(offset + Tokens.ResultHeight, scroll.VerticalOffset);
        });
    }

    [Fact]
    public void ReplacingResultsReloadsThumbnailsAndCancelsStaleRequests()
    {
        wpf.OnSta(() =>
        {
            var requests = new List<CancellationToken>();
            var pending = new TaskCompletionSource<ImageSource?>();
            Task<ImageSource?> Load(CancellationToken token)
            {
                requests.Add(token);
                return pending.Task;
            }

            using (var view = new SearchPanelView())
            {
                view.Update([new("Recent", [new("old", "Old result", Kind: SearchRowKind.Image, ThumbnailLoader: Load)])], 0);
                var oldRow = Assert.Single(Descendants(view).OfType<Button>());
                var oldRequest = Assert.Single(requests);
                Assert.False(oldRequest.IsCancellationRequested);

                view.Update([new("Results", [new("new", "New result", Kind: SearchRowKind.Image, ThumbnailLoader: Load)])], 0);

                var newRow = Assert.Single(Descendants(view).OfType<Button>());
                Assert.NotSame(oldRow, newRow);
                Assert.Equal("New result", AutomationProperties.GetName(newRow));
                Assert.True(oldRequest.IsCancellationRequested);
                Assert.Equal(2, requests.Count);
                Assert.False(requests[1].IsCancellationRequested);
            }

            Assert.True(requests[1].IsCancellationRequested);
            pending.SetResult(null);
        });
    }

    private static Run MatchIn(Button button) =>
        Assert.Single(Descendants(button).OfType<TextBlock>().SelectMany(text => text.Inlines.OfType<Run>()),
            run => run.Text == "match");

}
