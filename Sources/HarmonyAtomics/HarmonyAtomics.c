#include "HarmonyAtomics.h"

int64_t he_atomic_load_acquire(const int64_t *cell) {
    return __atomic_load_n(cell, __ATOMIC_ACQUIRE);
}

int64_t he_atomic_load_relaxed(const int64_t *cell) {
    return __atomic_load_n(cell, __ATOMIC_RELAXED);
}

void he_atomic_store_release(int64_t *cell, int64_t value) {
    __atomic_store_n(cell, value, __ATOMIC_RELEASE);
}

void he_atomic_store_relaxed(int64_t *cell, int64_t value) {
    __atomic_store_n(cell, value, __ATOMIC_RELAXED);
}

int64_t he_atomic_fetch_add_relaxed(int64_t *cell, int64_t delta) {
    return __atomic_fetch_add(cell, delta, __ATOMIC_RELAXED);
}

// ── Seqlock (R8-2b) ───────────────────────────────────────────────────────
//
// Alle Zugriffe seq_cst: Unter der totalen seq_cst-Ordnung sieht ein Leser,
// der vor und nach den Feldern dieselbe gerade Folgenummer liest, keine
// Feldschreibung einer anderen Veröffentlichung (jede liegt zwischen einer
// ungeraden und der nächsten geraden Nummer). Bewusst die einfache,
// nachvollziehbare Variante statt Acquire/Release mit Zäunen.

void he_seqlock_write(int64_t *seq, int64_t *cells, const int64_t *values, int32_t count) {
    int64_t s = __atomic_load_n(seq, __ATOMIC_SEQ_CST);     // einziger Schreiber
    __atomic_store_n(seq, s + 1, __ATOMIC_SEQ_CST);
    for (int32_t i = 0; i < count; i++) {
        __atomic_store_n(&cells[i], values[i], __ATOMIC_SEQ_CST);
    }
    __atomic_store_n(seq, s + 2, __ATOMIC_SEQ_CST);
}

int64_t he_seqlock_read_hooked(const int64_t *seq, const int64_t *cells, int64_t *out,
                               int32_t count, int32_t maxAttempts,
                               void (*between)(void *), void *context) {
    for (int32_t a = 0; a < maxAttempts; a++) {
        int64_t s1 = __atomic_load_n(seq, __ATOMIC_SEQ_CST);
        if (s1 & 1) continue;                                // Schreiber mittendrin
        for (int32_t i = 0; i < count; i++) {
            out[i] = __atomic_load_n(&cells[i], __ATOMIC_SEQ_CST);
            if (between && i == count / 2 - 1) between(context);   // nach der ersten Hälfte
        }
        int64_t s2 = __atomic_load_n(seq, __ATOMIC_SEQ_CST);
        if (s1 == s2) return s1;
    }
    return -1;
}

int64_t he_seqlock_read(const int64_t *seq, const int64_t *cells, int64_t *out,
                        int32_t count, int32_t maxAttempts) {
    return he_seqlock_read_hooked(seq, cells, out, count, maxAttempts, 0, 0);
}

// ── Render-Tor (R8-3d) ────────────────────────────────────────────────────

#define HE_GATE_CLOSED ((int64_t)1 << 62)

int32_t he_gate_enter(int64_t *gate) {
    int64_t v = __atomic_load_n(gate, __ATOMIC_SEQ_CST);
    while (!(v & HE_GATE_CLOSED)) {
        if (__atomic_compare_exchange_n(gate, &v, v + 1, 0, __ATOMIC_SEQ_CST, __ATOMIC_SEQ_CST)) return 1;
    }
    return 0;
}

void he_gate_exit(int64_t *gate) {
    __atomic_fetch_sub(gate, 1, __ATOMIC_SEQ_CST);
}

void he_gate_close(int64_t *gate) {
    __atomic_fetch_or(gate, HE_GATE_CLOSED, __ATOMIC_SEQ_CST);
}

int64_t he_gate_active(const int64_t *gate) {
    return __atomic_load_n(gate, __ATOMIC_SEQ_CST) & (HE_GATE_CLOSED - 1);
}

int32_t he_gate_is_closed(const int64_t *gate) {
    return (__atomic_load_n(gate, __ATOMIC_SEQ_CST) & HE_GATE_CLOSED) != 0;
}
