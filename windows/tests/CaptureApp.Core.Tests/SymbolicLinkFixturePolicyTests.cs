using Xunit;

namespace CaptureApp.Core.Tests;

public sealed class SymbolicLinkFixturePolicyTests
{
    [Fact]
    public void OnlyExplicitLocalWindowsPrivilegeFailuresCanSkip()
    {
        var cases = new (bool Windows, int HResult, string? OptIn, string? Ci, string? GitHubActions, bool Expected)[]
        {
            (true, unchecked((int)0x80070522), "1", null, null, true),
            (false, unchecked((int)0x80070522), "1", null, null, false),
            (true, unchecked((int)0x80070522), null, null, null, false),
            (true, unchecked((int)0x80070522), "0", null, null, false),
            (true, unchecked((int)0x80070522), "true", null, null, false),
            (true, unchecked((int)0x80070522), "1", "1", null, false),
            (true, unchecked((int)0x80070522), "1", null, "true", false),
            (true, unchecked((int)0x80070522), "1", "false", null, false),
            (true, unchecked((int)0x80070005), "1", null, null, false),
            (true, unchecked((int)0x80040522), "1", null, null, false),
            (true, 1314, "1", null, null, false)
        };
        Assert.All(cases, item =>
        {
            var error = new IOException("Fixture creation failed.", item.HResult);
            Assert.Equal(item.Expected, CheckVault.MaySkipMissingSymbolicLinkPrivilege(
                error, item.Windows, item.OptIn, item.Ci, item.GitHubActions));
        });
    }
}
