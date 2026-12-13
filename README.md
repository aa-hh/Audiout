<div align="center">

<img src="docs/media/audiout-mark.png" alt="" width="128">

# Audiout

**Every speaker in the house. Any app on your Mac.**

Play your Mac's sound on AirPlay, Bluetooth and Chromecast speakers at the same
time, in sync, with a fader for each one, and send each app to the speakers you pick.

[Features](#features) · [Price and trial](#price-and-trial) · [iPhone remote](#audiout-remote-for-iphone) · [Requirements](#requirements) · [Build from source](#build-it-yourself)

<br>

![macOS 14.4+](https://img.shields.io/badge/macOS-14.4%2B-000000?style=flat-square&logo=apple&logoColor=white)
![Apple Silicon](https://img.shields.io/badge/Apple%20Silicon-native-333333?style=flat-square)
![Swift 5.10](https://img.shields.io/badge/Swift-5.10-F05138?style=flat-square&logo=swift&logoColor=white)
[![Licence: GPL-2.0-or-later](https://img.shields.io/badge/licence-GPL--2.0--or--later-4c8b2b?style=flat-square)](LICENSE)
[![€24.99 one-time](https://img.shields.io/badge/%E2%82%AC24.99-one--time-c9a227?style=flat-square)](https://audiout.app/buy)
[![audiout.app](https://img.shields.io/badge/audiout.app-1a1a1a?style=flat-square)](https://audiout.app)

<br>

<img src="docs/media/mixer.png" alt="The Audiout Mixer: Main Audio at the top; AirPlay, Cast and Bluetooth speakers below, each with an equalizer button, mute and fader; a Bluetooth speaker with a 271 ms offset; Spotify routed to one speaker and Firefox to another." width="720">

</div>

## What it does

macOS plays sound on one output at a time. Music and TV can reach several AirPlay
speakers; Spotify, a browser, a game or a call can't.

Audiout takes everything your Mac plays and sends it to as many speakers as you
have, playing together. It lives in the menu bar. Click it for the Mixer, pin it
to keep it open as a window.

## Features

### Every kind of speaker, at once

- **AirPlay 2**: HomePod, Sonos, Apple TV, AV receivers, smart TVs. They play in sync.
- **Bluetooth** speakers and headphones join the same mix. Pair a new one from the Mixer.
- **Chromecast and Google Cast** speakers play the main mix.
- **AirPlay 1** speakers play too, without the tight sync AirPlay 2 gives.
- **Your Mac's own speakers** can stay in the mix or drop out.

### A fader and a mute for each speaker

Each speaker has its own volume and mute, live while music plays. **Main Audio**
sits above them all and sets the ceiling, so one slider turns the whole house down.

### Send each app to its own speakers

Spotify in the bedroom, Firefox in the kitchen, the call on your laptop. Each app
gets its own fader and its own output: an AirPlay speaker, a Bluetooth speaker or
a saved scene. Apps you don't route follow Main Audio. (Cast speakers play the
main mix only; they can't take a single app.)

### An equalizer for each speaker

<img src="docs/media/equalizer.png" alt="The equalizer for a speaker: Bass, Treble and Balance sliders, a Loudness switch, and an Advanced section with 10 bands from 31 Hz to 16 kHz." width="560">

Bass, treble, balance and loudness, plus a 10-band equalizer from 31 Hz to 16 kHz,
saved per AirPlay or Bluetooth speaker. Main Audio has one too.

### Scenes

<img src="docs/media/scenes.png" alt="The Scenes tab: a scene called Kitchen with 3 speakers, and a list of speakers to tick in or out." width="720">

Save a set of speakers as a scene, give it a name, and switch to it from Main
Audio's output menu. A scene can also be an app's destination.

### Bluetooth speakers, lined up with the rest

<img src="docs/media/bluetooth-alignment.gif" alt="Aligning a Bluetooth speaker: the Mac plays a tone on each speaker in turn, listens with its built-in microphone, measures 270 ms, and the speaker's row then shows a 270 ms offset." width="560">

Bluetooth speakers play late, and each by a different amount. Audiout measures
the gap and holds the other speakers back to match:

- **Hands-free alignment.** Each speaker plays a short tone in turn while your
  Mac listens with its built-in microphone. The recording is analysed on the Mac
  and thrown away.
- **Align by ear**, when the microphone can't get a clean reading: you nudge the
  offset until the clicks from two speakers land as one.
- **Set it by hand**, up to 500 ms either way, for any speaker.
- **Audiout Remote** can measure from where you sit, with your iPhone's microphone.

### And

- Launch at login, and reconnect to the last speakers when Audiout starts.
- Touch Bar controls on Macs that have one.
- AirPlay speakers that ask for a password or an on-screen code work too.
- Light and dark appearance, VoiceOver support, and Reduce Motion respected.
- Discovery, routing, volume and playback stay on your own network and keep
  working with the Mac offline.

## Audiout Remote for iPhone

<img src="docs/media/audiout-remote.png" alt="Audiout Remote on iPhone: the Speakers tab with three playing speakers, the speakers that are ready, and the Main Audio fader at the bottom." width="280" align="right">

**Audiout Remote** is a free iPhone app that controls Audiout on your Mac from
anywhere in the house: each speaker's volume and mute, which app plays where,
scenes, and Bluetooth alignment with the iPhone's microphone.

There's no account. The phone finds your Mac on your Wi-Fi; the first time, both
show the same six-digit code and you click Allow on the Mac. After that it stays
allowed. Put it on every phone in the house.

It is free on the App Store and included with your Audiout licence:
**[audiout.app/remote](https://audiout.app/remote)**. It is a separate app, not
part of this repository, and it has no audio of its own: it is a remote for a
Mac running Audiout.

<br clear="right">

## Price and trial

**Try it free for 14 days.** No card, no email. Every feature works during the trial.

**Then €24.99, once.** No subscription. One purchase covers your Mac and Audiout
Remote on your iPhone, the current major version, and every update until the
next major release.

<div align="center">

### [**Buy Audiout, €24.99**](https://audiout.app/buy)

</div>

If the trial ends without a purchase, Audiout keeps running, but on one speaker
at a time and without scenes, until you buy.

The download is a signed, notarised `.app`: drag it to Applications and it runs,
with every library it needs inside the bundle. Updates arrive in the app.

## Requirements

| | |
|---|---|
| **Mac** | Apple Silicon, macOS 14.4 or later |
| **Speakers** | AirPlay 2 (HomePod, Sonos, Apple TV, AV receivers, smart TVs), Bluetooth, Chromecast and Google Cast. AirPlay 1 works without tight sync. |
| **Network** | The Mac and the speakers on the same network |
| **Permissions** | Audiout asks on first run and says why: system audio recording (to capture what the Mac plays), Local Network (to find speakers), Bluetooth (to reach speakers you've paired), and the microphone (only during alignment) |

## Build it yourself

Audiout is GPL-2.0-or-later. **The source here is the whole app, and building it
is free.** A build from source has no licence check and no trial: every feature,
every speaker, no key. What the €24.99 download adds is convenience: notarisation,
bundled libraries and in-app updates.

[docs/BUILDING.md](docs/BUILDING.md) lists the toolchain and the Homebrew
libraries the build needs. In short:

```bash
bash scripts/build.sh       # compile check
bash scripts/make-app.sh    # build/Audiout.app
bash scripts/run-tests.sh   # tests
```

### Layout

| Path | What it is |
|---|---|
| `AudioutCore/` | The whole app: a Swift package with the core library, the AppKit interface and the menu-bar executable |
| `AirPlayEngine/` | The AirPlay 2 sender, wrapped in a Swift actor. A separate package on purpose: it holds the GPL code derived from OwnTone, and no app code goes inside it |
| [`audiout-shared`](https://github.com/aa-hh/audiout-shared) | MIT package shared with Audiout Remote: the Mac–iPhone protocol and the alignment signal processing |

[AGENTS.md](AGENTS.md) holds the architecture rules, and each folder has its own
`AGENTS.md`. Bugs and patches: [CONTRIBUTING.md](.github/CONTRIBUTING.md).
Security reports: [SECURITY.md](.github/SECURITY.md).

## Privacy

Audio never leaves your network. Two things do, both described in full in
[PRODUCT.md](PRODUCT.md#data-collection): anonymous usage statistics, and a
licence check-in that counts how many Macs a key is used on. Neither carries
what you're playing, your speaker names, or anything you type.

Usage statistics are on by default during the trial and can be switched off at
any time in Settings › General. A paid copy asks once before it sends anything.
A copy you build from this repository reports too, tagged as a source build: the
PostHog project token is committed in `scripts/make-app.sh` because it is a
write-only public key. Delete those two lines to build a copy that never reports.

## Documentation

- [docs/BUILDING.md](docs/BUILDING.md): build from source
- [docs/SPEC.md](docs/SPEC.md): the original product spec (parts predate the iPhone app)
- [PRODUCT.md](PRODUCT.md): who it's for, what it promises, and what it collects

## Licence

[GPL-2.0-or-later](LICENSE). The AirPlay 2 sender is derived in part from
[OwnTone](https://github.com/owntone/owntone-server) and bundles third-party code
under GPL, BSD and MIT terms. See [NOTICE](NOTICE) for the full list.
