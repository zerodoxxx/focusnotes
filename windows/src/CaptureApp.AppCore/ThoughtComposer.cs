using CaptureApp.Core;

namespace CaptureApp.AppCore;

public abstract record ThoughtSaveOutcome
{
    public sealed record Saved : ThoughtSaveOutcome;
    public sealed record Failed(string Message) : ThoughtSaveOutcome;
}

public sealed class ThoughtComposer(Func<string?, Guid, string, Task> write)
{
    public const string SaveFailedMessage = "Couldn't save your thought. Your text is kept.";
    public const string CaptureNotFoundMessage = "Couldn't find that capture in its note. Your text is kept.";
    private readonly object gate = new();
    private readonly Dictionary<Guid, string> drafts = [];
    private readonly Dictionary<Guid, string> saved = [];
    private readonly Dictionary<Guid, Func<Task<string>>> destinations = [];
    private readonly Dictionary<Guid, Task> saveTails = [];
    public IReadOnlyDictionary<Guid, string> Drafts { get { lock (gate) { return new Dictionary<Guid, string>(drafts); } } }

    public string Begin(Guid captureId, string? savedThought, Func<Task<string>> destination, bool savedStateLoaded = false)
    {
        lock (gate)
        {
            if (savedThought is not null) saved[captureId] = savedThought;
            else if (savedStateLoaded) saved.Remove(captureId);
            destinations[captureId] = destination;
            return drafts.GetValueOrDefault(captureId) ?? saved.GetValueOrDefault(captureId) ?? "";
        }
    }

    public void Close(Guid captureId, string text)
    {
        lock (gate)
        {
            if (!saveTails.ContainsKey(captureId) && text == (saved.GetValueOrDefault(captureId) ?? "")) drafts.Remove(captureId);
            else drafts[captureId] = text;
        }
    }

    public Task<ThoughtSaveOutcome> SaveAsync(Guid captureId, string text) => SaveAsync(captureId, text, write);

    internal async Task<ThoughtSaveOutcome> SaveAsync(Guid captureId, string text, Func<string?, Guid, string, Task> save)
    {
        Task predecessor;
        var completion = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        Func<Task<string>> destination;
        lock (gate)
        {
            drafts[captureId] = text;
            if (!destinations.TryGetValue(captureId, out destination!))
                return new ThoughtSaveOutcome.Failed(CaptureNotFoundMessage);
            predecessor = saveTails.GetValueOrDefault(captureId) ?? Task.CompletedTask;
            saveTails[captureId] = completion.Task;
        }
        try
        {
            await predecessor.ConfigureAwait(false);
            await save(string.IsNullOrWhiteSpace(text) ? null : text, captureId, await destination().ConfigureAwait(false)).ConfigureAwait(false);
            lock (gate)
            {
                if (string.IsNullOrWhiteSpace(text)) saved.Remove(captureId); else saved[captureId] = text;
                if (saveTails.TryGetValue(captureId, out var tail) && ReferenceEquals(tail, completion.Task))
                {
                    if (drafts.TryGetValue(captureId, out var draft) && draft == text) drafts.Remove(captureId);
                    saveTails.Remove(captureId);
                }
            }
            return new ThoughtSaveOutcome.Saved();
        }
        catch (Exception error)
        {
            // Leave any newer draft written via Close() while the save was running intact.
            lock (gate)
            {
                if (saveTails.TryGetValue(captureId, out var tail) && ReferenceEquals(tail, completion.Task))
                {
                    if (drafts.TryGetValue(captureId, out var draft) && draft != text
                        && draft == (saved.GetValueOrDefault(captureId) ?? "")) drafts.Remove(captureId);
                    saveTails.Remove(captureId);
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
