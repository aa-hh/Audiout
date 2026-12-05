# Speaker soak test

All commands run from `dev/soak/` unless a line says otherwise. `./soak.sh --help` lists the subcommands; `--help` after any subcommand prints its usage and changes nothing.

## 1. What it proves

It proves from a MacBook microphone recording that every speaker in a group played a known noise signal without dropouts, clicks, stutters, skips or loss of sync. Each speaker is checked through its own sound at the microphone (its "template"), never through total loudness, so a fault on a quiet far speaker still shows.

The analysis is offline: it plays no sound and opens no microphone.

What it does not catch (its blind spots):

- Speakers arriving within about 1 ms of each other cannot be told apart.
- Clicks and short bursts are found but often not attributed to a speaker.
- A short fault on a quiet speaker during a loud foreign sound is not seen.
- Bluetooth codec noise raises the floor for every other speaker.
- Re-learned templates follow slow changes in a speaker's own sound: a speaker that slowly goes dull or quiet over minutes is followed, not reported. An abrupt change still is.
- Speakers whose sound overlaps in time cannot be fully told apart by re-learning: a neighbour's room echo can still be shared between templates.
- Recordings need about 1.4 GB of temporary disk per recorded hour.

## 2. What you need

- macOS, with `uv`, `ffmpeg` and Xcode's `swiftc` installed.
- An Audiout dev build that writes the engine log (see section 5).
- A quiet room, and nobody typing or walking about during a recording.
- Optional: a second Mac for the analysis, reachable over ssh without a password.

## 3. Settings

Every setting has a default in `runner/env.sh`. Override one (all but `SOAK_ROOT`) by exporting it before you run `soak.sh`.

| Variable | Default | Meaning |
|---|---|---|
| `SOAK_ROOT` | the `dev/soak` folder, found from the script's own path | Where the code lives. |
| `SOAK_DATA` | `/Volumes/Space/audiout-soak` | Holds `runs/ results/ sources/ tmp/ bin/`. Recordings never enter the repo. |
| `SOAK_SOURCE` | `$SOAK_DATA/sources/soak-3700-seed1.wav` | The test signal. |
| `SOAK_MULE` | `git config audiout.remoteHost` | `user@host` of the Mac that runs analyses. When it is empty, `analyze` and `check` stop with exit 3; `setup` skips the second Mac. |
| `SOAK_MULE_DIR` | `audiout-soak` | Its working folder, relative to that Mac's home. |
| `SOAK_CONF` | `$SOAK_ROOT/speakers.conf` | Your speaker list. |

`speakers.conf` is shell syntax and never committed. Copy `speakers.example.conf` and edit it. Speakers are one variable: entries separated by `;`, fields separated by `|`, in this order:

```
analysis name|name shown in the app's mixer|airplay or bluetooth|distance_m|arrival_ms|level_dbfs|fit_db
```

The last four may be empty; `soak.sh placement measure` fills the last three. Analysis names are lowercase letters and digits only.

Stand-in speaker entries (section 9) use `SOAK_STANDIN_<target>_IP`, `SOAK_STANDIN_<target>_AP1TXT` and `SOAK_STANDIN_<target>_AP2TXT` (space-separated TXT pairs, without `deviceid`), plus `SOAK_STANDIN_DEFAULT`, the target used when none is given.

## 4. One-time setup

```bash
./soak.sh setup        # makes the $SOAK_DATA folders, builds micrec2 into bin/, makes the signal, copies tools and signal to the second Mac
./soak.sh speakers     # lists the AirPlay speakers in the engine log and prompts at a terminal
./soak.sh speakers set ENTRY...     # the same without a prompt, for agents
./soak.sh placement record          # SECONDS defaults to 90 + 45 x speakers + 60
./soak.sh placement measure RUN
```

A roll call is a stretch where one speaker plays alone because the others are muted. `placement record` prints the sequence to follow: all speakers playing for 60 s, then each speaker alone for at least 30 s by muting the others, then all together for the last 60 s. `placement measure RUN` analyses that recording on this Mac and prints a table of arrival time in ms after the earliest speaker, level in dBFS, fit in dB and `distance_m`. If you pass roll call spans yourself, use `--rollcall NAME:T0:T1` (repeat it) and `--from S --to S`. With only one AirPlay speaker, the engine log shows no AirPlay roll call, so pass them by hand.

Exit code 0 means no warnings, 1 means at least one warning, 2 means an error.

Warnings and what to do:

- `WARNING: A and B arrive X ms apart; the analyzer cannot tell speakers apart under N ms. Move Q.` Q is the quieter of the two. Move it so the arrivals differ by more than N ms.
- `WARNING: Q's roll call explains only X dB (under N dB): it cannot be verified. Move it closer to the microphone or raise its volume.` A speaker whose roll call explains under that threshold is reported as unverifiable for the whole run.
- `note:` two speakers arrive closer than 15 ms. Faults found after a room change are reported as "one of" them. This is not a failure.

`distance_m` is a note for the reader only. The microphone cannot turn an arrival time into metres, because each speaker adds its own unknown output delay before any sound leaves it.

## 5. Running a test end to end

1. Hold the live-test slot and build the dev id with the engine log on, from the repository root:
   ```bash
   bash scripts/livetest.sh acquire --label <your branch>
   APP_NAME="Audiout Dev" BUNDLE_ID="com.audiout.Audiout.dev" AIRPLAYENGINE_LOG_LEVEL=4 \
     AIRPLAYENGINE_LOG_FILE=~/Library/Logs/Audiout/engine-debug.log bash scripts/make-app.sh
   open "build/Audiout Dev.app"
   ```
   A release build writes no engine log, so roll calls cannot be found from it. The slot expires after 45 minutes.
2. Plug the laptop in, keep wireless earphones in their case, and keep the Mac awake: `(nohup caffeinate -d -i -t 5400 >/dev/null 2>&1 &)`.
3. Record: `./soak.sh record NAME SECONDS`. It plays the signal and records with `micrec2`, writing `$SOAK_DATA/runs/NAME.wav`, a `.wav.json` integrity file and `NAME.marks`.
4. Drive the app's mixer by screen control while it records: tick the speakers, mute rows, and give each speaker one roll call of at least 12 s near the start and again near the end. Row mute sends -30 dB, which is still audible; use slider 0 for a quiet speaker.
5. Find the roll calls from the app's volume commands: `./soak.sh rollcalls RUN NAMES` (names comma-separated, as in `speakers.conf`). It prints `--rollcall NAME:T0:T1` arguments.
6. Analyse. A single analysis, with a tag naming it:
   ```bash
   ./soak.sh analyze RUN TAG --rollcall ... --from S --to S --no-adapt
   ```
   A single analysis refuses a `--rollcall` name that is not in `speakers.conf`. `--jobs` skips that check, for re-analysing older recordings whose speakers are no longer configured.
   Many at once, one line per job (`TAG analyze-args`): `./soak.sh analyze --jobs RUN JOBFILE`. These start on the second Mac and return. Collect a result with `./soak.sh analyze --fetch RUN-TAG`, which prints the verdict, or "analysis still running". The second Mac takes at most 3 jobs at once; a start that would exceed that is refused.
7. If the second Mac is unavailable, run one job here with `bash runner/local_one.sh RUN TAG ARGS...`; the verdict lands in `$SOAK_DATA/results/RUN-TAG/verdict.txt`. Run it only when no speaker test is playing. Analysis on the recording Mac makes the test player stumble.
8. Clean up: `bash runner/standin.sh all stop` if you used stand-in entries, `pkill -f "caffeinate -d -i"`, then `bash scripts/livetest.sh done` from the repository root.

## 6. Reading a verdict

- The last line is `VERDICT: CLEAN`, `VERDICT: <N> INCIDENTS` or `VERDICT: UNVERIFIABLE (<names>)`. The line before it is `ROOM_CHANGES: <n> at <times>`. Exit 0 is clean, 1 anything else, 2 an error.
- Clean needs zero incidents and every speaker checked for at least 98 % of the span. A second counts as checked for a speaker when a whole 11.6 ms loss of it would have been caught through at least 90 % of that second. Each speaker line prints the share of the run this holds for.
- Dips are looked for at 3, 10 and 20 ms.
- `START:` lines describe the first `--settle` seconds after playback begins. They do not count towards the verdict.
- Unattributed sounds print evidence: the level change below 150 Hz, in band and above 14.5 kHz against the second before (a knock shows below 150 Hz, where the signal is silent), and how well each speaker's room response fits.
- A speaker that steps its timing by a few samples at a time (Bluetooth) is reported as a count of clock trims, not as incidents.
- Roll calls: each span is tried whole and in 8 s pieces, 4 s apart, and the best-fitting piece becomes the template. Times from the engine log lead the sound at the microphone by about a second, so the first second of a span often still holds the previous stretch. A roll call whose best piece explains under 10 dB leaves that speaker unverifiable for the whole run; the others are still judged.
- With two or more speakers the roll calls only start the run. Each 60 s stretch is judged with templates re-learned from the group audio, because templates learned once go stale within a minute or two as speaker delays drift. `--fixed-templates` turns this off.
- Room changes: when most speakers stop matching their templates at once while still sounding (laptop moved, charger plugged in, door), the tool reports one room change and re-learns every template from the group audio. Faults after a change carry "reduced attribution" and list the speakers that arrive within 15 ms of each other ("one of"). Speakers are often unverifiable afterwards. A closing roll call restores full mode from halfway between the two roll calls.

## 7. Spot checks

All in `runner/`, for looking at one moment of a recording.

- `xwin.py`: per-speaker presence in steps, for a time range.
- `xwin_events.py`: the same at a list of marked moments.
- `xlag.py`: arrival lag per speaker, to see which reflection the detector anchored on.
- `lvl.py`: level over a time range.
- `lvlq.py`: level of a file still being written.
- `ppm.py`: clock drift of one speaker against the signal.
- `runlog.py`: app telemetry and engine log for a time window.
- `volume_events.py`: raw mute and volume command times from the engine log.
- `race_events.py`: engine-log timeline for a stand-in entry.
- `pcap_rtp.py`: audio packets sent to each speaker address between two times (a capture needs root, so run `tcpdump` yourself).

The arguments are in the comment at the top of each file. Run `xwin.py`, `xlag.py`, `lvl.py` and `ppm.py` with `uv run`, the others with `python3`.

## 8. Checking the detector

```bash
./soak.sh check            # exit 0 PASS, 1 FAIL, 2 the second Mac is busy, 3 unreachable or fixtures missing
./soak.sh check --fresh
```

It runs on the second Mac and takes about an hour. It runs the selftest rows named in `CHECK_SELFTEST_ROWS` (the four room-change rows are left out), the unmodified four-speaker recording `q1-quad-all-four`, and four copies of that recording with planted faults. It passes when nothing scores worse than the stored expected scores in `check-fixtures.conf`. The recordings live in the second Mac's `$SOAK_MULE_DIR/fixtures/`. The fixture names in `check-fixtures.conf` belong to that one recording. It counts as 3 analysis jobs while it runs.

Making a new fixture from a real recording:

```
analyze.py REC ... --save-map MAP.pkl --json BASE.json          # unmodified recording
inject.py make MAP.pkl REC --source SRC --out-dir DIR --bluetooth NAME --from S --to S   # 4 copies + .faults.json each
analyze.py DIR/COPY.wav ... --json COPY.res.json                # same arguments as for REC
inject.py score COPY.wav.faults.json COPY.res.json --baseline BASE.json --json COPY.score.json
inject.py table DIR/*.score.json
```

Copy the recording, its `.wav.json` and the four `-inj<n>.wav`, `.wav.json` and `.wav.faults.json` files to the second Mac's `$SOAK_MULE_DIR/fixtures/`, then set `CHECK_BASE`, `CHECK_ARGS`, every `CHECK_MD5_*` and the expected scores in `check-fixtures.conf`.

## 9. Stand-in speaker scripts

`runner/standin.sh` announces a stand-in speaker entry from this Mac with `dns-sd -P`, no password needed. The entry has its own made-up device id and points at a real speaker's address, so the app sees an AirPlay 1 entry and an AirPlay 2 entry appear in an order the test chooses. The app connects to the real speaker and sound comes out of it. Every announce and withdraw is logged with its time to `$SOAK_DATA/runs/standin.log`.

`standin.sh ap1|ap2|all start|stop [TARGET]`. `race_prep.sh ap1|ap2|both [TARGET]` withdraws the entry, waits 10 s and announces the kinds named. `race_move.sh REC [TARGET]` announces the AirPlay 2 entry after 12 s and prints the timeline and the room level before and after. `race_stop_arm.sh W` announces the AirPlay 2 entry and returns after W seconds. `race_stop_check.sh REC LABEL` prints the timeline, whether anything started after the app's stop, and the room level, then leaves only the AirPlay 1 entry announced.

`race_move.sh` and `race_stop_check.sh` read `$SOAK_DATA/runs/REC.r0`, which `soak.sh record` writes: the time of the recording's first sample, in seconds since 1970. It holds an estimate from just before the recorder starts, replaced by the recorder's own value when the recording ends, so a race script started during a recording runs on the estimate.

Always finish with `bash runner/standin.sh all stop`.

## 10. Writing an unattended test plan

Write the plan so an agent can run it with nobody in the room.

1. State the hardware: which speakers, what power, which microphone.
2. State how each case is triggered without touching a device (for example a stand-in entry).
3. Give a table of case, steps and "pass when", one row per case, each pass condition measurable from the recording or the logs.
4. List what the plan cannot cover and why.
5. End with what to leave as found: stand-in entries withdrawn, the slot freed, the released app reopened.

Keep it under 15 lines of prose around the table.
