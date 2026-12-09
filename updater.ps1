<#
.SYNOPSIS
    GitHub Releases auto-updater for Tales of Destiny Reborn (angelicrequiem/ToDRecomp).
.DESCRIPTION
    Checks https://api.github.com/repos/angelicrequiem/ToDRecomp/releases/latest
    against the local VERSION file. If a newer release exists, prompts to download,
    verifies SHA-256 (when a .sha256 asset is present), safely closes the game if
    running, extracts updated files while preserving saves/BIOS/disc/mods/settings,
    updates VERSION, and optionally relaunches the game.
#>
[CmdletBinding()]
param(
    [string]$Repo = "angelicrequiem/ToDRecomp",
    [switch]$CheckOnly,
    [switch]$Auto,
    [switch]$Quiet,
    [switch]$Relaunch
)

$ErrorActionPreference = "Stop"
$ProgressPreference = "SilentlyContinue"
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

$Root = Split-Path -Parent $MyInvocation.MyCommand.Path
$VersionFile = Join-Path $Root "VERSION"
$BuildDir = Join-Path $Root "build-release"
$ExeName = "Tales_of_Destiny_Reborn"

function Parse-SemVer([string]$raw) {
    $clean = ($raw -replace '^[vV]', '').Trim()
    $base = ($clean -split '-')[0]
    $parts = $base -split '\.'
    $maj = if ($parts.Length -ge 1 -and $parts[0] -match '^\d+$') { [int]$parts[0] } else { 0 }
    $min = if ($parts.Length -ge 2 -and $parts[1] -match '^\d+$') { [int]$parts[1] } else { 0 }
    $pat = if ($parts.Length -ge 3 -and $parts[2] -match '^\d+$') { [int]$parts[2] } else { 0 }
    $isPre = $clean -match '-'
    return [pscustomobject]@{ Major = $maj; Minor = $min; Patch = $pat; IsPre = $isPre; Raw = $clean }
}

function Compare-SemVer($a, $b) {
    if ($a.Major -ne $b.Major) { return $a.Major.CompareTo($b.Major) }
    if ($a.Minor -ne $b.Minor) { return $a.Minor.CompareTo($b.Minor) }
    if ($a.Patch -ne $b.Patch) { return $a.Patch.CompareTo($b.Patch) }
    # Release beats pre-release of the same version (e.g. 0.1.0 > 0.1.0-dev)
    if ($a.IsPre -and -not $b.IsPre) { return -1 }
    if (-not $a.IsPre -and $b.IsPre) { return 1 }
    return 0
}

$localVerStr = if (Test-Path $VersionFile) { (Get-Content $VersionFile -Raw).Trim() } else { "0.0.0" }
$localVer = Parse-SemVer $localVerStr

if (-not $Quiet) {
    Write-Host "Tales of Destiny Reborn Updater" -ForegroundColor Cyan
    Write-Host "  Repository    : https://github.com/$Repo"
    Write-Host "  Local version : $localVerStr"
}

$apiUrl = "https://api.github.com/repos/$Repo/releases/latest"
$headers = @{ "User-Agent" = "ToDRecomp-Updater/1.0"; "Accept" = "application/vnd.github+json" }

try {
    $release = Invoke-RestMethod -Uri $apiUrl -Headers $headers -TimeoutSec 8
} catch {
    $status = $null
    if ($_.Exception.Response) {
        $status = [int]$_.Exception.Response.StatusCode
    }
    if (-not $Quiet) {
        if ($status -eq 404) {
            Write-Host "  No GitHub Releases published yet on $Repo." -ForegroundColor Yellow
        } else {
            Write-Host "  Could not reach GitHub Releases (offline or rate-limited): $($_.Exception.Message)" -ForegroundColor Yellow
        }
    }
    exit 0
}

$remoteTag = [string]$release.tag_name
$remoteVer = Parse-SemVer $remoteTag

if (-not $Quiet) {
    Write-Host "  Latest release: $remoteTag"
}

$cmp = Compare-SemVer $localVer $remoteVer
if ($cmp -ge 0) {
    if (-not $Quiet) {
        Write-Host "You are up to date!" -ForegroundColor Green
    }
    exit 0
}

Write-Host ""
Write-Host "Update available: $localVerStr -> $remoteTag" -ForegroundColor Green
if ($release.html_url) {
    Write-Host "Release notes: $($release.html_url)" -ForegroundColor Gray
}

if ($CheckOnly) {
    exit 10
}

$zipAsset = $release.assets | Where-Object { $_.name -match '\.zip$' -and $_.name -notmatch 'voice' } | Select-Object -First 1
if (-not $zipAsset) {
    Write-Host "No Windows .zip release asset found on $remoteTag. Visit $($release.html_url) to update manually." -ForegroundColor Yellow
    exit 1
}
$shaAsset = $release.assets | Where-Object { $_.name -match '\.sha256(\.txt)?$' } | Select-Object -First 1

if (-not $Auto) {
    $ans = Read-Host "Download and install $($zipAsset.name) ($([math]::Round($zipAsset.size / 1MB, 1)) MB)? [Y/n]"
    if ($ans -match '^[nN]') {
        Write-Host "Update skipped."
        exit 0
    }
}

$tmpDir = Join-Path ([IO.Path]::GetTempPath()) ("todrecomp_update_" + [guid]::NewGuid().ToString("N"))
New-Item -ItemType Directory -Path $tmpDir -Force | Out-Null
$zipPath = Join-Path $tmpDir $zipAsset.name

try {
    Write-Host "Downloading $($zipAsset.name)..." -ForegroundColor Cyan
    Invoke-WebRequest -Uri $zipAsset.browser_download_url -OutFile $zipPath -Headers $headers -UseBasicParsing

    if ($shaAsset) {
        $shaPath = Join-Path $tmpDir $shaAsset.name
        Invoke-WebRequest -Uri $shaAsset.browser_download_url -OutFile $shaPath -Headers $headers -UseBasicParsing
        $expectedHash = ((Get-Content $shaPath -Raw).Trim() -split '\s+')[0].ToLowerInvariant()
        $actualHash = (Get-FileHash -Path $zipPath -Algorithm SHA256).Hash.ToLowerInvariant()
        if ($expectedHash -and $actualHash -ne $expectedHash) {
            throw "SHA-256 mismatch! Expected $expectedHash, got $actualHash. Aborting update."
        }
        Write-Host "SHA-256 verified OK." -ForegroundColor Green
    }

    # Close running game cleanly before replacing files
    $running = Get-Process -Name $ExeName -ErrorAction SilentlyContinue
    if ($running) {
        Write-Host "Closing running $ExeName..." -ForegroundColor Yellow
        $running | ForEach-Object { $_.CloseMainWindow() | Out-Null }
        Start-Sleep -Seconds 2
        $still = Get-Process -Name $ExeName -ErrorAction SilentlyContinue
        if ($still) { $still | Stop-Process -Force }
        Start-Sleep -Milliseconds 500
    }

    $stageDir = Join-Path $tmpDir "extracted"
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    [IO.Compression.ZipFile]::ExtractToDirectory($zipPath, $stageDir)

    # Preserve user data: never overwrite disc/, bios/, saves/, tod_settings.toml, or voice_packs/
    $preserve = @("disc", "bios", "saves", "tod_settings.toml", "tod_voice.log", ".env")
    if (-not (Test-Path $BuildDir)) {
        New-Item -ItemType Directory -Path $BuildDir -Force | Out-Null
    }

    $rootItems = @("updater.ps1", "Launch_Tales_of_Destiny_Reborn.bat", "Launch_Tales_of_Destiny.bat", "Launch_Reborn_HD.bat", "launcher", "hd_remaster")
    Get-ChildItem -Path $stageDir -Force | ForEach-Object {
        if ($preserve -contains $_.Name) { return }
        if ($_.Name -eq "VERSION") {
            Copy-Item $_.FullName -Destination $VersionFile -Force
            return
        }
        if ($rootItems -contains $_.Name) {
            if ($_.PSIsContainer) {
                Copy-Item $_.FullName -Destination $Root -Recurse -Force
            } else {
                Copy-Item $_.FullName -Destination (Join-Path $Root $_.Name) -Force
            }
            return
        }
        $dest = Join-Path $BuildDir $_.Name
        if ($_.PSIsContainer) {
            Copy-Item $_.FullName -Destination $BuildDir -Recurse -Force
        } else {
            Copy-Item $_.FullName -Destination $dest -Force
        }
    }

    Set-Content -Path $VersionFile -Value ($remoteTag -replace '^[vV]', '') -NoNewline
    Write-Host "Updated successfully to $remoteTag!" -ForegroundColor Green

    if ($Relaunch) {
        $launcher = Join-Path $Root "Launch_Tales_of_Destiny_Reborn.bat"
        if (Test-Path $launcher) {
            Start-Process -FilePath $launcher
        }
    }
} finally {
    if (Test-Path $tmpDir) {
        Remove-Item -Path $tmpDir -Recurse -Force -ErrorAction SilentlyContinue
    }
}
