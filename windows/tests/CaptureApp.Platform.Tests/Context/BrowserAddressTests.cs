using System.Windows.Automation;
using CaptureApp.Platform.Context;
using Xunit;

namespace CaptureApp.Platform.Tests.Context;

public sealed class BrowserAddressTests
{
    [Fact]
    public void OnlyKnownBrowserExecutablesAreEligible()
    {
        (string? Executable, bool Expected)[] examples =
        [
            (@"C:\Program Files\Google\Chrome\Application\chrome.exe", true),
            (@"C:\Program Files (x86)\Microsoft\Edge\Application\MSEDGE.EXE", true),
            (@"C:\Program Files\Mozilla Firefox\firefox.exe", false),
            (@"C:\Tools\chrome-helper.exe", false),
            (null, false)
        ];
        Assert.All(examples, example =>
            Assert.Equal(example.Expected, BrowserAddress.IsSupportedBrowser(example.Executable)));
    }

    [Fact]
    public void AcceptsOnlyCompleteHttpAddresses()
    {
        (string? Value, string? Expected)[] examples =
        [
            ("https://example.com/path?q=one", "https://example.com/path?q=one"),
            ("HTTP://example.com/", "http://example.com/"),
            ("example.com/path", null), ("javascript:alert(1)", null), ("file:///C:/private.txt", null),
            ("https://", null), ("https://user:pass@example.com/", null), ("https://example.com/a b", null),
            ("https://example.com/\n", null), (null, null)
        ];
        Assert.All(examples, example => Assert.Equal(example.Expected, BrowserAddress.Validate(example.Value)));
    }

    [Fact]
    public void RecognizedBrowserToolbarAddressBecomesSourceUrl()
    {
        string[] examples = ["chrome.exe", "msedge.exe"];
        Assert.All(examples, executable =>
        {
            Assert.True(BrowserAddress.IsSupportedBrowser(executable));
            var root = Window(42, Toolbar(42, Address(42, "https://example.com/article")));
            var url = BrowserAddress.FindAddress(root, 42);
            var context = new FrontmostContext(10, 42, "Browser", executable, "Article", url);
            Assert.Equal("https://example.com/article", context.Source.Url);
            Assert.Equal("Browser", context.Source.AppName);
            Assert.Equal("Article", context.Source.WindowTitle);
        });
    }

    [Fact]
    public void OnlyEditControlsInTheBrowserToolbarCanSupplyAnAddress()
    {
        var page = Node(42, ControlType.Document, "Page",
            Toolbar(42, Address(42, "https://attacker.example/")));
        (string Name, FakeElement Root)[] examples =
        [
            ("web page", Window(42, Toolbar(42), page)),
            ("non-edit control", Window(42, Toolbar(42,
                new FakeElement(42, ControlType.Text, "Address and search bar", "https://example.com/", [])))),
            ("outside toolbar", Window(42, Address(42, "https://example.com/"))),
            ("different toolbar process", Window(42, Toolbar(77, Address(77, "https://other.example/")))),
            ("different window process", Window(77, Toolbar(77, Address(77, "https://other.example/")))),
            ("failed provider", new FakeElement(42, ControlType.Window, "Browser", null, []) { FailChildren = true })
        ];
        Assert.All(examples, example =>
            Assert.True(BrowserAddress.FindAddress(example.Root, 42) is null, example.Name));
    }

    [Fact]
    public void UnsubmittedOrElidedAddressesLeaveTheLoadedPageSourceEmpty()
    {
        (string Value, bool Focused)[] cases =
        [
            ("https://different.example/", true), ("example.com/path", false), ("chrome://settings", false), ("", false)
        ];
        Assert.All(cases, row =>
        {
            var address = Address(42, row.Value) with { HasKeyboardFocus = row.Focused };
            var url = BrowserAddress.FindAddress(Window(42, Toolbar(42, address)), 42);
            var source = new FrontmostContext(10, 42, "Chrome", WindowTitle: "Loaded Page", Url: url).Source;
            Assert.Null(source.Url);
            Assert.Equal("Chrome", source.AppName);
            Assert.Equal("Loaded Page", source.WindowTitle);
        });
    }

    private static FakeElement Window(int pid, params FakeElement[] children) => Node(pid, ControlType.Window, "Browser", children);
    private static FakeElement Toolbar(int pid, params FakeElement[] children) => Node(pid, ControlType.ToolBar, "Toolbar", children);
    private static FakeElement Address(int pid, string value) =>
        new(pid, ControlType.Edit, "Address and search bar", value, []);
    private static FakeElement Node(int pid, ControlType type, string name, params FakeElement[] children) =>
        new(pid, type, name, null, children);

    private sealed record FakeElement(int ProcessId, ControlType ControlType, string Name,
        string? Value, FakeElement[] ChildNodes) : IAddressElement
    {
        public bool FailChildren { get; init; }
        public bool HasKeyboardFocus { get; init; }
        public IEnumerable<IAddressElement> Children => FailChildren
            ? throw new InvalidOperationException("UIA provider failed") : ChildNodes;
    }
}
