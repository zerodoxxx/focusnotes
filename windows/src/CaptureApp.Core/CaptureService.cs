namespace CaptureApp.Core;

public sealed class CaptureService(Vault vault, SessionStore sessions, NoteWriter writer, TimeProvider? timeProvider = null, Func<Guid>? makeId = null)
{
    private readonly object gate = new();
    private readonly TimeProvider clock = timeProvider ?? TimeProvider.System;
    private readonly Func<Guid> createId = makeId ?? Guid.NewGuid;
    private readonly ReservedNotes preparedNoteUrls = new();

    // Use a separate lock so the editor can inspect reservations during a disk save.
    public IReadOnlySet<string> ReservedNoteUrls => preparedNoteUrls.Snapshot;

    public Session RenameSession(SessionCandidate candidate, string newName, Action<SessionRenamePlan>? beforeRename = null,
        Action? beforeReplace = null)
    {
        lock (gate)
        {
            return sessions.RenameAndResume(candidate, newName, beforeRename, beforeReplace);
        }
    }

    private sealed class ReservedNotes
    {
        private readonly object gate = new();
        private readonly HashSet<string> urls = new(StringComparer.OrdinalIgnoreCase);

        internal IReadOnlySet<string> Snapshot
        {
            get { lock (gate) { return new HashSet<string>(urls, StringComparer.OrdinalIgnoreCase); } }
        }

        internal bool Contains(string url) => Match(url, Snapshot) is not null;
        internal void Add(string url) { lock (gate) { urls.Add(url); } }
        internal void Remove(string url) { lock (gate) { urls.Remove(url); } }

        internal static string? Match(string url, IEnumerable<string> reserved)
        {
            var wanted = Path.GetFullPath(url).Normalize();
            return reserved.Order(StringComparer.Ordinal).FirstOrDefault(candidate =>
                string.Equals(Path.GetFullPath(candidate).Normalize(), wanted, StringComparison.OrdinalIgnoreCase));
        }
    }
    public SavedCapture SaveText(string text, CaptureSource source, string? noteTitle = null)
    {
        lock (gate)
        {
            var destination = Route(noteTitle);
            Register(destination);
            var capture = new Capture(createId(), clock.GetUtcNow(), CaptureContent.Text(text), source);
            writer.Append(capture, destination.Url, destination.Title);
            return new(capture.Id, destination);
        }
    }

    public SavedCapture SaveImage(byte[] png, CaptureSource source, string? noteTitle = null)
    {
        lock (gate)
        {
            var destination = Route(noteTitle);
            Register(destination);
            var now = clock.GetUtcNow();
            var asset = writer.SaveImage(png, now);
            var capture = new Capture(createId(), now, CaptureContent.Image(asset), source);
            writer.Append(capture, destination.Url, destination.Title);
            return new(capture.Id, destination);
        }
    }

    public PreparedCapture Prepare(Capture capture, string? noteTitle = null)
    {
        lock (gate)
        {
            var snapshot = vault.ExternalRegistrySnapshot();
            IReadOnlyList<NoteRef> Headings() => LoadNotesForRouting(() => snapshot,
                registry => vault.ListNotes(Vault.ListingScope.CaptureTitles, registry));
            return new(capture, Router.Destination(noteTitle, sessions.Current(), vault, Headings));
        }
    }

    public PreparedCapture PrepareNote(Capture capture, TimeZoneInfo timeZone, Destination? destination = null, bool newNote = false, bool outsideSession = false, NoteFolder? folder = null)
        => Resolve(capture, new(destination is null ? null : new CaptureTarget.Resolved(destination), outsideSession, folder, newNote), timeZone);

    /// The one place a capture intent becomes its destination; Router stays an internal detail.
    public PreparedCapture Resolve(Capture capture, CaptureIntent intent, TimeZoneInfo timeZone)
    {
        switch (intent.Target)
        {
            case CaptureTarget.Resolved resolved:
                return new(capture, resolved.Destination);
            case CaptureTarget.Pick pick:
                return new(capture, PickedDestination(pick.Note));
            case CaptureTarget.Title title:
                return Prepare(capture, title.Value);
        }

        if (capture.Content.Kind == CaptureContentKind.Note)
        {
            return PrepareTypedNote(capture, timeZone, intent);
        }

        // Outside a session an untitled capture goes to Inbox, even when a session or note is named Inbox.
        return intent.OutsideSession ? new(capture, Router.InboxDestination(vault)) : Prepare(capture);
    }

    /// The active session's note, or null without a session.
    public Destination? SessionDestination()
    {
        lock (gate)
        {
            return sessions.Current() is { } active ? Router.Destination(null, active, [], vault) : null;
        }
    }

    /// Where an untitled capture goes: the session note, else Inbox.
    public Destination DefaultDestination()
    {
        lock (gate)
        {
            return Router.Destination(null, sessions.Current(), [], vault);
        }
    }

    /// Throws <see cref="FileNotFoundException"/> when the picked note no longer exists or cannot be resolved.
    public Destination PickedDestination(NotePick note)
    {
        try
        {
            return new(vault.NoteLocation(note.NoteId).Url, note.Title, note.Kind);
        }
        catch (Exception error) when (error is not FileNotFoundException)
        {
            throw new FileNotFoundException("The chosen note no longer exists.", note.NoteId, error);
        }
    }

    /// The quick note editor's live preview of the note a typed save appends to; a chosen note wins, so this is then null.
    /// Callers pass an active session default as <see cref="CaptureTarget.Resolved"/> (the editor does), so Automatic means no session.
    public string? ExistingTitle(string markdown, CaptureIntent intent, TimeZoneInfo timeZone)
    {
        if (intent.Target is not (null or CaptureTarget.Automatic))
        {
            return null;
        }

        try
        {
            var note = new TypedNote(markdown, clock.GetUtcNow(), timeZone, vault.NamingRules);
            return AppendTarget(note, preparedNoteUrls.Snapshot, vault, intent.Folder)?.Title;
        }
        catch (Exception) { return null; } // Invalid or unavailable paths are reported when saving.
    }

    private PreparedCapture PrepareTypedNote(Capture capture, TimeZoneInfo timeZone, CaptureIntent intent)
    {
        var (newNote, outsideSession, folder) = (intent.NewNote, intent.OutsideSession, intent.Folder);
        lock (gate)
        {
            if (folder is null && !outsideSession && sessions.Current() is { } active)
            {
                return new(capture, Router.Destination(null, active, [], vault));
            }

            var note = new TypedNote(capture.Content.Value, capture.CreatedAt, timeZone, vault.NamingRules);
            var parsedName = note.PathName ?? throw new NotePathNameException(note.PathNameError ?? NotePathNameError.InvalidComponent);
            var name = folder?.Scoped(parsedName, vault.NamingRules) ?? parsedName;
            var noteCapture = capture with { Content = CaptureContent.Note(note.Body) };
            var appendCapture = string.IsNullOrWhiteSpace(note.Body) ? capture : noteCapture;
            var appendsToMatch = !newNote && !note.IsGeneratedTitle;
            if (appendsToMatch && AppendTarget(note, preparedNoteUrls.Snapshot, vault, folder) is { } target)
            {
                return new(appendCapture, target, NoteMarkerIsIdentity: true);
            }

            var selected = name;
            var location = vault.ResolveCaptureName(name);
            if (!appendsToMatch && (File.Exists(location.Url) || Directory.Exists(location.Url) || preparedNoteUrls.Contains(location.Url)))
            {
                var suffix = 2;
                while (true)
                {
                    var candidateName = NumberedName(name, suffix++);
                    var candidate = vault.ResolveCaptureName(candidateName);
                    if (!preparedNoteUrls.Contains(candidate.Url) && !File.Exists(candidate.Url) && !Directory.Exists(candidate.Url))
                    {
                        selected = candidateName;
                        location = candidate;
                        break;
                    }
                }
            }

            var destinationNote = new Destination(location.Url, ReferenceEquals(selected, name) ? note.Title : selected.DisplayTitle, NoteKind.Note);
            preparedNoteUrls.Add(destinationNote.Url);
            return new(noteCapture, destinationNote, true, true);
        }
    }

    private NotePathName NumberedName(NotePathName name, int suffix)
    {
        var ending = FormattableString.Invariant($" {suffix}");
        var graphemes = NoteTitle.Graphemes(name.LeafName);
        for (var length = graphemes.Count; length > 0; length--)
        {
            var leaf = string.Concat(graphemes.Take(length)) + ending;
            // FileStem bounds both graphemes and UTF-8 bytes. Shorten the base
            // until the complete suffix survives, rather than retrying the same path.
            if (NoteTitle.FileStem(leaf) != leaf)
            {
                continue;
            }

            var components = name.Components.ToArray();
            components[^1] = leaf;
            try
            {
                return NotePathName.Validated(name.Scope, components, vault.NamingRules);
            }
            catch (NotePathNameException error) when (error.Kind == NotePathNameError.TooLong)
            {
                // A near-limit folder path may require a shorter leaf too.
            }
        }

        throw new NotePathNameException(NotePathNameError.TooLong);
    }

    // The editor and default save use the same exact-path lookup. Display titles
    // and notes in other folders never influence an independent typed save.
    public static Destination? AppendTarget(TypedNote note, IEnumerable<string> reserved, Vault vault, NoteFolder? folder = null)
    {
        if (note.IsGeneratedTitle)
        {
            return null;
        }

        var parsedName = note.PathName ?? throw new NotePathNameException(note.PathNameError ?? NotePathNameError.InvalidComponent);
        var name = folder?.Scoped(parsedName, vault.NamingRules) ?? parsedName;
        if (folder is null && name.Scope == NotePathScope.Vault && name.Components.Count == 1 &&
            NoteTitle.MatchKey(note.Title) == NoteTitle.MatchKey(Vault.InboxTitle))
        {
            return Router.InboxDestination(vault);
        }

        var location = vault.ResolveCaptureName(name);
        if (File.Exists(location.Url) || Directory.Exists(location.Url))
        {
            return new(location.Url, note.Title, NoteKind.Note);
        }

        var held = ReservedNotes.Match(location.Url, reserved);
        return held is null ? null : new(held, note.Title, NoteKind.Note);
    }

    public SavedCapture Save(PreparedCapture prepared, byte[]? png = null)
    {
        lock (gate)
        {
            Register(prepared.Destination);
            if (prepared.CreatesNote == true)
            {
                preparedNoteUrls.Add(prepared.Destination.Url);
            }

            vault.Prepare();
            writer.AppendIfMissing(prepared.Capture, prepared.Destination, png, prepared.NoteMarkerIsIdentity == true || prepared.CreatesNote == true);
            preparedNoteUrls.Remove(prepared.Destination.Url);
            return new(prepared.Capture.Id, prepared.Destination);
        }
    }

    private Destination Route(string? title)
    {
        vault.Prepare();
        var snapshot = vault.ExternalRegistrySnapshot();
        return Router.Destination(title, sessions.Current(), vault, () => vault.ListNotes(Vault.ListingScope.CaptureTitles, snapshot));
    }

    private void Register(Destination destination)
    {
        var managed = vault.ManagedLocation(destination.Url);
        if (managed.Scope == NotePathScope.Home)
        {
            vault.RegisterExternalNote(managed.Note);
        }
    }

    public static IReadOnlyList<NoteRef> LoadNotesForRouting(Func<ExternalNoteRegistry.Snapshot?> registrySnapshot, Func<ExternalNoteRegistry.Snapshot?, IReadOnlyList<NoteRef>> loadNotes)
    {
        var snapshot = registrySnapshot();
        try
        {
            return loadNotes(snapshot);
        }
        catch (IOException error) when (error is not ExternalNoteRegistryException && (snapshot?.Paths.Count ?? 0) == 0 &&
            (error is VaultFileException { Kind: VaultFileError.Unavailable } ||
             FileErrors.IsUnavailableCode(FileErrors.Code(error))))
        {
            return [];
        }
    }
}
