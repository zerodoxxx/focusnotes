using System.Text;
using CaptureApp.Core;
using Xunit;

namespace CaptureApp.Core.Tests;

public sealed class LongNoteCollisionTests
{
    [Fact]
    public async Task SaveAsNewReservesSuffixSpaceWithinBothLeafAndRelativePathLimits()
    {
        var folders = string.Join('/', Enumerable.Repeat(new string('d', 120), 7));
        (string Name, string NumberedStem)[] cases =
        [
            (new string('a', 120), new string('a', 118)),
            (new string('計', 72) + "abcd", new string('計', 72) + "ab"),
            (string.Concat(Enumerable.Repeat("😀", 55)), string.Concat(Enumerable.Repeat("😀", 54))),
            (folders + "/" + new string('n', 53), new string('n', 51))
        ];
        var token = TestContext.Current.CancellationToken;
        await Assert.AllAsync(cases, async row =>
        {
            using var e = new CheckVault(windowsRules: true);
            var original = CheckVault.Capture("# " + row.Name + "\nbody", CaptureContentKind.Note);
            var first = e.Service.PrepareNote(original, CheckVault.Zone);
            Assert.Equal(row.Name + ".md", e.Vault.NoteId(first.Destination.Url));
            var nested = row.Name.Contains('/');
            if (nested)
                Assert.Equal(NotePathName.MaximumRelativePathBytes, Encoding.UTF8.GetByteCount(row.Name));

            static void CheckStem(PreparedCapture prepared)
            {
                var stem = Path.GetFileNameWithoutExtension(prepared.Destination.Url);
                Assert.True(NoteTitle.Graphemes(stem).Count <= 120);
                Assert.True(Encoding.UTF8.GetByteCount(stem) <= 220);
            }

            CheckStem(first);
            foreach (var suffix in new[] { 2, 3 })
            {
                var next = await Task.Run(() => e.Service.PrepareNote(original with { Id = Guid.NewGuid() },
                    CheckVault.Zone, newNote: true), token).WaitAsync(TimeSpan.FromSeconds(5), token);
                Assert.True(next.CreatesNote);
                Assert.Equal(Path.GetDirectoryName(first.Destination.Url), Path.GetDirectoryName(next.Destination.Url));
                Assert.Equal($"{row.NumberedStem} {suffix}.md", Path.GetFileName(next.Destination.Url));
                if (nested)
                    Assert.Equal(NotePathName.MaximumRelativePathBytes, Encoding.UTF8.GetByteCount(e.Vault.NoteId(next.Destination.Url)[..^3]));
                CheckStem(next);
            }
        });
    }
}
