using System.Diagnostics;
using CaptureApp.Core;
using Xunit;

namespace CaptureApp.Core.Tests;

public sealed class CoreHardeningTests
{
    [WindowsFact]
    [Trait("Needs", "Windows")]
    public void JunctionEscapingTheVaultIsRejected()
    {
        using var e = new CheckVault(windowsRules: true);
        e.Vault.Prepare();
        var outside = Path.Combine(e.Base, "outside");
        Directory.CreateDirectory(outside);
        var junction = Path.Combine(e.Vault.Root, "escape");
        using var process = Process.Start(new ProcessStartInfo("cmd.exe", $"/c mklink /J \"{junction}\" \"{outside}\"") { CreateNoWindow = true })!;
        process.WaitForExit();
        Assert.Equal(0, process.ExitCode);
        try
        {
            Assert.Throws<VaultFileException>(() => NoteFile.SafePath(e.Vault.Root, "escape/note.md"));
            Assert.True(FileMetadata.At(junction)!.IsLink);
        }
        finally
        {
            Directory.Delete(junction); // Remove the junction itself so cleanup never recurses through it.
        }
    }
}
