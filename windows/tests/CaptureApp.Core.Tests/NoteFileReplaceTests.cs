using CaptureApp.Core;
using Xunit;

namespace CaptureApp.Core.Tests;

public sealed class NoteFileReplaceTests
{
    private static string Recovered(string dir, string name = "note.md", char id = 'a') =>
        Path.Combine(dir, NoteFile.RecoveredName(TempNames.PendingPrefix + new string(id, 32), name));

    private static string Plain(string dir, char id = 'a') =>
        Path.Combine(dir, NoteFile.RecoveredName(TempNames.PendingPrefix + new string(id, 32), null));

    // Puts a different file at path; writing it before the old one goes away keeps the inode from being reused.
    private static void Swap(string path, string contents)
    {
        File.WriteAllText(path + ".swap", contents);
        File.Move(path + ".swap", path, true);
    }

    private static IOException Lost() => new("1176") { HResult = unchecked((int)0x80070498) };

    private static (string Dir, string Target, string Temporary) ReplaceSetup(CheckVault e)
    {
        var dir = Directory.CreateDirectory(Path.Combine(e.Base, "replace")).FullName;
        var target = Path.Combine(dir, "note.md");
        var temporary = Path.Combine(dir, TempNames.PendingPrefix + new string('a', 32));
        File.WriteAllText(target, "old");
        File.WriteAllText(temporary, "new");
        return (dir, target, temporary);
    }

    private static void Replace(string temporary, string target, Action<string, string>? replace = null, Action<string, string>? move = null)
    {
        var lost = false;
        try
        {
            NoteFile.ReplaceHook.Value = replace;
            NoteFile.MoveHook.Value = move;
            NoteFile.ReplaceFile(temporary, target, FileMetadata.At(target)!, ref lost);
        }
        finally
        {
            NoteFile.ReplaceHook.Value = null;
            NoteFile.MoveHook.Value = null;
        }
    }

    [Fact]
    public void OnlyALostTargetErrorWithAMissingTargetPermitsFallback()
    {
        (bool Missing, bool LostError)[] cases = [(true, true), (true, false), (false, true)];
        Assert.All(cases, row =>
        {
            using var e = new CheckVault();
            var (_, target, temporary) = ReplaceSetup(e);
            var failure = row.LostError ? Lost() : new IOException("other");
            void Fail(string source, string destination)
            {
                if (row.Missing) File.Delete(destination);
                throw failure;
            }

            if (row.Missing && row.LostError)
            {
                Replace(temporary, target, Fail);
                Assert.Equal("new", File.ReadAllText(target));
                Assert.False(File.Exists(temporary));
                return;
            }

            var moves = 0;
            Assert.Same(failure, Assert.Throws<IOException>(() => Replace(temporary, target, Fail, (_, _) => moves++)));
            Assert.Equal(0, moves);
            Assert.Equal("new", File.ReadAllText(temporary));
            if (row.Missing) Assert.False(File.Exists(target));
            else Assert.Equal("old", File.ReadAllText(target));
        });
    }

    [Fact]
    public void FallbackRetriesFailedMovesAndSurfacesTheOriginalReplaceException()
    {
        Assert.All(new[] { false, true }, unauthorized =>
        {
            using var e = new CheckVault();
            var (_, target, temporary) = ReplaceSetup(e);
            var original = Lost();
            var moves = 0;
            var thrown = Assert.Throws<IOException>(() => Replace(temporary, target,
                (_, d) => { File.Delete(d); throw original; }, (_, _) =>
                {
                    moves++;
                    if (unauthorized) { throw new UnauthorizedAccessException(); }
                    throw new IOException("locked");
                }));
            Assert.Same(original, thrown);
            Assert.Equal(3, moves);
            Assert.False(File.Exists(target));
            Assert.Equal("new", File.ReadAllText(temporary));
        });
    }

    [Fact]
    public void CleanupTemporaryKeepsOnlyTheLastCopy()
    {
        var cases = new (bool Replaced, bool TargetPresent, bool TargetLost, bool Kept)[]
        {
            (true, false, false, true),
            (true, true, false, false),
            (false, false, false, false),
            (true, true, true, true)
        };
        Assert.All(cases, item =>
        {
            using var e = new CheckVault();
            var (dir, target, temporary) = ReplaceSetup(e);
            var before = FileMetadata.At(target)!;
            if (!item.TargetPresent) { File.Delete(target); }
            NoteFile.CleanupTemporary(temporary, target, item.Replaced ? before : null, item.TargetLost);
            var recovered = item.TargetLost ? Recovered(dir) : Plain(dir);
            Assert.False(File.Exists(temporary));
            Assert.Equal(item.Kept, File.Exists(recovered));
            if (item.Kept) { Assert.Equal("new", File.ReadAllText(recovered)); }
        });
    }

    [Fact]
    public void ConcurrentTargetReplacementPreservesBothCopies()
    {
        Assert.All(new[] { "replace", "fallback", "cleanup" }, stage =>
        {
            using var e = new CheckVault();
            var (dir, target, temporary) = ReplaceSetup(e);
            var before = FileMetadata.At(target)!;
            var lost = false;
            if (stage == "cleanup")
            {
                Swap(target, "other");
            }
            else
            {
                try
                {
                    NoteFile.ReplaceHook.Value = (_, destination) =>
                    {
                        if (stage == "replace") Swap(destination, "other");
                        else File.Delete(destination);
                        throw Lost();
                    };
                    if (stage == "fallback")
                        NoteFile.MoveHook.Value = (_, destination) => { File.WriteAllText(destination, "other"); throw new IOException("exists"); };

                    Assert.Throws<IOException>(() => NoteFile.ReplaceFile(temporary, target, before, ref lost));
                    Assert.True(lost);
                }
                finally
                {
                    NoteFile.ReplaceHook.Value = null;
                    NoteFile.MoveHook.Value = null;
                }
            }
            NoteFile.CleanupTemporary(temporary, target, before, lost);
            Assert.Equal("new", File.ReadAllText(lost ? Recovered(dir) : Plain(dir)));
            Assert.Equal("other", File.ReadAllText(target));
        });
    }

    [Fact]
    public void CleanupCopiesTheTemporaryWhenRenamingItFails()
    {
        using var e = new CheckVault();
        var (dir, target, temporary) = ReplaceSetup(e);
        var before = FileMetadata.At(target)!;
        File.Delete(target);
        try
        {
            NoteFile.MoveHook.Value = (_, _) => throw new IOException("locked");
            NoteFile.CleanupTemporary(temporary, target, before, true);
        }
        finally { NoteFile.MoveHook.Value = null; }
        Assert.Equal("new", File.ReadAllText(Recovered(dir)));
        NoteFile.SweepStaleTemporaries(e.Base, TimeSpan.Zero);
        Assert.Equal("new", File.ReadAllText(target));
    }

    private sealed class Hooks : IDisposable
    {
        public Hooks()
        {
            NoteFile.ReplaceHook.Value = (_, d) => { File.Delete(d); throw Lost(); };
            NoteFile.MoveHook.Value = (source, destination) =>
            {
                if (Path.GetFileName(destination).StartsWith(TempNames.RecoveredPrefix, StringComparison.Ordinal)) { File.Move(source, destination, false); return; }
                throw new IOException("locked");
            };
        }

        public void Dispose() { NoteFile.ReplaceHook.Value = null; NoteFile.MoveHook.Value = null; }
    }

    // Replace fails after removing the target and the fallback move fails: only the ".recovered-" copy remains.
    private static string LoseTarget(CheckVault e, string relative = "note.md")
    {
        e.Vault.Prepare();
        var path = e.Write(relative, "old");
        using (new Hooks())
        {
            Assert.Throws<IOException>(() => NoteFile.AtomicWrite("new"u8.ToArray(), e.Vault.Root, relative));
        }
        Assert.False(File.Exists(path));
        Assert.Equal("new", File.ReadAllText(Assert.Single(Directory.EnumerateFiles(Path.GetDirectoryName(path)!, TempNames.RecoveredPrefix + "*"))));
        return path;
    }

    [Fact]
    public void AtomicWriteNeverConsumesTheRecoveredCopyOfARegistry()
    {
        using var e = new CheckVault(registry: true);
        var registry = e.Vault.ExternalNoteRegistry!;
        registry.Register("Desktop/A.md");
        using (new Hooks())
        {
            Assert.Throws<IOException>(() => NoteFile.AtomicWrite("{\"version\":1,\"paths\":[\"Desktop/A.md\"]}"u8.ToArray(), Path.GetDirectoryName(e.Registry)!, "external-notes.json"));
        }
        var kept = Assert.Single(Directory.EnumerateFiles(Path.GetDirectoryName(e.Registry)!, TempNames.RecoveredPrefix + "*"));
        var content = File.ReadAllText(kept);
        Assert.False(File.Exists(e.Registry));
        registry.Register("Desktop/B.md");
        Assert.True(File.Exists(e.Registry));
        Assert.NotEqual(content, File.ReadAllText(e.Registry));
        Assert.Equal(content, File.ReadAllText(Assert.Single(Directory.EnumerateFiles(Path.GetDirectoryName(e.Registry)!, TempNames.RecoveredPrefix + "*"))));
    }

    [Fact]
    public void AppendFailsWhileTheRecoveredNoteCannotBeRestoredAndExtendsItOnRetry()
    {
        using var e = new CheckVault();
        // No Vault.Prepare(): it queues a background sweep with no MoveHook that could restore the copy mid-test.
        e.Write("Note.md", "# Note\n\nbefore\n");
        using (new Hooks())
        {
            Assert.Throws<IOException>(() => NoteFile.AtomicWrite("# Note\n\nkept\n"u8.ToArray(), e.Vault.Root, "Note.md"));
        }
        var path = e.Vault.UrlForRelativePath("Note.md");
        var recovered = Assert.Single(Directory.EnumerateFiles(e.Vault.Root, TempNames.RecoveredPrefix + "*"));
        var capture = CheckVault.Capture("appended");
        NoteFile.MoveHook.Value = (_, _) => throw new IOException("locked");
        try
        {
            var error = Assert.Throws<VaultFileException>(() => e.Writer.Append(capture, path, "Note"));
            Assert.Contains("Note.md", error.Message, StringComparison.Ordinal);
        }
        finally { NoteFile.MoveHook.Value = null; }
        Assert.False(File.Exists(path));
        Assert.Equal("# Note\n\nkept\n", File.ReadAllText(recovered));
        e.Writer.Append(capture, path, "Note");
        var text = CheckVault.Read(path);
        Assert.StartsWith("# Note\n\nkept\n", text, StringComparison.Ordinal);
        Assert.EndsWith(CaptureFormat.Block(capture, "", CheckVault.Zone), text, StringComparison.Ordinal);
        Assert.Empty(Directory.EnumerateFiles(e.Vault.Root, TempNames.RecoveredPrefix + "*"));
    }

    [Fact]
    public void RestoreCountsATargetRecreatedDuringTheMoveAsRestoredAndTheAppendExtendsIt()
    {
        using var e = new CheckVault();
        // No Vault.Prepare(): it queues a background sweep with no MoveHook that could restore the copy mid-test.
        string Lose(string name)
        {
            e.Write(name, "# Note\n\nbefore\n");
            using (new Hooks())
            {
                Assert.Throws<IOException>(() => NoteFile.AtomicWrite("# Note\n\nkept\n"u8.ToArray(), e.Vault.Root, name));
            }
            return e.Vault.UrlForRelativePath(name);
        }
        string Kept(string name) => Assert.Single(Directory.EnumerateFiles(e.Vault.Root, TempNames.RecoveredPrefix + "*-" + Hex(name)));

        var restored = Lose("restore.md");
        var appended = Lose("append.md");
        var moves = 0;
        // An editor recreates the target between the missing-target check and the move; the move then fails.
        NoteFile.MoveHook.Value = (_, destination) =>
        {
            moves++;
            File.WriteAllText(destination, "# Note\n\nrecreated\n");
            throw new IOException("exists");
        };
        try
        {
            Assert.True(NoteFile.RestoreRecovered(e.Vault.Root, restored));
            var capture = CheckVault.Capture("appended");
            e.Writer.Append(capture, appended, "Note");
            Assert.Equal(2, moves);
            Assert.Equal("# Note\n\nrecreated\n", File.ReadAllText(restored));
            var text = CheckVault.Read(appended);
            Assert.StartsWith("# Note\n\nrecreated\n", text, StringComparison.Ordinal);
            Assert.EndsWith(CaptureFormat.Block(capture, "", CheckVault.Zone), text, StringComparison.Ordinal);
        }
        finally { NoteFile.MoveHook.Value = null; }
        Assert.Equal("# Note\n\nkept\n", File.ReadAllText(Kept("restore.md")));
        Assert.Equal("# Note\n\nkept\n", File.ReadAllText(Kept("append.md")));
    }

    private static string Hex(string value) => Convert.ToHexStringLower(System.Text.Encoding.UTF8.GetBytes(value));

    [Fact]
    public void SweepRemovesOnlyStalePendingFilesAndIgnoresInvalidRecoveryNames()
    {
        string[] unsafeTargets = ["../evil.md", "..\\evil.md", "/tmp/evil.md", "C:\\evil.md",
            "sub/evil.md", ".hidden.md", TempNames.PendingPrefix + "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
            "..", "a:b.md", "nul\0.md"];
        string[] malformedSuffixes = ["abc", "zz", "", "ff", new string('6', 202)];
        using var e = new CheckVault();
        e.Vault.Prepare();
        var dir = Directory.CreateDirectory(Path.Combine(e.Vault.Root, "sub")).FullName;
        var files = unsafeTargets.Select(Hex).Concat(malformedSuffixes)
            .Select(suffix => Path.Combine(dir, TempNames.RecoveredPrefix + new string('a', 32) + "-" + suffix))
            .ToArray();
        foreach (var file in files) { File.WriteAllText(file, "data"); }
        string Make(string directory, string name, TimeSpan age)
        {
            var path = Path.Combine(directory, name);
            File.WriteAllText(path, "x");
            File.SetLastWriteTimeUtc(path, DateTime.UtcNow - age);
            return path;
        }

        var stale = Make(dir, ".pending-" + Guid.NewGuid().ToString("N"), TimeSpan.FromHours(2));
        var fresh = Make(e.Vault.Root, ".pending-" + Guid.NewGuid().ToString("N"), TimeSpan.FromMinutes(1));
        var other = Make(e.Vault.Root, ".pending-notes.md", TimeSpan.FromHours(2));
        var before = Directory.EnumerateFileSystemEntries(e.Base, "*", SearchOption.AllDirectories)
            .Where(path => path != stale).Order().ToArray();

        NoteFile.SweepStaleTemporaries(e.Vault.Root, TimeSpan.FromHours(1));

        Assert.False(File.Exists(stale));
        Assert.True(File.Exists(fresh));
        Assert.True(File.Exists(other));
        Assert.All(files, file => Assert.Equal("data", File.ReadAllText(file)));
        Assert.Equal(before, Directory.EnumerateFileSystemEntries(e.Base, "*", SearchOption.AllDirectories).Order().ToArray());
    }

    [Fact]
    public void RestoreRetriesTheNewestCopyAndKeepsOlderOnesUnderPlainNames()
    {
        using var e = new CheckVault();
        // Not the vault root, so the vault's background startup sweep cannot race this test.
        var root = Directory.CreateDirectory(Path.Combine(e.Base, "isolated")).FullName;
        var older = Recovered(root, "note.md", 'a');
        var newer = Recovered(root, "note.md", 'b');
        File.WriteAllText(older, "older");
        File.WriteAllText(newer, "newer");
        File.SetLastWriteTimeUtc(older, DateTime.UtcNow.AddMinutes(-5));
        NoteFile.MoveHook.Value = (_, _) => throw new IOException("locked");
        try { NoteFile.RestoreRecovered(root, Path.Combine(root, "note.md")); }
        finally { NoteFile.MoveHook.Value = null; }
        Assert.False(File.Exists(Path.Combine(root, "note.md")));
        Assert.Equal("older", File.ReadAllText(older));
        Assert.Equal("newer", File.ReadAllText(newer));

        NoteFile.SweepStaleTemporaries(root, TimeSpan.FromHours(1));
        Assert.Equal("newer", File.ReadAllText(Path.Combine(root, "note.md")));
        Assert.False(File.Exists(newer));
        Assert.False(File.Exists(older));
        Assert.Equal("older", File.ReadAllText(Plain(root, 'a')));
    }

    [Fact]
    public void RestoreSkipsRecoveredSymbolicLinks()
    {
        using var e = new CheckVault();
        e.Vault.Prepare();
        var real = Path.Combine(e.Base, "real.txt");
        File.WriteAllText(real, "linked");
        var link = Recovered(e.Vault.Root);
        try { File.CreateSymbolicLink(link, real); }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException or PlatformNotSupportedException) { return; }
        NoteFile.RestoreRecovered(e.Vault.Root, Path.Combine(e.Vault.Root, "note.md"));
        Assert.False(File.Exists(Path.Combine(e.Vault.Root, "note.md")));
        Assert.NotNull(new FileInfo(link).LinkTarget);
        Assert.Equal("linked", File.ReadAllText(real));
    }

    [Fact]
    public void SweepRestoresMissingTargetsButRespectsExistingAndRetiredCopies()
    {
        using var e = new CheckVault();
        var missing = LoseTarget(e);
        var other = e.Write("keep.md", "user");
        var stale = Recovered(e.Vault.Root, "keep.md");
        File.WriteAllText(stale, "stale");
        File.SetLastWriteTimeUtc(stale, DateTime.UtcNow.AddDays(-2));

        var retired = Recovered(e.Vault.Root, "retired.md", 'b');
        File.WriteAllText(retired, "new");
        NoteFile.Create("fresh"u8.ToArray(), e.Vault.Root, "retired.md");
        var fresh = e.Vault.UrlForRelativePath("retired.md");
        Assert.Equal("fresh", File.ReadAllText(fresh));
        File.Delete(fresh);

        NoteFile.SweepStaleTemporaries(e.Vault.Root, TimeSpan.FromHours(1));
        Assert.Equal("new", File.ReadAllText(missing));
        Assert.Equal("user", File.ReadAllText(other));
        Assert.Equal("stale", File.ReadAllText(stale));
        Assert.False(File.Exists(fresh));
        Assert.Equal("new", File.ReadAllText(Plain(e.Vault.Root, 'b')));
    }

    [Fact]
    public void SessionRenameHoldingTheIntentIsRecoveredFromTheKeptCopy()
    {
        using var e = new CheckVault();
        e.Vault.Prepare();
        e.Write(Candidate.NotePath, "# Standup\nbody\n");
        SessionRenamePlan? intent = null;
        using (new Hooks())
        {
            Assert.IsType<SessionRenamePendingException>(Record.Exception(() =>
                e.Service.RenameSession(Candidate, "Daily sync", plan => intent = plan)));
        }
        Assert.NotNull(intent);
        var target = e.Vault.UrlForRelativePath(intent!.Target.NotePath);
        Assert.False(File.Exists(target));
        Assert.Equal(intent.Target, e.Sessions.CompleteRename(intent));
        Assert.Equal("# Daily sync\nbody\n", CheckVault.Read(target));
    }

    private static SessionCandidate Candidate { get; } = new("Standup", "Sessions/archive/Standup.md", CheckVault.Now);
}
