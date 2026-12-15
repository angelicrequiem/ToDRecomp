#ifndef TOD_OST_ENGINE_H
#define TOD_OST_ENGINE_H

#ifdef __cplusplus
extern "C" {
#endif

typedef struct TodOstStatus {
    int  enabled;             /* 1 = Remastered OST active, 0 = Original 1997 PS1 OST */
    int  volume_pct;          /* 0..100 */
    int  loaded_tracks;       /* how many rendered WAV tracks exist in mods/ost_remastered/ */
    int  indexed_tracks;      /* total entries in ost_index.tsv */
    int  playing;             /* 1 if a remastered track is currently streaming */
    int  current_track_id;    /* 0..93 or -1 */
    char status_text[128];
} TodOstStatus;

/* Initialize/reload ost_index.tsv from mods/ost_remastered/. */
void tod_ost_init(void);

/* Shutdown SDL3 audio stream and restore PS1 BGM volume if muted. */
void tod_ost_shutdown(void);

/* Configure live toggle (0 = Original 1997 PS1, 1 = Remastered Symphonic Rock) and volume (0..100). */
void tod_ost_configure(int enabled, int volume_pct, int duck_pct);

/* Per-frame tick: detects active PS1 BGM pQES track in RAM, mutes ONLY PS1 BGM (keeping SFX),
 * and streams sample-accurate looping remastered WAV via SDL3. */
void tod_ost_tick(void);

/* Thread-safe status query for the F1 UI. */
void tod_ost_get_status(TodOstStatus* out);

#ifdef __cplusplus
}
#endif

#endif /* TOD_OST_ENGINE_H */
