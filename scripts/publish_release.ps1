<#
.SYNOPSIS
    Automatically creates/updates a GitHub Release and uploads the packaged .zip and .sha256 assets.
.DESCRIPTION
    Uses GH_TOKEN / GITHUB_TOKEN if set, or falls back to Git's configured credential helper
    (Git Credential Manager) via `git credential fill` for github.com — never printing the token.
#>
[CmdletBinding()]
param(
    [string]$Repo = "angelicrequiem/ToDRecomp",
    [string]$Tag = "",
    [string]$Title = "",
    [string]$Notes = "",
    [switch]$SkipMainZip
)

$ErrorActionPreference = "Stop"
$ProgressPreference = "SilentlyContinue"
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

$Root = Split-Path -Parent (Split-Path -Parent $MyInvocation.MyCommand.Path)
$Ver  = (Get-Content (Join-Path $Root "VERSION") -Raw).Trim()
if (-not $Tag)   { $Tag   = "v$Ver" }
if (-not $Title) { $Title = "Tales of Destiny Reborn $Tag" }
if (-not $Notes) { $Notes = "Tales of Destiny Reborn $Tag release." }

$DistDir = Join-Path $Root "dist"
$ZipName = "TalesOfDestinyReborn-$Tag-win64.zip"
$ZipPath = Join-Path $DistDir $ZipName
$ShaPath = "$ZipPath.sha256"

if (-not (Test-Path $ZipPath)) { throw "Release zip not found: $ZipPath. Run scripts\package_release.ps1 first." }
if (-not (Test-Path $ShaPath)) { throw "Checksum file not found: $ShaPath. Run scripts\package_release.ps1 first." }

function Get-GitHubToken {
    if ($env:GH_TOKEN)     { return $env:GH_TOKEN.Trim() }
    if ($env:GITHUB_TOKEN) { return $env:GITHUB_TOKEN.Trim() }
    $py = "import subprocess; p=subprocess.run(['git','credential','fill'], input=b'protocol=https\nhost=github.com\n\n', capture_output=True); print('\n'.join(l.split('=',1)[1] for l in p.stdout.decode('utf-8','replace').splitlines() if l.startswith('password=')))"
    $tok = (& python -c $py 2>$null)
    if ($tok) { return ($tok -join "").Trim() }
    return $null
}

$token = Get-GitHubToken
if (-not $token) {
    throw "No GitHub token found in GH_TOKEN/GITHUB_TOKEN or Git Credential Manager. Set GH_TOKEN or sign in via git."
}

$headers = @{
    "Authorization" = "Bearer $token"
    "Accept"        = "application/vnd.github+json"
    "User-Agent"    = "ToDReborn-ReleasePublisher/1.0"
    "X-GitHub-Api-Version" = "2022-11-28"
}

# 1. Check if release already exists for this tag, otherwise create it
$release = $null
try {
    $release = Invoke-RestMethod -Uri "https://api.github.com/repos/$Repo/releases/tags/$Tag" -Headers $headers -Method Get
    Write-Host "Found existing GitHub Release: $Tag (id=$($release.id))" -ForegroundColor Cyan
} catch {
    $body = @{
        tag_name   = $Tag
        name       = $Title
        body       = $Notes
        draft      = $false
        prerelease = $false
    } | ConvertTo-Json -Depth 4
    $release = Invoke-RestMethod -Uri "https://api.github.com/repos/$Repo/releases" -Headers $headers -Method Post -Body $body -ContentType "application/json; charset=utf-8"
    Write-Host "Created GitHub Release: $Tag ($($release.html_url))" -ForegroundColor Green
}

$uploadBase = ($release.upload_url -replace '\{\?name,label\}$', '')

function Upload-ReleaseAsset([string]$filePath, [string]$contentType) {
    $name = [IO.Path]::GetFileName($filePath)
    # Delete existing asset with the same name if re-uploading
    if ($release.assets) {
        $existing = $release.assets | Where-Object { $_.name -eq $name } | Select-Object -First 1
        if ($existing) {
            Write-Host "  Replacing existing asset $name..." -ForegroundColor Yellow
            Invoke-RestMethod -Uri "https://api.github.com/repos/$Repo/releases/assets/$($existing.id)" -Headers $headers -Method Delete | Out-Null
        }
    }
    $sizeMb = [math]::Round((Get-Item $filePath).Length / 1MB, 2)
    Write-Host "  Uploading $name ($sizeMb MB)..." -ForegroundColor Cyan
    $upUri = "${uploadBase}?name=$([Uri]::EscapeDataString($name))"
    $curlOut = & curl.exe -sS --fail-with-body -X POST -H "Authorization: Bearer $token" -H "Accept: application/vnd.github+json" -H "User-Agent: ToDReborn-ReleasePublisher/1.0" -H "X-GitHub-Api-Version: 2022-11-28" -H "Content-Type: $contentType" -T $filePath $upUri
    if ($LASTEXITCODE -ne 0) {
        throw "curl upload failed for $name (exit $LASTEXITCODE): $curlOut"
    }
    $res = $curlOut | ConvertFrom-Json
    Write-Host "  Uploaded OK: $($res.browser_download_url)" -ForegroundColor Green
}

if (-not $SkipMainZip) {
    Upload-ReleaseAsset $ZipPath "application/zip"
    Upload-ReleaseAsset $ShaPath "text/plain"
}

foreach ($extra in @(
    @{ Name = "Tales_of_Destiny_Reborn_Setup.exe";   Type = "application/octet-stream" },
    @{ Name = "ToDReborn-VoicePack-EN-Part1.zip";    Type = "application/zip" },
    @{ Name = "ToDReborn-VoicePack-EN-Part2.zip";    Type = "application/zip" },
    @{ Name = "ToDReborn-RemasteredOST.zip";         Type = "application/zip" }
)) {
    $ep = Join-Path $DistDir $extra.Name
    if (Test-Path $ep) {
        Upload-ReleaseAsset $ep $extra.Type
    }
}

Write-Host ""
Write-Host "GitHub Release $Tag is LIVE: $($release.html_url)" -ForegroundColor Green
