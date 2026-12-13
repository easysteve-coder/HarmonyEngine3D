#include "HarmonyFadeDSP.h"
#include <stdatomic.h>
#include <stdlib.h>
#include <math.h>

// Token: gerade Seriennummer | Bit 0 = stumm. Genau ein Schreiber je Feld:
// `command`/`serial` Steuerseite, `reached` und der Rest Renderpfad.
struct HarmonyFadeState {
    _Atomic(uint32_t) command;
    _Atomic(uint32_t) reached;
    uint32_t serial;
    uint32_t observed;
    uint32_t duration, remaining;
    float current, target, step;
};

HarmonyFadeState *he_fade_create(void) {
    HarmonyFadeState *s = calloc(1, sizeof(*s));
    if (s) {
        atomic_init(&s->command, 0);
        atomic_init(&s->reached, 0);
        he_fade_reset(s, 48000, 0);
    }
    return s;
}

void he_fade_destroy(HarmonyFadeState *s) { free(s); }

int he_fade_lock_free(HarmonyFadeState *s) {
    return atomic_is_lock_free(&s->command) && atomic_is_lock_free(&s->reached);
}

uint32_t he_fade_request(HarmonyFadeState *s, int silent) {
    uint32_t old = atomic_load_explicit(&s->command, memory_order_acquire);
    if ((old & 1u) == (uint32_t)!!silent) return old;   // schon angefordert
    s->serial = (s->serial + 2u) & ~1u;
    uint32_t next = s->serial | (uint32_t)!!silent;
    atomic_store_explicit(&s->command, next, memory_order_release);
    return next;
}

uint32_t he_fade_request_fresh(HarmonyFadeState *s, int silent) {
    s->serial = (s->serial + 2u) & ~1u;
    uint32_t next = s->serial | (uint32_t)!!silent;
    atomic_store_explicit(&s->command, next, memory_order_release);
    return next;
}

void he_fade_reset(HarmonyFadeState *s, double rate, int silent) {
    uint32_t token = he_fade_request(s, silent);
    s->duration = (uint32_t)fmax(1, round(rate * 0.010));   // 10 ms
    s->remaining = 0;
    s->observed = token;
    s->current = s->target = silent ? 0.0f : 1.0f;
    s->step = 0;
    atomic_store_explicit(&s->reached, token, memory_order_release);
}

uint32_t he_fade_command(HarmonyFadeState *s) {
    return atomic_load_explicit(&s->command, memory_order_acquire);
}

int he_fade_reached(HarmonyFadeState *s, uint32_t token) {
    return atomic_load_explicit(&s->reached, memory_order_acquire) == token;
}

void he_fade_render(HarmonyFadeState *s, AudioBufferList *buffers, uint32_t frames) {
    uint32_t command = atomic_load_explicit(&s->command, memory_order_acquire);
    if (s->observed != command) {
        s->observed = command;
        s->target = (command & 1u) ? 0.0f : 1.0f;
        s->remaining = s->duration;
        s->step = (s->target - s->current) / (float)s->duration;
    }
    int arrived = 0;
    for (uint32_t frame = 0; frame < frames; ++frame) {
        if (s->remaining) {
            s->current += s->step;
            if (--s->remaining == 0) {
                s->current = s->target;
                arrived = 1;
            }
        }
        for (uint32_t b = 0; b < buffers->mNumberBuffers; ++b) {
            AudioBuffer *buf = &buffers->mBuffers[b];
            float *samples = buf->mData;
            if (!samples) continue;
            for (uint32_t ch = 0; ch < buf->mNumberChannels; ++ch)
                samples[frame * buf->mNumberChannels + ch] *= s->current;
        }
    }
    // Quittung erst nach dem letzten geschriebenen Sample dieses Puffers
    // (Codex 69b9137): wer sie sieht, findet den Puffer vollständig gerampt.
    if (arrived) atomic_store_explicit(&s->reached, command, memory_order_release);
}
