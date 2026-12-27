using CaptureApp.Core;

namespace CaptureApp.AppCore;

public abstract record ThoughtSaveOutcome
{
    public sealed record Saved : ThoughtSaveOutcome;
    public sealed record Failed(string Message) : ThoughtSaveOutcome;
}

public sealed class ThoughtComposer(Func<string?, Guid, string, Task> write)
{
    internal readonly record struct Identity(Guid CaptureId, string? SessionPath)
    {
        internal static Identity ForNote(Guid id, string? noteId) =>
            new(id, noteId?.StartsWith(Vault.SessionsDirectoryName + "/", StringComparison.Ordinal) == true ? noteId : null);
    }

    public const string SaveFailedMessage = "Couldn't save your thought. Your text is kept.";
    public const string CaptureNotFoundMessage = "Couldn't find that capture in its note. Your text is kept.";
    private readonly object gate = new();
    private readonly Dictionary<Identity, string> drafts = [];
    private readonly Dictionary<Identity, string> saved = [];
    private readonly Dictionary<Identity, Func<Task<string>>> destinations = [];
    private readonly Dictionary<Identity, Task> saveTails = [];
    public IReadOnlyDictionary<Guid, string> Drafts
    {
        get
        {
            lock (gate)
            {
                return drafts.Where(entry => entry.Key.SessionPath is null)
                    .ToDictionary(entry => entry.Key.CaptureId, entry => entry.Value);
            }
        }
    }

    public string Begin(Guid captureId, string? savedThought, Func<Task<string>> destination, bool savedStateLoaded = false)
        => Begin(new Identity(captureId, null), savedThought, destination, savedStateLoaded);

    internal string Begin(Identity identity, string? savedThought, Func<Task<string>> destination, bool savedStateLoaded = false)
    {
        lock (gate)
        {
            if (savedThought is not null) saved[identity] = savedThought;
            else if (savedStateLoaded) saved.Remove(identity);
            destinations[identity] = destination;
            return drafts.GetValueOrDefault(identity) ?? saved.GetValueOrDefault(identity) ?? "";
        }
    }

    public void Close(Guid captureId, string text) => Close(new Identity(captureId, null), text);

    internal void Close(Identity identity, string text)
    {
        lock (gate)
        {
            if (!saveTails.ContainsKey(identity) && text == (saved.GetValueOrDefault(identity) ?? "")) drafts.Remove(identity);
            else drafts[identity] = text;
        }
    }

    public Task<ThoughtSaveOutcome> SaveAsync(Guid captureId, string text) => SaveAsync(new Identity(captureId, null), text, write);

    internal Task<ThoughtSaveOutcome> SaveAsync(Identity identity, string text) => SaveAsync(identity, text, write);

    internal Task<ThoughtSaveOutcome> SaveAsync(Guid captureId, string text, Func<string?, Guid, string, Task> save) =>
        SaveAsync(new Identity(captureId, null), text, save);

    internal async Task<ThoughtSaveOutcome> SaveAsync(Identity identity, string text, Func<string?, Guid, string, Task> save)
    {
        Task predecessor;
        var completion = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        Func<Task<string>> destination;
        lock (gate)
        {
            drafts[identity] = text;
            if (!destinations.TryGetValue(identity, out destination!))
                return new ThoughtSaveOutcome.Failed(CaptureNotFoundMessage);
            predecessor = saveTails.GetValueOrDefault(identity) ?? Task.CompletedTask;
            saveTails[identity] = completion.Task;
        }
        try
        {
            await predecessor.ConfigureAwait(false);
            await save(string.IsNullOrWhiteSpace(text) ? null : text, identity.CaptureId, await destination().ConfigureAwait(false)).ConfigureAwait(false);
            lock (gate)
            {
                if (string.IsNullOrWhiteSpace(text)) saved.Remove(identity); else saved[identity] = text;
                if (saveTails.TryGetValue(identity, out var tail) && ReferenceEquals(tail, completion.Task))
                {
                    if (drafts.TryGetValue(identity, out var draft) && draft == text) drafts.Remove(identity);
                    saveTails.Remove(identity);
                }
            }
            return new ThoughtSaveOutcome.Saved();
        }
        catch (Exception error)
        {
            // Leave any newer draft written via Close() while the save was running intact.
            lock (gate)
            {
                if (saveTails.TryGetValue(identity, out var tail) && ReferenceEquals(tail, completion.Task))
                {
                    if (drafts.TryGetValue(identity, out var draft) && draft != text
                        && draft == (saved.GetValueOrDefault(identity) ?? "")) drafts.Remove(identity);
                    saveTails.Remove(identity);
                }
            }
            return new ThoughtSaveOutcome.Failed(error is ThoughtWriteException { Kind: ThoughtWriteError.CaptureNotFound } ? CaptureNotFoundMessage : SaveFailedMessage);
        }
        finally
        {
            completion.TrySetResult();
        }
    }
}
