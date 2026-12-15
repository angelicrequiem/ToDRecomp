#ifndef TOD_SWEEPER_H
#define TOD_SWEEPER_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct TodSweeperStatus {
    int      active;            /* 1 while map sweep is running */
    int      completed;         /* 1 if last sweep finished naturally */
    int      total_maps;        /* total valid maps loaded from 0x801848C0 */
    int      start_idx;         /* inclusive table index */
    int      end_idx;           /* inclusive table index */
    int      current_idx;       /* current table index being swept */
    int      maps_done;         /* how many maps visited in this run */
    int      frames_per_map;    /* frames to dwell per map (15..180) */
    int      include_world;     /* 0 = field maps (<4096) only, 1 = include world maps */
    uint16_t current_map_id;    /* live 0x801B8CE0 map ID */
    uint16_t target_map_id;     /* target map ID being warped to */
    uint16_t scene_state;       /* live 0x801B4324 scene state */
    int      resume_idx;        /* saved progress index from sweeper_progress.txt (-1 if none) */
    int      native_debug_mode; /* 0/1: keeps 0x80171DA0 |= 0x0007 */
    int      walk_through_walls;/* 0/1: keeps 0x801B68BA = 1 */
    char     status_text[160];  /* human-readable status message */
} TodSweeperStatus;

/* Per-frame tick (call from main loop when unpaused). */
void tod_sweeper_tick(void);

/* Query live sweeper status + current RAM map ID (thread-safe). */
void tod_sweeper_get_status(TodSweeperStatus* out);

/* Start sweeping maps from start_idx..end_idx (inclusive).
 * Returns 1 if started, 0 if refused (e.g. on title screen or RAM not ready). */
int tod_sweeper_start_maps(int start_idx, int end_idx, int frames_per_map, int include_world);

/* Stop an active sweep cleanly. */
void tod_sweeper_stop(void);

/* Immediately warp to a specific Map ID (e.g. 2 = Draconis, 1536..3430 = towns/dungeons).
 * Returns 1 if queued, 0 if RAM not ready or on title screen. */
int tod_sweeper_warp_to_map_id(uint16_t map_id);

/* Toggle native Namco developer debug mode (0x80171DA0 |= 0x0007).
 * Unlocks Title Screen Debug Room + in-game R1 (Battle), R2 (Map), X+R2 (Event), X+Select (Movie). */
void tod_sweeper_set_native_debug(int enabled);

/* Toggle Walk Through Walls while holding Square (0x801B68BA = 1). */
void tod_sweeper_set_walk_through_walls(int enabled);

#ifdef __cplusplus
}
#endif

#endif /* TOD_SWEEPER_H */
