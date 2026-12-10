<#
.SYNOPSIS
    Builds Easy Virtual Display on Windows and produces a runnable .exe.

.DESCRIPTION
    Wraps the same pipeline the repo uses in CI (`npm run tauri:build`):

        1. npm ci                   (when node_modules is missing)
        2. npm run fetch:vdd        download + SHA-256 verify the Parsec VDD installer
        3. dotnet publish           native host -> native/EasyVirtualDisplay.Host/bin/publish
           npm run build:web        React renderer -> dist/renderer
        4. tauri build              Rust shell -> exe (+ NSIS installer, except in Portable mode)

    Modes:
        Installer  (default)  Builds the NSIS setup .exe. Recommended: the app expects its
                              resources (native host, driver installer, evdctl.cmd) to sit
                              next to the executable, which is what the installer sets up.
        Portable              Builds the bare shell exe (`tauri build --no-bundle`) and stages
                              it with its resources in dist\portable\EasyVirtualDisplay\ so
                              the folder can be zipped and run without installing.
        HostOnly              Only publishes the .NET host (EasyVirtualDisplay.Host.exe),
                              handy for testing `evdctl` / stdio JSON-RPC without the GUI.
        Check                 Runs prerequisite and version checks, builds nothing.

.PARAMETER Mode
    Installer | Portable | HostOnly | Check. Default: Installer.

.PARAMETER Clean
    Deletes src-tauri\target\release\bundle, dist\ and the .NET bin/obj folders first.
    A full `cargo clean` is not done (it would force a 10+ minute Rust rebuild); use
    `-CleanAll` for that.

.PARAMETER CleanAll
    Like -Clean, and also removes src-tauri\target so Rust recompiles from scratch.

.PARAMETER SkipNpmInstall
    Skips `npm ci` even when node_modules is missing or -Clean was passed.

.PARAMETER SelfContained
    Publishes the .NET host self-contained (bundles the .NET runtime, ~70 MB) instead of
    framework-dependent. Use this if the target machine has no .NET 8 runtime installed.

.PARAMETER OpenFolder
    Opens the output folder in Explorer when the build succeeds.

.PARAMETER SkipTests
    Skips the typecheck/test/unit-test gate before building. Off by default.

.EXAMPLE
    .\scripts\build-exe.ps1
    Builds the NSIS installer and prints its path and SHA-256.

.EXAMPLE
    .\scripts\build-exe.ps1 -Mode Portable -OpenFolder
    Stages a portable folder under dist\portable and opens it.

.EXAMPLE
    .\scripts\build-exe.ps1 -Mode Check
    Verifies toolchains and that the three version files agree before you tag.

.NOTES
    * Windows only (the driver interop and packaging are Windows-only).
    * No administrator rights are needed to build; the produced installer asks for
      elevation at install time.
    * The script stops at the first failing step and exits with that step's exit code.
#>

[CmdletBinding()]
param(
    [ValidateSet('Installer', 'Portable', 'HostOnly', 'Check')]
    [string]$Mode = 'Installer',

    [switch]$Clean,
    [switch]$CleanAll,
    [switch]$SkipNpmInstall,
    [switch]$SelfContained,
    [switch]$OpenFolder,
    [switch]$SkipTests
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

# ---------------------------------------------------------------------------
# Context
# ---------------------------------------------------------------------------

$ScriptDir = $PSScriptRoot
$Root = Split-Path -Parent $ScriptDir
$HostProject = Join-Path $Root 'native\EasyVirtualDisplay.Host\EasyVirtualDisplay.Host.csproj'
$HostPublishDir = Join-Path $Root 'native\EasyVirtualDisplay.Host\bin\publish'
$TauriDir = Join-Path $Root 'src-tauri'
$BundleDir = Join-Path $TauriDir 'target\release\bundle\nsis'
$ShellExe = Join-Path $TauriDir 'target\release\EasyVirtualDisplay.exe'
$PortableDir = Join-Path $Root 'dist\portable\EasyVirtualDisplay'

$script:TranscriptStarted = $false
$script:StartedAt = Get-Date

# ---------------------------------------------------------------------------
# Output helpers
# ---------------------------------------------------------------------------

function Write-Step {
    param([string]$Message)
    Write-Host ''
    Write-Host "==> $Message" -ForegroundColor Cyan
}

function Write-Info {
    param([string]$Message)
    Write-Host "    $Message" -ForegroundColor Gray
}

function Write-Ok {
    param([string]$Message)
    Write-Host "    OK  $Message" -ForegroundColor Green
}

function Write-Warn {
    param([string]$Message)
    Write-Host "    !!  $Message" -ForegroundColor Yellow
}

function Stop-Build {
    param([string]$Message, [int]$Code = 1)
    Write-Host ''
    Write-Host "BUILD FAILED: $Message" -ForegroundColor Red
    Write-Host "Elapsed: $((Get-Date) - $script:StartedAt)" -ForegroundColor Red
    exit $Code
}

# Runs a native command, streams its output, and aborts the build on a non-zero exit code.
function Invoke-Native {
    param(
        [Parameter(Mandatory)][string]$Command,
        [string[]]$Arguments = @(),
        [string]$WorkingDirectory = $Root,
        [string]$Description = ''
    )

    $label = if ($Description) { $Description } else { "$Command $($Arguments -join ' ')" }
    Write-Info $label

    Push-Location $WorkingDirectory
    try {
        & $Command @Arguments
        $code = $LASTEXITCODE
    }
    finally {
        Pop-Location
    }

    if ($null -ne $code -and $code -ne 0) {
        Stop-Build "'$label' exited with code $code." $code
    }
}

function Test-Command {
    param([string]$Name)
    return [bool](Get-Command $Name -ErrorAction SilentlyContinue)
}

# ---------------------------------------------------------------------------
# Prerequisites
# ---------------------------------------------------------------------------

function Assert-Windows {
    if ([System.Environment]::OSVersion.Platform -ne 'Win32NT') {
        Stop-Build 'This project builds only on Windows (driver interop + NSIS packaging).'
    }
    Write-Ok "Windows $([System.Environment]::OSVersion.Version)"
}

function Assert-Toolchain {
    $missing = @()

    if (-not (Test-Command 'node')) { $missing += 'Node.js 22+ (node)' }
    if (-not (Test-Command 'npm')) { $missing += 'npm' }
    if (-not (Test-Command 'cargo')) { $missing += 'Rust toolchain (cargo/rustc)' }
    if (-not (Test-Command 'rustc')) { $missing += 'Rust toolchain (cargo/rustc)' }
    if (-not (Test-Command 'dotnet')) { $missing += '.NET 8 SDK (dotnet)' }

    if ($missing.Count -gt 0) {
        Stop-Build ("Missing prerequisites: " + ($missing -join ', ') + ". Install them and re-run.")
    }

    Write-Ok "node    $(node --version)"
    Write-Ok "npm     $(npm --version)"
    Write-Ok "rustc   $(rustc --version)"
    Write-Ok "cargo   $(cargo --version)"
    Write-Ok "dotnet  $(dotnet --version)"

    # Soft checks: right versions, right architecture.
    $nodeMajor = [int]((node --version).TrimStart('v').Split('.')[0])
    if ($nodeMajor -lt 20) { Write-Warn "Node $nodeMajor detected; the repo is developed against Node 22." }

    $dotnetVersion = (dotnet --version).Trim()
    if (-not $dotnetVersion.StartsWith('8.')) {
        Write-Warn ".NET $dotnetVersion detected; the native host targets net8.0-windows."
    }

    if (-not [System.Environment]::Is64BitOperatingSystem) {
        Stop-Build 'A 64-bit Windows install is required (win-x64 publish target).'
    }
}

function Assert-Versions {
    $pkg = Get-Content (Join-Path $Root 'package.json') -Raw | ConvertFrom-Json
    $conf = Get-Content (Join-Path $TauriDir 'tauri.conf.json') -Raw | ConvertFrom-Json
    $cargoLine = Select-String -Path (Join-Path $TauriDir 'Cargo.toml') -Pattern '^version = "(.*)"' |
        Select-Object -First 1
    $cargo = if ($cargoLine) { $cargoLine.Matches[0].Groups[1].Value } else { '' }

    $versions = [ordered]@{
        'package.json'        = $pkg.version
        'tauri.conf.json'     = $conf.version
        'src-tauri/Cargo.toml' = $cargo
    }

    foreach ($name in $versions.Keys) {
        Write-Info ("{0,-22} {1}" -f $name, $versions[$name])
    }

    $distinct = @($versions.Values | Sort-Object -Unique)
    if ($distinct.Count -ne 1) {
        Stop-Build 'Version mismatch: package.json, tauri.conf.json and Cargo.toml must agree (see the release workflow).'
    }
    Write-Ok "All version files agree: $($distinct[0])"
}

# ---------------------------------------------------------------------------
# Steps
# ---------------------------------------------------------------------------

function Clear-Outputs {
    Write-Step 'Cleaning previous build output'

    $targets = @(
        (Join-Path $Root 'dist'),
        (Join-Path $TauriDir 'target\release\bundle'),
        (Join-Path $Root 'native\EasyVirtualDisplay.Host\bin'),
        (Join-Path $Root 'native\EasyVirtualDisplay.Host\obj'),
        (Join-Path $Root 'native\EasyVirtualDisplay.Vdd\bin'),
        (Join-Path $Root 'native\EasyVirtualDisplay.Vdd\obj')
    )

    if ($CleanAll) {
        $targets += (Join-Path $TauriDir 'target')
    }

    foreach ($path in $targets) {
        if (Test-Path -LiteralPath $path) {
            Remove-Item -LiteralPath $path -Recurse -Force -ErrorAction SilentlyContinue
            Write-Info "removed $path"
        }
    }

    Write-Ok 'Clean finished'
}

function Install-Dependencies {
    $nodeModules = Join-Path $Root 'node_modules'
    $needInstall = (-not (Test-Path -LiteralPath $nodeModules)) -or $Clean -or $CleanAll

    if (-not $needInstall) {
        Write-Step 'Dependencies already installed (node_modules present) - skipping npm ci'
        return
    }
    if ($SkipNpmInstall) {
        Write-Step 'Skipping npm ci (-SkipNpmInstall)'
        return
    }

    Write-Step 'Installing npm dependencies'
    # `npm ci` is reproducible and needs package-lock.json, matching the CI workflow.
    Invoke-Native -Command 'npm' -Arguments @('ci') -Description 'npm ci'
    Write-Ok 'Dependencies installed'
}

function Get-DriverInstaller {
    Write-Step 'Fetching and verifying the bundled driver installer'
    # Idempotent: exits early when vendor\parsec-vdd already holds the pinned SHA-256,
    # and fails the build if the downloaded bytes do not match.
    Invoke-Native -Command 'npm' -Arguments @('run', 'fetch:vdd') -Description 'npm run fetch:vdd'
    $installer = Join-Path $Root 'vendor\parsec-vdd\parsec-vdd-0.45.0.0.exe'
    if (-not (Test-Path -LiteralPath $installer)) {
        Stop-Build "Driver installer missing after fetch: $installer"
    }
    Write-Ok ("Verified {0} ({1:N1} MB)" -f (Split-Path -Leaf $installer), ((Get-Item $installer).Length / 1MB))
}

function Publish-NativeHost {
    Write-Step 'Publishing the .NET native host'
    $publishArgs = @(
        'publish', $HostProject,
        '-c', 'Release',
        '-r', 'win-x64',
        '--self-contained', $(if ($SelfContained) { 'true' } else { 'false' }),
        '-o', $HostPublishDir
    )
    Invoke-Native -Command 'dotnet' -Arguments $publishArgs -Description 'dotnet publish native host'

    $hostExe = Join-Path $HostPublishDir 'EasyVirtualDisplay.Host.exe'
    if (-not (Test-Path -LiteralPath $hostExe)) {
        Stop-Build "Native host exe not found at $hostExe"
    }
    Write-Ok ("Published {0}" -f $hostExe)
}

function Invoke-Checks {
    Write-Step 'Running typecheck and unit tests'
    Invoke-Native -Command 'npm' -Arguments @('run', 'typecheck') -Description 'npm run typecheck'
    Invoke-Native -Command 'npm' -Arguments @('test') -Description 'npm test'
    Write-Ok 'Checks passed'
}

function Build-Installer {
    Write-Step 'Building the Rust shell and NSIS installer'
    Write-Info 'This is the long step (Rust release build with LTO); expect several minutes.'
    if ($SelfContained) {
        Write-Warn '-SelfContained does not affect the installer: tauri.conf.json runs `npm run build:native` itself, which publishes a framework-dependent host. Use -Mode Portable to stage a self-contained host.'
    }
    # `tauri build` runs beforeBuildCommand itself (fetch:vdd && build:native && build:web),
    # so the renderer and host are rebuilt here too. It is idempotent and keeps the
    # packaging identical to `npm run tauri:build`.
    Invoke-Native -Command 'npm' -Arguments @('run', 'tauri', '--', 'build') -Description 'tauri build'

    $installers = @()
    if (Test-Path -LiteralPath $BundleDir) {
        $installers = @(Get-ChildItem -LiteralPath $BundleDir -Filter '*-setup.exe' -File)
    }
    if ($installers.Count -eq 0) {
        Stop-Build "No installer produced in $BundleDir"
    }

    $installer = $installers | Sort-Object LastWriteTime -Descending | Select-Object -First 1
    $hash = (Get-FileHash -LiteralPath $installer.FullName -Algorithm SHA256).Hash.ToLowerInvariant()

    Write-Host ''
    Write-Host 'Installer ready:' -ForegroundColor Green
    Write-Host ("    path    {0}" -f $installer.FullName)
    Write-Host ("    size    {0:N1} MB" -f ($installer.Length / 1MB))
    Write-Host ("    sha256  {0}" -f $hash)

    if ($OpenFolder) { Invoke-Item $installer.DirectoryName }
    return $installer.FullName
}

function Build-Portable {
    Write-Step 'Building the shell without a bundled installer'
    Invoke-Native -Command 'npm' -Arguments @('run', 'tauri', '--', 'build', '--no-bundle') -Description 'tauri build --no-bundle'

    if (-not (Test-Path -LiteralPath $ShellExe)) {
        Stop-Build "Shell exe not found at $ShellExe"
    }

    Write-Step 'Staging the portable folder'
    if (Test-Path -LiteralPath $PortableDir) {
        Remove-Item -LiteralPath $PortableDir -Recurse -Force
    }
    New-Item -ItemType Directory -Path $PortableDir -Force | Out-Null

    # Layout mirrors the NSIS bundle so resource resolution (BaseDirectory::Resource) works:
    #   <root>\EasyVirtualDisplay.exe
    #   <root>\native\EasyVirtualDisplay.Host.exe + dlls
    #   <root>\vendor\parsec-vdd\parsec-vdd-0.45.0.0.exe
    #   <root>\resources\icon.png
    #   <root>\evdctl.cmd
    $nativeDir = Join-Path $PortableDir 'native'
    $vendorDir = Join-Path $PortableDir 'vendor\parsec-vdd'
    $resourcesDir = Join-Path $PortableDir 'resources'
    foreach ($dir in @($nativeDir, $vendorDir, $resourcesDir)) {
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
    }

    Copy-Item -LiteralPath $ShellExe -Destination $PortableDir
    # Publish output (host exe + its dlls) goes directly into native\.
    Copy-Item -LiteralPath (Join-Path $HostPublishDir '*') -Destination $nativeDir -Recurse -Force
    Copy-Item -LiteralPath (Join-Path $Root 'vendor\parsec-vdd\*') -Destination $vendorDir -Recurse -Force
    Copy-Item -LiteralPath (Join-Path $Root 'resources\icon.png') -Destination $resourcesDir -Force
    Copy-Item -LiteralPath (Join-Path $Root 'resources\evdctl.cmd') -Destination $PortableDir -Force

    $zip = Join-Path $Root ("dist\EasyVirtualDisplay-{0}-portable.zip" -f (Get-Content (Join-Path $Root 'package.json') -Raw | ConvertFrom-Json).version)
    if (Test-Path -LiteralPath $zip) { Remove-Item -LiteralPath $zip -Force }
    Compress-Archive -Path (Join-Path $PortableDir '*') -DestinationPath $zip -CompressionLevel Optimal

    Write-Host ''
    Write-Host 'Portable build ready:' -ForegroundColor Green
    Write-Host ("    folder  {0}" -f $PortableDir)
    Write-Host ("    zip     {0} ({1:N1} MB)" -f $zip, ((Get-Item $zip).Length / 1MB))
    Write-Warn 'A portable copy still needs the driver installed once (the app offers that on first run).'
    Write-Warn 'It also relies on the Microsoft WebView2 runtime being present (preinstalled on Windows 11 and most Windows 10).'

    if ($OpenFolder) { Invoke-Item $PortableDir }
    return $zip
}

function Build-HostOnly {
    Write-Step 'Publishing only the .NET host'
    $out = Join-Path $Root 'dist\host'
    $publishArgs = @(
        'publish', $HostProject,
        '-c', 'Release',
        '-r', 'win-x64',
        '--self-contained', $(if ($SelfContained) { 'true' } else { 'false' }),
        '-o', $out
    )
    Invoke-Native -Command 'dotnet' -Arguments $publishArgs -Description 'dotnet publish native host'

    $exe = Join-Path $out 'EasyVirtualDisplay.Host.exe'
    Write-Host ''
    Write-Host 'Native host ready:' -ForegroundColor Green
    Write-Host ("    exe     {0}" -f $exe)
    Write-Host ("    sha256  {0}" -f (Get-FileHash -LiteralPath $exe -Algorithm SHA256).Hash.ToLowerInvariant())
    if ($OpenFolder) { Invoke-Item $out }
    return $exe
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------

$logDir = Join-Path $Root 'tmp'
if (-not (Test-Path -LiteralPath $logDir)) {
    New-Item -ItemType Directory -Path $logDir -Force | Out-Null
}
$logFile = Join-Path $logDir ("build-{0}.log" -f (Get-Date -Format 'yyyyMMdd-HHmmss'))

Write-Host ''
Write-Host 'Easy Virtual Display - build' -ForegroundColor White
Write-Host ("mode {0} | repo {1}" -f $Mode, $Root) -ForegroundColor DarkGray

try {
    try {
        Start-Transcript -Path $logFile -Force | Out-Null
        $script:TranscriptStarted = $true
    }
    catch {
        Write-Warn "Could not start transcript: $($_.Exception.Message)"
    }

    Write-Step 'Checking build environment'
    Assert-Windows
    Assert-Toolchain
    Assert-Versions

    $result = $null
    switch ($Mode) {
        'Check' {
            Write-Host ''
            Write-Host 'Environment looks good. Nothing was built (-Mode Check).' -ForegroundColor Green
        }
        'Installer' {
            if ($Clean -or $CleanAll) { Clear-Outputs }
            Install-Dependencies
            Get-DriverInstaller
            if (-not $SkipTests) { Invoke-Checks }
            $result = Build-Installer
        }
        'Portable' {
            if ($Clean -or $CleanAll) { Clear-Outputs }
            Install-Dependencies
            Get-DriverInstaller
            if (-not $SkipTests) { Invoke-Checks }
            $result = Build-Portable
        }
        'HostOnly' {
            if ($Clean -or $CleanAll) { Clear-Outputs }
            Install-Dependencies
            $result = Build-HostOnly
        }
    }

    Write-Host ''
    Write-Host ("Done in {0:hh\:mm\:ss}." -f ((Get-Date) - $script:StartedAt)) -ForegroundColor Green
    if ($result) { Write-Host "Artifact: $result" -ForegroundColor Green }
    Write-Host "Log: $logFile" -ForegroundColor DarkGray
}
catch {
    Write-Host ''
    Write-Host "BUILD FAILED: $($_.Exception.Message)" -ForegroundColor Red
    Write-Host "Log: $logFile" -ForegroundColor Red
    if ($script:TranscriptStarted) { Stop-Transcript | Out-Null; $script:TranscriptStarted = $false }
    exit 1
}
finally {
    if ($script:TranscriptStarted) {
        Stop-Transcript | Out-Null
    }
}
