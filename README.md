# Tales of Destiny Reborn (PS1, USA `SLUS-00626`)

An HD Remaster static recompilation project for PlayStation 1's ***Tales of Destiny* (USA, `SLUS-00626`)**, powered by [psxrecomp](https://github.com/RetroPortingToolKit/psxrecomp) and [recomp-ui](https://github.com/RetroPortingToolKit/recomp-ui).

> **Legal Notice:** This repository contains **only** original host code, mod hooks, voice-pack build tooling, and project configuration. No copyrighted PlayStation BIOS, retail disc images, box art, or recompiled game code are included. You must supply your own legal copy of *Tales of Destiny (USA)* (`SLUS-00626`).

---

## Features

- **Modern Graphical Launcher & Updater** (`Launch_Tales_of_Destiny_Reborn.bat` / `launcher/ToDRebornLauncher.ps1`):
  - Full **Settings (F1)** tab synced directly with the in-game overlay, live **HD Textures vs Original PS1** toggle, local GPU batch upscaler trigger (`hd_remaster/run_upscaler.ps1`), and built-in GitHub Releases updater with a live progress bar and SHA-256 verification.
- **Native 4x HD Texture & NPC Sprite Replacement** (`mods/hd_textures/`):
  - Includes a custom 4x HD *Tales of Destiny REBORN* title screen logo, live **HD vs Original** toggle, and built-in Texture Dump Mode + local Vulkan GPU upscaler (`realesrgan-ncnn-vulkan`).
- **Modern In-Game F1 Settings Overlay** (`src/tod_f1_settings.cpp`):
  - **Graphics:** Internal Resolution (`1x`–`8x` / 4K), Display Mode, Window Scale, VSync, Supersampling, Frame Generation, Texture Filtering (`Nearest`, `Bilinear`, `xBR`), Anti-Aliasing (`FXAA`, `FXAA HQ`), Dithering / True Color, Display Smoothing, PGXP Geometry Correction, CRT Shader Filter, and Scanlines.
  - **Widescreen:** Live Aspect Ratio (`4:3`, `16:9`, `16:10`, `21:9`, `Adaptive`), Projection Mode (`GTE Squash` / `Native-Wide`), and Proportional HUD.
  - **Voice & Audio:** Full-game English AI Voice Pack engine (`src/tod_voice_engine.cpp`) supporting all 12,745 unique dialogue lines across 80 distinct Gemini 3.8 custom voices, with Master Volume, Voice Volume, **Auto-Duck Game Audio**, Voice Start Delay, **Auto-Advance Text After Voice** (including silent `...` boxes), and **Dialogue History + 1-Click Replay**.
  - **Gameplay QoL** (`src/tod_qol.cpp`): Random Encounter Rate Control (`Normal`, `Half`, `Off`), Battle EXP / Gald / Lens Multipliers (`1x`–`4x`), Auto-Dash, Fast-Forward Speed (`1.5x`–`5.0x` on `F9`), Instant Rewind (`F8`), and Lead HP/TP Auto-Heal.
  - **Display & Utility:** In-game FPS / Frame-Time / Resolution HUD pill, Controller Port 1/2 Swap, Quick Restart, and **Check for Updates**.
- **Built-In GitHub Releases Updater** (`updater.ps1`):
  - Automatically checks [GitHub Releases](https://github.com/angelicrequiem/ToDRecomp/releases) for new builds, verifies SHA-256 checksums, and updates `build-release/` while preserving your `disc/`, `bios/`, `saves/`, `mods/`, and `tod_settings.toml`.

---

## Building from Source (Windows)

### 1. Clone & Fetch Upstream Dependencies
```powershell
git clone https://github.com/angelicrequiem/ToDRecomp.git
cd ToDRecomp
.\scripts\setup_deps.ps1
```

### 2. Provide Your Legal Disc Image
Place your dumped `Tales of Destiny (USA).cue` and track `.bin` files in `disc/` (or pass `--disc <path>` to `psxrecomp_cli.py`).

### 3. Recompile & Build
Use the `psxrecomp` CLI to generate `generated/` from `SLUS_006.26` and build the Release executable:
```powershell
python psxrecomp/tools/psxrecomp_cli.py build --disc "disc/Tales of Destiny (USA).cue"
```

### 4. Launch
Double-click `Launch_Tales_of_Destiny_Reborn.bat` (press **F1** in-game to open the settings overlay).

---

## Optional: Building the English Voice Pack

The `voice_pack/` directory contains the complete extractor and **Gemini 3.8 TTS** batch builder:
1. Install `google-genai` in a Python 3.11+ environment and set `GEMINI_API_KEY` in `voice_pack/.env`.
2. Build the cast config & extract all dialogue from `DAT/M.B` + `DAT/M.DAT`:
   ```powershell
   python voice_pack/src/build_cast_config.py
   python voice_pack/src/build_pack.py extract --slice full_game
   ```
3. Run the Gemini Batch API (50% discount) and install to `build-release/mods/voice_packs/en/`:
   ```powershell
   python voice_pack/src/batch_tts.py run --slice full_game --chunk-size 500 --max-inflight 4 --install
   python voice_pack/src/build_pack.py verify --slice full_game
   ```

---

## Publishing a New Release (for Maintainers)

1. Bump the version in `VERSION` (e.g. `0.2.0`).
2. Package a clean Windows release zip + SHA-256 checksum:
   ```powershell
   .\scripts\package_release.ps1
   ```
3. Create a GitHub Release tagged `v0.2.0` on `angelicrequiem/ToDRecomp` and upload the generated `.zip` and `.sha256` from `dist/`. Users' `updater.ps1` and F1 **Check for Updates** button will pick it up automatically.
