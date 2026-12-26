param([string] $Destination)

$ErrorActionPreference = 'Stop'

$scriptDirectory = Split-Path -Parent $MyInvocation.MyCommand.Path
$windowsDirectory = Split-Path -Parent $scriptDirectory
$manifestPath = Join-Path $windowsDirectory 'src/CaptureApp.ModelInstall/ModelManifest.cs'
$configPath = Join-Path $windowsDirectory 'src/CaptureApp.Embed/GemmaModelConfig.cs'
if (-not $Destination) { $Destination = Join-Path $windowsDirectory '.semantic-models' }

function Get-Sha256([string] $Path) {
    return (Get-FileHash -Algorithm SHA256 -LiteralPath $Path).Hash.ToLowerInvariant()
}

$source = Get-Content -Raw -Path $manifestPath
$repo = [regex]::Match($source, '(?m)^\s*(?:private\s+)?const string Repo = "([^"]+)";').Groups[1].Value
# Revision lives in GemmaModelConfig.cs; ModelManifest.cs references it.
$revision = [regex]::Match((Get-Content -Raw -Path $configPath), '(?m)^\s*(?:(?:public|private|internal)\s+)?const string Revision = "([^"]+)";').Groups[1].Value
if (-not $repo -or -not $revision) { throw "Could not read model repo/revision from $manifestPath and $configPath" }
$baseUrl = "https://huggingface.co/$repo/resolve/$revision"

$rows = @($source -split "\r?\n" | Where-Object { $_ -cmatch '^\s*Artifact\s*\(' })
if ($rows.Count -ne 10) { throw "Expected 10 valid model artifacts" }
$artifacts = foreach ($row in $rows) {
    $match = [regex]::Match($row, '^\s*Artifact\("([^"]+)", "([0-9a-f]{64})", (\d+)\),?\s*(?://[^\r\n]*)?$')
    if (-not $match.Success) { throw "Invalid model artifact entry" }
    $size = [long]$match.Groups[3].Value
    if ($size -le 0) { throw "Model artifact sizes must be positive" }
    [pscustomobject]@{ Path = $match.Groups[1].Value; Sha = $match.Groups[2].Value; Size = $size }
}
if (@($artifacts.Path | Select-Object -Unique).Count -ne $artifacts.Count) {
    throw "Model artifact paths must be unique"
}

New-Item -ItemType Directory -Force -Path $Destination | Out-Null
$Destination = (Resolve-Path -LiteralPath $Destination).Path
foreach ($artifact in $artifacts) {
    $path = $artifact.Path
    $expectedSha = $artifact.Sha
    $expectedBytes = $artifact.Size
    $target = Join-Path $Destination $path

    if (Test-Path -LiteralPath $target -PathType Leaf) {
        if ((Get-Sha256 $target) -eq $expectedSha -and (Get-Item -LiteralPath $target).Length -eq $expectedBytes) { continue }
        Remove-Item -LiteralPath $target -Force
    }

    New-Item -ItemType Directory -Force -Path (Split-Path -Parent $target) | Out-Null
    $temporaryPath = "$target.partial"
    Remove-Item -LiteralPath $temporaryPath -Force -ErrorAction SilentlyContinue
    Write-Host "Downloading $path"
    Invoke-WebRequest -Uri "$baseUrl/$path" -OutFile $temporaryPath -MaximumRedirection 10
    $actualSha = Get-Sha256 $temporaryPath
    $actualBytes = (Get-Item -LiteralPath $temporaryPath).Length
    if ($actualSha -ne $expectedSha -or $actualBytes -ne $expectedBytes) {
        Remove-Item -LiteralPath $temporaryPath -Force
        throw "SHA-256 or size mismatch for ${path}: $actualSha ($actualBytes bytes)"
    }
    Move-Item -LiteralPath $temporaryPath -Destination $target -Force
}

Write-Host "All semantic model files are present and verified in $Destination"
