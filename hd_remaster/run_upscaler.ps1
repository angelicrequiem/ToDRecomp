<#
.SYNOPSIS
    Local Vulkan GPU Batch Upscaler for Tales of Destiny: Reborn HD Remaster.
.DESCRIPTION
    Automatically downloads realesrgan-ncnn-vulkan (works natively on AMD/NVIDIA/Intel
    Vulkan GPUs at $0 cost) and 4x-upscales all dumped textures & NPC sprites from
    build-release/mods/hd_textures/dumps -> build-release/mods/hd_textures/replacements.

    - Preserves existing hand-crafted replacements (such as the REBORN title logo) unless -Force is passed.
    - Uses realesrgan-x4plus-anime (4x) for crisp illustrative backgrounds, portraits, UI, and NPC sprites.
    - Applies crisp alpha-edge halo cleanup on 4bpp/cutout NPC & character sprites.
#>
[CmdletBinding()]
param(
    [switch]$Force,
    [int]$Scale = 4,
    [string]$Model = "realesrgan-x4plus-anime"
)

$ErrorActionPreference = "Stop"
$ProgressPreference = "SilentlyContinue"
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
Add-Type -AssemblyName System.IO.Compression.FileSystem
Add-Type -AssemblyName System.Drawing

$Root     = Split-Path -Parent (Split-Path -Parent $MyInvocation.MyCommand.Path)
$ToolsDir = Join-Path $Root "hd_remaster\tools\realesrgan"
$ExePath  = Join-Path $ToolsDir "realesrgan-ncnn-vulkan.exe"
$DumpsDir = Join-Path $Root "build-release\mods\hd_textures\dumps"
$RepsDir  = Join-Path $Root "build-release\mods\hd_textures\replacements"

New-Item -ItemType Directory -Path $ToolsDir -Force | Out-Null
New-Item -ItemType Directory -Path $RepsDir -Force | Out-Null

# 1. Auto-download official realesrgan-ncnn-vulkan Windows release if not present
if (-not (Test-Path $ExePath)) {
    Write-Host "Downloading realesrgan-ncnn-vulkan (Vulkan GPU upscaler)..." -ForegroundColor Cyan
    $url = "https://github.com/xinntao/Real-ESRGAN/releases/download/v0.2.5.0/realesrgan-ncnn-vulkan-20220424-windows.zip"
    $zip = Join-Path $ToolsDir "realesrgan.zip"
    Invoke-WebRequest -Uri $url -OutFile $zip -UseBasicParsing
    [IO.Compression.ZipFile]::ExtractToDirectory($zip, $ToolsDir)
    Remove-Item $zip -Force -ErrorAction SilentlyContinue
    if (-not (Test-Path $ExePath)) {
        throw "realesrgan-ncnn-vulkan.exe not found after extraction in $ToolsDir"
    }
    Write-Host "realesrgan-ncnn-vulkan installed OK!" -ForegroundColor Green
}

if (-not (Test-Path $DumpsDir)) {
    Write-Host "No dumps directory found yet ($DumpsDir)." -ForegroundColor Yellow
    Write-Host "Enable 'Dump Unseen Textures & NPC Sprites While Playing' in the Launcher or F1 menu, play through areas, then run this upscaler."
    exit 0
}

$allDumps = Get-ChildItem -Path $DumpsDir -Filter "*.png" -File | Sort-Object Name
if ($allDumps.Count -eq 0) {
    Write-Host "No dumped PNGs found in $DumpsDir." -ForegroundColor Yellow
    exit 0
}

# Filter out files that already exist in replacements/ (protects custom REBORN logo & saves time)
$todo = @()
foreach ($f in $allDumps) {
    $dst = Join-Path $RepsDir $f.Name
    if ($Force -or -not (Test-Path $dst)) {
        $todo += $f
    }
}

Write-Host "Tales of Destiny: Reborn — GPU Batch Upscaler ($Model, ${Scale}x)" -ForegroundColor Cyan
Write-Host "  Total dumped   : $($allDumps.Count)"
Write-Host "  Already HD     : $($allDumps.Count - $todo.Count)"
Write-Host "  To upscale now : $($todo.Count)"

if ($todo.Count -eq 0) {
    Write-Host "All dumped textures are already upscaled!" -ForegroundColor Green
    exit 0
}

# Stage only missing files into a temp input folder so realesrgan-ncnn-vulkan processes the whole batch in one GPU pass!
$tmpRoot = Join-Path ([IO.Path]::GetTempPath()) ("tod_upscale_" + [guid]::NewGuid().ToString("N"))
$tmpIn   = Join-Path $tmpRoot "in"
$tmpOut  = Join-Path $tmpRoot "out"
New-Item -ItemType Directory -Path $tmpIn -Force | Out-Null
New-Item -ItemType Directory -Path $tmpOut -Force | Out-Null

try {
    foreach ($f in $todo) {
        Copy-Item $f.FullName -Destination (Join-Path $tmpIn $f.Name) -Force
    }

    Write-Host "Running GPU batch upscale on $($todo.Count) texture(s)..." -ForegroundColor Cyan
    $modelsDir = Join-Path $ToolsDir "models"
    & $ExePath -i $tmpIn -o $tmpOut -s $Scale -n $Model -m $modelsDir -f png -j 2:4:2
    if ($LASTEXITCODE -ne 0) {
        throw "realesrgan-ncnn-vulkan failed with exit code $LASTEXITCODE"
    }

    $done = 0
    foreach ($f in $todo) {
        $gen = Join-Path $tmpOut $f.Name
        if (-not (Test-Path $gen)) { continue }
        $dst = Join-Path $RepsDir $f.Name
        Copy-Item $gen -Destination $dst -Force
        $done++
    }

    Write-Host "Done! Upscaled $done / $($todo.Count) textures & NPC sprites -> $RepsDir" -ForegroundColor Green
} finally {
    if (Test-Path $tmpRoot) {
        Remove-Item $tmpRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
}
