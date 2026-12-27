using System.Diagnostics;
using System.Globalization;
using System.Runtime.InteropServices;
using CaptureApp.Core.Index;
using Microsoft.Data.Sqlite;
using Xunit;

namespace CaptureApp.Core.Tests;

public sealed class IndexTests
{
    [Fact]
    public void StartupSyncDetectsReplacementWithPreservedSizeAndModificationTime()
    {
        using var e = new CheckVault();
        var note = e.Write("Report.md", "originalword");
        File.SetLastWriteTimeUtc(note, CheckVault.Now.UtcDateTime);
        var cache = Path.Combine(e.Base, "index.sqlite");
        using (var index = new SearchIndex(e.Vault, cache, CheckVault.Zone))
        {
            Assert.Equal(1, index.Sync().Added);
        }

        CheckVault.AtomicReplace(note, "replacedword");
        File.SetLastWriteTimeUtc(note, CheckVault.Now.UtcDateTime);
        using var reopened = new SearchIndex(e.Vault, cache, CheckVault.Zone);
        Assert.Equal(1, reopened.Sync().Updated);
        Assert.Empty(reopened.Search("originalword"));
        Assert.Single(reopened.Search("replacedword"));
        Assert.Equal(1, reopened.Sync().Unchanged);
    }

    [Fact]
    public void LegacyNotesRefreshOnceAndRetainImageText()
    {
        using var e = new CheckVault();
        byte[] png = [1, 2, 3];
        var image = e.Service.SaveImage(png, new());
        var cache = Path.Combine(e.Base, "index.sqlite");
        using (var index = new SearchIndex(e.Vault, cache, CheckVault.Zone))
        {
            Assert.Equal(1, index.Sync().Added);
            var path = Assert.Single(index.AssetsMissingText());
            Assert.True(index.SetImageText(path, "retainedocr", SearchIndex.ImageFingerprint(png)));
        }

        using (var connection = new SqliteConnection(new SqliteConnectionStringBuilder { DataSource = cache, Pooling = false }.ToString()))
        {
            connection.Open();
            using var command = connection.CreateCommand();
            command.CommandText = "ALTER TABLE notes DROP COLUMN source_version";
            command.ExecuteNonQuery();
        }

        using var upgraded = new SearchIndex(e.Vault, cache, CheckVault.Zone);
        Assert.Equal(1, upgraded.Sync().Updated);
        Assert.Equal(image.CaptureId, Assert.Single(upgraded.Search("retainedocr")).CaptureID);
        Assert.Equal(1, upgraded.Sync().Unchanged);
    }

    [Fact]
    public void BundledSQLiteMeetsTheFTS5SecurityFloor()
    {
        Assert.True(SQLiteVersion.Number >= 3_053_002, $"Bundled SQLite {SQLiteVersion.String} is below 3.53.2.");
        Assert.Equal(3, Version.Parse(SQLiteVersion.String).Major);
        SearchIndex.ProbeFullTextSearch();
    }

    [Fact]
    public void SyncSearchOCRAndEmbeddingOperationsMatchTheCoreIndexContract()
    {
        using var e = new CheckVault();
        var vault = e.Vault;
        vault.Prepare();
        var early = new DateTimeOffset(2026, 10, 13, 10, 4, 0, TimeSpan.FromHours(5.5));
        var latest = new DateTimeOffset(2026, 10, 13, 15, 0, 0, TimeSpan.FromHours(5.5));

        e.Service.SaveText("inboxpollen early", new());
        var rootSave = e.Service.SaveText("A token bucket controls request rates. Café 😀 readers enjoy coffee. Extra words give this snippet enough context to read.", new("Safari", "Reference"), "Café Networks");
        e.Service.SaveText("The token economy has unrelated words.", new(), "Other");
        var active = e.Sessions.Start("Café Session");
        e.Service.SaveText("A token bucket session explanation.", new("Xcode"));
        var latestId = Guid.NewGuid();
        var sessionUrl = vault.UrlForRelativePath(active.NotePath);
        e.Writer.Append(new(latestId, latest, CaptureContent.Text("newestcapture " + string.Concat(Enumerable.Repeat("😀", 160))), new()), sessionUrl, active.Name);
        e.Service.SaveImage([1, 2, 3, 4], new("Preview"), "Café Networks");

        var rootUrl = rootSave.Destination.Url;
        var rootPath = Path.GetFileName(rootUrl);
        var manualUrl = e.Write("Manual.md", "# Café Manual\n\nA documentunique deletedterm paragraph.\n### ordinary heading\nHand edited content.\n");
        var fallbackUrl = e.Write("No Title.md", "fallbackunique first line\n\nsecond paragraph");
        e.Write("science/math/Nested.md", "nestedindexneedle from a deeply nested note.\n");
        e.Write("ASSETS/docs/Asset note.md", "# Private asset note\n\ncasevariantassetssecret\n");
        File.SetLastWriteTimeUtc(rootUrl, early.UtcDateTime);
        File.SetLastWriteTimeUtc(sessionUrl, early.AddSeconds(60).UtcDateTime);
        File.SetLastWriteTimeUtc(manualUrl, early.AddSeconds(120).UtcDateTime);
        var sourceNotes = vault.ListNotes().ToDictionary(note => note.Url, note => File.ReadAllBytes(note.Url), StringComparer.Ordinal);
        var databasePath = Path.Combine(e.Base, "Cache", "nested", "search.sqlite");

        using var index = new SearchIndex(vault, databasePath, CheckVault.Zone);
        var first = index.Sync();
        Assert.Equal(new SyncStats(7, 0, 0, 0), first);
        Assert.Empty(index.Search("casevariantassetssecret"));
        Assert.Equal(new SyncStats(0, 0, 0, 7), index.Sync());
        foreach (var (path, bytes) in sourceNotes)
        {
            Assert.Equal(bytes, File.ReadAllBytes(path));
        }

        var prefix = index.Search("toke");
        Assert.Equal(3, prefix.Count);
        Assert.Contains(prefix, hit => hit.CaptureID == rootSave.CaptureId);
        var andHits = index.Search("token bucket");
        Assert.Equal(2, andHits.Count);
        Assert.DoesNotContain(andHits, hit => hit.NotePath == "Other.md");
        Assert.Equal(2, index.Search("bucket token").Count);
        var diacritics = index.Search("cafe");
        Assert.Contains(diacritics, hit => hit.NotePath == rootPath);
        var fallback = Assert.Single(index.Search("fallbackunique"));
        Assert.Equal("No Title", fallback.NoteTitle);
        Assert.Equal(BlockKind.Loose, fallback.BlockKind);
        var nested = Assert.Single(index.Search("nestedindexneedle"));
        Assert.Equal("science/math/Nested.md", nested.NotePath);

        var rootHit = Assert.Single(andHits, hit => hit.CaptureID == rootSave.CaptureId);
        var lookedUp = index.Capture(rootSave.CaptureId);
        Assert.True(rootHit.BlockID > 0);
        Assert.Equal(rootHit.BlockID, lookedUp?.BlockID);
        Assert.Equal(rootHit.Body, lookedUp?.Body);
        Assert.Contains("token bucket", rootHit.Body, StringComparison.Ordinal);
        Assert.Equal("Safari", rootHit.SourceApp);
        Assert.Equal("Reference", rootHit.WindowTitle);
        Assert.NotNull(rootHit.CreatedAt);
        var matched = rootHit.SnippetMatches.Select(range => rootHit.Snippet[range].ToLowerInvariant()).ToArray();
        Assert.Contains("token", matched);
        Assert.Contains("bucket", matched);
        Assert.DoesNotContain('\u0002', rootHit.Snippet);
        Assert.DoesNotContain('\u0003', rootHit.Snippet);
        var unicodeHit = Assert.Single(diacritics, hit => hit.CaptureID == rootSave.CaptureId);
        Assert.Contains("Café", unicodeHit.SnippetMatches.Select(range => unicodeHit.Snippet[range]));

        foreach (var query in new[] { "", "   ", "\"", "*", "AND", "OR NOT", "NEAR(", "-x", "a:b", "😀", new string('x', 2_000), "\" OR token*", "{body}:^token+bucket", "\0token", "token -bucket", "\"\u0301", "a\"\u0301b", string.Concat(Enumerable.Repeat("token ", 1_000)) })
        {
            _ = index.Search(query);
        }

        Assert.Empty(index.Search("AND * \""));
        Assert.Empty(index.Search("token", 0));
        Assert.Empty(index.Recent(-1));
        Assert.Empty(index.TitleSuggestions("", 0));
        var suggestions = index.TitleSuggestions("  CAFE  ");
        Assert.Equal(["Manual.md", active.NotePath, rootPath], suggestions.Select(note => note.Path));
        Assert.Equal(early.AddSeconds(120), suggestions[0].Modified);
        Assert.Equal(6, index.TitleSuggestions("").Count);
        Assert.Empty(index.TitleSuggestions("%"));

        var recent = index.Recent();
        Assert.Equal(6, recent.Count);
        Assert.Equal(latestId, recent[0].CaptureID);
        Assert.Equal(NoteKind.Session, recent[0].NoteKind);
        Assert.Equal(140, NoteTitle.Graphemes(recent[0].Snippet).Count);
        Assert.All(recent, hit => Assert.Empty(hit.SnippetMatches));
        Assert.Equal(2, index.CaptureCount(rootPath));
        Assert.Equal(0, index.CaptureCount("Manual.md"));
        Assert.Equal(0, index.CaptureCount("missing.md"));

        var missing = index.AssetsMissingText();
        var imagePath = Assert.Single(missing);
        var titleImage = Assert.Single(diacritics, hit => hit.BlockKind == BlockKind.Image);
        Assert.Equal("Image", titleImage.Snippet);
        Assert.Empty(titleImage.SnippetMatches);
        var assetBytes = File.ReadAllBytes(vault.UrlForRelativePath(imagePath));
        Assert.True(index.SetImageText(imagePath, "diagramocr Café token schematic text", SearchIndex.ImageFingerprint(assetBytes)));
        var ocrHit = Assert.Single(index.Search("diagramocr"));
        Assert.Equal(imagePath, ocrHit.AssetPath);
        Assert.Equal(BlockKind.Image, ocrHit.BlockKind);
        Assert.Equal(["diagramocr"], ocrHit.SnippetMatches.Select(range => ocrHit.Snippet[range]));
        Assert.Empty(index.AssetsMissingText());

        var embeddable = index.EmbeddableBlocks();
        var captureKey = rootPath + "#" + rootSave.CaptureId.ToString("D").ToLowerInvariant();
        var imageKey = ocrHit.EmbeddingKey;
        Assert.Equal(embeddable.Count, embeddable.Select(block => block.Key).Distinct(StringComparer.Ordinal).Count());
        Assert.Equal(10, embeddable.Count);
        Assert.Contains(embeddable, block => block.Key == captureKey && block.Body == rootHit.Body && block.NoteTitle == rootHit.NoteTitle && block.Kind == BlockKind.Text);
        Assert.Contains(embeddable, block => block.Key == imageKey && block.AssetPath == imagePath && block.OcrText == "diagramocr Café token schematic text" && block.Kind == BlockKind.Image);
        Assert.Contains(embeddable, block => block.Key == "No Title.md#loose-0");
        Assert.Contains(embeddable, block => block.Key == "No Title.md#loose-1");
        var resolved = index.Hits([captureKey, imageKey, "No Title.md#loose-0", "missing.md#loose-0", "bad", imageKey + "#ocr"]);
        Assert.Equal(3, resolved.Count);
        Assert.Equal(rootSave.CaptureId, resolved[captureKey].CaptureID);
        Assert.Equal("diagramocr Café token schematic text", resolved[imageKey].Snippet);
        Assert.All(resolved.Values, hit => Assert.Empty(hit.SnippetMatches));
        var latestKey = Assert.Single(embeddable, block => block.Key.EndsWith(latestId.ToString("D").ToLowerInvariant(), StringComparison.Ordinal)).Key;
        Assert.Equal(140, NoteTitle.Graphemes(Assert.Single(index.Hits([latestKey]).Values).Snippet).Count);

        e.Write("No Title.md", File.ReadAllText(fallbackUrl, NoteFile.Utf8) + "\n\nappendedunique");
        Assert.Equal(new SyncStats(0, 1, 0, 6), index.Sync());
        index.Reindex(rootUrl);
        var stable = index.Hits([captureKey, imageKey]);
        Assert.Equal(2, stable.Count);
        Assert.Equal(rootHit.Body, stable[captureKey].Body);
        Assert.Single(index.Search("diagramocr"));
        var appendedId = Guid.NewGuid();
        e.Writer.Append(new(appendedId, latest.AddMinutes(1), CaptureContent.Text("immediateunique"), new()), rootUrl, rootSave.Destination.Title);
        index.Reindex(rootUrl);
        Assert.Equal(appendedId, Assert.Single(index.Search("immediateunique")).CaptureID);
        Assert.Equal(3, index.CaptureCount(rootPath));
        var ownHit = index.Capture(appendedId);
        Assert.Equal(new SyncStats(0, 0, 0, 7), index.Sync());
        Assert.Equal(ownHit?.BlockID, index.Capture(appendedId)?.BlockID);

        File.Delete(manualUrl);
        var deleted = index.Sync();
        Assert.Equal(new SyncStats(0, 0, 1, 6), deleted);
        Assert.Empty(index.Search("deletedterm"));
        Assert.Empty(index.Hits(["Manual.md#loose-0"]));
        Assert.DoesNotContain(index.EmbeddableBlocks(), block => block.Key.StartsWith("Manual.md#", StringComparison.Ordinal));

        File.WriteAllBytes(vault.UrlForRelativePath(imagePath), [1, 2, 3, 4, 5]);
        Assert.Equal([imagePath], index.AssetsMissingText());
        var replacementBytes = File.ReadAllBytes(vault.UrlForRelativePath(imagePath));
        Assert.True(index.SetImageText(imagePath, "replacementocr", SearchIndex.ImageFingerprint(replacementBytes)));
        Assert.Single(index.Search("replacementocr"));
        Assert.Empty(index.Search("diagramocr"));
        File.SetLastWriteTimeUtc(vault.UrlForRelativePath(imagePath), latest.UtcDateTime);
        Assert.Equal([imagePath], index.AssetsMissingText());
        Assert.True(index.SetImageText(imagePath, "persistedocr", SearchIndex.ImageFingerprint(replacementBytes)));
        Assert.Throws<SearchIndexException>(() => index.SetImageText("../outside.png", "bad", SearchIndex.ImageFingerprint([])));
    }

    [Fact]
    public void TargetedRefreshRejectsDamagedRegistryBeforeUpdatingLocalNotes()
    {
        using var e = new CheckVault(registry: true);
        e.Vault.Prepare();
        var note = e.Write("Local.md", "# Local\n\nbeforeword\n");
        using var index = new SearchIndex(e.Vault, Path.Combine(e.Base, "index.sqlite"), CheckVault.Zone);
        index.Sync();
        e.WriteRegistry("{malformed");
        e.Vault.ExternalNoteRegistry!.InvalidateCache();
        File.WriteAllText(note, "# Local\n\nafterwordlonger\n");
        Assert.Throws<ExternalNoteRegistryException>(() => index.SyncNotes(new HashSet<string>(["Local.md"])));
        Assert.Single(index.Search("beforeword"));
        Assert.Empty(index.Search("afterwordlonger"));
    }

    [Fact]
    public void CacheRebuildsAfterDeletionCorruptionAndUnknownSchemaVersions()
    {
        using var e = new CheckVault();
        e.Vault.Prepare();
        const string captureId = "00000000-0000-4000-8000-000000000001";
        const string thoughtMarker = "<!-- thought:00000000-0000-4000-8000-000000000001 at=2026-10-13T14:30:42+05:30 -->";
        e.Write("Note.md", $"# Note\n\n### Unknown source\n<!-- capture:{captureId} at=2026-10-13T14:30:42+05:30 app=\"\" -->\n\ncachecandidate\n\n{thoughtMarker}\n**My thought**\n\nupgrade thought\n");
        var databasePath = Path.Combine(e.Base, "Cache", "index.sqlite");
        using (var index = new SearchIndex(e.Vault, databasePath, CheckVault.Zone))
        {
            Assert.Equal(2, index.Sync().Added);
        }

        RemoveCache(databasePath);
        using (var index = new SearchIndex(e.Vault, databasePath, CheckVault.Zone))
        {
            Assert.Equal(2, index.Sync().Added);
            Assert.Single(index.Search("cachecandidate"));
        }

        RemoveCache(databasePath);
        File.WriteAllText(databasePath, "not a SQLite database", NoteFile.Utf8);
        using (var index = new SearchIndex(e.Vault, databasePath, CheckVault.Zone))
        {
            Assert.Equal(2, index.Sync().Added);
        }

        SetSchemaVersion(databasePath, 77);
        using (var index = new SearchIndex(e.Vault, databasePath, CheckVault.Zone))
        {
            Assert.Equal(2, index.Sync().Added);
        }

        using (var connection = new SqliteConnection(new SqliteConnectionStringBuilder { DataSource = databasePath, Pooling = false }.ToString()))
        {
            connection.Open();
            using var command = connection.CreateCommand();
            command.CommandText = "UPDATE blocks SET body = body || char(10) || $thought WHERE capture_id = $id";
            command.Parameters.AddWithValue("$thought", thoughtMarker + "\n**My thought**\n\nupgrade thought");
            command.Parameters.AddWithValue("$id", captureId);
            Assert.Equal(1, command.ExecuteNonQuery());
        }
        SetSchemaVersion(databasePath, 4);
        using (var index = new SearchIndex(e.Vault, databasePath, CheckVault.Zone))
        {
            Assert.Equal(2, index.Sync().Added);
            Assert.Equal("cachecandidate", Assert.Single(index.Search("cachecandidate")).Body);
        }
    }

    [Fact]
    public void RankingAndSharedAssetOCRMatchTheFTSContract()
    {
        using var e = new CheckVault();
        e.Vault.Prepare();
        var early = new DateTimeOffset(2026, 10, 13, 10, 0, 0, TimeSpan.FromHours(5.5));
        var later = early.AddMinutes(1);
        var titleId = Guid.NewGuid();
        var earlyId = Guid.NewGuid();
        var laterId = Guid.NewGuid();
        var titleUrl = e.Vault.UrlForRelativePath("Title.md");
        e.Writer.Append(new(titleId, early, CaptureContent.Text("other words"), new()), titleUrl, "Needle");
        var bodyUrl = e.Vault.UrlForRelativePath("Body.md");
        e.Writer.Append(new(earlyId, early, CaptureContent.Text("needle matching"), new()), bodyUrl, "Body");
        e.Writer.Append(new(laterId, later, CaptureContent.Text("needle matching"), new()), bodyUrl, "Body");
        var assetPath = "assets/shared image.png";
        Directory.CreateDirectory(e.Vault.AssetsUrl);
        File.WriteAllBytes(e.Vault.UrlForRelativePath(assetPath), [1, 2]);
        foreach (var path in new[] { "Images.md", "Sessions/Images.md" })
        {
            var url = e.Vault.UrlForRelativePath(path);
            e.Writer.Append(new(Guid.NewGuid(), early, CaptureContent.Image(assetPath), new()), url, "Images");
        }

        using var index = new SearchIndex(e.Vault, Path.Combine(e.Base, "index.sqlite"), CheckVault.Zone);
        _ = index.Sync();
        var ranking = index.Search("needle");
        Assert.Equal([titleId, laterId, earlyId], ranking.Select(hit => hit.CaptureID));
        Assert.Equal(titleId, Assert.Single(index.Search("needle", 1)).CaptureID);
        Assert.Equal([assetPath], index.AssetsMissingText());
        var bytes = File.ReadAllBytes(e.Vault.UrlForRelativePath(assetPath));
        Assert.True(index.SetImageText(assetPath, "\u0002café\u0003 sharedocr", SearchIndex.ImageFingerprint(bytes)));
        var shared = index.Search("sharedocr");
        Assert.Equal(2, shared.Count);
        Assert.All(shared, hit => Assert.Equal(["sharedocr"], hit.SnippetMatches.Select(range => hit.Snippet[range])));
        var unicode = index.Search("cafe");
        Assert.Equal(2, unicode.Count);
        Assert.All(unicode, hit => Assert.Equal(["café"], hit.SnippetMatches.Select(range => hit.Snippet[range])));
        var bodyMatch = index.Search("assets");
        Assert.Equal(2, bodyMatch.Count);
        Assert.All(bodyMatch, hit =>
        {
            Assert.Contains("![](", hit.Snippet, StringComparison.Ordinal);
            Assert.NotEmpty(hit.SnippetMatches);
        });

        index.Reindex(e.Vault.UrlForRelativePath("Sessions/Images.md"));
        Assert.Equal(2, index.Search("cafe").Count);
        File.Delete(e.Vault.UrlForRelativePath(assetPath));
        Assert.Equal([assetPath], index.AssetsMissingText());
    }

    [Fact]
    public void OCRFingerprintRejectsSameSizeAndMtimeReplacement()
    {
        using var e = new CheckVault();
        e.Vault.Prepare();
        var path = "assets/race.png";
        var url = e.Vault.UrlForRelativePath(path);
        Directory.CreateDirectory(Path.GetDirectoryName(url)!);
        var original = new byte[] { 1, 2, 3, 4 };
        var replacement = new byte[] { 4, 3, 2, 1 };
        var modified = new DateTime(2026, 10, 13, 10, 0, 0, DateTimeKind.Utc);
        File.WriteAllBytes(url, original);
        File.SetLastWriteTimeUtc(url, modified);
        var writer = e.Writer;
        writer.Append(new(Guid.NewGuid(), CheckVault.Now, CaptureContent.Image(path), new()), e.Vault.InboxUrl, Vault.InboxTitle);
        using var index = new SearchIndex(e.Vault, Path.Combine(e.Base, "index.sqlite"), CheckVault.Zone);
        _ = index.Sync();
        var originalFingerprint = SearchIndex.ImageFingerprint(original);
        Assert.True(index.SetImageText(path, "originalocr", originalFingerprint));
        File.WriteAllBytes(url, replacement);
        File.SetLastWriteTimeUtc(url, modified);
        var stored = index.SetImageText(path, "staleocr", originalFingerprint);
        Assert.False(stored);
        Assert.Empty(index.Search("staleocr"));
        Assert.Empty(index.AssetsMissingText(new HashSet<string>(StringComparer.Ordinal)));
        Assert.Equal([path], index.AssetsMissingText(new HashSet<string>([path], StringComparer.Ordinal)));
        Assert.Equal([path], index.AssetsMissingText());
        var replacementStored = index.SetImageText(path, "replacementocr", SearchIndex.ImageFingerprint(replacement));
        Assert.True(replacementStored);
        Assert.Single(index.Search("replacementocr"));
        Assert.Empty(index.AssetsMissingText(new HashSet<string>([path], StringComparer.Ordinal)));
        Assert.Empty(index.AssetsMissingText());
    }

    [Fact]
    public void RecheckSetMatchesAssetPathsCaseInsensitively()
    {
        using var e = new CheckVault();
        e.Vault.Prepare();
        var path = "assets/sub/x.png";
        var url = e.Vault.UrlForRelativePath(path);
        Directory.CreateDirectory(Path.GetDirectoryName(url)!);
        var original = new byte[] { 1, 2, 3, 4 };
        var replacement = new byte[] { 4, 3, 2, 1 };
        var modified = new DateTime(2026, 10, 13, 10, 0, 0, DateTimeKind.Utc);
        File.WriteAllBytes(url, original);
        File.SetLastWriteTimeUtc(url, modified);
        e.Writer.Append(new(Guid.NewGuid(), CheckVault.Now, CaptureContent.Image(path), new()), e.Vault.InboxUrl, Vault.InboxTitle);
        using var index = new SearchIndex(e.Vault, Path.Combine(e.Base, "index.sqlite"), CheckVault.Zone);
        _ = index.Sync();
        Assert.True(index.SetImageText(path, "originalocr", SearchIndex.ImageFingerprint(original)));
        File.WriteAllBytes(url, replacement);
        File.SetLastWriteTimeUtc(url, modified);
        var recheck = new HashSet<string>(["ASSETS/Sub/X.png"]);
        Assert.Equal([path], index.AssetsMissingText(recheck));
        Assert.True(index.SetImageText(path, "replacementocr", SearchIndex.ImageFingerprint(replacement)));
        Assert.Single(index.Search("replacementocr"));
        Assert.Empty(index.Search("originalocr"));
        Assert.Empty(index.AssetsMissingText(recheck));
    }

    [Fact]
    public void SyncRemovesUnreadableNotesWhenRunningAsAnUnprivilegedUnixUser()
    {
        if (OperatingSystem.IsWindows() || GetUid() == 0)
        {
            return;
        }

        using var e = new CheckVault();
        e.Vault.Prepare();
        var path = e.Write("Unreadable.md", "# Unreadable\n\nunreadablecandidate\n");
        using var index = new SearchIndex(e.Vault, Path.Combine(e.Base, "index.sqlite"), CheckVault.Zone);
        Assert.Equal(2, index.Sync().Added);
        Assert.Single(index.Search("unreadablecandidate"));
        File.SetUnixFileMode(path, UnixFileMode.None);
        try
        {
            Assert.Equal(new SyncStats(0, 0, 1, 1), index.Sync());
            Assert.Empty(index.Search("unreadablecandidate"));
        }
        finally
        {
            File.SetUnixFileMode(path, UnixFileMode.UserRead | UnixFileMode.UserWrite);
        }

        Assert.Equal(new SyncStats(1, 0, 0, 1), index.Sync());
        Assert.Single(index.Search("unreadablecandidate"));
    }

    [Fact]
    [Trait("Category", "Perf")]
    public void LargeVaultIndexingAndSearchReportTimings()
    {
        using var e = new CheckVault();
        Directory.CreateDirectory(e.Vault.Root);
        for (var note = 0; note < 2_000; note++)
        {
            var markdown = new System.Text.StringBuilder($"# Synthetic {note}\n\n");
            for (var capture = 0; capture < 10; capture++)
            {
                var id = $"00000000-0000-4000-8000-{note * 10 + capture:x12}";
                markdown.Append("### 2026-10-13 10:").Append(capture.ToString("00", CultureInfo.InvariantCulture)).Append(" · Safari · Benchmark\n")
                    .Append("<!-- capture:").Append(id).Append(" -->\n\nA token bucket controls request rates with searchable text for note ")
                    .Append(note).Append(", capture ").Append(capture).Append(".\n\n");
            }

            File.WriteAllText(e.Vault.UrlForRelativePath($"Synthetic {note}.md"), markdown.ToString(), NoteFile.Utf8);
        }

        // Match the Swift benchmark: each cold sample indexes the same notes into a separate empty database.
        // Report medians for comparison; shared CI runners do not provide a stable speed baseline.
        using var firstColdIndex = new SearchIndex(e.Vault, Path.Combine(e.Base, "Cache", "search-cold-0.sqlite"), CheckVault.Zone);
        using var secondColdIndex = new SearchIndex(e.Vault, Path.Combine(e.Base, "Cache", "search-cold-1.sqlite"), CheckVault.Zone);
        using var index = new SearchIndex(e.Vault, Path.Combine(e.Base, "Cache", "search-cold-2.sqlite"), CheckVault.Zone);
        var coldSamples = new List<double>();
        long start;
        foreach (var coldIndex in new[] { firstColdIndex, secondColdIndex, index })
        {
            start = Stopwatch.GetTimestamp();
            var coldStats = coldIndex.Sync();
            coldSamples.Add(Stopwatch.GetElapsedTime(start).TotalSeconds);
            Assert.Equal(new SyncStats(2_000, 0, 0, 0), coldStats);
        }

        var coldMedian = coldSamples.Order().ElementAt(coldSamples.Count / 2);
        var warmSamples = new List<double>();
        for (var i = 0; i < 5; i++)
        {
            start = Stopwatch.GetTimestamp();
            var warmStats = index.Sync();
            warmSamples.Add(Stopwatch.GetElapsedTime(start).TotalSeconds);
            Assert.Equal(new SyncStats(0, 0, 0, 2_000), warmStats);
        }

        var warmMedian = warmSamples.Order().ElementAt(warmSamples.Count / 2);
        var searches = new List<double>();
        for (var i = 0; i < 20; i++)
        {
            start = Stopwatch.GetTimestamp();
            var hits = index.Search("token bucket");
            searches.Add(Stopwatch.GetElapsedTime(start).TotalSeconds);
            Assert.Equal(40, hits.Count);
            Assert.All(hits, hit => Assert.NotEmpty(hit.SnippetMatches));
        }

        var sortedSearches = searches.Order().ToArray();
        var searchMedian = (sortedSearches[9] + sortedSearches[10]) / 2;
        static string Samples(IEnumerable<double> values, double scale = 1) => string.Join(", ",
            values.Select(value => (value * scale).ToString("F3", CultureInfo.InvariantCulture)));
        var output = TestContext.Current.TestOutputHelper;
        output?.WriteLine(FormattableString.Invariant(
            $"Index performance (2,000 notes × 10 captures): cold sync samples [{Samples(coldSamples)}] s, median {coldMedian:F3} s."));
        output?.WriteLine(FormattableString.Invariant(
            $"No-change sync samples [{Samples(warmSamples, 1_000)}] ms, median {warmMedian * 1_000:F3} ms."));
        output?.WriteLine(FormattableString.Invariant(
            $"Search samples [{Samples(searches, 1_000)}] ms, median {searchMedian * 1_000:F3} ms."));
        if (Environment.GetEnvironmentVariable("FOCUSNOTES_PERF_GATES") == "1")
        {
            var coldLimit = OperatingSystem.IsWindows() ? 18 : 6;
            Assert.True(coldMedian < coldLimit,
                $"Cold sync median took {coldMedian:F3} seconds; expected under {coldLimit} seconds. Samples: [{Samples(coldSamples)}] seconds.");
            Assert.True(warmMedian < 0.4, $"No-change sync median took {warmMedian * 1_000:F1} ms; expected under 400 ms.");
            Assert.True(searchMedian < 0.04, $"Search median took {searchMedian * 1_000:F2} ms; expected under 40 ms.");
        }
    }

    private static void RemoveCache(string path)
    {
        foreach (var suffix in new[] { "", "-wal", "-shm" })
        {
            var cachePath = path + suffix;
            if (File.Exists(cachePath))
            {
                File.Delete(cachePath);
            }
        }
    }

    private static void SetSchemaVersion(string path, int version)
    {
        using var connection = new SqliteConnection(new SqliteConnectionStringBuilder { DataSource = path, Pooling = false }.ToString());
        connection.Open();
        using var command = connection.CreateCommand();
        command.CommandText = $"PRAGMA user_version = {version.ToString(CultureInfo.InvariantCulture)}";
        command.ExecuteNonQuery();
    }

    [DllImport("libc", EntryPoint = "getuid")]
    private static extern uint GetUid();
}
