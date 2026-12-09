#ifndef TOD_VOICE_ENGINE_H
#define TOD_VOICE_ENGINE_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

void tod_voice_init(void);
void tod_voice_shutdown(void);
int  tod_voice_reload(void);

void tod_voice_set_enabled(int enabled);
void tod_voice_set_volume(int volume_pct);
void tod_voice_set_delay_ms(int delay_ms);
void tod_voice_set_auto_advance(int enabled, int post_delay_ms);
void tod_voice_set_bgm_duck(int enabled, int duck_pct);
void tod_voice_on_master_volume_changed(int new_master_vol);
void tod_voice_set_auto_dash(int enabled);
void tod_voice_set_window(void* sdl_window);
void tod_voice_stop(void);

typedef struct TodVoiceHistoryItem {
    char speaker[48];
    char text[192];
    char hash_key[24];
} TodVoiceHistoryItem;

/* Dialogue history log (newest first, up to 40 entries) + 1-click replay. */
int  tod_voice_history_count(void);
int  tod_voice_history_get(int idx_from_newest, TodVoiceHistoryItem* out);
int  tod_voice_replay_hash(const char* hash_key);

/* Poll recent psx_dispatch arguments in guest RAM to auto-trigger dialogue voice clips. */
void tod_voice_poll_live(void);

/* Play a clip matching normalized text (and optional speaker) via FNV-1a 64-bit lookup. */
int  tod_voice_play_text(const char* speaker, const char* text);

/* Cycle through loaded clips and play a preview (for the F1 Test Voice button). */
int  tod_voice_test_next(void);

/* Query current loaded clip count and the most recently played/tested clip label. */
void tod_voice_get_status(int* loaded_clips_out, int* is_playing_out,
                          char* last_label_out, size_t label_cap);

#ifdef __cplusplus
}
#endif

#endif /* TOD_VOICE_ENGINE_H */
