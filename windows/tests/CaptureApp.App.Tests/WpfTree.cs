using System.Windows;
using Xunit;

namespace CaptureApp.App.Tests;

[CollectionDefinition("WPF application")]
public sealed class WpfApplicationCollection : ICollectionFixture<WpfApplication> { }

// Application.Shutdown clears WPF's process-wide resource packages. Keep them available
// until every test that loads an overlay dictionary has finished, regardless of test order.
public sealed class WpfApplication : IDisposable
{
    private static readonly TimeSpan Timeout = TimeSpan.FromSeconds(30);
    private readonly Thread thread;
    private readonly Application app;

    public WpfApplication()
    {
        var ready = new TaskCompletionSource<Application>(TaskCreationOptions.RunContinuationsAsynchronously);
        thread = new Thread(() =>
        {
            Application application;
            try { application = new Application { ShutdownMode = ShutdownMode.OnExplicitShutdown }; }
            catch (Exception error) { ready.SetException(error); return; }
            ready.SetResult(application);
            application.Run();
        }) { IsBackground = true };
        thread.SetApartmentState(ApartmentState.STA);
        thread.Start();
        app = ready.Task.WaitAsync(Timeout).GetAwaiter().GetResult();
    }

    internal void OnSta(Action action) =>
        app.Dispatcher.InvokeAsync(action).Task.WaitAsync(Timeout).GetAwaiter().GetResult();

    public void Dispose()
    {
        app.Dispatcher.InvokeAsync(app.Shutdown);
        Assert.True(thread.Join(Timeout), "WPF dispatcher did not shut down within 30 seconds.");
        Assert.Null(Application.Current);
    }
}

internal static class WpfTree
{
    internal static IEnumerable<DependencyObject> Descendants(DependencyObject root)
    {
        yield return root;
        foreach (var child in LogicalTreeHelper.GetChildren(root).OfType<DependencyObject>())
        {
            foreach (var descendant in Descendants(child)) { yield return descendant; }
        }
    }
}
