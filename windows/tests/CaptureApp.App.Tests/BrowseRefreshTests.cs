using System.Windows.Automation;
using System.Windows.Controls;
using CaptureApp.Overlay;
using Xunit;
using static CaptureApp.App.Tests.WpfTree;

namespace CaptureApp.App.Tests;

[Collection("WPF application")]
public sealed class BrowseRefreshTests
{
    [Fact]
    public void RefreshKeepsSelectedNoteAndQueryThenFallsBackWhenRemoved() => OnSta(() =>
    {
        using var view = new QuickNoteView(null, false, "", false);
        BrowseItem[] initial =
        [
            new("a", "Match A", "", "", true),
            new("b", "Match B", "", "", false),
            new("c", "Match C", "", "", false),
            new("x", "Other", "", "", true)
        ];
        IReadOnlyList<BrowseItem> snapshot = initial;
        view.BrowseItems = () => snapshot;
        view.ShowBrowse(initial, "match", selectedIndex: 1);

        string Selected() => AutomationProperties.GetName(Assert.Single(
            Descendants(view).OfType<Button>(), button => AutomationProperties.GetItemStatus(button) == "Selected"));
        Assert.Equal("Match B", Selected());

        snapshot = [initial[2] with { IsPinned = true }, initial[0], initial[1], initial[3]];
        view.RefreshBrowseItems();
        Assert.Equal("Match B", Selected());
        Assert.Contains(Descendants(view).OfType<TextBox>(), field => field.Text == "match");
        Assert.DoesNotContain(Descendants(view).OfType<Button>(), button => AutomationProperties.GetName(button) == "Other");

        snapshot = [initial[2] with { IsPinned = true }, initial[0], initial[3]];
        view.RefreshBrowseItems();
        Assert.Equal("Match C", Selected());

        view.HideBrowse();
        view.ShowBrowse(initial, "match", selectedIndex: 1);
        snapshot = Enumerable.Range(0, Tokens.BrowseMaxRows)
            .Select(i => new BrowseItem($"p{i}", $"Match pinned {i}", "", "", true))
            .Append(initial[1]).ToArray();
        view.RefreshBrowseItems();
        Assert.Equal("Match pinned 0", Selected());
        Assert.DoesNotContain(Descendants(view).OfType<Button>(), button => AutomationProperties.GetName(button) == "Match B");
    });
}
