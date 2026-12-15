/* tod_sweeper.cpp -- Offline HD Texture Sweeper & Developer Warp for Tales of Destiny Reborn.
 *
 * Verified Tales of Destiny (USA, SLUS-00626) PS1 Main RAM addresses:
 *   0x80171DA0 (u16) : Native developer debug bitmask
 *                        bit 0 (0x0001) = Debug HUD
 *                        bit 1 (0x0002) = In-game field debug hotkeys (R1=Battle, R2=Map, X+R2=Event, X+Select=Movie)
 *                        bit 2 (0x0004) = Title Screen 5th option (Debug Room)
 *   0x801848C0 (u16[]): Master valid Map ID table (1,315 entries matching DAT/M.B, terminated by 0xFFFF)
 *                        1,306 field maps (< 4096) + 9 world/overworld maps (>= 4096)
 *   0x801B4324 (u16) : Master scene state machine (1 = load pending map via func_80106718, 34 = active field)
 *   0x801B68BA (u16) : Walk Through Walls flag (1 = active when holding Square)
 *   0x801B8CE0 (u16) : Current Map ID
 *   0x801B8CEC (u16) : Pending Next Map ID
 *   0x801B8CEE (u16) : Pending Spawn X
 *   0x801B8CF0 (u16) : Pending Spawn Y
 *   0x801B8CF2 (u16) : Pending Layer / Z
 *   0x801B8CF4 (u16) : Pending Facing / Entrance
 *   0x801B8CF6 (u16) : Pending Map Warp Trigger (1 = execute transition)
 */

#include "tod_sweeper.h"
#include "tod_qol.h"

#include "gpu_hd_textures.h"
#include "psx_cyc.h"
#include "psx_memory.h"

#include <algorithm>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <filesystem>
#include <fstream>
#include <mutex>
#include <string>
#include <vector>

namespace {

constexpr uint32_t kAddrDebugFlags = 0x171DA0u; /* uint16 */
constexpr uint32_t kAddrMapTable   = 0x1848C0u; /* uint16[1315] terminated by 0xFFFF */
constexpr uint32_t kAddrSceneState = 0x1B4324u; /* uint16 */
constexpr uint32_t kAddrWalkWalls  = 0x1B68BAu; /* uint16 */
constexpr uint32_t kAddrCurMapId   = 0x1B8CE0u; /* uint16 */
constexpr uint32_t kAddrNextMapId  = 0x1B8CECu; /* uint16 */
constexpr uint32_t kAddrNextX      = 0x1B8CEEu; /* uint16 */
constexpr uint32_t kAddrNextY      = 0x1B8CF0u; /* uint16 */
constexpr uint32_t kAddrNextLayer  = 0x1B8CF2u; /* uint16 */
constexpr uint32_t kAddrNextFacing = 0x1B8CF4u; /* uint16 */
constexpr uint32_t kAddrNextFlag   = 0x1B8CF6u; /* uint16 */

constexpr int kMaxMapTableScan = 1500;
constexpr const char* kProgressFilename = "sweeper_progress.txt";

std::mutex g_sw_mu;
std::vector<uint16_t> g_map_ids;
bool g_active = false;
bool g_completed = false;
bool g_include_world = false;
int g_start_idx = 0;
int g_end_idx = 0;
int g_cur_idx = 0;
int g_maps_done = 0;
int g_frames_per_map = 35;
int g_dwell_frames = 0;
bool g_warp_issued_for_cur = false;
uint16_t g_target_map_id = 0;
int g_resume_idx = -1;
bool g_progress_loaded = false;

bool g_native_debug = false;
bool g_walk_walls = false;

bool g_pending_single_warp = false;
uint16_t g_single_warp_id = 0;

bool g_saved_hd_valid = false;
int g_saved_hd_rep = 1;
int g_saved_hd_dump = 0;

char g_status_text[160] = "Idle. Load a save or start a New Game, then start a Map Sweep.";

bool ram_ready() {
    return g_psx_ram != nullptr && g_psx_ram_size >= PSX_MAIN_RAM_RETAIL_BYTES;
}

uint16_t read_u16(uint32_t off) {
    uint16_t v = 0;
    std::memcpy(&v, g_psx_ram + off, sizeof(v));
    return v;
}

void write_u16(uint32_t off, uint16_t v) {
    std::memcpy(g_psx_ram + off, &v, sizeof(v));
}

void set_status_locked(const char* msg) {
    if (!msg) msg = "";
    std::snprintf(g_status_text, sizeof(g_status_text), "%s", msg);
}

void load_progress_locked() {
    if (g_progress_loaded) return;
    g_progress_loaded = true;
    std::ifstream f(kProgressFilename);
    if (!f.is_open()) return;
    int idx = -1;
    if (f >> idx && idx >= 0) {
        g_resume_idx = idx;
    }
}

void save_progress_locked(int next_idx) {
    g_resume_idx = next_idx;
    std::ofstream f(kProgressFilename, std::ios::trunc);
    if (f.is_open()) {
        f << next_idx << "\n";
    }
}

/* Read the game's own master valid map table from 0x801848C0 in PS1 RAM. */
void refresh_map_table_locked(bool include_world) {
    g_map_ids.clear();
    if (!ram_ready()) return;
    for (int i = 0; i < kMaxMapTableScan; ++i) {
        const uint16_t id = read_u16(kAddrMapTable + static_cast<uint32_t>(i * 2));
        if (id == 0xFFFFu || id == 0u) break;
        if (!include_world && id >= 4096u) continue;
        g_map_ids.push_back(id);
    }
}

void enable_dumping_for_sweep_locked() {
    GpuHdTextureDiag diag{};
    gpu_hd_textures_get_diag(&diag);
    g_saved_hd_rep = diag.replacements ? 1 : 0;
    g_saved_hd_dump = diag.dump ? 1 : 0;
    g_saved_hd_valid = true;

    std::error_code ec;
    const std::filesystem::path hd_root = std::filesystem::current_path(ec) / "mods" / "hd_textures";
    char err[256] = {};
    /* Force dumping ON during sweep so every visited map dumps its unseen textures. */
    (void)gpu_hd_textures_configure(hd_root.string().c_str(), g_saved_hd_rep, 1, err, sizeof(err));
}

void restore_dumping_after_sweep_locked() {
    if (!g_saved_hd_valid) return;
    g_saved_hd_valid = false;
    std::error_code ec;
    const std::filesystem::path hd_root = std::filesystem::current_path(ec) / "mods" / "hd_textures";
    char err[256] = {};
    if (g_saved_hd_rep || g_saved_hd_dump) {
        (void)gpu_hd_textures_configure(hd_root.string().c_str(), g_saved_hd_rep, g_saved_hd_dump, err, sizeof(err));
    } else {
        (void)gpu_hd_textures_configure("", 0, 0, err, sizeof(err));
    }
}

void issue_map_warp_ram(uint16_t map_id) {
    /* Write pending map transition packet at 0x801B8CEC..0x801B8CF6,
     * then trigger state 1 (func_80106718) in the main scene state machine at 0x801B4324. */
    write_u16(kAddrNextMapId,  map_id);
    write_u16(kAddrNextX,      1u);
    write_u16(kAddrNextY,      1u);
    write_u16(kAddrNextLayer,  1u);
    write_u16(kAddrNextFacing, 0u);
    write_u16(kAddrNextFlag,   1u);
    write_u16(kAddrSceneState, 1u);
}

}  // namespace

extern "C" {

void tod_sweeper_get_status(TodSweeperStatus* out) {
    if (!out) return;
    std::memset(out, 0, sizeof(*out));
    std::lock_guard<std::mutex> lk(g_sw_mu);
    load_progress_locked();
    if (g_map_ids.empty() && ram_ready()) {
        refresh_map_table_locked(g_include_world);
    }
    out->active = g_active ? 1 : 0;
    out->completed = g_completed ? 1 : 0;
    out->total_maps = static_cast<int>(g_map_ids.size());
    out->start_idx = g_start_idx;
    out->end_idx = g_end_idx;
    out->current_idx = g_cur_idx;
    out->maps_done = g_maps_done;
    out->frames_per_map = g_frames_per_map;
    out->include_world = g_include_world ? 1 : 0;
    out->target_map_id = g_target_map_id;
    out->resume_idx = g_resume_idx;
    out->native_debug_mode = g_native_debug ? 1 : 0;
    out->walk_through_walls = g_walk_walls ? 1 : 0;
    if (ram_ready()) {
        out->current_map_id = read_u16(kAddrCurMapId);
        out->scene_state = read_u16(kAddrSceneState);
    }
    std::snprintf(out->status_text, sizeof(out->status_text), "%s", g_status_text);
}

int tod_sweeper_start_maps(int start_idx, int end_idx, int frames_per_map, int include_world) {
    std::lock_guard<std::mutex> lk(g_sw_mu);
    if (!ram_ready()) {
        set_status_locked("PS1 RAM is not ready yet.");
        return 0;
    }
    if (tod_qol_is_title_screen()) {
        set_status_locked("Load a save or start a New Game first, then start the sweeper!");
        return 0;
    }

    g_include_world = (include_world != 0);
    refresh_map_table_locked(g_include_world);
    if (g_map_ids.empty()) {
        set_status_locked("Map table at 0x801848C0 not loaded yet. Enter gameplay first.");
        return 0;
    }

    const int max_idx = static_cast<int>(g_map_ids.size()) - 1;
    g_start_idx = std::clamp(start_idx, 0, max_idx);
    g_end_idx = std::clamp(end_idx, g_start_idx, max_idx);
    g_cur_idx = g_start_idx;
    g_maps_done = 0;
    g_frames_per_map = std::clamp(frames_per_map, 15, 180);
    g_dwell_frames = 0;
    g_warp_issued_for_cur = false;
    g_target_map_id = g_map_ids[static_cast<size_t>(g_cur_idx)];
    g_completed = false;
    g_active = true;

    enable_dumping_for_sweep_locked();
    char buf[160];
    std::snprintf(buf, sizeof(buf), "Sweeping maps %d..%d (%d maps, %d frames/map)...",
                  g_start_idx, g_end_idx, (g_end_idx - g_start_idx + 1), g_frames_per_map);
    set_status_locked(buf);
    return 1;
}

void tod_sweeper_stop(void) {
    std::lock_guard<std::mutex> lk(g_sw_mu);
    if (!g_active) return;
    g_active = false;
    restore_dumping_after_sweep_locked();
    char buf[160];
    std::snprintf(buf, sizeof(buf), "Stopped at index %d (%d maps swept). Ready to resume.",
                  g_cur_idx, g_maps_done);
    set_status_locked(buf);
}

int tod_sweeper_warp_to_map_id(uint16_t map_id) {
    std::lock_guard<std::mutex> lk(g_sw_mu);
    if (!ram_ready()) {
        set_status_locked("PS1 RAM not ready.");
        return 0;
    }
    if (tod_qol_is_title_screen()) {
        set_status_locked("Load a save or start a New Game before warping.");
        return 0;
    }
    g_pending_single_warp = true;
    g_single_warp_id = map_id;
    char buf[160];
    std::snprintf(buf, sizeof(buf), "Warping to Map ID %u...", static_cast<unsigned>(map_id));
    set_status_locked(buf);
    return 1;
}

void tod_sweeper_set_native_debug(int enabled) {
    std::lock_guard<std::mutex> lk(g_sw_mu);
    g_native_debug = (enabled != 0);
    if (ram_ready()) {
        uint16_t flags = read_u16(kAddrDebugFlags);
        if (g_native_debug) {
            flags |= 0x0007u;
        } else {
            flags &= static_cast<uint16_t>(~0x0007u);
        }
        write_u16(kAddrDebugFlags, flags);
    }
}

void tod_sweeper_set_walk_through_walls(int enabled) {
    std::lock_guard<std::mutex> lk(g_sw_mu);
    g_walk_walls = (enabled != 0);
    if (ram_ready()) {
        write_u16(kAddrWalkWalls, g_walk_walls ? 1u : 0u);
    }
}

void tod_sweeper_tick(void) {
    if (!ram_ready()) return;

    std::lock_guard<std::mutex> lk(g_sw_mu);

    /* 1. Maintain Native Debug Mode & Walk Through Walls if enabled */
    if (g_native_debug) {
        const uint16_t flags = read_u16(kAddrDebugFlags);
        if ((flags & 0x0007u) != 0x0007u) {
            write_u16(kAddrDebugFlags, static_cast<uint16_t>(flags | 0x0007u));
        }
    }
    if (g_walk_walls) {
        if (read_u16(kAddrWalkWalls) != 1u) {
            write_u16(kAddrWalkWalls, 1u);
        }
    }

    /* 2. Execute single-map manual warp if requested */
    if (g_pending_single_warp) {
        g_pending_single_warp = false;
        issue_map_warp_ram(g_single_warp_id);
        return;
    }

    /* 3. Automated Map Texture Sweeper state machine */
    if (!g_active) return;

    if (g_cur_idx > g_end_idx || g_cur_idx < 0 || g_cur_idx >= static_cast<int>(g_map_ids.size())) {
        g_active = false;
        g_completed = true;
        restore_dumping_after_sweep_locked();
        char buf[160];
        std::snprintf(buf, sizeof(buf), "Sweep complete! Visited %d maps. Run HD Upscaler -> Upscale New.",
                      g_maps_done);
        set_status_locked(buf);
        return;
    }

    if (!g_warp_issued_for_cur) {
        g_target_map_id = g_map_ids[static_cast<size_t>(g_cur_idx)];
        /* Persist next index (+1) BEFORE warping so if any single room ever crashes/hangs,
         * resuming automatically skips past it! */
        save_progress_locked(g_cur_idx + 1);
        issue_map_warp_ram(g_target_map_id);
        g_warp_issued_for_cur = true;
        g_dwell_frames = 0;
        char buf[160];
        std::snprintf(buf, sizeof(buf), "Sweeping %d / %d  (Map ID %u)",
                      g_cur_idx, g_end_idx, static_cast<unsigned>(g_target_map_id));
        set_status_locked(buf);
        return;
    }

    /* Dwell for g_frames_per_map frames while the engine loads the room & uploads VRAM textures */
    ++g_dwell_frames;
    if (g_dwell_frames >= g_frames_per_map) {
        ++g_maps_done;
        ++g_cur_idx;
        g_warp_issued_for_cur = false;
        g_dwell_frames = 0;
        if (g_cur_idx > g_end_idx) {
            g_active = false;
            g_completed = true;
            restore_dumping_after_sweep_locked();
            char buf[160];
            std::snprintf(buf, sizeof(buf), "Sweep complete! Visited %d maps. Run HD Upscaler -> Upscale New.",
                          g_maps_done);
            set_status_locked(buf);
        }
    }
}

}  // extern "C"
