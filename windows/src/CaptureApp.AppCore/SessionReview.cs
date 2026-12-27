using CaptureApp.Core;
using CaptureApp.Core.Index;

namespace CaptureApp.AppCore;

/// A snapshot of one session file. Neither the active session nor the index owns the review.
internal sealed record SessionReview(string Title, IReadOnlyList<ReviewEntry> ByTime)
{
    internal IReadOnlyList<ReviewEntry> BySource { get; } = ByTime.GroupBy(entry => entry.SourceKey)
        .SelectMany(group => group).ToArray();

    internal ReviewEntry? Find(Guid id) => ByTime.FirstOrDefault(entry => entry.Id == id);

    internal string? UpdateNoticeSince(SessionReview previous)
    {
        if (Title == previous.Title && ByTime.SequenceEqual(previous.ByTime)) return null;
        var known = previous.ByTime.Select(entry => entry.Id).ToHashSet();
        return ByTime.Any(entry => !known.Contains(entry.Id)) ? "New captures available" : "Session changed";
    }

    internal static Guid? Target(SearchHit hit) => hit.NoteKind == NoteKind.Session ? hit.CaptureID : null;

    internal static IReadOnlyList<(string Title, string NotePath)> Choices(Vault vault)
    {
        DateTimeOffset Modified(string path)
        {
            try { return vault.FileSnapshotForNoteId(path, includingContents: false)?.ModifiedAt ?? DateTimeOffset.MinValue; }
            catch (IOException) { return DateTimeOffset.MinValue; }
            catch (UnauthorizedAccessException) { return DateTimeOffset.MinValue; }
        }
        return vault.ListNotes(Vault.ListingScope.Sessions, null)
            .Select(note => (note.Title, NotePath: vault.NoteId(note.Url)))
            .Select(note => (note.Title, note.NotePath, Modified: Modified(note.NotePath)))
            .OrderByDescending(note => note.Modified).ThenBy(note => note.NotePath, StringComparer.Ordinal)
            .Select(note => (note.Title, note.NotePath)).ToArray();
    }

    internal static SessionReview Read(Vault vault, string notePath, TimeZoneInfo zone)
    {
        if (!notePath.StartsWith(Vault.SessionsDirectoryName + "/", StringComparison.Ordinal))
            throw new VaultFileException(VaultFileError.PermissionDenied);
        var bytes = vault.FileSnapshotForNoteId(notePath)?.Contents ?? throw new FileNotFoundException(notePath);
        var parsed = NoteParser.Parse(NoteFile.Utf8.GetString(bytes), notePath,
            Path.GetFileNameWithoutExtension(notePath), zone);
        return new(parsed.Title, parsed.Blocks.Where(block => block.CaptureId.HasValue)
            .Select(ReviewEntry.From).OrderBy(entry => entry.CreatedAt).ToArray());
    }
}

internal sealed record ReviewEntry(Guid Id, DateTimeOffset CreatedAt, string Title, string? Detail, string SourceKey,
    string Excerpt, string? AssetPath, string? Thought, bool IsNote, ReviewLink? Link)
{
    internal static ReviewEntry From(ParsedBlock block)
    {
        var id = block.CaptureId!.Value;
        var date = block.CreatedAt!.Value;
        if (block.Kind == BlockKind.Note)
            return new(id, date, "Typed note", null, "note", block.Body, null, null, true, null);

        var title = CaptureFormat.SourceHeading(new(block.SourceApp, block.WindowTitle));
        var detail = title == block.SourceApp ? null : block.SourceApp;
        var key = $"heading:{title}\n{detail}";
        var excerpt = block.Body;
        ReviewLink? link = null;
        if (NoteParser.LeadingSource(block.Body) is { } source)
        {
            var uri = new Uri(source.Url);
            if (uri.IsFile && uri.Query.Length == 0 && uri.Fragment.Length == 0)
            {
                title = Uri.UnescapeDataString(uri.Segments[^1]);
                detail = "PDF";
                var path = ReviewLink.WindowsPdfPath(source.Url);
                key = "pdf:" + (path ?? uri.GetLeftPart(UriPartial.Path));
                var label = path is null ? "PDF unavailable on this device" : "Open PDF";
                int? page = int.TryParse(source.Page, out var parsedPage) ? parsedPage : null;
                if (page is not null) label = $"Page {page} · {label}";
                link = new(label, path, true, page);
                excerpt = source.Excerpt;
            }
            else if (uri.Scheme is "http" or "https" && uri.UserInfo.Length == 0 && source.Url.Length <= 8192)
            {
                if (title == "Unknown source" || title == block.SourceApp) title = uri.Host;
                detail = uri.Host == title ? null : uri.Host;
                // LeadingSource validated the URL. Uri.AbsoluteUri unescapes %2D in text directives.
                var tail = source.Url.IndexOfAny(['/', '?', '#'], uri.Scheme.Length + 3);
                var location = tail < 0 ? "" : source.Url[tail..];
                var target = uri.GetLeftPart(UriPartial.Authority) + (location.StartsWith('/') ? "" : "/") + location;
                key = target.Split('#', 2)[0];
                link = new(ReviewLink.WebLabel(source.Url), target, false, null);
                excerpt = source.Excerpt;
            }
        }
        return new(id, date, title, detail, key, excerpt, block.AssetPath, block.Thought, false, link);
    }
}

internal sealed record ReviewLink(string Label, string? Target, bool IsPdf, int? Page)
{
    internal static string WebLabel(string url)
    {
        var hash = url.IndexOf('#');
        if (hash < 0) return "Open source";
        var slug = url[(hash + 1)..].Split(":~:", 2, StringSplitOptions.None)[0];
        if (slug.Length is 0 or > 80 || slug[0] == '-' || slug[^1] == '-' || slug.Contains("--", StringComparison.Ordinal)
            || !slug.Any(char.IsAsciiLetter)
            || !slug.All(c => char.IsAsciiLetterOrDigit(c) || c == '-')) return "Open passage";
        var title = slug.Replace('-', ' ');
        return char.ToUpperInvariant(title[0]) + title[1..];
    }

    // A Mac PDF can still be grouped and identified, but is not a Windows launch target.
    internal static string? WindowsPdfPath(string url)
    {
        const string localhost = "file://localhost/";
        var prefix = url.StartsWith(localhost, StringComparison.OrdinalIgnoreCase) ? localhost : "file:///";
        if (!url.StartsWith(prefix, StringComparison.OrdinalIgnoreCase) || url.Contains('?') || url.Contains('#')
            || url.Contains("%2F", StringComparison.OrdinalIgnoreCase)) return null;
        var path = Uri.UnescapeDataString(url[prefix.Length..]);
        if (path.Length < 4 || !char.IsAsciiLetter(path[0]) || path[1..3] != ":/" || path.Contains('\\')
            || !path.EndsWith(".pdf", StringComparison.OrdinalIgnoreCase)) return null;
        var rules = new VaultNamingRules { WindowsRules = true };
        try
        {
            foreach (var part in path[3..].Split('/'))
            {
                if (part.Length == 0) return null;
                rules.ValidateComponent(part);
            }
        }
        catch (NotePathNameException) { return null; }
        return path.Replace('/', '\\');
    }
}
