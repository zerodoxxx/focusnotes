using CaptureApp.Core;
using Xunit;

namespace CaptureApp.Core.Tests;

public sealed class DurableFileTests : IDisposable
{
    private const int SharingViolation = unchecked((int)0x80070020);

    private readonly string directory = Path.Combine(Path.GetTempPath(), "captureapp-durable-" + Guid.NewGuid().ToString("N"));

    public DurableFileTests() => Directory.CreateDirectory(directory);

    public void Dispose() => Directory.Delete(directory, true);

    [Fact]
    public void ReplaceRetriesSharingViolationsUntilTheScannerLetsGo()
    {
        var path = Path.Combine(directory, "unsaved", "record.json");
        DurableFile.Write(path, "old"u8.ToArray());
        var attempts = 0;
        NoteFile.MoveHook.Value = (source, target) =>
        {
            if (++attempts < 3) { throw new IOException("Held open by a scanner.", SharingViolation); }
            File.Move(source, target, true);
        };
        try { DurableFile.Write(path, "new"u8.ToArray()); }
        finally { NoteFile.MoveHook.Value = null; }

        Assert.Equal(3, attempts);
        Assert.Equal("new", File.ReadAllText(path));
        Assert.Equal(path, Assert.Single(Directory.GetFiles(Path.GetDirectoryName(path)!)));
    }

    [Fact]
    public void ReplaceDoesNotRetryOtherFailuresAndRemovesItsTemporary()
    {
        var path = Path.Combine(directory, "state.json");
        var attempts = 0;
        NoteFile.MoveHook.Value = (_, _) =>
        {
            attempts++;
            throw new IOException("Disk full.", unchecked((int)0x80070070));
        };
        try { Assert.Throws<IOException>(() => DurableFile.Write(path, "new"u8.ToArray())); }
        finally { NoteFile.MoveHook.Value = null; }

        Assert.Equal(1, attempts);
        Assert.Empty(Directory.GetFiles(directory));
    }

    [Fact]
    public void TransientErrorsIncludeSharingAndPlatformSpecificAccessDenial()
    {
        var cases = new (uint HResult, bool Windows, bool Transient)[]
        {
            (0x80070020, false, true), // ERROR_SHARING_VIOLATION
            (0x80070021, false, true), // ERROR_LOCK_VIOLATION
            (11, false, true), // EAGAIN
            (0x80070070, true, false), // ERROR_DISK_FULL
            (0x80070003, true, false) // ERROR_PATH_NOT_FOUND
        };
        Assert.All(cases, item => Assert.Equal(item.Transient,
            DurableFile.IsTransient(new IOException("", unchecked((int)item.HResult)), item.Windows)));
        Assert.True(DurableFile.IsTransient(new UnauthorizedAccessException(), windows: true));
        Assert.False(DurableFile.IsTransient(new UnauthorizedAccessException(), windows: false));
    }

    [Fact]
    public void ReadOnlyTargetFailsAtOnceInsteadOfWaitingOutTheRetry()
    {
        Assert.SkipUnless(OperatingSystem.IsWindows(), "Requires Windows read-only replace semantics.");
        var path = Path.Combine(directory, "settings.json");
        DurableFile.Write(path, "old"u8.ToArray());
        File.SetAttributes(path, FileAttributes.ReadOnly);
        try
        {
            var elapsed = System.Diagnostics.Stopwatch.StartNew();
            Assert.Throws<UnauthorizedAccessException>(() => DurableFile.Write(path, "new"u8.ToArray()));

            Assert.True(elapsed.Elapsed < TimeSpan.FromSeconds(5), $"Took {elapsed.Elapsed}.");
            Assert.Equal("old", File.ReadAllText(path));
            Assert.Equal(path, Assert.Single(Directory.GetFiles(directory)));
        }
        finally { File.SetAttributes(path, FileAttributes.Normal); }
    }
}
