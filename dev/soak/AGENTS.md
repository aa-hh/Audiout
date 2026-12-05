# dev/soak

## Purpose

A microphone check that every speaker in a group played a known noise signal without dropouts or lost sync, so nobody has to listen. `README.md` has setup and the run steps.

## Rules

- `soak.sh check` must end `CHECK: PASS` before a change to anything in `tools/` merges; it tests the working copy.
- A threshold or detector change that moves a score updates `check-fixtures.conf` and the selftest's expectations in the same change, or the next check fails for the wrong reason.
- Only micrec2 records; ffmpeg and PortAudio recorders lost audio.
- Never more than 3 analysis jobs on the second Mac, and analyse on the recording Mac only when no speaker test is playing, or the player stumbles.
- Recordings, results and the signal stay in `$SOAK_DATA`; `speakers.conf` is never committed; no speaker name is written into `runner/` or `soak.sh`, because the repo is public.
- Hold the live-test slot before building or launching the dev id, and free it when done.
- Read [AGENTS-HISTORY.md](AGENTS-HISTORY.md) before running a test.

## Map

- `soak.sh` → the one entry point for every subcommand.
- `tools/` → signal maker, analyzer, calibrator, fault injector, selftest.
- `runner/` → recorder, run scripts, spot checks, stand-in speaker scripts.
- `check-fixtures.conf` → expected scores for `soak.sh check`.
- `speakers.example.conf` → template for your own `speakers.conf`.
- `README.md` → setup, run steps, reading a verdict.
