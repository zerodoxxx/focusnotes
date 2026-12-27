using System.Diagnostics;
using System.Windows;
using System.Windows.Automation;
using System.Windows.Controls;
using System.Windows.Media;
using System.Windows.Media.Imaging;
using System.Windows.Threading;
using CaptureApp.Overlay;
using Xunit;
using static CaptureApp.App.Tests.WpfTree;

namespace CaptureApp.App.Tests;

[Collection("WPF application")]
public sealed class SessionReviewTests(WpfApplication wpf)
{
    [Theory]
    [InlineData(2400, 1000, 1200, 500)]
    [InlineData(200, 2400, 100, 1200)]
    [InlineData(480, 320, 480, 320)]
    public void ReviewDecodesBothOrientationsWithinThePreviewBudget(int width, int height, int expectedWidth, int expectedHeight)
    {
        wpf.OnSta(() =>
        {
            var bitmap = BitmapSource.Create(width, height, 96, 96, PixelFormats.Gray8, null, new byte[width * height], width);
            var encoder = new PngBitmapEncoder();
            encoder.Frames.Add(BitmapFrame.Create(bitmap));
            using var stream = new System.IO.MemoryStream();
            encoder.Save(stream);
            var preview = AppController.DecodeReviewImage(stream.ToArray());
            Assert.Equal((expectedWidth, expectedHeight), (preview.PixelWidth, preview.PixelHeight));
            Assert.True(preview.IsFrozen);
        });
    }

    [Fact]
    public void PageRequestsUseOnlyTheUsersRecognizedDefaultReaderAndSeparateArguments()
    {
        const string file = @"C:\Docs\Lecture #1.pdf";
        var sumatra = Assert.IsType<ProcessStartInfo>(ReviewPdf.PageRequest(@"C:\Apps\SumatraPDF.exe", file, 12));
        Assert.False(sumatra.UseShellExecute);
        Assert.Equal(["-page", "12", file], sumatra.ArgumentList);
        var acrobat = Assert.IsType<ProcessStartInfo>(ReviewPdf.PageRequest(@"C:\Apps\AcroRd32.exe", file, 12));
        Assert.Equal(["/A", "page=12", file], acrobat.ArgumentList);
        var edge = Assert.IsType<ProcessStartInfo>(ReviewPdf.PageRequest(@"C:\Apps\msedge.exe", file, 12));
        Assert.Equal("file:///C:/Docs/Lecture%20%231.pdf#page=12", Assert.Single(edge.ArgumentList));
        Assert.Null(ReviewPdf.PageRequest(@"C:\Apps\other.exe", file, 12));
        Assert.Null(ReviewPdf.PageRequest("SumatraPDF.exe", file, 12));
        Assert.Null(ReviewPdf.PageRequest(@"C:\Apps\Acrobat.exe", file, 0));
    }

    [Fact]
    public void ImageRequestsAreCancelledOffscreenAndRestartWhenVisible()
    {
        wpf.OnSta(() =>
        {
            var view = new SessionReviewView(new Size(640, 380), "Study");
            view.Resources.MergedDictionaries.Add(new ResourceDictionary
            {
                Source = new Uri("/CaptureApp.Overlay;component/Tokens.xaml", UriKind.Relative)
            });
            var requests = new List<(Guid Id, CancellationToken Token)>();
            var rows = Enumerable.Range(0, 20).Select(i =>
            {
                var id = Guid.NewGuid();
                return new ReviewRow(id, "source", "Article", null, "10:04", $"Capture {i}", null,
                    token =>
                    {
                        requests.Add((id, token));
                        var load = new TaskCompletionSource<ImageSource?>(TaskCreationOptions.RunContinuationsAsynchronously);
                        token.Register(() => load.TrySetCanceled(token));
                        return load.Task;
                    },
                    null, null, null, null);
            }).ToArray();
            view.Update("Topic", _ => rows, null);
            var window = new Window { Content = view, Width = 640, Height = 380, ShowInTaskbar = false, ShowActivated = false, Opacity = 0 };
            try
            {
                window.Show();
                window.Dispatcher.Invoke(DispatcherPriority.ContextIdle, new Action(() => { }));
                var scroll = Assert.Single(Descendants(view).OfType<ScrollViewer>());
                var first = Assert.Single(requests, request => request.Id == rows[0].Id);
                Assert.True(requests.Count < rows.Length);
                scroll.ScrollToBottom();
                window.Dispatcher.Invoke(DispatcherPriority.ContextIdle, new Action(() => { }));
                Assert.True(first.Token.IsCancellationRequested);
                scroll.ScrollToTop();
                window.Dispatcher.Invoke(DispatcherPriority.ContextIdle, new Action(() => { }));
                Assert.Equal(2, requests.Count(request => request.Id == rows[0].Id));
            }
            finally { window.Close(); }
        });
    }

    [Fact]
    public void RefreshAndOrderChangesPreserveTheVisibleCaptureAndItsOffset()
    {
        wpf.OnSta(() =>
        {
            var view = new SessionReviewView(new Size(640, 380), "Study");
            view.Resources.MergedDictionaries.Add(new ResourceDictionary
            {
                Source = new Uri("/CaptureApp.Overlay;component/Tokens.xaml", UriKind.Relative)
            });
            var rows = Enumerable.Range(0, 12).Select(i => new ReviewRow(Guid.NewGuid(), "source", "Article", "site.test",
                "10:04", $"Capture {i}", null, null, null, null, null, null)).ToArray();
            view.Update("Topic", grouped => grouped ? rows : rows.Reverse(), rows[0].Id);
            view.Measure(view.SurfaceSize);
            view.Arrange(new Rect(view.SurfaceSize));
            view.UpdateLayout();
            var scroll = Assert.Single(Descendants(view).OfType<ScrollViewer>());
            Border Entry(Guid id) => Assert.Single(Descendants(view).OfType<Border>(), b => Equals(b.Tag, id));
            var entry = Entry(rows[5].Id);
            scroll.ScrollToVerticalOffset(entry.TranslatePoint(new Point(), Assert.IsAssignableFrom<UIElement>(scroll.Content)).Y + 10);
            view.UpdateLayout();
            var before = Entry(rows[5].Id).TranslatePoint(new Point(), scroll).Y;
            Assert.Contains(Descendants(view).OfType<TextBlock>(), t => t.Text.Contains("Article") && t.Text.Contains("Study"));
            Assert.Single(Descendants(view).OfType<Button>(), b => AutomationProperties.GetName(b) == "By time")
                .RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
            view.UpdateLayout();
            Assert.Equal(before, Entry(rows[5].Id).TranslatePoint(new Point(), scroll).Y, 1);
            view.Update("Topic", grouped => grouped ? rows : rows.Reverse(), rows[0].Id, preservePosition: true);
            view.UpdateLayout();
            Assert.Equal(before, Entry(rows[5].Id).TranslatePoint(new Point(), scroll).Y, 1);
            Assert.Equal(rows[0].Id, Assert.Single(Descendants(view).OfType<Border>(),
                b => AutomationProperties.GetItemStatus(b) == "Selected").Tag);
        });
    }

    [Fact]
    public void UpdateNoticeRequestsRefreshAndCanBeHidden()
    {
        wpf.OnSta(() =>
        {
            var view = new SessionReviewView(new Size(640, 380), "Study");
            var requests = 0;
            view.RefreshRequested = () => requests++;
            view.SetUpdateNotice("New captures available");
            var notice = Assert.Single(Descendants(view).OfType<Button>(),
                b => AutomationProperties.GetName(b) == "New captures available");
            notice.RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
            Assert.Equal(1, requests);
            view.SetUpdateNotice(null);
            Assert.Equal(Visibility.Collapsed, notice.Visibility);
        });
    }

    [Fact]
    public void SwitchingOrderKeepsTheTargetAndActionsBelongToTheRightEntry()
    {
        wpf.OnSta(() =>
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
