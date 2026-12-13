// HarmonyAtomics — minimale atomare Lade-/Speicheroperationen für den
// lock-freien Audio-Ring (R8-0c).
//
// Warum C: `Synchronization.Atomic` verlangt macOS 15, das Paket zielt auf
// macOS 13 (geplant 12). Die Clang-Builtins `__atomic_*` sind echte atomare
// Operationen mit Speicherordnung (Acquire/Release), nicht nur Barrieren um
// gewöhnliche Lese-/Schreibzugriffe — der Thread Sanitizer erkennt sie als
// Synchronisation.
//
// Vertrag: Jede Zelle wird über diese Funktionen gelesen und geschrieben,
// nie direkt. Keine Allokation, kein Lock — zulässig im Audio-Render-Thread.

#ifndef HARMONY_ATOMICS_H
#define HARMONY_ATOMICS_H

#include <stdint.h>

// Implementierung in HarmonyAtomics.c (nicht `static inline`): so übersetzt
// SwiftPM sie mit denselben Sanitizer-Flags wie den Rest, und der Thread
// Sanitizer sieht die Acquire/Release-Kanten. Kosten: ein Funktionsaufruf.

int64_t he_atomic_load_acquire(const int64_t *cell);
int64_t he_atomic_load_relaxed(const int64_t *cell);
void    he_atomic_store_release(int64_t *cell, int64_t value);
void    he_atomic_store_relaxed(int64_t *cell, int64_t value);
int64_t he_atomic_fetch_add_relaxed(int64_t *cell, int64_t delta);

// Render-Tor (R8-3d): ein Wort, Bit 62 = geschlossen, darunter die Zahl
// laufender Aufrufe. Eintritt zählt nur bei offenem Tor (CAS, seq_cst), so
// sind Zulassung und Zählung ein atomarer Übergang. Nach `close` tritt
// niemand mehr ein; `active` == 0 heißt dann: kein Aufruf läuft, keiner
// kommt mehr in den geschützten Bereich.
int32_t he_gate_enter(int64_t *gate);
void    he_gate_exit(int64_t *gate);
void    he_gate_close(int64_t *gate);
int64_t he_gate_active(const int64_t *gate);
int32_t he_gate_is_closed(const int64_t *gate);

// Seqlock (R8-2b): genau ein nicht wartender Schreiber (Audio-Thread),
// beliebige Leser mit begrenzten Versuchen. `seq` beginnt bei 0 (= noch nie
// veröffentlicht). Lesen liefert die gerade Folgenummer des Schnappschusses
// oder -1, wenn nach `maxAttempts` keiner gelang. `between` (nur Tests)
// läuft nach der ersten Hälfte der Felder — so lässt sich ein Schreiber
// zwischen den Lesezugriffen deterministisch erzwingen.
void    he_seqlock_write(int64_t *seq, int64_t *cells, const int64_t *values, int32_t count);
int64_t he_seqlock_read(const int64_t *seq, const int64_t *cells, int64_t *out,
                        int32_t count, int32_t maxAttempts);
int64_t he_seqlock_read_hooked(const int64_t *seq, const int64_t *cells, int64_t *out,
                               int32_t count, int32_t maxAttempts,
                               void (*between)(void *), void *context);

#endif
