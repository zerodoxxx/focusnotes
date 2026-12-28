using CaptureApp.AppCore.Shell;
using Xunit;

namespace CaptureApp.AppCore.Tests.Shell;

public sealed class NotesFolderChoiceTests
{
    [Fact]
    public void ProbeAcceptsOnlyAbsoluteDirectoriesAndLeavesExistingNotesUntouched()
    {
        using var directory = new TempDirectory();
        var note = Path.Combine(directory.Path, "My note.md");
        File.WriteAllText(note, "# Existing note\nKeep this text.");

        Assert.All(new[] { "", " ", "relative-notes", "../notes" },
            path => Assert.Throws<ArgumentException>(() => NotesFolderChoice.Probe(path)));
        Assert.ThrowsAny<IOException>(() => NotesFolderChoice.Probe(note));
        Assert.Equal("# Existing note\nKeep this text.", File.ReadAllText(note));

        var folder = NotesFolderChoice.Probe(" " + directory.Path + Path.DirectorySeparatorChar + " ");

        Assert.Equal(Path.GetFullPath(directory.Path), folder);
        Assert.Equal("# Existing note\nKeep this text.", File.ReadAllText(note));
        Assert.Equal([note], Directory.GetFiles(directory.Path));
        Assert.True(NotesFolderChoice.SameFolder(folder, folder + Path.DirectorySeparatorChar));
    }
}
