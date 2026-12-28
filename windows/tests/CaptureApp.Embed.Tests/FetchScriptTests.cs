using System.Diagnostics;
using CaptureApp.ModelInstall;
using Xunit;

namespace CaptureApp.Embed.Tests;

public sealed class FetchScriptTests
{
    private const string Hash = "f16d05ec6b29248d2c61adb1e9263f78e4f7bace1b955014a2d17872cfe4064d";

    [Fact]
    public async Task InvalidManifestsFailBeforeCreatingDestination()
    {
        string[] scenarios =
        [
            "empty", "metadata", "commented-metadata", "revision", "partial",
            "malformed", "duplicate", "comment", "extra-tokens"
        ];
        await Assert.AllAsync(scenarios, async scenario =>
        {
            using var fixture = new FetchFixture();
            var rows = fixture.Rows();
            var source = scenario switch
            {
                "empty" => "",
                "metadata" => rows,
                "commented-metadata" => "// " + fixture.Header + rows,
                "revision" => fixture.Header + rows,
                "partial" => fixture.Header + fixture.Rows(9),
                "malformed" => fixture.Header + rows.Replace(Hash, "invalid", StringComparison.Ordinal),
                "duplicate" => fixture.Header + rows.Replace("model9.bin", "model0.bin", StringComparison.Ordinal),
                "comment" => fixture.Header + string.Join("\n", rows.Split('\n').Select(row => "// " + row)),
                "extra-tokens" => fixture.Header + rows.Replace("),", "), unexpected // comment", StringComparison.Ordinal),
                _ => throw new InvalidOperationException()
            };
            File.WriteAllText(fixture.Manifest, source);
            if (scenario == "revision")
                File.WriteAllText(fixture.Config, "// const string Revision = \"test\";");
            var (exitCode, output) = await fixture.Run();
            Assert.True(exitCode != 0, output);
            Assert.DoesNotContain("All semantic model files are present and verified", output);
            Assert.False(Directory.Exists(fixture.Destination));
        });
    }

    [Fact]
    public async Task MissingOrCorruptArtifactsFailWhenDownloadFails()
    {
        await Assert.AllAsync(new[] { false, true }, async corrupt =>
        {
            using var fixture = new FetchFixture();
            fixture.UseCurrentManifest();
            var firstPath = ModelManifest.Current.ModelFiles[0].Path;
            var target = Path.Combine(fixture.Destination, firstPath.Replace('/', Path.DirectorySeparatorChar));
            if (corrupt)
            {
                Directory.CreateDirectory(Path.GetDirectoryName(target)!);
                File.WriteAllText(target, "incorrect");
            }
            var (exitCode, output) = await fixture.Run();
            Assert.True(exitCode != 0, output);
            Assert.Contains($"Downloading {firstPath}", output);
            Assert.Contains("Unexpected download", output);
            Assert.DoesNotContain("All semantic model files are present and verified", output);
        });
    }

    [Fact]
    public async Task ValidManifestsVerifyAllExistingFiles()
    {
        await Assert.AllAsync(new[] { false, true }, async trailingComments =>
        {
            using var fixture = new FetchFixture();
            var rows = fixture.Rows();
            if (trailingComments) rows = string.Join("\n", rows.Split('\n').Select(row => row + " // model"));
            File.WriteAllText(fixture.Manifest, fixture.Header + rows);
            Directory.CreateDirectory(fixture.Destination);
            for (var i = 0; i < 10; i++)
                File.WriteAllText(Path.Combine(fixture.Destination, $"model{i}.bin"), "fixture");
            var (exitCode, output) = await fixture.Run();
            Assert.True(exitCode == 0, output);
            Assert.Contains("All semantic model files are present and verified", output);
        });
    }

    private sealed class FetchFixture : IDisposable
    {
        private readonly string root = Path.Combine(Path.GetTempPath(), "fetch-script-" + Guid.NewGuid());
        private readonly string script;
        public string Manifest { get; }
        public string Config { get; }
        public string Destination => Path.Combine(root, "models");
        public string Header => "const string Repo = \"test/test\";\n";

        public FetchFixture()
        {
            var windows = Path.Combine(root, "windows");
            var scripts = Path.Combine(windows, "scripts");
            var model = Path.Combine(windows, "src", "CaptureApp.ModelInstall");
            var embed = Path.Combine(windows, "src", "CaptureApp.Embed");
            Directory.CreateDirectory(scripts);
            Directory.CreateDirectory(model);
            Directory.CreateDirectory(embed);
            var name = OperatingSystem.IsWindows() ? "fetch-semantic-models.ps1" : "fetch-semantic-models.sh";
            script = Path.Combine(scripts, name);
            File.Copy(Path.Combine(Repo.Root(), "windows", "scripts", name), script);
            Manifest = Path.Combine(model, "ModelManifest.cs");
            Config = Path.Combine(embed, "GemmaModelConfig.cs");
            File.WriteAllText(Config, "const string Revision = \"test\";");
        }

        public string Rows(int count = 10) =>
            string.Join("\n", Enumerable.Range(0, count).Select(i => $"Artifact(\"model{i}.bin\", \"{Hash}\", 7),"));

        public void UseCurrentManifest()
        {
            var windows = Path.Combine(Repo.Root(), "windows", "src");
            File.Copy(Path.Combine(windows, "CaptureApp.ModelInstall", "ModelManifest.cs"), Manifest);
            File.Copy(Path.Combine(windows, "CaptureApp.Embed", "GemmaModelConfig.cs"), Config, overwrite: true);
        }

        public async Task<(int ExitCode, string Output)> Run()
        {
            var bin = Path.Combine(root, "bin");
            Directory.CreateDirectory(bin);
            var info = new ProcessStartInfo(OperatingSystem.IsWindows() ? "pwsh" : "/bin/bash")
            {
                RedirectStandardOutput = true,
                RedirectStandardError = true,
                UseShellExecute = false
            };
            if (OperatingSystem.IsWindows())
            {
                info.ArgumentList.Add("-NoProfile");
                info.ArgumentList.Add("-NonInteractive");
                info.ArgumentList.Add("-File");
                var wrapper = Path.Combine(root, "run.ps1");
                File.WriteAllText(wrapper, "function Invoke-WebRequest { throw 'Unexpected download' }\n& $args[0] $args[1]\n");
                info.ArgumentList.Add(wrapper);
            }
            else
            {
                var curl = Path.Combine(bin, "curl");
                File.WriteAllText(curl, "#!/bin/sh\necho 'Unexpected download' >&2\nexit 99\n");
                File.SetUnixFileMode(curl, UnixFileMode.UserRead | UnixFileMode.UserWrite | UnixFileMode.UserExecute);
                info.Environment["PATH"] = bin + Path.PathSeparator + Environment.GetEnvironmentVariable("PATH");
            }
            info.ArgumentList.Add(script);
            info.ArgumentList.Add(Destination);
            using var process = Process.Start(info)!;
            var stdout = process.StandardOutput.ReadToEndAsync();
            var stderr = process.StandardError.ReadToEndAsync();
            await process.WaitForExitAsync();
            return (process.ExitCode, await stdout + await stderr);
        }

        public void Dispose() => Directory.Delete(root, true);
    }
}
