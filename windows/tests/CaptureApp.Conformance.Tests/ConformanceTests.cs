using System.Text.Json;
using Xunit;

namespace CaptureApp.Conformance.Tests;

public sealed class ConformanceTests
{
    private static readonly IReadOnlyDictionary<string, IAreaExecutor> Executors = new IAreaExecutor[]
    {
        new NoteTitleExecutor(),
        new RouterExecutor(),
        new CaptureFormatExecutor(),
        new NoteWriterExecutor(),
        new VaultNamingExecutor(),
        new SessionStoreExecutor(),
        new NoteParserExecutor(),
        new SearchIndexExecutor(),
        new CaptureDestinationExecutor()
    }.ToDictionary(e => e.Area, StringComparer.Ordinal);

    private static readonly ILookup<string, Scenario> ByArea =
        ScenarioLoader.LoadAll().Select(item => item.Scenario).ToLookup(s => s.Area, StringComparer.Ordinal);

    private static bool Excluded(Scenario scenario) =>
        OperatingSystem.IsWindows() && scenario.SkipOn?.Contains("windows", StringComparer.Ordinal) == true;

    public static IEnumerable<TheoryDataRow<string>> Areas()
    {
        foreach (var area in ByArea)
        {
            if (area.Any(s => !Excluded(s)))
                yield return new(area.Key);

            // Keep platform exclusions visible without skipping the rest of the area.
            foreach (var scenario in area.Where(Excluded))
                yield return new($"{area.Key}/{scenario.Id}") { Skip = scenario.SkipReason ?? throw new InvalidDataException("Platform skips require a reason.") };
        }
    }

    [Theory]
    [MemberData(nameof(Areas))]
    public async Task SwiftExpectedOutputMatchesCore(string area)
    {
        Assert.True(Executors.TryGetValue(area, out var executor), $"Missing executor for {area}");
        var cases = ByArea[area].Where(s => !Excluded(s)).ToDictionary(s => s.Id, StringComparer.Ordinal);
        Assert.NotEmpty(cases);
        await Assert.AllAsync(cases.Keys, async id =>
        {
            var scenario = cases[id];
            var actual = await executor.ExecuteAsync(scenario.Input, TestContext.Current.CancellationToken);
            var expected = scenario.Expected;
            Assert.Equal(expected.Files.OrderBy(x => x.Key, StringComparer.Ordinal), actual.Files.OrderBy(x => x.Key, StringComparer.Ordinal));
            Assert.Equal(expected.Results.Count, actual.Results.Count);
            for (var i = 0; i < actual.Results.Count; i++)
            {
                Assert.True(JsonElement.DeepEquals(expected.Results[i], actual.Results[i]),
                    $"{area}/{id} op {i}: expected {expected.Results[i].GetRawText()}, actual {actual.Results[i].GetRawText()}");
            }
        });
    }
}
