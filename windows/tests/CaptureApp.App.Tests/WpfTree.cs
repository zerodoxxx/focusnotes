using System.Windows;
using System.Runtime.CompilerServices;
using System.Runtime.ExceptionServices;
using Xunit;

namespace CaptureApp.App.Tests;

internal static class WpfTree
{
    internal static void OnSta(Action action, [CallerMemberName] string test = "")
    {
        Exception? failure = null;
        var thread = new Thread(() =>
        {
            try { action(); }
            catch (Exception error) { failure = error; }
        });
        thread.IsBackground = true;
        thread.SetApartmentState(ApartmentState.STA);
        thread.Start();
        Assert.True(thread.Join(TimeSpan.FromSeconds(30)), $"{test} dispatcher did not finish within 30 seconds.");
        if (failure is not null) { ExceptionDispatchInfo.Capture(failure).Throw(); }
    }

    internal static IEnumerable<DependencyObject> Descendants(DependencyObject root)
    {
        yield return root;
        foreach (var child in LogicalTreeHelper.GetChildren(root).OfType<DependencyObject>())
        {
            foreach (var descendant in Descendants(child)) { yield return descendant; }
        }
    }
}
