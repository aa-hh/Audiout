# AGENTS.md history: dev/soak

Append-only. Holds the traps found during the speaker reliability job of 27 November to 2 December 2026.

## Recording

- Only micrec2 records. It marks a recording LOSSY on any gap, hardware change or short file.
- Wireless earphones connect by themselves, take the default output, cut the recording and make the app release its AirPlay speakers. Keep them in their case.
- Another program opening the microphone at a different rate made a 0.72 s hole, and a released build opens the microphone itself.
- Other audio playing through the app spoils a run.
- Typing and people moving cause false dropouts, which show as level up and energy below 150 Hz. Check with `xwin.py` and `xwin_events.py`.
- Moving the laptop or plugging in its charger changes the room, and templates stop matching.
- Marks written after a click are 10 to 17 s late. Take times from the engine log.
- Recordings take about 10.6 MB per minute, and the external drive can be unplugged.
- Keep one quiet speaker ticked so output never falls back to the laptop's speakers.
- On battery the screen locks and the battery drains. Plug in before starting and run `caffeinate`.
- An analysis running on the recording Mac made the test player stumble.

## Driving the app

- Mixer rows shift when a banner appears or a speaker joins or leaves. Confirm the element name before every click.
- Row mute sends -30 dB, which is still audible. Use slider 0 for a quiet speaker.
- Volume returns to the connect volume on every reconnect.
- A mute clicked while a speaker is connecting is overridden.
- The main mute button unmutes every speaker.
- A window on another Space reads blank until the app is opened again.
- The routing pop-up needs full-screen control.
- Quit one copy of the app from its menu before opening another.
- A release build writes no engine log, so `rollcalls.py` cannot find roll calls there.
- The live-test slot expires after 45 minutes.
- A command-line Bluetooth tool cannot reconnect a speaker, and its permission prompt must not be approved.
- Packet capture needs root, so the owner runs it.

## Roll calls and reading results

- Wait at least 60 s after playback starts, since the first 30 s fit badly.
- Allow about 50 s per speaker.
- Give roll calls at both ends, or a speaker ends unverifiable.
- Balance levels so no speaker dominates, about -40 to -43 dBFS each alone.
- A span that begins mid-run reports "templates_stop_matching" for its first 11 to 18 s, which is the detector locking on.
- Slow timing drift between speakers of several milliseconds for a minute or two is real and is not a dropout.
- A speaker that rejoins can land one packet, 11.6 ms, off.
- Wi-Fi resend bursts recur every 5 to 20 minutes, and a one-second radio loss can cause a real short fault.
- Self-calibration on a solo run misjudged the clock. Use roll calls there too.
- A speaker that joins by itself mid-run ends the usable span.

## Speaker-specific behaviour (examples)

- A Bose Bluetooth speaker's roll call fit badly in its first minutes, its timing settled 10 to 14 ms over the first 30 to 60 s after joining, and it switched itself off 20 minutes after its last sound.
- A Sonos Move's reported arrival differed by about 12 ms between jobs because the detector anchored on a later reflection (checked with `xlag.py`). On battery it slept and later ended a session, so keep it on its charger.
- A HomePod played about 24 dB louder over AirPlay 1.

## The second Mac

- Never more than 3 analysis jobs. Eight drove its load to 280.
- It sleeps after some hours, and ssh then fails.
- In zsh write `${VAR}:path` for remote paths.
- Analysis needs about 1.4 GB of temporary disk per recorded hour, and that Mac had 15 GB free on 2026-12-04.
- `soak.sh analyze` copies `tools/` there on every start so the two copies cannot differ.
- Each `soak.sh analyze` start copies the code into its own `tmp/tools-<checksum>/` folder there, because one shared `tools/` folder let a later start replace code an earlier queue's jobs were still running.
