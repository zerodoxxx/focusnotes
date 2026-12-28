using System.Text.Json.Nodes;
using CaptureApp.Core;
using Xunit;

namespace CaptureApp.Core.Tests;

public sealed class SectionedJsonFileTests : IDisposable
{
    private readonly string directory = Path.Combine(Path.GetTempPath(), "captureapp-sectioned-" + Guid.NewGuid().ToString("N"));

    private string SettingsPath => Path.Combine(directory, "settings.json");

    public SectionedJsonFileTests() => Directory.CreateDirectory(directory);

    public void Dispose() => Directory.Delete(directory, true);

    [Fact]
    public void WritingUpdatingAndRemovingSectionsPreserveUnrelatedData()
    {
        const string original = "{\"theme\":\"dark\",\"shortcuts\":{\"CaptureArea\":\"Ctrl+Alt+Shift+G\"}}";
        File.WriteAllText(SettingsPath, original);
        using (new FileStream(SettingsPath, FileMode.Open, FileAccess.ReadWrite, FileShare.None))
        {
            Assert.ThrowsAny<IOException>(() => SectionedJsonFile.WriteSection(SettingsPath, "setup", new JsonObject { ["version"] = 1 }));
        }
        Assert.Equal(original, File.ReadAllText(SettingsPath));
        Assert.Equal("dark", (string?)SectionedJsonFile.ReadSection(SettingsPath, "theme"));
        Assert.Null(SectionedJsonFile.ReadSection(SettingsPath, "setup"));

        SectionedJsonFile.WriteSection(SettingsPath, "setup", new JsonObject { ["version"] = 1 });

        Assert.Equal("dark", (string?)SectionedJsonFile.ReadSection(SettingsPath, "theme"));
        Assert.Equal("Ctrl+Alt+Shift+G", (string?)SectionedJsonFile.ReadSection(SettingsPath, "shortcuts")!["CaptureArea"]);
        Assert.Equal(1, (int?)SectionedJsonFile.ReadSection(SettingsPath, "setup")!["version"]);
        Assert.Empty(Directory.GetFiles(directory, "*.tmp"));

        var before = File.ReadAllText(SettingsPath);
        Assert.Throws<InvalidOperationException>(() =>
            SectionedJsonFile.Update(SettingsPath, "setup", _ => throw new InvalidOperationException()));
        Assert.Equal(before, File.ReadAllText(SettingsPath));

        SectionedJsonFile.Update(SettingsPath, "setup", _ => null);
        Assert.Null(SectionedJsonFile.ReadSection(SettingsPath, "setup"));
        Assert.True(SectionedJsonFile.Exists(SettingsPath));
        Assert.Equal("dark", (string?)SectionedJsonFile.ReadSection(SettingsPath, "theme"));
        Assert.Equal("Ctrl+Alt+Shift+G", (string?)SectionedJsonFile.ReadSection(SettingsPath, "shortcuts")!["CaptureArea"]);

        SectionedJsonFile.Update(SettingsPath, "theme", _ => null);
        SectionedJsonFile.Update(SettingsPath, "shortcuts", _ => null);
        Assert.True(SectionedJsonFile.Exists(SettingsPath));
        Assert.Empty(Assert.IsType<JsonObject>(JsonNode.Parse(File.ReadAllText(SettingsPath))));
    }

    [Fact]
    public async Task WritersOfDifferentSectionsNeverLoseEachOthersData()
    {
        const int count = 60;
        var first = Task.Run(() =>
        {
            for (var i = 0; i < count; i++) { SectionedJsonFile.WriteSection(SettingsPath, "a", new JsonObject { ["n"] = i }); }
        }, TestContext.Current.CancellationToken);
        var second = Task.Run(() =>
        {
            for (var i = 0; i < count; i++)
            {
                SectionedJsonFile.Update(SettingsPath, "b", existing =>
                {
                    var section = existing as JsonObject ?? [];
                    section["n"] = i;
                    return section;
                });
            }
        }, TestContext.Current.CancellationToken);
        await Task.WhenAll(first, second);

        Assert.Equal(count - 1, (int?)SectionedJsonFile.ReadSection(SettingsPath, "a")!["n"]);
        Assert.Equal(count - 1, (int?)SectionedJsonFile.ReadSection(SettingsPath, "b")!["n"]);
        Assert.Empty(Directory.GetFiles(directory, "*.tmp"));
    }

    [Fact]
    public void CorruptFilesAreQuarantinedAndStartEmpty()
    {
        File.WriteAllText(SettingsPath, "{ not json");

        Assert.Null(SectionedJsonFile.ReadSection(SettingsPath, "setup"));
        Assert.False(File.Exists(SettingsPath));
        Assert.Equal("{ not json", File.ReadAllText(Assert.Single(Directory.GetFiles(Path.Combine(directory, "corrupt")))));

        SectionedJsonFile.WriteSection(SettingsPath, "setup", new JsonObject { ["version"] = 2 });
        Assert.Equal(2, (int?)SectionedJsonFile.ReadSection(SettingsPath, "setup")!["version"]);

        File.WriteAllText(SettingsPath, "[1,2]");
        SectionedJsonFile.Update(SettingsPath, "x", _ => JsonValue.Create(true));
        Assert.True((bool?)SectionedJsonFile.ReadSection(SettingsPath, "x"));
        Assert.Equal(2, Directory.GetFiles(Path.Combine(directory, "corrupt")).Length);
    }

    [Fact]
    public async Task WriteSectionWaitsForAScannerHoldingSettings()
    {
        Assert.SkipUnless(OperatingSystem.IsWindows(), "Requires Windows sharing semantics.");
        SectionedJsonFile.WriteSection(SettingsPath, "theme", JsonValue.Create("dark"));
        var scanner = new FileStream(SettingsPath, FileMode.Open, FileAccess.Read, FileShare.Read);
        var release = Task.Run(async () =>
        {
            await Task.Delay(300, TestContext.Current.CancellationToken);
            await scanner.DisposeAsync();
        }, TestContext.Current.CancellationToken);
        try { SectionedJsonFile.WriteSection(SettingsPath, "setup", new JsonObject { ["version"] = 1 }); }
        finally { await release; }

        Assert.Equal("dark", (string?)SectionedJsonFile.ReadSection(SettingsPath, "theme"));
        Assert.Equal(1, (int?)SectionedJsonFile.ReadSection(SettingsPath, "setup")!["version"]);
    }
}
