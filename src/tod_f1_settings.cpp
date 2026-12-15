/* tod_f1_settings.cpp -- Modern In-Game F1 Settings & QoL Overlay for Tales of Destiny Recompiled.
 *
 * Registers a custom PsxMenuProvider (psx_menu_host.h) that renders a sleek,
 * sidebar-navigated Dear ImGui overlay with:
 *   - Graphics: DuckStation-style Internal Resolution (1x..8x), Display Mode,
 *     Window Scale, VSync, Supersampling, Frame Generation, Texture Filtering,
 *     Anti-Aliasing, PGXP, Dithering, Display Smoothing, CRT Filter, Scanlines.
 *   - Widescreen: Live Aspect Ratio, Projection Mode, Proportional HUD.
 *   - Voice & Audio: Master Volume, Gemini 3.8 TTS Voice Acting, Auto-Duck Game
 *     Audio, Voice Start Delay, Auto-Advance Text, and Dialogue History + Replay.
 *   - Save States: 10 slots with live 128x96 OpenGL screenshot thumbnails,
 *     timestamps, active quick slot, and customizable hotkeys.
 *   - Gameplay QoL: Encounter Rate Control, EXP/Gald/Lens Multipliers, Auto-Dash,
 *     Fast-Forward Speed (1.5x..5.0x), Instant Rewind, and Lead Auto-Heal.
 *   - Display & Utility: In-game FPS/Frame-Time/Resolution HUD Overlay,
 *     Controller Port 1/2 Swap, Pause-in-Menu, Quick Restart, and Defaults.
 */

#include "tod_f1_settings.h"
#include "tod_ost_engine.h"
#include "tod_qol.h"
#include "tod_sweeper.h"
#include "tod_voice_engine.h"

#include "gpu_hd_textures.h"
#include "host_osd.h"
#include "psx_menu_host.h"
#include "imgui.h"
#include "imgui_impl_opengl3.h"

#if defined(__has_include)
#if __has_include("recomp_ui_psx_menu.h")
#include "recomp_ui_psx_menu.h"
#define TOD_HAS_RECOMP_UI_MENU 1
#endif
#endif

#if defined(PSX_SDL3)
#include <SDL3/SDL.h>
#else
#include <SDL.h>
#endif

#include <algorithm>
#include <atomic>
#include <cctype>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <ctime>
#include <filesystem>
#include <fstream>
#include <mutex>
#include <sstream>
#include <string>
#include <vector>

/* Live runtime widescreen APIs exported by psxrecomp/runtime/src/main.cpp */
extern "C" {
int psx_debug_display_aspect(int num, int den, int adaptive);
void psx_ws_set_native_wide(int on);
int psx_ws_get_native_wide(void);
int psx_mod_set_widescreen_hud_size(int proportional);
}

namespace {

enum NavPage {
    PAGE_GRAPHICS = 0,
    PAGE_WIDESCREEN = 1,
    PAGE_VOICE_AUDIO = 2,
    PAGE_GAMEPLAY_QOL = 3,
    PAGE_UTILITY = 4,
    PAGE_COUNT = 5
};

struct QueuedUiEvent {
    enum Kind { MouseMove, MouseButton, MouseWheel } kind;
    float x = 0.0f;
    float y = 0.0f;
    int button = 0;
    bool down = false;
};

struct HostGraphicsState {
    PsxHostVideoSettings video{};
    bool has_video = false;

    int internal_res_idx = 3;  /* 0..6: 1x 2x 3x 4x 5x 6x 8x */
    int window_scale = 2;      /* 1..4 */
    int texture_filter = 0;    /* 0 game, 1 nearest, 2 bilinear, 3 xBR */
    int antialiasing = 0;      /* 0 off, 1 FXAA, 2 FXAA HQ */
    int pgxp = 0;              /* 0/1 */
    int dithering = 1;         /* 0 off, 1 console, 2 fine */
    int smoothing = 0;         /* 0 game, 1 smooth, 2 sharp */
    int crt_filter = 0;        /* 0/1 */
    int scanlines = 0;         /* 0/1 */
    int master_volume = 100;   /* 0..100 */
    int port_swapped = 0;      /* 0/1 */
};

struct PendingSessionEdit {
    int setting = 0;
    int value = 0;
};

TodModSettings make_defaults() {
    TodModSettings s{};
    s.widescreen_enabled = 0;
    s.aspect_preset = TOD_ASPECT_16_9;
    s.native_wide = 0;
    s.proportional_hud = 1;
    s.voice_acting_enabled = 1;
    s.voice_language = TOD_VOICE_LANG_ENGLISH;
    s.voice_volume_pct = 85;
    s.voice_delay_ms = 250;
    s.auto_advance_text = 0;
    s.auto_advance_delay_ms = 400;
    s.bgm_duck_enabled = 1;
    s.bgm_duck_pct = 45;
    s.encounter_mode = TOD_ENC_NORMAL;
    s.exp_mult = 1;
    s.gald_mult = 1;
    s.lens_mult = 1;
    s.auto_dash = 0;
    s.fast_forward_speed_x10 = 30;
    s.rewind_enabled = 0;
    s.auto_heal_lead = 0;
    s.show_fps_hud = 0;
    s.pause_in_menu = 1;
    s.hd_textures_enabled = 1;
    s.hd_texture_dump = 0;
    s.ost_remastered_enabled = 1;
    s.ost_volume_pct = 85;
    return s;
}

std::mutex g_mu;
TodModSettings g_cfg = make_defaults();
HostGraphicsState g_gfx{};
bool g_restart_needed = false;

int g_active_page = PAGE_GRAPHICS;
bool g_open = false;
bool g_pause_held = false;
bool g_attached = false;
bool g_child_attached = false;
const PsxMenuHost* g_host = nullptr;
const PsxMenuProvider* g_child = nullptr;
SDL_Window* g_window = nullptr;

ImGuiContext* g_imgui_ctx = nullptr;
ImFont* g_font_body = nullptr;
ImFont* g_font_title = nullptr;
ImFont* g_font_small = nullptr;
bool g_gl_ready = false;
uint64_t g_last_ticks = 0;
float g_fps_smooth = 60.0f;
float g_ms_smooth = 16.67f;

std::vector<QueuedUiEvent> g_event_queue;
std::vector<PendingSessionEdit> g_pending_session_edits;
bool g_pending_video_apply = false;
PsxHostVideoSettings g_pending_video_next{};

std::atomic<bool> g_pending_apply{false};
std::atomic<bool> g_pending_save{false};
std::atomic<bool> g_pending_close{false};
std::atomic<bool> g_pending_quit{false};
std::atomic<bool> g_pending_pause_sync{false};
std::atomic<bool> g_pending_relaunch{false};
std::atomic<bool> g_pending_gfx_refresh{false};
std::atomic<bool> g_pending_heal_now{false};
std::atomic<bool> g_pending_check_updates{false};
std::atomic<bool> g_pending_hd_apply{false};
std::atomic<bool> g_pending_hd_reload{false};

std::string g_status_msg;
double g_status_timer = 0.0;

constexpr const char* kSettingsFilename = "tod_settings.toml";

std::string trim_copy(const std::string& in) {
    size_t a = 0;
    while (a < in.size() && std::isspace(static_cast<unsigned char>(in[a]))) ++a;
    size_t b = in.size();
    while (b > a && std::isspace(static_cast<unsigned char>(in[b - 1]))) --b;
    return in.substr(a, b - a);
}

bool parse_bool_val(const std::string& v) {
    return v == "true" || v == "1" || v == "yes" || v == "on";
}

void load_settings_file_locked() {
    std::ifstream f(kSettingsFilename);
    if (!f.is_open()) return;
    std::string line;
    std::string section;
    while (std::getline(f, line)) {
        auto hash = line.find('#');
        if (hash != std::string::npos) line.resize(hash);
        line = trim_copy(line);
        if (line.empty()) continue;
        if (line.front() == '[' && line.back() == ']') {
            section = trim_copy(line.substr(1, line.size() - 2));
            continue;
        }
        auto eq = line.find('=');
        if (eq == std::string::npos) continue;
        std::string key = trim_copy(line.substr(0, eq));
        std::string val = trim_copy(line.substr(eq + 1));
        if (val.size() >= 2 && val.front() == '"' && val.back() == '"') {
            val = val.substr(1, val.size() - 2);
        }

        if (section == "widescreen") {
            if (key == "enabled") g_cfg.widescreen_enabled = parse_bool_val(val) ? 1 : 0;
            else if (key == "aspect_preset") g_cfg.aspect_preset = std::clamp(std::atoi(val.c_str()), 0, 4);
            else if (key == "native_wide") g_cfg.native_wide = parse_bool_val(val) ? 1 : 0;
            else if (key == "proportional_hud") g_cfg.proportional_hud = parse_bool_val(val) ? 1 : 0;
        } else if (section == "voice_acting") {
            if (key == "enabled") g_cfg.voice_acting_enabled = parse_bool_val(val) ? 1 : 0;
            else if (key == "language") g_cfg.voice_language = std::clamp(std::atoi(val.c_str()), 0, 1);
            else if (key == "volume_pct") g_cfg.voice_volume_pct = std::clamp(std::atoi(val.c_str()), 0, 100);
            else if (key == "delay_ms") g_cfg.voice_delay_ms = std::clamp(std::atoi(val.c_str()), 0, 1500);
            else if (key == "auto_advance") g_cfg.auto_advance_text = parse_bool_val(val) ? 1 : 0;
            else if (key == "auto_advance_delay_ms") g_cfg.auto_advance_delay_ms = std::clamp(std::atoi(val.c_str()), 0, 1500);
            else if (key == "bgm_duck_enabled") g_cfg.bgm_duck_enabled = parse_bool_val(val) ? 1 : 0;
            else if (key == "bgm_duck_pct") g_cfg.bgm_duck_pct = std::clamp(std::atoi(val.c_str()), 0, 85);
        } else if (section == "gameplay_qol") {
            if (key == "encounter_mode") g_cfg.encounter_mode = std::clamp(std::atoi(val.c_str()), 0, 2);
            else if (key == "exp_mult") g_cfg.exp_mult = std::clamp(std::atoi(val.c_str()), 1, 4);
            else if (key == "gald_mult") g_cfg.gald_mult = std::clamp(std::atoi(val.c_str()), 1, 4);
            else if (key == "lens_mult") g_cfg.lens_mult = std::clamp(std::atoi(val.c_str()), 1, 4);
            else if (key == "auto_dash") g_cfg.auto_dash = parse_bool_val(val) ? 1 : 0;
            else if (key == "fast_forward_speed_x10") g_cfg.fast_forward_speed_x10 = std::clamp(std::atoi(val.c_str()), 15, 50);
            else if (key == "rewind_enabled") g_cfg.rewind_enabled = parse_bool_val(val) ? 1 : 0;
            else if (key == "auto_heal_lead") g_cfg.auto_heal_lead = parse_bool_val(val) ? 1 : 0;
        } else if (section == "menu") {
            if (key == "pause_in_menu") g_cfg.pause_in_menu = parse_bool_val(val) ? 1 : 0;
            else if (key == "show_fps_hud") g_cfg.show_fps_hud = parse_bool_val(val) ? 1 : 0;
        } else if (section == "hd_textures") {
            if (key == "enabled") g_cfg.hd_textures_enabled = parse_bool_val(val) ? 1 : 0;
            else if (key == "dump_enabled") g_cfg.hd_texture_dump = parse_bool_val(val) ? 1 : 0;
        } else if (section == "ost_remastered") {
            if (key == "enabled") g_cfg.ost_remastered_enabled = parse_bool_val(val) ? 1 : 0;
            else if (key == "volume_pct") g_cfg.ost_volume_pct = std::clamp(std::atoi(val.c_str()), 0, 100);
        }
    }
}

void save_settings_file(const TodModSettings& s) {
    std::ofstream f(kSettingsFilename, std::ios::trunc);
    if (!f.is_open()) return;
    f << "# Tales of Destiny Reborn — F1 Settings\n\n";
    f << "[widescreen]\n";
    f << "enabled = " << (s.widescreen_enabled ? "true" : "false") << "\n";
    f << "aspect_preset = " << s.aspect_preset << "\n";
    f << "native_wide = " << (s.native_wide ? "true" : "false") << "\n";
    f << "proportional_hud = " << (s.proportional_hud ? "true" : "false") << "\n\n";
    f << "[voice_acting]\n";
    f << "enabled = " << (s.voice_acting_enabled ? "true" : "false") << "\n";
    f << "language = " << s.voice_language << "\n";
    f << "volume_pct = " << s.voice_volume_pct << "\n";
    f << "delay_ms = " << s.voice_delay_ms << "\n";
    f << "auto_advance = " << (s.auto_advance_text ? "true" : "false") << "\n";
    f << "auto_advance_delay_ms = " << s.auto_advance_delay_ms << "\n";
    f << "bgm_duck_enabled = " << (s.bgm_duck_enabled ? "true" : "false") << "\n";
    f << "bgm_duck_pct = " << s.bgm_duck_pct << "\n\n";
    f << "[gameplay_qol]\n";
    f << "encounter_mode = " << s.encounter_mode << "\n";
    f << "exp_mult = " << s.exp_mult << "\n";
    f << "gald_mult = " << s.gald_mult << "\n";
    f << "lens_mult = " << s.lens_mult << "\n";
    f << "auto_dash = " << (s.auto_dash ? "true" : "false") << "\n";
    f << "fast_forward_speed_x10 = " << s.fast_forward_speed_x10 << "\n";
    f << "rewind_enabled = " << (s.rewind_enabled ? "true" : "false") << "\n";
    f << "auto_heal_lead = " << (s.auto_heal_lead ? "true" : "false") << "\n\n";
    f << "[menu]\n";
    f << "pause_in_menu = " << (s.pause_in_menu ? "true" : "false") << "\n";
    f << "show_fps_hud = " << (s.show_fps_hud ? "true" : "false") << "\n\n";
    f << "[hd_textures]\n";
    f << "enabled = " << (s.hd_textures_enabled ? "true" : "false") << "\n";
    f << "dump_enabled = " << (s.hd_texture_dump ? "true" : "false") << "\n\n";
    f << "[ost_remastered]\n";
    f << "enabled = " << (s.ost_remastered_enabled ? "true" : "false") << "\n";
    f << "volume_pct = " << s.ost_volume_pct << "\n";
}

int res_scale_to_idx(int scale) {
    switch (scale) {
    case 1: return 0; case 2: return 1; case 3: return 2;
    case 4: return 3; case 5: return 4; case 6: return 5;
    case 8: return 6; default: return 3;
    }
}

int res_idx_to_scale(int idx) {
    static constexpr int kScales[7] = {1, 2, 3, 4, 5, 6, 8};
    return kScales[std::clamp(idx, 0, 6)];
}

int vsync_val_to_idx(int v) {
    switch (v) {
    case 0: return 0; case 1: return 1; case -1: return 2; case 2: return 3;
    default: return 1;
    }
}

int vsync_idx_to_val(int idx) {
    static constexpr int kVals[4] = {0, 1, -1, 2};
    return kVals[std::clamp(idx, 0, 3)];
}

int ss_milli_to_idx(int milli) {
    if (milli >= 3500) return 3;
    if (milli >= 2500) return 2;
    if (milli >= 1500) return 1;
    return 0;
}

int ss_idx_to_milli(int idx) {
    static constexpr int kMillis[4] = {1000, 2000, 3000, 4000};
    return kMillis[std::clamp(idx, 0, 3)];
}

void push_qol_from_settings(const TodModSettings& s) {
    TodQolConfig q{};
    q.encounter_mode = s.encounter_mode;
    q.exp_mult = s.exp_mult;
    q.gald_mult = s.gald_mult;
    q.lens_mult = s.lens_mult;
    q.auto_dash = s.auto_dash;
    q.fast_forward_speed_x10 = s.fast_forward_speed_x10;
    q.rewind_enabled = s.rewind_enabled;
    q.auto_heal_lead = s.auto_heal_lead;
    tod_qol_apply_config(&q);
}

void push_voice_from_settings(const TodModSettings& s) {
    tod_voice_set_enabled(s.voice_acting_enabled);
    tod_voice_set_volume(s.voice_volume_pct);
    tod_voice_set_delay_ms(s.voice_delay_ms);
    tod_voice_set_auto_advance(s.auto_advance_text, s.auto_advance_delay_ms);
    tod_voice_set_bgm_duck(s.bgm_duck_enabled, s.bgm_duck_pct);
    tod_ost_configure(s.ost_remastered_enabled, s.ost_volume_pct,
                      s.bgm_duck_enabled ? s.bgm_duck_pct : 0);
}

/* Main thread only: read current graphics & session state from PsxMenuHost. */
void refresh_host_graphics_main_thread() {
    if (!g_host) return;
    HostGraphicsState next{};
    if (g_host->video_get) {
        g_host->video_get(&next.video);
        next.has_video = true;
        next.internal_res_idx = res_scale_to_idx(next.video.internal_resolution);
    }
    next.master_volume = host_volume_get();
    if (g_host->session_get) {
        int val = 0;
        if (g_host->session_get(PSX_MENU_SESSION_INTERNAL_RESOLUTION, &val)) next.internal_res_idx = std::clamp(val, 0, 6);
        if (g_host->session_get(PSX_MENU_SESSION_WINDOW_SCALE, &val)) next.window_scale = std::clamp(val, 1, 4);
        if (g_host->session_get(PSX_MENU_SESSION_TEXTURE_FILTERING, &val)) next.texture_filter = std::clamp(val, 0, 3);
        if (g_host->session_get(PSX_MENU_SESSION_ANTIALIASING, &val)) next.antialiasing = std::clamp(val, 0, 2);
        if (g_host->session_get(PSX_MENU_SESSION_PGXP, &val)) next.pgxp = val ? 1 : 0;
        if (g_host->session_get(PSX_MENU_SESSION_DITHERING, &val)) next.dithering = std::clamp(val, 0, 2);
        if (g_host->session_get(PSX_MENU_SESSION_SMOOTHING, &val)) next.smoothing = std::clamp(val, 0, 2);
        if (g_host->session_get(PSX_MENU_SESSION_CRT_FILTER, &val)) next.crt_filter = val ? 1 : 0;
        if (g_host->session_get(PSX_MENU_SESSION_SCANLINES, &val)) next.scanlines = val ? 1 : 0;
        if (g_host->session_get(PSX_MENU_SESSION_VOLUME, &val)) next.master_volume = std::clamp(val, 0, 100);
        if (g_host->session_get(PSX_MENU_SESSION_CONTROLLER_PORT, &val)) next.port_swapped = val ? 1 : 0;
    }
    std::lock_guard<std::mutex> lk(g_mu);
    g_gfx = next;
}

void apply_hd_textures_main_thread(const TodModSettings& s) {
    namespace fs = std::filesystem;
    const char* dump_env = std::getenv("TOD_DUMP_TEXTURES");
    const bool want_dump = (s.hd_texture_dump != 0) || (dump_env && dump_env[0] == '1');
    const bool want_rep = (s.hd_textures_enabled != 0);
    const fs::path hd_root = fs::path("mods") / "hd_textures";
    const fs::path rep_dir = hd_root / "replacements";
    std::error_code ec;
    if (want_rep || want_dump) {
        fs::create_directories(rep_dir, ec);
        if (want_dump) fs::create_directories(hd_root / "dumps", ec);
        char hd_err[256] = "";
        if (gpu_hd_textures_configure(hd_root.string().c_str(), want_rep ? 1 : 0, want_dump ? 1 : 0, hd_err, sizeof(hd_err))) {
            std::fprintf(stdout, "tod_f1_settings: HD textures configured (rep=%d, dump=%d)\n",
                         want_rep ? 1 : 0, want_dump ? 1 : 0);
        } else if (hd_err[0]) {
            std::fprintf(stderr, "tod_f1_settings: HD textures warning: %s\n", hd_err);
        }
    } else {
        char hd_err[256] = "";
        (void)gpu_hd_textures_configure("", 0, 0, hd_err, sizeof(hd_err));
    }
}

void apply_runtime_settings_main_thread(const TodModSettings& s) {
    psx_mod_set_widescreen_hud_size(s.proportional_hud ? 1 : 0);
    psx_ws_set_native_wide(s.native_wide ? 1 : 0);

    if (!s.widescreen_enabled) {
        psx_debug_display_aspect(4, 3, 0);
        return;
    }
    switch (s.aspect_preset) {
    case TOD_ASPECT_4_3:      psx_debug_display_aspect(4, 3, 0); break;
    case TOD_ASPECT_16_9:     psx_debug_display_aspect(16, 9, 0); break;
    case TOD_ASPECT_16_10:    psx_debug_display_aspect(16, 10, 0); break;
    case TOD_ASPECT_21_9:     psx_debug_display_aspect(21, 9, 0); break;
    case TOD_ASPECT_ADAPTIVE: psx_debug_display_aspect(16, 9, 1); break;
    default:                  psx_debug_display_aspect(16, 9, 0); break;
    }
}

void sync_pause_main_thread() {
    bool want_pause = false;
    {
        std::lock_guard<std::mutex> lk(g_mu);
        want_pause = g_open && (g_cfg.pause_in_menu != 0);
    }
    if (want_pause && !g_pause_held) {
        if (g_host && g_host->set_paused && g_host->set_paused(1)) {
            g_pause_held = true;
        }
    } else if (!want_pause && g_pause_held) {
        if (g_host && g_host->set_paused) {
            g_host->set_paused(0);
        }
        g_pause_held = false;
    }
}

void set_open_main_thread(bool open) {
    if (open) {
        refresh_host_graphics_main_thread();
    }
    {
        std::lock_guard<std::mutex> lk(g_mu);
        g_open = open;
        if (!open) g_event_queue.clear();
    }
    sync_pause_main_thread();
}

void flush_pending_main_thread() {
    if (g_pending_quit.exchange(false)) {
        set_open_main_thread(false);
        if (g_host && g_host->request_exit) {
            g_host->request_exit(PSX_MENU_EXIT_QUIT);
        }
        return;
    }
    if (g_pending_relaunch.exchange(false)) {
        set_open_main_thread(false);
        if (g_host && g_host->request_exit) {
            g_host->request_exit(PSX_MENU_EXIT_RELAUNCH);
        }
        return;
    }
    if (g_pending_close.exchange(false)) {
        set_open_main_thread(false);
    }
    if (g_pending_heal_now.exchange(false)) {
        if (tod_qol_heal_lead_now()) {
            host_osd_push("Lead character HP/TP restored!", 1800);
        } else {
            host_osd_push("Load a game before restoring HP/TP.", 1800);
        }
    }
    if (g_pending_check_updates.exchange(false)) {
#if defined(_WIN32)
        namespace fs = std::filesystem;
        std::string script;
        if (fs::exists("..\\updater.ps1")) script = "..\\updater.ps1";
        else if (fs::exists("updater.ps1")) script = "updater.ps1";
        if (!script.empty()) {
            std::string cmd = "start \"ToDRecomp Updater\" powershell -NoProfile -ExecutionPolicy Bypass -NoExit -File \"" + script + "\" -Relaunch";
            (void)std::system(cmd.c_str());
            host_osd_push("Opened ToDRecomp Updater...", 2000);
        } else {
            host_osd_push("updater.ps1 not found.", 2000);
        }
#endif
    }
    if (g_pending_hd_reload.exchange(false)) {
        char err[256] = "";
        if (gpu_hd_textures_reload(err, sizeof(err))) {
            host_osd_push("Reloaded HD texture pack!", 1800);
        } else {
            TodModSettings snap;
            { std::lock_guard<std::mutex> lk(g_mu); snap = g_cfg; }
            apply_hd_textures_main_thread(snap);
            host_osd_push("HD texture pack refreshed.", 1800);
        }
    }
    if (g_pending_hd_apply.exchange(false)) {
        TodModSettings snap;
        { std::lock_guard<std::mutex> lk(g_mu); snap = g_cfg; }
        apply_hd_textures_main_thread(snap);
    }
    if (g_pending_pause_sync.exchange(false)) {
        sync_pause_main_thread();
    }

    bool do_video = false;
    PsxHostVideoSettings video_next{};
    std::vector<PendingSessionEdit> session_edits;
    {
        std::lock_guard<std::mutex> lk(g_mu);
        if (g_pending_video_apply) {
            do_video = true;
            video_next = g_pending_video_next;
            g_pending_video_apply = false;
        }
        session_edits.swap(g_pending_session_edits);
    }

    bool any_host_edit = false;
    if (do_video && g_host && g_host->video_apply) {
        unsigned bits = g_host->video_apply(&video_next);
        if (bits != 0) {
            std::lock_guard<std::mutex> lk(g_mu);
            g_restart_needed = true;
        }
        any_host_edit = true;
    }
    if (!session_edits.empty() && g_host && g_host->session_set) {
        for (const auto& ed : session_edits) {
            if (ed.setting == PSX_MENU_SESSION_VOLUME) {
                tod_voice_on_master_volume_changed(ed.value);
            }
            int rc = g_host->session_set(ed.setting, ed.value);
            if (rc == PSX_MENU_SESSION_AT_RESTART) {
                std::lock_guard<std::mutex> lk(g_mu);
                g_restart_needed = true;
            }
        }
        any_host_edit = true;
    }
    if (any_host_edit || g_pending_gfx_refresh.exchange(false)) {
        refresh_host_graphics_main_thread();
    }

    const bool do_apply = g_pending_apply.exchange(false);
    const bool do_save = g_pending_save.exchange(false);
    if (do_apply || do_save) {
        TodModSettings snap;
        {
            std::lock_guard<std::mutex> lk(g_mu);
            snap = g_cfg;
        }
        if (do_apply) apply_runtime_settings_main_thread(snap);
        if (do_save) {
            push_voice_from_settings(snap);
            push_qol_from_settings(snap);
            save_settings_file(snap);
        }
    }
}

/* ==================== MODERN THEME & CUSTOM WIDGETS ==================== */

void apply_modern_tod_style() {
    ImGuiStyle& st = ImGui::GetStyle();
    st.WindowRounding = 12.0f;
    st.ChildRounding = 8.0f;
    st.FrameRounding = 6.0f;
    st.GrabRounding = 6.0f;
    st.PopupRounding = 8.0f;
    st.ScrollbarRounding = 8.0f;
    st.ScrollbarSize = 10.0f;
    st.WindowBorderSize = 1.0f;
    st.ChildBorderSize = 1.0f;
    st.WindowPadding = ImVec2(0.0f, 0.0f);
    st.FramePadding = ImVec2(10.0f, 6.0f);
    st.ItemSpacing = ImVec2(10.0f, 8.0f);

    ImVec4* c = st.Colors;
    c[ImGuiCol_Text]             = ImVec4(0.93f, 0.95f, 0.99f, 1.00f);
    c[ImGuiCol_TextDisabled]     = ImVec4(0.54f, 0.59f, 0.70f, 1.00f);
    c[ImGuiCol_WindowBg]         = ImVec4(0.055f, 0.067f, 0.102f, 0.96f);
    c[ImGuiCol_ChildBg]          = ImVec4(0.082f, 0.100f, 0.150f, 0.92f);
    c[ImGuiCol_PopupBg]          = ImVec4(0.075f, 0.090f, 0.138f, 0.98f);
    c[ImGuiCol_Border]           = ImVec4(0.24f, 0.34f, 0.56f, 0.45f);
    c[ImGuiCol_FrameBg]          = ImVec4(0.118f, 0.145f, 0.215f, 1.00f);
    c[ImGuiCol_FrameBgHovered]   = ImVec4(0.165f, 0.210f, 0.315f, 1.00f);
    c[ImGuiCol_FrameBgActive]    = ImVec4(0.210f, 0.275f, 0.420f, 1.00f);
    c[ImGuiCol_CheckMark]        = ImVec4(0.32f, 0.70f, 1.00f, 1.00f);
    c[ImGuiCol_SliderGrab]       = ImVec4(0.32f, 0.66f, 1.00f, 1.00f);
    c[ImGuiCol_SliderGrabActive] = ImVec4(0.48f, 0.78f, 1.00f, 1.00f);
    c[ImGuiCol_Button]           = ImVec4(0.145f, 0.215f, 0.365f, 0.95f);
    c[ImGuiCol_ButtonHovered]    = ImVec4(0.210f, 0.325f, 0.545f, 1.00f);
    c[ImGuiCol_ButtonActive]     = ImVec4(0.270f, 0.420f, 0.700f, 1.00f);
    c[ImGuiCol_Header]           = ImVec4(0.165f, 0.255f, 0.440f, 0.85f);
    c[ImGuiCol_HeaderHovered]    = ImVec4(0.220f, 0.345f, 0.590f, 0.95f);
    c[ImGuiCol_HeaderActive]     = ImVec4(0.280f, 0.440f, 0.720f, 1.00f);
    c[ImGuiCol_Separator]        = ImVec4(0.24f, 0.33f, 0.52f, 0.38f);
    c[ImGuiCol_ScrollbarBg]      = ImVec4(0.05f, 0.06f, 0.09f, 0.50f);
    c[ImGuiCol_ScrollbarGrab]    = ImVec4(0.24f, 0.34f, 0.55f, 0.80f);
    c[ImGuiCol_ScrollbarGrabHovered] = ImVec4(0.34f, 0.48f, 0.75f, 0.95f);
}

void load_modern_fonts() {
    ImGuiIO& io = ImGui::GetIO();
    namespace fs = std::filesystem;
    const char* body_candidates[] = {
        "C:/Windows/Fonts/segoeui.ttf",
        "C:/Windows/Fonts/arial.ttf",
    };
    const char* bold_candidates[] = {
        "C:/Windows/Fonts/seguisb.ttf",
        "C:/Windows/Fonts/segoeuib.ttf",
        "C:/Windows/Fonts/segoeui.ttf",
    };
    std::string body_path;
    for (const char* p : body_candidates) {
        if (fs::exists(p)) { body_path = p; break; }
    }
    std::string bold_path;
    for (const char* p : bold_candidates) {
        if (fs::exists(p)) { bold_path = p; break; }
    }
    if (!body_path.empty()) {
        ImFontConfig cfg{};
        cfg.OversampleH = 2;
        cfg.OversampleV = 2;
        g_font_body = io.Fonts->AddFontFromFileTTF(body_path.c_str(), 17.0f, &cfg);
        g_font_small = io.Fonts->AddFontFromFileTTF(body_path.c_str(), 14.0f, &cfg);
    }
    if (!bold_path.empty()) {
        ImFontConfig cfg{};
        cfg.OversampleH = 2;
        cfg.OversampleV = 2;
        g_font_title = io.Fonts->AddFontFromFileTTF(bold_path.c_str(), 21.0f, &cfg);
    }
    if (!g_font_body) g_font_body = io.Fonts->AddFontDefault();
    if (!g_font_title) g_font_title = g_font_body;
    if (!g_font_small) g_font_small = g_font_body;
    io.FontDefault = g_font_body;
}

/* Sleek modern pill toggle switch with label & optional subtitle. */
bool DrawToggleSwitch(const char* label, bool* v, const char* subtitle = nullptr) {
    ImGui::PushID(label);
    const float h = 22.0f;
    const float w = 42.0f;
    const float r = h * 0.5f;

    ImGui::BeginGroup();
    const ImVec2 start = ImGui::GetCursorScreenPos();
    const float avail_w = ImGui::GetContentRegionAvail().x;
    const float row_h = subtitle ? 38.0f : 26.0f;

    ImGui::InvisibleButton("##toggle_btn", ImVec2(avail_w, row_h));
    const bool clicked = ImGui::IsItemClicked();
    const bool hovered = ImGui::IsItemHovered();
    if (clicked) *v = !(*v);

    ImDrawList* dl = ImGui::GetWindowDrawList();
    if (hovered) {
        dl->AddRectFilled(start, ImVec2(start.x + avail_w, start.y + row_h),
                          IM_COL32(255, 255, 255, 10), 6.0f);
    }

    const float text_y = subtitle ? (start.y + 2.0f) : (start.y + (row_h - ImGui::GetTextLineHeight()) * 0.5f);
    dl->AddText(ImVec2(start.x + 4.0f, text_y), IM_COL32(236, 242, 252, 255), label);
    if (subtitle) {
        if (g_font_small) ImGui::PushFont(g_font_small);
        dl->AddText(ImVec2(start.x + 4.0f, start.y + 20.0f), IM_COL32(138, 152, 180, 255), subtitle);
        if (g_font_small) ImGui::PopFont();
    }

    const ImVec2 pill_p0(start.x + avail_w - w - 4.0f, start.y + (row_h - h) * 0.5f);
    const ImVec2 pill_p1(pill_p0.x + w, pill_p0.y + h);
    const ImU32 bg_col = *v
        ? (hovered ? IM_COL32(88, 174, 255, 255) : IM_COL32(62, 152, 246, 255))
        : (hovered ? IM_COL32(70, 82, 108, 255)  : IM_COL32(48, 57, 78, 255));
    dl->AddRectFilled(pill_p0, pill_p1, bg_col, r);
    const float knob_x = *v ? (pill_p1.x - r) : (pill_p0.x + r);
    dl->AddCircleFilled(ImVec2(knob_x, pill_p0.y + r), r - 3.0f, IM_COL32(248, 251, 255, 255));
    ImGui::EndGroup();
    ImGui::PopID();
    return clicked;
}

void DrawSectionHeader(const char* title, const char* desc = nullptr) {
    ImGui::Spacing();
    if (g_font_title) ImGui::PushFont(g_font_title);
    ImGui::TextColored(ImVec4(0.45f, 0.76f, 1.00f, 1.0f), "%s", title);
    if (g_font_title) ImGui::PopFont();
    if (desc) {
        if (g_font_small) ImGui::PushFont(g_font_small);
        ImGui::TextColored(ImVec4(0.56f, 0.62f, 0.74f, 1.0f), "%s", desc);
        if (g_font_small) ImGui::PopFont();
    }
    ImGui::Separator();
    ImGui::Spacing();
}

void DrawSubHeader(const char* label) {
    ImGui::Spacing();
    ImGui::TextColored(ImVec4(0.56f, 0.80f, 1.00f, 1.0f), "%s", label);
    ImGui::Separator();
    ImGui::Spacing();
}

void ensure_imgui_gl_initialized() {
    if (!g_imgui_ctx) {
        g_imgui_ctx = ImGui::CreateContext();
        ImGui::SetCurrentContext(g_imgui_ctx);
        ImGuiIO& init_io = ImGui::GetIO();
        init_io.IniFilename = nullptr;
        init_io.ConfigFlags |= ImGuiConfigFlags_NavEnableKeyboard;
        load_modern_fonts();
        apply_modern_tod_style();
    }
    ImGui::SetCurrentContext(g_imgui_ctx);
    if (!g_gl_ready) {
        g_gl_ready = ImGui_ImplOpenGL3_Init(nullptr);
    }
}

/* ==================== PROVIDER CALLBACKS ==================== */

int tod_attach(void* /*ctx*/, void* sdl_window, void* gl_context, const PsxMenuHost* host) {
    g_host = host;
    g_window = static_cast<SDL_Window*>(sdl_window);
    g_attached = true;
    tod_voice_shutdown();
    g_pause_held = false;
    {
        std::lock_guard<std::mutex> lk(g_mu);
        g_open = false;
        g_restart_needed = false;
        g_event_queue.clear();
        g_pending_session_edits.clear();
        g_pending_video_apply = false;
        load_settings_file_locked();
    }

    refresh_host_graphics_main_thread();
    {
        TodModSettings snap;
        { std::lock_guard<std::mutex> lk(g_mu); snap = g_cfg; }
        apply_hd_textures_main_thread(snap);
    }

    tod_voice_init();
    tod_voice_set_window(g_window);
    {
        TodModSettings snap;
        {
            std::lock_guard<std::mutex> lk(g_mu);
            snap = g_cfg;
        }
        push_voice_from_settings(snap);
        push_qol_from_settings(snap);
    }
    g_pending_apply.store(true);

#if defined(TOD_HAS_RECOMP_UI_MENU)
    g_child = recomp_ui_psx_menu_provider();
    if (g_child && g_child->attach) {
        g_child_attached = (g_child->attach(g_child->ctx, sdl_window, gl_context, host) != 0);
    }
#else
    (void)gl_context;
#endif
    std::fprintf(stdout, "tod_f1_settings: Modern F1 Settings & QoL overlay attached (press F1 in-game)\n");
    return 1;
}

int tod_event(void* /*ctx*/, const void* sdl_event) {
    flush_pending_main_thread();
    if (!sdl_event) return 0;

    const SDL_Event& e = *static_cast<const SDL_Event*>(sdl_event);

#if defined(PSX_SDL3)
    if (e.type == SDL_EVENT_KEY_DOWN && !e.key.repeat && e.key.key == SDLK_F1) {
        if (g_child_attached && g_child && g_child->is_open && g_child->is_open(g_child->ctx)) {
            if (g_child->set_open) g_child->set_open(g_child->ctx, 0);
        }
        bool next_open = false;
        {
            std::lock_guard<std::mutex> lk(g_mu);
            next_open = !g_open;
        }
        set_open_main_thread(next_open);
        return 1;
    }

    bool open_now = false;
    {
        std::lock_guard<std::mutex> lk(g_mu);
        open_now = g_open;
    }

    if (open_now) {
        if (e.type == SDL_EVENT_KEY_DOWN && !e.key.repeat && e.key.key == SDLK_ESCAPE) {
            set_open_main_thread(false);
            return 1;
        }
        if (e.type == SDL_EVENT_MOUSE_MOTION) {
            QueuedUiEvent q{};
            q.kind = QueuedUiEvent::MouseMove;
            q.x = e.motion.x;
            q.y = e.motion.y;
            std::lock_guard<std::mutex> lk(g_mu);
            g_event_queue.push_back(q);
            return 1;
        }
        if (e.type == SDL_EVENT_MOUSE_BUTTON_DOWN || e.type == SDL_EVENT_MOUSE_BUTTON_UP) {
            int btn = -1;
            if (e.button.button == SDL_BUTTON_LEFT) btn = 0;
            else if (e.button.button == SDL_BUTTON_RIGHT) btn = 1;
            else if (e.button.button == SDL_BUTTON_MIDDLE) btn = 2;
            if (btn >= 0) {
                QueuedUiEvent q{};
                q.kind = QueuedUiEvent::MouseButton;
                q.x = e.button.x;
                q.y = e.button.y;
                q.button = btn;
                q.down = (e.type == SDL_EVENT_MOUSE_BUTTON_DOWN);
                std::lock_guard<std::mutex> lk(g_mu);
                g_event_queue.push_back(q);
            }
            return 1;
        }
        if (e.type == SDL_EVENT_MOUSE_WHEEL) {
            QueuedUiEvent q{};
            q.kind = QueuedUiEvent::MouseWheel;
            q.x = e.wheel.x;
            q.y = e.wheel.y;
            std::lock_guard<std::mutex> lk(g_mu);
            g_event_queue.push_back(q);
            return 1;
        }
        switch (e.type) {
        case SDL_EVENT_KEY_DOWN:
        case SDL_EVENT_KEY_UP:
        case SDL_EVENT_TEXT_INPUT:
        case SDL_EVENT_GAMEPAD_BUTTON_DOWN:
        case SDL_EVENT_GAMEPAD_BUTTON_UP:
        case SDL_EVENT_GAMEPAD_AXIS_MOTION:
            return 1;
        default:
            return 0;
        }
    }
#else
    (void)e;
#endif

    if (g_child_attached && g_child && g_child->event) {
        return g_child->event(g_child->ctx, sdl_event);
    }
    return 0;
}

int tod_is_open(void* /*ctx*/) {
    flush_pending_main_thread();
    bool open_now = false;
    {
        std::lock_guard<std::mutex> lk(g_mu);
        open_now = g_open;
    }
    if (!open_now) {
        tod_voice_poll_live();
        tod_qol_tick();
        tod_sweeper_tick();
        tod_ost_tick();
    }
    if (open_now) return 1;
    if (g_child_attached && g_child && g_child->is_open) {
        return g_child->is_open(g_child->ctx);
    }
    return 0;
}

void tod_set_open(void* /*ctx*/, int open) {
    if (!open) {
        set_open_main_thread(false);
        if (g_child_attached && g_child && g_child->set_open) {
            g_child->set_open(g_child->ctx, 0);
        }
    } else {
        set_open_main_thread(true);
    }
}

void tod_draw(void* /*ctx*/, int w, int h) {
    bool open_now = false;
    bool show_hud = false;
    bool restart_needed_copy = false;
    TodModSettings cfg_copy{};
    HostGraphicsState gfx_copy{};
    std::vector<QueuedUiEvent> events;
    {
        std::lock_guard<std::mutex> lk(g_mu);
        open_now = g_open;
        show_hud = (g_cfg.show_fps_hud != 0);
        cfg_copy = g_cfg;
        gfx_copy = g_gfx;
        if (open_now) {
            restart_needed_copy = g_restart_needed;
            events.swap(g_event_queue);
        }
    }

    /* Update frame pacing metrics for FPS HUD */
    const uint64_t now = SDL_GetPerformanceCounter();
    const uint64_t freq = SDL_GetPerformanceFrequency();
    float dt = (g_last_ticks && now > g_last_ticks && freq)
        ? static_cast<float>(static_cast<double>(now - g_last_ticks) / static_cast<double>(freq))
        : (1.0f / 60.0f);
    if (dt <= 0.0f || dt > 0.25f) dt = 1.0f / 60.0f;
    g_last_ticks = now;
    g_ms_smooth = g_ms_smooth * 0.90f + (dt * 1000.0f) * 0.10f;
    g_fps_smooth = (g_ms_smooth > 0.1f) ? (1000.0f / g_ms_smooth) : 60.0f;

    TodSweeperStatus sw_stat{};
    tod_sweeper_get_status(&sw_stat);

    if (!open_now && !show_hud && !sw_stat.active) {
        if (g_child_attached && g_child && g_child->draw) {
            g_child->draw(g_child->ctx, w, h);
        }
        return;
    }
    if (w <= 0 || h <= 0) return;

    if (!open_now && g_child_attached && g_child && g_child->draw) {
        g_child->draw(g_child->ctx, w, h);
    }

    ImGuiContext* prev_ctx = ImGui::GetCurrentContext();
    ensure_imgui_gl_initialized();
    if (!g_gl_ready) {
        ImGui::SetCurrentContext(prev_ctx);
        return;
    }

    ImGuiIO& io = ImGui::GetIO();
    io.DisplaySize = ImVec2(static_cast<float>(w), static_cast<float>(h));
    io.DisplayFramebufferScale = ImVec2(1.0f, 1.0f);
    io.DeltaTime = dt;
    if (g_status_timer > 0.0) g_status_timer = std::max(0.0, g_status_timer - static_cast<double>(dt));

    if (open_now) {
        float scale_x = 1.0f, scale_y = 1.0f;
        if (g_window) {
            int win_w = 0, win_h = 0;
            SDL_GetWindowSize(g_window, &win_w, &win_h);
            if (win_w > 0 && win_h > 0) {
                scale_x = static_cast<float>(w) / static_cast<float>(win_w);
                scale_y = static_cast<float>(h) / static_cast<float>(win_h);
            }
        }
        for (const auto& ev : events) {
            switch (ev.kind) {
            case QueuedUiEvent::MouseMove:
                io.AddMousePosEvent(ev.x * scale_x, ev.y * scale_y);
                break;
            case QueuedUiEvent::MouseButton:
                io.AddMousePosEvent(ev.x * scale_x, ev.y * scale_y);
                io.AddMouseButtonEvent(ev.button, ev.down);
                break;
            case QueuedUiEvent::MouseWheel:
                io.AddMouseWheelEvent(ev.x, ev.y);
                break;
            }
        }
    }

    ImGui_ImplOpenGL3_NewFrame();
    ImGui::NewFrame();

    /* ==================== IN-GAME FPS / RESOLUTION HUD PILL ==================== */
    if (show_hud) {
        ImGui::SetNextWindowPos(ImVec2(static_cast<float>(w) - 14.0f, 14.0f),
                                ImGuiCond_Always, ImVec2(1.0f, 0.0f));
        ImGui::PushStyleVar(ImGuiStyleVar_WindowPadding, ImVec2(12.0f, 6.0f));
        ImGui::PushStyleVar(ImGuiStyleVar_WindowRounding, 14.0f);
        ImGui::PushStyleColor(ImGuiCol_WindowBg, ImVec4(0.04f, 0.05f, 0.09f, 0.78f));
        if (ImGui::Begin("##TodFpsHud", nullptr,
                         ImGuiWindowFlags_NoDecoration | ImGuiWindowFlags_AlwaysAutoResize |
                         ImGuiWindowFlags_NoInputs | ImGuiWindowFlags_NoNav |
                         ImGuiWindowFlags_NoFocusOnAppearing)) {
            if (g_font_small) ImGui::PushFont(g_font_small);
            const int res_x = res_idx_to_scale(gfx_copy.internal_res_idx);
            ImGui::TextColored(ImVec4(0.35f, 0.90f, 0.62f, 1.0f), "%.1f FPS", g_fps_smooth);
            ImGui::SameLine(0.0f, 8.0f);
            ImGui::TextColored(ImVec4(0.68f, 0.74f, 0.84f, 1.0f), "| %.1f ms | %dx (%dx%d)",
                               g_ms_smooth, res_x, w, h);
            if (g_font_small) ImGui::PopFont();
        }
        ImGui::End();
        ImGui::PopStyleColor();
        ImGui::PopStyleVar(2);
    }

    /* ==================== IN-GAME TEXTURE SWEEPER PROGRESS PILL ==================== */
    if (sw_stat.active) {
        GpuHdTextureDiag sw_hd{};
        gpu_hd_textures_get_diag(&sw_hd);
        ImGui::SetNextWindowPos(ImVec2(14.0f, 14.0f), ImGuiCond_Always, ImVec2(0.0f, 0.0f));
        ImGui::PushStyleVar(ImGuiStyleVar_WindowPadding, ImVec2(12.0f, 7.0f));
        ImGui::PushStyleVar(ImGuiStyleVar_WindowRounding, 14.0f);
        ImGui::PushStyleColor(ImGuiCol_WindowBg, ImVec4(0.05f, 0.09f, 0.16f, 0.88f));
        if (ImGui::Begin("##TodSweeperHud", nullptr,
                         ImGuiWindowFlags_NoDecoration | ImGuiWindowFlags_AlwaysAutoResize |
                         ImGuiWindowFlags_NoSavedSettings | ImGuiWindowFlags_NoInputs |
                         ImGuiWindowFlags_NoFocusOnAppearing)) {
            if (g_font_small) ImGui::PushFont(g_font_small);
            ImGui::TextColored(ImVec4(0.98f, 0.82f, 0.36f, 1.0f), "SWEEPING MAPS");
            ImGui::SameLine(0.0f, 8.0f);
            ImGui::TextColored(ImVec4(0.86f, 0.92f, 1.00f, 1.0f), "%d / %d (ID %u) | Dumped: %llu | F1 to Stop",
                               sw_stat.current_idx, sw_stat.end_idx,
                               static_cast<unsigned>(sw_stat.target_map_id),
                               static_cast<unsigned long long>(sw_hd.dumped_textures));
            if (g_font_small) ImGui::PopFont();
        }
        ImGui::End();
        ImGui::PopStyleColor();
        ImGui::PopStyleVar(2);
    }

    if (!open_now) {
        ImGui::Render();
        ImGui_ImplOpenGL3_RenderDrawData(ImGui::GetDrawData());
        ImGui::SetCurrentContext(prev_ctx);
        return;
    }

    /* ==================== MODERN F1 SETTINGS MODAL ==================== */
    ImDrawList* bg = ImGui::GetBackgroundDrawList();
    bg->AddRectFilled(ImVec2(0, 0), ImVec2(static_cast<float>(w), static_cast<float>(h)),
                      IM_COL32(4, 7, 14, 155));

    const float modal_w = std::min(860.0f, static_cast<float>(w) - 36.0f);
    const float modal_h = std::min(600.0f, static_cast<float>(h) - 36.0f);
    ImGui::SetNextWindowSize(ImVec2(modal_w, modal_h), ImGuiCond_Always);
    ImGui::SetNextWindowPos(ImVec2(static_cast<float>(w) * 0.5f, static_cast<float>(h) * 0.5f),
                            ImGuiCond_Always, ImVec2(0.5f, 0.5f));

    bool keep_open = true;
    bool changed_ws = false;
    bool changed_any = false;
    bool changed_pause = false;
    bool video_dirty = false;
    std::vector<PendingSessionEdit> session_edits;
    auto queue_session = [&](int setting, int value) {
        session_edits.push_back(PendingSessionEdit{setting, value});
    };

    if (ImGui::Begin("##TodModernSettings", nullptr,
                     ImGuiWindowFlags_NoTitleBar | ImGuiWindowFlags_NoResize |
                     ImGuiWindowFlags_NoMove | ImGuiWindowFlags_NoCollapse |
                     ImGuiWindowFlags_NoScrollbar)) {

        const float sidebar_w = 196.0f;
        const float footer_h = 46.0f;
        const float body_h = modal_h - footer_h;

        /* ---------- LEFT SIDEBAR ---------- */
        ImGui::PushStyleColor(ImGuiCol_ChildBg, ImVec4(0.042f, 0.052f, 0.082f, 1.00f));
        ImGui::PushStyleVar(ImGuiStyleVar_WindowPadding, ImVec2(14.0f, 16.0f));
        if (ImGui::BeginChild("##Sidebar", ImVec2(sidebar_w, body_h), false)) {
            if (g_font_title) ImGui::PushFont(g_font_title);
            ImGui::TextColored(ImVec4(0.95f, 0.97f, 1.00f, 1.0f), "Tales of Destiny");
            if (g_font_title) ImGui::PopFont();
            if (g_font_small) ImGui::PushFont(g_font_small);
            ImGui::TextColored(ImVec4(0.95f, 0.82f, 0.48f, 1.0f), "REBORN  |  v0.2.4");
            if (g_font_small) ImGui::PopFont();
            ImGui::Spacing();
            ImGui::Separator();
            ImGui::Spacing();

            static const char* kNavNames[PAGE_COUNT] = {
                "Graphics",
                "Widescreen",
                "Voice & Audio",
                "Gameplay QoL",
                "Display & Utility"
            };
            for (int p = 0; p < PAGE_COUNT; ++p) {
                const bool active = (g_active_page == p);
                const ImVec2 pos = ImGui::GetCursorScreenPos();
                const float btn_w = sidebar_w - 28.0f;
                const float btn_h = 38.0f;

                ImGui::PushStyleColor(ImGuiCol_Button,
                    active ? ImVec4(0.16f, 0.28f, 0.50f, 0.95f) : ImVec4(0.0f, 0.0f, 0.0f, 0.0f));
                ImGui::PushStyleColor(ImGuiCol_ButtonHovered,
                    active ? ImVec4(0.20f, 0.34f, 0.58f, 1.00f) : ImVec4(0.12f, 0.16f, 0.25f, 0.85f));
                ImGui::PushStyleColor(ImGuiCol_ButtonActive, ImVec4(0.22f, 0.38f, 0.66f, 1.00f));
                ImGui::PushStyleVar(ImGuiStyleVar_ButtonTextAlign, ImVec2(0.08f, 0.5f));
                if (ImGui::Button(kNavNames[p], ImVec2(btn_w, btn_h))) {
                    g_active_page = p;
                }
                ImGui::PopStyleVar();
                ImGui::PopStyleColor(3);

                if (active) {
                    ImGui::GetWindowDrawList()->AddRectFilled(
                        ImVec2(pos.x, pos.y + 6.0f),
                        ImVec2(pos.x + 3.5f, pos.y + btn_h - 6.0f),
                        IM_COL32(82, 178, 255, 255), 2.0f);
                }
            }

            /* Quick status pill near bottom of sidebar */
            ImGui::SetCursorPosY(body_h - 62.0f);
            ImGui::Separator();
            ImGui::Spacing();
            int loaded_clips = 0, is_playing = 0;
            tod_voice_get_status(&loaded_clips, &is_playing, nullptr, 0);
            if (g_font_small) ImGui::PushFont(g_font_small);
            ImGui::TextColored(loaded_clips > 0 ? ImVec4(0.36f, 0.88f, 0.58f, 1.0f)
                                                : ImVec4(0.95f, 0.75f, 0.35f, 1.0f),
                               "Voices: %d clips", loaded_clips);
            if (g_font_small) ImGui::PopFont();
        }
        ImGui::EndChild();
        ImGui::PopStyleVar();
        ImGui::PopStyleColor();

        ImGui::SameLine(0.0f, 0.0f);

        /* ---------- RIGHT CONTENT PANEL ---------- */
        ImGui::PushStyleVar(ImGuiStyleVar_WindowPadding, ImVec2(22.0f, 16.0f));
        if (ImGui::BeginChild("##Content", ImVec2(modal_w - sidebar_w, body_h), false)) {

            /* ==================== PAGE 1: GRAPHICS ==================== */
            if (g_active_page == PAGE_GRAPHICS) {
                DrawSectionHeader("Graphics", "DuckStation-style internal resolution, shaders, and filtering.");

                static const char* kResLabels[] = {
                    "1x (Native 240p)", "2x (480p)", "3x (720p)", "4x (960p)",
                    "5x (1200p)", "6x (1440p)", "8x (1920p / 4K)"
                };
                if (ImGui::Combo("Internal Resolution", &gfx_copy.internal_res_idx, kResLabels, 7)) {
                    gfx_copy.video.internal_resolution = res_idx_to_scale(gfx_copy.internal_res_idx);
                    video_dirty = true;
                    queue_session(PSX_MENU_SESSION_INTERNAL_RESOLUTION, gfx_copy.internal_res_idx);
                }

                static const char* kDisplayModes[] = {"Windowed", "Borderless Fullscreen", "Exclusive Fullscreen"};
                if (ImGui::Combo("Display Mode", &gfx_copy.video.fullscreen, kDisplayModes, 3)) {
                    video_dirty = true;
                }

                if (gfx_copy.video.fullscreen == 0) {
                    int scale_idx = std::clamp(gfx_copy.window_scale - 1, 0, 3);
                    static const char* kWinScales[] = {"1x (320p)", "2x (640p)", "3x (960p)", "4x (1280p)"};
                    if (ImGui::Combo("Window Scale", &scale_idx, kWinScales, 4)) {
                        gfx_copy.window_scale = scale_idx + 1;
                        queue_session(PSX_MENU_SESSION_WINDOW_SCALE, gfx_copy.window_scale);
                    }
                }

                int vsync_idx = vsync_val_to_idx(gfx_copy.video.vsync);
                static const char* kVsyncLabels[] = {"Off", "On", "Adaptive", "VRR"};
                if (ImGui::Combo("VSync", &vsync_idx, kVsyncLabels, 4)) {
                    gfx_copy.video.vsync = vsync_idx_to_val(vsync_idx);
                    video_dirty = true;
                }

                int ss_idx = ss_milli_to_idx(gfx_copy.video.supersample_milli);
                static const char* kSsLabels[] = {"Off (1x)", "2x Supersampling", "3x Supersampling", "4x Supersampling"};
                if (ImGui::Combo("Supersampling", &ss_idx, kSsLabels, 4)) {
                    gfx_copy.video.supersample_milli = ss_idx_to_milli(ss_idx);
                    video_dirty = true;
                }

                bool fg_on = gfx_copy.video.frame_generation != 0;
                if (DrawToggleSwitch("Frame Generation / Interpolation", &fg_on, "Smooths 30fps scenes on high-refresh monitors")) {
                    gfx_copy.video.frame_generation = fg_on ? 1 : 0;
                    video_dirty = true;
                }

                DrawSubHeader("Enhancements & Filtering");

                static const char* kTexFilterLabels[] = {"Game Default", "Nearest-Neighbor (Sharp)", "Bilinear (Smooth)", "xBR (Pixel Upscale)"};
                if (ImGui::Combo("Texture Filtering", &gfx_copy.texture_filter, kTexFilterLabels, 4)) {
                    queue_session(PSX_MENU_SESSION_TEXTURE_FILTERING, gfx_copy.texture_filter);
                }

                static const char* kAaLabels[] = {"Off", "FXAA", "FXAA HQ"};
                if (ImGui::Combo("Anti-Aliasing", &gfx_copy.antialiasing, kAaLabels, 3)) {
                    queue_session(PSX_MENU_SESSION_ANTIALIASING, gfx_copy.antialiasing);
                }

                static const char* kDitherLabels[] = {"Off (True Color 24-bit)", "Console (PS1 15-bit Dither)", "Fine Dithering"};
                if (ImGui::Combo("Dithering / Color Depth", &gfx_copy.dithering, kDitherLabels, 3)) {
                    queue_session(PSX_MENU_SESSION_DITHERING, gfx_copy.dithering);
                }

                static const char* kSmoothLabels[] = {"Game Default", "Smooth", "Sharp"};
                if (ImGui::Combo("Display Smoothing", &gfx_copy.smoothing, kSmoothLabels, 3)) {
                    queue_session(PSX_MENU_SESSION_SMOOTHING, gfx_copy.smoothing);
                }

                bool pgxp_on = gfx_copy.pgxp != 0;
                if (DrawToggleSwitch("PGXP Geometry Correction", &pgxp_on, "Reduces PS1 polygon wobble (applies on restart)")) {
                    gfx_copy.pgxp = pgxp_on ? 1 : 0;
                    queue_session(PSX_MENU_SESSION_PGXP, gfx_copy.pgxp);
                }

                bool crt_on = gfx_copy.crt_filter != 0;
                if (DrawToggleSwitch("CRT Shader Filter", &crt_on, "Retro CRT phosphor look (applies on restart)")) {
                    gfx_copy.crt_filter = crt_on ? 1 : 0;
                    queue_session(PSX_MENU_SESSION_CRT_FILTER, gfx_copy.crt_filter);
                }

                bool scan_on = gfx_copy.scanlines != 0;
                if (DrawToggleSwitch("Scanlines", &scan_on, "Overlay crisp horizontal scanlines")) {
                    gfx_copy.scanlines = scan_on ? 1 : 0;
                    queue_session(PSX_MENU_SESSION_SCANLINES, gfx_copy.scanlines);
                }

                DrawSubHeader("HD Remaster Textures & Sprites (Live)");
                {
                    GpuHdTextureDiag hd_diag{};
                    gpu_hd_textures_get_diag(&hd_diag);
                    if (g_font_small) ImGui::PushFont(g_font_small);
                    ImGui::TextColored(hd_diag.replacements ? ImVec4(0.38f, 0.90f, 0.58f, 1.0f)
                                                            : ImVec4(0.68f, 0.74f, 0.84f, 1.0f),
                                       "HD Pack: %zu replacement(s) loaded  |  Dumped: %llu",
                                       hd_diag.replacement_count,
                                       static_cast<unsigned long long>(hd_diag.dumped_textures));
                    if (g_font_small) ImGui::PopFont();
                }

                bool hd_on = cfg_copy.hd_textures_enabled != 0;
                if (DrawToggleSwitch("Use HD Upscaled Textures & Sprites", &hd_on, "Toggle live between HD Remaster art and Original 1997 PS1 textures")) {
                    cfg_copy.hd_textures_enabled = hd_on ? 1 : 0;
                    g_pending_hd_apply.store(true);
                    changed_any = true;
                }

                bool dump_on = cfg_copy.hd_texture_dump != 0;
                if (DrawToggleSwitch("Dump New Textures While Playing", &dump_on, "Saves unseen backgrounds & NPC sprites to mods/hd_textures/dumps")) {
                    cfg_copy.hd_texture_dump = dump_on ? 1 : 0;
                    g_pending_hd_apply.store(true);
                    changed_any = true;
                }

                if (ImGui::SmallButton("Reload HD Textures")) {
                    g_pending_hd_reload.store(true);
                    g_status_msg = "Reloading HD textures...";
                    g_status_timer = 2.0;
                }

                DrawSubHeader("Offline HD Texture Sweeper & Debug Warp");
                {
                    static int ui_start_idx = 0;
                    static int ui_end_idx = 1305;
                    static int ui_frames_per_map = 35;
                    static bool ui_include_world = false;
                    static int ui_warp_map_id = 2;

                    const int max_tbl = (sw_stat.total_maps > 0) ? (sw_stat.total_maps - 1) : 1305;
                    if (ui_end_idx > max_tbl) ui_end_idx = max_tbl;
                    if (ui_start_idx > ui_end_idx) ui_start_idx = ui_end_idx;

                    if (g_font_small) ImGui::PushFont(g_font_small);
                    ImGui::TextColored(sw_stat.active ? ImVec4(0.98f, 0.82f, 0.36f, 1.0f)
                                                      : ImVec4(0.68f, 0.74f, 0.84f, 1.0f),
                                       "Status: %s", sw_stat.status_text);
                    ImGui::TextDisabled("Live Map ID: %u  |  Scene State: %u  |  Table Maps: %d  (Hold F9 Fast-Forward to sweep 5x faster!)",
                                        static_cast<unsigned>(sw_stat.current_map_id),
                                        static_cast<unsigned>(sw_stat.scene_state),
                                        sw_stat.total_maps);
                    if (g_font_small) ImGui::PopFont();

                    ImGui::SetNextItemWidth(110.0f);
                    ImGui::InputInt("Start Idx", &ui_start_idx, 10, 100);
                    ui_start_idx = std::clamp(ui_start_idx, 0, max_tbl);
                    ImGui::SameLine();
                    ImGui::SetNextItemWidth(110.0f);
                    ImGui::InputInt("End Idx", &ui_end_idx, 10, 100);
                    ui_end_idx = std::clamp(ui_end_idx, ui_start_idx, max_tbl);
                    ImGui::SameLine();
                    ImGui::SetNextItemWidth(100.0f);
                    ImGui::InputInt("Frames/Map", &ui_frames_per_map, 5, 15);
                    ui_frames_per_map = std::clamp(ui_frames_per_map, 15, 180);

                    ImGui::Checkbox("Include World Maps (>= 4096)", &ui_include_world);

                    if (!sw_stat.active) {
                        if (ImGui::Button("Start Map Sweep", ImVec2(150.0f, 30.0f))) {
                            if (tod_sweeper_start_maps(ui_start_idx, ui_end_idx, ui_frames_per_map, ui_include_world ? 1 : 0)) {
                                g_status_msg = "Map Texture Sweep started!";
                                g_status_timer = 2.5;
                                keep_open = false;
                            } else {
                                TodSweeperStatus err_st{};
                                tod_sweeper_get_status(&err_st);
                                g_status_msg = err_st.status_text;
                                g_status_timer = 3.5;
                            }
                        }
                        if (sw_stat.resume_idx > 0 && sw_stat.resume_idx <= max_tbl) {
                            ImGui::SameLine();
                            char res_label[64];
                            std::snprintf(res_label, sizeof(res_label), "Resume (%d..%d)", sw_stat.resume_idx, max_tbl);
                            if (ImGui::Button(res_label, ImVec2(165.0f, 30.0f))) {
                                ui_start_idx = sw_stat.resume_idx;
                                ui_end_idx = max_tbl;
                                if (tod_sweeper_start_maps(ui_start_idx, ui_end_idx, ui_frames_per_map, ui_include_world ? 1 : 0)) {
                                    g_status_msg = "Resumed Map Texture Sweep!";
                                    g_status_timer = 2.5;
                                    keep_open = false;
                                }
                            }
                        }
                    } else {
                        if (ImGui::Button("Stop Map Sweep", ImVec2(150.0f, 30.0f))) {
                            tod_sweeper_stop();
                            g_status_msg = "Map Texture Sweep stopped.";
                            g_status_timer = 2.5;
                        }
                    }

                    ImGui::Spacing();
                    ImGui::SetNextItemWidth(120.0f);
                    ImGui::InputInt("Map ID", &ui_warp_map_id, 1, 10);
                    ui_warp_map_id = std::clamp(ui_warp_map_id, 1, 4114);
                    ImGui::SameLine();
                    if (ImGui::Button("Warp Now", ImVec2(110.0f, 26.0f))) {
                        if (tod_sweeper_warp_to_map_id(static_cast<uint16_t>(ui_warp_map_id))) {
                            g_status_msg = "Warping to Map ID...";
                            g_status_timer = 2.0;
                            keep_open = false;
                        } else {
                            g_status_msg = "Load a save or start a New Game before warping.";
                            g_status_timer = 3.0;
                        }
                    }

                    bool dbg_on = sw_stat.native_debug_mode != 0;
                    if (DrawToggleSwitch("Native Debug Mode (R1=Battle, R2=Map, X+R2=Event)", &dbg_on,
                                         "Unlocks Namco developer hotkeys & Title Screen Debug Room (0x80171DA0)")) {
                        tod_sweeper_set_native_debug(dbg_on ? 1 : 0);
                        g_status_msg = dbg_on ? "Native Debug Mode enabled (R1=Battle, R2=Map)." : "Native Debug Mode disabled.";
                        g_status_timer = 2.5;
                    }

                    bool wtw_on = sw_stat.walk_through_walls != 0;
                    if (DrawToggleSwitch("Walk Through Walls (Hold Square)", &wtw_on,
                                         "Allows walking freely through walls in any room (0x801B68BA)")) {
                        tod_sweeper_set_walk_through_walls(wtw_on ? 1 : 0);
                    }
                }

                if (restart_needed_copy) {
                    ImGui::Spacing();
                    ImGui::TextColored(ImVec4(0.98f, 0.78f, 0.35f, 1.0f),
                                       "Some enhancement changes take effect on restart.");
                    if (ImGui::Button("Apply & Quick Restart")) {
                        g_pending_relaunch.store(true);
                    }
                }
            }

            /* ==================== PAGE 2: WIDESCREEN ==================== */
            else if (g_active_page == PAGE_WIDESCREEN) {
                DrawSectionHeader("Widescreen Mod / Patch", "Live aspect ratio & HUD proportion controls.");

                bool ws_on = cfg_copy.widescreen_enabled != 0;
                if (DrawToggleSwitch("Enable Widescreen Mod / Patch", &ws_on, "Expand viewport beyond original 4:3")) {
                    cfg_copy.widescreen_enabled = ws_on ? 1 : 0;
                    changed_ws = true;
                    changed_any = true;
                }

                ImGui::BeginDisabled(!ws_on);
                static const char* kAspectLabels[] = {
                    "4:3 (Original)", "16:9 (Widescreen)", "16:10 (Widescreen)",
                    "21:9 (Ultrawide)", "Adaptive (Fit Window)"
                };
                if (ImGui::Combo("Aspect Ratio", &cfg_copy.aspect_preset, kAspectLabels, 5)) {
                    changed_ws = true;
                    changed_any = true;
                }

                static const char* kProjLabels[] = {
                    "GTE Squash (Standard Widescreen Hack)",
                    "Native-Wide (Experimental)"
                };
                if (ImGui::Combo("Projection Mode", &cfg_copy.native_wide, kProjLabels, 2)) {
                    changed_ws = true;
                    changed_any = true;
                }

                bool prop_hud = cfg_copy.proportional_hud != 0;
                if (DrawToggleSwitch("Keep HUD & Menus Proportional", &prop_hud, "Prevents dialogue boxes and status bars from stretching")) {
                    cfg_copy.proportional_hud = prop_hud ? 1 : 0;
                    changed_ws = true;
                    changed_any = true;
                }
                ImGui::EndDisabled();
            }

            /* ==================== PAGE 3: VOICE & AUDIO ==================== */
            else if (g_active_page == PAGE_VOICE_AUDIO) {
                DrawSectionHeader("Voice Acting & Audio", "Gemini 3.8 TTS full-game voice pack, BGM ducking, and dialogue history.");

                if (ImGui::SliderInt("Game Master Volume", &gfx_copy.master_volume, 0, 100, "%d%%")) {
                    queue_session(PSX_MENU_SESSION_VOLUME, gfx_copy.master_volume);
                }

                DrawSubHeader("Remastered Symphonic Rock OST (Live)");
                {
                    TodOstStatus ost_st{};
                    tod_ost_get_status(&ost_st);
                    if (g_font_small) ImGui::PushFont(g_font_small);
                    ImGui::TextColored(ost_st.playing ? ImVec4(0.38f, 0.90f, 0.58f, 1.0f)
                                                      : ImVec4(0.68f, 0.74f, 0.84f, 1.0f),
                                       "OST Pack: %d / %d tracks ready  |  %s",
                                       ost_st.loaded_tracks, ost_st.indexed_tracks, ost_st.status_text);
                    if (g_font_small) ImGui::PopFont();

                    bool ost_on = cfg_copy.ost_remastered_enabled != 0;
                    if (DrawToggleSwitch("Use Remastered Symphonic Rock OST", &ost_on,
                                         "Toggle live between Orchestral/Rock Remastered OST and Original 1997 PS1 BGM")) {
                        cfg_copy.ost_remastered_enabled = ost_on ? 1 : 0;
                        tod_ost_configure(cfg_copy.ost_remastered_enabled, cfg_copy.ost_volume_pct,
                                          cfg_copy.bgm_duck_enabled ? cfg_copy.bgm_duck_pct : 0);
                        changed_any = true;
                    }
                    ImGui::BeginDisabled(!ost_on);
                    if (ImGui::SliderInt("Remastered OST Volume", &cfg_copy.ost_volume_pct, 0, 100, "%d%%")) {
                        tod_ost_configure(cfg_copy.ost_remastered_enabled, cfg_copy.ost_volume_pct,
                                          cfg_copy.bgm_duck_enabled ? cfg_copy.bgm_duck_pct : 0);
                        changed_any = true;
                    }
                    ImGui::EndDisabled();
                    if (ImGui::SmallButton("Reload OST Pack")) {
                        tod_ost_init();
                        g_status_msg = "Reloaded Remastered OST index.";
                        g_status_timer = 2.0;
                    }
                }

                DrawSubHeader("English Voice Acting");
                bool va_on = cfg_copy.voice_acting_enabled != 0;
                if (DrawToggleSwitch("Enable English Voice Acting", &va_on, "12,745 full-game clips across 80 custom voices")) {
                    cfg_copy.voice_acting_enabled = va_on ? 1 : 0;
                    tod_voice_set_enabled(cfg_copy.voice_acting_enabled);
                    changed_any = true;
                }

                ImGui::BeginDisabled(!va_on);
                if (ImGui::SliderInt("Voice Volume", &cfg_copy.voice_volume_pct, 0, 100, "%d%%")) {
                    tod_voice_set_volume(cfg_copy.voice_volume_pct);
                    changed_any = true;
                }
                if (ImGui::SliderInt("Voice Start Delay", &cfg_copy.voice_delay_ms, 0, 1500, "%d ms")) {
                    tod_voice_set_delay_ms(cfg_copy.voice_delay_ms);
                    changed_any = true;
                }

                bool duck_on = cfg_copy.bgm_duck_enabled != 0;
                if (DrawToggleSwitch("Auto-Duck Game Audio While Speaking", &duck_on, "Temporarily lowers game BGM/SFX during voice lines")) {
                    cfg_copy.bgm_duck_enabled = duck_on ? 1 : 0;
                    tod_voice_set_bgm_duck(cfg_copy.bgm_duck_enabled, cfg_copy.bgm_duck_pct);
                    changed_any = true;
                }
                if (duck_on) {
                    if (ImGui::SliderInt("Ducking Strength", &cfg_copy.bgm_duck_pct, 10, 85, "-%d%%")) {
                        tod_voice_set_bgm_duck(cfg_copy.bgm_duck_enabled, cfg_copy.bgm_duck_pct);
                        changed_any = true;
                    }
                }

                bool auto_adv = cfg_copy.auto_advance_text != 0;
                if (DrawToggleSwitch("Auto-Advance Text After Voice", &auto_adv, "Automatically taps Circle after each spoken or silent (...) line")) {
                    cfg_copy.auto_advance_text = auto_adv ? 1 : 0;
                    tod_voice_set_auto_advance(cfg_copy.auto_advance_text, cfg_copy.auto_advance_delay_ms);
                    changed_any = true;
                }
                if (auto_adv) {
                    if (ImGui::SliderInt("Post-Voice Pause", &cfg_copy.auto_advance_delay_ms, 0, 1500, "%d ms")) {
                        tod_voice_set_auto_advance(cfg_copy.auto_advance_text, cfg_copy.auto_advance_delay_ms);
                        changed_any = true;
                    }
                }

                ImGui::Spacing();
                if (ImGui::Button("Test Next Clip")) {
                    if (tod_voice_test_next()) {
                        g_status_msg = "Playing test clip...";
                        g_status_timer = 2.0;
                    }
                }
                ImGui::SameLine();
                if (ImGui::Button("Stop Voice")) {
                    tod_voice_stop();
                }
                ImGui::SameLine();
                if (ImGui::Button("Reload Voice Pack")) {
                    int n = tod_voice_reload();
                    g_status_msg = "Reloaded " + std::to_string(n) + " clips.";
                    g_status_timer = 2.5;
                }

                /* Dialogue History Log + 1-Click Replay */
                DrawSubHeader("Dialogue History (Click to Replay)");
                const int hcount = tod_voice_history_count();
                if (hcount == 0) {
                    ImGui::TextDisabled("Spoken lines will appear here as you play.");
                } else if (ImGui::BeginChild("##VoiceHistory", ImVec2(0.0f, 155.0f), true)) {
                    for (int i = 0; i < hcount; ++i) {
                        TodVoiceHistoryItem item{};
                        if (!tod_voice_history_get(i, &item)) continue;
                        ImGui::PushID(i);
                        if (ImGui::SmallButton("Replay")) {
                            tod_voice_replay_hash(item.hash_key);
                        }
                        ImGui::SameLine();
                        ImGui::TextColored(ImVec4(0.48f, 0.78f, 1.00f, 1.0f), "%s:", item.speaker);
                        ImGui::SameLine();
                        ImGui::TextWrapped("%s", item.text);
                        ImGui::PopID();
                    }
                    ImGui::EndChild();
                }
                ImGui::EndDisabled();
            }

            /* ==================== PAGE 4: GAMEPLAY QoL ==================== */
            else if (g_active_page == PAGE_GAMEPLAY_QOL) {
                DrawSectionHeader("Gameplay Quality-of-Life", "Live Tales of Destiny pacing, encounter, and reward tweaks.");

                static const char* kEncLabels[] = {
                    "Normal (Original PS1 Rate)",
                    "Half Random Encounters",
                    "No Random Encounters (Bosses/Events Still Trigger)"
                };
                if (ImGui::Combo("Random Encounters", &cfg_copy.encounter_mode, kEncLabels, 3)) {
                    changed_any = true;
                }

                static const char* kMultLabels[] = {"1x (Original)", "2x", "3x", "4x"};
                int exp_idx = std::clamp(cfg_copy.exp_mult - 1, 0, 3);
                if (ImGui::Combo("Battle EXP Multiplier", &exp_idx, kMultLabels, 4)) {
                    cfg_copy.exp_mult = exp_idx + 1;
                    changed_any = true;
                }
                int gald_idx = std::clamp(cfg_copy.gald_mult - 1, 0, 3);
                if (ImGui::Combo("Gald Multiplier", &gald_idx, kMultLabels, 4)) {
                    cfg_copy.gald_mult = gald_idx + 1;
                    changed_any = true;
                }
                int lens_idx = std::clamp(cfg_copy.lens_mult - 1, 0, 3);
                if (ImGui::Combo("Lens Multiplier", &lens_idx, kMultLabels, 4)) {
                    cfg_copy.lens_mult = lens_idx + 1;
                    changed_any = true;
                }

                DrawSubHeader("Exploration, Speed & Rewind");

                bool dash_on = cfg_copy.auto_dash != 0;
                if (DrawToggleSwitch("Auto-Dash (Always Run)", &dash_on, "Automatically holds Square while moving with the D-pad")) {
                    cfg_copy.auto_dash = dash_on ? 1 : 0;
                    changed_any = true;
                }

                float ff_speed = cfg_copy.fast_forward_speed_x10 / 10.0f;
                if (ImGui::SliderFloat("Fast-Forward Speed (F9 Toggle)", &ff_speed, 1.5f, 5.0f, "%.1fx")) {
                    cfg_copy.fast_forward_speed_x10 = std::clamp(static_cast<int>(ff_speed * 10.0f + 0.5f), 15, 50);
                    changed_any = true;
                }

                bool rewind_on = cfg_copy.rewind_enabled != 0;
                if (DrawToggleSwitch("Enable Instant Rewind (F8 Key)", &rewind_on, "Keeps a 50-point rewind ring so you can press F8 to undo mistakes")) {
                    cfg_copy.rewind_enabled = rewind_on ? 1 : 0;
                    changed_any = true;
                }

                DrawSubHeader("Party Recovery");
                bool heal_on = cfg_copy.auto_heal_lead != 0;
                if (DrawToggleSwitch("Auto-Heal Lead HP / TP", &heal_on, "Keeps Stahn's HP and TP topped up outside combat")) {
                    cfg_copy.auto_heal_lead = heal_on ? 1 : 0;
                    changed_any = true;
                }
                if (ImGui::Button("Restore Lead HP / TP Now")) {
                    g_pending_heal_now.store(true);
                    g_status_msg = "Restoring HP/TP...";
                    g_status_timer = 1.5;
                }
            }

            /* ==================== PAGE 6: DISPLAY & UTILITY ==================== */
            else if (g_active_page == PAGE_UTILITY) {
                DrawSectionHeader("Display & Utility", "Performance HUD, controller ports, and session controls.");

                bool hud_on = cfg_copy.show_fps_hud != 0;
                if (DrawToggleSwitch("Show In-Game FPS / Resolution HUD", &hud_on, "Displays a compact FPS, frame-time, and resolution pill in top-right")) {
                    cfg_copy.show_fps_hud = hud_on ? 1 : 0;
                    changed_any = true;
                }

                bool pause_on = cfg_copy.pause_in_menu != 0;
                if (DrawToggleSwitch("Pause Game While F1 Menu Is Open", &pause_on, "Freezes guest CPU & audio while adjusting settings")) {
                    cfg_copy.pause_in_menu = pause_on ? 1 : 0;
                    changed_pause = true;
                    changed_any = true;
                }

                bool swap_on = gfx_copy.port_swapped != 0;
                if (DrawToggleSwitch("Swap Controller Ports 1 & 2", &swap_on, "Routes Player 1 controller to PS1 Port 2")) {
                    gfx_copy.port_swapped = swap_on ? 1 : 0;
                    queue_session(PSX_MENU_SESSION_CONTROLLER_PORT, gfx_copy.port_swapped);
                }

                DrawSubHeader("Session & Updates");
                if (ImGui::Button("Check for Updates", ImVec2(170.0f, 32.0f))) {
                    g_pending_check_updates.store(true);
                    g_status_msg = "Launching updater...";
                    g_status_timer = 2.5;
                }
                ImGui::SameLine();
                if (ImGui::Button("Quick Restart Game", ImVec2(170.0f, 32.0f))) {
                    g_pending_relaunch.store(true);
                }
                ImGui::SameLine();
                if (ImGui::Button("Reset Defaults", ImVec2(140.0f, 32.0f))) {
                    cfg_copy = make_defaults();
                    changed_ws = true;
                    changed_pause = true;
                    changed_any = true;
                    g_status_msg = "Mod defaults restored.";
                    g_status_timer = 2.5;
                }

                ImGui::Spacing();
                ImGui::TextDisabled("Runtime Hotkeys: F1 = Settings | F8 = Rewind | F9 = Fast-Forward | F10 = Launcher Menu");
            }
        }
        ImGui::EndChild();
        ImGui::PopStyleVar();

        /* ---------- BOTTOM FOOTER BAR ---------- */
        ImGui::PushStyleColor(ImGuiCol_ChildBg, ImVec4(0.036f, 0.044f, 0.070f, 1.00f));
        ImGui::PushStyleVar(ImGuiStyleVar_WindowPadding, ImVec2(18.0f, 8.0f));
        if (ImGui::BeginChild("##Footer", ImVec2(modal_w, footer_h), false)) {
            if (g_status_timer > 0.0 && !g_status_msg.empty()) {
                ImGui::TextColored(ImVec4(0.38f, 0.90f, 0.58f, 1.0f), "%s", g_status_msg.c_str());
            } else {
                ImGui::TextDisabled("All changes save automatically to tod_settings.toml");
            }
            ImGui::SameLine(modal_w - 252.0f);
            ImGui::PushStyleColor(ImGuiCol_Button,        ImVec4(0.58f, 0.16f, 0.18f, 1.00f));
            ImGui::PushStyleColor(ImGuiCol_ButtonHovered, ImVec4(0.74f, 0.22f, 0.24f, 1.00f));
            ImGui::PushStyleColor(ImGuiCol_ButtonActive,  ImVec4(0.46f, 0.12f, 0.14f, 1.00f));
            if (ImGui::Button("Quit Game", ImVec2(110.0f, 28.0f))) {
                g_pending_quit.store(true);
            }
            ImGui::PopStyleColor(3);
            ImGui::SameLine(modal_w - 134.0f);
            if (ImGui::Button("Close (F1)", ImVec2(116.0f, 28.0f))) {
                keep_open = false;
            }
        }
        ImGui::EndChild();
        ImGui::PopStyleVar();
        ImGui::PopStyleColor();
    }
    ImGui::End();

    ImGui::Render();
    ImGui_ImplOpenGL3_RenderDrawData(ImGui::GetDrawData());
    ImGui::SetCurrentContext(prev_ctx);

    if (changed_any || video_dirty || !session_edits.empty()) {
        {
            std::lock_guard<std::mutex> lk(g_mu);
            if (changed_any) g_cfg = cfg_copy;
            if (video_dirty) {
                g_gfx.video = gfx_copy.video;
                g_pending_video_next = gfx_copy.video;
                g_pending_video_apply = true;
            }
            if (!session_edits.empty()) {
                g_gfx = gfx_copy;
                g_pending_session_edits.insert(g_pending_session_edits.end(),
                                               session_edits.begin(), session_edits.end());
            }
        }
        if (changed_ws) g_pending_apply.store(true);
        if (changed_pause) g_pending_pause_sync.store(true);
        if (changed_any) g_pending_save.store(true);
        g_status_msg = "Saved.";
        g_status_timer = 1.5;
    }

    if (!keep_open) {
        g_pending_close.store(true);
    }
}

void tod_detach(void* /*ctx*/) {
    if (g_child_attached && g_child && g_child->detach) {
        g_child->detach(g_child->ctx);
    }
    g_child_attached = false;
    g_child = nullptr;

    if (g_imgui_ctx) {
        ImGuiContext* prev = ImGui::GetCurrentContext();
        ImGui::SetCurrentContext(g_imgui_ctx);
        if (g_gl_ready) ImGui_ImplOpenGL3_Shutdown();
        ImGui::DestroyContext(g_imgui_ctx);
        ImGui::SetCurrentContext(prev == g_imgui_ctx ? nullptr : prev);
        g_imgui_ctx = nullptr;
        g_font_body = nullptr;
        g_font_title = nullptr;
        g_font_small = nullptr;
        g_gl_ready = false;
        g_last_ticks = 0;
    }
    tod_voice_shutdown();
    g_pause_held = false;
    g_attached = false;
    g_host = nullptr;
    g_window = nullptr;
    {
        std::lock_guard<std::mutex> lk(g_mu);
        g_open = false;
        g_event_queue.clear();
        g_pending_session_edits.clear();
        g_pending_video_apply = false;
    }
}

const PsxMenuProvider kTodF1Provider = {
    PSX_MENU_ABI_VERSION,
    "tod-f1-settings",
    nullptr,
    tod_attach,
    tod_event,
    tod_is_open,
    tod_set_open,
    tod_draw,
    tod_detach,
};

struct TodF1AutoRegister {
    TodF1AutoRegister() {
        psx_menu_set_provider(&kTodF1Provider);
    }
};

static TodF1AutoRegister g_tod_f1_auto_register;

}  // namespace

extern "C" void tod_settings_get(TodModSettings* out) {
    if (!out) return;
    std::lock_guard<std::mutex> lk(g_mu);
    *out = g_cfg;
}
