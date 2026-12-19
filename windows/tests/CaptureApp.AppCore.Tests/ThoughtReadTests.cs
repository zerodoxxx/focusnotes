using CaptureApp.Core;
using Xunit;

namespace CaptureApp.AppCore.Tests;

public sealed class ThoughtReadTests
{
    [Fact]
    public async Task ReadUsesCurrentIndexedNoteAfterCaptureMoves()
    {
        using var temp = new TempDirectory();
        using var pipeline = TestPipeline.Open(temp);
        var saved = pipeline.Commit(pipeline.PrepareText("capture", new()));
        var original = saved.Destination.Url;
        await pipeline.SetThoughtAsync("reflection", saved.CaptureId, original);
        var moved = Path.Combine(pipeline.Vault.Root, "Moved.md");
        File.Copy(original, moved);
        File.WriteAllText(original, "# Original\n");
        pipeline.Index.Reindex(original);
        pipeline.Index.Reindex(moved);

        Assert.Equal("reflection", await pipeline.SavedThoughtAsync(saved.CaptureId, original));
    }

    [Fact]
    public async Task ReadDistinguishesMissingCaptureFromMissingThought()
    {
        using var temp = new TempDirectory();
        using var pipeline = TestPipeline.Open(temp);
        var saved = pipeline.Commit(pipeline.PrepareText("capture", new()));

        Assert.Null(await pipeline.SavedThoughtAsync(saved.CaptureId, saved.Destination.Url));
        var error = await Assert.ThrowsAsync<ThoughtWriteException>(
            () => pipeline.SavedThoughtAsync(Guid.NewGuid(), saved.Destination.Url));
        Assert.Equal(ThoughtWriteError.CaptureNotFound, error.Kind);
    }
}
