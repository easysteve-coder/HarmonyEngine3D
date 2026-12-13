#ifndef HARMONY_FADE_DSP_H
#define HARMONY_FADE_DSP_H
#include <stdint.h>
#include <AudioToolbox/AudioToolbox.h>

// Umbau-Rampe eines Kanalzugs (R8-3a, Vorlage PlanariumFadeDSP).
// Steuerseite fordert „stumm“/„offen“ an und erhält ein Token; der
// Renderpfad rampt linear und quittiert das Token erst, wenn das Ziel
// erreicht ist. Kein Lock, keine Allokation im Renderpfad.
typedef struct HarmonyFadeState HarmonyFadeState;
HarmonyFadeState *he_fade_create(void);
void he_fade_destroy(HarmonyFadeState *state);
// Nur Steuerseite. `reset` nur ohne laufendes Rendern (vor dem Start).
void he_fade_reset(HarmonyFadeState *state, double sample_rate, int silent);
uint32_t he_fade_request(HarmonyFadeState *state, int silent);
// Wie `request`, aber immer eine neue Marke (auch bei gleichem Ziel): eine
// Quittung aus der Zeit davor (z. B. vor einem Engine-Neustart) zählt nicht.
uint32_t he_fade_request_fresh(HarmonyFadeState *state, int silent);
int he_fade_reached(HarmonyFadeState *state, uint32_t token);
// Zuletzt angeforderter Zielzustand (Token), ohne neue Anforderung.
uint32_t he_fade_command(HarmonyFadeState *state);
int he_fade_lock_free(HarmonyFadeState *state);
// Nur Renderpfad: keine Allokation, kein Lock, kein Objekt, kein Log.
void he_fade_render(HarmonyFadeState *state, AudioBufferList *buffers, uint32_t frames);
#endif
