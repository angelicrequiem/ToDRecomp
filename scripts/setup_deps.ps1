<#
.SYNOPSIS
    Clones the upstream psxrecomp and recomp-ui dependencies into this repo.
#>
$ErrorActionPreference = "Stop"
$Root = Split-Path -Parent (Split-Path -Parent $MyInvocation.MyCommand.Path)
Set-Location $Root

if (-not (Test-Path "psxrecomp")) {
    git clone --recursive https://github.com/RetroPortingToolKit/psxrecomp.git
}
if (-not (Test-Path "recomp-ui")) {
    git clone https://github.com/RetroPortingToolKit/recomp-ui.git
}
Write-Host "Dependencies ready!" -ForegroundColor Green
