#!/usr/bin/env pwsh
<#
.SYNOPSIS
    Shared local CI verification runner for Lidarr plugin repos.

.DESCRIPTION
    Orchestrates the merge-critical verification pipeline locally, delegating
    to existing Common tools (PluginPack.psm1, generate-expected-contents.ps1).

    Designed to be called by per-repo verify-local.ps1 scripts that supply
    repo-specific configuration via the $Config hashtable.

.PARAMETER Config
    Hashtable with repo-specific configuration. Required keys:
      RepoName, PluginCsproj, ManifestPath, MainDll, HostAssembliesPath,
      CommonPath, LidarrDockerVersion, ExpectedContentsFile
    Optional keys:
      SolutionFile, BuildFlags, TestProjects, PackageParams,
      WarningBudget, WarningBudgetEnforce, WarningBudgetMetric, RequireHermeticTests, RequireDeterministicTests

.PARAMETER SkipExtract
    Reuse previously extracted host assemblies (fast rerun).

.PARAMETER SkipTests
    Skip deterministic test sweep (build + package + closure only).

.PARAMETER NoRestore
    Skip dotnet restore (fast iteration after first run).

.PARAMETER IncludeSmoke
    Run optional Docker smoke test after main pipeline.

.PARAMETER Configuration
    Build configuration. Default: Release.
#>
param(
    [Parameter(Mandatory)]
    [hashtable]$Config,

    [switch]$SkipExtract,
    [switch]$SkipTests,
    [switch]$NoRestore,
    [switch]$IncludeSmoke,
    [string]$Configuration = 'Release'
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

# ── Helpers ──────────────────────────────────────────────────────────────

$script:StageResults = [ordered]@{}
$script:TotalStopwatch = [System.Diagnostics.Stopwatch]::StartNew()
$script:BuildWarningCount = 0
$script:TestBuildWarningCount = 0
$script:TestRunWarningCount = 0
$script:DotnetNoServerArgs = @('--disable-build-servers')
$script:SerializedMsbuildArgs = @('-m:1', '-p:BuildInParallel=false', '-p:UseSharedCompilation=false')

$env:DOTNET_CLI_DISABLE_BUILD_SERVERS = '1'
$env:MSBUILDDISABLENODEREUSE = '1'

function Write-Stage {
    param([string]$Name, [string]$Status, [string]$Detail = '', [int]$Seconds = 0)
    $icon = switch ($Status) {
        'PASS' { 'PASS' }
        'FAIL' { 'FAIL' }
        'SKIP' { 'SKIP' }
        default { '....' }
    }
    $color = switch ($Status) {
        'PASS' { 'Green' }
        'FAIL' { 'Red' }
        'SKIP' { 'DarkGray' }
        default { 'White' }
    }
    $pad = 40 - $Name.Length
    if ($pad -lt 2) { $pad = 2 }
    $dots = '.' * $pad
    $timeStr = if ($Seconds -gt 0) { "  (${Seconds}s)" } else { '' }
    Write-Host "  $Name $dots $icon$timeStr" -ForegroundColor $color
    if ($Detail) {
        Write-Host "      $Detail" -ForegroundColor DarkGray
    }
}

function Invoke-Stage {
    param(
        [string]$Name,
        [string]$Number,
        [scriptblock]$Action,
        [switch]$Required
    )

    $stageLabel = "[$Number] $Name"
    Write-Host "`n--- $stageLabel ---" -ForegroundColor Cyan
    $sw = [System.Diagnostics.Stopwatch]::StartNew()

    try {
        $detail = & $Action
        $sw.Stop()
        $script:StageResults[$stageLabel] = @{
            Status  = 'PASS'
            Seconds = [int]$sw.Elapsed.TotalSeconds
            Detail  = if ($detail) { "$detail" } else { '' }
        }
        return $true
    }
    catch {
        $sw.Stop()
        Write-Host "  ERROR: $_" -ForegroundColor Red
        $script:StageResults[$stageLabel] = @{
            Status  = 'FAIL'
            Seconds = [int]$sw.Elapsed.TotalSeconds
            Detail  = "$_"
        }
        if ($Required) {
            Write-Host "  Required stage failed. Short-circuiting remaining stages." -ForegroundColor Red
        }
        return $false
    }
}

function Get-WarningCountFromOutput {
    param(
        [object[]]$OutputLines,
        [AllowEmptyCollection()][System.Collections.Generic.HashSet[string]]$SeenDiagnostics
    )

    if (-not $OutputLines) {
        return 0
    }

    $text = ($OutputLines | ForEach-Object { "$_" }) -join "`n"

    $summaryMatches = [regex]::Matches($text, '(?im)^\s*(\d+)\s+Warning\(s\)\s*$')
    $summary = if ($summaryMatches.Count -gt 0) { [int]$summaryMatches[$summaryMatches.Count - 1].Groups[1].Value } else { 0 }
    if ($null -ne $SeenDiagnostics) {
        # Opt-in diagnostic accounting shares one set across build/test stages.
        # Preserve source location, project, code and message; strip presentation
        # only. A repeated compilation of the same warning is not new debt.
        $lines = @($OutputLines | ForEach-Object { ("$_" -replace '\x1b\[[0-9;]*m', '').Trim() } |
            Where-Object { $_ -match '(?i):\s*warning\s' })
        $newDiagnostics = 0
        $represented = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
        foreach ($line in $lines) {
            $null = $represented.Add($line)
            if ($SeenDiagnostics.Add($line)) { $newDiagnostics++ }
        }
        # Repeated output cannot stand in for an unrepresented summary warning.
        return $newDiagnostics + [Math]::Max(0, $summary - $represented.Count)
    }
    # Existing callers retain occurrence-based accounting.
    if ($summaryMatches.Count -gt 0) { return $summary }
    return [regex]::Matches($text, '(?im):\s*warning\s').Count
}

# ── Stage 0: PREFLIGHT ──────────────────────────────────────────────────

$requiredKeys = @(
    'RepoName', 'PluginCsproj', 'ManifestPath', 'MainDll',
    'HostAssembliesPath', 'CommonPath', 'LidarrDockerVersion', 'ExpectedContentsFile'
)
$missing = $requiredKeys | Where-Object { -not $Config.ContainsKey($_) -or [string]::IsNullOrWhiteSpace($Config[$_]) }
if ($missing) {
    Write-Host "PREFLIGHT FAIL: Missing required config keys: $($missing -join ', ')" -ForegroundColor Red
    exit 1
}

$repoName       = $Config.RepoName
$pluginCsproj   = $Config.PluginCsproj
$manifestPath   = $Config.ManifestPath
$mainDll        = $Config.MainDll
$hostPath       = $Config.HostAssembliesPath
$commonPath     = $Config.CommonPath
$dockerVersion  = $Config.LidarrDockerVersion
$expectedFile   = $Config.ExpectedContentsFile
$manifestFile   = if ([IO.Path]::IsPathRooted($manifestPath)) { $manifestPath } else { Join-Path (Get-Location) $manifestPath }
if (-not (Test-Path -LiteralPath $manifestFile)) {
    throw "Plugin manifest not found: $manifestFile"
}
$targetFramework = (Get-Content -LiteralPath $manifestFile -Raw | ConvertFrom-Json).targetFramework
if ($targetFramework -notmatch '^net(?<major>\d+)\.0$') {
    throw "Unsupported plugin targetFramework '$targetFramework' in $manifestFile"
}
$targetRuntimeMajor = [int]$Matches.major
$targetHostPath = "net$targetRuntimeMajor.0"
$solutionFile   = $Config['SolutionFile']
$buildFlags     = $Config['BuildFlags']
$testProjects   = $Config['TestProjects']
$packageParams  = $Config['PackageParams']
$warningBudget  = if ($Config.ContainsKey('WarningBudget') -and $Config.WarningBudget -ne $null -and "$($Config.WarningBudget)".Trim()) { [int]$Config.WarningBudget } else { $null }
$warningBudgetEnforce = [bool]$Config['WarningBudgetEnforce']
$warningBudgetMetric = if ($Config.ContainsKey('WarningBudgetMetric')) { [string]$Config['WarningBudgetMetric'] } else { 'Occurrences' }
if ($warningBudgetMetric -notin @('Occurrences', 'UniqueDiagnostics')) {
    throw "Unsupported warning budget metric: $warningBudgetMetric"
}
if ($null -ne $warningBudget -and $warningBudget -lt 0) { throw 'WarningBudget must not be negative.' }
$script:WarningDiagnostics = $null
if ($warningBudgetMetric -eq 'UniqueDiagnostics') {
    $script:WarningDiagnostics = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
}
$requireDeterministicTests = [bool]($Config['RequireDeterministicTests'] -or $Config['RequireHermeticTests'])

# Validate Common submodule
if (-not (Test-Path -LiteralPath $commonPath)) {
    Write-Host "PREFLIGHT FAIL: Common submodule not found at: $commonPath" -ForegroundColor Red
    Write-Host "  Run: git submodule update --init ext/Lidarr.Plugin.Common" -ForegroundColor Yellow
    exit 1
}

# Validate tools exist and resolve to absolute paths (Import-Module requires absolute)
$pluginPackModule = Join-Path $commonPath 'tools/PluginPack.psm1'
$genExpectedScript = Join-Path $commonPath 'scripts/generate-expected-contents.ps1'
$testTraitPolicyModule = Join-Path $commonPath 'scripts/lib/test-trait-policy.psm1'
$localCiReceiptsModule = Join-Path $commonPath 'scripts/lib/local-ci-receipts.psm1'
if (-not (Test-Path -LiteralPath $pluginPackModule)) {
    Write-Host "PREFLIGHT FAIL: PluginPack.psm1 not found at: $pluginPackModule" -ForegroundColor Red
    exit 1
}
if (-not (Test-Path -LiteralPath $genExpectedScript)) {
    Write-Host "PREFLIGHT FAIL: generate-expected-contents.ps1 not found at: $genExpectedScript" -ForegroundColor Red
    exit 1
}
if (-not (Test-Path -LiteralPath $testTraitPolicyModule)) {
    Write-Host "PREFLIGHT FAIL: test-trait-policy.psm1 not found at: $testTraitPolicyModule" -ForegroundColor Red
    exit 1
}
if (-not (Test-Path -LiteralPath $localCiReceiptsModule)) {
    Write-Host "PREFLIGHT FAIL: local-ci-receipts.psm1 not found at: $localCiReceiptsModule" -ForegroundColor Red
    exit 1
}
$pluginPackModule = (Resolve-Path -LiteralPath $pluginPackModule).Path
$genExpectedScript = (Resolve-Path -LiteralPath $genExpectedScript).Path
$testTraitPolicyModule = (Resolve-Path -LiteralPath $testTraitPolicyModule).Path
$localCiReceiptsModule = (Resolve-Path -LiteralPath $localCiReceiptsModule).Path

Import-Module $testTraitPolicyModule -Force
Import-Module $localCiReceiptsModule -Force
$deterministicTestFilter = Get-LocalCiDeterministicFilter

$resultsBase = if ([string]::IsNullOrWhiteSpace($env:LIDARR_LOCAL_CI_RESULTS_DIR)) {
    Join-Path ([IO.Path]::GetFullPath('artifacts/local-ci')) ("{0}-{1}" -f ([DateTimeOffset]::UtcNow.ToString('yyyyMMddTHHmmssZ')), ([guid]::NewGuid().ToString('N').Substring(0, 8)))
} else {
    [IO.Path]::GetFullPath($env:LIDARR_LOCAL_CI_RESULTS_DIR)
}
try {
    if (Test-Path -LiteralPath $resultsBase -PathType Leaf) { throw "results destination is a file: $resultsBase" }
    New-Item -ItemType Directory -Path $resultsBase -Force -ErrorAction Stop | Out-Null
    $resultsBase = (Resolve-Path -LiteralPath $resultsBase -ErrorAction Stop).Path
}
catch {
    Write-Host "PREFLIGHT FAIL: Cannot create durable local CI results directory '$resultsBase': $_" -ForegroundColor Red
    exit 1
}
Write-Host "  Durable TRX results: $resultsBase" -ForegroundColor DarkGray

# Check .NET SDK
Write-Host "Checking .NET SDK..."
$dotnetVersion = & dotnet --version 2>$null
if ($LASTEXITCODE -ne 0) {
    Write-Host "PREFLIGHT FAIL: .NET SDK not found. Install from https://dot.net" -ForegroundColor Red
    exit 1
}
Write-Host "  .NET SDK: $dotnetVersion" -ForegroundColor DarkGray

# Check Docker (only if we need it)
if (-not $SkipExtract -or $IncludeSmoke) {
    Write-Host "Checking Docker..."
    $dockerVersionOutput = & docker version --format '{{.Server.Version}}' 2>&1
    $dockerVersionExit = $LASTEXITCODE
    if ($dockerVersionExit -ne 0) {
        Write-Host "PREFLIGHT FAIL: Docker not available. Install Docker Desktop or use -SkipExtract." -ForegroundColor Red
        exit 1
    }
    Write-Host "  Docker: available" -ForegroundColor DarkGray
}

# Auto-detect host assemblies path if configured path doesn't exist and we're skipping extract
if ($SkipExtract -and -not (Test-Path -LiteralPath $hostPath)) {
    $alternates = @(
        "ext/Lidarr-docker/_output/$targetHostPath",
        "ext/Lidarr/_output/$targetHostPath"
    )
    $found = $false
    foreach ($alt in $alternates) {
        if (Test-Path -LiteralPath $alt) {
            Write-Host "  Auto-detected host assemblies at: $alt" -ForegroundColor Yellow
            $hostPath = $alt
            $found = $true
            break
        }
    }
    if (-not $found) {
        Write-Host "PREFLIGHT FAIL: Host assemblies not found. Tried:" -ForegroundColor Red
        Write-Host "  - $($Config.HostAssembliesPath)" -ForegroundColor Red
        foreach ($alt in $alternates) {
            Write-Host "  - $alt" -ForegroundColor Red
        }
        Write-Host "  Run without -SkipExtract to pull assemblies from Docker." -ForegroundColor Yellow
        exit 1
    }
}

$script:hostPathAbsolute = if (Test-Path -LiteralPath $hostPath) {
    (Resolve-Path -LiteralPath $hostPath).Path
} else {
    # Will be created during EXTRACT
    [System.IO.Path]::GetFullPath($hostPath)
}

Write-Host ""
Write-Host "=======================================" -ForegroundColor Cyan
Write-Host "  LOCAL CI VERIFICATION: $repoName" -ForegroundColor Cyan
Write-Host "=======================================" -ForegroundColor Cyan

# ── Stage 1: EXTRACT ────────────────────────────────────────────────────

$currentStage = 1

if ($SkipExtract) {
    $script:StageResults["[$currentStage/5] EXTRACT"] = @{
        Status = 'SKIP'; Seconds = 0; Detail = 'Using cached assemblies'
    }
    Write-Host "`n--- [$currentStage/5] EXTRACT (skipped) ---" -ForegroundColor DarkGray
} else {
    $extractOk = Invoke-Stage -Name 'EXTRACT' -Number "$currentStage/5" -Required -Action {
        $image = "ghcr.io/hotio/lidarr:$dockerVersion"

        Write-Host "  Pulling $image ..."
        $pullOutput = & docker pull $image 2>&1
        $pullExit = $LASTEXITCODE
        $pullOutput | ForEach-Object { Write-Host "    $_" -ForegroundColor DarkGray }
        if ($pullExit -ne 0) { throw "docker pull failed for $image" }

        Write-Host "  Extracting assemblies..."
        $createOutput = & docker create $image 2>&1
        $createExit = $LASTEXITCODE
        $createOutput | ForEach-Object { Write-Host "    $_" -ForegroundColor DarkGray }
        $containerId = $createOutput | Select-Object -Last 1
        if ($createExit -ne 0 -or -not $containerId) { throw "docker create failed" }

        try {
            # Ensure destination exists
            if (Test-Path -LiteralPath $hostPath) {
                Remove-Item -LiteralPath $hostPath -Recurse -Force
            }
            New-Item -ItemType Directory -Path $hostPath -Force | Out-Null

            $cpOutput = & docker cp "${containerId}:/app/bin/." $hostPath 2>&1
            $cpExit = $LASTEXITCODE
            $cpOutput | ForEach-Object { Write-Host "    $_" -ForegroundColor DarkGray }
            if ($cpExit -ne 0) { throw "docker cp failed" }
        }
        finally {
            & docker rm $containerId 2>$null | Out-Null
        }

        # Update absolute path after extraction
        $script:hostPathAbsolute = (Resolve-Path -LiteralPath $hostPath).Path

        # Host runtime must match the plugin TFM major version.
        $rcPath = Join-Path $hostPath 'Lidarr.runtimeconfig.json'
        if (-not (Test-Path -LiteralPath $rcPath)) {
            throw "Lidarr.runtimeconfig.json not found in extracted assemblies"
        }
        $rc = Get-Content -LiteralPath $rcPath -Raw | ConvertFrom-Json
        $runtimeVersion = $null
        # Newer Lidarr images ship runtimeconfig with `frameworks` (plural array)
        # only — accessing `.framework` directly throws under StrictMode. Probe
        # property existence before reading either shape so we tolerate both.
        $rtOpts = $rc.runtimeOptions
        if ($rtOpts -and $rtOpts.PSObject.Properties['framework']) {
            $runtimeVersion = $rtOpts.framework.version
        }
        if (-not $runtimeVersion -and $rtOpts -and $rtOpts.PSObject.Properties['frameworks']) {
            $runtimeVersion = ($rtOpts.frameworks | Where-Object { $_.name -eq 'Microsoft.NETCore.App' }).version
        }
        # Self-contained Lidarr images (e.g. ghcr.io/hotio/lidarr:pr-plugins-*) ship the
        # runtime inside the app, so runtimeconfig carries `includedFrameworks` instead of
        # a framework reference. Probe it last so framework-dependent layouts still win.
        if (-not $runtimeVersion -and $rtOpts -and $rtOpts.PSObject.Properties['includedFrameworks']) {
            $runtimeVersion = ($rtOpts.includedFrameworks | Where-Object { $_.name -eq 'Microsoft.NETCore.App' }).version
        }
        if (-not $runtimeVersion -or -not $runtimeVersion.StartsWith("$targetRuntimeMajor.")) {
            throw ".NET $targetRuntimeMajor guardrail FAILED: runtime version is '$runtimeVersion' (expected $targetRuntimeMajor.x)"
        }
        $runtimeStatus = "OK"

        # FluentValidation version guardrail
        $fvDll = Join-Path $hostPath 'FluentValidation.dll'
        $fvVersion = 'N/A'
        if (Test-Path -LiteralPath $fvDll) {
            $fvInfo = [System.Diagnostics.FileVersionInfo]::GetVersionInfo((Resolve-Path $fvDll))
            $fvVersion = $fvInfo.ProductVersion
            if (-not $fvVersion.StartsWith('9.5.4')) {
                throw "FluentValidation guardrail FAILED: version is '$fvVersion' (expected 9.5.4.x)"
            }
        }

        ".NET $($targetRuntimeMajor): $runtimeStatus ($runtimeVersion) | FV: $fvVersion"
    }
    if (-not $extractOk) { $SkipTests = $true }
}

# ── Stage 2: BUILD ──────────────────────────────────────────────────────

$currentStage++

$buildOk = Invoke-Stage -Name 'BUILD' -Number "$currentStage/5" -Required -Action {
    # Restore the plugin csproj (not the solution) with build flags so conditional
    # PackageReferences (e.g., FluentValidation with SkipHostBridge) resolve correctly.
    if (-not $NoRestore) {
        $restoreTarget = $pluginCsproj
        $restoreArgs = @($restoreTarget) + $script:DotnetNoServerArgs + $script:SerializedMsbuildArgs
        if ($buildFlags) {
            $resolvedFlags = $buildFlags | ForEach-Object {
                $_ -replace '\{HOST_PATH\}', $hostPathAbsolute
            }
            $restoreArgs += $resolvedFlags
        }
        Write-Host "  Restoring $restoreTarget ..."
        $restoreOutput = & dotnet restore @restoreArgs 2>&1
        $restoreExit = $LASTEXITCODE
        $restoreOutput | ForEach-Object { Write-Host "    $_" -ForegroundColor DarkGray }
        if ($restoreExit -ne 0) { throw "dotnet restore failed" }
    }

    # Build with repo-specific flags
    $buildArgs = @($pluginCsproj, '-c', $Configuration, '--no-restore') + $script:DotnetNoServerArgs + $script:SerializedMsbuildArgs

    if ($buildFlags) {
        $resolvedFlags = $buildFlags | ForEach-Object {
            $_ -replace '\{HOST_PATH\}', $hostPathAbsolute
        }
        $buildArgs += $resolvedFlags
    }

    Write-Host "  Building $pluginCsproj ..."
    $buildOutput = & dotnet build @buildArgs 2>&1
    $buildExit = $LASTEXITCODE
    $buildOutput | ForEach-Object { Write-Host "    $_" -ForegroundColor DarkGray }
    if ($buildExit -ne 0) { throw "dotnet build failed" }

    $buildWarnings = Get-WarningCountFromOutput -OutputLines $buildOutput -SeenDiagnostics $script:WarningDiagnostics
    $script:BuildWarningCount = $buildWarnings
    "Warnings: $buildWarnings"
}
if (-not $buildOk) { $SkipTests = $true }

# ── Stage 3: PACKAGE ────────────────────────────────────────────────────

$currentStage++
$zipPath = $null

if (-not $buildOk) {
    $script:StageResults["[$currentStage/5] PACKAGE"] = @{
        Status = 'SKIP'; Seconds = 0; Detail = 'Skipped due to BUILD failure'
    }
} else {
    $packageOk = Invoke-Stage -Name 'PACKAGE' -Number "$currentStage/5" -Required -Action {
        # Set LIDARR_PATH so New-PluginPackage's internal dotnet build can find
        # host assemblies via the .csproj env-var fallback, even if the extraction
        # path differs from the csproj's hardcoded fallback paths.
        $env:LIDARR_PATH = $hostPathAbsolute

        Import-Module $pluginPackModule -Force

        # Resolve build flags for packaging (same as build stage)
        $resolvedBuildFlags = @()
        if ($buildFlags) {
            $resolvedBuildFlags = $buildFlags | ForEach-Object {
                $_ -replace '\{HOST_PATH\}', $hostPathAbsolute
            }
        }

        $pkgArgs = @{
            Csproj         = $pluginCsproj
            Manifest       = $manifestPath
            Framework      = $targetFramework
            Configuration  = $Configuration
            ExtraBuildArgs = $script:DotnetNoServerArgs + $script:SerializedMsbuildArgs + $resolvedBuildFlags
        }

        # Merge extra packaging params from config
        if ($packageParams -and $packageParams -is [hashtable]) {
            foreach ($key in $packageParams.Keys) {
                $pkgArgs[$key] = $packageParams[$key]
            }
        }

        $script:zipPath = New-PluginPackage @pkgArgs
        $zipName = Split-Path -Leaf $script:zipPath
        "ZIP: $zipName"
    }

    if (-not $packageOk) { $SkipTests = $true }
}

# ── Stage 4: PACKAGING CLOSURE ──────────────────────────────────────────

$currentStage++

if (-not $zipPath) {
    $script:StageResults["[$currentStage/5] PACKAGING CLOSURE"] = @{
        Status = 'SKIP'; Seconds = 0; Detail = 'Skipped due to PACKAGE failure'
    }
} else {
    Invoke-Stage -Name 'PACKAGING CLOSURE' -Number "$currentStage/5" -Action {
        Write-Host "  Checking package contents against $expectedFile ..."
        # Run in a child process so the script's exit 1 sets $LASTEXITCODE
        # rather than potentially terminating the current scope.
        $closureOutput = & pwsh -NoProfile -File $genExpectedScript -ZipPath $script:zipPath -ManifestPath $expectedFile -Check 2>&1
        $closureExit = $LASTEXITCODE
        $closureOutput | ForEach-Object { Write-Host "    $_" -ForegroundColor DarkGray }
        if ($closureExit -ne 0) {
            throw "Packaging closure check failed: ZIP contents do not match expected manifest"
        }

        # Count required/forbidden entries from manifest for summary
        if (Test-Path -LiteralPath $expectedFile) {
            $content = Get-Content -LiteralPath $expectedFile -Raw
            $requiredCount = 0
            $forbiddenCount = 0
            $section = ''
            foreach ($line in ($content -split "`n")) {
                $trimmed = $line.Trim()
                if ($trimmed -eq '[REQUIRED]') { $section = 'req'; continue }
                if ($trimmed -eq '[FORBIDDEN]') { $section = 'forb'; continue }
                if ($trimmed -and -not $trimmed.StartsWith('#')) {
                    if ($section -eq 'req') { $requiredCount++ }
                    if ($section -eq 'forb') { $forbiddenCount++ }
                }
            }
            "Required: $requiredCount present | $forbiddenCount forbidden rules checked"
        } else {
            "Check passed"
        }
    } | Out-Null
}

# ── Stage 5: DETERMINISTIC TESTS ───────────────────────────────────────

$currentStage++

if ($SkipTests) {
    $script:StageResults["[$currentStage/5] DETERMINISTIC TESTS"] = @{
        Status = 'SKIP'; Seconds = 0; Detail = 'Skipped (--SkipTests or upstream failure)'
    }
    Write-Host "`n--- [$currentStage/5] DETERMINISTIC TESTS (skipped) ---" -ForegroundColor DarkGray
} else {
    $e2eOk = Invoke-Stage -Name 'DETERMINISTIC TESTS' -Number "$currentStage/5" -Action {
        if (-not $testProjects -or $testProjects.Count -eq 0) {
            if ($requireDeterministicTests) {
                throw "No test projects configured while RequireDeterministicTests is enabled"
            }
            return "No test projects configured"
        }

        # Shutdown MSBuild server to release file locks from PACKAGE stage (Windows-specific)
        & dotnet build-server shutdown 2>&1 | Out-Null

        $totalPassed = 0
        $totalFailed = 0
        $totalSkipped = 0

        # Expose the package zip built in the PACKAGE stage so Category=Packaging
        # tests (PluginPackagingPolicyTests) validate the freshly-built zip instead of
        # throwing "package not found". The shared TestKit's PackagingTestPaths reads
        # PLUGIN_PACKAGE_PATH first (testkit/Packaging/PackagingTestPaths.cs).
        if ($script:zipPath -and (Test-Path -LiteralPath $script:zipPath)) {
            $env:PLUGIN_PACKAGE_PATH = (Resolve-Path -LiteralPath $script:zipPath).Path
            Write-Host "  PLUGIN_PACKAGE_PATH = $env:PLUGIN_PACKAGE_PATH (Category=Packaging tests validate the built zip)"
        }

        foreach ($testProj in $testProjects) {
            Write-Host "  Running tests in $testProj ..."

            # Restore test project with build flags (separate from plugin csproj restore)
            $testRestoreArgs = @($testProj) + $script:DotnetNoServerArgs + $script:SerializedMsbuildArgs
            $resolvedFlags = @()
            if ($buildFlags) {
                $resolvedFlags = $buildFlags | ForEach-Object {
                    $_ -replace '\{HOST_PATH\}', $hostPathAbsolute
                }
                $testRestoreArgs += $resolvedFlags
            }
            $testRestoreArgs += '-p:PluginPackagingDisable=true'
            $testRestoreArgs += '-p:ExcludeHostBridge=true'
            $trOutput = & dotnet restore @testRestoreArgs 2>&1
            $trOutput | ForEach-Object { Write-Host "    $_" -ForegroundColor DarkGray }

            # Build test project (disable plugin packaging, exclude host bridge tests)
            $testBuildArgs = @($testProj, '-c', $Configuration, '--no-restore') + $script:DotnetNoServerArgs + $script:SerializedMsbuildArgs
            if ($resolvedFlags) { $testBuildArgs += $resolvedFlags }
            $testBuildArgs += '-p:PluginPackagingDisable=true'
            $testBuildArgs += '-p:ExcludeHostBridge=true'

            $tbOutput = & dotnet build @testBuildArgs 2>&1
            $tbExit = $LASTEXITCODE
            $tbOutput | ForEach-Object { Write-Host "    $_" -ForegroundColor DarkGray }
            if ($tbExit -ne 0) { throw "Test project build failed: $testProj" }
            $script:TestBuildWarningCount += Get-WarningCountFromOutput -OutputLines $tbOutput -SeenDiagnostics $script:WarningDiagnostics

            # Run tests with the Common-owned deterministic CI filter.
            $resultsDir = Join-Path ([System.IO.Path]::GetTempPath()) "local-ci-trx-$([guid]::NewGuid().ToString('N').Substring(0,8))"
            New-Item -ItemType Directory -Path $resultsDir -Force | Out-Null

            $testArgs = @($testProj, '--no-build', '-c', $Configuration) + $script:DotnetNoServerArgs + @(
                '--filter', $deterministicTestFilter,
                '--logger', 'trx',
                '--results-directory', $resultsDir
            )

            $testOutput = & dotnet test @testArgs 2>&1
            $testExitCode = $LASTEXITCODE
            $testOutput | ForEach-Object { Write-Host "    $_" -ForegroundColor DarkGray }
            $script:TestRunWarningCount += Get-WarningCountFromOutput -OutputLines $testOutput -SeenDiagnostics $script:WarningDiagnostics

            # Publish every real TRX before deleting the temporary runner directory.
            $trxFiles = Get-ChildItem -Path $resultsDir -Filter '*.trx' -ErrorAction SilentlyContinue
            if ($trxFiles) {
                foreach ($trxFile in $trxFiles) {
                    $projectName = [IO.Path]::GetFileNameWithoutExtension($testProj)
                    $receipt = Publish-LocalCiTrxEvidence -TrxPath $trxFile.FullName -DestinationDirectory $resultsBase -ProjectName $projectName
                    $summary = Get-LocalCiTrxSummary -TrxPath $receipt
                    $totalPassed += $summary.Passed
                    $totalFailed += $summary.Failed
                    $totalSkipped += $summary.Skipped
                    Write-Host "    Durable TRX: $receipt" -ForegroundColor DarkGray
                }
            }
            else {
                throw "dotnet test did not produce a TRX receipt: $testProj"
            }
            Remove-Item -LiteralPath $resultsDir -Recurse -Force -ErrorAction SilentlyContinue

            if ($testExitCode -ne 0 -and $totalFailed -eq 0) {
                throw "dotnet test exited with code $testExitCode"
            }
        }

        if ($totalFailed -gt 0) {
            throw "$totalFailed test(s) failed"
        }

        $totalMatched = $totalPassed + $totalFailed + $totalSkipped
        if ($requireDeterministicTests -and $totalMatched -eq 0) {
            throw "No tests matched deterministic CI filter $deterministicTestFilter"
        }

        $stageWarningTotal = $script:TestBuildWarningCount + $script:TestRunWarningCount
        "$totalPassed passed, $totalFailed failed" + $(if ($totalSkipped) { ", $totalSkipped skipped" } else { '' }) + ", warnings: $stageWarningTotal"
    }
}

# ── Stage 6: SMOKE (optional) ──────────────────────────────────────────

if ($IncludeSmoke) {
    $smokeOk = Invoke-Stage -Name 'SMOKE' -Number 'S' -Action {
        # One owner for mounts, API authentication, role assertions, ports, and
        # container cleanup. Invoke in a child so its exit cannot terminate the
        # stage runner before SUMMARY records the result.
        if (-not $zipPath -or -not (Test-Path -LiteralPath $zipPath)) {
            throw "No plugin ZIP available for smoke test"
        }
        $smokeRunner = Join-Path $commonPath 'scripts/multi-plugin-docker-smoke-test.ps1'
        if (-not (Test-Path -LiteralPath $smokeRunner)) { throw "Shared smoke runner missing: $smokeRunner" }
        $package = (Resolve-Path -LiteralPath $zipPath).Path
        & pwsh -NoProfile -File $smokeRunner -LidarrTag $dockerVersion `
            -PluginZip "$($repoName.ToLowerInvariant())=$package" -Port 0
        $smokeExit = $LASTEXITCODE
        if ($smokeExit -ne 0) { throw "Shared smoke verification failed (exit $smokeExit)." }
        'Plugin registered in all required host schemas'
    }
}

# ── Stage 7: SUMMARY ───────────────────────────────────────────────────

$script:TotalStopwatch.Stop()
$totalSeconds = [int]$script:TotalStopwatch.Elapsed.TotalSeconds

Write-Host ""
Write-Host "=======================================" -ForegroundColor Cyan
Write-Host "  LOCAL CI VERIFICATION: $repoName" -ForegroundColor Cyan
Write-Host "=======================================" -ForegroundColor Cyan
Write-Host ""

$allPassed = $true
foreach ($stage in $script:StageResults.Keys) {
    $r = $script:StageResults[$stage]
    Write-Stage -Name $stage -Status $r.Status -Detail $r.Detail -Seconds $r.Seconds
    if ($r.Status -eq 'FAIL') { $allPassed = $false }
}

$totalWarnings = [int]($script:BuildWarningCount + $script:TestBuildWarningCount + $script:TestRunWarningCount)
Write-Host "  Warning budget metric: $warningBudgetMetric"
if ($warningBudget -ne $null) {
    if ($totalWarnings -le $warningBudget) {
        Write-Host "  WARNING BUDGET ...................... PASS  ($totalWarnings/$warningBudget)" -ForegroundColor Green
    }
    else {
        if ($warningBudgetEnforce) {
            Write-Host "  WARNING BUDGET ...................... FAIL  ($totalWarnings/$warningBudget, enforced)" -ForegroundColor Red
            $allPassed = $false
        }
        else {
            Write-Host "  WARNING BUDGET ...................... WARN  ($totalWarnings/$warningBudget, non-blocking)" -ForegroundColor Yellow
        }
    }
}
else {
    Write-Host "  WARNINGS OBSERVED ................... INFO  ($totalWarnings)" -ForegroundColor DarkGray
}
Write-Host "      build=$($script:BuildWarningCount), test-build=$($script:TestBuildWarningCount), test-run=$($script:TestRunWarningCount)" -ForegroundColor DarkGray

Write-Host ""
Write-Host "=======================================" -ForegroundColor Cyan
$resultText = if ($allPassed) { 'PASS' } else { 'FAIL' }
$resultColor = if ($allPassed) { 'Green' } else { 'Red' }
Write-Host "  RESULT: $resultText  (${totalSeconds}s)" -ForegroundColor $resultColor
Write-Host "=======================================" -ForegroundColor Cyan

if (-not $allPassed) { exit 1 }
exit 0
