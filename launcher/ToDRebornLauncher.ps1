# Tales of Destiny: Reborn — Modern WPF Graphical Launcher, Settings & Updater
# Runs natively on Windows 10/11 with zero external dependencies.

Add-Type -AssemblyName PresentationFramework
Add-Type -AssemblyName PresentationCore
Add-Type -AssemblyName WindowsBase
Add-Type -AssemblyName System.IO.Compression.FileSystem
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

$Root            = Split-Path -Parent (Split-Path -Parent $MyInvocation.MyCommand.Path)
$BuildDir        = if (Test-Path (Join-Path $Root "Tales_of_Destiny_Reborn.exe")) { $Root } else { Join-Path $Root "build-release" }
$ExePath         = Join-Path $BuildDir "Tales_of_Destiny_Reborn.exe"
if (-not (Test-Path $ExePath)) { $ExePath = Join-Path $BuildDir "Tales_of_Destiny_Reborn_HD.exe" }
if (-not (Test-Path $ExePath)) { $ExePath = Join-Path $BuildDir "Tales_of_Destiny_Recompiled.exe" }
$VersionFile     = Join-Path $Root "VERSION"
$TodSettingsFile = Join-Path $BuildDir "tod_settings.toml"
$EngSettingsFile = Join-Path $BuildDir "settings.toml"
$HdUpscaleFile   = Join-Path $BuildDir "hd_upscaler.toml"
$BoxartPath      = Join-Path $Root "assets\boxart.png"
$HdRepDir        = Join-Path $BuildDir "mods\hd_textures\replacements"
$HdDumpDir       = Join-Path $BuildDir "mods\hd_textures\dumps"
$VoiceIndex      = Join-Path $BuildDir "mods\voice_packs\en\voice_index.tsv"
$UpscaleBat      = Join-Path $Root "hd_remaster\run_upscaler.ps1"
$Repo            = "angelicrequiem/ToDRecomp"

# -------------------- Generic TOML Helpers --------------------
function Read-TomlMap([string]$path) {
    $map = @{}
    if (-not (Test-Path $path)) { return $map }
    $sec = ""
    foreach ($raw in Get-Content $path) {
        $line = ($raw -split '#')[0].Trim()
        if (-not $line) { continue }
        if ($line -match '^\[(.+)\]$') { $sec = $Matches[1].Trim(); continue }
        if ($line -match '^([^=]+)=(.+)$') {
            $k = $Matches[1].Trim()
            $v = $Matches[2].Trim()
            if ($v.Length -ge 2 -and $v.StartsWith('"') -and $v.EndsWith('"')) {
                $v = $v.Substring(1, $v.Length - 2)
            }
            $fullKey = if ($sec) { "$sec.$k" } else { $k }
            $map[$fullKey] = $v
        }
    }
    return $map
}

function Set-TomlKey([string]$path, [string]$section, [string]$key, [string]$value) {
    $dir = Split-Path -Parent $path
    if ($dir -and -not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    $lines = if (Test-Path $path) {
        New-Object System.Collections.Generic.List[string](,[string[]](Get-Content $path))
    } else {
        New-Object System.Collections.Generic.List[string]
    }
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
        if ($inSec -and $t -match "^$([regex]::Escape($key))\s*=") {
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
    Set-Content -Path $path -Value $lines -Encoding UTF8
}

function To-Bool([object]$val, [bool]$defaultVal) {
    if ($null -eq $val -or "$val" -eq "") { return $defaultVal }
    $s = "$val".Trim().ToLowerInvariant()
    if ($s -in @("true", "1", "yes", "on")) { return $true }
    if ($s -in @("false", "0", "no", "off")) { return $false }
    return $defaultVal
}

function To-Int([object]$val, [int]$defaultVal, [int]$minVal, [int]$maxVal) {
    $n = 0
    if ($null -ne $val -and [int]::TryParse("$val".Trim(), [ref]$n)) {
        return [Math]::Max($minVal, [Math]::Min($maxVal, $n))
    }
    return $defaultVal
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
        Title="Tales of Destiny Reborn — Launcher"
        Width="940" Height="640"
        WindowStartupLocation="CenterScreen"
        ResizeMode="CanMinimize"
        Background="#0D111C"
        Foreground="#EDF2FC"
        FontFamily="Segoe UI">
    <Window.Resources>
        <Style x:Key="PrimaryBtn" TargetType="Button">
            <Setter Property="Background" Value="#2D7AF6"/>
            <Setter Property="Foreground" Value="White"/>
            <Setter Property="FontSize" Value="15.5"/>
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
            <Setter Property="Padding" Value="14,8"/>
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

        <Style x:Key="NavTabBtn" TargetType="Button">
            <Setter Property="Background" Value="Transparent"/>
            <Setter Property="Foreground" Value="#9BB0D4"/>
            <Setter Property="FontSize" Value="13.5"/>
            <Setter Property="FontWeight" Value="SemiBold"/>
            <Setter Property="Padding" Value="18,8"/>
            <Setter Property="Cursor" Value="Hand"/>
            <Setter Property="BorderThickness" Value="0"/>
            <Setter Property="Template">
                <Setter.Value>
                    <ControlTemplate TargetType="Button">
                        <Border x:Name="b" Background="{TemplateBinding Background}" CornerRadius="7" Padding="{TemplateBinding Padding}">
                            <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/>
                        </Border>
                        <ControlTemplate.Triggers>
                            <Trigger Property="IsMouseOver" Value="True">
                                <Setter TargetName="b" Property="Background" Value="#1B2740"/>
                                <Setter Property="Foreground" Value="#FFFFFF"/>
                            </Trigger>
                        </ControlTemplate.Triggers>
                    </ControlTemplate>
                </Setter.Value>
            </Setter>
        </Style>

        <Style x:Key="SubNavBtn" TargetType="Button">
            <Setter Property="Background" Value="Transparent"/>
            <Setter Property="Foreground" Value="#9BB0D4"/>
            <Setter Property="FontSize" Value="13"/>
            <Setter Property="FontWeight" Value="SemiBold"/>
            <Setter Property="Padding" Value="12,9"/>
            <Setter Property="HorizontalContentAlignment" Value="Left"/>
            <Setter Property="Cursor" Value="Hand"/>
            <Setter Property="BorderThickness" Value="0"/>
            <Setter Property="Margin" Value="0,2,0,2"/>
            <Setter Property="Template">
                <Setter.Value>
                    <ControlTemplate TargetType="Button">
                        <Border x:Name="b" Background="{TemplateBinding Background}" CornerRadius="7" Padding="{TemplateBinding Padding}">
                            <ContentPresenter HorizontalAlignment="Left" VerticalAlignment="Center"/>
                        </Border>
                        <ControlTemplate.Triggers>
                            <Trigger Property="IsMouseOver" Value="True">
                                <Setter TargetName="b" Property="Background" Value="#1A253D"/>
                                <Setter Property="Foreground" Value="#FFFFFF"/>
                            </Trigger>
                        </ControlTemplate.Triggers>
                    </ControlTemplate>
                </Setter.Value>
            </Setter>
        </Style>

        <Style x:Key="ModernCheck" TargetType="CheckBox">
            <Setter Property="Foreground" Value="#E8EEF9"/>
            <Setter Property="FontSize" Value="13"/>
            <Setter Property="Margin" Value="0,6,0,6"/>
            <Setter Property="Cursor" Value="Hand"/>
        </Style>

        <Style x:Key="SettingLabel" TargetType="TextBlock">
            <Setter Property="Foreground" Value="#D6E0F5"/>
            <Setter Property="FontSize" Value="13"/>
            <Setter Property="VerticalAlignment" Value="Center"/>
        </Style>

        <Style x:Key="SectionHead" TargetType="TextBlock">
            <Setter Property="Foreground" Value="#6BA6FF"/>
            <Setter Property="FontSize" Value="11.5"/>
            <Setter Property="FontWeight" Value="Bold"/>
            <Setter Property="Margin" Value="0,0,0,8"/>
        </Style>

        <Style TargetType="ComboBox">
            <Setter Property="Background" Value="#1A2438"/>
            <Setter Property="Foreground" Value="#101522"/>
            <Setter Property="BorderBrush" Value="#2F4269"/>
            <Setter Property="FontSize" Value="12.5"/>
            <Setter Property="Padding" Value="8,5"/>
            <Setter Property="Height" Value="30"/>
        </Style>
    </Window.Resources>

    <Grid Margin="20,14,20,18">
        <Grid.RowDefinitions>
            <RowDefinition Height="Auto"/>
            <RowDefinition Height="*"/>
            <RowDefinition Height="Auto"/>
        </Grid.RowDefinitions>

        <!-- TOP NAVIGATION BAR -->
        <DockPanel Grid.Row="0" Margin="0,0,0,14">
            <StackPanel Orientation="Horizontal" VerticalAlignment="Center">
                <TextBlock Text="TALES OF DESTINY" FontSize="17" FontWeight="Bold" Foreground="#F6F9FF" VerticalAlignment="Center"/>
                <TextBlock Text="REBORN" FontSize="13" FontWeight="Bold" Foreground="#EBC878" Margin="8,2,0,0" VerticalAlignment="Center"/>
            </StackPanel>
            <Border Background="#121827" BorderBrush="#263657" BorderThickness="1" CornerRadius="9" Padding="4" DockPanel.Dock="Right" HorizontalAlignment="Right">
                <StackPanel Orientation="Horizontal">
                    <Button x:Name="BtnTabHome" Style="{StaticResource NavTabBtn}" Content="Home"/>
                    <Button x:Name="BtnTabSettings" Style="{StaticResource NavTabBtn}" Content="Settings (F1)" Margin="4,0,0,0"/>
                </StackPanel>
            </Border>
        </DockPanel>

        <!-- ==================== TAB 1: HOME ==================== -->
        <Grid x:Name="ViewHome" Grid.Row="1" Visibility="Visible">
            <Grid.ColumnDefinitions>
                <ColumnDefinition Width="300"/>
                <ColumnDefinition Width="20"/>
                <ColumnDefinition Width="*"/>
            </Grid.ColumnDefinitions>

            <!-- LEFT HERO CARD -->
            <Border Grid.Column="0" Background="#121827" BorderBrush="#263657" BorderThickness="1" CornerRadius="12" Padding="14">
                <StackPanel>
                    <Border CornerRadius="8" ClipToBounds="True" Background="#0A0E17" Height="285">
                        <Image x:Name="BoxartImg" Stretch="UniformToFill"/>
                    </Border>
                    <TextBlock Text="Tales of Destiny" FontSize="22" FontWeight="Bold" Foreground="#F6F9FF" Margin="2,14,0,0"/>
                    <TextBlock Text="REBORN  |  HD REMASTER BUILD" FontSize="12" FontWeight="SemiBold" Foreground="#EBC878" Margin="2,2,0,10"/>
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
                        <TextBlock Text="REMASTER PRESETS" Style="{StaticResource SectionHead}"/>
                        <CheckBox x:Name="ChkHd" Style="{StaticResource ModernCheck}" Content="Use HD Upscaled Textures &amp; Sprites (Uncheck for Original 1997 PS1)"/>
                        <CheckBox x:Name="ChkDump" Style="{StaticResource ModernCheck}" Content="Dump Unseen Textures &amp; NPC Sprites While Playing"/>
                        <CheckBox x:Name="ChkVoice" Style="{StaticResource ModernCheck}" Content="Enable Full-Game English AI Voice Acting"/>
                        <CheckBox x:Name="ChkWide" Style="{StaticResource ModernCheck}" Content="Enable Widescreen Mod (16:9)"/>
                    </StackPanel>
                </Border>

                <Border Background="#121827" BorderBrush="#263657" BorderThickness="1" CornerRadius="12" Padding="18" Margin="0,14,0,0">
                    <StackPanel>
                        <TextBlock Text="HD TEXTURE &amp; NPC UPSCALER (LOCAL GPU)" Style="{StaticResource SectionHead}"/>
                        <TextBlock x:Name="DumpCountTxt" Text="Dumped textures waiting to upscale: 0" FontSize="12.5" Foreground="#A7B8D6" Margin="0,0,0,10"/>
                        <StackPanel Orientation="Horizontal">
                            <Button x:Name="BtnUpscale" Style="{StaticResource SecondaryBtn}" Content="Upscale New" Margin="0,0,8,0"/>
                            <Button x:Name="BtnRebuildHd" Style="{StaticResource SecondaryBtn}" Content="Rebuild All (Apply Levels)" Margin="0,0,8,0"/>
                            <Button x:Name="BtnOpenHd" Style="{StaticResource SecondaryBtn}" Content="Open HD Folder"/>
                        </StackPanel>
                    </StackPanel>
                </Border>

                <Grid Margin="0,18,0,0">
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

        <!-- ==================== TAB 2: SETTINGS (ALL F1 OPTIONS) ==================== -->
        <Border x:Name="ViewSettings" Grid.Row="1" Visibility="Collapsed" Background="#121827" BorderBrush="#263657" BorderThickness="1" CornerRadius="12">
            <Grid>
                <Grid.ColumnDefinitions>
                    <ColumnDefinition Width="195"/>
                    <ColumnDefinition Width="*"/>
                </Grid.ColumnDefinitions>

                <!-- SETTINGS SUB-SIDEBAR -->
                <Border Grid.Column="0" Background="#0F1524" BorderBrush="#223150" BorderThickness="0,0,1,0" CornerRadius="12,0,0,12" Padding="12">
                    <DockPanel>
                        <StackPanel DockPanel.Dock="Top">
                            <TextBlock Text="F1 SETTINGS" FontSize="11" FontWeight="Bold" Foreground="#6BA6FF" Margin="8,4,0,8"/>
                            <Button x:Name="BtnSubGfx"  Style="{StaticResource SubNavBtn}" Content="Graphics &amp; HD"/>
                            <Button x:Name="BtnSubWide" Style="{StaticResource SubNavBtn}" Content="Widescreen"/>
                            <Button x:Name="BtnSubVoice" Style="{StaticResource SubNavBtn}" Content="Voice &amp; Audio"/>
                            <Button x:Name="BtnSubQol"  Style="{StaticResource SubNavBtn}" Content="Gameplay QoL"/>
                            <Button x:Name="BtnSubUtil" Style="{StaticResource SubNavBtn}" Content="Display &amp; Utility"/>
                        </StackPanel>
                        <StackPanel DockPanel.Dock="Bottom" VerticalAlignment="Bottom">
                            <Button x:Name="BtnResetDefaults" Style="{StaticResource SecondaryBtn}" Content="Reset F1 Defaults" Margin="0,0,0,8"/>
                            <Button x:Name="BtnPlayFromSettings" Style="{StaticResource PrimaryBtn}" Content="PLAY GAME" FontSize="13.5" Padding="12,9"/>
                        </StackPanel>
                    </DockPanel>
                </Border>

                <!-- SETTINGS SUB-PAGES -->
                <ScrollViewer Grid.Column="1" VerticalScrollBarVisibility="Auto" Padding="22,16">
                    <Grid>
                        <!-- SUB-PAGE 1: GRAPHICS & HD -->
                        <StackPanel x:Name="SubPageGfx" Visibility="Visible">
                            <TextBlock Text="GRAPHICS &amp; ENHANCEMENTS" Style="{StaticResource SectionHead}"/>
                            <Grid Margin="0,0,0,6">
                                <Grid.ColumnDefinitions>
                                    <ColumnDefinition Width="220"/>
                                    <ColumnDefinition Width="*"/>
                                </Grid.ColumnDefinitions>
                                <Grid.RowDefinitions>
                                    <RowDefinition Height="38"/>
                                </Grid.RowDefinitions>
                                <TextBlock Grid.Row="0" Grid.Column="0" Text="Graphics Renderer" Style="{StaticResource SettingLabel}"/>
                                <ComboBox x:Name="CmbRenderer" Grid.Row="0" Grid.Column="1">
                                    <ComboBoxItem Content="OpenGL (Recommended — Full F1 Overlay)"/>
                                    <ComboBoxItem Content="Vulkan (High Performance)"/>
                                    <ComboBoxItem Content="Software (Reference)"/>
                                </ComboBox>
                            </Grid>
                            <Grid Margin="0,0,0,6">
                                <Grid.ColumnDefinitions>
                                    <ColumnDefinition Width="220"/>
                                    <ColumnDefinition Width="*"/>
                                </Grid.ColumnDefinitions>
                                <Grid.RowDefinitions>
                                    <RowDefinition Height="38"/><RowDefinition Height="38"/><RowDefinition Height="38"/>
                                    <RowDefinition Height="38"/><RowDefinition Height="38"/><RowDefinition Height="38"/>
                                    <RowDefinition Height="38"/><RowDefinition Height="38"/><RowDefinition Height="38"/>
                                </Grid.RowDefinitions>

                                <TextBlock Grid.Row="0" Grid.Column="0" Text="Internal Resolution" Style="{StaticResource SettingLabel}"/>
                                <ComboBox x:Name="CmbIntRes" Grid.Row="0" Grid.Column="1">
                                    <ComboBoxItem Content="1x (Native 240p)"/><ComboBoxItem Content="2x (480p)"/>
                                    <ComboBoxItem Content="3x (720p)"/><ComboBoxItem Content="4x (960p)"/>
                                    <ComboBoxItem Content="5x (1200p)"/><ComboBoxItem Content="6x (1440p)"/>
                                    <ComboBoxItem Content="8x (1920p / 4K)"/>
                                </ComboBox>

                                <TextBlock Grid.Row="1" Grid.Column="0" Text="Display Mode" Style="{StaticResource SettingLabel}"/>
                                <ComboBox x:Name="CmbDisplayMode" Grid.Row="1" Grid.Column="1">
                                    <ComboBoxItem Content="Windowed"/>
                                    <ComboBoxItem Content="Borderless Fullscreen"/>
                                    <ComboBoxItem Content="Exclusive Fullscreen"/>
                                </ComboBox>

                                <TextBlock Grid.Row="2" Grid.Column="0" Text="Window Scale (Windowed)" Style="{StaticResource SettingLabel}"/>
                                <ComboBox x:Name="CmbWinScale" Grid.Row="2" Grid.Column="1">
                                    <ComboBoxItem Content="1x (320p)"/><ComboBoxItem Content="2x (640p)"/>
                                    <ComboBoxItem Content="3x (960p)"/><ComboBoxItem Content="4x (1280p)"/>
                                </ComboBox>

                                <TextBlock Grid.Row="3" Grid.Column="0" Text="VSync" Style="{StaticResource SettingLabel}"/>
                                <ComboBox x:Name="CmbVsync" Grid.Row="3" Grid.Column="1">
                                    <ComboBoxItem Content="Off"/><ComboBoxItem Content="On"/>
                                    <ComboBoxItem Content="Adaptive"/><ComboBoxItem Content="VRR"/>
                                </ComboBox>

                                <TextBlock Grid.Row="4" Grid.Column="0" Text="Supersampling" Style="{StaticResource SettingLabel}"/>
                                <ComboBox x:Name="CmbSupersample" Grid.Row="4" Grid.Column="1">
                                    <ComboBoxItem Content="Off (1x)"/><ComboBoxItem Content="2x Supersampling"/>
                                    <ComboBoxItem Content="3x Supersampling"/><ComboBoxItem Content="4x Supersampling"/>
                                </ComboBox>

                                <TextBlock Grid.Row="5" Grid.Column="0" Text="Texture Filtering" Style="{StaticResource SettingLabel}"/>
                                <ComboBox x:Name="CmbTexFilter" Grid.Row="5" Grid.Column="1">
                                    <ComboBoxItem Content="Nearest-Neighbor (Sharp)"/><ComboBoxItem Content="Bilinear (Smooth)"/>
                                    <ComboBoxItem Content="Stable World"/><ComboBoxItem Content="xBR (Pixel Upscale)"/>
                                </ComboBox>

                                <TextBlock Grid.Row="6" Grid.Column="0" Text="Anti-Aliasing" Style="{StaticResource SettingLabel}"/>
                                <ComboBox x:Name="CmbAA" Grid.Row="6" Grid.Column="1">
                                    <ComboBoxItem Content="Off"/><ComboBoxItem Content="FXAA"/><ComboBoxItem Content="FXAA HQ"/>
                                </ComboBox>

                                <TextBlock Grid.Row="7" Grid.Column="0" Text="Dithering / Color Depth" Style="{StaticResource SettingLabel}"/>
                                <ComboBox x:Name="CmbDither" Grid.Row="7" Grid.Column="1">
                                    <ComboBoxItem Content="Off (True Color 24-bit)"/>
                                    <ComboBoxItem Content="Console (PS1 15-bit Dither)"/>
                                    <ComboBoxItem Content="Fine Dithering"/>
                                </ComboBox>

                                <TextBlock Grid.Row="8" Grid.Column="0" Text="CRT Shader Filter" Style="{StaticResource SettingLabel}"/>
                                <ComboBox x:Name="CmbCrt" Grid.Row="8" Grid.Column="1">
                                    <ComboBoxItem Content="Off (Raw)"/><ComboBoxItem Content="CRT"/>
                                    <ComboBoxItem Content="Composite"/><ComboBoxItem Content="Trinitron"/>
                                </ComboBox>
                            </Grid>

                            <CheckBox x:Name="ChkFrameGen" Style="{StaticResource ModernCheck}" Content="Frame Generation / Interpolation"/>
                            <CheckBox x:Name="ChkDisplaySmooth" Style="{StaticResource ModernCheck}" Content="Display Smoothing (Bilinear Presentation)"/>
                            <CheckBox x:Name="ChkPgxp" Style="{StaticResource ModernCheck}" Content="PGXP Geometry Correction (Reduces PS1 polygon wobble)"/>
                            <CheckBox x:Name="ChkScanlines" Style="{StaticResource ModernCheck}" Content="Scanlines Overlay"/>

                            <TextBlock Text="HD REMASTER TEXTURES &amp; SPRITES" Style="{StaticResource SectionHead}" Margin="0,14,0,6"/>
                            <CheckBox x:Name="ChkHdSet" Style="{StaticResource ModernCheck}" Content="Use HD Upscaled Textures &amp; Sprites (Uncheck for Original PS1)"/>
                            <CheckBox x:Name="ChkDumpSet" Style="{StaticResource ModernCheck}" Content="Dump New Textures &amp; NPC Sprites While Playing"/>

                            <Grid Margin="0,8,0,8">
                                <Grid.ColumnDefinitions>
                                    <ColumnDefinition Width="220"/>
                                    <ColumnDefinition Width="*"/>
                                </Grid.ColumnDefinitions>
                                <Grid.RowDefinitions>
                                    <RowDefinition Height="38"/>
                                    <RowDefinition Height="38"/>
                                </Grid.RowDefinitions>

                                <TextBlock Grid.Row="0" Grid.Column="0" Text="Sprite &amp; NPC Upscale Level" Style="{StaticResource SettingLabel}"/>
                                <ComboBox x:Name="CmbSpriteUpscale" Grid.Row="0" Grid.Column="1">
                                    <ComboBoxItem Content="Original (Skip Sprites — Crisp 1997 Pixel Art)"/>
                                    <ComboBoxItem Content="2x Crisp Pixel (Nearest-Neighbor, Zero Blur)"/>
                                    <ComboBoxItem Content="2x Subtle AI (Clean Edges, Preserves Pixel Feel)"/>
                                    <ComboBoxItem Content="3x Balanced AI (Smooth Anime)"/>
                                    <ComboBoxItem Content="4x Crisp AI (High-Res Anime)"/>
                                    <ComboBoxItem Content="4x Painterly AI (Maximum Smoothing)"/>
                                </ComboBox>

                                <TextBlock Grid.Row="1" Grid.Column="0" Text="Background / Portrait Level" Style="{StaticResource SettingLabel}"/>
                                <ComboBox x:Name="CmbBgUpscale" Grid.Row="1" Grid.Column="1">
                                    <ComboBoxItem Content="Original (Skip Backgrounds)"/>
                                    <ComboBoxItem Content="2x Subtle AI"/>
                                    <ComboBoxItem Content="3x Balanced AI"/>
                                    <ComboBoxItem Content="4x Crisp AI"/>
                                    <ComboBoxItem Content="4x Painterly AI (Recommended)"/>
                                </ComboBox>
                            </Grid>
                            <Button x:Name="BtnRebuildHdSet" Style="{StaticResource SecondaryBtn}" Content="Rebuild HD Pack Now with Selected Levels" HorizontalAlignment="Left" Margin="0,2,0,4"/>
                        </StackPanel>

                        <!-- SUB-PAGE 2: WIDESCREEN -->
                        <StackPanel x:Name="SubPageWide" Visibility="Collapsed">
                            <TextBlock Text="WIDESCREEN MOD / PATCH" Style="{StaticResource SectionHead}"/>
                            <CheckBox x:Name="ChkWideSet" Style="{StaticResource ModernCheck}" Content="Enable Widescreen Mod / Patch"/>
                            <Grid Margin="0,8,0,8">
                                <Grid.ColumnDefinitions>
                                    <ColumnDefinition Width="220"/>
                                    <ColumnDefinition Width="*"/>
                                </Grid.ColumnDefinitions>
                                <Grid.RowDefinitions>
                                    <RowDefinition Height="40"/><RowDefinition Height="40"/>
                                </Grid.RowDefinitions>
                                <TextBlock Grid.Row="0" Grid.Column="0" Text="Aspect Ratio Preset" Style="{StaticResource SettingLabel}"/>
                                <ComboBox x:Name="CmbAspect" Grid.Row="0" Grid.Column="1">
                                    <ComboBoxItem Content="4:3 (Original)"/>
                                    <ComboBoxItem Content="16:9 (Widescreen)"/>
                                    <ComboBoxItem Content="16:10 (Widescreen)"/>
                                    <ComboBoxItem Content="21:9 (Ultrawide)"/>
                                    <ComboBoxItem Content="Adaptive (Fit Window)"/>
                                </ComboBox>

                                <TextBlock Grid.Row="1" Grid.Column="0" Text="Projection Mode" Style="{StaticResource SettingLabel}"/>
                                <ComboBox x:Name="CmbProj" Grid.Row="1" Grid.Column="1">
                                    <ComboBoxItem Content="GTE Squash (Standard Widescreen Hack)"/>
                                    <ComboBoxItem Content="Native-Wide (Experimental)"/>
                                </ComboBox>
                            </Grid>
                            <CheckBox x:Name="ChkPropHud" Style="{StaticResource ModernCheck}" Content="Keep HUD &amp; Menus Proportional (Prevents UI stretching)"/>
                        </StackPanel>

                        <!-- SUB-PAGE 3: VOICE & AUDIO -->
                        <StackPanel x:Name="SubPageVoice" Visibility="Collapsed">
                            <TextBlock Text="VOICE ACTING &amp; AUDIO" Style="{StaticResource SectionHead}"/>

                            <Grid Margin="0,0,0,8">
                                <Grid.ColumnDefinitions>
                                    <ColumnDefinition Width="210"/><ColumnDefinition Width="*"/><ColumnDefinition Width="65"/>
                                </Grid.ColumnDefinitions>
                                <TextBlock Grid.Column="0" Text="Game Master Volume" Style="{StaticResource SettingLabel}"/>
                                <Slider x:Name="SldMasterVol" Grid.Column="1" Minimum="0" Maximum="100" TickFrequency="5" IsSnapToTickEnabled="True" VerticalAlignment="Center"/>
                                <TextBlock x:Name="TxtMasterVol" Grid.Column="2" Text="100%" Foreground="#74B9FF" HorizontalAlignment="Right" VerticalAlignment="Center"/>
                            </Grid>

                            <CheckBox x:Name="ChkVoiceSet" Style="{StaticResource ModernCheck}" Content="Enable Full-Game English Voice Acting (12,745 clips)"/>

                            <Grid Margin="0,6,0,6">
                                <Grid.ColumnDefinitions>
                                    <ColumnDefinition Width="210"/><ColumnDefinition Width="*"/><ColumnDefinition Width="65"/>
                                </Grid.ColumnDefinitions>
                                <Grid.RowDefinitions>
                                    <RowDefinition Height="36"/><RowDefinition Height="36"/>
                                </Grid.RowDefinitions>
                                <TextBlock Grid.Row="0" Grid.Column="0" Text="Voice Volume" Style="{StaticResource SettingLabel}"/>
                                <Slider x:Name="SldVoiceVol" Grid.Row="0" Grid.Column="1" Minimum="0" Maximum="100" TickFrequency="5" IsSnapToTickEnabled="True" VerticalAlignment="Center"/>
                                <TextBlock x:Name="TxtVoiceVol" Grid.Row="0" Grid.Column="2" Text="85%" Foreground="#74B9FF" HorizontalAlignment="Right" VerticalAlignment="Center"/>

                                <TextBlock Grid.Row="1" Grid.Column="0" Text="Voice Start Delay" Style="{StaticResource SettingLabel}"/>
                                <Slider x:Name="SldVoiceDelay" Grid.Row="1" Grid.Column="1" Minimum="0" Maximum="1500" TickFrequency="25" IsSnapToTickEnabled="True" VerticalAlignment="Center"/>
                                <TextBlock x:Name="TxtVoiceDelay" Grid.Row="1" Grid.Column="2" Text="250 ms" Foreground="#74B9FF" HorizontalAlignment="Right" VerticalAlignment="Center"/>
                            </Grid>

                            <CheckBox x:Name="ChkBgmDuck" Style="{StaticResource ModernCheck}" Content="Auto-Duck Game Audio While Speaking"/>
                            <Grid Margin="0,0,0,8">
                                <Grid.ColumnDefinitions>
                                    <ColumnDefinition Width="210"/><ColumnDefinition Width="*"/><ColumnDefinition Width="65"/>
                                </Grid.ColumnDefinitions>
                                <TextBlock Grid.Column="0" Text="Ducking Strength" Style="{StaticResource SettingLabel}"/>
                                <Slider x:Name="SldDuckPct" Grid.Column="1" Minimum="10" Maximum="85" TickFrequency="5" IsSnapToTickEnabled="True" VerticalAlignment="Center"/>
                                <TextBlock x:Name="TxtDuckPct" Grid.Column="2" Text="-45%" Foreground="#74B9FF" HorizontalAlignment="Right" VerticalAlignment="Center"/>
                            </Grid>

                            <CheckBox x:Name="ChkAutoAdv" Style="{StaticResource ModernCheck}" Content="Auto-Advance Text After Voice (Including silent '...' lines)"/>
                            <Grid Margin="0,0,0,4">
                                <Grid.ColumnDefinitions>
                                    <ColumnDefinition Width="210"/><ColumnDefinition Width="*"/><ColumnDefinition Width="65"/>
                                </Grid.ColumnDefinitions>
                                <TextBlock Grid.Column="0" Text="Post-Voice Pause" Style="{StaticResource SettingLabel}"/>
                                <Slider x:Name="SldAutoAdvDelay" Grid.Column="1" Minimum="0" Maximum="1500" TickFrequency="50" IsSnapToTickEnabled="True" VerticalAlignment="Center"/>
                                <TextBlock x:Name="TxtAutoAdvDelay" Grid.Column="2" Text="400 ms" Foreground="#74B9FF" HorizontalAlignment="Right" VerticalAlignment="Center"/>
                            </Grid>
                        </StackPanel>

                        <!-- SUB-PAGE 4: GAMEPLAY QoL -->
                        <StackPanel x:Name="SubPageQol" Visibility="Collapsed">
                            <TextBlock Text="GAMEPLAY QUALITY-OF-LIFE" Style="{StaticResource SectionHead}"/>
                            <Grid Margin="0,0,0,8">
                                <Grid.ColumnDefinitions>
                                    <ColumnDefinition Width="220"/>
                                    <ColumnDefinition Width="*"/>
                                </Grid.ColumnDefinitions>
                                <Grid.RowDefinitions>
                                    <RowDefinition Height="38"/><RowDefinition Height="38"/>
                                    <RowDefinition Height="38"/><RowDefinition Height="38"/>
                                </Grid.RowDefinitions>

                                <TextBlock Grid.Row="0" Grid.Column="0" Text="Random Encounters" Style="{StaticResource SettingLabel}"/>
                                <ComboBox x:Name="CmbEnc" Grid.Row="0" Grid.Column="1">
                                    <ComboBoxItem Content="Normal (Original PS1 Rate)"/>
                                    <ComboBoxItem Content="Half Random Encounters"/>
                                    <ComboBoxItem Content="No Random Encounters (Bosses/Events Still Trigger)"/>
                                </ComboBox>

                                <TextBlock Grid.Row="1" Grid.Column="0" Text="Battle EXP Multiplier" Style="{StaticResource SettingLabel}"/>
                                <ComboBox x:Name="CmbExp" Grid.Row="1" Grid.Column="1">
                                    <ComboBoxItem Content="1x (Original)"/><ComboBoxItem Content="2x"/>
                                    <ComboBoxItem Content="3x"/><ComboBoxItem Content="4x"/>
                                </ComboBox>

                                <TextBlock Grid.Row="2" Grid.Column="0" Text="Gald Multiplier" Style="{StaticResource SettingLabel}"/>
                                <ComboBox x:Name="CmbGald" Grid.Row="2" Grid.Column="1">
                                    <ComboBoxItem Content="1x (Original)"/><ComboBoxItem Content="2x"/>
                                    <ComboBoxItem Content="3x"/><ComboBoxItem Content="4x"/>
                                </ComboBox>

                                <TextBlock Grid.Row="3" Grid.Column="0" Text="Lens Multiplier" Style="{StaticResource SettingLabel}"/>
                                <ComboBox x:Name="CmbLens" Grid.Row="3" Grid.Column="1">
                                    <ComboBoxItem Content="1x (Original)"/><ComboBoxItem Content="2x"/>
                                    <ComboBoxItem Content="3x"/><ComboBoxItem Content="4x"/>
                                </ComboBox>
                            </Grid>

                            <CheckBox x:Name="ChkAutoDash" Style="{StaticResource ModernCheck}" Content="Auto-Dash (Always Run when moving with D-pad)"/>

                            <Grid Margin="0,6,0,6">
                                <Grid.ColumnDefinitions>
                                    <ColumnDefinition Width="210"/><ColumnDefinition Width="*"/><ColumnDefinition Width="65"/>
                                </Grid.ColumnDefinitions>
                                <TextBlock Grid.Column="0" Text="Fast-Forward Speed (F9)" Style="{StaticResource SettingLabel}"/>
                                <Slider x:Name="SldFfSpeed" Grid.Column="1" Minimum="15" Maximum="50" TickFrequency="5" IsSnapToTickEnabled="True" VerticalAlignment="Center"/>
                                <TextBlock x:Name="TxtFfSpeed" Grid.Column="2" Text="3.0x" Foreground="#74B9FF" HorizontalAlignment="Right" VerticalAlignment="Center"/>
                            </Grid>

                            <CheckBox x:Name="ChkRewind" Style="{StaticResource ModernCheck}" Content="Enable Instant Rewind (F8 Key)"/>
                            <CheckBox x:Name="ChkAutoHeal" Style="{StaticResource ModernCheck}" Content="Auto-Heal Lead HP / TP (Outside Combat)"/>
                        </StackPanel>

                        <!-- SUB-PAGE 5: DISPLAY & UTILITY -->
                        <StackPanel x:Name="SubPageUtil" Visibility="Collapsed">
                            <TextBlock Text="DISPLAY &amp; UTILITY" Style="{StaticResource SectionHead}"/>
                            <CheckBox x:Name="ChkFpsHud" Style="{StaticResource ModernCheck}" Content="Show In-Game FPS / Frame-Time / Resolution HUD Pill"/>
                            <CheckBox x:Name="ChkPauseMenu" Style="{StaticResource ModernCheck}" Content="Pause Game While F1 Menu Is Open"/>

                            <TextBlock Text="ADVANCED SETUP" Style="{StaticResource SectionHead}" Margin="0,16,0,8"/>
                            <TextBlock Text="Need to change BIOS, Disc image, Memory Cards, or Controller bindings?" FontSize="12.5" Foreground="#9BB0D4" Margin="0,0,0,10"/>
                            <StackPanel Orientation="Horizontal">
                                <Button x:Name="BtnOrigLauncher" Style="{StaticResource SecondaryBtn}" Content="Open BIOS / Disc / Controller Setup" Margin="0,0,10,0"/>
                                <Button x:Name="BtnOpenBuildDir" Style="{StaticResource SecondaryBtn}" Content="Open Game Folder"/>
                            </StackPanel>

                            <TextBlock Text="In-Game Hotkeys: F1 = Settings | F8 = Rewind | F9 = Fast-Forward | F10 = Classic Menu" FontSize="12" Foreground="#7C91B8" Margin="0,20,0,0"/>
                        </StackPanel>
                    </Grid>
                </ScrollViewer>
            </Grid>
        </Border>

        <!-- BOTTOM UPDATER STATUS BAR + PROGRESS BAR -->
        <Border Grid.Row="2" Background="#101522" BorderBrush="#263657" BorderThickness="1" CornerRadius="10" Padding="14,10" Margin="0,14,0,0">
            <Grid>
                <Grid.RowDefinitions>
                    <RowDefinition Height="Auto"/>
                    <RowDefinition Height="8"/>
                    <RowDefinition Height="Auto"/>
                </Grid.RowDefinitions>
                <DockPanel Grid.Row="0">
                    <TextBlock x:Name="StatusTxt" Text="Ready. All Settings sync automatically with the in-game F1 menu." FontSize="12.5" Foreground="#C7D3E8" VerticalAlignment="Center"/>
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

# Grab named controls
$BtnTabHome          = $win.FindName("BtnTabHome")
$BtnTabSettings      = $win.FindName("BtnTabSettings")
$ViewHome            = $win.FindName("ViewHome")
$ViewSettings        = $win.FindName("ViewSettings")

$BoxartImg           = $win.FindName("BoxartImg")
$VerBadge            = $win.FindName("VerBadge")
$VoiceBadge          = $win.FindName("VoiceBadge")
$HdBadge             = $win.FindName("HdBadge")
$ChkHd               = $win.FindName("ChkHd")
$ChkDump             = $win.FindName("ChkDump")
$ChkVoice            = $win.FindName("ChkVoice")
$ChkWide             = $win.FindName("ChkWide")
$DumpCountTxt        = $win.FindName("DumpCountTxt")
$BtnUpscale          = $win.FindName("BtnUpscale")
$BtnRebuildHd        = $win.FindName("BtnRebuildHd")
$BtnRebuildHdSet     = $win.FindName("BtnRebuildHdSet")
$BtnOpenHd           = $win.FindName("BtnOpenHd")
$BtnPlay             = $win.FindName("BtnPlay")
$BtnUpdate           = $win.FindName("BtnUpdate")
$StatusTxt           = $win.FindName("StatusTxt")
$ProgressPctTxt      = $win.FindName("ProgressPctTxt")
$UpdateProgress      = $win.FindName("UpdateProgress")

# Settings sub-navigation
$BtnSubGfx           = $win.FindName("BtnSubGfx")
$BtnSubWide          = $win.FindName("BtnSubWide")
$BtnSubVoice         = $win.FindName("BtnSubVoice")
$BtnSubQol           = $win.FindName("BtnSubQol")
$BtnSubUtil          = $win.FindName("BtnSubUtil")
$SubPageGfx          = $win.FindName("SubPageGfx")
$SubPageWide         = $win.FindName("SubPageWide")
$SubPageVoice        = $win.FindName("SubPageVoice")
$SubPageQol          = $win.FindName("SubPageQol")
$SubPageUtil         = $win.FindName("SubPageUtil")
$BtnResetDefaults    = $win.FindName("BtnResetDefaults")
$BtnPlayFromSettings = $win.FindName("BtnPlayFromSettings")

# Graphics & HD controls
$CmbRenderer         = $win.FindName("CmbRenderer")
$CmbIntRes           = $win.FindName("CmbIntRes")
$CmbDisplayMode      = $win.FindName("CmbDisplayMode")
$CmbWinScale         = $win.FindName("CmbWinScale")
$CmbVsync            = $win.FindName("CmbVsync")
$CmbSupersample      = $win.FindName("CmbSupersample")
$CmbTexFilter        = $win.FindName("CmbTexFilter")
$CmbAA               = $win.FindName("CmbAA")
$CmbDither           = $win.FindName("CmbDither")
$CmbCrt              = $win.FindName("CmbCrt")
$ChkFrameGen         = $win.FindName("ChkFrameGen")
$ChkDisplaySmooth    = $win.FindName("ChkDisplaySmooth")
$ChkPgxp             = $win.FindName("ChkPgxp")
$ChkScanlines        = $win.FindName("ChkScanlines")
$ChkHdSet            = $win.FindName("ChkHdSet")
$ChkDumpSet          = $win.FindName("ChkDumpSet")
$CmbSpriteUpscale    = $win.FindName("CmbSpriteUpscale")
$CmbBgUpscale        = $win.FindName("CmbBgUpscale")

# Widescreen controls
$ChkWideSet          = $win.FindName("ChkWideSet")
$CmbAspect           = $win.FindName("CmbAspect")
$CmbProj             = $win.FindName("CmbProj")
$ChkPropHud          = $win.FindName("ChkPropHud")

# Voice & Audio controls
$SldMasterVol        = $win.FindName("SldMasterVol")
$TxtMasterVol        = $win.FindName("TxtMasterVol")
$ChkVoiceSet         = $win.FindName("ChkVoiceSet")
$SldVoiceVol         = $win.FindName("SldVoiceVol")
$TxtVoiceVol         = $win.FindName("TxtVoiceVol")
$SldVoiceDelay       = $win.FindName("SldVoiceDelay")
$TxtVoiceDelay       = $win.FindName("TxtVoiceDelay")
$ChkBgmDuck          = $win.FindName("ChkBgmDuck")
$SldDuckPct          = $win.FindName("SldDuckPct")
$TxtDuckPct          = $win.FindName("TxtDuckPct")
$ChkAutoAdv          = $win.FindName("ChkAutoAdv")
$SldAutoAdvDelay     = $win.FindName("SldAutoAdvDelay")
$TxtAutoAdvDelay     = $win.FindName("TxtAutoAdvDelay")

# Gameplay QoL controls
$CmbEnc              = $win.FindName("CmbEnc")
$CmbExp              = $win.FindName("CmbExp")
$CmbGald             = $win.FindName("CmbGald")
$CmbLens             = $win.FindName("CmbLens")
$ChkAutoDash         = $win.FindName("ChkAutoDash")
$SldFfSpeed          = $win.FindName("SldFfSpeed")
$TxtFfSpeed          = $win.FindName("TxtFfSpeed")
$ChkRewind           = $win.FindName("ChkRewind")
$ChkAutoHeal         = $win.FindName("ChkAutoHeal")

# Display & Utility controls
$ChkFpsHud           = $win.FindName("ChkFpsHud")
$ChkPauseMenu        = $win.FindName("ChkPauseMenu")
$BtnOrigLauncher     = $win.FindName("BtnOrigLauncher")
$BtnOpenBuildDir     = $win.FindName("BtnOpenBuildDir")

# -------------------- Navigation Helpers --------------------
$BrushActiveBg   = New-Object System.Windows.Media.SolidColorBrush ([System.Windows.Media.Color]::FromRgb(45, 122, 246))
$BrushSubActive  = New-Object System.Windows.Media.SolidColorBrush ([System.Windows.Media.Color]::FromRgb(32, 54, 96))
$BrushTrans      = [System.Windows.Media.Brushes]::Transparent
$BrushWhite      = [System.Windows.Media.Brushes]::White
$BrushMuted      = New-Object System.Windows.Media.SolidColorBrush ([System.Windows.Media.Color]::FromRgb(155, 176, 212))

function Set-MainTab([string]$tab) {
    $isHome = ($tab -eq "home")
    $ViewHome.Visibility     = if ($isHome) { "Visible" } else { "Collapsed" }
    $ViewSettings.Visibility = if ($isHome) { "Collapsed" } else { "Visible" }
    $BtnTabHome.Background     = if ($isHome) { $BrushActiveBg } else { $BrushTrans }
    $BtnTabHome.Foreground     = if ($isHome) { $BrushWhite } else { $BrushMuted }
    $BtnTabSettings.Background = if (-not $isHome) { $BrushActiveBg } else { $BrushTrans }
    $BtnTabSettings.Foreground = if (-not $isHome) { $BrushWhite } else { $BrushMuted }
}

function Set-SubPage([string]$page) {
    $pages = @{
        gfx   = @($BtnSubGfx,   $SubPageGfx)
        wide  = @($BtnSubWide,  $SubPageWide)
        voice = @($BtnSubVoice, $SubPageVoice)
        qol   = @($BtnSubQol,   $SubPageQol)
        util  = @($BtnSubUtil,  $SubPageUtil)
    }
    foreach ($k in $pages.Keys) {
        $active = ($k -eq $page)
        $pages[$k][0].Background = if ($active) { $BrushSubActive } else { $BrushTrans }
        $pages[$k][0].Foreground = if ($active) { $BrushWhite } else { $BrushMuted }
        $pages[$k][1].Visibility = if ($active) { "Visible" } else { "Collapsed" }
    }
}

$BtnTabHome.Add_Click({ Set-MainTab "home" })
$BtnTabSettings.Add_Click({ Set-MainTab "settings" })
$BtnSubGfx.Add_Click({ Set-SubPage "gfx" })
$BtnSubWide.Add_Click({ Set-SubPage "wide" })
$BtnSubVoice.Add_Click({ Set-SubPage "voice" })
$BtnSubQol.Add_Click({ Set-SubPage "qol" })
$BtnSubUtil.Add_Click({ Set-SubPage "util" })
Set-MainTab "home"
Set-SubPage "gfx"

# -------------------- Load Boxart & Badges --------------------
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

# -------------------- Load & Save All F1 Settings --------------------
$script:LoadingUI = $true

function Load-AllSettings {
    $script:LoadingUI = $true
    $tod = Read-TomlMap $TodSettingsFile
    $eng = Read-TomlMap $EngSettingsFile

    # Engine [video] & [audio]
    $rendList = @("opengl", "vulkan", "software")
    $rendVal  = if ($eng.ContainsKey("video.renderer")) { $eng["video.renderer"].ToLowerInvariant() } else { "opengl" }
    $rendIdx  = [Array]::IndexOf($rendList, $rendVal); if ($rendIdx -lt 0) { $rendIdx = 0 }
    $CmbRenderer.SelectedIndex = $rendIdx

    $resList = @("1x", "2x", "3x", "4x", "5x", "6x", "8x")
    $resVal = if ($eng.ContainsKey("video.internal_resolution")) { $eng["video.internal_resolution"].ToLowerInvariant() } else { "4x" }
    $resIdx = [Array]::IndexOf($resList, $resVal); if ($resIdx -lt 0) { $resIdx = 3 }
    $CmbIntRes.SelectedIndex = $resIdx

    $CmbDisplayMode.SelectedIndex = To-Int $eng["video.fullscreen"] 0 0 2

    $winW = To-Int $eng["video.window_width"] 960 320 1280
    $CmbWinScale.SelectedIndex = if ($winW -le 480) { 0 } elseif ($winW -le 800) { 1 } elseif ($winW -le 1120) { 2 } else { 3 }

    $vsMap = @("off", "on", "adaptive", "vrr")
    $vsVal = if ($eng.ContainsKey("video.vsync")) { $eng["video.vsync"].ToLowerInvariant() } else { "on" }
    $vsIdx = [Array]::IndexOf($vsMap, $vsVal); if ($vsIdx -lt 0) { $vsIdx = 1 }
    $CmbVsync.SelectedIndex = $vsIdx

    $ssVal = 1.0
    if ($eng.ContainsKey("video.supersample")) { [double]::TryParse($eng["video.supersample"], [ref]$ssVal) | Out-Null }
    $CmbSupersample.SelectedIndex = if ($ssVal -ge 3.5) { 3 } elseif ($ssVal -ge 2.5) { 2 } elseif ($ssVal -ge 1.5) { 1 } else { 0 }

    $tfMap = @("nearest", "bilinear", "stable", "xbr")
    $tfVal = if ($eng.ContainsKey("video.texture_filtering")) { $eng["video.texture_filtering"].ToLowerInvariant() } else { "nearest" }
    $tfIdx = [Array]::IndexOf($tfMap, $tfVal); if ($tfIdx -lt 0) { $tfIdx = 0 }
    $CmbTexFilter.SelectedIndex = $tfIdx

    $aaMap = @("off", "fxaa", "fxaa_hq")
    $aaVal = if ($eng.ContainsKey("video.antialiasing_mode")) { $eng["video.antialiasing_mode"].ToLowerInvariant() } else { "fxaa_hq" }
    $aaIdx = [Array]::IndexOf($aaMap, $aaVal); if ($aaIdx -lt 0) { $aaIdx = 0 }
    $CmbAA.SelectedIndex = $aaIdx

    $dtMap = @("off", "on", "fine")
    $dtVal = if ($eng.ContainsKey("video.dithering")) { $eng["video.dithering"].ToLowerInvariant() } else { "on" }
    $dtIdx = [Array]::IndexOf($dtMap, $dtVal); if ($dtIdx -lt 0) { $dtIdx = 1 }
    $CmbDither.SelectedIndex = $dtIdx

    $crtMap = @("raw", "crt", "composite", "trinitron")
    $crtVal = if ($eng.ContainsKey("video.crt_filter")) { $eng["video.crt_filter"].ToLowerInvariant() } else { "raw" }
    $crtIdx = [Array]::IndexOf($crtMap, $crtVal); if ($crtIdx -lt 0) { $crtIdx = 0 }
    $CmbCrt.SelectedIndex = $crtIdx

    $ChkFrameGen.IsChecked      = To-Bool $eng["video.frame_generation"] $false
    $ChkDisplaySmooth.IsChecked = To-Bool $eng["video.antialiasing"] $false
    $ChkPgxp.IsChecked          = To-Bool $eng["video.geometry_correction"] $false
    $ChkScanlines.IsChecked     = To-Bool $eng["video.scanlines"] $false

    $mVol = To-Int $eng["audio.volume"] 100 0 100
    $SldMasterVol.Value = $mVol
    $TxtMasterVol.Text  = "$mVol%"

    # HD Textures & Upscale Levels
    $hdOn   = To-Bool $tod["hd_textures.enabled"] $true
    $dumpOn = To-Bool $tod["hd_textures.dump_enabled"] $false
    $ChkHd.IsChecked      = $hdOn;   $ChkHdSet.IsChecked   = $hdOn
    $ChkDump.IsChecked    = $dumpOn; $ChkDumpSet.IsChecked = $dumpOn

    $up = Read-TomlMap $HdUpscaleFile
    $spModes = @("original", "pixel_2x", "ai_2x", "ai_3x", "ai_4x", "anime_4x")
    $spVal   = if ($up.ContainsKey("hd_textures.sprite_upscale_mode")) { $up["hd_textures.sprite_upscale_mode"].ToLowerInvariant() } else { "ai_2x" }
    $spIdx   = [Array]::IndexOf($spModes, $spVal); if ($spIdx -lt 0) { $spIdx = 2 }
    $CmbSpriteUpscale.SelectedIndex = $spIdx

    $bgModes = @("original", "ai_2x", "ai_3x", "ai_4x", "anime_4x")
    $bgVal   = if ($up.ContainsKey("hd_textures.bg_upscale_mode")) { $up["hd_textures.bg_upscale_mode"].ToLowerInvariant() } else { "anime_4x" }
    $bgIdx   = [Array]::IndexOf($bgModes, $bgVal); if ($bgIdx -lt 0) { $bgIdx = 4 }
    $CmbBgUpscale.SelectedIndex = $bgIdx

    # Widescreen
    $wsOn = To-Bool $tod["widescreen.enabled"] $false
    $ChkWide.IsChecked    = $wsOn; $ChkWideSet.IsChecked = $wsOn
    $CmbAspect.SelectedIndex = To-Int $tod["widescreen.aspect_preset"] 1 0 4
    $CmbProj.SelectedIndex   = if (To-Bool $tod["widescreen.native_wide"] $false) { 1 } else { 0 }
    $ChkPropHud.IsChecked    = To-Bool $tod["widescreen.proportional_hud"] $true

    # Voice Acting
    $vaOn = To-Bool $tod["voice_acting.enabled"] $true
    $ChkVoice.IsChecked   = $vaOn; $ChkVoiceSet.IsChecked = $vaOn

    $vVol = To-Int $tod["voice_acting.volume_pct"] 85 0 100
    $SldVoiceVol.Value = $vVol; $TxtVoiceVol.Text = "$vVol%"

    $vDel = To-Int $tod["voice_acting.delay_ms"] 250 0 1500
    $SldVoiceDelay.Value = $vDel; $TxtVoiceDelay.Text = "$vDel ms"

    $ChkBgmDuck.IsChecked = To-Bool $tod["voice_acting.bgm_duck_enabled"] $true
    $dPct = To-Int $tod["voice_acting.bgm_duck_pct"] 45 10 85
    $SldDuckPct.Value = $dPct; $TxtDuckPct.Text = "-$dPct%"

    $ChkAutoAdv.IsChecked = To-Bool $tod["voice_acting.auto_advance"] $false
    $aDel = To-Int $tod["voice_acting.auto_advance_delay_ms"] 400 0 1500
    $SldAutoAdvDelay.Value = $aDel; $TxtAutoAdvDelay.Text = "$aDel ms"

    # Gameplay QoL
    $CmbEnc.SelectedIndex  = To-Int $tod["gameplay_qol.encounter_mode"] 0 0 2
    $CmbExp.SelectedIndex  = (To-Int $tod["gameplay_qol.exp_mult"] 1 1 4) - 1
    $CmbGald.SelectedIndex = (To-Int $tod["gameplay_qol.gald_mult"] 1 1 4) - 1
    $CmbLens.SelectedIndex = (To-Int $tod["gameplay_qol.lens_mult"] 1 1 4) - 1
    $ChkAutoDash.IsChecked = To-Bool $tod["gameplay_qol.auto_dash"] $false

    $ff = To-Int $tod["gameplay_qol.fast_forward_speed_x10"] 30 15 50
    $SldFfSpeed.Value = $ff; $TxtFfSpeed.Text = ("{0:0.0}x" -f ($ff / 10.0))

    $ChkRewind.IsChecked   = To-Bool $tod["gameplay_qol.rewind_enabled"] $false
    $ChkAutoHeal.IsChecked = To-Bool $tod["gameplay_qol.auto_heal_lead"] $false

    # Display & Utility
    $ChkFpsHud.IsChecked    = To-Bool $tod["menu.show_fps_hud"] $false
    $ChkPauseMenu.IsChecked = To-Bool $tod["menu.pause_in_menu"] $true

    $script:LoadingUI = $false
}

function Save-AllSettings {
    if ($script:LoadingUI) { return }

    # 1. Save engine settings.toml
    $rendVals = @('"opengl"', '"vulkan"', '"software"')
    $resVals = @('"1x"', '"2x"', '"3x"', '"4x"', '"5x"', '"6x"', '"8x"')
    $winVals = @("320", "640", "960", "1280")
    $vsVals  = @('"off"', '"on"', '"adaptive"', '"vrr"')
    $ssVals  = @('"1.0"', '"2.0"', '"3.0"', '"4.0"')
    $tfVals  = @('"nearest"', '"bilinear"', '"stable"', '"xbr"')
    $aaVals  = @('"off"', '"fxaa"', '"fxaa_hq"')
    $dtVals  = @('"off"', '"on"', '"fine"')
    $crtVals = @('"raw"', '"crt"', '"composite"', '"trinitron"')

    Set-TomlKey $EngSettingsFile "video" "renderer"            $rendVals[[Math]::Max(0, $CmbRenderer.SelectedIndex)]
    Set-TomlKey $EngSettingsFile "video" "internal_resolution" $resVals[[Math]::Max(0, $CmbIntRes.SelectedIndex)]
    Set-TomlKey $EngSettingsFile "video" "fullscreen"          ([string][Math]::Max(0, $CmbDisplayMode.SelectedIndex))
    Set-TomlKey $EngSettingsFile "video" "window_width"        $winVals[[Math]::Max(0, $CmbWinScale.SelectedIndex)]
    Set-TomlKey $EngSettingsFile "video" "vsync"               $vsVals[[Math]::Max(0, $CmbVsync.SelectedIndex)]
    Set-TomlKey $EngSettingsFile "video" "supersample"         $ssVals[[Math]::Max(0, $CmbSupersample.SelectedIndex)]
    Set-TomlKey $EngSettingsFile "video" "texture_filtering"   $tfVals[[Math]::Max(0, $CmbTexFilter.SelectedIndex)]
    Set-TomlKey $EngSettingsFile "video" "antialiasing_mode"   $aaVals[[Math]::Max(0, $CmbAA.SelectedIndex)]
    Set-TomlKey $EngSettingsFile "video" "dithering"           $dtVals[[Math]::Max(0, $CmbDither.SelectedIndex)]
    Set-TomlKey $EngSettingsFile "video" "crt_filter"          $crtVals[[Math]::Max(0, $CmbCrt.SelectedIndex)]
    Set-TomlKey $EngSettingsFile "video" "frame_generation"    $(if ($ChkFrameGen.IsChecked) { "true" } else { "false" })
    Set-TomlKey $EngSettingsFile "video" "antialiasing"        $(if ($ChkDisplaySmooth.IsChecked) { "true" } else { "false" })
    Set-TomlKey $EngSettingsFile "video" "geometry_correction" $(if ($ChkPgxp.IsChecked) { "true" } else { "false" })
    Set-TomlKey $EngSettingsFile "video" "scanlines"           $(if ($ChkScanlines.IsChecked) { "true" } else { "false" })
    Set-TomlKey $EngSettingsFile "audio" "volume"              ([string][int][Math]::Round($SldMasterVol.Value))

    # 2. Save tod_settings.toml
    Set-TomlKey $TodSettingsFile "widescreen"   "enabled"                $(if ($ChkWideSet.IsChecked) { "true" } else { "false" })
    Set-TomlKey $TodSettingsFile "widescreen"   "aspect_preset"          ([string][Math]::Max(0, $CmbAspect.SelectedIndex))
    Set-TomlKey $TodSettingsFile "widescreen"   "native_wide"            $(if ($CmbProj.SelectedIndex -eq 1) { "true" } else { "false" })
    Set-TomlKey $TodSettingsFile "widescreen"   "proportional_hud"       $(if ($ChkPropHud.IsChecked) { "true" } else { "false" })

    Set-TomlKey $TodSettingsFile "voice_acting" "enabled"                $(if ($ChkVoiceSet.IsChecked) { "true" } else { "false" })
    Set-TomlKey $TodSettingsFile "voice_acting" "volume_pct"             ([string][int][Math]::Round($SldVoiceVol.Value))
    Set-TomlKey $TodSettingsFile "voice_acting" "delay_ms"               ([string][int][Math]::Round($SldVoiceDelay.Value))
    Set-TomlKey $TodSettingsFile "voice_acting" "bgm_duck_enabled"       $(if ($ChkBgmDuck.IsChecked) { "true" } else { "false" })
    Set-TomlKey $TodSettingsFile "voice_acting" "bgm_duck_pct"           ([string][int][Math]::Round($SldDuckPct.Value))
    Set-TomlKey $TodSettingsFile "voice_acting" "auto_advance"           $(if ($ChkAutoAdv.IsChecked) { "true" } else { "false" })
    Set-TomlKey $TodSettingsFile "voice_acting" "auto_advance_delay_ms"  ([string][int][Math]::Round($SldAutoAdvDelay.Value))

    Set-TomlKey $TodSettingsFile "gameplay_qol" "encounter_mode"         ([string][Math]::Max(0, $CmbEnc.SelectedIndex))
    Set-TomlKey $TodSettingsFile "gameplay_qol" "exp_mult"               ([string]([Math]::Max(0, $CmbExp.SelectedIndex) + 1))
    Set-TomlKey $TodSettingsFile "gameplay_qol" "gald_mult"              ([string]([Math]::Max(0, $CmbGald.SelectedIndex) + 1))
    Set-TomlKey $TodSettingsFile "gameplay_qol" "lens_mult"              ([string]([Math]::Max(0, $CmbLens.SelectedIndex) + 1))
    Set-TomlKey $TodSettingsFile "gameplay_qol" "auto_dash"              $(if ($ChkAutoDash.IsChecked) { "true" } else { "false" })
    Set-TomlKey $TodSettingsFile "gameplay_qol" "fast_forward_speed_x10" ([string][int][Math]::Round($SldFfSpeed.Value))
    Set-TomlKey $TodSettingsFile "gameplay_qol" "rewind_enabled"         $(if ($ChkRewind.IsChecked) { "true" } else { "false" })
    Set-TomlKey $TodSettingsFile "gameplay_qol" "auto_heal_lead"         $(if ($ChkAutoHeal.IsChecked) { "true" } else { "false" })

    Set-TomlKey $TodSettingsFile "menu"         "show_fps_hud"           $(if ($ChkFpsHud.IsChecked) { "true" } else { "false" })
    Set-TomlKey $TodSettingsFile "menu"         "pause_in_menu"          $(if ($ChkPauseMenu.IsChecked) { "true" } else { "false" })

    Set-TomlKey $TodSettingsFile "hd_textures"  "enabled"                $(if ($ChkHdSet.IsChecked) { "true" } else { "false" })
    Set-TomlKey $TodSettingsFile "hd_textures"  "dump_enabled"           $(if ($ChkDumpSet.IsChecked) { "true" } else { "false" })

    $spVals = @('"original"', '"pixel_2x"', '"ai_2x"', '"ai_3x"', '"ai_4x"', '"anime_4x"')
    $bgVals = @('"original"', '"ai_2x"', '"ai_3x"', '"ai_4x"', '"anime_4x"')
    Set-TomlKey $HdUpscaleFile "hd_textures" "sprite_upscale_mode" $spVals[[Math]::Max(0, $CmbSpriteUpscale.SelectedIndex)]
    Set-TomlKey $HdUpscaleFile "hd_textures" "bg_upscale_mode"     $bgVals[[Math]::Max(0, $CmbBgUpscale.SelectedIndex)]

    $StatusTxt.Text = "Settings saved (synced with in-game F1 menu)."
}

Load-AllSettings
Refresh-Badges

# -------------------- Sync Home <-> Settings Checkboxes --------------------
$ChkHd.Add_Click({      $ChkHdSet.IsChecked    = $ChkHd.IsChecked;    Save-AllSettings })
$ChkHdSet.Add_Click({   $ChkHd.IsChecked       = $ChkHdSet.IsChecked; Save-AllSettings })
$ChkDump.Add_Click({    $ChkDumpSet.IsChecked  = $ChkDump.IsChecked;  Save-AllSettings })
$ChkDumpSet.Add_Click({ $ChkDump.IsChecked     = $ChkDumpSet.IsChecked; Save-AllSettings })
$ChkVoice.Add_Click({   $ChkVoiceSet.IsChecked = $ChkVoice.IsChecked; Save-AllSettings })
$ChkVoiceSet.Add_Click({$ChkVoice.IsChecked    = $ChkVoiceSet.IsChecked; Save-AllSettings })
$ChkWide.Add_Click({    $ChkWideSet.IsChecked  = $ChkWide.IsChecked;  Save-AllSettings })
$ChkWideSet.Add_Click({ $ChkWide.IsChecked     = $ChkWideSet.IsChecked; Save-AllSettings })

# Auto-save on remaining checkboxes and comboboxes
foreach ($chk in @($ChkFrameGen, $ChkDisplaySmooth, $ChkPgxp, $ChkScanlines, $ChkPropHud, $ChkBgmDuck, $ChkAutoAdv, $ChkAutoDash, $ChkRewind, $ChkAutoHeal, $ChkFpsHud, $ChkPauseMenu)) {
    $chk.Add_Click({ Save-AllSettings })
}
foreach ($cmb in @($CmbRenderer, $CmbIntRes, $CmbDisplayMode, $CmbWinScale, $CmbVsync, $CmbSupersample, $CmbTexFilter, $CmbAA, $CmbDither, $CmbCrt, $CmbSpriteUpscale, $CmbBgUpscale, $CmbAspect, $CmbProj, $CmbEnc, $CmbExp, $CmbGald, $CmbLens)) {
    $cmb.Add_SelectionChanged({ Save-AllSettings })
}

# Sliders: live readout + save
$SldMasterVol.Add_ValueChanged({    $TxtMasterVol.Text    = "$([int][Math]::Round($SldMasterVol.Value))%"; Save-AllSettings })
$SldVoiceVol.Add_ValueChanged({     $TxtVoiceVol.Text     = "$([int][Math]::Round($SldVoiceVol.Value))%"; Save-AllSettings })
$SldVoiceDelay.Add_ValueChanged({   $TxtVoiceDelay.Text   = "$([int][Math]::Round($SldVoiceDelay.Value)) ms"; Save-AllSettings })
$SldDuckPct.Add_ValueChanged({      $TxtDuckPct.Text      = "-$([int][Math]::Round($SldDuckPct.Value))%"; Save-AllSettings })
$SldAutoAdvDelay.Add_ValueChanged({ $TxtAutoAdvDelay.Text = "$([int][Math]::Round($SldAutoAdvDelay.Value)) ms"; Save-AllSettings })
$SldFfSpeed.Add_ValueChanged({      $TxtFfSpeed.Text      = ("{0:0.0}x" -f ([Math]::Round($SldFfSpeed.Value) / 10.0)); Save-AllSettings })

# Reset F1 Defaults
$BtnResetDefaults.Add_Click({
    $script:LoadingUI = $true
    $ChkHd.IsChecked = $true; $ChkHdSet.IsChecked = $true
    $ChkDump.IsChecked = $false; $ChkDumpSet.IsChecked = $false
    $ChkWide.IsChecked = $false; $ChkWideSet.IsChecked = $false
    $CmbAspect.SelectedIndex = 1; $CmbProj.SelectedIndex = 0; $ChkPropHud.IsChecked = $true
    $ChkVoice.IsChecked = $true; $ChkVoiceSet.IsChecked = $true
    $SldVoiceVol.Value = 85; $TxtVoiceVol.Text = "85%"
    $SldVoiceDelay.Value = 250; $TxtVoiceDelay.Text = "250 ms"
    $ChkBgmDuck.IsChecked = $true; $SldDuckPct.Value = 45; $TxtDuckPct.Text = "-45%"
    $ChkAutoAdv.IsChecked = $false; $SldAutoAdvDelay.Value = 400; $TxtAutoAdvDelay.Text = "400 ms"
    $CmbEnc.SelectedIndex = 0; $CmbExp.SelectedIndex = 0; $CmbGald.SelectedIndex = 0; $CmbLens.SelectedIndex = 0
    $ChkAutoDash.IsChecked = $false; $SldFfSpeed.Value = 30; $TxtFfSpeed.Text = "3.0x"
    $ChkRewind.IsChecked = $false; $ChkAutoHeal.IsChecked = $false
    $ChkFpsHud.IsChecked = $false; $ChkPauseMenu.IsChecked = $true
    $script:LoadingUI = $false
    Save-AllSettings
    $StatusTxt.Text = "F1 mod settings reset to defaults."
})

# -------------------- Action Buttons --------------------
function Start-GameDirect {
    if (-not (Test-Path $ExePath)) {
        [System.Windows.MessageBox]::Show("Executable not found: $ExePath", "ToD Reborn Launcher") | Out-Null
        return
    }
    Save-AllSettings
    # Launch straight into the game, skipping the built-in original launcher!
    Start-Process -FilePath $ExePath -WorkingDirectory $BuildDir -ArgumentList "--no-launcher"
    $win.Close()
}

$BtnPlay.Add_Click({ Start-GameDirect })
$BtnPlayFromSettings.Add_Click({ Start-GameDirect })

$BtnOrigLauncher.Add_Click({
    if (Test-Path $ExePath) {
        Save-AllSettings
        Start-Process -FilePath $ExePath -WorkingDirectory $BuildDir -ArgumentList "--launcher"
    }
})

$BtnOpenBuildDir.Add_Click({
    if (Test-Path $BuildDir) { Start-Process explorer.exe $BuildDir }
})

$BtnOpenHd.Add_Click({
    New-Item -ItemType Directory -Path $HdRepDir -Force | Out-Null
    Start-Process explorer.exe (Split-Path -Parent $HdRepDir)
})

function Invoke-HdUpscaler([bool]$rebuildAll) {
    if (-not (Test-Path $UpscaleBat)) {
        $StatusTxt.Text = "Upscaler script not found at hd_remaster/run_upscaler.ps1"
        return
    }
    Save-AllSettings
    $spModes = @("original", "pixel_2x", "ai_2x", "ai_3x", "ai_4x", "anime_4x")
    $bgModes = @("original", "ai_2x", "ai_3x", "ai_4x", "anime_4x")
    $spMode  = $spModes[[Math]::Max(0, $CmbSpriteUpscale.SelectedIndex)]
    $bgMode  = $bgModes[[Math]::Max(0, $CmbBgUpscale.SelectedIndex)]
    $argStr  = "-NoProfile -ExecutionPolicy Bypass -File `"$UpscaleBat`" -SpriteMode $spMode -BgMode $bgMode"
    if ($rebuildAll) { $argStr += " -Force" }
    $StatusTxt.Text = if ($rebuildAll) { "Rebuilding HD pack (Sprites: $spMode, BGs: $bgMode)..." } else { "Upscaling new textures (Sprites: $spMode, BGs: $bgMode)..." }
    $proc = Start-Process powershell.exe -ArgumentList $argStr -PassThru -Wait
    Refresh-Badges
    if ($proc.ExitCode -eq 0) {
        $StatusTxt.Text = "HD upscaling complete! (Sprites: $spMode | Backgrounds: $bgMode)"
    } else {
        $StatusTxt.Text = "Batch upscaler exited with code $($proc.ExitCode)."
    }
}

$BtnUpscale.Add_Click({      Invoke-HdUpscaler $false })
$BtnRebuildHd.Add_Click({    Invoke-HdUpscaler $true })
$BtnRebuildHdSet.Add_Click({ Invoke-HdUpscaler $true })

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
                $rootItems = @("updater.ps1", "Launch_Tales_of_Destiny_Reborn.bat", "Launch_Tales_of_Destiny.bat", "Launch_Reborn_HD.bat", "launcher", "hd_remaster")
                foreach ($pname in @("Tales_of_Destiny_Reborn", "Tales_of_Destiny_Reborn_HD", "Tales_of_Destiny_Recompiled")) {
                    Get-Process -Name $pname -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
                }
                Get-ChildItem -Path $stage -Force | ForEach-Object {
                    if ($preserve -contains $_.Name) { return }
                    if ($_.Name -eq "VERSION") { Copy-Item $_.FullName -Destination $VersionFile -Force; return }
                    if ($rootItems -contains $_.Name) {
                        if ($_.PSIsContainer) { Copy-Item $_.FullName -Destination $Root -Recurse -Force }
                        else { Copy-Item $_.FullName -Destination (Join-Path $Root $_.Name) -Force }
                        return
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
