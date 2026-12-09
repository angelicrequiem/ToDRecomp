@echo off
setlocal
set "ROOT=%~dp0"

if exist "%ROOT%updater.ps1" (
    powershell -NoProfile -ExecutionPolicy Bypass -File "%ROOT%updater.ps1" -CheckOnly -Quiet
    if errorlevel 10 (
        powershell -NoProfile -ExecutionPolicy Bypass -File "%ROOT%updater.ps1"
    )
)

cd /d "%ROOT%build-release"
start "" "Tales_of_Destiny_Recompiled.exe" --launcher
