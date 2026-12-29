using System.Globalization;
using System.Security.Cryptography;
using System.Text;
using CaptureApp.Core;
using CaptureApp.Core.Index;

namespace CaptureApp.AppCore;

public enum CaptureTrigger
{
    Selection,
    Region
}

public sealed record PendingCapture(Guid Id, DateTimeOffset CreatedAt, CaptureTrigger Trigger, CaptureContent Content,
    CaptureSource Source, string Subtitle, byte[]? Png = null, string? Ocr = null, bool OutsideSession = false);

/// Platform-neutral capture orchestration over Core's vault, writer, session, index, and watcher.
public sealed class CapturePipeline : IDisposable
{
    private readonly object captureGate = new();
    private readonly SessionRenameTransaction renames;
    private readonly UnsavedCaptures.Ledger ledger;
    private readonly TimeProvider clock;
    private readonly NoteWriter writer;
    private readonly AppLog logger;
    private bool disposed;

    public Vault Vault { get; }
    private SessionStore Sessions { get; }
    private CaptureService Service { get; }
    public SearchIndex Index { get; }
    public VaultMonitor Monitor { get; }
    private CaptureJournal Journal { get; }
    internal UnsavedCaptures CommitQueue => ledger.Queue;
    public NoteDraftStore Drafts { get; }
    public NotePinStore Pins { get; }
    public TimeZoneInfo TimeZone { get; }
    public string StateDirectory { get; }
    public string? ModelsDirectory { get; }

    private CapturePipeline(Vault vault, SessionStore sessions, CaptureService service, SearchIndex index,
        VaultMonitor monitor, CaptureJournal journal, NoteDraftStore drafts, NotePinStore pins,
        TimeZoneInfo timeZone, string stateDirectory, string? modelsDirectory, TimeProvider clock, NoteWriter writer)
    {
        Vault = vault;
        Sessions = sessions;
        Service = service;
        Index = index;
        Monitor = monitor;
        Journal = journal;
        Drafts = drafts;
        Pins = pins;
        TimeZone = timeZone;
        StateDirectory = stateDirectory;
        ModelsDirectory = modelsDirectory;
        this.clock = clock;
        this.writer = writer;
        logger = new(stateDirectory, "pipeline");
        ledger = new(this);
        renames = new(vault, sessions, service, journal, pins, index, stateDirectory, logger, ledger);
    }

    public static CapturePipeline Open(string vaultRoot, string stateDirectory, TimeZoneInfo? timeZone = null,
        string? modelsDirectory = null, double watcherLatencySeconds = 1.0, TimeProvider? timeProvider = null,
        string? homeDirectory = null)
    {
        var state = Path.GetFullPath(stateDirectory);
        Directory.CreateDirectory(state);
        var zone = timeZone ?? TimeZoneInfo.Local;
        var clock = timeProvider ?? TimeProvider.System;
        var vault = new Vault(vaultRoot, Path.Combine(state, "external-notes.json"), homeDirectory);
        vault.Prepare();
        var journal = new CaptureJournal(state);
        var index = new SearchIndex(vault, Path.Combine(state, "index.sqlite"), zone);
        var sessions = new SessionStore(state, vault, clock);
        var writer = new NoteWriter(vault, zone, clock);
        var service = new CaptureService(vault, sessions, writer, clock);
        var monitor = new VaultMonitor(vault, index, state, watcherLatencySeconds);
        var pipeline = new CapturePipeline(vault, sessions, service, index, monitor, journal, new(state), new(state), zone,
            state, modelsDirectory is null ? null : Path.GetFullPath(modelsDirectory), clock, writer);
        try { pipeline.RecoverPendingRename(); }
        catch { pipeline.Dispose(); throw; }
        return pipeline;
    }

    /// <summary>Vault-relative note id (like SearchHit.NotePath); resolve with Vault.NoteLocation before writing.</summary>
    public string? NotePathFor(Guid captureId) => Index.Capture(captureId)?.NotePath;

    public Task SetThoughtAsync(string? text, Guid captureId, string notePath) =>
        SetThoughtAsync(text, captureId, notePath, followIndex: true);

    internal Task SetThoughtAsync(string? text, Guid captureId, string notePath, bool followIndex) => Task.Run(() =>
    {
        Locked(() =>
        {
            string? current = null;
            try { if (followIndex) current = Index.Capture(captureId)?.NotePath; }
            catch (Exception error) { logger.Error($"Thought destination index lookup failed: {error}"); }
            var destination = current is null ? notePath : Vault.NoteLocation(current).Url;
            writer.SetThought(text, captureId, destination, DateTimeOffset.Now);
            // The thought is saved; a stale index must not report the save as failed.
            try { Index.Reindex(destination); }
            catch (Exception error) { logger.Error($"Thought saved but its index update failed: {error}"); }
        });
    });

    public async Task<string?> SavedThoughtAsync(Guid captureId, string notePath) =>
        (await ReadThoughtAsync(captureId, notePath).ConfigureAwait(false)).Thought;

    internal Task<(string NoteId, string? Thought)> ReadThoughtAsync(Guid captureId, string notePath) => Task.Run(() =>
    {
        string? current = null;
        try { current = Index.Capture(captureId)?.NotePath; }
        catch (Exception error) { logger.Error($"Thought destination index lookup failed: {error}"); }
        var destination = current is null ? notePath : Vault.NoteLocation(current).Url;
        var noteId = Vault.NoteId(destination);
        var bytes = Vault.FileSnapshotForNoteId(noteId)?.Contents ?? throw new FileNotFoundException(destination);
        var contents = new System.Text.UTF8Encoding(false, true).GetString(bytes);
        var parsed = NoteParser.Parse(contents, destination, "", TimeZone);
        var block = parsed.Blocks.FirstOrDefault(block => block.CaptureId == captureId)
            ?? throw new ThoughtWriteException(ThoughtWriteError.CaptureNotFound);
        return (noteId, block.Thought);
    });

    public CaptureJob PrepareText(string text, CaptureSource source, string? noteTitle = null, string? noteDraft = null,
        Guid? id = null, DateTimeOffset? createdAt = null, Destination? destination = null)
        => PrepareLocked(() => PrepareTextCore(text, source, noteTitle, noteDraft, id, createdAt, destination));

    private CaptureJob PrepareTextCore(string text, CaptureSource source, string? noteTitle, string? noteDraft,
        Guid? id, DateTimeOffset? createdAt, Destination? destination)
    {
        ThrowIfDisposed();
        var capture = new Capture(id ?? Guid.NewGuid(), createdAt ?? clock.GetUtcNow(), CaptureContent.Text(text), source);
        return new(Service.Resolve(capture, new(Target(destination, noteTitle)), TimeZone), NoteDraft: noteDraft);
    }

    public CaptureJob PrepareImage(byte[] png, CaptureSource source, string? noteTitle = null, string? ocr = null,
        Guid? id = null, DateTimeOffset? createdAt = null, Destination? destination = null)
        => PrepareLocked(() => PrepareImageCore(png, source, noteTitle, ocr, id, createdAt, destination));

    private CaptureJob PrepareImageCore(byte[] png, CaptureSource source, string? noteTitle, string? ocr,
        Guid? id, DateTimeOffset? createdAt, Destination? destination)
    {
        ThrowIfDisposed();
        var captureId = id ?? Guid.NewGuid();
        var created = createdAt ?? clock.GetUtcNow();
        var asset = Vault.AssetPath(Vault.AssetStamp(created, TimeZone), captureId.ToString("D").ToLowerInvariant());
        var capture = new Capture(captureId, created, CaptureContent.Image(asset), source);
        return new(Service.Resolve(capture, new(Target(destination, noteTitle)), TimeZone), png, ocr);
    }

    public CaptureJob PrepareNote(string markdown, CaptureSource source, Destination? destination = null,
        string? noteDraft = null, Guid? id = null, DateTimeOffset? createdAt = null, bool newNote = false, bool outsideSession = false, NoteFolder? folder = null)
        => PrepareLocked(() => PrepareNoteCore(markdown, source, destination, noteDraft, id, createdAt, newNote, outsideSession, folder));

    private CaptureJob PrepareNoteCore(string markdown, CaptureSource source, Destination? destination,
        string? noteDraft, Guid? id, DateTimeOffset? createdAt, bool newNote, bool outsideSession, NoteFolder? folder)
    {
        ThrowIfDisposed();
        var capture = new Capture(id ?? Guid.NewGuid(), createdAt ?? clock.GetUtcNow(), CaptureContent.Note(markdown), source);
        return new(Service.Resolve(capture, new(Target(destination, null), outsideSession, folder, newNote), TimeZone),
            NoteDraft: noteDraft ?? markdown, NoteOutsideSession: outsideSession, NoteFolder: folder)
        {
            Submission = new(destination)
        };
    }

    public CaptureJob PrepareSubheading(Capture capture, Destination? destination = null) => PrepareLocked(() =>
        new(Service.Resolve(capture, new(Target(destination, null)), TimeZone)));

    private static CaptureTarget? Target(Destination? destination, string? noteTitle) =>
        destination is not null ? new CaptureTarget.Resolved(destination) : noteTitle is not null ? new CaptureTarget.Title(noteTitle) : null;

    private CaptureJob PrepareLocked(Func<CaptureJob> prepare) => Locked(() =>
    {
        var job = Journal.Resolve(prepare());
        ledger.Prepared(job.Prepared.Capture.Id, job.Prepared.Destination);
        return job;
    });

    public void Stage(CaptureJob job)
    {
        Locked(() => Journal.Store(job));
    }

    /// Removes a journal record through the same gate as <see cref="Stage"/>.
    internal void Discard(Guid id)
    {
        Locked(() => Journal.Remove(id));
    }

    /// <param name="onNoteSaved">Called for typed notes with whether the pin intent failed (the Mac's showNoteSaveFeedback).</param>
    public SavedCapture Commit(CaptureJob job, bool? pinOnSave = null, Action<SavedCapture, bool>? onNoteSaved = null)
    {
        lock (captureGate) { RecoverPendingRename(); return CommitCore(Journal.Resolve(job), pinOnSave, onNoteSaved); }
    }

    private SavedCapture CommitCore(CaptureJob job, bool? pinOnSave, Action<SavedCapture, bool>? onNoteSaved)
    {
        ThrowIfDisposed();
        Journal.Store(job);
        var saved = Service.Save(job.Prepared, job.Png);
        if (job.Submission is { } submission) { submission.WrittenDraftId ??= Drafts.CurrentDraftId; }
        Monitor.RefreshExternalRoots();
        try
        {
            Index.Reindex(saved.Destination.Url);
            // Journaled OCR text reaches the cache here, including on replay.
            if (job.Ocr is { } ocr && job.Png is { } png && Index.Capture(saved.CaptureId)?.AssetPath is { } asset)
            {
                Index.SetImageText(asset, ocr, SearchIndex.ImageFingerprint(png));
            }
        }
        catch (Exception error)
        {
            // Startup index sync repairs a cache miss; it must not append an already-saved capture again.
            logger.Error($"Capture saved but its index update failed: {error}");
        }

        var pinFailed = false;
        var isNote = job.Prepared.Capture.Content.Kind == CaptureContentKind.Note;
        // A delayed cleanup must leave a newer draft and its pin intent alone.
        if (isNote && (job.Submission?.WrittenDraftId is not { } writtenId || writtenId == Drafts.CurrentDraftId))
        {
            Drafts.CompleteSave(job.NoteDraft ?? job.Prepared.Capture.Content.Value, pinOnSave, intent =>
            {
                if (!intent) { return; }
                try
                {
                    Pins.Set(Vault.NoteId(saved.Destination.Url), true);
                }
                catch (Exception error)
                {
                    pinFailed = true;
                    logger.Error($"Note was saved but could not be pinned: {error}");
                }
            }, folder: job.NoteFolder);
        }

        Journal.Remove(saved.CaptureId);
        ledger.Saved(saved.CaptureId);
        if (isNote) { onNoteSaved?.Invoke(saved, pinFailed); }
        return saved;
    }

    // Checks can inspect reservations and records without access to the live service or journal.
    internal IReadOnlySet<string> ReservedNoteUrlsSnapshot() => Service.ReservedNoteUrls;
    internal IReadOnlyList<string> JournalRecordPaths() => Journal.RecordPaths();
    internal CaptureJob ReadJournalRecord(string path) => Journal.Load(path);

    public Session? CurrentSession() => ReadSessionState().Current;

    // The staged capture follows its own redirects even if another session has since started.
    internal (Session? Current, Destination? Staged) ReadSessionState(Guid? stagedId = null) =>
        Locked(() => (Sessions.Current(), stagedId is { } id ? ledger.DestinationFor(id) : null));

    public Destination? SessionDestination() => Locked(() => Service.SessionDestination());

    public Destination DefaultDestination() => Locked(() => Service.DefaultDestination());

    public Destination PickedDestination(NotePick note) => Locked(() => Service.PickedDestination(note));

    public string? ExistingTitle(string markdown, CaptureIntent intent) => Service.ExistingTitle(markdown, intent, TimeZone);

    public Session StartSession(string name) => Locked(() => Sessions.Start(name));

    public Session StartFolderSession(NoteFolder folder, string name) => Locked(() => Sessions.StartInFolder(folder, name));

    public Session ResumeSession(SessionCandidate candidate) => Locked(() => Sessions.Resume(candidate));

    public void EndSession()
    {
        Locked(() => Sessions.End());
    }

    private T Locked<T>(Func<T> read)
    {
        lock (captureGate)
        {
            ThrowIfDisposed();
            RecoverPendingRename();
            return read();
        }
    }

    private void Locked(Action action)
    {
        lock (captureGate)
        {
            ThrowIfDisposed();
            RecoverPendingRename();
            action();
        }
    }

    public SessionRenameOutcome RenameSession(SessionCandidate candidate, string newName, Action? beforeReplace = null,
        Action<SessionRenamePlan>? afterIntent = null)
    {
        lock (captureGate)
        {
            ThrowIfDisposed();
            return renames.Rename(candidate, newName, beforeReplace, afterIntent);
        }
    }

    private void RecoverPendingRename() => renames.Recover();

    public async Task<int> ReplayUnsavedAsync(CancellationToken cancellationToken = default,
        Action<SavedCapture, bool>? onNoteSaved = null)
    {
        ThrowIfDisposed();
        var restored = 0;
        IReadOnlyList<string> records;
        try { records = Journal.RecordPaths(); }
        catch (Exception error)
        {
            logger.Error($"Journal enumeration failed: {error}");
            return 0;
        }

        foreach (var path in records)
        {
            cancellationToken.ThrowIfCancellationRequested();
            try
            {
                var job = Journal.Load(path);
                // Persist OCR recovery or other normalized payload before attempting the append.
                Journal.Store(job);
                _ = Commit(job, null, onNoteSaved);
                restored++;
            }
            catch (CaptureJournal.RecordException error)
            {
                logger.Error($"Journal replay found a corrupt record {Path.GetFileName(path)}: {error.Message}");
                try { Journal.Quarantine(path); }
                catch (Exception quarantineError) { logger.Error($"Journal quarantine failed: {quarantineError}"); }
            }
            catch (Exception error)
            {
                logger.Error($"Journal replay failed for {Path.GetFileName(path)}: {error}");
            }

            await Task.Yield();
        }

        logger.Notice($"Journal replay restored {restored} capture(s).");
        return restored;
    }

    public void StartWatcher() => Monitor.Start();
    public Task SyncAsync() => Monitor.SyncAsync();
    public Task BackfillAsync() => Monitor.BackfillAsync();

    public byte[] AssetData(string assetPath)
    {
        var snapshot = Vault.FileSnapshot(assetPath);
        return snapshot?.Contents ?? throw MissingAsset(assetPath);
    }

    public string AssetUrl(string assetPath)
    {
        _ = Vault.FileSnapshot(assetPath, includingContents: false)
            ?? throw MissingAsset(assetPath);
        return Vault.UrlForRelativePath(assetPath);
    }

    private static FileNotFoundException MissingAsset(string assetPath) => new("The vault asset was not found.", assetPath);

    public async Task StopWatcherAsync() => await Monitor.StopAsync().ConfigureAwait(false);

    private void ThrowIfDisposed() => ObjectDisposedException.ThrowIf(disposed, this);

    public void Dispose()
    {
        if (disposed) { return; }
        disposed = true;
        Monitor.Dispose();
        Drafts.Dispose();
        Index.Dispose();
    }
}
