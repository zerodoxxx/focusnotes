using System.Collections.Concurrent;
using System.Text;

namespace CaptureApp.Core;
/// Safe reads and durable, exclusive writes for both vault and registered HOME files.
public static partial class NoteFile
{
    public static readonly Encoding Utf8 = new UTF8Encoding(false, true);
    private static readonly ConcurrentDictionary<string, object> Gates = new(StringComparer.Ordinal);
    internal static object Gate(string path) => Gates.GetOrAdd(path, _ => new());

    public static string ResolveSelectedRoot(string path)
    {
        var full = Path.GetFullPath(path);
        var current = Path.GetPathRoot(full)!;
        foreach (var part in full[current.Length..].Split(Path.DirectorySeparatorChar, StringSplitOptions.RemoveEmptyEntries))
        {
            current = Path.Combine(current, part);
            var info = new DirectoryInfo(current);
            if (info.LinkTarget is not null)
            {
                current = info.ResolveLinkTarget(true)?.FullName ?? throw new IOException("Broken selected-root link.");
            }
        }

        return Path.TrimEndingDirectorySeparator(current);
    }

    public static string SafePath(string root, string relativePath, bool createParents = false)
    {
        var parts = Vault.PathComponents(relativePath);
        var current = root;
        ValidateDirectory(current, createParents);
        for (var i = 0; i < parts.Length; i++)
        {
            current = Path.Combine(current, parts[i]);
            var metadata = FileMetadata.At(current);
            if (metadata?.IsLink == true || metadata is null && (File.Exists(current) || Directory.Exists(current)) && (File.GetAttributes(current) & FileAttributes.ReparsePoint) != 0)
            {
                throw new VaultFileException(VaultFileError.PermissionDenied, "Managed paths cannot contain links.");
            }

            if (i < parts.Length - 1)
            {
                ValidateDirectory(current, createParents);
            }
        }

        return current;
    }

    private static void ValidateDirectory(string path, bool create)
    {
        var value = FileMetadata.At(path);
        if (value is null && create)
        {
            var parent = Path.GetDirectoryName(path);
            if (parent is not null && parent != path)
            {
                ValidateDirectory(parent, true);
            }

            if (OperatingSystem.IsWindows())
            {
                Directory.CreateDirectory(path);
            }
            else
            {
                Directory.CreateDirectory(path, UnixFileMode.UserRead | UnixFileMode.UserWrite | UnixFileMode.UserExecute);
            }

            value = FileMetadata.At(path);
        }

        if (value is null)
        {
            throw new DirectoryNotFoundException(path);
        }

        // The selected root's ancestors may be system-owned; the managed root/children are owned.
        value.Validate(directory: true);
    }

    public static void PrepareRoot(string root)
    {
        ValidateDirectory(root, true);
        if (SweptRoots.TryAdd(root, true)) { _ = Task.Run(() => SweepStaleTemporaries(root)); }
    }

    private static readonly ConcurrentDictionary<string, bool> SweptRoots = new(StringComparer.Ordinal);

    // Best effort: remove ".pending-<guid>" files that a crashed write left behind. Skips dot-directories,
    // links and cloud placeholders (same attributes WatchSnapshot treats as online-only).
    internal static void SweepStaleTemporaries(string root, TimeSpan? olderThan = null)
    {
        var cutoff = DateTime.UtcNow - (olderThan ?? TimeSpan.FromHours(1));
        const FileAttributes skip = FileAttributes.ReparsePoint | FileAttributes.Offline | CloudRecall.Mask;
        var options = new EnumerationOptions { AttributesToSkip = skip };
        var pending = new Stack<string>();
        pending.Push(root);
        while (pending.TryPop(out var directory))
        {
            try
            {
                foreach (var path in Directory.EnumerateFileSystemEntries(directory, "*", options))
                {
                    var name = Path.GetFileName(path);
                    try
                    {
                        if (Directory.Exists(path)) { if (!name.StartsWith('.')) { pending.Push(path); } }
                        else if (TempNames.IsPending(name) && File.GetLastWriteTimeUtc(path) < cutoff) { File.Delete(path); }
                        else if (RecoveredTarget(name) is { } targetName) { RestoreRecovered(root, Path.Combine(directory, targetName)); }
                    }
                    catch (Exception error) when (error is IOException or UnauthorizedAccessException) { }
                }
            }
            catch (Exception error) when (error is IOException or UnauthorizedAccessException) { }
        }
    }

    // Receives problems Core cannot show itself (the app wires this to its file log). Always also traced.
    public static Action<string>? Problem { get; set; }

    // Test seams: replace/move used by ReplaceFile instead of the real calls, scoped to the calling flow.
    internal static readonly AsyncLocal<Action<string, string>?> ReplaceHook = new();
    // Runs after validation, immediately before each backed replacement during a thought rewrite.
    internal static readonly AsyncLocal<Action<string>?> BeforeThoughtReplaceHook = new();
    // Intercepts every NoteFile.Move call, so it sees state-file (DurableFile) moves as well as note moves.
    internal static readonly AsyncLocal<Action<string, string>?> MoveHook = new();
    // Test seam: replaces the note append's write (handle, offset, data), so a test can write some bytes and then fail.
    internal static readonly AsyncLocal<Action<Microsoft.Win32.SafeHandles.SafeFileHandle, long, byte[]>?> AppendWriteHook = new();

    // Windows overwrites through ReplaceFile; elsewhere only a test hook needs that path.
    private static bool UsesReplaceFile => OperatingSystem.IsWindows() || ReplaceHook.Value is not null;

    internal static void Report(string message)
    {
        System.Diagnostics.Trace.TraceError(message);
        try { Problem?.Invoke(message); }
        catch (Exception) { }
    }

    internal static void Move(string source, string destination, bool overwrite)
    {
        if (MoveHook.Value is { } move) { move(source, destination); return; }
        File.Move(source, destination, overwrite);
    }

    // Decodes the target name from an on-disk ".recovered-" name; null unless it is a plain, valid file name.
    private static string? RecoveredTarget(string name)
    {
        var match = TempNames.RecoveredPattern.Match(name);
        if (!match.Success) { return null; }
        string target;
        try { target = Utf8.GetString(Convert.FromHexString(match.Groups["target"].Value)); }
        catch (Exception error) when (error is FormatException or ArgumentException) { return null; }
        return ValidTargetName(target) ? target : null;
    }

    private static bool ValidTargetName(string target)
    {
        if (target.Length == 0 || Path.GetFileName(target) != target || target.StartsWith('.') || target is "." or ".."
            || target.IndexOfAny(['/', '\\', ':', '\0']) >= 0 || NoteTitle.ContainsControlCharacters(target)) { return false; }
        try { new VaultNamingRules().ValidateComponent(target); }
        catch (NotePathNameException) { return false; }
        return true;
    }

    // Moves the newest ".recovered-" copy of a missing target back into place; never overwrites. Older copies
    // are renamed to the plain, non-restorable name (never deleted). Call under no lock; it takes the target's gate.
    // Returns false only when a restorable copy exists, could not be moved back and the target is still missing,
    // so a caller that writes must not start a fresh note; every other outcome, including "nothing to restore", returns true.
    internal static bool RestoreRecovered(string root, string target)
    {
        var targetName = Path.GetFileName(target);
        var directory = Path.GetDirectoryName(target)!;
        string safe;
        try { safe = SafePath(root, CaptureFormat.RelativePath(root, target)); }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException) { return true; }
        if (!string.Equals(safe, target, StringComparison.Ordinal) || !ValidTargetName(targetName)) { return true; }
        lock (Gate(safe))
        {
            if (FileMetadata.At(safe) is not null) { return true; }
            var candidates = RecoveredCandidates(directory, targetName);
            if (candidates is null || candidates.Count == 0) { return true; }
            // Only the newest copy is ever restored; if that move fails, keep everything for a later attempt.
            try { Move(candidates[0], safe, false); }
            catch (Exception error) when (error is IOException or UnauthorizedAccessException)
            {
                Report($"Could not restore {targetName} from {candidates[0]}: {error}");
                // If the target was recreated since the check, the move lost to it; that is not a failed restore.
                return FileMetadata.At(safe) is not null;
            }

            Report($"Restored {targetName} from {candidates[0]}");
            Retire(directory, candidates.Skip(1));
            return true;
        }
    }

    // Restorable copies for a target, newest first; links, placeholders and non-files are skipped like the sweep does.
    private static List<string>? RecoveredCandidates(string directory, string targetName)
    {
        const FileAttributes skip = FileAttributes.ReparsePoint | FileAttributes.Offline | CloudRecall.Mask;
        var suffix = "-" + Convert.ToHexStringLower(Utf8.GetBytes(targetName));
        try
        {
            return Directory.GetFiles(directory, TempNames.RecoveredPrefix + "*" + suffix)
                .Where(path => RecoveredTarget(Path.GetFileName(path)) == targetName
                    && FileMetadata.At(path) is { IsLink: false } && (File.GetAttributes(path) & (skip | FileAttributes.Directory)) == 0)
                .OrderByDescending(File.GetLastWriteTimeUtc).ThenByDescending(path => path, StringComparer.Ordinal).ToList();
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException) { return null; }
    }

    // Renames copies to the plain, non-restorable name; never deletes them.
    private static void Retire(string directory, IEnumerable<string> copies)
    {
        foreach (var copy in copies)
        {
            try { File.Move(copy, Path.Combine(directory, RecoveredName(TempNames.PendingPrefix + TempNames.RecoveredPattern.Match(Path.GetFileName(copy)).Groups["id"].Value, null)), false); }
            catch (Exception error) when (error is IOException or UnauthorizedAccessException) { }
        }
    }

    // A freshly installed target must not be shadowed by a stale restorable copy that a later sweep would resurrect.
    private static void RetireRecovered(string target)
    {
        var directory = Path.GetDirectoryName(target)!;
        var name = Path.GetFileName(target);
        if (!ValidTargetName(name)) { return; }
        lock (Gate(target))
        {
            if (RecoveredCandidates(directory, name) is { } copies) { Retire(directory, copies); }
        }
    }

    public static void PrepareManagedDirectory(string root, string relativePath)
    {
        var path = SafePath(root, relativePath + "/.directory-check", true);
        _ = path;
    }

    internal static FileStream OpenExclusive(string path, FileMode mode, FileAccess access, bool retrySharing = true)
    {
        var until = Environment.TickCount64 + FileRetry.LockedRetryBudgetMs;
        while (true)
        {
            var metadata = FileMetadata.At(path);
            metadata?.Validate();
            try
            {
                var options = new FileStreamOptions
                {
                    Mode = mode,
                    Access = access,
                    Share = FileShare.None,
                    BufferSize = 4096
                };
                if (!OperatingSystem.IsWindows() && mode is FileMode.CreateNew or FileMode.OpenOrCreate)
                {
                    options.UnixCreateMode = UnixFileMode.UserRead | UnixFileMode.UserWrite;
                }

                var stream = new FileStream(path, options);
                try
                {
                    var opened = FileMetadata.Of(stream);
                    opened.Validate();
                    if (metadata is not null && !metadata.SameFile(opened))
                    {
                        throw new VaultFileException(VaultFileError.Changed);
                    }

                    return stream;
                }
                catch
                {
                    stream.Dispose();
                    throw;
                }
            }
            catch (IOException error) when (retrySharing && error is not VaultFileException && Environment.TickCount64 < until && FileErrors.IsSharingViolation(error))
            {
                Thread.Sleep(FileRetry.LockedRetryPollMs);
            }
        }
    }

    public static VaultFileSnapshot? ReadManagedSnapshot(string root, string relativePath, bool includingContents = true)
        => ReadManagedSnapshot(root, relativePath, includingContents, retrySharing: true);

    internal static VaultFileSnapshot? ReadManagedSnapshot(string root, string relativePath, bool includingContents, bool retrySharing)
    {
        string path;
        try
        {
            path = SafePath(root, relativePath);
        }
        catch (DirectoryNotFoundException)
        {
            return null;
        }

        lock (Gate(path))
        {
            if (FileMetadata.At(path) is null)
            {
                return null;
            }

            using var stream = OpenExclusive(path, FileMode.Open, FileAccess.Read, retrySharing);
            var initial = FileMetadata.Of(stream);
            byte[]? contents = null;
            if (includingContents)
            {
                using var buffer = new MemoryStream();
                stream.CopyTo(buffer);
                contents = buffer.ToArray();
            }

            var final = FileMetadata.Of(stream);
            if (initial != final || FileMetadata.At(SafePath(root, relativePath)) is not { } named || !initial.SameFile(named))
            {
                throw new VaultFileException(VaultFileError.Changed);
            }

            return VaultFileSnapshot.From(final, contents);
        }
    }

    public static byte[]? ReadManagedPrefix(int count, string root, string relativePath)
    {
        string path;
        try
        {
            path = SafePath(root, relativePath);
        }
        catch (DirectoryNotFoundException)
        {
            return null;
        }

        lock (Gate(path))
        {
            if (FileMetadata.At(path) is null)
            {
                return null;
            }

            using var stream = OpenExclusive(path, FileMode.Open, FileAccess.Read);
            var before = FileMetadata.Of(stream);
            var bytes = new byte[(int)Math.Min(count, stream.Length)];
            stream.ReadExactly(bytes);
            if (FileMetadata.At(SafePath(root, relativePath)) is not { } named || !before.SameFile(named))
            {
                return null;
            }

            return bytes;
        }
    }

    /// Atomically installs a fresh file, returning false for an existing safe target.
    public static bool TryCreateNew(byte[] data, string root, string relativePath)
    {
        var path = SafePath(root, relativePath);
        lock (Gate(path))
        {
            if (FileMetadata.At(path) is not null) return false;
            try { AtomicWrite(data, root, relativePath, overwrite: false); }
            catch (IOException) when (FileMetadata.At(path) is not null)
            {
                // Validate again so a collision cannot hide a newly inserted link.
                _ = SafePath(root, relativePath);
                return false;
            }
            return true;
        }
    }

    public static void Create(byte[] data, string root, string relativePath)
    {
        var path = SafePath(root, relativePath);
        lock (Gate(path))
        {
            if (FileMetadata.At(path) is not null)
            {
                using var existing = OpenExclusive(path, FileMode.Open, FileAccess.Read);
                return;
            }

            try
            {
                AtomicWrite(data, root, relativePath, overwrite: false);
            }
            catch (IOException) when (FileMetadata.At(path) is not null)
            {
                using var existing = OpenExclusive(path, FileMode.Open, FileAccess.Read);
            }
        }
    }

    public static void PrepareInbox(string root)
    {
        Create(Utf8.GetBytes(CaptureFormat.NoteHeader(Vault.InboxTitle)), root, Vault.InboxFileName);
        var path = SafePath(root, Vault.InboxFileName);
        if (!OperatingSystem.IsWindows())
        {
            using var stream = OpenExclusive(path, FileMode.Open, FileAccess.Read);
            var mode = File.GetUnixFileMode(stream.SafeFileHandle);
            var ownerOnly = mode & (UnixFileMode.UserRead | UnixFileMode.UserWrite | UnixFileMode.UserExecute);
            // Even a redundant chmod advances the change time used by the note index.
            if (mode != ownerOnly) { File.SetUnixFileMode(stream.SafeFileHandle, ownerOnly); }
        }
    }

    internal static void Rewrite(string root, string relativePath, Action<string>? beforeWrite, Action<string>? afterWrite, Func<string, string> transform)
    {
        var target = SafePath(root, relativePath);
        lock (Gate(target))
        {
            for (var attempt = 0; ; attempt++)
            {
                using var original = OpenRenameSource(target);
                var initial = FileMetadata.Of(original);
                initial.Validate();
                using var buffer = new MemoryStream();
                original.CopyTo(buffer);
                var bytes = buffer.ToArray();
                var updated = Utf8.GetBytes(transform(Utf8.GetString(bytes)));
                if (updated.AsSpan().SequenceEqual(bytes)) return;
                try
                {
                    AtomicWrite(updated, root, relativePath, true, beforeInstall: () =>
                    {
                        beforeWrite?.Invoke(target);
                        var named = FileMetadata.At(SafePath(root, relativePath));
                        named?.Validate();
                        if (named is null || !initial.SameFile(named) || FileMetadata.Of(original) != initial)
                            throw new VaultFileException(VaultFileError.Changed);
                        // The rename-source handle permits replacement while denying writers.
                    }, replace: (temporary, path) => InstallThought(temporary, path, original, initial, bytes, updated));
                    afterWrite?.Invoke(target);
                    return;
                }
                catch (VaultFileException error) when (error.Kind == VaultFileError.Changed && attempt < 3) { }
            }
        }
    }

    public static void AtomicWrite(byte[] bytes, string root, string relativePath, bool overwrite = true) =>
        AtomicWrite(bytes, root, relativePath, overwrite, null);

    private static void AtomicWrite(byte[] bytes, string root, string relativePath, bool overwrite, Action? beforeInstall,
        Action<string, string>? replace = null)
    {
        var target = SafePath(root, relativePath, true);
        var existing = FileMetadata.At(target);
        existing?.Validate();
        var temporary = Path.Combine(Path.GetDirectoryName(target)!, TempNames.PendingPrefix + Guid.NewGuid().ToString("N"));
        FileMetadata? replaced = null;
        var targetLost = false;
        try
        {
            using (var stream = OpenExclusive(temporary, FileMode.CreateNew, FileAccess.ReadWrite))
            {
                stream.Write(bytes);
                stream.Flush(flushToDisk: true);
            }

            beforeInstall?.Invoke();
            _ = SafePath(root, relativePath);
            var current = FileMetadata.At(target);
            if (existing is not null && (current is null || !existing.SameFile(current)))
            {
                throw new VaultFileException(VaultFileError.Changed);
            }

            current?.Validate();
            if (replace is not null && current is not null)
            {
                replaced = current;
                replace(temporary, target);
            }
            else if (overwrite && current is not null && UsesReplaceFile)
            {
                replaced = current;
                ReplaceFile(temporary, target, current, ref targetLost);
            }
            else
            {
                File.Move(temporary, target, overwrite);
            }

            if (existing is null)
            {
                try { RetireRecovered(target); }
                catch (Exception error) when (error is IOException or UnauthorizedAccessException) { }
            }
        }
        finally
        {
            CleanupTemporary(temporary, target, replaced, targetLost);
        }
    }

    private static void InstallThought(string temporary, string target, FileStream original, FileMetadata initial,
        byte[] before, byte[] after)
    {
        var staged = FileMetadata.At(temporary) ?? throw new VaultFileException(VaultFileError.Changed);
        staged.Validate();
        var displaced = RecoveryCopyPath(target);
        var removedDisplaced = false;
        try
        {
            ReplaceKeepingPrevious(temporary, target, displaced);
            if (TargetIntact(displaced, initial) && MatchesContents(original, before))
            {
                removedDisplaced = DeleteRecoveryCopy(displaced, initial);
                return;
            }

            // A second replacement keeps another external edit even if it races restoration.
            // If the staged file has already been superseded, leave the live version where it is.
            var external = FileMetadata.At(displaced) ?? throw new IOException("The displaced note could not be located.");
            external.Validate();
            using var installed = OpenRenameSource(target);
            if (!FileMetadata.Of(installed).SameFile(staged) || !MatchesContents(installed, after))
                throw new IOException("The note changed while saving the thought.");

            var displacedDuringRestore = RecoveryCopyPath(target);
            var removedDuringRestore = false;
            try
            {
                ReplaceKeepingPrevious(displaced, target, displacedDuringRestore);
                if (!TargetIntact(displacedDuringRestore, staged) || !MatchesContents(installed, after))
                    throw new IOException("The note changed again while restoring the external edit.");
                removedDuringRestore = DeleteRecoveryCopy(displacedDuringRestore, staged);
            }
            finally { if (!removedDuringRestore) ReportRecoveryCopy(displacedDuringRestore, target); }

            // Reapply the thought to the restored version from a fresh snapshot.
            throw new VaultFileException(VaultFileError.Changed);
        }
        finally { if (!removedDisplaced) ReportRecoveryCopy(displaced, target); }
    }

    private static string RecoveryCopyPath(string target) =>
        Path.Combine(Path.GetDirectoryName(target)!, TempNames.RecoveredPrefix + Guid.NewGuid().ToString("N"));

    private static void ReplaceKeepingPrevious(string source, string target, string backup)
    {
        BeforeThoughtReplaceHook.Value?.Invoke(target);
        try { File.Replace(source, target, backup); }
        catch (IOException)
        {
            // On a partial native replace, put the displaced file back only into a vacant path.
            if (File.Exists(backup) && !File.Exists(target))
            {
                try
                {
                    var previous = FileMetadata.At(backup);
                    previous?.Validate();
                    if (previous is not null) File.Move(backup, target, false);
                }
                catch (Exception error) when (error is IOException or UnauthorizedAccessException)
                {
                    Report($"Could not restore the note from {backup}: {error}");
                }
            }
            throw;
        }
    }

    private static bool MatchesContents(FileStream stream, byte[] expected)
    {
        if (stream.Length != expected.Length) return false;
        stream.Position = 0;
        Span<byte> buffer = stackalloc byte[8192];
        for (var offset = 0; offset < expected.Length;)
        {
            var count = Math.Min(buffer.Length, expected.Length - offset);
            stream.ReadExactly(buffer[..count]);
            if (!buffer[..count].SequenceEqual(expected.AsSpan(offset, count))) return false;
            offset += count;
        }
        return true;
    }

    private static bool DeleteRecoveryCopy(string path, FileMetadata expected)
    {
        try
        {
            if (!TargetIntact(path, expected)) return false;
            if (OperatingSystem.IsWindows())
            {
                using var copy = OpenRenameSource(path);
                if (!FileMetadata.Of(copy).SameFile(expected)) return false;
                DeleteByHandle(copy.SafeFileHandle);
            }
            else { File.Delete(path); }
            return true;
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException)
        {
            Report($"Could not remove the verified note backup at {path}: {error}");
            return false;
        }
    }

    private static void ReportRecoveryCopy(string path, string target)
    {
        if (File.Exists(path)) Report($"Kept a displaced version of {Path.GetFileName(target)} at {path}");
    }

    // A failed replace can remove the target, leaving the temporary as the only copy. Keep it under a
    // ".recovered-" name that the stale-temporary sweep ignores; otherwise delete it. `replaced` is the
    // target's identity before an attempted replace; the temporary is deleted only while that file is intact.
    internal static void CleanupTemporary(string temporary, string target, FileMetadata? replaced, bool targetLost)
    {
        if (!File.Exists(temporary)) { return; }
        if (!targetLost && (replaced is null || TargetIntact(target, replaced))) { File.Delete(temporary); return; }
        var name = Path.GetFileName(temporary);
        var kept = Path.Combine(Path.GetDirectoryName(temporary)!, RecoveredName(name, targetLost ? Path.GetFileName(target) : null));
        try { Move(temporary, kept, false); }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException)
        {
            // The lock that failed the replace (sync client, antivirus) often blocks this rename too, and a
            // ".pending-" name is later deleted. Copying only needs read sharing.
            Report($"Could not rename kept temporary: {error}");
            try { File.Copy(temporary, kept, false); }
            catch (Exception copy) when (copy is IOException or UnauthorizedAccessException)
            {
                kept = temporary;
                Report($"Could not copy kept temporary: {copy}");
            }
        }
        Report($"Kept the only remaining copy of {Path.GetFileName(target)} at {kept}");
    }

    // File.Exists reports a delete-pending name as present; only the expected file, still openable, is intact.
    private static bool TargetIntact(string target, FileMetadata expected)
    {
        try { return FileMetadata.At(target) is { } current && expected.SameFile(current); }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException) { return false; }
    }

    // Only a lost target gets the restorable name (target filename hex-encoded); names over 100 UTF-8 bytes stay plain.
    internal static string RecoveredName(string pendingName, string? restorableTarget)
    {
        var bytes = restorableTarget is null ? [] : Utf8.GetBytes(restorableTarget);
        return TempNames.RecoveredPrefix + pendingName[TempNames.PendingPrefix.Length..] + (bytes.Length is > 0 and <= TempNames.MaxRestorableNameBytes ? "-" + Convert.ToHexStringLower(bytes) : "");
    }

    // File.Replace can fail after removing the target (ERROR_UNABLE_TO_MOVE_REPLACEMENT 1176/1177); move the temporary into place then.
    // targetLost is set before the fallback so a racing target creation can't make cleanup delete the lone copy.
    // `expected` is the target's identity before the replace; a delete-pending or different file there counts as lost.
    internal static void ReplaceFile(string temporary, string target, FileMetadata expected, ref bool targetLost)
    {
        try { (ReplaceHook.Value ?? ((t, d) => File.Replace(t, d, null)))(temporary, target); }
        catch (IOException original) when ((original.HResult & 0xFFFF) is 1176 or 1177 && !TargetIntact(target, expected) && File.Exists(temporary))
        {
            targetLost = true;
            const int attempts = FileRetry.MoveFallbackAttempts;
            for (var attempt = 1; ; attempt++)
            {
                try { Move(temporary, target, false); return; }
                catch (Exception error) when (error is IOException or UnauthorizedAccessException && attempt < attempts && !File.Exists(target))
                {
                    Report($"Move fallback attempt {attempt} failed: {error}");
                    Thread.Sleep(FileRetry.MoveFallbackDelayMs);
                }
                catch (Exception error) when (error is IOException or UnauthorizedAccessException)
                {
                    Report($"Move fallback failed: {error}");
                    System.Runtime.ExceptionServices.ExceptionDispatchInfo.Capture(original).Throw();
                }
            }
        }
    }

    public static bool CreateAsset(byte[] data, string root, string relativePath)
    {
        var components = Vault.PathComponents(relativePath);
        var parent = string.Join('/', components.SkipLast(1));
        _ = SafePath(root, parent.Length == 0 ? ".asset-check" : parent + "/.asset-check", true);
        var path = Vault.UrlUnder(root, relativePath);
        lock (Gate(path))
        {
            if (FileMetadata.At(path) is not null)
            {
                return false;
            }

            try
            {
                AtomicWrite(data, root, relativePath, false);
                return true;
            }
            catch (IOException) when (FileMetadata.At(path) is not null)
            {
                return false;
            }
        }
    }

    public static void EnsureAsset(byte[] bytes, string root, string relativePath)
    {
        var path = SafePath(root, relativePath, true);
        lock (Gate(path))
        {
            var snapshot = ReadManagedSnapshot(root, relativePath);
            if (snapshot?.Contents?.AsSpan().SequenceEqual(bytes) == true)
            {
                return;
            }

            AtomicWrite(bytes, root, relativePath);
        }
    }
}
