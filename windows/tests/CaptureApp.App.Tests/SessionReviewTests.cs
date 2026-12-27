using System.Windows;
using System.Windows.Automation;
using System.Windows.Controls;
using CaptureApp.Overlay;
using Xunit;
using static CaptureApp.App.Tests.WpfTree;

namespace CaptureApp.App.Tests;

[Collection("WPF application")]
public sealed class SessionReviewTests
{
    [Fact]
    public void SwitchingOrderKeepsTheTargetAndActionsBelongToTheRightEntry()
    {
        OnSta(() =>
        {
            var view = new SessionReviewView(new Size(640, 380), "Study");
            view.Resources.MergedDictionaries.Add(new ResourceDictionary
            {
                Source = new Uri("/CaptureApp.Overlay;component/Tokens.xaml", UriKind.Relative)
            });
            var opened = false;
            var edited = false;
            var first = new ReviewRow(Guid.NewGuid(), "a", "Article", "site.test", "10:04", "First", null, null, null, null, null, () => { });
            var second = new ReviewRow(Guid.NewGuid(), "b", "Typed note", null, "10:05", "Second", null, null, null, null, null, null);
            var third = new ReviewRow(Guid.NewGuid(), "a", "Article", "site.test", "10:06", "Third", "My saved thought",
                null, "Open passage", "https://site.test/#third", () => opened = true, () => edited = true);
            view.Update("Topic", grouped => grouped ? [first, third, second] : [first, second, third], third.Id);
            view.Measure(view.SurfaceSize);
            view.Arrange(new Rect(view.SurfaceSize));
            view.UpdateLayout();
            string[] Excerpts() => Descendants(view).OfType<TextBlock>().Select(t => t.Text)
                .Where(text => text is "First" or "Second" or "Third").ToArray();
            void Click(string name) => Assert.Single(Descendants(view).OfType<Button>(),
                b => AutomationProperties.GetName(b) == name).RaiseEvent(new RoutedEventArgs(Button.ClickEvent));

            Assert.Equal(["First", "Third", "Second"], Excerpts());
            Assert.Contains(Descendants(view).OfType<TextBlock>(), t => t.Text == "My saved thought");
            Click("By time");
            Assert.Equal(["First", "Second", "Third"], Excerpts());
            Assert.Equal(third.Id, Assert.Single(Descendants(view).OfType<Border>(),
                b => AutomationProperties.GetItemStatus(b) == "Selected").Tag);
            Assert.False(opened || edited);
            Click("Open passage");
            Click("Edit thought");
            Assert.True(opened && edited);
            view.Update("Topic", _ => [first, second], third.Id);
            Assert.Contains(Descendants(view).OfType<TextBlock>(), t => t.Text.Contains("no longer"));
            Assert.DoesNotContain(Descendants(view).OfType<Border>(), b => AutomationProperties.GetItemStatus(b) == "Selected");
        });
    }
}
