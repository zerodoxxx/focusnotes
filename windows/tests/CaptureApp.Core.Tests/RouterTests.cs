using CaptureApp.Core;
using Xunit;

namespace CaptureApp.Core.Tests;

public sealed class RouterTests
{
    [Fact]
    public void AllRoutingPrioritiesAndCanonicalPaths()
    {
        using var e = new CheckVault(registry: true);
        e.Vault.Prepare();
        e.Write("Foo.md", "# Something Else\n");
        e.Write("Bar.md", "# Bar\n");
        e.Write("Science/Math/Trigonometry.md", "# Existing nested note\n");
        e.Write("Sessions/2026-10-13 Design.md", "# 2026-10-13 Design\n");
        e.Write("Sessions/2026-10-13 Standup.md", "# Standup\n");
        e.Write("Desktop/Journal.md", "# Journal\n", true);
        e.Vault.ExternalNoteRegistry!.Register("Desktop/Journal.md");
        var notes = e.Vault.ListNotes();
        Assert.Contains(notes, n => n.Title == "Journal");
        var session = new Session("Standup", "Sessions/2026-10-13 Standup.md", CheckVault.Now);
        var cases = new (string? Title, Session? Session, string Path, string Display, NoteKind Kind)[]
        {
            ("Journal", null, "Journal.md", "Journal", NoteKind.Note),
            ("Bar", null, "Bar.md", "Bar", NoteKind.Note),
            ("  bar  ", null, "Bar.md", "Bar", NoteKind.Note),
            ("Something Else", null, "Foo.md", "Something Else", NoteKind.Note),
            ("Foo", null, "Foo.md", "Foo", NoteKind.Note),
            ("Standup", null, session.NotePath, "Standup", NoteKind.Session),
            ("Inbox", session, "Inbox.md", "Inbox", NoteKind.Inbox),
            ("", session, session.NotePath, "Standup", NoteKind.Session),
            (null, null, "Inbox.md", "Inbox", NoteKind.Inbox),
            (" \t ", null, "Inbox.md", "Inbox", NoteKind.Inbox),
            ("New title", session, "New title.md", "New title", NoteKind.Note),
            ("science/math/trigonometry", session, "Science/Math/Trigonometry.md", "trigonometry", NoteKind.Note)
        };
        foreach (var row in cases)
        {
            var result = Router.Destination(row.Title, row.Session, notes, e.Vault);
            Assert.Equal(e.Vault.UrlForRelativePath(row.Path), result.Url);
            Assert.Equal(row.Display, result.Title);
            Assert.Equal(row.Kind, result.Kind);
        }

        e.Write("Root standup.md", "# Standup\n");
        Assert.Equal(NoteKind.Note, Router.Destination("Standup", null, e.Vault.ListNotes(), e.Vault).Kind);
        var home = Router.Destination("/Desktop/science/math/trigonometry", null, notes, e.Vault);
        Assert.Equal(Path.GetFullPath(Path.Combine(e.Home, "Desktop/science/math/trigonometry.md")), home.Url);
        Assert.Equal("trigonometry", home.Title);
        Assert.Equal(NoteKind.Note, home.Kind);
        Assert.Throws<NotePathNameException>(() => Router.Destination("science/../escape", null, notes, e.Vault));
    }

    [Fact]
    public void AmbiguityListsOnlyTheHighestPriorityMatchesInPathOrder()
    {
        using var e = new CheckVault();
        e.Vault.Prepare();
        e.Write("Sessions/2026-10-13 Standup.md", "# Standup\n");
        e.Write("Sessions/2026-10-14 Standup.md", "# Standup\n");
        e.Write("Archive/Standup.md", "# Standup\n");

        void AssertCandidates(NoteKind kind, params string[] paths)
        {
            var failure = Assert.Throws<RouterAmbiguousException>(() =>
                Router.Destination(" STANDUP ", null, e.Vault.ListNotes(), e.Vault));
            Assert.Equal(paths.Select(path => e.Vault.UrlForRelativePath(path)), failure.Candidates.Select(c => c.Url));
            Assert.All(failure.Candidates, c => Assert.Equal(kind, c.Kind));
        }

        AssertCandidates(NoteKind.Session, "Sessions/2026-10-13 Standup.md", "Sessions/2026-10-14 Standup.md");
        var first = e.Write("Standup.md", "# Standup\n");
        var root = Router.Destination("standup", null, e.Vault.ListNotes(), e.Vault);
        Assert.Equal(first, root.Url);
        Assert.Equal(NoteKind.Note, root.Kind);
        e.Write("Standup 2.md", "# Standup\n");
        AssertCandidates(NoteKind.Note, "Standup 2.md", "Standup.md");
    }

    [Fact]
    public void TypedAndChosenTitlesUseTheSameWindowsFallbackForMalformedPaths()
    {
        using var e = new CheckVault(windowsRules: true);
        e.Vault.Prepare();
        var notes = e.Vault.ListNotes();
        TypedNote Typed(string title) => new("# " + title + "\nBody", CheckVault.Now, CheckVault.Zone, e.Vault.NamingRules);

        (string Title, string Stem)[] flat =
        [
            ("pros / cons", "pros - cons"), ("pros \\ cons", "pros - cons"), ("TODO/", "TODO-"),
            ("TODO\\", "TODO-"), ("a//b", "a--b"), ("https://example.com/page", "https---example.com-page"),
            ("Read https://x.com", "Read https---x.com")
        ];
        Assert.All(flat, row =>
        {
            Assert.Equal(row.Stem, Typed(row.Title).PathName!.LeafName);
            var result = Router.Destination(row.Title, null, notes, e.Vault);
            Assert.Equal(e.Vault.UrlForRelativePath(row.Stem + ".md"), result.Url);
            Assert.Equal(NoteTitle.CleanTitle(row.Title), result.Title);
            Assert.Equal(NoteKind.Note, result.Kind);
        });

        Assert.All(new[] { "..", "a/..", "CON", @"C:\Notes\a", @"C:\Users\me\Note" }, title =>
        {
            var typed = Typed(title);
            Assert.Null(typed.PathName);
            Assert.Equal(NotePathNameError.InvalidComponent, typed.PathNameError);
            Assert.Throws<NotePathNameException>(() => Router.Destination(title, null, notes, e.Vault));
        });
    }
}
