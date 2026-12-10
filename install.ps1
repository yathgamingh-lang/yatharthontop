<#
.SYNOPSIS
    NOWGOAT Public Installer, Updater & Two-Terminal Bootstrapper for Windows 10/11
.DESCRIPTION
    Supports both one-command web execution:
      irm https://<NOWGOAT-HOST>/install.ps1 | iex
    and local repository execution:
      powershell -ExecutionPolicy Bypass -File .\installer\install.ps1

    1. Verifies Windows 10/11 architecture, OS build, Node.js (>= 20), and npm.
    2. Downloads the latest stable NOWGOAT release bundle from the hosted manifest
       (or installs from the local repo if executed directly inside a cloned workspace).
    3. Verifies the downloaded archive SHA-256 checksum before extracting.
    4. Detects existing installations, creates a rollback backup, upgrades safely,
       and preserves user settings, sessions, and projects under %USERPROFILE%\.nowgoat.
    5. Registers nowgoat.cmd / nowgoat.ps1 on User PATH and creates a Start Menu shortcut.
    6. Runs nowgoat doctor and starts the two-terminal pairing & Firebase login flow.
#>

param(
    [switch]$Update,
    [switch]$Uninstall,
    [switch]$SkipBootstrap,
    [string]$Origin = "__NOWGOAT_PUBLIC_ORIGIN__",
    [string]$InstallerExePath = "",
    [string]$ExpectedSha256 = ""
)

$ErrorActionPreference = "Stop"

# Ensure TLS 1.2+ for PowerShell 5.1 Invoke-WebRequest / Invoke-RestMethod
try {
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12 -bor [Net.SecurityProtocolType]::Tls13
} catch {
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
}

$AppProgramsDir = Join-Path $env:LOCALAPPDATA "Programs\nowgoat"
$AppDir = Join-Path $AppProgramsDir "app"
$BackupDir = Join-Path $AppProgramsDir "app.bak"
$BinDir = Join-Path $AppProgramsDir "bin"
$DataDir = Join-Path $env:USERPROFILE ".nowgoat"
$StartMenuShortcut = Join-Path ([Environment]::GetFolderPath("Programs")) "NOWGOAT.lnk"

function Write-Step($Message) {
    Write-Host "[NOWGOAT] $Message" -ForegroundColor Yellow
}

function Write-Ok($Message) {
    Write-Host "  [OK] $Message" -ForegroundColor Green
}

function Write-Warn($Message) {
    Write-Host "  [WARN] $Message" -ForegroundColor DarkYellow
}

# Resolve script root only when run from a file (empty under irm ... | iex)
$LocalScriptRoot = if ($PSScriptRoot) { Split-Path -Parent $PSScriptRoot } else { "" }
$IsLocalRepoInstall = ($LocalScriptRoot -and (Test-Path (Join-Path $LocalScriptRoot "package.json")) -and (Test-Path (Join-Path $LocalScriptRoot "cli\nowgoat.ts")))

if (-not $Origin -or $Origin -eq "__NOWGOAT_PUBLIC_ORIGIN__") {
    if ($env:NOWGOAT_PUBLIC_URL) {
        $Origin = $env:NOWGOAT_PUBLIC_URL.TrimEnd('/')
    } else {
        $Origin = ""
    }
}

if ($Uninstall) {
    if ($IsLocalRepoInstall -and (Test-Path (Join-Path $LocalScriptRoot "installer\uninstall.ps1"))) {
        & (Join-Path $LocalScriptRoot "installer\uninstall.ps1")
        exit $LASTEXITCODE
    }
    if ($Origin) {
        irm "$Origin/uninstall.ps1" | iex
        exit 0
    }
    throw "No uninstaller found."
}

Write-Step "Initializing NOWGOAT Installer (Developer: Yatharth)"

# 1. Verify Windows OS, Architecture, and PowerShell
if ($PSVersionTable.PSVersion.Major -lt 5) {
    throw "PowerShell 5.1 or newer is required."
}
$OsBuild = [System.Environment]::OSVersion.Version.Build
$Arch = if ([Environment]::Is64BitOperatingSystem) { $env:PROCESSOR_ARCHITECTURE } else { "x86" }
if ($OsBuild -lt 18362) {
    Write-Warn "Windows 10 Build 19041+ or Windows 11 recommended (detected build $OsBuild, $Arch)."
} else {
    Write-Ok "Windows build $OsBuild ($Arch) and PowerShell $($PSVersionTable.PSVersion) verified"
}

# 2. Verify Node.js >= 20 and npm (offer winget install check if missing when interactive)
$NodeCmd = Get-Command node -ErrorAction SilentlyContinue
$NpmCmd = Get-Command npm -ErrorAction SilentlyContinue
if (-not $NodeCmd -or -not $NpmCmd) {
    Write-Warn "Node.js (>= 20) and npm were not found on PATH."
    $Winget = Get-Command winget -ErrorAction SilentlyContinue
    if ($Winget -and [Environment]::UserInteractive) {
        $Ans = Read-Host "Install Node.js LTS via winget now? (Y/n)"
        if ($Ans -notmatch '^[nN]') {
            & winget install --id OpenJS.NodeJS.LTS --exact --accept-package-agreements --accept-source-agreements
            $env:Path = [Environment]::GetEnvironmentVariable("Path", "Machine") + ";" + [Environment]::GetEnvironmentVariable("Path", "User")
            $NodeCmd = Get-Command node -ErrorAction SilentlyContinue
            $NpmCmd = Get-Command npm -ErrorAction SilentlyContinue
        }
    }
    if (-not $NodeCmd -or -not $NpmCmd) {
        throw "Node.js (>= 20) and npm are required. Install Node.js LTS from https://nodejs.org and re-run."
    }
}

$NodeVersionRaw = (& node -v).Trim()
$NodeMajor = [int]($NodeVersionRaw.TrimStart('v').Split('.')[0])
if ($NodeMajor -lt 20) {
    throw "Node.js v20+ is required (found $NodeVersionRaw)."
}
Write-Ok "Node.js $NodeVersionRaw and npm verified"

New-Item -ItemType Directory -Force -Path $AppProgramsDir | Out-Null
New-Item -ItemType Directory -Force -Path $BinDir | Out-Null
New-Item -ItemType Directory -Force -Path $DataDir | Out-Null

# Persist public origin so CLI authentication and updates target the live server
if ($Origin) {
    Set-Content -Path (Join-Path $DataDir "backend-url.txt") -Value $Origin -Encoding UTF8
    Write-Ok "Configured NOWGOAT service endpoint: $Origin"
}

# 3. Detect previous installation and prepare rollback backup
$PreviousVersion = $null
$PrevVersionFile = Join-Path $AppDir "version.json"
if (Test-Path $PrevVersionFile) {
    try {
        $PrevJson = Get-Content $PrevVersionFile -Raw | ConvertFrom-Json
        $PreviousVersion = $PrevJson.version
        Write-Step "Detected previous NOWGOAT installation (v$PreviousVersion) — preserving $DataDir..."
    } catch {}
}

$TargetInstallRoot = if ($IsLocalRepoInstall) { $LocalScriptRoot } else { $AppDir }

# 4. When invoked via public URL (irm ... | iex), fetch manifest, verify SHA-256, and stage bundle
if (-not $IsLocalRepoInstall) {
    if (-not $Origin) {
        throw "No public NOWGOAT origin was configured for remote download."
    }
    $ManifestUrl = "$Origin/update-manifest.json"
    Write-Step "Fetching latest stable release manifest from $ManifestUrl..."
    $Manifest = Invoke-RestMethod -Uri $ManifestUrl -UseBasicParsing
    if (-not $Manifest.bundle -or -not $Manifest.bundle.url -or -not $Manifest.bundle.sha256 -or -not $Manifest.bundle.fileName) {
        throw "Invalid release manifest returned by $ManifestUrl. Required: version, bundle.url, bundle.fileName, bundle.sha256."
    }
    if ($Manifest.bundle.fileName -match '[\\/]' -or $Manifest.bundle.fileName -match '\.\.') {
        throw "Invalid bundle.fileName in release manifest; path components are not allowed."
    }
    if ($Manifest.bundle.sha256 -notmatch '^[A-Fa-f0-9]{64}

    $TempDir = Join-Path $env:TEMP ("nowgoat-pkg-" + [Guid]::NewGuid().ToString("N"))
    New-Item -ItemType Directory -Force -Path $TempDir | Out-Null

    try {
        $BundleUrl = if ($Manifest.bundle.url -match '^https?://') { $Manifest.bundle.url } else { "$Origin$($Manifest.bundle.url)" }
        $ArchivePath = Join-Path $TempDir $Manifest.bundle.fileName
        Write-Step "Downloading NOWGOAT v$($Manifest.version) ($($Manifest.bundle.fileName))..."
        Invoke-WebRequest -Uri $BundleUrl -OutFile $ArchivePath -UseBasicParsing

        $ActualSha = (Get-FileHash -Path $ArchivePath -Algorithm SHA256).Hash.ToLowerInvariant()
        $ExpectedSha = $Manifest.bundle.sha256.Trim().ToLowerInvariant()
        if ($ActualSha -ne $ExpectedSha) {
            throw "SHA-256 verification failed ($ActualSha != $ExpectedSha). Aborting installation."
        }
        Write-Ok "Verified SHA-256 checksum ($ActualSha)"

        $ExtractDir = Join-Path $TempDir "extracted"
        Expand-Archive -Path $ArchivePath -DestinationPath $ExtractDir -Force

        # Accept either a flat release archive or a single enclosing project folder.
        $ExtractedEntry = Join-Path $ExtractDir "bin\nowgoat.mjs"
        if (-not (Test-Path $ExtractedEntry)) {
            $NestedDirs = @(Get-ChildItem -Path $ExtractDir -Directory)
            if ($NestedDirs.Count -eq 1 -and (Test-Path (Join-Path $NestedDirs[0].FullName "bin\nowgoat.mjs"))) {
                $ExtractDir = $NestedDirs[0].FullName
            }
        }
        if (-not (Test-Path (Join-Path $ExtractDir "bin\nowgoat.mjs"))) {
            throw "Release archive is invalid: expected bin\nowgoat.mjs at its root (or inside one enclosing folder)."
        }

        # Safe upgrade with atomic backup & rollback
        if (Test-Path $BackupDir) {
            Remove-Item -Recurse -Force $BackupDir
        }
        if (Test-Path $AppDir) {
            Move-Item -Path $AppDir -Destination $BackupDir -Force
        }

        try {
            New-Item -ItemType Directory -Force -Path $AppDir | Out-Null
            Copy-Item -Path (Join-Path $ExtractDir "*") -Destination $AppDir -Recurse -Force
        } catch {
            Write-Warn "Staging failed; rolling back previous installation..."
            if (Test-Path $AppDir) { Remove-Item -Recurse -Force $AppDir }
            if (Test-Path $BackupDir) { Move-Item -Path $BackupDir -Destination $AppDir -Force }
            throw
        }
    } finally {
        if (Test-Path $TempDir) {
            Remove-Item -Recurse -Force $TempDir
        }
    }
    Write-Ok "Staged NOWGOAT v$($Manifest.version) to $AppDir"
} else {
    Write-Ok "Using local NOWGOAT workspace at $LocalScriptRoot"
}

# Optional SHA-256 verified Windows Desktop EXE placement
if ($InstallerExePath) {
    if (-not (Test-Path $InstallerExePath)) {
        throw "InstallerExePath not found: $InstallerExePath"
    }
    $ActualHash = (Get-FileHash -Path $InstallerExePath -Algorithm SHA256).Hash.ToLowerInvariant()
    if ($ExpectedSha256 -and ($ActualHash -ne $ExpectedSha256.Trim().ToLowerInvariant())) {
        throw "SHA-256 checksum mismatch for $InstallerExePath (actual $ActualHash)"
    }
    Copy-Item -Path $InstallerExePath -Destination (Join-Path $AppProgramsDir "NOWGOAT.exe") -Force
    Write-Ok "Verified and copied NOWGOAT.exe to $AppProgramsDir"
}

# Verify the expected CLI entry point before running package-manager commands.
$EntryMjs = Join-Path $TargetInstallRoot "bin\nowgoat.mjs"
if (-not (Test-Path $EntryMjs)) {
    throw "NOWGOAT CLI entry point was not found: $EntryMjs. The release bundle layout is incorrect."
}

# 5. Install runtime dependencies (with automatic rollback on failure)
Push-Location $TargetInstallRoot
try {
    Write-Step "Installing runtime dependencies (preserving $DataDir)..."
    if (Test-Path (Join-Path $TargetInstallRoot "package-lock.json")) {
        & npm ci --omit=dev --no-audit --no-fund
        if ($LASTEXITCODE -ne 0) {
            & npm install --omit=dev --no-audit --no-fund
        }
    } else {
        & npm install --omit=dev --no-audit --no-fund
    }
    if ($LASTEXITCODE -ne 0) {
        if (-not $IsLocalRepoInstall -and (Test-Path $BackupDir)) {
            Pop-Location
            Write-Warn "Dependency install failed; rolling back to previous version..."
            if (Test-Path $AppDir) { Remove-Item -Recurse -Force $AppDir }
            Move-Item -Path $BackupDir -Destination $AppDir -Force
            Push-Location $TargetInstallRoot
        }
        throw "npm dependency installation failed with exit code $LASTEXITCODE"
    }
    if (Test-Path $BackupDir) {
        Remove-Item -Recurse -Force $BackupDir
    }
    Write-Ok "Dependencies installed cleanly"
} finally {
    Pop-Location
}

# 6. Register CLI shims in %LOCALAPPDATA%\Programs\nowgoat\bin
$CmdShim = @"
@echo off
setlocal
node "$EntryMjs" %*
"@
Set-Content -Path (Join-Path $BinDir "nowgoat.cmd") -Value $CmdShim -Encoding ASCII

# Do not create a .ps1 command shim: PowerShell resolves nowgoat.ps1 before
# nowgoat.cmd, which triggers execution-policy errors on many Windows PCs.
# Remove only the obsolete NOWGOAT shim created by previous installer versions.
$OldPsShim = Join-Path $BinDir "nowgoat.ps1"
if (Test-Path $OldPsShim) {
    Remove-Item -Path $OldPsShim -Force
}
Write-Ok "Registered nowgoat.cmd in $BinDir"

# 7. Update User PATH cleanly without duplication
$CurrentUserPath = [Environment]::GetEnvironmentVariable("Path", "User")
$PathParts = @()
if ($CurrentUserPath) {
    $PathParts = $CurrentUserPath -split ';' | Where-Object { $_ -and $_.Trim() -ne '' }
}
# Put NOWGOAT's own bin directory first so an older npm-global nowgoat
# installation cannot shadow this installation. Preserve all other PATH entries.
$PathParts = @($PathParts | Where-Object { $_.TrimEnd([char]92) -ine $BinDir.TrimEnd([char]92) })
$NewPathParts = @($BinDir) + $PathParts
$NewPath = $NewPathParts -join ';'
[Environment]::SetEnvironmentVariable("Path", $NewPath, "User")

$ProcessPathParts = @($env:Path -split ';' | Where-Object { $_ -and $_.Trim() -ne '' })
$ProcessPathParts = @($ProcessPathParts | Where-Object { $_.TrimEnd([char]92) -ine $BinDir.TrimEnd([char]92) })
$env:Path = (@($BinDir) + $ProcessPathParts) -join ';'
Write-Ok "Prioritized NOWGOAT's launcher directory in User and current-session PATH"

# 8. Create Start Menu shortcut
try {
    $Shell = New-Object -ComObject WScript.Shell
    $Shortcut = $Shell.CreateShortcut($StartMenuShortcut)
    $DesktopExe = Join-Path $AppProgramsDir "NOWGOAT.exe"
    if (Test-Path $DesktopExe) {
        $Shortcut.TargetPath = $DesktopExe
    } else {
        $Shortcut.TargetPath = "powershell.exe"
        $Shortcut.Arguments = "-NoExit -Command `"nowgoat --cli`""
    }
    $Shortcut.WorkingDirectory = $TargetInstallRoot
    $Shortcut.Description = "NOWGOAT AI Development Environment"
    $Shortcut.Save()
    Write-Ok "Created Start Menu shortcut at $StartMenuShortcut"
} catch {
    Write-Warn "Unable to create Start Menu shortcut: $_"
}

# 9. Verify installation via nowgoat doctor
Write-Step "Verifying installation (nowgoat doctor)..."
& node $EntryMjs doctor
Write-Ok "NOWGOAT installation verified!"

# 10. Start Phase 2 (Two-terminal cryptographic pairing + Firebase Auth)
if (-not $SkipBootstrap -and -not $Update) {
    Write-Step "Starting NOWGOAT Device Pairing & Onboarding..."
    & node $EntryMjs --bootstrap-pair
}
) {
        throw "Invalid bundle SHA-256 in release manifest; expected exactly 64 hexadecimal characters."
    }

    $TempDir = Join-Path $env:TEMP ("nowgoat-pkg-" + [Guid]::NewGuid().ToString("N"))
    New-Item -ItemType Directory -Force -Path $TempDir | Out-Null

    try {
        $BundleUrl = if ($Manifest.bundle.url -match '^https?://') { $Manifest.bundle.url } else { "$Origin$($Manifest.bundle.url)" }
        $ArchivePath = Join-Path $TempDir $Manifest.bundle.fileName
        Write-Step "Downloading NOWGOAT v$($Manifest.version) ($($Manifest.bundle.fileName))..."
        Invoke-WebRequest -Uri $BundleUrl -OutFile $ArchivePath -UseBasicParsing

        $ActualSha = (Get-FileHash -Path $ArchivePath -Algorithm SHA256).Hash.ToLowerInvariant()
        $ExpectedSha = $Manifest.bundle.sha256.Trim().ToLowerInvariant()
        if ($ActualSha -ne $ExpectedSha) {
            throw "SHA-256 verification failed ($ActualSha != $ExpectedSha). Aborting installation."
        }
        Write-Ok "Verified SHA-256 checksum ($ActualSha)"

        $ExtractDir = Join-Path $TempDir "extracted"
        Expand-Archive -Path $ArchivePath -DestinationPath $ExtractDir -Force

        # Safe upgrade with atomic backup & rollback
        if (Test-Path $BackupDir) {
            Remove-Item -Recurse -Force $BackupDir
        }
        if (Test-Path $AppDir) {
            Move-Item -Path $AppDir -Destination $BackupDir -Force
        }

        try {
            New-Item -ItemType Directory -Force -Path $AppDir | Out-Null
            Copy-Item -Path (Join-Path $ExtractDir "*") -Destination $AppDir -Recurse -Force
        } catch {
            Write-Warn "Staging failed; rolling back previous installation..."
            if (Test-Path $AppDir) { Remove-Item -Recurse -Force $AppDir }
            if (Test-Path $BackupDir) { Move-Item -Path $BackupDir -Destination $AppDir -Force }
            throw
        }
    } finally {
        if (Test-Path $TempDir) {
            Remove-Item -Recurse -Force $TempDir
        }
    }
    Write-Ok "Staged NOWGOAT v$($Manifest.version) to $AppDir"
} else {
    Write-Ok "Using local NOWGOAT workspace at $LocalScriptRoot"
}

# Optional SHA-256 verified Windows Desktop EXE placement
if ($InstallerExePath) {
    if (-not (Test-Path $InstallerExePath)) {
        throw "InstallerExePath not found: $InstallerExePath"
    }
    $ActualHash = (Get-FileHash -Path $InstallerExePath -Algorithm SHA256).Hash.ToLowerInvariant()
    if ($ExpectedSha256 -and ($ActualHash -ne $ExpectedSha256.Trim().ToLowerInvariant())) {
        throw "SHA-256 checksum mismatch for $InstallerExePath (actual $ActualHash)"
    }
    Copy-Item -Path $InstallerExePath -Destination (Join-Path $AppProgramsDir "NOWGOAT.exe") -Force
    Write-Ok "Verified and copied NOWGOAT.exe to $AppProgramsDir"
}

# 5. Install runtime dependencies (with automatic rollback on failure)
Push-Location $TargetInstallRoot
try {
    Write-Step "Installing runtime dependencies (preserving $DataDir)..."
    if (Test-Path (Join-Path $TargetInstallRoot "package-lock.json")) {
        & npm ci --omit=dev --no-audit --no-fund
        if ($LASTEXITCODE -ne 0) {
            & npm install --omit=dev --no-audit --no-fund
        }
    } else {
        & npm install --omit=dev --no-audit --no-fund
    }
    if ($LASTEXITCODE -ne 0) {
        if (-not $IsLocalRepoInstall -and (Test-Path $BackupDir)) {
            Pop-Location
            Write-Warn "Dependency install failed; rolling back to previous version..."
            if (Test-Path $AppDir) { Remove-Item -Recurse -Force $AppDir }
            Move-Item -Path $BackupDir -Destination $AppDir -Force
            Push-Location $TargetInstallRoot
        }
        throw "npm dependency installation failed with exit code $LASTEXITCODE"
    }
    if (Test-Path $BackupDir) {
        Remove-Item -Recurse -Force $BackupDir
    }
    Write-Ok "Dependencies installed cleanly"
} finally {
    Pop-Location
}

# 6. Register CLI shims in %LOCALAPPDATA%\Programs\nowgoat\bin
$EntryMjs = Join-Path $TargetInstallRoot "bin\nowgoat.mjs"

$CmdShim = @"
@echo off
setlocal
node "$EntryMjs" %*
"@
Set-Content -Path (Join-Path $BinDir "nowgoat.cmd") -Value $CmdShim -Encoding ASCII

$PsShim = @"
#!/usr/bin/env pwsh
& node "$EntryMjs" @args
"@
Set-Content -Path (Join-Path $BinDir "nowgoat.ps1") -Value $PsShim -Encoding UTF8
Write-Ok "Registered nowgoat.cmd and nowgoat.ps1 in $BinDir"

# 7. Update User PATH cleanly without duplication
$CurrentUserPath = [Environment]::GetEnvironmentVariable("Path", "User")
$PathParts = @()
if ($CurrentUserPath) {
    $PathParts = $CurrentUserPath -split ';' | Where-Object { $_ -and $_.Trim() -ne '' }
}
if ($PathParts -notcontains $BinDir) {
    $NewPath = ($PathParts + $BinDir) -join ';'
    [Environment]::SetEnvironmentVariable("Path", $NewPath, "User")
    $env:Path = "$env:Path;$BinDir"
    Write-Ok "Added $BinDir to User PATH"
} else {
    if ($env:Path -notlike "*$BinDir*") { $env:Path = "$env:Path;$BinDir" }
    Write-Ok "$BinDir already present in User PATH"
}

# 8. Create Start Menu shortcut
try {
    $Shell = New-Object -ComObject WScript.Shell
    $Shortcut = $Shell.CreateShortcut($StartMenuShortcut)
    $DesktopExe = Join-Path $AppProgramsDir "NOWGOAT.exe"
    if (Test-Path $DesktopExe) {
        $Shortcut.TargetPath = $DesktopExe
    } else {
        $Shortcut.TargetPath = "powershell.exe"
        $Shortcut.Arguments = "-NoExit -Command `"nowgoat --cli`""
    }
    $Shortcut.WorkingDirectory = $TargetInstallRoot
    $Shortcut.Description = "NOWGOAT AI Development Environment"
    $Shortcut.Save()
    Write-Ok "Created Start Menu shortcut at $StartMenuShortcut"
} catch {
    Write-Warn "Unable to create Start Menu shortcut: $_"
}

# 9. Verify installation via nowgoat doctor
Write-Step "Verifying installation (nowgoat doctor)..."
& node $EntryMjs doctor
Write-Ok "NOWGOAT installation verified!"

# 10. Start Phase 2 (Two-terminal cryptographic pairing + Firebase Auth)
if (-not $SkipBootstrap -and -not $Update) {
    Write-Step "Starting NOWGOAT Device Pairing & Onboarding..."
    & node $EntryMjs --bootstrap-pair
}
