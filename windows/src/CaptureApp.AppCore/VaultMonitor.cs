using System.Collections.Frozen;
using CaptureApp.Core;
using CaptureApp.Core.Index;

namespace CaptureApp.AppCore;

public sealed record VaultRefreshRequest(bool Notes, bool Assets, IReadOnlySet<string>? RecheckingAssetPaths)
{
    internal IReadOnlySet<string>? CandidateAssetPaths { get; init; }
}

/// Merges watcher notifications and serializes index refresh work.
public sealed class VaultMonitor : IDisposable
{
    private readonly object gate = new();
    private readonly VaultWatcher watcher;
    private readonly SearchIndex index;
    private readonly AppLog logger;
    private readonly Func<Task>? afterIndexSyncForTesting;
    private Task? worker;
    private bool notesDirty;
    private bool fullNoteSync;
    private readonly HashSet<string> changedNotes = new(StringComparer.Ordinal);
    private bool assetsDirty;
    private bool fullAssetValidation;
    private bool stopped;
    private readonly HashSet<string> changedAssetPaths = new(StringComparer.OrdinalIgnoreCase);

    public event Action<VaultChange>? ChangeReceived;
    public event Action<VaultRefreshRequest>? RefreshRequested;
    public bool IsRunning
    {
        get
        {
            lock (gate) { return !stopped && watcher.IsRunning; }
        }
    }

    public VaultMonitor(Vault vault, SearchIndex index, string stateDirectory, double latency = 1.0,
        Func<Task>? afterIndexSyncForTesting = null)
    {
        this.index = index;
        logger = new(stateDirectory, "vault-monitor");
        this.afterIndexSyncForTesting = afterIndexSyncForTesting;
        watcher = new(vault, OnChanged, latency);
    }

    public void Start()
    {
        lock (gate) { ObjectDisposedException.ThrowIf(stopped, this); }
        watcher.Start(); // Outside the gate: watcher deliveries take the gate on their own thread.
        bool lostStop;
        lock (gate) { lostStop = stopped; }
        if (lostStop) { watcher.Stop(); } // StopAsync ran while Start was in flight.
    }

    public Task SyncAsync() => QueueRefresh(notes: true, assets: false, fullAssetValidation: false, [], null);
    public Task BackfillAsync() => QueueRefresh(notes: false, assets: true, fullAssetValidation: true, [], null);

    public void RefreshExternalRoots()
    {
        lock (gate) { if (stopped) { return; } }
        watcher.RefreshExternalRoots();
    }

    public async Task StopAsync()
    {
        Task? pending;
        lock (gate)
        {
            stopped = true;
            notesDirty = false;
            fullNoteSync = false;
            changedNotes.Clear();
            assetsDirty = false;
            fullAssetValidation = false;
            changedAssetPaths.Clear();
            pending = worker;
        }

        watcher.Stop();
        if (pending is not null)
        {
            await pending.ConfigureAwait(false);
        }
    }

    internal void OnChanged(VaultChange change)
    {
        lock (gate)
        {
            if (stopped) { return; }
        }

        var fullNotes = change.NeedsFullSync || change.ExternalRegistryRecovered || change.ExternalRegistryError is not null;
        var notes = fullNotes || change.NotesChanged.Count != 0;
        var knownAssets = change.AssetsChanged.All(IsKnownAssetPath);
        var fullValidation = change.NeedsFullSync || (change.AssetsChanged.Count != 0 && !knownAssets);
        _ = QueueRefresh(notes, change.NeedsFullSync || notes || change.AssetsChanged.Count != 0,
            fullValidation, change.AssetsChanged, fullNotes ? null : change.NotesChanged);
        try { ChangeReceived?.Invoke(change); }
        catch (Exception error) { logger.Error($"Watcher change observer failed: {error}"); }
    }

    private Task QueueRefresh(bool notes, bool assets, bool fullAssetValidation, IEnumerable<string> assetPaths,
        IEnumerable<string>? notePaths)
    {
        lock (gate)
        {
            if (stopped) { return Task.CompletedTask; }
            notesDirty |= notes;
            if (notes)
            {
                fullNoteSync |= notePaths is null;
                if (fullNoteSync) { changedNotes.Clear(); }
                else { changedNotes.UnionWith(notePaths!); }
            }
            assetsDirty |= assets;
            if (assets)
            {
                this.fullAssetValidation |= fullAssetValidation;
                if (this.fullAssetValidation)
                {
                    changedAssetPaths.Clear();
                }
                else
                {
                    changedAssetPaths.UnionWith(assetPaths.Select(CanonicalAssetPath));
                }
            }

            worker ??= Task.Run(DrainAsync);
            return worker;
        }
    }

    private async Task DrainAsync()
    {
        while (true)
        {
            VaultRefreshRequest request;
            IReadOnlySet<string>? notePaths;
            lock (gate)
            {
                if (stopped || (!notesDirty && !assetsDirty))
                {
                    worker = null;
                    return;
                }

                var notes = notesDirty;
                var assets = assetsDirty;
                var full = fullAssetValidation;
                var paths = assets && !full ? changedAssetPaths.ToFrozenSet(StringComparer.OrdinalIgnoreCase) : null;
                notePaths = notes && !fullNoteSync ? changedNotes.ToFrozenSet(StringComparer.Ordinal) : null;
                notesDirty = false;
                fullNoteSync = false;
                changedNotes.Clear();
                assetsDirty = false;
                fullAssetValidation = false;
                changedAssetPaths.Clear();
                request = new(notes, assets, paths) { CandidateAssetPaths = notes ? null : paths };
            }

            try
            {
                if (request.Notes)
                {
                    if (notePaths is null) { await Task.Run(index.Sync).ConfigureAwait(false); }
                    else
                    {
                        var scoped = await Task.Run(() => index.SyncNotes(notePaths)).ConfigureAwait(false);
                        if (scoped is { } assets && request.RecheckingAssetPaths is { } rechecking)
                        {
                            request = request with
                            {
                                RecheckingAssetPaths = rechecking.Concat(assets.NewlyReferenced).ToFrozenSet(StringComparer.OrdinalIgnoreCase),
                                CandidateAssetPaths = rechecking.Concat(assets.Referenced).ToFrozenSet(StringComparer.OrdinalIgnoreCase)
                            };
                        }
                    }
                    if (afterIndexSyncForTesting is not null)
                    {
                        await afterIndexSyncForTesting().ConfigureAwait(false);
                    }
                }

                try { RefreshRequested?.Invoke(request); }
                catch (Exception error) { logger.Error($"Refresh observer failed: {error}"); }
            }
            catch (Exception error)
            {
                logger.Error($"Index refresh failed: {error}");
            }
        }
    }

    internal static bool IsKnownAssetPath(string path)
    {
        var components = path.Split('/', StringSplitOptions.None);
        return !path.StartsWith("/", StringComparison.Ordinal) && components.Length >= 2
            && Vault.IsAssetPath(path)
            && components.All(component => component.Length != 0 && component is not ("." or ".."));
    }

    // Recheck membership ignores case over the whole path, so only the assets root spelling is normalized.
    internal static string CanonicalAssetPath(string path)
    {
        if (!Vault.IsAssetPath(path)) { return path; }
        var separator = path.IndexOf('/');
        return separator < 0 ? Vault.AssetsDirectoryName : Vault.AssetsDirectoryName + path[separator..];
    }

    public void Dispose() => StopAsync().GetAwaiter().GetResult();
}
