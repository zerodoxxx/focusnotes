using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Media;
using CaptureApp.App;
using CaptureApp.Overlay;
using Xunit;

namespace CaptureApp.App.Tests;

// Runs on the existing Setup test's STA/Application, avoiding a second WPF Application instance.
internal static class SearchPanelChecks
{
    internal static void Run()
    {
        SelectionFollowsItsResultDuringRefinement();
        ResolveActionFallsBackToPrimaryForNoteRows();
        FooterShowsThoughtHintOnlyForCaptureRows();
        ReviewRunsOnlyForCtrlRAfterSearchCloses();
    }

    private static void ReviewRunsOnlyForCtrlRAfterSearchCloses()
    {
        var panel = new SearchPanelController();
        var closed = false;
        var published = new TaskCompletionSource<bool>();
        var reviewed = new TaskCompletionSource<bool>();
        var row = new SearchRow("capture", "Study") { Review = () => reviewed.SetResult(closed) };
        panel.PresentProgressive(async (_, publish, _) =>
        {
            published.SetResult(await publish([new SearchSection("Recent", [row])], false, () => { }));
        }, new SearchActions(_ => throw new InvalidOperationException("Unexpected copy"), _ => { }, _ => { },
            OnClose: () => closed = true), typingNeeded: false);
        try
        {
            UiWait.Pump(published.Task, TimeSpan.FromSeconds(5));
            Assert.True(published.Task.IsCompletedSuccessfully && published.Task.GetAwaiter().GetResult());
            Assert.False(panel.TryReview(Key.R, ModifierKeys.Control | ModifierKeys.Shift));
            Assert.False(panel.TryReview(Key.Enter, ModifierKeys.Control));
            Assert.True(panel.TryReview(Key.R, ModifierKeys.Control));
            UiWait.Pump(reviewed.Task, TimeSpan.FromSeconds(5));
            Assert.True(reviewed.Task.IsCompletedSuccessfully && reviewed.Task.GetAwaiter().GetResult());
        }
        finally { panel.Dismiss(); }
    }

    private static void SelectionFollowsItsResultDuringRefinement()
    {
        SearchRow[] previous = [new("a", "A"), new("b", "B")];
        SearchRow[] reordered = [new("b", "B"), new("a", "A")];
        Assert.True(SearchPanelController.SelectAfterRefresh(previous, 1, true, reordered, out var selected));
        Assert.Equal(0, selected);
        Assert.False(SearchPanelController.SelectAfterRefresh(previous, 1, true, [new("a", "A")], out _));
        Assert.True(SearchPanelController.SelectAfterRefresh(previous, 1, false, reordered, out var fresh));
        Assert.Equal(0, fresh);
    }

    private static void ResolveActionFallsBackToPrimaryForNoteRows()
    {
        var text = new SearchRow("t", "Text", Kind: SearchRowKind.Text);
        var image = new SearchRow("i", "Image", Kind: SearchRowKind.Image);
        var note = new SearchRow("n", "Note", Kind: SearchRowKind.Note);

        Assert.Equal(SearchAction.Thought, SearchPanelController.ResolveAction(SearchAction.Thought, text, hasThought: true));
        Assert.Equal(SearchAction.Thought, SearchPanelController.ResolveAction(SearchAction.Thought, image, hasThought: true));
        Assert.Equal(SearchAction.Primary, SearchPanelController.ResolveAction(SearchAction.Thought, note, hasThought: true));
        Assert.Equal(SearchAction.Primary, SearchPanelController.ResolveAction(SearchAction.Thought, text, hasThought: false));
        Assert.Equal(SearchAction.Open, SearchPanelController.ResolveAction(SearchAction.Open, note, hasThought: true));
    }

    private static void FooterShowsThoughtHintOnlyForCaptureRows()
    {
        var view = new SearchPanelView(hasThought: true);
        try
        {
            IReadOnlyList<SearchSection> sections =
            [
                new SearchSection("Recent",
                [
                    new SearchRow("n", "Typed note", Kind: SearchRowKind.Note),
                    new SearchRow("t", "Text capture", Kind: SearchRowKind.Text),
                    new SearchRow("i", "Image capture", Kind: SearchRowKind.Image)
                ])
            ];
            view.Update(sections, selected: 0);
            Assert.DoesNotContain("Thought", Texts(view));

            view.Select(1);
            Assert.Contains("Thought", Texts(view));

            view.Select(2);
            Assert.Contains("Thought", Texts(view));

            view.Select(null);
            Assert.DoesNotContain("Thought", Texts(view));
        }
        finally { view.Dispose(); }
    }

    private static IEnumerable<string> Texts(DependencyObject root)
    {
        var count = VisualTreeHelper.GetChildrenCount(root);
        for (var i = 0; i < count; i++)
        {
            var child = VisualTreeHelper.GetChild(root, i);
            if (child is TextBlock text && text.Visibility == Visibility.Visible)
                yield return text.Text;
            foreach (var nested in Texts(child))
                yield return nested;
        }
    }
}
