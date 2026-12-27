using System.Text.Json;
using CaptureApp.AppCore.Shell;
using CaptureApp.Core;
using CaptureApp.Core.Index;
using Xunit;

namespace CaptureApp.AppCore.Tests;

public sealed class SessionReviewTests
{
    private static readonly DateTimeOffset Start = new(2026, 10, 5, 10, 4, 0, TimeSpan.Zero);

    [Fact]
    public async Task ReviewNoticesDistinguishAnAppendFromAThoughtEditOrAnUnchangedFile()
    {
        using var temp = new TempDirectory();
        using var pipeline = TestPipeline.Open(temp);
        var session = pipeline.StartSession("Reading");
        SessionReview Read() => SessionReview.Read(pipeline.Vault, session.NotePath, pipeline.TimeZone);
        var before = Read();
        var capture = pipeline.Commit(pipeline.PrepareText("Passage", new(), createdAt: Start));
        var added = Read();
        Assert.Equal("New captures available", added.UpdateNoticeSince(before));
        Assert.Null(Read().UpdateNoticeSince(added));
        await pipeline.SetThoughtAsync("Read it again", capture.CaptureId, capture.Destination.Url);
        Assert.Equal("Session changed", Read().UpdateNoticeSince(added));
    }

    [Fact]
    public void OrdersByInstantWithFileOrderForTiesAndGroupsByDocumentAcrossHeadings()
    {
        using var temp = new TempDirectory();
        using var pipeline = TestPipeline.Open(temp);
        var session = pipeline.StartSession("Study/Scheduling");
        void Add(string body, string url, int minutes, string title = "Article") =>
            pipeline.Commit(pipeline.PrepareText(body, new("Edge", title, url), createdAt: Start.AddMinutes(minutes)));
        Add("later", "https://site.test/read?id=2", 8);
        Add("first", "https://SITE.test/read?id=1#:~:text=first", 0);
        Add("other path", "https://site.test/Read?id=1", 4);
        Add("second", "https://site.test/read?id=1#part-two", 8, "Changed heading");

        var review = SessionReview.Read(pipeline.Vault, session.NotePath, pipeline.TimeZone);

        Assert.Equal("Scheduling", review.Title);
        Assert.Equal(["first", "other path", "later", "second"], review.ByTime.Select(entry => entry.Excerpt));
        Assert.Equal(["first", "second", "other path", "later"], review.BySource.Select(entry => entry.Excerpt));
        Assert.Equal("https://site.test/read?id=1#:~:text=first", review.ByTime[0].Link?.Target);
        Assert.Equal("https://site.test/read?id=1#part-two", review.ByTime[3].Link?.Target);
    }

    [Fact]
    public void KeepsEscapedTextDirectiveAndQueryIntactForTheBrowser()
    {
        const string url = "https://site.test/read?q=A%2DB#intro:~:text=round%2Drobin%20scheduling";
        var entry = Assert.Single(ReadBlocks(("Article", "Edge", $"[Source](<{url}>)\n\nClip")).ByTime);
        Assert.Equal(url, entry.Link?.Target);
    }

    [Fact]
    public void ASourcePastedDirectlyAboveAnExcerptRetainsItsLocation()
    {
        const string url = "https://example.org/paper_(draft)#intro";
        var entry = Assert.Single(ReadBlocks(("Paper", "Reader", $"[Source](<{url}>)\nAn excerpt")).ByTime);
        Assert.Equal(url, entry.Link?.Target);
        Assert.Equal("An excerpt", entry.Excerpt);
    }

    [Theory]
    [InlineData("[Source](<file:///C:/Docs/Paper.pdf>) · page 12", @"C:\Docs\Paper.pdf", 12)]
    [InlineData("[Source](<https://example.org/reading#intro>)", "https://example.org/reading#intro", null)]
    public async Task RemovingTheExcerptKeepsTheSourceAndThought(string source, string target, int? page)
    {
        using var temp = new TempDirectory();
        using var pipeline = TestPipeline.Open(temp);
        var session = pipeline.StartSession("Reading");
        var saved = pipeline.Commit(pipeline.PrepareText($"{source}\n\nremove me", new()));
        var file = saved.Destination.Url;
        await pipeline.SetThoughtAsync("keep me", saved.CaptureId, file);
        File.WriteAllText(file, File.ReadAllText(file).Replace("remove me", ""));

        var entry = Assert.Single(SessionReview.Read(pipeline.Vault, session.NotePath, pipeline.TimeZone).ByTime);
        Assert.Equal(target, entry.Link?.Target);
        Assert.Equal(page, entry.Link?.Page);
        Assert.Equal("", entry.Excerpt);
        Assert.Equal("keep me", entry.Thought);
        Assert.Null(entry.AssetPath);
    }

    [Fact]
    public void ImageMarkdownImmediatelyBelowASourceRemainsText()
    {
        var entry = Assert.Single(ReadBlocks(("Paper", "Reader", "[Source](<https://example.org/paper>)\n![](../assets/shot.png)")).ByTime);
        Assert.Equal("![](../assets/shot.png)", entry.Excerpt);
        Assert.Null(entry.AssetPath);
    }

    [Fact]
    public void KeepsImagesAndGroupsPdfPagesWithoutCombiningDifferentDocuments()
    {
        var review = ReadBlocks(
            ("Paper", "Reader", "[Source](<file:///C:/Notes/Paper%20A.pdf>) · page 12\n\n![](../assets/shot.png)"),
            ("Paper", "Reader", "[Source](<file:///C:/Other/Paper%20A.pdf>) · page 8\n\nother"),
            ("Other title", "Reader", "[Source](<file:///C:/Notes/Paper%20A.pdf>) · page 42\n\nlast"));

        Assert.Equal("assets/shot.png", review.BySource[0].AssetPath);
        Assert.Equal(@"C:\Notes\Paper A.pdf", review.BySource[0].Link?.Target);
        Assert.Contains("12", review.BySource[0].Link?.Label);
        Assert.Equal("last", review.BySource[1].Excerpt);
        Assert.Contains("42", review.BySource[1].Link?.Label);
        Assert.Equal("other", review.BySource[2].Excerpt);
    }

    [Fact]
    public void LocalhostPdfRequiresADriveRootAndUsesTheSameDocumentAsTheLocalFileUrl()
    {
        var review = ReadBlocks(
            ("Reader", "Reader", "[Source](<file://localhost/C:/Docs/Local.pdf>) · page 1\n\none"),
            ("Reader", "Reader", "[Source](<file:///C:/Docs/Local.pdf>) · page 2\n\ntwo"));
        Assert.All(review.ByTime, entry => Assert.Equal(@"C:\Docs\Local.pdf", entry.Link?.Target));
        Assert.Equal(review.ByTime[0].SourceKey, review.ByTime[1].SourceKey);
    }

    [Fact]
    public void KeepsForeignDocumentPageButNeverOpensItsPathOnWindows()
    {
        var entry = Assert.Single(ReadBlocks(("Preview (page 12)", "Preview",
            "[Source](<file:///Users/Reader/Operating%20Systems.pdf>) · page 12\n\nPassage")).BySource);
        Assert.Equal("Operating Systems.pdf", entry.Title);
        Assert.Equal("PDF", entry.Detail);
        Assert.Equal("Passage", entry.Excerpt);
        Assert.Equal("Page 12 · PDF unavailable on this device", entry.Link?.Label);
        Assert.Null(entry.Link?.Target);
    }

    [Fact]
    public void SameHeadingInUnrelatedAppsDoesNotMergeDifferentSources()
    {
        var review = ReadBlocks(("Home", "Reader", "first"), ("Home", "Editor", "second"), ("Home", "Reader", "third"));
        Assert.Equal(["first", "third", "second"], review.BySource.Select(entry => entry.Excerpt));
    }

    [Fact]
    public void PreservesHeadingAppAndUnknownFallbacksAndKeepsTypedMarkdownLiteral()
    {
        using var temp = new TempDirectory();
        using var pipeline = TestPipeline.Open(temp);
        var session = pipeline.StartSession("Study");
        var path = pipeline.Vault.ManagedUrl(session.NotePath);
        const string note = "[Source](<https://example.test/>)\n\nMy typed note";
        File.AppendAllText(path, Block("", "", "unknown") + Block("", "Reader", "from app")
            + Block("Topic", "Reader", "from heading") + Block("Other", "Reader", "elsewhere")
            + Block("Topic", "Reader", "again"));
        pipeline.Commit(pipeline.PrepareNote(note, new(), createdAt: Start.AddHours(1)));

        var review = SessionReview.Read(pipeline.Vault, session.NotePath, pipeline.TimeZone);

        Assert.Equal(["Unknown source", "Reader", "Topic", "Topic", "Other", "Typed note"],
            review.BySource.Select(entry => entry.Title));
        var typed = review.ByTime[^1];
        Assert.True(typed.IsNote);
        Assert.Equal(note, typed.Excerpt);
        Assert.Null(typed.Link);
    }

    [Fact]
    public async Task ListsUnindexedNestedSessionsAndRereadsOnlyTheChosenFileWithoutActivation()
    {
        using var temp = new TempDirectory();
        using var pipeline = TestPipeline.Open(temp);
        var ended = pipeline.StartSession("Past/Study");
        var saved = pipeline.Commit(pipeline.PrepareText("full text", new()));
        pipeline.EndSession();
        var active = pipeline.StartSession("New/Study");
        var vault = pipeline.Vault;
        var path = vault.ManagedUrl(ended.NotePath);
        File.WriteAllText(path, File.ReadAllText(path).Replace("full text", "new excerpt"));
        var before = File.ReadAllBytes(path);
        var choices = SessionReview.Choices(vault);
        Assert.Equal([active.NotePath, ended.NotePath], choices.Select(s => s.NotePath).Order());
        Assert.Empty(SessionReview.Read(vault, active.NotePath, pipeline.TimeZone).ByTime);
        var review = SessionReview.Read(vault, ended.NotePath, pipeline.TimeZone);
        Assert.Equal("new excerpt", review.Find(saved.CaptureId)?.Excerpt);
        Assert.Equal(before, File.ReadAllBytes(path));

        await pipeline.SetThoughtAsync("new thought", saved.CaptureId, path);
        var updated = SessionReview.Read(vault, ended.NotePath, pipeline.TimeZone);
        Assert.Equal("new thought", updated.Find(saved.CaptureId)?.Thought);
        File.WriteAllText(path, "# Study\n" + Block("Topic", "Reader", "new excerpt"));
        Assert.Null(SessionReview.Read(vault, ended.NotePath, pipeline.TimeZone).Find(saved.CaptureId));
        Assert.Equal(active, pipeline.CurrentSession());
        Assert.ThrowsAny<IOException>(() => SessionReview.Read(vault, Vault.InboxFileName, pipeline.TimeZone));
        Assert.ThrowsAny<IOException>(() => SessionReview.Read(vault, "Sessions/missing.md", pipeline.TimeZone));
    }

    [Fact]
    public async Task ReviewWritesOnlyToTheSelectedSessionEvenWhenIndexPointsToACopy()
    {
        using var temp = new TempDirectory();
        using var pipeline = TestPipeline.Open(temp);
        var coordinator = new CaptureCoordinator(pipeline, new HeadlessCaptureHost());
        pipeline.StartSession("Original");
        var saved = pipeline.Commit(pipeline.PrepareText("excerpt", new()));
        var copy = pipeline.StartSession("Copy");
        var copyPath = pipeline.Vault.ManagedUrl(copy.NotePath);
        var original = File.ReadAllBytes(saved.Destination.Url);
        File.WriteAllBytes(copyPath, original);
        Assert.Equal("Sessions/Original.md", pipeline.NotePathFor(saved.CaptureId));

        var composer = new ThoughtComposer(coordinator.SetThoughtAsync);
        composer.Begin(saved.CaptureId, null, () => Task.FromResult(copyPath));
        var result = await composer.SaveAsync(saved.CaptureId, "for this copy", coordinator.SetReviewThoughtAsync);

        Assert.IsType<ThoughtSaveOutcome.Saved>(result);
        Assert.Equal(original, File.ReadAllBytes(saved.Destination.Url));
        Assert.Equal("for this copy", SessionReview.Read(pipeline.Vault, copy.NotePath, pipeline.TimeZone).Find(saved.CaptureId)?.Thought);
    }

    [Fact]
    public void OnlySessionSearchResultsWithIdsHaveAReviewTarget()
    {
        using var temp = new TempDirectory();
        using var pipeline = TestPipeline.Open(temp);
        pipeline.StartSession("Topic");
        var capture = pipeline.Commit(pipeline.PrepareText("excerpt", new()));
        var hit = Assert.IsType<SearchHit>(pipeline.Index.Capture(capture.CaptureId));

        Assert.Equal(capture.CaptureId, SessionReview.Target(hit));
        Assert.Equal(capture.CaptureId, SessionReview.Target(hit with { BlockKind = BlockKind.Note }));
        Assert.Null(SessionReview.Target(hit with { NoteKind = NoteKind.Note }));
        Assert.Null(SessionReview.Target(hit with { NoteKind = NoteKind.Inbox }));
        Assert.Null(SessionReview.Target(hit with { CaptureID = null }));
    }

    [Theory]
    [InlineData("[Source](<file://remote/Docs/Paper.pdf>)")]
    [InlineData("[Source](<file://localhost/share/Paper.pdf>)")]
    [InlineData("[Source](<file:////remote/share/Paper.pdf>)")]
    [InlineData("[Source](<file:///C:/Docs/unsafe.exe>)")]
    [InlineData("[Source](<file:///C:/Docs/unsafe.exe:stream.pdf>)")]
    [InlineData("[Source](<file:///C:/Docs/Paper.pdf%00.exe.pdf>)")]
    [InlineData("[Source](<file:///C:/Docs/%2E%2E/Paper.pdf>)")]
    [InlineData("[Source](<file:///C:/Docs/%2Fremote/Paper.pdf>)")]
    [InlineData("[Source](<file:///C:/Docs/Paper.pdf#other>)")]
    [InlineData("[Source](<file:///C:/Docs/%5C%5Cremote/share/Paper.pdf>)")]
    [InlineData("[Source](<file:///C:/Docs/CON.pdf>)")]
    [InlineData("[Source](<file:///C:/Docs/a.pdf>) · page 0")]
    [InlineData("[Source](<file:///C:/Docs/a.pdf?other.exe>)")]
    [InlineData("[Source](<javascript:alert>)")]
    [InlineData("[Source](<https://user:pw@site.test/page>)")]
    [InlineData("[Source](<https://site.test/bad%GG>)")]
    [InlineData("[Source](<https://site.test/x>) trailing")]
    [InlineData("body\n\n[Source](<https://site.test/x>)")]
    public void MalformedAndUnsafeLocationsNeverProvideAnOpenAction(string line)
    {
        var entry = Assert.Single(ReadBlocks(("Heading", "App", line + "\n\nVisible excerpt")).ByTime);
        Assert.Null(entry.Link?.Target);
        Assert.Contains("Visible excerpt", entry.Excerpt);
    }

    [Fact]
    public void SharedFixtureMatchesChronologyGroupingAndProvenance()
    {
        var directory = new DirectoryInfo(AppContext.BaseDirectory);
        while (directory is not null && !File.Exists(Path.Combine(directory.FullName, "Package.swift")))
            directory = directory.Parent;
        Assert.NotNull(directory);
        var fixtures = Path.Combine(directory.FullName, "conformance", "session-review");
        using var expected = JsonDocument.Parse(File.ReadAllText(Path.Combine(fixtures, "expected.json")));
        var root = expected.RootElement;
        using var temp = new TempDirectory();
        using var pipeline = TestPipeline.Open(temp);
        var session = pipeline.StartSession("Shared review");
        File.WriteAllText(pipeline.Vault.ManagedUrl(session.NotePath), File.ReadAllText(Path.Combine(fixtures, "session.md")));
        var review = SessionReview.Read(pipeline.Vault, session.NotePath, TimeZoneInfo.Utc);
        static string?[] Strings(JsonElement value) => value.EnumerateArray().Select(x => x.GetString()).ToArray();
        Assert.Equal(root.GetProperty("captureIDs").EnumerateArray().Select(x => x.GetGuid()), review.ByTime.Select(x => x.Id));
        Assert.Equal(Strings(root.GetProperty("timeline")), review.ByTime.Select(x => x.Excerpt));
        var groups = review.ByTime.GroupBy(x => x.SourceKey).Select(g => g.Select(x => x.Excerpt).ToArray()).ToArray();
        var expectedGroups = root.GetProperty("groups").EnumerateArray().Select(Strings).ToArray();
        Assert.Equal(expectedGroups.Length, groups.Length);
        for (var i = 0; i < groups.Length; i++) Assert.Equal(expectedGroups[i], groups[i]);
        Assert.Equal(expectedGroups.SelectMany(group => group), review.BySource.Select(x => x.Excerpt));
        Assert.Equal(Strings(root.GetProperty("windowsLabels")), review.ByTime.Select(x => x.Link?.Label));
        Assert.Equal(Strings(root.GetProperty("sources")), review.ByTime.Select(x => x.Title));
        Assert.Equal(Strings(root.GetProperty("details")), review.ByTime.Select(x => x.Detail));
        Assert.Equal(root.GetProperty("pages").EnumerateArray().Select(x => x.ValueKind == JsonValueKind.Null ? (int?)null : x.GetInt32()),
            review.ByTime.Select(x => x.Link?.Page));
        Assert.Equal(root.GetProperty("thought").GetString(), review.ByTime[0].Thought);
        Assert.Equal(root.GetProperty("asset").GetString(), review.ByTime[1].AssetPath);
        var links = Strings(root.GetProperty("links"));
        Assert.Equal(links[0], review.ByTime[0].Link?.Target);
        Assert.Equal(links[2], review.ByTime[2].Link?.Target);
    }

    [Theory]
    [InlineData("#:~:text=secret", "Open passage")]
    [InlineData("#%73ecret", "Open passage")]
    [InlineData("#12345", "Open passage")]
    [InlineData("", "Open source")]
    [InlineData("#choosing-a-time-slice", "Choosing a time slice")]
    [InlineData("#part-two:~:text=private%20text", "Part two")]
    public void LabelsOnlySuitableSectionSlugs(string fragment, string expected)
    {
        var entry = Assert.Single(ReadBlocks(("Article", "Reader", $"[Source](<https://example.org/{fragment}>)\n\nClip")).ByTime);
        Assert.Equal(expected, entry.Link?.Label);
        Assert.Equal("https://example.org/" + fragment, entry.Link?.Target);
    }

    [Fact]
    public void DoesNotDisplayOverlongSectionNames()
    {
        var fragment = "#" + new string('a', 81);
        var entry = Assert.Single(ReadBlocks(("Article", "Reader", $"[Source](<https://example.org/{fragment}>)\n\nClip")).ByTime);
        Assert.Equal("Open passage", entry.Link?.Label);
    }

    [Fact]
    public void ChoicesAreMostRecentFirstWithPathAsTieBreaker()
    {
        using var temp = new TempDirectory();
        using var pipeline = TestPipeline.Open(temp);
        var older = pipeline.StartSession("Z older");
        var tiedZ = pipeline.StartSession("Z tied");
        var tiedA = pipeline.StartSession("A tied");
        var oldTime = new DateTime(2026, 1, 1, 0, 0, 0, DateTimeKind.Utc);
        File.SetLastWriteTimeUtc(pipeline.Vault.ManagedUrl(older.NotePath), oldTime);
        File.SetLastWriteTimeUtc(pipeline.Vault.ManagedUrl(tiedZ.NotePath), oldTime.AddDays(1));
        File.SetLastWriteTimeUtc(pipeline.Vault.ManagedUrl(tiedA.NotePath), oldTime.AddDays(1));
        Assert.Equal([tiedA.NotePath, tiedZ.NotePath, older.NotePath], SessionReview.Choices(pipeline.Vault).Select(x => x.NotePath));
    }

    private static SessionReview ReadBlocks(params (string Heading, string App, string Body)[] blocks)
    {
        using var temp = new TempDirectory();
        using var pipeline = TestPipeline.Open(temp);
        var session = pipeline.StartSession("Study");
        File.AppendAllText(pipeline.Vault.ManagedUrl(session.NotePath),
            string.Concat(blocks.Select(b => Block(b.Heading, b.App, b.Body))));
        return SessionReview.Read(pipeline.Vault, session.NotePath, pipeline.TimeZone);
    }

    private static string Block(string heading, string app, string body) =>
        CaptureFormat.Block(new(Guid.NewGuid(), Start, CaptureContent.Text(body), new(app, heading)),
            "Sessions", TimeZoneInfo.Utc, includeSourceHeading: heading.Length > 0);
}
