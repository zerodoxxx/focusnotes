using System.Text;
using CaptureApp.Core;
using Xunit;

namespace CaptureApp.Core.Tests;

public sealed class NoteTitleTests
{
    private static readonly VaultNamingRules Mac = new()
    {
        WindowsRules = false
    };

    [Fact]
    public void WhitespaceCaseAccentsAndDistinctTitles()
    {
        Assert.Equal("Rate Limiting", NoteTitle.CleanTitle("  Rate   Limiting \n"));
        Assert.Equal(NoteTitle.MatchKey("rate limiting"), NoteTitle.MatchKey("  Rate   Limiting "));
        Assert.Equal(NoteTitle.MatchKey("cafe"), NoteTitle.MatchKey("Café"));
        Assert.Equal(NoteTitle.MatchKey("CAFE"), NoteTitle.MatchKey("Cafe\u0301"));
        Assert.NotEqual(NoteTitle.MatchKey("Foo"), NoteTitle.MatchKey("Foo 2"));
        Assert.Equal("strasse", NoteTitle.MatchKey("Straße"));
        Assert.Equal("σ", NoteTitle.MatchKey("ς"));
        Assert.Equal("ff", NoteTitle.MatchKey("ﬀ"));
        Assert.Equal("a", NoteTitle.MatchKey("Ａ"));
        Assert.Equal("①", NoteTitle.MatchKey("①"));
        Assert.Equal("²", NoteTitle.MatchKey("²"));
    }

    [Fact]
    public void PathsPreserveFoldersWhileFlatNamesReplaceSeparators()
    {
        Assert.Equal(NotePathNameError.EmptyPath, Assert.Throws<NotePathNameException>(() => NoteTitle.PathName("/", Mac)).Kind);
        Assert.Equal("a-b-c", NoteTitle.FileStem("a/b:c"));
        Assert.Equal("a-b", NoteTitle.FileStem("a\\b"));
        Assert.Equal("Plan-X", NoteTitle.FileStem("Plan\aX"));
        var relative = NoteTitle.PathName(" science / math / trigonometry ", Mac);
        Assert.Equal(NotePathScope.Vault, relative.Scope);
        Assert.Equal(["science", "math", "trigonometry"], relative.Components);
        Assert.Equal("trigonometry", relative.DisplayTitle);
        Assert.Equal(["science", "math-trig"], NoteTitle.PathName("science/math:trig", Mac).Components);
        Assert.Equal(NotePathNameError.TooDeep, Assert.Throws<NotePathNameException>(() => NoteTitle.PathName(string.Join('/', Enumerable.Repeat("x", 33)), Mac)).Kind);
        Assert.Equal(NotePathNameError.TooLong, Assert.Throws<NotePathNameException>(() => NoteTitle.PathName(string.Join('/', Enumerable.Repeat(new string('x', 120), 8)), Mac)).Kind);
    }

    [Fact]
    public void UnicodeStemsLeaveRoomForCollisionSuffixesOnDisk()
    {
        var accepted = "a" + new string('\u0301', 31);
        using var env = new CheckVault();
        env.Vault.Prepare();
        foreach (var title in new[]
        {
            string.Concat(Enumerable.Repeat("👨‍👩‍👧‍👦", 40)),
            "a" + new string('\u0301', 500),
            accepted,
            "a" + new string('\u0301', 32),
            "a" + new string('\u0344', 16)
        })
        {
            var stem = NoteTitle.FileStem(title);
            Assert.InRange(Encoding.UTF8.GetByteCount(stem), 1, 220);
            var first = env.Vault.UniqueNoteUrl(title);
            CheckVault.WriteAbsolute(first, "# Unicode\n");
            var second = env.Vault.UniqueNoteUrl(title);
            Assert.NotEqual(first, second);
            Assert.True(Encoding.UTF8.GetByteCount(Path.GetFileName(second)) <= 255);
            CheckVault.WriteAbsolute(second, "# Unicode 2\n");
        }
    }
}
