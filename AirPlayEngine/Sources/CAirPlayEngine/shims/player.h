// SPDX-License-Identifier: GPL-2.0-or-later
//
// player — REPLACE-with-Swift-callback / STUB. Replaces OwnTone's src/player.h.
//
// Implements: docs/seam-map.md §3.6. Two symbol groups actually referenced by
// the vendored cluster (grep at T-BUILD-1):
//   1. Discovery -> registry: player_device_add(void*) (airplay.c:4129),
//      player_device_remove(void*) (airplay.c:4026). NOTE the argument is
//      `void *device` in OwnTone's player.h (NOT struct output_device* — the
//      T-PKG-1 scaffold got this wrong). Per seam-map §2.2 these merge into
//      the shims/outputs.c registry and (later) emit a Swift event.
//   2. airplay_events.c remote-control: player_get_status(&status) reads
//      status.status vs PLAY_PLAYING (playing = the host wrote audible audio
//      in the last 1.5 s); then player_playback_pause/start/next/prev, which
//      fire Mac media keys through the engine bridge.
//
// Only the surface the cluster uses is declared (not OwnTone's full player.h).
// enum play_status keeps OwnTone's integer values (PLAY_PLAYING = 4) so the
// `status.status == PLAY_PLAYING` compare in airplay_events.c behaves the same.
//
// player.c: the outputs registry lives in outputs.c; these entry points forward or no-op by design.

#ifndef CAIRPLAYENGINE_SHIM_PLAYER_H
#define CAIRPLAYENGINE_SHIM_PLAYER_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

enum play_status {
  PLAY_STOPPED = 2,
  PLAY_PAUSED  = 3,
  PLAY_PLAYING = 4,
};

/* Only the one field airplay_events.c reads (seam-map §3.6). */
struct player_status {
  enum play_status status;
};

int
player_get_status(struct player_status *status);

/* TEST SEAM, not a shipping API: the status player_get_status would report if
 * CLOCK_MONOTONIC read `now_ns`. */
int
player_status_at_for_test(uint64_t now_ns);

/* Discovery -> registry direction. OwnTone: `int player_device_add(void *)`. */
int
player_device_add(void *device);

int
player_device_remove(void *device);

/* Remote-control -> transport. No-ops for the audio-only sender. */
int
player_playback_start(void);

int
player_playback_pause(void);

int
player_playback_next(void);

int
player_playback_prev(void);

#ifdef __cplusplus
}
#endif

#endif /* CAIRPLAYENGINE_SHIM_PLAYER_H */
