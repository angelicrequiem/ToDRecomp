using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.IO.Compression;
using System.Net;
using System.Reflection;
using System.Security.Cryptography;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Media;
using System.Windows.Media.Effects;
using System.Windows.Media.Imaging;
using Microsoft.Win32;

namespace TalesOfDestinyRebornSetup
{
    public class App : Application
    {
        [STAThread]
        public static void Main()
        {
            ServicePointManager.SecurityProtocol = (SecurityProtocolType)3072 | SecurityProtocolType.Tls12;
            App app = new App();
            app.Run(new InstallerWindow());
        }
    }

    public class InstallerWindow : Window
    {
        private const string RepoApiUrl = "https://api.github.com/repos/angelicrequiem/ToDRecomp/releases/latest";

        private TextBox _installDirBox;
        private TextBox _biosBox;
        private TextBox _discBox;
        private CheckBox _desktopShortcutCheck;
        private CheckBox _startMenuShortcutCheck;
        private CheckBox _voicePackCheck;
        private CheckBox _ostPackCheck;
        private CheckBox _launchAfterCheck;
        private ProgressBar _progressBar;
        private TextBlock _statusText;
        private TextBlock _detailText;
        private Button _installBtn;
        private Button _cancelBtn;
        private Button _browseDirBtn;
        private Button _browseBiosBtn;
        private Button _browseDiscBtn;

        private volatile bool _isInstalling = false;
        private volatile bool _cancelRequested = false;
        private bool _installFinished = false;
        private string _installedBatPath = null;

        public InstallerWindow()
        {
            Title = "Tales of Destiny Reborn - Setup";
            Width = 860;
            Height = 575;
            WindowStartupLocation = WindowStartupLocation.CenterScreen;
            ResizeMode = ResizeMode.NoResize;
            WindowStyle = WindowStyle.None;
            AllowsTransparency = true;
            Background = Brushes.Transparent;

            BuildUi();
        }

        private BitmapImage LoadEmbeddedCover()
        {
            try
            {
                Assembly asm = Assembly.GetExecutingAssembly();
                using (Stream s = asm.GetManifestResourceStream("cover.png"))
                {
                    if (s == null) return null;
                    BitmapImage bmp = new BitmapImage();
                    bmp.BeginInit();
                    bmp.CacheOption = BitmapCacheOption.OnLoad;
                    bmp.StreamSource = s;
                    bmp.EndInit();
                    bmp.Freeze();
                    return bmp;
                }
            }
            catch
            {
                return null;
            }
        }

        private void SaveEmbeddedResource(string resourceName, string destPath)
        {
            try
            {
                Assembly asm = Assembly.GetExecutingAssembly();
                using (Stream s = asm.GetManifestResourceStream(resourceName))
                {
                    if (s == null) return;
                    Directory.CreateDirectory(Path.GetDirectoryName(destPath));
                    using (FileStream fs = new FileStream(destPath, FileMode.Create, FileAccess.Write))
                    {
                        s.CopyTo(fs);
                    }
                }
            }
            catch { }
        }

        private void BuildUi()
        {
            BitmapImage cover = LoadEmbeddedCover();

            Border outerBorder = new Border
            {
                CornerRadius = new CornerRadius(12),
                BorderBrush = new SolidColorBrush(Color.FromRgb(212, 168, 83)),
                BorderThickness = new Thickness(1.2),
                ClipToBounds = true,
                Background = new SolidColorBrush(Color.FromRgb(11, 14, 24))
            };

            Grid rootGrid = new Grid();

            // Subtle blurred ambient backdrop using the cover art
            if (cover != null)
            {
                Image ambientBg = new Image
                {
                    Source = cover,
                    Stretch = Stretch.UniformToFill,
                    Opacity = 0.22,
                    Effect = new BlurEffect { Radius = 24 }
                };
                rootGrid.Children.Add(ambientBg);
            }

            // Deep dark-blue gradient overlay for crisp legibility
            LinearGradientBrush scrim = new LinearGradientBrush();
            scrim.StartPoint = new Point(0, 0);
            scrim.EndPoint = new Point(1, 1);
            scrim.GradientStops.Add(new GradientStop(Color.FromArgb(185, 10, 13, 24), 0.0));
            scrim.GradientStops.Add(new GradientStop(Color.FromArgb(230, 12, 16, 30), 0.55));
            scrim.GradientStops.Add(new GradientStop(Color.FromArgb(245, 9, 12, 22), 1.0));
            rootGrid.Children.Add(new Border { Background = scrim });

            // Main layout rows: Title bar + Content
            Grid layout = new Grid();
            layout.RowDefinitions.Add(new RowDefinition { Height = new GridLength(38) });
            layout.RowDefinitions.Add(new RowDefinition { Height = new GridLength(1, GridUnitType.Star) });

            // Custom draggable title bar
            Grid titleBar = new Grid { Background = new SolidColorBrush(Color.FromArgb(160, 8, 10, 18)) };
            titleBar.MouseLeftButtonDown += delegate(object s, MouseButtonEventArgs e)
            {
                if (e.ButtonState == MouseButtonState.Pressed) DragMove();
            };

            TextBlock titleLbl = new TextBlock
            {
                Text = "TALES OF DESTINY REBORN  •  WEB INSTALLER",
                Foreground = new SolidColorBrush(Color.FromRgb(226, 192, 120)),
                FontFamily = new FontFamily("Segoe UI"),
                FontSize = 11.5,
                FontWeight = FontWeights.SemiBold,
                VerticalAlignment = VerticalAlignment.Center,
                Margin = new Thickness(16, 0, 0, 0)
            };
            titleBar.Children.Add(titleLbl);

            StackPanel winBtns = new StackPanel
            {
                Orientation = Orientation.Horizontal,
                HorizontalAlignment = HorizontalAlignment.Right,
                VerticalAlignment = VerticalAlignment.Center,
                Margin = new Thickness(0, 0, 8, 0)
            };
            Button minBtn = MakeChromeButton("—");
            minBtn.Click += delegate { WindowState = WindowState.Minimized; };
            Button closeBtn = MakeChromeButton("✕");
            closeBtn.Click += delegate
            {
                if (_isInstalling)
                {
                    if (MessageBox.Show("Installation is in progress. Cancel and exit?", "Tales of Destiny Reborn Setup",
                        MessageBoxButton.YesNo, MessageBoxImage.Question) == MessageBoxResult.Yes)
                    {
                        _cancelRequested = true;
                        Close();
                    }
                }
                else
                {
                    Close();
                }
            };
            winBtns.Children.Add(minBtn);
            winBtns.Children.Add(closeBtn);
            titleBar.Children.Add(winBtns);

            Grid.SetRow(titleBar, 0);
            layout.Children.Add(titleBar);

            // Body: Left Framed Case Art Showcase + Right Setup Panel
            Grid body = new Grid();
            body.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(330) });
            body.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });

            // Left column: Full uncropped PS1 case art neatly framed + caption badge
            StackPanel leftCol = new StackPanel
            {
                VerticalAlignment = VerticalAlignment.Center,
                HorizontalAlignment = HorizontalAlignment.Center,
                Margin = new Thickness(20, 12, 10, 16)
            };

            if (cover != null)
            {
                Border caseFrame = new Border
                {
                    Width = 286,
                    Height = 286,
                    CornerRadius = new CornerRadius(8),
                    BorderBrush = new SolidColorBrush(Color.FromRgb(212, 168, 83)),
                    BorderThickness = new Thickness(1.5),
                    Background = new SolidColorBrush(Color.FromRgb(8, 10, 18)),
                    ClipToBounds = true,
                    Effect = new DropShadowEffect
                    {
                        Color = Colors.Black,
                        BlurRadius = 22,
                        ShadowDepth = 6,
                        Opacity = 0.75
                    }
                };
                Image caseImg = new Image
                {
                    Source = cover,
                    Stretch = Stretch.Uniform,
                    HorizontalAlignment = HorizontalAlignment.Center,
                    VerticalAlignment = VerticalAlignment.Center
                };
                RenderOptions.SetBitmapScalingMode(caseImg, BitmapScalingMode.HighQuality);
                caseFrame.Child = caseImg;
                leftCol.Children.Add(caseFrame);
            }

            Border leftBadge = new Border
            {
                Width = 286,
                Margin = new Thickness(0, 14, 0, 0),
                Padding = new Thickness(12, 10, 12, 10),
                CornerRadius = new CornerRadius(8),
                Background = new SolidColorBrush(Color.FromArgb(190, 14, 18, 32)),
                BorderBrush = new SolidColorBrush(Color.FromArgb(120, 212, 168, 83)),
                BorderThickness = new Thickness(1)
            };
            StackPanel badgeStack = new StackPanel();
            badgeStack.Children.Add(new TextBlock
            {
                Text = "HD Remaster • Static Recompilation",
                Foreground = new SolidColorBrush(Color.FromRgb(236, 206, 138)),
                FontSize = 12,
                FontWeight = FontWeights.SemiBold
            });
            badgeStack.Children.Add(new TextBlock
            {
                Text = "Downloads & verifies the latest official release from GitHub, creates shortcuts, and registers a clean Windows uninstaller.",
                Foreground = new SolidColorBrush(Color.FromRgb(186, 196, 218)),
                FontSize = 11,
                TextWrapping = TextWrapping.Wrap,
                Margin = new Thickness(0, 4, 0, 0)
            });
            leftBadge.Child = badgeStack;
            leftCol.Children.Add(leftBadge);

            Grid.SetColumn(leftCol, 0);
            body.Children.Add(leftCol);

            // Right column: Setup controls
            StackPanel rightPanel = new StackPanel
            {
                Margin = new Thickness(18, 16, 26, 20),
                VerticalAlignment = VerticalAlignment.Stretch
            };

            rightPanel.Children.Add(new TextBlock
            {
                Text = "Tales of Destiny Reborn",
                Foreground = Brushes.White,
                FontSize = 24,
                FontWeight = FontWeights.Bold,
                FontFamily = new FontFamily("Segoe UI")
            });
            rightPanel.Children.Add(new TextBlock
            {
                Text = "Choose your installation folder and optional retail game files.",
                Foreground = new SolidColorBrush(Color.FromRgb(168, 178, 204)),
                FontSize = 12.5,
                Margin = new Thickness(0, 2, 0, 14)
            });

            string defaultDir = Path.Combine(
                Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
                "Tales of Destiny Reborn");

            rightPanel.Children.Add(MakeFieldLabel("INSTALL LOCATION"));
            rightPanel.Children.Add(MakeBrowseRow(defaultDir, out _installDirBox, out _browseDirBtn, BrowseInstallDir));

            rightPanel.Children.Add(MakeFieldLabel("PS1 BIOS — SCPH1001.BIN (OPTIONAL, CAN ADD LATER)"));
            rightPanel.Children.Add(MakeBrowseRow("", out _biosBox, out _browseBiosBtn, BrowseBiosFile));

            rightPanel.Children.Add(MakeFieldLabel("DISC IMAGE — SLUS-00626 .CUE / .BIN / .CHD (OPTIONAL)"));
            rightPanel.Children.Add(MakeBrowseRow("", out _discBox, out _browseDiscBtn, BrowseDiscFile));

            StackPanel checksPanel = new StackPanel { Margin = new Thickness(0, 6, 0, 12) };
            _voicePackCheck = MakeCheckBox("Download English Voice Pack (optional add-on)", true);
            _ostPackCheck = MakeCheckBox("Download Remastered Symphonic Rock OST Pack (optional add-on)", true);
            _desktopShortcutCheck = MakeCheckBox("Create Desktop shortcut", true);
            _startMenuShortcutCheck = MakeCheckBox("Create Start Menu shortcuts (Play + Uninstall)", true);
            _launchAfterCheck = MakeCheckBox("Launch Tales of Destiny Reborn when finished", true);
            checksPanel.Children.Add(_voicePackCheck);
            checksPanel.Children.Add(_ostPackCheck);
            checksPanel.Children.Add(_desktopShortcutCheck);
            checksPanel.Children.Add(_startMenuShortcutCheck);
            checksPanel.Children.Add(_launchAfterCheck);
            rightPanel.Children.Add(checksPanel);

            _statusText = new TextBlock
            {
                Text = "Ready to install latest release from GitHub.",
                Foreground = new SolidColorBrush(Color.FromRgb(226, 232, 246)),
                FontSize = 12,
                FontWeight = FontWeights.SemiBold,
                Margin = new Thickness(0, 2, 0, 4)
            };
            rightPanel.Children.Add(_statusText);

            _progressBar = new ProgressBar
            {
                Height = 10,
                Minimum = 0,
                Maximum = 100,
                Value = 0,
                Background = new SolidColorBrush(Color.FromRgb(28, 34, 54)),
                Foreground = new SolidColorBrush(Color.FromRgb(218, 174, 84)),
                BorderBrush = new SolidColorBrush(Color.FromRgb(56, 66, 98)),
                BorderThickness = new Thickness(1)
            };
            rightPanel.Children.Add(_progressBar);

            _detailText = new TextBlock
            {
                Text = "Repository: github.com/angelicrequiem/ToDRecomp",
                Foreground = new SolidColorBrush(Color.FromRgb(138, 150, 178)),
                FontSize = 11,
                Margin = new Thickness(0, 4, 0, 14)
            };
            rightPanel.Children.Add(_detailText);

            StackPanel btnRow = new StackPanel
            {
                Orientation = Orientation.Horizontal,
                HorizontalAlignment = HorizontalAlignment.Right
            };
            _cancelBtn = MakeSecondaryButton("Cancel");
            _cancelBtn.Margin = new Thickness(0, 0, 10, 0);
            _cancelBtn.Click += delegate
            {
                if (_isInstalling)
                {
                    _cancelRequested = true;
                    _statusText.Text = "Canceling installation...";
                    _cancelBtn.IsEnabled = false;
                }
                else
                {
                    Close();
                }
            };

            _installBtn = MakePrimaryButton("Install Now");
            _installBtn.Click += OnInstallClick;

            btnRow.Children.Add(_cancelBtn);
            btnRow.Children.Add(_installBtn);
            rightPanel.Children.Add(btnRow);

            Grid.SetColumn(rightPanel, 1);
            body.Children.Add(rightPanel);

            Grid.SetRow(body, 1);
            layout.Children.Add(body);

            rootGrid.Children.Add(layout);
            outerBorder.Child = rootGrid;
            Content = outerBorder;
        }

        private Button MakeChromeButton(string text)
        {
            return new Button
            {
                Content = text,
                Width = 30,
                Height = 26,
                Background = Brushes.Transparent,
                Foreground = new SolidColorBrush(Color.FromRgb(210, 215, 230)),
                BorderThickness = new Thickness(0),
                FontSize = 12,
                Cursor = Cursors.Hand
            };
        }

        private TextBlock MakeFieldLabel(string text)
        {
            return new TextBlock
            {
                Text = text,
                Foreground = new SolidColorBrush(Color.FromRgb(206, 176, 114)),
                FontSize = 10.5,
                FontWeight = FontWeights.SemiBold,
                Margin = new Thickness(0, 0, 0, 4)
            };
        }

        private Grid MakeBrowseRow(string initialText, out TextBox box, out Button btn, RoutedEventHandler onBrowse)
        {
            Grid g = new Grid { Margin = new Thickness(0, 0, 0, 10) };
            g.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
            g.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(78) });

            box = new TextBox
            {
                Text = initialText,
                Height = 30,
                Padding = new Thickness(8, 5, 8, 5),
                Background = new SolidColorBrush(Color.FromRgb(20, 25, 42)),
                Foreground = Brushes.White,
                CaretBrush = Brushes.White,
                BorderBrush = new SolidColorBrush(Color.FromRgb(64, 74, 108)),
                BorderThickness = new Thickness(1),
                FontSize = 12,
                VerticalContentAlignment = VerticalAlignment.Center
            };
            Grid.SetColumn(box, 0);

            btn = MakeSecondaryButton("Browse");
            btn.Height = 30;
            btn.Margin = new Thickness(8, 0, 0, 0);
            btn.Click += onBrowse;
            Grid.SetColumn(btn, 1);

            g.Children.Add(box);
            g.Children.Add(btn);
            return g;
        }

        private CheckBox MakeCheckBox(string text, bool isChecked)
        {
            return new CheckBox
            {
                Content = text,
                IsChecked = isChecked,
                Foreground = new SolidColorBrush(Color.FromRgb(216, 222, 238)),
                FontSize = 12,
                Margin = new Thickness(0, 0, 0, 5),
                Cursor = Cursors.Hand
            };
        }

        private Button MakePrimaryButton(string text)
        {
            return new Button
            {
                Content = text,
                MinWidth = 126,
                Height = 34,
                Padding = new Thickness(18, 0, 18, 0),
                Background = new SolidColorBrush(Color.FromRgb(208, 158, 62)),
                Foreground = new SolidColorBrush(Color.FromRgb(14, 16, 24)),
                BorderBrush = new SolidColorBrush(Color.FromRgb(240, 202, 122)),
                BorderThickness = new Thickness(1),
                FontSize = 13,
                FontWeight = FontWeights.Bold,
                Cursor = Cursors.Hand
            };
        }

        private Button MakeSecondaryButton(string text)
        {
            return new Button
            {
                Content = text,
                MinWidth = 70,
                Height = 34,
                Padding = new Thickness(12, 0, 12, 0),
                Background = new SolidColorBrush(Color.FromRgb(30, 36, 58)),
                Foreground = new SolidColorBrush(Color.FromRgb(220, 226, 242)),
                BorderBrush = new SolidColorBrush(Color.FromRgb(74, 86, 122)),
                BorderThickness = new Thickness(1),
                FontSize = 12,
                Cursor = Cursors.Hand
            };
        }

        private void BrowseInstallDir(object sender, RoutedEventArgs e)
        {
            using (System.Windows.Forms.FolderBrowserDialog dlg = new System.Windows.Forms.FolderBrowserDialog())
            {
                dlg.Description = "Select Tales of Destiny Reborn installation folder";
                dlg.SelectedPath = _installDirBox.Text;
                if (dlg.ShowDialog() == System.Windows.Forms.DialogResult.OK)
                {
                    _installDirBox.Text = dlg.SelectedPath;
                }
            }
        }

        private void BrowseBiosFile(object sender, RoutedEventArgs e)
        {
            OpenFileDialog dlg = new OpenFileDialog();
            dlg.Title = "Select PlayStation 1 BIOS (SCPH1001.BIN)";
            dlg.Filter = "PS1 BIOS (*.bin)|*.bin|All Files (*.*)|*.*";
            if (dlg.ShowDialog() == true)
            {
                _biosBox.Text = dlg.FileName;
            }
        }

        private void BrowseDiscFile(object sender, RoutedEventArgs e)
        {
            OpenFileDialog dlg = new OpenFileDialog();
            dlg.Title = "Select Tales of Destiny (SLUS-00626) Disc Image";
            dlg.Filter = "PS1 Disc Images (*.cue;*.bin;*.chd;*.iso)|*.cue;*.bin;*.chd;*.iso|All Files (*.*)|*.*";
            if (dlg.ShowDialog() == true)
            {
                _discBox.Text = dlg.FileName;
            }
        }

        private void OnInstallClick(object sender, RoutedEventArgs e)
        {
            if (_installFinished)
            {
                if (_launchAfterCheck.IsChecked == true && !string.IsNullOrEmpty(_installedBatPath) && File.Exists(_installedBatPath))
                {
                    LaunchInstalledGame(_installedBatPath);
                }
                Close();
                return;
            }

            string installDir = _installDirBox.Text.Trim();
            if (string.IsNullOrEmpty(installDir))
            {
                MessageBox.Show("Please choose an installation folder.", "Setup", MessageBoxButton.OK, MessageBoxImage.Warning);
                return;
            }

            string biosPath = _biosBox.Text.Trim();
            string discPath = _discBox.Text.Trim();
            bool installVoice = (_voicePackCheck.IsChecked == true);
            bool installOst = (_ostPackCheck.IsChecked == true);
            bool createDesktop = (_desktopShortcutCheck.IsChecked == true);
            bool createStartMenu = (_startMenuShortcutCheck.IsChecked == true);

            _isInstalling = true;
            _cancelRequested = false;
            SetInputsEnabled(false);
            _installBtn.IsEnabled = false;

            Thread worker = new Thread(delegate()
            {
                RunInstallation(installDir, biosPath, discPath, installVoice, installOst, createDesktop, createStartMenu);
            });
            worker.IsBackground = true;
            worker.Start();
        }

        private void SetInputsEnabled(bool enabled)
        {
            _installDirBox.IsEnabled = enabled;
            _biosBox.IsEnabled = enabled;
            _discBox.IsEnabled = enabled;
            _browseDirBtn.IsEnabled = enabled;
            _browseBiosBtn.IsEnabled = enabled;
            _browseDiscBtn.IsEnabled = enabled;
            _voicePackCheck.IsEnabled = enabled;
            _ostPackCheck.IsEnabled = enabled;
            _desktopShortcutCheck.IsEnabled = enabled;
            _startMenuShortcutCheck.IsEnabled = enabled;
        }

        private void UpdateUi(string status, string detail, double percent, bool indeterminate)
        {
            Dispatcher.BeginInvoke(new Action(delegate()
            {
                if (status != null) _statusText.Text = status;
                if (detail != null) _detailText.Text = detail;
                _progressBar.IsIndeterminate = indeterminate;
                if (!indeterminate && percent >= 0) _progressBar.Value = Math.Min(100, Math.Max(0, percent));
            }));
        }

        private void RunInstallation(string installDir, string biosPath, string discPath, bool installVoice, bool installOst, bool createDesktop, bool createStartMenu)
        {
            string tempZip = Path.Combine(Path.GetTempPath(), "ToDReborn_Setup_" + Guid.NewGuid().ToString("N") + ".zip");
            string tempVoiceZip = Path.Combine(Path.GetTempPath(), "ToDReborn_Voice_" + Guid.NewGuid().ToString("N") + ".zip");
            string tempOstZip = Path.Combine(Path.GetTempPath(), "ToDReborn_OST_" + Guid.NewGuid().ToString("N") + ".zip");
            try
            {
                UpdateUi("Checking GitHub for the latest release...", RepoApiUrl, 0, true);
                string json = DownloadString(RepoApiUrl);

                string tag = ExtractJsonString(json, "tag_name");
                if (string.IsNullOrEmpty(tag)) tag = "latest";

                string zipUrl = null;
                string shaUrl = null;
                List<string> voiceUrls = new List<string>();
                string ostUrl = null;
                MatchCollection matches = Regex.Matches(json, "\"browser_download_url\"\\s*:\\s*\"([^\"]+)\"");
                foreach (Match m in matches)
                {
                    string u = m.Groups[1].Value;
                    if (u.EndsWith("-win64.zip", StringComparison.OrdinalIgnoreCase)) zipUrl = u;
                    else if (u.EndsWith("-win64.zip.sha256", StringComparison.OrdinalIgnoreCase)) shaUrl = u;
                    else if (u.IndexOf("ToDReborn-VoicePack-EN", StringComparison.OrdinalIgnoreCase) >= 0 && u.EndsWith(".zip", StringComparison.OrdinalIgnoreCase)) voiceUrls.Add(u);
                    else if (u.EndsWith("ToDReborn-RemasteredOST.zip", StringComparison.OrdinalIgnoreCase)) ostUrl = u;
                }
                voiceUrls.Sort(StringComparer.OrdinalIgnoreCase);

                if (string.IsNullOrEmpty(zipUrl))
                {
                    throw new Exception("Could not find a Windows release zip (-win64.zip) on GitHub Releases.");
                }

                // Download release zip
                UpdateUi(string.Format("Downloading Tales of Destiny Reborn {0}...", tag), "Connecting to GitHub...", 0, false);
                DownloadFileWithProgress(zipUrl, tempZip, tag);

                if (_cancelRequested) throw new OperationCanceledException();

                // Verify SHA-256 if available
                if (!string.IsNullOrEmpty(shaUrl))
                {
                    UpdateUi("Verifying download integrity (SHA-256)...", "Computing checksum...", 80, true);
                    string expectedLine = DownloadString(shaUrl).Trim();
                    string expectedHash = expectedLine.Split(new char[] { ' ', '\t', '\r', '\n' }, StringSplitOptions.RemoveEmptyEntries)[0].ToLowerInvariant();
                    string actualHash = ComputeSha256(tempZip);
                    if (!string.Equals(expectedHash, actualHash, StringComparison.OrdinalIgnoreCase))
                    {
                        throw new Exception("Downloaded archive failed SHA-256 verification. Please try again.");
                    }
                }

                if (_cancelRequested) throw new OperationCanceledException();

                // Extract files
                Directory.CreateDirectory(installDir);
                Directory.CreateDirectory(Path.Combine(installDir, "saves"));
                UpdateUi("Extracting Tales of Destiny Reborn...", installDir, 82, false);
                ExtractZipWithProgress(tempZip, installDir);

                if (_cancelRequested) throw new OperationCanceledException();

                // Ensure Launcher has cover art, app icon, OpenBIOS fallback, and standalone BuildDir detection
                SaveEmbeddedResource("cover.png", Path.Combine(installDir, "assets", "boxart.png"));
                string iconPath = Path.Combine(installDir, "assets", "tod_reborn.ico");
                SaveEmbeddedResource("tod_reborn.ico", iconPath);
                SaveEmbeddedResource("openbios.bin", Path.Combine(installDir, "bios", "openbios.bin"));
                SaveEmbeddedResource("OpenBIOS.LICENSE", Path.Combine(installDir, "bios", "OpenBIOS.LICENSE"));
                PatchInstalledLauncher(installDir);

                // Optional English Voice Pack (supports 1 or multi-part zips)
                if (installVoice && voiceUrls.Count > 0)
                {
                    string voiceDest = Path.Combine(installDir, "mods", "voice_packs", "en");
                    Directory.CreateDirectory(voiceDest);
                    for (int vi = 0; vi < voiceUrls.Count; vi++)
                    {
                        string partLabel = voiceUrls.Count > 1
                            ? string.Format("English Voice Pack (Part {0}/{1})", vi + 1, voiceUrls.Count)
                            : "English Voice Pack";
                        UpdateUi("Downloading " + partLabel + "...", "Connecting to GitHub...", 86, false);
                        DownloadFileWithProgress(voiceUrls[vi], tempVoiceZip, partLabel);
                        if (_cancelRequested) throw new OperationCanceledException();
                        UpdateUi("Extracting " + partLabel + "...", voiceDest, 90, false);
                        ExtractZipWithProgress(tempVoiceZip, voiceDest);
                        try { if (File.Exists(tempVoiceZip)) File.Delete(tempVoiceZip); } catch { }
                    }
                }

                // Optional Remastered OST Pack
                if (installOst && !string.IsNullOrEmpty(ostUrl))
                {
                    UpdateUi("Downloading Remastered OST Pack...", "Connecting to GitHub...", 91, false);
                    DownloadFileWithProgress(ostUrl, tempOstZip, "Remastered OST Pack");
                    if (_cancelRequested) throw new OperationCanceledException();
                    string ostDest = Path.Combine(installDir, "mods", "ost_remastered");
                    Directory.CreateDirectory(ostDest);
                    UpdateUi("Extracting Remastered OST Pack...", ostDest, 94, false);
                    ExtractZipWithProgress(tempOstZip, ostDest);
                }

                // Optional retail BIOS -> copy to bios\SCPH1001.BIN and configure settings.toml
                string configuredBiosRel = null;
                if (!string.IsNullOrEmpty(biosPath) && File.Exists(biosPath))
                {
                    UpdateUi("Copying PlayStation 1 BIOS...", biosPath, 95, false);
                    string biosDir = Path.Combine(installDir, "bios");
                    Directory.CreateDirectory(biosDir);
                    string biosName = Path.GetFileName(biosPath);
                    File.Copy(biosPath, Path.Combine(biosDir, biosName), true);
                    configuredBiosRel = "bios/" + biosName;
                }

                // Optional retail Disc Image + update game.toml & settings.toml path
                string configuredDiscRel = null;
                if (!string.IsNullOrEmpty(discPath) && File.Exists(discPath))
                {
                    UpdateUi("Copying Tales of Destiny disc image...", discPath, 96, false);
                    string discDest = Path.Combine(installDir, "disc");
                    Directory.CreateDirectory(discDest);
                    string copiedDiscName = Path.GetFileName(discPath);
                    File.Copy(discPath, Path.Combine(discDest, copiedDiscName), true);

                    if (discPath.EndsWith(".cue", StringComparison.OrdinalIgnoreCase))
                    {
                        string srcDir = Path.GetDirectoryName(discPath);
                        string cueText = File.ReadAllText(discPath);
                        MatchCollection fileRefs = Regex.Matches(cueText, "FILE\\s+\"([^\"]+)\"", RegexOptions.IgnoreCase);
                        foreach (Match fm in fileRefs)
                        {
                            string binName = fm.Groups[1].Value;
                            string srcBin = Path.Combine(srcDir, binName);
                            if (File.Exists(srcBin))
                            {
                                File.Copy(srcBin, Path.Combine(discDest, Path.GetFileName(srcBin)), true);
                            }
                        }
                    }

                    configuredDiscRel = "disc/" + copiedDiscName;
                    UpdateGameTomlDisc(installDir, configuredDiscRel);
                }

                WriteInstalledSettingsToml(installDir, configuredBiosRel, configuredDiscRel);

                // Create Uninstaller script + register in Windows Add/Remove Programs
                UpdateUi("Creating uninstaller & shortcuts...", installDir, 98, false);
                string uninstBat = CreateUninstallerAndRegister(installDir, tag);

                // Shortcuts
                string batPath = Path.Combine(installDir, "Launch_Tales_of_Destiny_Reborn.bat");
                string exePath = Path.Combine(installDir, "Tales_of_Destiny_Reborn.exe");
                string target = File.Exists(batPath) ? batPath : exePath;
                string shortcutIcon = File.Exists(iconPath) ? iconPath : exePath;
                _installedBatPath = target;

                if (createDesktop)
                {
                    string deskLnk = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.DesktopDirectory), "Tales of Destiny Reborn.lnk");
                    CreateShortcut(deskLnk, target, installDir, shortcutIcon);
                }
                if (createStartMenu)
                {
                    string smDir = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.StartMenu), "Programs", "Tales of Destiny Reborn");
                    Directory.CreateDirectory(smDir);
                    CreateShortcut(Path.Combine(smDir, "Tales of Destiny Reborn.lnk"), target, installDir, shortcutIcon);
                    CreateShortcut(Path.Combine(smDir, "Uninstall Tales of Destiny Reborn.lnk"), uninstBat, installDir, "shell32.dll,31");
                }

                _isInstalling = false;
                _installFinished = true;

                Dispatcher.BeginInvoke(new Action(delegate()
                {
                    _progressBar.IsIndeterminate = false;
                    _progressBar.Value = 100;
                    _statusText.Text = string.Format("Installation Complete! ({0})", tag);
                    _detailText.Text = "Installed to: " + installDir;
                    _installBtn.Content = "Finish";
                    _installBtn.IsEnabled = true;
                    _cancelBtn.Visibility = Visibility.Collapsed;
                }));
            }
            catch (OperationCanceledException)
            {
                _isInstalling = false;
                Dispatcher.BeginInvoke(new Action(delegate()
                {
                    _progressBar.IsIndeterminate = false;
                    _progressBar.Value = 0;
                    _statusText.Text = "Installation canceled.";
                    _detailText.Text = "You can restart installation at any time.";
                    SetInputsEnabled(true);
                    _installBtn.IsEnabled = true;
                    _cancelBtn.IsEnabled = true;
                }));
            }
            catch (Exception ex)
            {
                _isInstalling = false;
                Dispatcher.BeginInvoke(new Action(delegate()
                {
                    _progressBar.IsIndeterminate = false;
                    _statusText.Text = "Installation failed.";
                    _detailText.Text = ex.Message;
                    SetInputsEnabled(true);
                    _installBtn.IsEnabled = true;
                    _cancelBtn.IsEnabled = true;
                    MessageBox.Show("Installation error:\n\n" + ex.Message, "Tales of Destiny Reborn Setup",
                        MessageBoxButton.OK, MessageBoxImage.Error);
                }));
            }
            finally
            {
                try { if (File.Exists(tempZip)) File.Delete(tempZip); } catch { }
                try { if (File.Exists(tempVoiceZip)) File.Delete(tempVoiceZip); } catch { }
                try { if (File.Exists(tempOstZip)) File.Delete(tempOstZip); } catch { }
            }
        }

        private void PatchInstalledLauncher(string installDir)
        {
            try
            {
                string launcherPs1 = Path.Combine(installDir, "launcher", "ToDRebornLauncher.ps1");
                if (!File.Exists(launcherPs1)) return;
                string txt = File.ReadAllText(launcherPs1, Encoding.UTF8);
                string oldLine = "$BuildDir        = Join-Path $Root \"build-release\"";
                string newLine = "$BuildDir        = if (Test-Path (Join-Path $Root \"Tales_of_Destiny_Reborn.exe\")) { $Root } else { Join-Path $Root \"build-release\" }";
                if (txt.Contains(oldLine))
                {
                    txt = txt.Replace(oldLine, newLine);
                    File.WriteAllText(launcherPs1, txt, Encoding.UTF8);
                }
            }
            catch { }
        }

        private void UpdateGameTomlDisc(string installDir, string relativeDiscPath)
        {
            try
            {
                string tomlPath = Path.Combine(installDir, "game.toml");
                if (!File.Exists(tomlPath)) return;
                string txt = File.ReadAllText(tomlPath, Encoding.UTF8);
                string escaped = relativeDiscPath.Replace("\\", "/");
                string updated = Regex.Replace(txt, "(?m)^disc\\s*=\\s*\"[^\"]*\"", "disc = \"" + escaped + "\"");
                File.WriteAllText(tomlPath, updated, Encoding.UTF8);
            }
            catch { }
        }

        private void WriteInstalledSettingsToml(string installDir, string biosRelPath, string discRelPath)
        {
            try
            {
                string settingsPath = Path.Combine(installDir, "settings.toml");
                StringBuilder sb = new StringBuilder();
                sb.AppendLine("settings_format = 2");
                sb.AppendLine("");
                if (!string.IsNullOrEmpty(biosRelPath))
                {
                    sb.AppendLine("[bios]");
                    sb.AppendLine("path = \"" + biosRelPath.Replace("\\", "/") + "\"");
                    sb.AppendLine("");
                }
                if (!string.IsNullOrEmpty(discRelPath))
                {
                    sb.AppendLine("[disc]");
                    sb.AppendLine("path = \"" + discRelPath.Replace("\\", "/") + "\"");
                    sb.AppendLine("");
                }
                sb.AppendLine("[memcard]");
                sb.AppendLine("dir     = \"saves\"");
                sb.AppendLine("card1   = \"saves/card1.mcd\"");
                sb.AppendLine("card2   = \"saves/card2.mcd\"");
                sb.AppendLine("enable1 = true");
                sb.AppendLine("enable2 = true");
                File.WriteAllText(settingsPath, sb.ToString(), Encoding.UTF8);
            }
            catch { }
        }

        private string CreateUninstallerAndRegister(string installDir, string tag)
        {
            string uninstPs1 = Path.Combine(installDir, "uninstall.ps1");
            string uninstBat = Path.Combine(installDir, "Uninstall_Tales_of_Destiny_Reborn.bat");

            string psScript =
                "Add-Type -AssemblyName PresentationFramework\r\n" +
                "$installDir = Split-Path -Parent $MyInvocation.MyCommand.Path\r\n" +
                "$res = [System.Windows.MessageBox]::Show(\"Uninstall Tales of Destiny Reborn from:`n$installDir`n`nDo you want to continue?\", \"Uninstall Tales of Destiny Reborn\", \"YesNo\", \"Question\")\r\n" +
                "if ($res -ne \"Yes\") { exit 0 }\r\n" +
                "$keepSaves = [System.Windows.MessageBox]::Show(\"Keep your save files (saves folder) backed up on your Desktop?\", \"Keep Save Files?\", \"YesNo\", \"Question\")\r\n" +
                "if ($keepSaves -eq \"Yes\" -and (Test-Path (Join-Path $installDir \"saves\"))) {\r\n" +
                "    $bak = Join-Path ([Environment]::GetFolderPath(\"Desktop\")) \"TalesOfDestinyReborn_Saves_Backup\"\r\n" +
                "    Copy-Item (Join-Path $installDir \"saves\") -Destination $bak -Recurse -Force -ErrorAction SilentlyContinue\r\n" +
                "}\r\n" +
                "Remove-Item (Join-Path ([Environment]::GetFolderPath(\"Desktop\")) \"Tales of Destiny Reborn.lnk\") -Force -ErrorAction SilentlyContinue\r\n" +
                "Remove-Item (Join-Path ([Environment]::GetFolderPath(\"StartMenu\")) \"Programs\\Tales of Destiny Reborn\") -Recurse -Force -ErrorAction SilentlyContinue\r\n" +
                "Remove-Item \"HKCU:\\Software\\Microsoft\\Windows\\CurrentVersion\\Uninstall\\TalesOfDestinyReborn\" -Force -ErrorAction SilentlyContinue\r\n" +
                "$cmd = \"cmd.exe /c timeout /t 2 /nobreak >nul & rmdir /s /q `\"$installDir`\"\"\r\n" +
                "Start-Process -FilePath \"cmd.exe\" -ArgumentList \"/c timeout /t 2 /nobreak >nul & rmdir /s /q `\"$installDir`\"\" -WindowStyle Hidden\r\n" +
                "[System.Windows.MessageBox]::Show(\"Tales of Destiny Reborn has been uninstalled.\", \"Uninstall Complete\", \"OK\", \"Information\") | Out-Null\r\n";

            File.WriteAllText(uninstPs1, psScript, Encoding.UTF8);

            string batScript =
                "@echo off\r\n" +
                "powershell -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File \"%~dp0uninstall.ps1\"\r\n";
            File.WriteAllText(uninstBat, batScript, Encoding.ASCII);

            try
            {
                string keyPath = @"Software\Microsoft\Windows\CurrentVersion\Uninstall\TalesOfDestinyReborn";
                using (RegistryKey key = Registry.CurrentUser.CreateSubKey(keyPath))
                {
                    if (key != null)
                    {
                        key.SetValue("DisplayName", "Tales of Destiny Reborn");
                        key.SetValue("DisplayVersion", tag.TrimStart('v'));
                        key.SetValue("Publisher", "Tales of Destiny Reborn Project");
                        key.SetValue("InstallLocation", installDir);
                        string regIcon = Path.Combine(installDir, "assets", "tod_reborn.ico");
                        key.SetValue("DisplayIcon", File.Exists(regIcon) ? regIcon : Path.Combine(installDir, "Tales_of_Destiny_Reborn.exe"));
                        key.SetValue("UninstallString", "\"" + uninstBat + "\"");
                        key.SetValue("NoModify", 1, RegistryValueKind.DWord);
                        key.SetValue("NoRepair", 1, RegistryValueKind.DWord);
                    }
                }
            }
            catch { }

            return uninstBat;
        }

        private string DownloadString(string url)
        {
            HttpWebRequest req = (HttpWebRequest)WebRequest.Create(url);
            req.UserAgent = "ToDReborn-WebInstaller/1.0";
            req.Accept = "application/vnd.github+json";
            using (HttpWebResponse resp = (HttpWebResponse)req.GetResponse())
            using (StreamReader sr = new StreamReader(resp.GetResponseStream(), Encoding.UTF8))
            {
                return sr.ReadToEnd();
            }
        }

        private void DownloadFileWithProgress(string url, string destPath, string tag)
        {
            HttpWebRequest req = (HttpWebRequest)WebRequest.Create(url);
            req.UserAgent = "ToDReborn-WebInstaller/1.0";
            req.AllowAutoRedirect = true;

            using (HttpWebResponse resp = (HttpWebResponse)req.GetResponse())
            using (Stream inStream = resp.GetResponseStream())
            using (FileStream outStream = new FileStream(destPath, FileMode.Create, FileAccess.Write, FileShare.None, 65536))
            {
                long totalBytes = resp.ContentLength;
                long downloaded = 0;
                byte[] buffer = new byte[65536];
                Stopwatch sw = Stopwatch.StartNew();
                long lastUiMs = 0;

                int read;
                while ((read = inStream.Read(buffer, 0, buffer.Length)) > 0)
                {
                    if (_cancelRequested) throw new OperationCanceledException();
                    outStream.Write(buffer, 0, read);
                    downloaded += read;

                    if (sw.ElapsedMilliseconds - lastUiMs >= 150)
                    {
                        lastUiMs = sw.ElapsedMilliseconds;
                        double mbDone = downloaded / (1024.0 * 1024.0);
                        double speed = mbDone / Math.Max(0.1, sw.Elapsed.TotalSeconds);
                        if (totalBytes > 0)
                        {
                            double mbTotal = totalBytes / (1024.0 * 1024.0);
                            double pct = (downloaded * 80.0) / totalBytes;
                            UpdateUi(
                                string.Format("Downloading {0}... ({1:0.0}%)", tag, (downloaded * 100.0) / totalBytes),
                                string.Format("{0:0.1} MB / {1:0.1} MB  •  {2:0.1} MB/s", mbDone, mbTotal, speed),
                                pct, false);
                        }
                        else
                        {
                            UpdateUi(
                                string.Format("Downloading {0}...", tag),
                                string.Format("{0:0.1} MB downloaded  •  {1:0.1} MB/s", mbDone, speed),
                                0, true);
                        }
                    }
                }
            }
        }

        private void ExtractZipWithProgress(string zipPath, string destDir)
        {
            using (ZipArchive archive = ZipFile.OpenRead(zipPath))
            {
                int total = archive.Entries.Count;
                int count = 0;
                foreach (ZipArchiveEntry entry in archive.Entries)
                {
                    if (_cancelRequested) throw new OperationCanceledException();
                    count++;

                    string relPath = entry.FullName.Replace('/', Path.DirectorySeparatorChar);
                    string fullDest = Path.GetFullPath(Path.Combine(destDir, relPath));
                    if (!fullDest.StartsWith(Path.GetFullPath(destDir), StringComparison.OrdinalIgnoreCase))
                        continue;

                    if (string.IsNullOrEmpty(entry.Name))
                    {
                        Directory.CreateDirectory(fullDest);
                    }
                    else
                    {
                        Directory.CreateDirectory(Path.GetDirectoryName(fullDest));
                        entry.ExtractToFile(fullDest, true);
                    }

                    if (count % 25 == 0 || count == total)
                    {
                        double pct = 82.0 + (count * 12.0 / Math.Max(1, total));
                        UpdateUi(
                            string.Format("Extracting files... ({0}/{1})", count, total),
                            entry.Name,
                            pct, false);
                    }
                }
            }
        }

        private string ComputeSha256(string filePath)
        {
            using (SHA256 sha = SHA256.Create())
            using (FileStream fs = File.OpenRead(filePath))
            {
                byte[] hash = sha.ComputeHash(fs);
                StringBuilder sb = new StringBuilder(hash.Length * 2);
                foreach (byte b in hash) sb.Append(b.ToString("x2"));
                return sb.ToString();
            }
        }

        private string ExtractJsonString(string json, string key)
        {
            Match m = Regex.Match(json, "\"" + Regex.Escape(key) + "\"\\s*:\\s*\"([^\"]+)\"");
            return m.Success ? m.Groups[1].Value : null;
        }

        private void CreateShortcut(string shortcutPath, string targetPath, string workingDir, string iconLocation)
        {
            try
            {
                Type t = Type.GetTypeFromProgID("WScript.Shell");
                dynamic shell = Activator.CreateInstance(t);
                dynamic sc = shell.CreateShortcut(shortcutPath);
                sc.TargetPath = targetPath;
                sc.WorkingDirectory = workingDir;
                sc.Description = "Tales of Destiny Reborn (HD Remaster)";
                if (!string.IsNullOrEmpty(iconLocation))
                {
                    if (iconLocation.Contains(",")) sc.IconLocation = iconLocation;
                    else if (File.Exists(iconLocation)) sc.IconLocation = iconLocation + ",0";
                }
                sc.Save();
            }
            catch { }
        }

        private void LaunchInstalledGame(string targetPath)
        {
            try
            {
                ProcessStartInfo psi = new ProcessStartInfo
                {
                    FileName = targetPath,
                    WorkingDirectory = Path.GetDirectoryName(targetPath),
                    UseShellExecute = true
                };
                Process.Start(psi);
            }
            catch { }
        }
    }
}
