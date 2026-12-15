#ifndef TOD_F1_SETTINGS_H
#define TOD_F1_SETTINGS_H

#ifdef __cplusplus
extern "C" {
#endif

typedef enum TodAspectPreset {
    TOD_ASPECT_4_3 = 0,
    TOD_ASPECT_16_9 = 1,
    TOD_ASPECT_16_10 = 2,
    TOD_ASPECT_21_9 = 3,
    TOD_ASPECT_ADAPTIVE = 4
} TodAspectPreset;

typedef enum TodVoiceLanguage {
    TOD_VOICE_LANG_JAPANESE = 0,
    TOD_VOICE_LANG_ENGLISH = 1
} TodVoiceLanguage;

typedef struct TodModSettings {
    /* Widescreen mod/patch settings */
    int widescreen_enabled;       /* 0 = 4:3 original, 1 = apply aspect_preset */
    int aspect_preset;            /* TodAspectPreset */
    int native_wide;              /* 0 = GTE squash, 1 = native-wide */
    int proportional_hud;         /* 1 = prevent HUD/UI stretching */

    /* Voice acting & audio settings */
    int voice_acting_enabled;     /* 0 = off, 1 = on */
    int voice_language;           /* TodVoiceLanguage */
    int voice_volume_pct;         /* 0..100 */
    int voice_delay_ms;           /* 0..1500 ms start delay before speaking */
    int auto_advance_text;        /* 0 = off, 1 = auto-tap Confirm after voice finishes */
    int auto_advance_delay_ms;    /* 0..1500 ms pause after voice ends before advancing */
    int bgm_duck_enabled;         /* 1 = lower game audio while voice plays */
    int bgm_duck_pct;             /* 0..85% reduction while voice plays */

    /* Gameplay QoL settings */
    int encounter_mode;           /* 0=Normal, 1=Half, 2=Off */
    int exp_mult;                 /* 1..4 */
    int gald_mult;                /* 1..4 */
    int lens_mult;                /* 1..4 */
    int auto_dash;                /* 0/1: hold Square while moving */
    int fast_forward_speed_x10;   /* 15..50 -> 1.5x..5.0x */
    int rewind_enabled;           /* 0/1: enable psx_rewind ring */
    int auto_heal_lead;           /* 0/1: keep Stahn HP/TP topped up */

    /* Display & menu behavior */
    int show_fps_hud;             /* 0/1: show sleek FPS/ms/Res HUD pill in-game */
    int pause_in_menu;            /* 1 = pause guest CPU/audio while F1 window is open */

    /* HD Remaster textures & sprites */
    int hd_textures_enabled;      /* 1 = use HD replacements, 0 = original PS1 textures */
    int hd_texture_dump;          /* 1 = dump unseen textures/sprites while playing */

    /* Remastered Symphonic Rock OST */
    int ost_remastered_enabled;   /* 1 = Remastered OST, 0 = Original 1997 PS1 OST */
    int ost_volume_pct;           /* 0..100 */
} TodModSettings;

/* Thread-safe snapshot of the current Tales of Destiny F1 settings. */
void tod_settings_get(TodModSettings* out);

#ifdef __cplusplus
}
#endif

#endif /* TOD_F1_SETTINGS_H */
