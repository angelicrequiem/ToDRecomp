<#
.SYNOPSIS
    Builds the standalone Tales_of_Destiny_Reborn_Setup.exe Web Installer with embedded PS1 cover art.
#>
[CmdletBinding()]
param()

$ErrorActionPreference = "Stop"
$Root = Split-Path -Parent (Split-Path -Parent $MyInvocation.MyCommand.Path)
$Src  = Join-Path $Root "installer\TalesOfDestinyRebornSetup.cs"
$Cover = Join-Path $Root "assets\boxart.png"
if (-not (Test-Path $Cover)) { $Cover = Join-Path $Root "launcher_assets\img\boxart.png" }
$Icon  = Join-Path $Root "assets\tod_reborn.ico"
$OpenBios = Join-Path $Root "build-release\bios\openbios.bin"
$OpenBiosLic = Join-Path $Root "build-release\bios\OpenBIOS.LICENSE"
$DistDir = Join-Path $Root "dist"
$OutExe  = Join-Path $DistDir "Tales_of_Destiny_Reborn_Setup.exe"

if (-not (Test-Path $Cover)) { throw "Cover art not found: $Cover" }
if (-not (Test-Path $OpenBios)) { throw "OpenBIOS not found: $OpenBios" }
New-Item -ItemType Directory -Path $DistDir -Force | Out-Null

$FxDir  = "C:\Windows\Microsoft.NET\Framework64\v4.0.30319"
$Csc    = Join-Path $FxDir "csc.exe"
$WpfDir = Join-Path $FxDir "WPF"

if (-not (Test-Path $Csc)) { throw ".NET Framework csc.exe not found at $Csc" }

$args = @(
    "/nologo",
    "/target:winexe",
    "/optimize+",
    "/out:$OutExe",
    "/resource:$Cover,cover.png",
    "/resource:$OpenBios,openbios.bin",
    "/reference:$WpfDir\PresentationFramework.dll",
    "/reference:$WpfDir\PresentationCore.dll",
    "/reference:$WpfDir\WindowsBase.dll",
    "/reference:$FxDir\System.Xaml.dll",
    "/reference:$FxDir\System.Windows.Forms.dll",
    "/reference:$FxDir\System.IO.Compression.dll",
    "/reference:$FxDir\System.IO.Compression.FileSystem.dll",
    "/reference:$FxDir\Microsoft.CSharp.dll",
    $Src
)
if (Test-Path $OpenBiosLic) { $args += "/resource:$OpenBiosLic,OpenBIOS.LICENSE" }
if (Test-Path $Icon) { $args += "/win32icon:$Icon"; $args += "/resource:$Icon,tod_reborn.ico" }

Write-Host "Compiling standalone Web Installer..." -ForegroundColor Cyan
& $Csc @args
if ($LASTEXITCODE -ne 0) { throw "Compilation failed (exit $LASTEXITCODE)" }

$sizeKb = [math]::Round((Get-Item $OutExe).Length / 1KB, 1)
Write-Host "Built installer successfully: $OutExe ($sizeKb KB)" -ForegroundColor Green
