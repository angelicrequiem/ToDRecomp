<#
.SYNOPSIS
    Offline Symphonic Rock / Orchestral OST Remaster Renderer for Tales of Destiny Reborn.
.DESCRIPTION
    1. Auto-downloads portable FluidSynth (Windows x64) and the studio-grade MuseScore_General.sf2
       orchestral/rock SoundFont once into ost_remaster\tools\.
    2. Extracts all 94 pQES MIDI tracks from DAT/S.DAT if not already extracted.
    3. Batch-renders all 94 tracks offline on your CPU into lush 44.1 kHz stereo WAVs
       with concert hall reverb and warm chorus into build-release\mods\ost_remastered\.
.EXAMPLE
    powershell -NoProfile -ExecutionPolicy Bypass -File ost_remaster\render_ost.ps1
    powershell -NoProfile -ExecutionPolicy Bypass -File ost_remaster\render_ost.ps1 -OnlyTracks 0,1,2,3
#>
[CmdletBinding()]
param(
    [int[]]$OnlyTracks = @(),
    [switch]$Force,
    [string]$SoundFontPath = "",
    [int]$MaxJobs = 4
)

$ErrorActionPreference = "Stop"
$ProgressPreference = "SilentlyContinue"
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

$OstDir   = Split-Path -Parent $MyInvocation.MyCommand.Path
$Root     = Split-Path -Parent $OstDir
$ToolsDir = Join-Path $OstDir "tools"
$MidiDir  = Join-Path $OstDir "midi"
$OutDir   = Join-Path $Root "build-release\mods\ost_remastered"

New-Item -ItemType Directory -Force -Path $ToolsDir, $MidiDir, $OutDir | Out-Null

# 1. Ensure MIDIs & ost_index.tsv are extracted
if (-not (Test-Path (Join-Path $MidiDir "track_00.mid"))) {
    Write-Host "[1/3] Extracting 94 MIDI tracks from DAT/S.DAT..." -ForegroundColor Cyan
    $py = (Get-Command python -ErrorAction SilentlyContinue | Select-Object -First 1 -ExpandProperty Source)
    if (-not $py) { $py = "C:\Python314\python.exe" }
    & $py (Join-Path $OstDir "extract_ost_midi.py")
    if ($LASTEXITCODE -ne 0) { throw "MIDI extraction failed." }
}

# 2. Ensure portable FluidSynth is installed in ost_remaster\tools\fluidsynth
$fsExe = Get-ChildItem -Path $ToolsDir -Filter "fluidsynth.exe" -Recurse -ErrorAction SilentlyContinue | Select-Object -First 1 -ExpandProperty FullName
if (-not $fsExe) {
    Write-Host "[2/3] Downloading portable FluidSynth (Windows x64)..." -ForegroundColor Cyan
    $rel = Invoke-RestMethod -Uri "https://api.github.com/repos/FluidSynth/fluidsynth/releases/latest" -Headers @{ "User-Agent" = "ToDReborn-OST" }
    $asset = $rel.assets | Where-Object { $_.name -match "win10-x64.*\.zip$|win64.*\.zip$" -and $_.name -notmatch "arm64|xp|glib" } | Select-Object -First 1
    if (-not $asset) {
        $asset = $rel.assets | Where-Object { $_.name -match "x64.*\.zip$" } | Select-Object -First 1
    }
    if (-not $asset) { throw "Could not find Windows x64 FluidSynth zip in latest GitHub release." }
    $fsZip = Join-Path $ToolsDir $asset.name
    Invoke-WebRequest -Uri $asset.browser_download_url -OutFile $fsZip -UseBasicParsing
    $fsDest = Join-Path $ToolsDir "fluidsynth"
    Expand-Archive -Path $fsZip -DestinationPath $fsDest -Force
    Remove-Item $fsZip -Force -ErrorAction SilentlyContinue
    $fsExe = Get-ChildItem -Path $fsDest -Filter "fluidsynth.exe" -Recurse | Select-Object -First 1 -ExpandProperty FullName
    if (-not $fsExe) { throw "fluidsynth.exe not found after extraction." }
    Write-Host "  FluidSynth ready: $fsExe" -ForegroundColor Green
}

# 3. Ensure studio-grade Orchestral/Rock SoundFont is available
if ($SoundFontPath -and (Test-Path $SoundFontPath)) {
    $sf2 = $SoundFontPath
} else {
    $sf2 = Get-ChildItem -Path $ToolsDir -Filter "*.sf2" -Recurse -ErrorAction SilentlyContinue | Select-Object -First 1 -ExpandProperty FullName
}
if (-not $sf2) {
    Write-Host "[2/3] Downloading MuseScore_General.sf2 (Studio Orchestral & Rock GM SoundFont, ~205 MB)..." -ForegroundColor Cyan
    $sf2Dest = Join-Path $ToolsDir "MuseScore_General.sf2"
    $urls = @(
        "https://ftp.osuosl.org/pub/musescore/soundfont/MuseScore_General/MuseScore_General.sf2",
        "https://github.com/musescore/MuseScore/raw/master/share/sound/FluidR3Mono_GM.sf3"
    )
    $downloaded = $false
    foreach ($u in $urls) {
        try {
            Write-Host "  Fetching $u ..."
            Invoke-WebRequest -Uri $u -OutFile $sf2Dest -UseBasicParsing
            if ((Test-Path $sf2Dest) -and (Get-Item $sf2Dest).Length -gt 10MB) {
                $downloaded = $true
                break
            }
        } catch {
            Write-Warning "  Download failed from $u : $($_.Exception.Message)"
        }
    }
    if (-not $downloaded) {
        throw "Could not download SoundFont automatically. Place any .sf2 (e.g. MuseScore_General.sf2 or GeneralUser GS.sf2) into $ToolsDir and re-run."
    }
    $sf2 = $sf2Dest
    Write-Host "  SoundFont ready: $sf2 ($([math]::Round((Get-Item $sf2).Length / 1MB, 1)) MB)" -ForegroundColor Green
}

# 4. Build render list
$midis = Get-ChildItem -Path $MidiDir -Filter "track_*.mid" | Sort-Object Name
if ($OnlyTracks.Count -gt 0) {
    $wanted = @{}
    foreach ($id in $OnlyTracks) { $wanted[("track_{0:D2}.mid" -f $id)] = $true }
    $midis = $midis | Where-Object { $wanted.ContainsKey($_.Name) }
}

$todo = @()
foreach ($m in $midis) {
    $wav = Join-Path $OutDir ($m.BaseName + ".wav")
    if ($Force -or -not (Test-Path $wav) -or (Get-Item $wav).Length -lt 4096) {
        $todo += [PSCustomObject]@{ Midi = $m.FullName; Wav = $wav; Name = $m.BaseName }
    }
}

Write-Host "[3/3] Rendering $($todo.Count) / $($midis.Count) Symphonic Rock OST tracks (using $MaxJobs CPU workers)..." -ForegroundColor Cyan
if ($todo.Count -eq 0) {
    Write-Host "All requested tracks are already rendered in $OutDir!" -ForegroundColor Green
    exit 0
}

$sw = [System.Diagnostics.Stopwatch]::StartNew()
$done = 0
$failed = 0
$procs = New-Object System.Collections.ArrayList

function Start-RenderProc($item) {
    # Symphonic Rock / Orchestral FluidSynth settings:
    # 44.1 kHz stereo 16-bit PCM, lush concert hall reverb, warm stereo chorus, clean headroom (-g 0.62)
    $args = @(
        "-ni",
        "-g", "0.62",
        "-r", "44100",
        "-R", "1",
        "-C", "1",
        "-o", "synth.reverb.room-size=0.68",
        "-o", "synth.reverb.damp=0.32",
        "-o", "synth.reverb.width=0.90",
        "-o", "synth.reverb.level=0.52",
        "-o", "synth.chorus.nr=3",
        "-o", "synth.chorus.level=0.55",
        "-o", "synth.chorus.speed=0.35",
        "-o", "synth.chorus.depth=4.2",
        "-F", "`"$($item.Wav)`"",
        "`"$sf2`"",
        "`"$($item.Midi)`""
    ) -join " "

    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $fsExe
    $psi.Arguments = $args
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $p = [System.Diagnostics.Process]::Start($psi)
    return [PSCustomObject]@{ Proc = $p; Item = $item }
}

$idx = 0
while ($idx -lt $todo.Count -or $procs.Count -gt 0) {
    while ($idx -lt $todo.Count -and $procs.Count -lt $MaxJobs) {
        [void]$procs.Add((Start-RenderProc $todo[$idx]))
        $idx++
    }
    Start-Sleep -Milliseconds 120
    for ($i = $procs.Count - 1; $i -ge 0; $i--) {
        $entry = $procs[$i]
        if ($entry.Proc.HasExited) {
            $code = $entry.Proc.ExitCode
            $entry.Proc.Dispose()
            $procs.RemoveAt($i)
            $done++
            if ($code -eq 0 -and (Test-Path $entry.Item.Wav) -and (Get-Item $entry.Item.Wav).Length -gt 4096) {
                $mb = [math]::Round((Get-Item $entry.Item.Wav).Length / 1MB, 1)
                Write-Host ("  [{0,2}/{1}] {2}.wav ({3} MB)" -f $done, $todo.Count, $entry.Item.Name, $mb) -ForegroundColor Gray
            } else {
                $failed++
                Write-Warning "  FAILED: $($entry.Item.Name) (exit $code)"
            }
        }
    }
}

$sw.Stop()
Write-Host ""
Write-Host ("Done in {0:N1}s! Rendered {1} track(s), {2} failed -> {3}" -f $sw.Elapsed.TotalSeconds, ($done - $failed), $failed, $OutDir) -ForegroundColor Green
