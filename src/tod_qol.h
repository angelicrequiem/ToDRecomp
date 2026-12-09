#ifndef TOD_QOL_H
#define TOD_QOL_H

#ifdef __cplusplus
extern "C" {
#endif

typedef enum TodEncounterMode {
    TOD_ENC_NORMAL = 0,
    TOD_ENC_HALF = 1,
    TOD_ENC_OFF = 2
} TodEncounterMode;

typedef struct TodQolConfig {
    int encounter_mode;       /* TodEncounterMode: 0=Normal, 1=Half, 2=Off */
    int exp_mult;             /* 1..4 */
    int gald_mult;            /* 1..4 */
    int lens_mult;            /* 1..4 */
    int auto_dash;            /* 0/1: hold Square while moving */
    int fast_forward_speed_x10; /* 15..50 -> 1.5x..5.0x (default 30 = 3.0x) */
    int rewind_enabled;       /* 0/1: enable psx_rewind ring buffer */
    int auto_heal_lead;       /* 0/1: keep Stahn HP/TP topped up out of battle */
} TodQolConfig;

void tod_qol_apply_config(const TodQolConfig* cfg);
void tod_qol_tick(void);
void tod_qol_on_state_load(void);
int  tod_qol_heal_lead_now(void);
int  tod_qol_is_title_screen(void);

#ifdef __cplusplus
}
#endif

#endif /* TOD_QOL_H */
