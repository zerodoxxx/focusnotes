using CaptureApp.Core.Index;
using Xunit;

namespace CaptureApp.Core.Tests;

public sealed class ThoughtTests
{
    private static readonly Guid Id = Guid.Parse("a1b2c3d4-0000-4000-8000-00000000000f");
    private const string Marker = "<!-- capture:a1b2c3d4-0000-4000-8000-00000000000f at=2026-10-13T14:30:00+05:30 app=\"Safari\" -->";
    private const string Body = "# N\n\n### Safari\n" + Marker + "\n\nHello é  ";
    private const string Next = "### Next\n<!-- capture:00000000-0000-4000-8000-000000000002 at=2026-10-13T14:31:00+05:30 app=\"\" -->\n\nOther\n";
    private static string? Set(string? text, string contents, Guid? id = null) =>
        CaptureFormat.SettingThought(text, id ?? Id, contents, CheckVault.Now, CheckVault.Zone);

    [Theory]
    [InlineData("```")]
    [InlineData("~~~")]
    public void WriterRejectsThoughtInsideOpenCaptureFence(string fence)
    {
        using var e = new CheckVault();
        e.Vault.Prepare();
        var contents = Body + "\n" + fence + "\ncode\n";
        var path = e.Write("N.md", contents);
        var before = File.ReadAllBytes(path);

        Assert.Throws<InvalidDataException>(() => e.Writer.SetThought("reflection", Id, path, CheckVault.Now));
        Assert.Equal(before, File.ReadAllBytes(path));
        Assert.Null(Set("reflection", contents));
        Assert.Equal(contents, Set(null, contents));
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public void MarkerExamplesRemainCaptureText(bool fenced)
    {
        var example = "<!-- thought:" + Id.ToString("D") + (fenced ? " at=old -->" : " is an example -->");
        var excerpt = "start\n" + (fenced ? "```\n" : "") + example + "\nrest" + (fenced ? "\n```" : "");
        var original = Marker + "\n\n" + excerpt + "\n";
        Assert.Equal(excerpt, Assert.Single(NoteParser.Parse(original, "N.md", "N", CheckVault.Zone).Blocks).Body);
        Assert.Equal(original, Set(null, Set("reflection", original)!));
    }

    [Fact]
    public void LegacyThoughtBackslashesRemainLiteral()
    {
        var original = Body + "\n\n<!-- thought:" + Id.ToString("D") + " at=old -->\n**My thought**\n\n\\# literal\n\\\\server\n";
        Assert.Equal("\\# literal\n\\\\server", Assert.Single(NoteParser.Parse(original, "N.md", "N", CheckVault.Zone).Blocks).Thought);
    }

    [Fact]
    public void RewriteDeniesExternalWritesUntilReplacement()
    {
        using var e = new CheckVault();
        e.Vault.Prepare();
        var path = e.Write("N.md", Body + "\n");
        var blocked = false;
        try
        {
            NoteFile.BeforeThoughtReplaceHook.Value = target =>
            {
                try { using var writer = new FileStream(target, FileMode.Open, FileAccess.Write, FileShare.ReadWrite | FileShare.Delete); }
                catch (IOException) { blocked = true; }
            };
            e.Writer.SetThought("reflection", Id, path, CheckVault.Now);
        }
        finally { NoteFile.BeforeThoughtReplaceHook.Value = null; }
        Assert.True(blocked);
        Assert.Contains("reflection", File.ReadAllText(path));
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public void RewritePreservesAnExternalReplacementAfterValidation(bool raceRestore)
    {
        using var e = new CheckVault();
        e.Vault.Prepare();
        var path = e.Write("N.md", Body + "\n");
        var edited = Body.Replace("Hello", "Edited externally", StringComparison.Ordinal) + "\n";
        var external = e.Write("external.md", edited);
        var revised = edited.Replace("Edited externally", "Edited again", StringComparison.Ordinal);
        var replacements = 0;
        try
        {
            var secondEdit = raceRestore ? e.Write("external-2.md", revised) : null;
            NoteFile.BeforeThoughtReplaceHook.Value = target =>
            {
                if (++replacements == 1) File.Replace(external, target, null);
                else if (replacements == 2 && secondEdit is not null) File.Replace(secondEdit, target, null);
            };

            if (raceRestore)
            {
                Assert.ThrowsAny<IOException>(() => e.Writer.SetThought("reflection", Id, path, CheckVault.Now));
                var recovery = Assert.Single(Directory.GetFiles(Path.GetDirectoryName(path)!, ".recovered-*"));
                Assert.Equal(revised, File.ReadAllText(recovery));
                Assert.Equal(edited, File.ReadAllText(path));
            }
            else
            {
                e.Writer.SetThought("reflection", Id, path, CheckVault.Now);
                Assert.Equal(Set("reflection", edited), File.ReadAllText(path));
                Assert.Empty(Directory.GetFiles(Path.GetDirectoryName(path)!, ".recovered-*"));
            }
        }
        finally { NoteFile.BeforeThoughtReplaceHook.Value = null; }
    }

    [Fact]
    public void StructuralMarkersInThoughtRoundTripWithoutPhantomCaptures()
    {
        var text = Marker + "\nreplacement\n" + Marker.Replace(Id.ToString("D"), "00000000-0000-4000-8000-000000000002", StringComparison.Ordinal)
            + "\nphantom\n<!-- note:" + Id.ToString("D") + " at=old -->\n\\<!-- capture:literal -->";
        var original = Body + "\n";
        var updated = Set(text, original)!;
        var block = Assert.Single(NoteParser.Parse(updated, "N.md", "N", CheckVault.Zone).Blocks);
        Assert.Equal("Hello é  ", block.Body);
        Assert.Equal(text, block.Thought);
        Assert.Equal(original, Set(null, updated));
    }

    [Fact]
    public void SameSourceAppendRepeatsHeadingAfterThought()
    {
        using var e = new CheckVault();
        e.Vault.Prepare();
        var reflected = Set("reflection", Body + "\n")!;
        var path = e.Write("N.md", reflected);
        var capture = CheckVault.Capture("Next");
        e.Writer.Append(capture, path, "N");

        Assert.Contains($"reflection\n\n### Safari\n<!-- capture:{capture.Id:D}", CheckVault.Read(path));
        Assert.True(NoteParser.NeedsSourceHeading("Safari", reflected, CheckVault.Zone));
        var state = new NoteParser.SourceHeadingState();
        state.Consume(reflected, CheckVault.Zone);
        Assert.True(state.NeedsHeading("Safari", CheckVault.Zone));
    }

    [Fact]
    public void FencedThoughtCodeStaysLiteralInMarkdownAndRoundTrips()
    {
        const string code = "```c\n#include <x.h>\n<!-- literal -->\n\\path\n```";
        const string text = "# heading\n" + code + "\n\\# literal";
        var updated = Set(text, Body + "\n")!;

        Assert.Contains("\n" + code + "\n", updated);
        Assert.Equal(text, Assert.Single(NoteParser.Parse(updated, "N.md", "N", CheckVault.Zone).Blocks).Thought);
    }

    [Fact]
    public void ThoughtUpdatesSkipEmptyDuplicateCaptureFragments()
    {
        var original = Body + "\n";
        var fragment = "\n### Safari\n" + Marker + "\n\n \t\n";
        var updated = Set("reflection", original + fragment)!;
        var thoughtOnly = Marker + "\n\n" + CaptureFormat.ThoughtBlock(Id, "old", CheckVault.Now, CheckVault.Zone);

        Assert.Equal(Set("reflection", original) + fragment, updated);
        Assert.Equal("reflection", Assert.Single(NoteParser.Parse(updated, "N.md", "N", CheckVault.Zone).Blocks).Thought);
        Assert.Null(Set("reflection", Marker + "\n\n"));
        var updatedThoughtOnly = Set("new", thoughtOnly + fragment)!;
        Assert.Equal("new", Assert.Single(NoteParser.Parse(updatedThoughtOnly, "N.md", "N", CheckVault.Zone).Blocks).Thought);
    }

    [Fact]
    public void AutoClosedThoughtFenceStaysOutOfParsedThought()
    {
        const string openFence = "# heading\n~~~~c\n#include <x.h>";
        const string closedFence = openFence + "\n~~~~";
        var updated = Set(openFence, Body + "\n\n" + Next)!;
        var blocks = NoteParser.Parse(updated, "N.md", "N", CheckVault.Zone).Blocks;
        var explicitlyClosed = Set(closedFence, Body + "\n")!;

        Assert.Contains("\n~~~~\n\n### Next\n", updated);
        Assert.Equal(2, blocks.Count);
        Assert.Equal(openFence, blocks[0].Thought);
        Assert.Equal(closedFence, Assert.Single(NoteParser.Parse(explicitlyClosed, "N.md", "N", CheckVault.Zone).Blocks).Thought);
    }

    [Fact]
    public void ExactBlockAndMiddleInsertionPreserveSuffixAndRoundTrip()
    {
        const string text = "  Reflect é\nnext \n\t";
        const string thought = "<!-- thought:a1b2c3d4-0000-4000-8000-00000000000f at=2026-10-13T14:30:00+05:30 -->\n**My thought**\n\n  Reflect é\nnext";
        Assert.Equal(thought + "\n", CaptureFormat.ThoughtBlock(Id, text, CheckVault.Now, CheckVault.Zone));
        var original = Body + "\n\n\n" + Next;
        var inserted = Body + "\n\n" + thought + "\n\n\n" + Next;
        Assert.Equal(inserted, Set(text, original));
        Assert.Equal(original, Set(null, inserted));
        Assert.Equal(original, Set(null, original));
    }

    [Fact]
    public void LastCaptureReplaceAndBlankRemovalKeepOneFinalNewline()
    {
        var original = Body + "\n";
        var inserted = Set("old", original)!;
        var replaced = Set("new", inserted)!;
        Assert.Equal(Set("new", original), replaced);
        Assert.EndsWith("new\n", replaced);
        Assert.False(replaced.EndsWith("\n\n", StringComparison.Ordinal));
        Assert.DoesNotContain("old", replaced);
        Assert.Equal(original, Set(" \n\t", replaced));
    }

    [Fact]
    public void FoundationWhitespaceIsBlankWhileThoughtBodyPreservesZeroWidthSpace()
    {
        var original = Body + "\n\u200b\n";
        Assert.Equal(original, Set("\u200b", original));
        var inserted = Set("reflect\u200b", original)!;
        Assert.Contains("reflect\u200b", inserted);
        Assert.Equal(original, Set("\u200b\n", inserted));
    }

    [Fact]
    public void MissingAndNoteIdentitiesAreRejectedAndDuplicateEditsOnlyLast()
    {
        Assert.Null(Set("thought", Body, Guid.NewGuid()));
        Assert.Null(Set("thought", Body.Replace("<!-- capture:", "<!-- note:", StringComparison.Ordinal)));
        var first = Body + "\n\n";
        var updated = Set("last", first + Marker + "\n\nsecond\n")!;
        Assert.StartsWith(first, updated);
        var block = Assert.Single(NoteParser.Parse(updated, "N.md", "N", CheckVault.Zone).Blocks);
        Assert.Equal("second", block.Body);
        Assert.Equal("last", block.Thought);
    }

    [Theory]
    [InlineData("hello", "reflect")]
    [InlineData("![](assets/a.png)", "reflect")]
    [InlineData("", "reflect")]
    public void ParserSplitsThoughtAndKeepsEmptyCapture(string body, string thought)
    {
        var contents = Marker + "\n\n" + body + "\n\n" + CaptureFormat.ThoughtBlock(Id, thought, CheckVault.Now, CheckVault.Zone);
        var block = Assert.Single(NoteParser.Parse(contents, "N.md", "N", CheckVault.Zone).Blocks);
        Assert.Equal(body, block.Body);
        Assert.Equal(thought, block.Thought);
        Assert.Equal(body.StartsWith("![](", StringComparison.Ordinal) ? BlockKind.Image : BlockKind.Text, block.Kind);
    }

    [Fact]
    public void WriterCallbacksMissingErrorsAndAppendAfterRewrite()
    {
        using var e = new CheckVault();
        e.Vault.Prepare();
        var path = e.Write("N.md", Body + "\n");
        var callbacks = new List<string>();
        var writer = new NoteWriter(e.Vault, CheckVault.Zone, beforeAppend: p => callbacks.Add("before:" + p),
            afterAppend: p => callbacks.Add("after:" + p));
        writer.SetThought("reflect", Id, path, CheckVault.Now);
        Assert.Equal(new[] { "before:" + path, "after:" + path }, callbacks);
        callbacks.Clear();
        writer.SetThought("reflect", Id, path, CheckVault.Now);
        Assert.Empty(callbacks);
        var before = File.ReadAllBytes(path);
        Assert.Equal(ThoughtWriteError.CaptureNotFound, Assert.Throws<ThoughtWriteException>(() => writer.SetThought("x", Guid.NewGuid(), path, CheckVault.Now)).Kind);
        Assert.Equal(before, File.ReadAllBytes(path));
        var missing = e.Vault.UrlForRelativePath("Missing.md");
        Assert.Throws<FileNotFoundException>(() => writer.SetThought("x", Id, missing, CheckVault.Now));
        Assert.False(File.Exists(missing));
        writer.SetThought(null, Id, path, CheckVault.Now);
        Assert.Equal(Body + "\n", CheckVault.Read(path));
        writer.Append(CheckVault.Capture(), path, "N");
        Assert.StartsWith(Body + "\n", CheckVault.Read(path));
    }

    [Fact]
    public void SearchFindsWordOnlyInThoughtAndDropsItAfterRemoval()
    {
        using var e = new CheckVault();
        e.Vault.Prepare();
        var path = e.Write("N.md", Body + "\n");
        e.Writer.SetThought("thoughtuniqueneedle", Id, path, CheckVault.Now);
        using var index = new SearchIndex(e.Vault, Path.Combine(e.Base, "search.sqlite"), CheckVault.Zone);
        index.Sync();
        Assert.Equal(Id, Assert.Single(index.Search("thoughtuniqueneedle")).CaptureID);
        var block = Assert.Single(index.EmbeddableBlocks(), b => b.Key.Contains(Id.ToString("D"), StringComparison.OrdinalIgnoreCase));
        Assert.StartsWith("thoughtuniqueneedle", block.Body, StringComparison.Ordinal);
        Assert.Empty(block.OcrText);
        var semanticHit = index.Hits([block.Key])[block.Key];
        Assert.Contains("thoughtuniqueneedle", semanticHit.Snippet, StringComparison.Ordinal);
        Assert.DoesNotContain("thoughtuniqueneedle", semanticHit.Body, StringComparison.Ordinal);

        e.Writer.SetThought("updatedtextthought", Id, path, CheckVault.Now);
        index.Reindex(path);
        var changedText = Assert.Single(index.EmbeddableBlocks(), b => b.Key == block.Key);
        Assert.StartsWith("updatedtextthought", changedText.Body, StringComparison.Ordinal);
        Assert.DoesNotContain("thoughtuniqueneedle", changedText.Body, StringComparison.Ordinal);
        e.Writer.SetThought(null, Id, path, CheckVault.Now);
        index.Reindex(path);
        Assert.Equal(semanticHit.Body, Assert.Single(index.EmbeddableBlocks(), b => b.Key == block.Key).Body);

        var imageId = Guid.NewGuid();
        var imagePath = Path.Combine(e.Vault.Root, "Image.md");
        e.Writer.Append(new(imageId, CheckVault.Now, CaptureContent.Image("assets/image.png"), new()), imagePath, "Image");
        e.Writer.SetThought("imagethoughtneedle", imageId, imagePath, CheckVault.Now);
        index.Reindex(imagePath);
        var image = Assert.Single(index.EmbeddableBlocks(), b => b.Key.Contains(imageId.ToString("D"), StringComparison.OrdinalIgnoreCase));
        Assert.Contains("imagethoughtneedle", image.OcrText, StringComparison.Ordinal);
        Assert.StartsWith("![](", image.Body, StringComparison.Ordinal);
        var imageHit = index.Hits([image.Key])[image.Key];
        Assert.Contains("imagethoughtneedle", imageHit.Snippet, StringComparison.Ordinal);
        Assert.Contains("![](", imageHit.Body, StringComparison.Ordinal);
        byte[] imageBytes = [1, 2, 3];
        File.WriteAllBytes(Path.Combine(e.Vault.AssetsUrl, "image.png"), imageBytes);
        Assert.True(index.SetImageText("assets/image.png", "ocrneedle", SearchIndex.ImageFingerprint(imageBytes)));
        Assert.Equal("imagethoughtneedle\n\nocrneedle", Assert.Single(index.EmbeddableBlocks(), b => b.Key == image.Key).OcrText);
        e.Writer.SetThought("updatedthoughtneedle", imageId, imagePath, CheckVault.Now);
        index.Reindex(imagePath);
        var updated = Assert.Single(index.EmbeddableBlocks(), b => b.Key == image.Key);
        Assert.Contains("updatedthoughtneedle", updated.OcrText, StringComparison.Ordinal);
        Assert.DoesNotContain("imagethoughtneedle", updated.OcrText, StringComparison.Ordinal);
        e.Writer.SetThought(null, imageId, imagePath, CheckVault.Now);
        index.Reindex(imagePath);
        Assert.Equal("ocrneedle", Assert.Single(index.EmbeddableBlocks(), b => b.Key == image.Key).OcrText);
        e.Writer.SetThought(null, Id, path, CheckVault.Now);
        index.Sync();
        Assert.Empty(index.Search("thoughtuniqueneedle"));
    }
}
