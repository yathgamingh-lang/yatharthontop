<#
.SYNOPSIS
  IRNIX SHUT Official GitHub Releases Global Windows Installer
.DESCRIPTION
  Supports global one-command installation on Windows 10 & 11 (64-bit x64):
    irm https://raw.githubusercontent.com/yathgamingh-lang/IRNIX-SHUT/main/install.ps1 | iex

  Actions performed:
    1. Detects Windows version and CPU architecture (x64).
    2. Queries GitHub Releases API for the latest official version & SHA256SUMS.txt.
    3. Downloads standalone Windows CLI executables (irnix.exe & agy.exe) — plus
       optional Desktop installer (-InstallDesktop) or verified bundle fallback.
    4. Verifies cryptographic SHA-256 digests before touching user directories.
    5. Checks Authenticode signatures (aborts on corrupted/tampered signatures).
    6. Registers global 'irnix' and 'agy' commands in User PATH across PowerShell,
       PowerShell 7, and Windows CMD.
    7. Initializes %USERPROFILE%\.irnix-shut\config.json while preserving existing data.

  Security: Never disables Windows Defender, antivirus, or PowerShell ExecutionPolicy.
#>
[CmdletBinding()]
param(
  [string]$GitHubOwner   = $(if ($env:IRNIX_GITHUB_OWNER)   { $env:IRNIX_GITHUB_OWNER }   else { 'yathgamingh-lang' }),
  [string]$GitHubRepo    = $(if ($env:IRNIX_GITHUB_REPO)    { $env:IRNIX_GITHUB_REPO }    else { 'IRNIX-SHUT' }),
  [string]$StudioUrl     = $(if ($env:IRNIX_STUDIO_URL)     { $env:IRNIX_STUDIO_URL }     else { '' }),
  [string]$ActivationUrl = $(if ($env:IRNIX_ACTIVATION_URL) { $env:IRNIX_ACTIVATION_URL } else { '' }),
  [string]$Version       = 'latest',
  [switch]$InstallDesktop
)

$ErrorActionPreference = 'Stop'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12 -bor [Net.SecurityProtocolType]::Tls13

function Write-Step([string]$Msg) { Write-Host "[IRNIX] $Msg" -ForegroundColor Green }
function Write-Info([string]$Msg) { Write-Host "        $Msg" -ForegroundColor Gray }
function Write-WarnMsg([string]$Msg) { Write-Host "[IRNIX WARN] $Msg" -ForegroundColor Yellow }
function Fail-Irnix([string]$Reason) {
  Write-Host ""
  Write-Host "[IRNIX ERROR] $Reason" -ForegroundColor Red
  throw $Reason
}

if ($env:OS -ne 'Windows_NT') {
  Fail-Irnix "IRNIX SHUT Windows Installer must be executed on Windows 10 or Windows 11."
}

if ($GitHubOwner -eq '__IRNIX_GITHUB_OWNER__' -or [string]::IsNullOrWhiteSpace($GitHubOwner) -or $GitHubOwner -eq 'USERNAME') {
  Fail-Irnix @"
GitHub repository owner is not configured yet in this copy of install.ps1.
Set your GitHub username before running, or publish a GitHub Release with .github/workflows/windows-build.yml:
  `$env:IRNIX_GITHUB_OWNER = 'YOUR-GITHUB-USERNAME'; irm https://raw.githubusercontent.com/YOUR-GITHUB-USERNAME/$GitHubRepo/main/install.ps1 | iex
"@
}

$arch = [System.Runtime.InteropServices.RuntimeInformation]::OSArchitecture.ToString()
$osCaption = (Get-CimInstance Win32_OperatingSystem -ErrorAction SilentlyContinue).Caption
if (-not $osCaption) { $osCaption = "Windows NT $([System.Environment]::OSVersion.Version)" }

Write-Host ""
Write-Host "  IRNIX SHUT AI — Global GitHub Release Installer" -ForegroundColor Cyan
Write-Host "  OS: $osCaption | Architecture: $arch" -ForegroundColor Gray
Write-Host "  Repository: https://github.com/$GitHubOwner/$GitHubRepo" -ForegroundColor Gray
Write-Host ""

if ($arch -notin @('X64', 'AMD64')) {
  Fail-Irnix "Unsupported CPU architecture '$arch'. IRNIX SHUT requires 64-bit Windows (x64)."
}

# Validate GitHub owner/repo identifier characters strictly
if ($GitHubOwner -notmatch '^[a-zA-Z0-9-]+$' -or $GitHubRepo -notmatch '^[a-zA-Z0-9._-]+$') {
  Fail-Irnix "Invalid GitHub owner or repository format."
}

$headers = @{
  'User-Agent' = 'IRNIX-SHUT-Windows-Installer/1.0'
  'Accept'     = 'application/vnd.github+json'
}

$releaseApiUrl = if ($Version -eq 'latest') {
  "https://api.github.com/repos/$GitHubOwner/$GitHubRepo/releases/latest"
} else {
  "https://api.github.com/repos/$GitHubOwner/$GitHubRepo/releases/tags/$Version"
}

Write-Step "Querying official GitHub Releases API..."
try {
  $release = Invoke-RestMethod -Uri $releaseApiUrl -Headers $headers -TimeoutSec 25 -UseBasicParsing
} catch {
  Fail-Irnix "Failed to reach GitHub Release at $releaseApiUrl. Verify the repository is public and at least one versioned release has been published. Error: $($_.Exception.Message)"
}

$tagName = [string]$release.tag_name
$assets = @($release.assets)
if ($assets.Count -eq 0) {
  Fail-Irnix "GitHub Release '$tagName' has no downloadable assets yet. Ensure .github/workflows/windows-build.yml completed successfully."
}

Write-Step "Found release $tagName ($($assets.Count) assets)."

function Find-Asset([string]$Name) {
  return $assets | Where-Object { $_.name -eq $Name } | Select-Object -First 1
}

function Verify-ExeSignature([string]$ExePath) {
  $sig = Get-AuthenticodeSignature -FilePath $ExePath -ErrorAction SilentlyContinue
  if (-not $sig) { return }
  switch ($sig.Status) {
    'Valid' {
      Write-Step "Authenticode digital signature VALID ($($sig.SignerCertificate.Subject))"
    }
    'NotSigned' {
      Write-WarnMsg "Authenticode signature not present (unsigned CI release); integrity relies on SHA-256 checksum."
    }
    default {
      Fail-Irnix "Authenticode signature check FAILED ($($sig.Status): $($sig.StatusMessage)). Aborting installation."
    }
  }
}

$sumsAsset = Find-Asset "SHA256SUMS.txt"
if (-not $sumsAsset) {
  Fail-Irnix "Release '$tagName' is missing SHA256SUMS.txt. Refusing unverified installation."
}

$tempDir = Join-Path ([System.IO.Path]::GetTempPath()) ("irnix-gh-" + [Guid]::NewGuid().ToString("N"))
New-Item -ItemType Directory -Force -Path $tempDir | Out-Null

try {
  $sumsFile = Join-Path $tempDir "SHA256SUMS.txt"
  Invoke-WebRequest -Uri $sumsAsset.browser_download_url -OutFile $sumsFile -Headers $headers -TimeoutSec 30 -UseBasicParsing
  $expectedHashes = @{}
  foreach ($line in (Get-Content -Path $sumsFile)) {
    if ($line -match '^\s*([a-fA-F0-9]{64})\s+\*?(.+?)\s*$') {
      $expectedHashes[$matches[2].Trim()] = $matches[1].ToLowerInvariant()
    }
  }

  function Download-VerifiedAsset([string]$AssetName, [string]$DestPath) {
    $asset = Find-Asset $AssetName
    if (-not $asset) { return $false }
    if (-not $expectedHashes.ContainsKey($AssetName)) {
      Fail-Irnix "Asset '$AssetName' does not have a matching SHA-256 entry in SHA256SUMS.txt."
    }
    Write-Step "Downloading $AssetName..."
    Invoke-WebRequest -Uri $asset.browser_download_url -OutFile $DestPath -Headers $headers -TimeoutSec 120 -UseBasicParsing
    $actual = (Get-FileHash -Path $DestPath -Algorithm SHA256).Hash.ToLowerInvariant()
    $expected = $expectedHashes[$AssetName]
    if ($actual -ne $expected) {
      Fail-Irnix "SHA-256 checksum mismatch for $AssetName! Expected $expected, got $actual."
    }
    Write-Step "Verified SHA-256 for $AssetName ($actual)"
    if ($DestPath.EndsWith('.exe')) {
      Verify-ExeSignature $DestPath
    }
    return $true
  }

  $InstallRoot = Join-Path $env:LOCALAPPDATA "IRNIX-SHUT"
  $BinDir = Join-Path $InstallRoot "bin"
  $BackupDir = Join-Path $InstallRoot "backup"
  $ConfigDir = Join-Path $env:USERPROFILE ".irnix-shut"
  New-Item -ItemType Directory -Force -Path $InstallRoot, $BinDir, $ConfigDir | Out-Null

  # Backup previous bin atomically before overwriting
  if (Test-Path $BinDir) {
    if (Test-Path $BackupDir) { Remove-Item -Path $BackupDir -Recurse -Force }
    if (Get-ChildItem -Path $BinDir -ErrorAction SilentlyContinue) {
      Copy-Item -Path $BinDir -Destination $BackupDir -Recurse -Force
    }
  }

  $irnixExeStage = Join-Path $tempDir "IRNIX-SHUT-CLI-Portable-x64.exe"
  $agyExeStage = Join-Path $tempDir "IRNIX-SHUT-AGY-Portable-x64.exe"
  $hasIrnixExe = Download-VerifiedAsset "IRNIX-SHUT-CLI-Portable-x64.exe" $irnixExeStage
  $hasAgyExe = Download-VerifiedAsset "IRNIX-SHUT-AGY-Portable-x64.exe" $agyExeStage

  if ($hasIrnixExe -and $hasAgyExe) {
    Copy-Item -LiteralPath $irnixExeStage -Destination (Join-Path $BinDir "irnix.exe") -Force
    Copy-Item -LiteralPath $agyExeStage -Destination (Join-Path $BinDir "agy.exe") -Force
    Set-Content -LiteralPath (Join-Path $BinDir "agy.cmd") -Value "@echo off`r`n`"%~dp0agy.exe`" %*`r`n" -Encoding ASCII
    Set-Content -LiteralPath (Join-Path $BinDir "irnix.ps1") -Value "& `"`$PSScriptRoot\irnix.exe`" @args`r`nexit `$LASTEXITCODE" -Encoding UTF8
    Write-Step "Installed standalone Windows executables: irnix.exe and agy.exe (no Node.js dependency required)."
  } else {
    # Fallback to CLI ZIP bundle + verified portable Node.js runtime if release ships JS bundle
    $bundleStage = Join-Path $tempDir "IRNIX-SHUT-CLI-Bundle-1.0.0.zip"
    if (-not (Download-VerifiedAsset "IRNIX-SHUT-CLI-Bundle-1.0.0.zip" $bundleStage)) {
      Fail-Irnix "Neither CLI standalone EXEs nor CLI Bundle asset found in release '$tagName'."
    }
    $cliAppDir = Join-Path $InstallRoot "cli"
    New-Item -ItemType Directory -Force -Path $cliAppDir | Out-Null
    Expand-Archive -Path $bundleStage -DestinationPath $cliAppDir -Force

    $nodeExe = (Get-Command node.exe -ErrorAction SilentlyContinue | Select-Object -ExpandProperty Source -First 1)
    if (-not $nodeExe) {
      $RuntimeDir = Join-Path $InstallRoot "runtime"
      $nodeExe = Join-Path $RuntimeDir "node.exe"
      if (-not (Test-Path $nodeExe)) {
        $nodeVer = "v22.14.0"
        $nodeArch = "win-x64"
        $nodeFile = "node-$nodeVer-$nodeArch.zip"
        $sumsText = (Invoke-WebRequest -Uri "https://nodejs.org/dist/$nodeVer/SHASUMS256.txt" -UseBasicParsing -TimeoutSec 30).Content
        $matchLine = ($sumsText -split "\r?\n") | Where-Object { $_ -match "\s+$nodeFile$" } | Select-Object -First 1
        if (-not $matchLine) { Fail-Irnix "Unable to locate checksum for $nodeFile." }
        $expectedNodeSha = ($matchLine -split "\s+")[0].ToLowerInvariant()
        $nodeZip = Join-Path $tempDir $nodeFile
        Write-Step "Downloading verified Node.js $nodeVer portable runtime..."
        Invoke-WebRequest -Uri "https://nodejs.org/dist/$nodeVer/$nodeFile" -OutFile $nodeZip -UseBasicParsing -TimeoutSec 120
        $actualNodeSha = (Get-FileHash -Path $nodeZip -Algorithm SHA256).Hash.ToLowerInvariant()
        if ($actualNodeSha -ne $expectedNodeSha) { Fail-Irnix "Node.js SHA-256 verification failed." }
        $nodeExtract = Join-Path $tempDir "node-extract"
        Expand-Archive -Path $nodeZip -DestinationPath $nodeExtract -Force
        $inner = Get-ChildItem -Path $nodeExtract -Directory | Select-Object -First 1
        New-Item -ItemType Directory -Force -Path $RuntimeDir | Out-Null
        Copy-Item -Path (Join-Path $inner.FullName "*") -Destination $RuntimeDir -Recurse -Force
      }
    }
    $irnixJs = Join-Path $cliAppDir "dist\irnix.js"
    $agyJs = Join-Path $cliAppDir "dist\agy.js"
    Set-Content -Path (Join-Path $BinDir "irnix.cmd") -Value "@echo off`r`n`"$nodeExe`" `"$irnixJs`" %*`r`n" -Encoding ASCII
    Set-Content -Path (Join-Path $BinDir "agy.cmd") -Value "@echo off`r`n`"$nodeExe`" `"$agyJs`" %*`r`n" -Encoding ASCII
    Set-Content -Path (Join-Path $BinDir "irnix.ps1") -Value "& `"$nodeExe`" `"$irnixJs`" @args`r`nexit `$LASTEXITCODE" -Encoding UTF8
    Set-Content -Path (Join-Path $BinDir "agy.ps1") -Value "& `"$nodeExe`" `"$agyJs`" @args`r`nexit `$LASTEXITCODE" -Encoding UTF8
  }

  if ($InstallDesktop) {
    $desktopSetup = Join-Path $tempDir "IRNIX-SHUT-Setup-x64.exe"
    if (Download-VerifiedAsset "IRNIX-SHUT-Setup-x64.exe" $desktopSetup) {
      Write-Step "Launching verified Desktop installer (IRNIX-SHUT-Setup-x64.exe)..."
      Start-Process -FilePath $desktopSetup -Wait
    }
  }

  # Register global User PATH safely without duplicates
  $userPath = [Environment]::GetEnvironmentVariable("Path", "User")
  $segments = @()
  if ($userPath) { $segments = ($userPath -split ";") | Where-Object { $_.Trim() -ne "" } }
  if ($segments -notcontains $BinDir) {
    [Environment]::SetEnvironmentVariable("Path", (($segments + $BinDir) -join ";"), "User")
    Write-Step "Added $BinDir to User PATH."
  }
  if (($env:Path -split ";") -notcontains $BinDir) {
    $env:Path = "$BinDir;$env:Path"
  }

  try {
    Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
public class IrnixGhEnv {
  [DllImport("user32.dll", SetLastError = true, CharSet = CharSet.Auto)]
  public static extern IntPtr SendMessageTimeout(IntPtr hWnd, uint Msg, UIntPtr wParam, string lParam, uint fuFlags, uint uTimeout, out UIntPtr lpdwResult);
}
"@ -ErrorAction SilentlyContinue
    $res = [UIntPtr]::Zero
    [void][IrnixGhEnv]::SendMessageTimeout([IntPtr]0xffff, 0x001A, [UIntPtr]::Zero, "Environment", 2, 3000, [ref]$res)
  } catch {}

  # Preserve existing settings while recording GitHub release repo, activation endpoint & version
  $cfgPath = Join-Path $ConfigDir "config.json"
  $cfg = @{}
  if (Test-Path -LiteralPath $cfgPath) {
    try {
      $loaded = Get-Content -LiteralPath $cfgPath -Raw | ConvertFrom-Json
      foreach ($p in $loaded.PSObject.Properties) { $cfg[$p.Name] = $p.Value }
    } catch {}
  }
  if (-not $cfg.ContainsKey('model')) { $cfg['model'] = 'IRNIX CORE' }
  if (-not $cfg.ContainsKey('thinkingLevel')) { $cfg['thinkingLevel'] = 'High' }
  if (-not $cfg.ContainsKey('ollamaUrl')) { $cfg['ollamaUrl'] = 'http://localhost:11434' }
  if ($StudioUrl) { $cfg['studioUrl'] = $StudioUrl.TrimEnd('/') }
  elseif (-not $cfg.ContainsKey('studioUrl')) { $cfg['studioUrl'] = 'http://localhost:3000' }

  $resolvedActivation = if ($ActivationUrl) { $ActivationUrl.TrimEnd('/') } elseif ($cfg.ContainsKey('activationUrl')) { [string]$cfg['activationUrl'] } else { [string]$cfg['studioUrl'] }
  if ($resolvedActivation -notmatch '^https://' -and $resolvedActivation -notmatch '^http://(localhost|127\.0\.0\.1)(:\d+)?$') {
    Fail-Irnix "Activation server URL must use HTTPS for remote hosts (got: $resolvedActivation)."
  }
  $cfg['activationUrl'] = $resolvedActivation
  $cfg['githubRepo'] = "$GitHubOwner/$GitHubRepo"
  $cfg['installedVersion'] = $tagName
  $cfg | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $cfgPath -Encoding UTF8

  # Verification check
  $installedIrnix = if (Test-Path -LiteralPath (Join-Path $BinDir "irnix.exe")) { Join-Path $BinDir "irnix.exe" } else { Join-Path $BinDir "irnix.cmd" }
  $verOut = & "$installedIrnix" version
  if ($LASTEXITCODE -ne 0) {
    Fail-Irnix "Post-install verification ('irnix version') returned exit code $LASTEXITCODE."
  }

  Write-Host ""
  Write-Host "  IRNIX SHUT installed globally ($verOut · release $tagName)" -ForegroundColor Green
  Write-Host "  Global commands: 'irnix' (PowerShell) and 'agy' (CMD)" -ForegroundColor White
  Write-Host "  Next: Open PowerShell anywhere and run: irnix" -ForegroundColor Cyan
  Write-Host "        (Unregistered PCs activate once via CMD 'agy <SESSION-CODE>'; registered PCs launch directly.)" -ForegroundColor Gray
  Write-Host ""
} finally {
  if (Test-Path -LiteralPath $tempDir) {
    Remove-Item -LiteralPath $tempDir -Recurse -Force -ErrorAction SilentlyContinue
  }
}
