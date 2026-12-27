using System.Text;
using System.Text.Json;
using System.Text.Json.Serialization;
using CaptureApp.Core;

namespace CaptureApp.AppCore;

public sealed record NoteDraftSnapshot(
    [property: JsonPropertyName("text")] string Text,
    [property: JsonPropertyName("pinOnSave")] bool PinOnSave,
    [property: JsonPropertyName("folder")] NoteFolder? Folder = null);

/// Stores the editor text and pin intent as one atomically replaced snapshot.
public sealed class NoteDraftStore : IDisposable
{
    internal const string FileName = "draft-note.json";
    internal const string CorruptFileName = "draft-note.corrupt.json";

    private sealed record PendingWrite(string Text, bool? PinOnSave, Action<Exception>? OnFailure, NoteFolder? Folder);

    private static readonly JsonSerializerOptions JsonOptions = new()
    {
        PropertyNamingPolicy = JsonNamingPolicy.CamelCase,
        WriteIndented = false
    };

    private readonly object gate = new();
    private readonly TimeSpan debounceInterval;
    private readonly TimeSpan maxCoalescingInterval;
    private readonly Action? beforeScheduledWriteForTesting;
    private readonly AppLog logger;
    private Timer? scheduledWrite;
    private PendingWrite? pendingWrite;
    private DateTimeOffset? firstPendingAt;
    private long generation;
    private bool disposed;

    // A folder shortcut can reopen the same draft. Discarding or finishing it starts a new lifetime.
    private Guid draftId = Guid.NewGuid();
    internal Guid CurrentDraftId { get { lock (gate) { return draftId; } } }

    internal void FinishDraft(Guid id)
    {
        lock (gate) { if (draftId == id) { draftId = Guid.NewGuid(); } }
    }

    public string Url { get; }
    public string LegacyUrl { get; }

    public NoteDraftStore(string stateDirectory, TimeSpan? debounceInterval = null, TimeSpan? maxCoalescingInterval = null,
        Action? beforeScheduledWriteForTesting = null)
    {
        var directory = Path.GetFullPath(stateDirectory);
        Url = Path.Combine(directory, FileName);
        LegacyUrl = Path.Combine(directory, "draft-note.md");
        this.debounceInterval = debounceInterval ?? TimeSpan.FromMilliseconds(180);
        this.maxCoalescingInterval = maxCoalescingInterval ?? TimeSpan.FromSeconds(1);
        this.beforeScheduledWriteForTesting = beforeScheduledWriteForTesting;
        logger = new(directory, "drafts");
    }

    public string Load() => LoadSnapshot().Text;

    public NoteDraftSnapshot LoadSnapshot()
    {
        lock (gate)
        {
            ThrowIfDisposed();
            var generationToFlush = SupersedeScheduledWrite();
            if (pendingWrite is { } pending)
            {
                WriteSnapshot(pending);
                ClearPendingWrite(generationToFlush);
            }

            return Read();
        }
    }

    public void ScheduleStore(string text, bool? pinOnSave = null, Action<Exception>? onFailure = null, NoteFolder? folder = null)
    {
        lock (gate)
        {
            ThrowIfDisposed();
            if (string.IsNullOrWhiteSpace(text)) { draftId = Guid.NewGuid(); }
            var previous = pendingWrite;
            pendingWrite = new(text, pinOnSave ?? previous?.PinOnSave, onFailure, folder);
            generation++;
            firstPendingAt ??= DateTimeOffset.UtcNow;
            scheduledWrite?.Dispose();
            var quietDeadline = DateTimeOffset.UtcNow + debounceInterval;
            var maximumDeadline = firstPendingAt.Value + maxCoalescingInterval;
            var due = quietDeadline < maximumDeadline ? quietDeadline : maximumDeadline;
            var delay = due - DateTimeOffset.UtcNow;
            var scheduledGeneration = generation;
            scheduledWrite = new Timer(_ => PersistScheduledWrite(scheduledGeneration), null,
                delay <= TimeSpan.Zero ? TimeSpan.Zero : delay, Timeout.InfiniteTimeSpan);
        }
    }

    public void FlushScheduledStore(string text, bool? pinOnSave = null, NoteFolder? folder = null)
    {
        WriteNow(text, pinOnSave, folder, keepFailureHandler: true);
    }

    public void Store(string text, bool? pinOnSave = null, NoteFolder? folder = null)
    {
        WriteNow(text, pinOnSave, folder, keepFailureHandler: false);
    }

    public void SetPinOnSave(bool pin)
    {
        FlushPendingThen(hadPending =>
        {
            if (!hadPending)
            {
                var draft = Read();
                if (!string.IsNullOrWhiteSpace(draft.Text))
                {
                    Write(draft with { PinOnSave = pin });
                }
            }
        }, updatingPin: pin);
    }

    public void ClearIfMatching(string text, NoteFolder? folder = null)
    {
        FlushPendingThen(_ =>
        {
            var draft = Read();
            if (Matches(draft, text, folder))
            {
                Remove();
            }
        });
    }

    /// Applies the save's explicit intent or the intent on the matching current draft, then consumes it.
    public void CompleteSave(string matchingText, bool? pinOnSave, Action<bool> applyPin, NoteFolder? folder = null)
    {
        FlushPendingThen(_ =>
        {
            var draft = Read();
            var matches = Matches(draft, matchingText, folder);
            applyPin(pinOnSave ?? (matches && draft.PinOnSave));
            if (matches)
            {
                Remove();
            }
        });
    }

    private void FlushPendingThen(Action<bool> body, bool? updatingPin = null)
    {
        lock (gate)
        {
            ThrowIfDisposed();
            var writeGeneration = SupersedeScheduledWrite(updatingPin: updatingPin);
            var hadPending = false;
            if (pendingWrite is { } pending)
            {
                WriteSnapshot(pending);
                hadPending = true;
            }

            body(hadPending);
            ClearPendingWrite(writeGeneration);
        }
    }

    private void PersistScheduledWrite(long expectedGeneration)
    {
        Action<Exception>? failure = null;
        Exception? error = null;
        lock (gate)
        {
            if (disposed || generation != expectedGeneration || pendingWrite is not { } pending)
            {
                return;
            }

            try
            {
                beforeScheduledWriteForTesting?.Invoke();
                WriteSnapshot(pending);
                ClearPendingWrite(expectedGeneration);
            }
            catch (Exception caught)
            {
                scheduledWrite?.Dispose();
                scheduledWrite = null;
                firstPendingAt = DateTimeOffset.UtcNow;
                failure = pendingWrite?.OnFailure;
                error = caught;
                logger.Error($"Scheduled draft write failed: {caught.Message}");
            }
        }

        if (error is not null)
        {
            try { failure?.Invoke(error); }
            catch (Exception callbackError) { logger.Error($"Draft write failure handler failed: {callbackError}"); }
        }
    }

    private void WriteNow(string text, bool? pinOnSave, NoteFolder? folder, bool keepFailureHandler)
    {
        lock (gate)
        {
            ThrowIfDisposed();
            if (string.IsNullOrWhiteSpace(text)) { draftId = Guid.NewGuid(); }
            var pending = ReplacePendingWrite(text, pinOnSave, folder, keepFailureHandler);
            var writeGeneration = generation;
            WriteSnapshot(pending);
            ClearPendingWrite(writeGeneration);
        }
    }

    private PendingWrite ReplacePendingWrite(string text, bool? pinOnSave, NoteFolder? folder, bool keepFailureHandler = true)
    {
        var previous = pendingWrite;
        var pending = new PendingWrite(text, pinOnSave ?? previous?.PinOnSave,
            keepFailureHandler ? previous?.OnFailure : null, folder);
        generation++;
        scheduledWrite?.Dispose();
        scheduledWrite = null;
        firstPendingAt = null;
        pendingWrite = pending;
        return pending;
    }

    private long SupersedeScheduledWrite(bool? updatingPin = null)
    {
        generation++;
        scheduledWrite?.Dispose();
        scheduledWrite = null;
        firstPendingAt = null;
        if (updatingPin is { } pin && pendingWrite is { } pending)
        {
            pendingWrite = pending with { PinOnSave = pin };
        }

        return generation;
    }

    private void ClearPendingWrite(long expectedGeneration)
    {
        if (generation != expectedGeneration)
        {
            return;
        }

        pendingWrite = null;
        scheduledWrite?.Dispose();
        scheduledWrite = null;
        firstPendingAt = null;
    }

    private void WriteSnapshot(PendingWrite pending)
    {
        if (string.IsNullOrWhiteSpace(pending.Text))
        {
            Remove();
            return;
        }

        var pin = pending.PinOnSave ?? Read().PinOnSave;
        Write(new(pending.Text, pin, pending.Folder));
    }

    private NoteDraftSnapshot Read()
    {
        try
        {
            var bytes = File.ReadAllBytes(Url);
            var draft = JsonSerializer.Deserialize<NoteDraftSnapshot>(bytes, JsonOptions);
            if (draft?.Text is null)
            {
                throw new JsonException("Draft text is missing.");
            }

            return draft;
        }
        catch (JsonException)
        {
            var corrupt = Path.Combine(Path.GetDirectoryName(Url)!, CorruptFileName);
            try { File.Move(Url, corrupt, true); }
            catch (FileNotFoundException) { }
            return new("", false);
        }
        catch (FileNotFoundException)
        {
            try { return new(File.ReadAllText(LegacyUrl, new UTF8Encoding(false, true)), false); }
            catch (FileNotFoundException) { return new("", false); }
            catch (DirectoryNotFoundException) { return new("", false); }
        }
        catch (DirectoryNotFoundException)
        {
            return new("", false);
        }
    }

    private static bool Matches(NoteDraftSnapshot draft, string text, NoteFolder? folder) =>
        draft.Folder == folder && CaptureFormat.NoteBody(draft.Text) == CaptureFormat.NoteBody(text);

    private void Write(NoteDraftSnapshot draft)
    {
        var bytes = JsonSerializer.SerializeToUtf8Bytes(draft, JsonOptions);
        DurableFile.Write(Url, bytes);
        RemoveFile(LegacyUrl);
    }

    private void Remove()
    {
        RemoveFile(LegacyUrl);
        RemoveFile(Url);
    }

    private static void RemoveFile(string path)
    {
        try { File.Delete(path); }
        catch (DirectoryNotFoundException) { }
    }

    private void ThrowIfDisposed() => ObjectDisposedException.ThrowIf(disposed, this);

    public void Dispose()
    {
        lock (gate)
        {
            disposed = true;
            scheduledWrite?.Dispose();
            scheduledWrite = null;
        }
    }
}
