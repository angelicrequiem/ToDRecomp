# Tales of Destiny: Reborn — Modern WPF Graphical Launcher & Updater
# Runs natively on Windows 10/11 with zero external dependencies.

Add-Type -AssemblyName PresentationFramework
Add-Type -AssemblyName PresentationCore
Add-Type -AssemblyName WindowsBase
Add-Type -AssemblyName System.IO.Compression.FileSystem
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

$Root        = Split-Path -Parent (Split-Path -Parent $MyInvocation.MyCommand.Path)
$BuildDir    = Join-Path $Root "build-release"
$ExePath     = Join-Path $BuildDir "Tales_of_Destiny_Reborn_HD.exe"
if (-not (Test-Path $ExePath)) { $ExePath = Join-Path $BuildDir "Tales_of_Destiny_Recompiled.exe" }
$VersionFile = Join-Path $Root "VERSION"
$SettingsFile = Join-Path $BuildDir "tod_settings.toml"
$BoxartPath  = Join-Path $Root "assets\boxart.png"
$HdRepDir    = Join-Path $BuildDir "mods\hd_textures\replacements"
$HdDumpDir   = Join-Path $BuildDir "mods\hd_textures\dumps"
$VoiceIndex  = Join-Path $BuildDir "mods\voice_packs\en\voice_index.tsv"
$UpscaleBat  = Join-Path $Root "hd_remaster\run_upscaler.ps1"
$Repo        = "angelicrequiem/ToDRecomp"

# -------------------- TOML Settings Helpers --------------------
function Read-TodSettings {
    $cfg = @{
        widescreen_enabled = $false
        voice_enabled      = $true
        hd_enabled         = $true
        hd_dump            = $false
    }
    if (-not (Test-Path $SettingsFile)) { return $cfg }
    $sec = ""
    foreach ($raw in Get-Content $SettingsFile) {
        $line = ($raw -split '#')[0].Trim()
        if (-not $line) { continue }
        if ($line -match '^\[(.+)\]$') { $sec = $Matches[1].Trim(); continue }
        if ($line -match '^([^=]+)=(.+)$') {
            $k = $Matches[1].Trim()
            $v = $Matches[2].Trim().ToLowerInvariant()
            $b = ($v -eq "true" -or $v -eq "1")
            if ($sec -eq "widescreen" -and $k -eq "enabled") { $cfg.widescreen_enabled = $b }
            elseif ($sec -eq "voice_acting" -and $k -eq "enabled") { $cfg.voice_enabled = $b }
            elseif ($sec -eq "hd_textures" -and $k -eq "enabled") { $cfg.hd_enabled = $b }
            elseif ($sec -eq "hd_textures" -and $k -eq "dump_enabled") { $cfg.hd_dump = $b }
        }
    }
    return $cfg
}

function Set-TomlKey([string]$section, [string]$key, [string]$value) {
    if (-not (Test-Path $BuildDir)) { New-Item -ItemType Directory -Path $BuildDir -Force | Out-Null }
    $lines = if (Test-Path $SettingsFile) { [System.Collections.Generic.List[string]](Get-Content $SettingsFile) } else { New-Object System.Collections.Generic.List[string] }
    $inSec = $false
    $secFound = $false
    $keyUpdated = $false
    $insertIdx = $lines.Count

    for ($i = 0; $i -lt $lines.Count; $i++) {
        $t = $lines[$i].Trim()
        if ($t -match '^\[(.+)\]$') {
            if ($inSec -and -not $keyUpdated) {
                $insertIdx = $i
                break
            }
            $inSec = ($Matches[1].Trim() -eq $section)
            if ($inSec) { $secFound = $true }
            continue
        }
        if ($inSec -and $t -match "^$key\s*=") {
            $lines[$i] = "$key = $value"
            $keyUpdated = $true
            break
        }
    }

    if (-not $keyUpdated) {
        if (-not $secFound) {
            if ($lines.Count -gt 0 -and $lines[$lines.Count - 1].Trim() -ne "") { $lines.Add("") }
            $lines.Add("[$section]")
            $lines.Add("$key = $value")
        } else {
            $lines.Insert($insertIdx, "$key = $value")
        }
    }
    Set-Content -Path $SettingsFile -Value $lines -Encoding UTF8
}

function Parse-SemVer([string]$raw) {
    $clean = ($raw -replace '^[vV]', '').Trim()
    $base = ($clean -split '-')[0]
    $parts = $base -split '\.'
    $maj = if ($parts.Length -ge 1 -and $parts[0] -match '^\d+$') { [int]$parts[0] } else { 0 }
    $min = if ($parts.Length -ge 2 -and $parts[1] -match '^\d+$') { [int]$parts[1] } else { 0 }
    $pat = if ($parts.Length -ge 3 -and $parts[2] -match '^\d+$') { [int]$parts[2] } else { 0 }
    return [pscustomobject]@{ Major = $maj; Minor = $min; Patch = $pat; IsPre = ($clean -match '-'); Raw = $clean }
}

function Compare-SemVer($a, $b) {
    if ($a.Major -ne $b.Major) { return $a.Major.CompareTo($b.Major) }
    if ($a.Minor -ne $b.Minor) { return $a.Minor.CompareTo($b.Minor) }
    if ($a.Patch -ne $b.Patch) { return $a.Patch.CompareTo($b.Patch) }
    if ($a.IsPre -and -not $b.IsPre) { return -1 }
    if (-not $a.IsPre -and $b.IsPre) { return 1 }
    return 0
}

# -------------------- XAML Modern UI --------------------
[xml]$xaml = @"
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="Tales of Destiny: Reborn — HD Remaster Launcher"
        Width="860" Height="560"
        WindowStartupLocation="CenterScreen"
        ResizeMode="CanMinimize"
        Background="#0D111C"
        Foreground="#EDF2FC"
        FontFamily="Segoe UI">
    <Window.Resources>
        <Style x:Key="PrimaryBtn" TargetType="Button">
            <Setter Property="Background" Value="#2D7AF6"/>
            <Setter Property="Foreground" Value="White"/>
            <Setter Property="FontSize" Value="16"/>
            <Setter Property="FontWeight" Value="SemiBold"/>
            <Setter Property="Padding" Value="18,12"/>
            <Setter Property="Cursor" Value="Hand"/>
            <Setter Property="BorderThickness" Value="0"/>
            <Setter Property="Template">
                <Setter.Value>
                    <ControlTemplate TargetType="Button">
                        <Border x:Name="b" Background="{TemplateBinding Background}" CornerRadius="8" Padding="{TemplateBinding Padding}">
                            <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/>
                        </Border>
                        <ControlTemplate.Triggers>
                            <Trigger Property="IsMouseOver" Value="True">
                                <Setter TargetName="b" Property="Background" Value="#468DFB"/>
                            </Trigger>
                            <Trigger Property="IsPressed" Value="True">
                                <Setter TargetName="b" Property="Background" Value="#1E63D4"/>
                            </Trigger>
                            <Trigger Property="IsEnabled" Value="False">
                                <Setter TargetName="b" Property="Background" Value="#24314A"/>
                                <Setter Property="Foreground" Value="#7A869E"/>
                            </Trigger>
                        </ControlTemplate.Triggers>
                    </ControlTemplate>
                </Setter.Value>
            </Setter>
        </Style>

        <Style x:Key="SecondaryBtn" TargetType="Button">
            <Setter Property="Background" Value="#1B253B"/>
            <Setter Property="Foreground" Value="#DDE6F7"/>
            <Setter Property="FontSize" Value="13"/>
            <Setter Property="FontWeight" Value="SemiBold"/>
            <Setter Property="Padding" Value="14,9"/>
            <Setter Property="Cursor" Value="Hand"/>
            <Setter Property="BorderThickness" Value="1"/>
            <Setter Property="BorderBrush" Value="#2F4269"/>
            <Setter Property="Template">
                <Setter.Value>
                    <ControlTemplate TargetType="Button">
                        <Border x:Name="b" Background="{TemplateBinding Background}" BorderBrush="{TemplateBinding BorderBrush}" BorderThickness="1" CornerRadius="7" Padding="{TemplateBinding Padding}">
                            <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/>
                        </Border>
                        <ControlTemplate.Triggers>
                            <Trigger Property="IsMouseOver" Value="True">
                                <Setter TargetName="b" Property="Background" Value="#263554"/>
                            </Trigger>
                            <Trigger Property="IsPressed" Value="True">
                                <Setter TargetName="b" Property="Background" Value="#1E2B45"/>
                            </Trigger>
                            <Trigger Property="IsEnabled" Value="False">
                                <Setter TargetName="b" Property="Opacity" Value="0.5"/>
                            </Trigger>
                        </ControlTemplate.Triggers>
                    </ControlTemplate>
                </Setter.Value>
            </Setter>
        </Style>

        <Style x:Key="ModernCheck" TargetType="CheckBox">
            <Setter Property="Foreground" Value="#E8EEF9"/>
            <Setter Property="FontSize" Value="13.5"/>
            <Setter Property="Margin" Value="0,5,0,5"/>
            <Setter Property="Cursor" Value="Hand"/>
        </Style>
    </Window.Resources>

    <Grid Margin="22">
        <Grid.RowDefinitions>
            <RowDefinition Height="*"/>
            <RowDefinition Height="Auto"/>
        </Grid.RowDefinitions>

        <Grid Grid.Row="0">
            <Grid.ColumnDefinitions>
                <ColumnDefinition Width="290"/>
                <ColumnDefinition Width="22"/>
                <ColumnDefinition Width="*"/>
            </Grid.ColumnDefinitions>

            <!-- LEFT HERO CARD -->
            <Border Grid.Column="0" Background="#121827" BorderBrush="#263657" BorderThickness="1" CornerRadius="12" Padding="14">
                <StackPanel>
                    <Border CornerRadius="8" ClipToBounds="True" Background="#0A0E17" Height="260">
                        <Image x:Name="BoxartImg" Stretch="UniformToFill"/>
                    </Border>
                    <TextBlock Text="Tales of Destiny" FontSize="22" FontWeight="Bold" Foreground="#F6F9FF" Margin="2,14,0,0"/>
                    <TextBlock x:Name="SubtitleTxt" Text="REBORN  |  HD REMASTER BUILD" FontSize="12" FontWeight="SemiBold" Foreground="#EBC878" Margin="2,2,0,10"/>
                    <Border Background="#172136" CornerRadius="7" Padding="10,8">
                        <StackPanel>
                            <TextBlock x:Name="VerBadge" Text="Version: 0.1.0" FontSize="12" Foreground="#A7B8D6"/>
                            <TextBlock x:Name="VoiceBadge" Text="Voice Pack: checking..." FontSize="12" Foreground="#67DF98" Margin="0,3,0,0"/>
                            <TextBlock x:Name="HdBadge" Text="HD Textures: checking..." FontSize="12" Foreground="#74B9FF" Margin="0,3,0,0"/>
                        </StackPanel>
                    </Border>
                </StackPanel>
            </Border>

            <!-- RIGHT CONTROLS -->
            <StackPanel Grid.Column="2" VerticalAlignment="Stretch">
                <Border Background="#121827" BorderBrush="#263657" BorderThickness="1" CornerRadius="12" Padding="18">
                    <StackPanel>
                        <TextBlock Text="REMASTER PRESETS" FontSize="11.5" FontWeight="Bold" Foreground="#6BA6FF" Margin="0,0,0,8"/>
                        <CheckBox x:Name="ChkHd" Style="{StaticResource ModernCheck}" Content="Use HD Upscaled Textures &amp; Sprites (Uncheck for Original 1997 PS1)"/>
                        <CheckBox x:Name="ChkDump" Style="{StaticResource ModernCheck}" Content="Dump Unseen Textures &amp; NPC Sprites While Playing"/>
                        <CheckBox x:Name="ChkVoice" Style="{StaticResource ModernCheck}" Content="Enable Full-Game English AI Voice Acting"/>
                        <CheckBox x:Name="ChkWide" Style="{StaticResource ModernCheck}" Content="Enable Widescreen Mod (16:9)"/>
                    </StackPanel>
                </Border>

                <Border Background="#121827" BorderBrush="#263657" BorderThickness="1" CornerRadius="12" Padding="18" Margin="0,14,0,0">
                    <StackPanel>
                        <TextBlock Text="HD TEXTURE &amp; NPC UPSCALER (LOCAL GPU)" FontSize="11.5" FontWeight="Bold" Foreground="#6BA6FF" Margin="0,0,0,6"/>
                        <TextBlock x:Name="DumpCountTxt" Text="Pending dumped textures: 0" FontSize="12.5" Foreground="#A7B8D6" Margin="0,0,0,10"/>
                        <StackPanel Orientation="Horizontal">
                            <Button x:Name="BtnUpscale" Style="{StaticResource SecondaryBtn}" Content="Upscale Dumped Textures &amp; NPCs" Margin="0,0,10,0"/>
                            <Button x:Name="BtnOpenHd" Style="{StaticResource SecondaryBtn}" Content="Open HD Folder"/>
                        </StackPanel>
                    </StackPanel>
                </Border>

                <Grid Margin="0,16,0,0">
                    <Grid.ColumnDefinitions>
                        <ColumnDefinition Width="*"/>
                        <ColumnDefinition Width="12"/>
                        <ColumnDefinition Width="Auto"/>
                    </Grid.ColumnDefinitions>
                    <Button x:Name="BtnPlay" Grid.Column="0" Style="{StaticResource PrimaryBtn}" Content="PLAY  TALES OF DESTINY: REBORN"/>
                    <Button x:Name="BtnUpdate" Grid.Column="2" Style="{StaticResource SecondaryBtn}" Content="Check Updates" Padding="16,12"/>
                </Grid>
            </StackPanel>
        </Grid>

        <!-- BOTTOM UPDATER STATUS BAR + PROGRESS BAR -->
        <Border Grid.Row="1" Background="#101522" BorderBrush="#263657" BorderThickness="1" CornerRadius="10" Padding="14,10" Margin="0,16,0,0">
            <Grid>
                <Grid.RowDefinitions>
                    <RowDefinition Height="Auto"/>
                    <RowDefinition Height="8"/>
                    <RowDefinition Height="Auto"/>
                </Grid.RowDefinitions>
                <DockPanel Grid.Row="0">
                    <TextBlock x:Name="StatusTxt" Text="Ready. Press F1 in-game for Graphics, Widescreen, Voice, and QoL." FontSize="12.5" Foreground="#C7D3E8" VerticalAlignment="Center"/>
                    <TextBlock x:Name="ProgressPctTxt" Text="" FontSize="12" FontWeight="SemiBold" Foreground="#67DF98" DockPanel.Dock="Right" HorizontalAlignment="Right" VerticalAlignment="Center"/>
                </DockPanel>
                <ProgressBar x:Name="UpdateProgress" Grid.Row="2" Height="10" Minimum="0" Maximum="100" Value="0"
                             Background="#1B2438" Foreground="#3C91FF" BorderThickness="0"/>
            </Grid>
        </Border>
    </Grid>
</Window>
"@

$reader = New-Object System.Xml.XmlNodeReader $xaml
$win = [Windows.Markup.XamlReader]::Load($reader)

$BoxartImg      = $win.FindName("BoxartImg")
$VerBadge       = $win.FindName("VerBadge")
$VoiceBadge     = $win.FindName("VoiceBadge")
$HdBadge        = $win.FindName("HdBadge")
$ChkHd          = $win.FindName("ChkHd")
$ChkDump        = $win.FindName("ChkDump")
$ChkVoice       = $win.FindName("ChkVoice")
$ChkWide        = $win.FindName("ChkWide")
$DumpCountTxt   = $win.FindName("DumpCountTxt")
$BtnUpscale     = $win.FindName("BtnUpscale")
$BtnOpenHd      = $win.FindName("BtnOpenHd")
$BtnPlay        = $win.FindName("BtnPlay")
$BtnUpdate      = $win.FindName("BtnUpdate")
$StatusTxt      = $win.FindName("StatusTxt")
$ProgressPctTxt = $win.FindName("ProgressPctTxt")
$UpdateProgress = $win.FindName("UpdateProgress")

if (Test-Path $BoxartPath) {
    $bmp = New-Object System.Windows.Media.Imaging.BitmapImage
    $bmp.BeginInit()
    $bmp.UriSource = New-Object System.Uri($BoxartPath)
    $bmp.CacheOption = [System.Windows.Media.Imaging.BitmapCacheOption]::OnLoad
    $bmp.EndInit()
    $BoxartImg.Source = $bmp
}

function Refresh-Badges {
    $ver = if (Test-Path $VersionFile) { (Get-Content $VersionFile -Raw).Trim() } else { "0.1.0-dev" }
    $VerBadge.Text = "Version: $ver"
    $vCount = if (Test-Path $VoiceIndex) { [Math]::Max(0, (Get-Content $VoiceIndex).Count - 1) } else { 0 }
    $VoiceBadge.Text = "Voice Pack: $vCount clips"
    $hdCount = if (Test-Path $HdRepDir) { (Get-ChildItem $HdRepDir -File -ErrorAction SilentlyContinue).Count } else { 0 }
    $HdBadge.Text = "HD Textures: $hdCount active"
    $dumpCount = if (Test-Path $HdDumpDir) { (Get-ChildItem $HdDumpDir -File -Filter "*.png" -ErrorAction SilentlyContinue).Count } else { 0 }
    $DumpCountTxt.Text = "Dumped textures waiting to upscale: $dumpCount"
}

$cfg = Read-TodSettings
$ChkHd.IsChecked    = $cfg.hd_enabled
$ChkDump.IsChecked  = $cfg.hd_dump
$ChkVoice.IsChecked = $cfg.voice_enabled
$ChkWide.IsChecked  = $cfg.widescreen_enabled
Refresh-Badges

$ChkHd.Add_Click({    Set-TomlKey "hd_textures" "enabled"      $(if ($ChkHd.IsChecked) { "true" } else { "false" }) })
$ChkDump.Add_Click({  Set-TomlKey "hd_textures" "dump_enabled" $(if ($ChkDump.IsChecked) { "true" } else { "false" }) })
$ChkVoice.Add_Click({ Set-TomlKey "voice_acting" "enabled"     $(if ($ChkVoice.IsChecked) { "true" } else { "false" }) })
$ChkWide.Add_Click({  Set-TomlKey "widescreen" "enabled"       $(if ($ChkWide.IsChecked) { "true" } else { "false" }) })

$BtnOpenHd.Add_Click({
    New-Item -ItemType Directory -Path $HdRepDir -Force | Out-Null
    Start-Process explorer.exe (Split-Path -Parent $HdRepDir)
})

$BtnUpscale.Add_Click({
    if (-not (Test-Path $UpscaleBat)) {
        $StatusTxt.Text = "Upscaler script not found at hd_remaster/run_upscaler.ps1"
        return
    }
    $StatusTxt.Text = "Running local GPU Batch Upscaler..."
    $proc = Start-Process powershell.exe -ArgumentList "-NoProfile -ExecutionPolicy Bypass -File `"$UpscaleBat`"" -PassThru -Wait
    Refresh-Badges
    if ($proc.ExitCode -eq 0) {
        $StatusTxt.Text = "Batch upscaling complete! HD replacements updated."
    } else {
        $StatusTxt.Text = "Batch upscaler exited with code $($proc.ExitCode)."
    }
})

$BtnPlay.Add_Click({
    if (-not (Test-Path $ExePath)) {
        [System.Windows.MessageBox]::Show("Executable not found: $ExePath", "ToD Reborn Launcher") | Out-Null
        return
    }
    Set-TomlKey "hd_textures"  "enabled"      $(if ($ChkHd.IsChecked) { "true" } else { "false" })
    Set-TomlKey "hd_textures"  "dump_enabled" $(if ($ChkDump.IsChecked) { "true" } else { "false" })
    Set-TomlKey "voice_acting" "enabled"      $(if ($ChkVoice.IsChecked) { "true" } else { "false" })
    Set-TomlKey "widescreen"   "enabled"      $(if ($ChkWide.IsChecked) { "true" } else { "false" })
    Start-Process -FilePath $ExePath -WorkingDirectory $BuildDir -ArgumentList "--launcher"
    $win.Close()
})

# -------------------- Graphical GitHub Releases Updater with Live Progress Bar --------------------
$script:PendingRelease = $null
$script:WebClient = $null

$BtnUpdate.Add_Click({
    $BtnUpdate.IsEnabled = $false
    $UpdateProgress.IsIndeterminate = $true
    $ProgressPctTxt.Text = ""

    if (-not $script:PendingRelease) {
        $StatusTxt.Text = "Checking GitHub Releases ($Repo)..."
        $win.Dispatcher.Invoke([Action]{}, [Windows.Threading.DispatcherPriority]::Background)
        try {
            $headers = @{ "User-Agent" = "ToDReborn-Launcher/1.0"; "Accept" = "application/vnd.github+json" }
            $rel = Invoke-RestMethod -Uri "https://api.github.com/repos/$Repo/releases/latest" -Headers $headers -TimeoutSec 8
            $localStr = if (Test-Path $VersionFile) { (Get-Content $VersionFile -Raw).Trim() } else { "0.0.0" }
            $cmp = Compare-SemVer (Parse-SemVer $localStr) (Parse-SemVer ([string]$rel.tag_name))
            $UpdateProgress.IsIndeterminate = $false
            if ($cmp -ge 0) {
                $UpdateProgress.Value = 100
                $ProgressPctTxt.Text = "Up to date"
                $StatusTxt.Text = "You are on the latest release ($($rel.tag_name))."
                $BtnUpdate.IsEnabled = $true
            } else {
                $zip = $rel.assets | Where-Object { $_.name -match '\.zip$' -and $_.name -notmatch 'voice' } | Select-Object -First 1
                if (-not $zip) {
                    $StatusTxt.Text = "Update $($rel.tag_name) found, but no .zip asset is attached."
                    $BtnUpdate.IsEnabled = $true
                } else {
                    $script:PendingRelease = @{ Release = $rel; Zip = $zip; Sha = ($rel.assets | Where-Object { $_.name -match '\.sha256' } | Select-Object -First 1) }
                    $StatusTxt.Text = "Update available: $localStr -> $($rel.tag_name) ($([math]::Round($zip.size / 1MB, 1)) MB)"
                    $ProgressPctTxt.Text = "Ready"
                    $BtnUpdate.Content = "Install $($rel.tag_name)"
                    $BtnUpdate.IsEnabled = $true
                }
            }
        } catch {
            $UpdateProgress.IsIndeterminate = $false
            $UpdateProgress.Value = 0
            $StatusTxt.Text = "Update check failed: $($_.Exception.Message)"
            $BtnUpdate.IsEnabled = $true
        }
        return
    }

    # Download with live progress bar via WebClient.DownloadFileAsync
    $info = $script:PendingRelease
    $tmpDir = Join-Path ([IO.Path]::GetTempPath()) ("todreborn_dl_" + [guid]::NewGuid().ToString("N"))
    New-Item -ItemType Directory -Path $tmpDir -Force | Out-Null
    $zipDest = Join-Path $tmpDir $info.Zip.name

    $UpdateProgress.IsIndeterminate = $false
    $UpdateProgress.Value = 0
    $StatusTxt.Text = "Downloading $($info.Zip.name)..."
    $BtnPlay.IsEnabled = $false

    $wc = New-Object System.Net.WebClient
    $wc.Headers.Add("User-Agent", "ToDReborn-Launcher/1.0")
    $script:WebClient = $wc

    $wc.Add_DownloadProgressChanged({
        param($s, $e)
        $win.Dispatcher.Invoke([Action]{
            $UpdateProgress.Value = $e.ProgressPercentage
            $mbRecv = [math]::Round($e.BytesReceived / 1MB, 1)
            $mbTot  = [math]::Round($e.TotalBytesToReceive / 1MB, 1)
            $ProgressPctTxt.Text = "$($e.ProgressPercentage)% ($mbRecv / $mbTot MB)"
        })
    })

    $wc.Add_DownloadFileCompleted({
        param($s, $e)
        $win.Dispatcher.Invoke([Action]{
            try {
                if ($e.Error) { throw $e.Error }
                $StatusTxt.Text = "Verifying SHA-256 checksum..."
                $win.Dispatcher.Invoke([Action]{}, [Windows.Threading.DispatcherPriority]::Background)

                if ($info.Sha) {
                    $shaDest = Join-Path $tmpDir $info.Sha.name
                    Invoke-WebRequest -Uri $info.Sha.browser_download_url -OutFile $shaDest -UseBasicParsing
                    $exp = ((Get-Content $shaDest -Raw).Trim() -split '\s+')[0].ToLowerInvariant()
                    $act = (Get-FileHash -Path $zipDest -Algorithm SHA256).Hash.ToLowerInvariant()
                    if ($exp -and $exp -ne $act) { throw "SHA-256 verification failed!" }
                }

                $StatusTxt.Text = "Installing update (preserving saves, BIOS, disc, voice pack)..."
                $stage = Join-Path $tmpDir "extracted"
                [IO.Compression.ZipFile]::ExtractToDirectory($zipDest, $stage)
                $preserve = @("disc", "bios", "saves", "tod_settings.toml", "tod_voice.log", ".env")
                Get-ChildItem -Path $stage -Force | ForEach-Object {
                    if ($preserve -contains $_.Name) { return }
                    if ($_.Name -eq "VERSION") { Copy-Item $_.FullName -Destination $VersionFile -Force; return }
                    if ($_.Name -eq "updater.ps1" -or $_.Name -eq "Launch_Tales_of_Destiny.bat") {
                        Copy-Item $_.FullName -Destination (Join-Path $Root $_.Name) -Force; return
                    }
                    if ($_.PSIsContainer) { Copy-Item $_.FullName -Destination $BuildDir -Recurse -Force }
                    else { Copy-Item $_.FullName -Destination (Join-Path $BuildDir $_.Name) -Force }
                }
                Set-Content -Path $VersionFile -Value ($info.Release.tag_name -replace '^[vV]', '') -NoNewline
                $UpdateProgress.Value = 100
                $ProgressPctTxt.Text = "Installed!"
                $StatusTxt.Text = "Successfully updated to $($info.Release.tag_name)!"
                $script:PendingRelease = $null
                $BtnUpdate.Content = "Check Updates"
                Refresh-Badges
            } catch {
                $StatusTxt.Text = "Update error: $($_.Exception.Message)"
                $ProgressPctTxt.Text = "Failed"
            } finally {
                $BtnUpdate.IsEnabled = $true
                $BtnPlay.IsEnabled = $true
                if (Test-Path $tmpDir) { Remove-Item $tmpDir -Recurse -Force -ErrorAction SilentlyContinue }
            }
        })
    })

    $wc.DownloadFileAsync([Uri]$info.Zip.browser_download_url, $zipDest)
})

$win.ShowDialog() | Out-Null
