/* tod_qol.cpp -- Live Tales of Destiny (USA, SLUS-00626) Quality-of-Life engine.
 *
 * Implements:
 *   - Random Encounter Rate Control (Normal / Half / Off) via SLUS-00626 RAM
 *   - EXP, Gald, and Lens Multipliers (1x..4x) with safe delta/latch tracking
 *   - Fast-Forward Speed (1.5x..5.0x) wired live to PSX_FAST_FORWARD_SPEED
 *   - Instant Rewind live toggle via psx_rewind.h + savestate_get_integrity()
 *   - Auto-Dash (Square hold on D-pad movement via tod_voice_set_auto_dash)
 *   - Optional Lead HP/TP Auto-Heal / 1-click Refill
 */

#include "tod_qol.h"
#include "tod_voice_engine.h"

#include "psx_memory.h"
#include "psx_rewind.h"
#include "savestate.h"

#include <algorithm>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <mutex>

namespace {

/* Verified Tales of Destiny (USA, SLUS-00626) main RAM offsets (2 MB RAM) */
constexpr uint32_t kAddrStahnCurHp   = 0x1CE0CEu; /* uint16 */
constexpr uint32_t kAddrStahnMaxHp   = 0x1CE0D0u; /* uint16 */
constexpr uint32_t kAddrStahnCurTp   = 0x1CE0D4u; /* uint16 */
constexpr uint32_t kAddrStahnMaxTp   = 0x1CE0D6u; /* uint16 */
constexpr uint32_t kAddrGald         = 0x1CE76Cu; /* uint32 */
constexpr uint32_t kAddrEncStepCnt   = 0x1CE778u; /* uint16 */
constexpr uint32_t kAddrLens         = 0x1CE77Cu; /* uint32 */
constexpr uint32_t kAddrEncBlockFlag = 0x1CE982u; /* uint16 (0x00FF = no random encounters) */
constexpr uint32_t kAddrBattleExp    = 0x1F21D4u; /* uint16 */

std::mutex g_qol_mu;
TodQolConfig g_qol = {
    /* encounter_mode         */ TOD_ENC_NORMAL,
    /* exp_mult               */ 1,
    /* gald_mult              */ 1,
    /* lens_mult              */ 1,
    /* auto_dash              */ 0,
    /* fast_forward_speed_x10 */ 30,
    /* rewind_enabled         */ 0,
    /* auto_heal_lead         */ 0,
};

bool g_tracking_init = false;
uint32_t g_last_gald = 0;
uint32_t g_last_lens = 0;
uint16_t g_last_step_cnt = 0;
uint32_t g_half_step_accum = 0;
bool g_battle_exp_latched = false;
bool g_rewind_was_enabled = false;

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

uint32_t read_u32(uint32_t off) {
    uint32_t v = 0;
    std::memcpy(&v, g_psx_ram + off, sizeof(v));
    return v;
}

void write_u32(uint32_t off, uint32_t v) {
    std::memcpy(g_psx_ram + off, &v, sizeof(v));
}

void apply_fast_forward_env(int speed_x10) {
    const int clamped = std::clamp(speed_x10, 15, 50);
    char buf[16];
    std::snprintf(buf, sizeof(buf), "%.1f", clamped / 10.0);
#if defined(_WIN32)
    _putenv_s("PSX_FAST_FORWARD_SPEED", buf);
#else
    setenv("PSX_FAST_FORWARD_SPEED", buf, 1);
#endif
}

void sync_rewind_state(bool enable) {
    if (enable == g_rewind_was_enabled) return;
    g_rewind_was_enabled = enable;
    if (enable) {
        uint32_t bios_cs = 0, entry_pc = 0;
        savestate_get_integrity(&bios_cs, &entry_pc);
        psx_rewind_set_depth(50);
        psx_rewind_set_interval(15);
        psx_rewind_set_enabled(1);
        if (entry_pc != 0) {
            psx_rewind_configure(bios_cs, entry_pc);
        }
    } else {
        psx_rewind_set_enabled(0);
        psx_rewind_shutdown();
    }
}

}  // namespace

extern "C" {

void tod_qol_apply_config(const TodQolConfig* cfg) {
    if (!cfg) return;
    TodQolConfig next = *cfg;
    next.encounter_mode = std::clamp(next.encounter_mode, 0, 2);
    next.exp_mult = std::clamp(next.exp_mult, 1, 4);
    next.gald_mult = std::clamp(next.gald_mult, 1, 4);
    next.lens_mult = std::clamp(next.lens_mult, 1, 4);
    next.fast_forward_speed_x10 = std::clamp(next.fast_forward_speed_x10, 15, 50);

    {
        std::lock_guard<std::mutex> lk(g_qol_mu);
        g_qol = next;
    }

    tod_voice_set_auto_dash(next.auto_dash);
    apply_fast_forward_env(next.fast_forward_speed_x10);
    sync_rewind_state(next.rewind_enabled != 0);
}

void tod_qol_on_state_load(void) {
    std::lock_guard<std::mutex> lk(g_qol_mu);
    g_tracking_init = false;
    g_half_step_accum = 0;
    g_battle_exp_latched = false;
}

int tod_qol_heal_lead_now(void) {
    if (!ram_ready()) return 0;
    const uint16_t max_hp = read_u16(kAddrStahnMaxHp);
    const uint16_t max_tp = read_u16(kAddrStahnMaxTp);
    if (max_hp < 10 || max_hp > 9999) return 0;
    write_u16(kAddrStahnCurHp, max_hp);
    if (max_tp > 0 && max_tp <= 9999) {
        write_u16(kAddrStahnCurTp, max_tp);
    }
    return 1;
}

int tod_qol_is_title_screen(void) {
    if (!ram_ready()) return 0;
    return read_u16(kAddrStahnMaxHp) == 0 ? 1 : 0;
}

void tod_qol_tick(void) {
    if (!ram_ready()) return;

    std::lock_guard<std::mutex> lk(g_qol_mu);

    const uint32_t cur_gald = read_u32(kAddrGald);
    const uint32_t cur_lens = read_u32(kAddrLens);
    const uint16_t cur_step = read_u16(kAddrEncStepCnt);

    if (!g_tracking_init) {
        g_last_gald = cur_gald;
        g_last_lens = cur_lens;
        g_last_step_cnt = cur_step;
        g_tracking_init = true;
    }

    /* 1. Encounter Rate Control */
    if (g_qol.encounter_mode == TOD_ENC_OFF) {
        write_u16(kAddrEncBlockFlag, 0x00FFu);
        write_u16(kAddrEncStepCnt, 0x0000u);
        g_last_step_cnt = 0;
    } else if (g_qol.encounter_mode == TOD_ENC_HALF) {
        if (cur_step > g_last_step_cnt && (cur_step - g_last_step_cnt) < 64u) {
            const uint16_t diff = static_cast<uint16_t>(cur_step - g_last_step_cnt);
            g_half_step_accum += diff;
            const uint16_t allowed = static_cast<uint16_t>(g_half_step_accum / 2u);
            g_half_step_accum %= 2u;
            const uint16_t target = static_cast<uint16_t>(g_last_step_cnt + allowed);
            write_u16(kAddrEncStepCnt, target);
            g_last_step_cnt = target;
        } else {
            g_last_step_cnt = cur_step;
        }
    } else {
        g_last_step_cnt = cur_step;
    }

    /* 2. Gald Multiplier (safe delta tracking) */
    if (g_qol.gald_mult > 1 && cur_gald > g_last_gald) {
        const uint32_t delta = cur_gald - g_last_gald;
        if (delta <= 250000u && cur_gald <= 9999999u) {
            const uint32_t bonus = delta * static_cast<uint32_t>(g_qol.gald_mult - 1);
            const uint32_t next_gald = std::min<uint32_t>(9999999u, cur_gald + bonus);
            write_u32(kAddrGald, next_gald);
            g_last_gald = next_gald;
        } else {
            g_last_gald = cur_gald;
        }
    } else {
        g_last_gald = cur_gald;
    }

    /* 3. Lens Multiplier (safe delta tracking) */
    if (g_qol.lens_mult > 1 && cur_lens > g_last_lens) {
        const uint32_t delta = cur_lens - g_last_lens;
        if (delta <= 50000u && cur_lens <= 9999999u) {
            const uint32_t bonus = delta * static_cast<uint32_t>(g_qol.lens_mult - 1);
            const uint32_t next_lens = std::min<uint32_t>(9999999u, cur_lens + bonus);
            write_u32(kAddrLens, next_lens);
            g_last_lens = next_lens;
        } else {
            g_last_lens = cur_lens;
        }
    } else {
        g_last_lens = cur_lens;
    }

    /* 4. EXP Multiplier (single-latch on battle EXP reward) */
    const uint16_t b_exp = read_u16(kAddrBattleExp);
    if (b_exp == 0) {
        g_battle_exp_latched = false;
    } else if (g_qol.exp_mult > 1 && !g_battle_exp_latched && b_exp <= 30000u) {
        const uint32_t scaled = std::min<uint32_t>(65535u, static_cast<uint32_t>(b_exp) * static_cast<uint32_t>(g_qol.exp_mult));
        write_u16(kAddrBattleExp, static_cast<uint16_t>(scaled));
        g_battle_exp_latched = true;
    }

    /* 5. Optional Lead HP/TP Auto-Heal */
    if (g_qol.auto_heal_lead) {
        const uint16_t max_hp = read_u16(kAddrStahnMaxHp);
        const uint16_t cur_hp = read_u16(kAddrStahnCurHp);
        if (max_hp >= 10 && max_hp <= 9999 && cur_hp > 0 && cur_hp < max_hp) {
            write_u16(kAddrStahnCurHp, max_hp);
        }
        const uint16_t max_tp = read_u16(kAddrStahnMaxTp);
        const uint16_t cur_tp = read_u16(kAddrStahnCurTp);
        if (max_tp > 0 && max_tp <= 9999 && cur_tp < max_tp) {
            write_u16(kAddrStahnCurTp, max_tp);
        }
    }
}

}  // extern "C"
