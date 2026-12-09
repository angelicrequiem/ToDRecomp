<#
.SYNOPSIS
    Local Vulkan GPU Batch Upscaler for Tales of Destiny Reborn HD Remaster.
.DESCRIPTION
    Upscales dumped textures & NPC sprites from build-release/mods/hd_textures/dumps
    into build-release/mods/hd_textures/replacements with separate quality/scale choices
    for 4-bit Sprites/UI (P4/STP4) vs 8-bit/16-bit Backgrounds/Portraits (P8/STP8/D15).

    Modes:
      original : Keep original 1997 PS1 pixels (removes old generated replacement on -Force)
      pixel_2x : 2x Crisp Nearest-Neighbor integer pixel scaling (zero AI smoothing)
      ai_2x    : 2x Subtle AI (realesr-animevideov3-x2)
      ai_3x    : 3x Balanced AI (realesr-animevideov3-x3)
      ai_4x    : 4x Crisp AI (realesr-animevideov3-x4)
      anime_4x : 4x Painterly Anime AI (realesrgan-x4plus-anime)

    Always protects hand-crafted custom art (such as the REBORN title logo).
#>
[CmdletBinding()]
param(
    [switch]$Force,
    [string]$SpriteMode = "",
    [string]$BgMode = ""
)

$ErrorActionPreference = "Stop"
$ProgressPreference = "SilentlyContinue"
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
Add-Type -AssemblyName System.IO.Compression.FileSystem
Add-Type -AssemblyName System.Drawing

$Root         = Split-Path -Parent (Split-Path -Parent $MyInvocation.MyCommand.Path)
$ToolsDir     = Join-Path $Root "hd_remaster\tools\realesrgan"
$ExePath      = Join-Path $ToolsDir "realesrgan-ncnn-vulkan.exe"
$DumpsDir     = Join-Path $Root "build-release\mods\hd_textures\dumps"
$RepsDir      = Join-Path $Root "build-release\mods\hd_textures\replacements"
$SettingsFile = Join-Path $Root "build-release\hd_upscaler.toml"

# Read defaults from tod_settings.toml if not explicitly passed
if ((-not $SpriteMode -or -not $BgMode) -and (Test-Path $SettingsFile)) {
    $sec = ""
    foreach ($raw in Get-Content $SettingsFile) {
        $line = ($raw -split '#')[0].Trim()
        if (-not $line) { continue }
        if ($line -match '^\[(.+)\]$') { $sec = $Matches[1].Trim(); continue }
        if ($sec -eq "hd_textures" -and $line -match '^([^=]+)=(.+)$') {
            $k = $Matches[1].Trim()
            $v = $Matches[2].Trim().Trim('"').ToLowerInvariant()
            if (-not $SpriteMode -and $k -eq "sprite_upscale_mode") { $SpriteMode = $v }
            if (-not $BgMode -and $k -eq "bg_upscale_mode") { $BgMode = $v }
        }
    }
}
if (-not $SpriteMode) { $SpriteMode = "ai_2x" }
if (-not $BgMode)     { $BgMode     = "anime_4x" }

New-Item -ItemType Directory -Path $ToolsDir -Force | Out-Null
New-Item -ItemType Directory -Path $RepsDir -Force | Out-Null

# Hand-crafted custom textures that must NEVER be overwritten or deleted
function Is-ProtectedTexture([string]$fileName) {
    return ($fileName -match 'BFE76E3D23C4AC1E')
}

# 4-bit CLUT textures (P4 / STP4) are character/NPC sprites, fonts, and icons
function Is-SpriteTexture([string]$fileName) {
    return ($fileName -match '^texupload-(ST)?P4-')
}

function Ensure-RealEsrgan {
    if (Test-Path $ExePath) { return }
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

function Invoke-NearestScale([string]$srcPath, [string]$dstPath, [int]$factor) {
    $src = [System.Drawing.Image]::FromFile($srcPath)
    try {
        $dst = New-Object System.Drawing.Bitmap ($src.Width * $factor), ($src.Height * $factor), ([System.Drawing.Imaging.PixelFormat]::Format32bppArgb)
        try {
            $g = [System.Drawing.Graphics]::FromImage($dst)
            try {
                $g.InterpolationMode = [System.Drawing.Drawing2D.InterpolationMode]::NearestNeighbor
                $g.PixelOffsetMode   = [System.Drawing.Drawing2D.PixelOffsetMode]::Half
                $g.CompositingMode   = [System.Drawing.Drawing2D.CompositingMode]::SourceCopy
                $g.DrawImage($src, 0, 0, $dst.Width, $dst.Height)
            } finally { $g.Dispose() }
            $dst.Save($dstPath, [System.Drawing.Imaging.ImageFormat]::Png)
        } finally { $dst.Dispose() }
    } finally { $src.Dispose() }
}

function Process-Batch([string]$label, [object[]]$files, [string]$mode) {
    if ($files.Count -eq 0) { return }
    Write-Host ""
    Write-Host "[$label] Mode: $mode  |  Files: $($files.Count)" -ForegroundColor Cyan

    if ($mode -eq "original") {
        $removed = 0
        if ($Force) {
            foreach ($f in $files) {
                $dst = Join-Path $RepsDir $f.Name
                if (Test-Path $dst) {
                    Remove-Item $dst -Force -ErrorAction SilentlyContinue
                    $removed++
                }
            }
            Write-Host "  Keeping original 1997 PS1 pixels (removed $removed old replacement(s))." -ForegroundColor Yellow
        } else {
            Write-Host "  Skipping $label (set to Original PS1 pixels)." -ForegroundColor Yellow
        }
        return
    }

    $todo = @()
    foreach ($f in $files) {
        $dst = Join-Path $RepsDir $f.Name
        if ($Force -or -not (Test-Path $dst)) { $todo += $f }
    }
    Write-Host "  Already present: $($files.Count - $todo.Count)  |  To process: $($todo.Count)"
    if ($todo.Count -eq 0) { return }

    if ($mode -eq "pixel_2x") {
        $done = 0
        foreach ($f in $todo) {
            Invoke-NearestScale $f.FullName (Join-Path $RepsDir $f.Name) 2
            $done++
        }
        Write-Host "  Crisp 2x Pixel-scaled $done file(s)." -ForegroundColor Green
        return
    }

    Ensure-RealEsrgan
    $modelSpec = switch ($mode) {
        "ai_2x"    { @{ Model = "realesr-animevideov3-x2"; Scale = 2 } }
        "ai_3x"    { @{ Model = "realesr-animevideov3-x3"; Scale = 3 } }
        "ai_4x"    { @{ Model = "realesr-animevideov3-x4"; Scale = 4 } }
        "anime_4x" { @{ Model = "realesrgan-x4plus-anime"; Scale = 4 } }
        default    { @{ Model = "realesr-animevideov3-x2"; Scale = 2 } }
    }

    $tmpRoot = Join-Path ([IO.Path]::GetTempPath()) ("tod_upscale_" + [guid]::NewGuid().ToString("N"))
    $tmpIn   = Join-Path $tmpRoot "in"
    $tmpOut  = Join-Path $tmpRoot "out"
    New-Item -ItemType Directory -Path $tmpIn -Force | Out-Null
    New-Item -ItemType Directory -Path $tmpOut -Force | Out-Null

    try {
        foreach ($f in $todo) {
            Copy-Item $f.FullName -Destination (Join-Path $tmpIn $f.Name) -Force
        }
        Write-Host "  Running Vulkan GPU ($($modelSpec.Model), $($modelSpec.Scale)x) on $($todo.Count) file(s)..." -ForegroundColor Cyan
        $modelsDir = Join-Path $ToolsDir "models"
        & $ExePath -i $tmpIn -o $tmpOut -s $modelSpec.Scale -n $modelSpec.Model -m $modelsDir -f png -j 2:4:2
        if ($LASTEXITCODE -ne 0) {
            throw "realesrgan-ncnn-vulkan failed with exit code $LASTEXITCODE"
        }
        $done = 0
        foreach ($f in $todo) {
            $gen = Join-Path $tmpOut $f.Name
            if (Test-Path $gen) {
                Copy-Item $gen -Destination (Join-Path $RepsDir $f.Name) -Force
                $done++
            }
        }
        Write-Host "  Upscaled $done / $($todo.Count) file(s) OK." -ForegroundColor Green
    } finally {
        if (Test-Path $tmpRoot) { Remove-Item $tmpRoot -Recurse -Force -ErrorAction SilentlyContinue }
    }
}

if (-not (Test-Path $DumpsDir)) {
    Write-Host "No dumps directory found yet ($DumpsDir)." -ForegroundColor Yellow
    Write-Host "Enable 'Dump Unseen Textures & NPC Sprites While Playing', play through areas, then run this upscaler."
    exit 0
}

$allDumps = Get-ChildItem -Path $DumpsDir -Filter "*.png" -File | Sort-Object Name
if ($allDumps.Count -eq 0) {
    Write-Host "No dumped PNGs found in $DumpsDir." -ForegroundColor Yellow
    exit 0
}

$sprites = @()
$bgs     = @()
foreach ($f in $allDumps) {
    if (Is-ProtectedTexture $f.Name) { continue }
    if (Is-SpriteTexture $f.Name) { $sprites += $f } else { $bgs += $f }
}

Write-Host "Tales of Destiny Reborn — GPU Batch Upscaler" -ForegroundColor Cyan
Write-Host "  Sprite / NPC Mode : $SpriteMode ($($sprites.Count) dumped)"
Write-Host "  Background Mode   : $BgMode ($($bgs.Count) dumped)"
if ($Force) { Write-Host "  Rebuild Mode      : ON (regenerating all non-protected textures)" -ForegroundColor Yellow }

Process-Batch "Sprites & NPCs (4-bit)" $sprites $SpriteMode
Process-Batch "Backgrounds & Portraits (8/16-bit)" $bgs $BgMode

Write-Host ""
Write-Host "All done! Output folder: $RepsDir" -ForegroundColor Green
