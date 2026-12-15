<#
.SYNOPSIS
    Packages a clean Windows GitHub Release zip + SHA-256 checksum for Tales of Destiny Reborn.
.DESCRIPTION
    Creates dist/TalesOfDestinyReborn-v<VERSION>-win64.zip and .sha256 containing
    the compiled runtime, modern WPF launcher, HD texture replacements, upscaler script,
    and configs — strictly excluding retail BIOS (SCPH1001.BIN), disc images, user saves,
    logs, upscaler binaries, and voice pack WAVs.
#>
[CmdletBinding()]
param()

$ErrorActionPreference = "Stop"
$ProgressPreference = "SilentlyContinue"
$Root = Split-Path -Parent (Split-Path -Parent $MyInvocation.MyCommand.Path)
$Ver = (Get-Content (Join-Path $Root "VERSION") -Raw).Trim()
$BuildDir = Join-Path $Root "build-release"
$DistDir = Join-Path $Root "dist"
New-Item -ItemType Directory -Path $DistDir -Force | Out-Null

$Exe = Join-Path $BuildDir "Tales_of_Destiny_Reborn.exe"
if (-not (Test-Path $Exe)) {
    throw "Executable not found: $Exe. Build Release first."
}

$Stage = Join-Path $DistDir "stage_v$Ver"
if (Test-Path $Stage) { Remove-Item $Stage -Recurse -Force }
New-Item -ItemType Directory -Path $Stage -Force | Out-Null

try {
    Copy-Item $Exe -Destination $Stage -Force
    foreach ($f in @("game.toml", "game_options.toml", "keybinds.ini", "SDL3.dll")) {
        $src = Join-Path $BuildDir $f
        if (Test-Path $src) { Copy-Item $src -Destination $Stage -Force }
    }
    $OpenBios = Join-Path $BuildDir "bios\openbios.bin"
    if (Test-Path $OpenBios) {
        New-Item -ItemType Directory -Path (Join-Path $Stage "bios") -Force | Out-Null
        Copy-Item $OpenBios -Destination (Join-Path $Stage "bios\openbios.bin") -Force
        $OpenBiosLic = Join-Path $BuildDir "bios\OpenBIOS.LICENSE"
        if (Test-Path $OpenBiosLic) { Copy-Item $OpenBiosLic -Destination (Join-Path $Stage "bios\OpenBIOS.LICENSE") -Force }
    }
    foreach ($f in @("VERSION", "updater.ps1", "Launch_Tales_of_Destiny_Reborn.bat")) {
        $src = Join-Path $Root $f
        if (Test-Path $src) { Copy-Item $src -Destination $Stage -Force }
    }
    $LauncherDir = Join-Path $Root "launcher"
    if (Test-Path $LauncherDir) {
        Copy-Item $LauncherDir -Destination (Join-Path $Stage "launcher") -Recurse -Force
    }
    $UpscalerScript = Join-Path $Root "hd_remaster\run_upscaler.ps1"
    if (Test-Path $UpscalerScript) {
        New-Item -ItemType Directory -Path (Join-Path $Stage "hd_remaster") -Force | Out-Null
        Copy-Item $UpscalerScript -Destination (Join-Path $Stage "hd_remaster\run_upscaler.ps1") -Force
    }
    $BundledMods = Join-Path $BuildDir "mods\bundled"
    if (Test-Path $BundledMods) {
        New-Item -ItemType Directory -Path (Join-Path $Stage "mods") -Force | Out-Null
        Copy-Item $BundledMods -Destination (Join-Path $Stage "mods\bundled") -Recurse -Force
    }
    $HdReps = Join-Path $BuildDir "mods\hd_textures\replacements"
    if (Test-Path $HdReps) {
        New-Item -ItemType Directory -Path (Join-Path $Stage "mods\hd_textures") -Force | Out-Null
        Copy-Item $HdReps -Destination (Join-Path $Stage "mods\hd_textures\replacements") -Recurse -Force
    }

    $ZipName = "TalesOfDestinyReborn-v$Ver-win64.zip"
    $ZipPath = Join-Path $DistDir $ZipName
    if (Test-Path $ZipPath) { Remove-Item $ZipPath -Force }
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    [IO.Compression.ZipFile]::CreateFromDirectory($Stage, $ZipPath, [IO.Compression.CompressionLevel]::Optimal, $false)

    $Hash = (Get-FileHash -Path $ZipPath -Algorithm SHA256).Hash.ToLowerInvariant()
    $ShaPath = "$ZipPath.sha256"
    Set-Content -Path $ShaPath -Value "$Hash  $ZipName" -Encoding ASCII

    Write-Host "Release packaged successfully:" -ForegroundColor Green
    Write-Host "  ZIP : $ZipPath ($([math]::Round((Get-Item $ZipPath).Length / 1MB, 2)) MB)"
    Write-Host "  SHA : $ShaPath"
    Write-Host ""
    Write-Host "Upload both files to a GitHub Release tagged 'v$Ver' on angelicrequiem/ToDRecomp." -ForegroundColor Cyan
} finally {
    if (Test-Path $Stage) { Remove-Item $Stage -Recurse -Force -ErrorAction SilentlyContinue }
}
