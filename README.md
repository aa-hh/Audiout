<div align="center">

<img src="docs/media/audiout-mark.png" alt="" width="128">

# Audiout

**Every speaker in the house. Any app on your Mac.**

Send everything your Mac plays to your AirPlay, Bluetooth and Chromecast speakers
at once, in sync, with a fader for each speaker and each app.

[About](#what-it-does) · [Get Audiout](#get-audiout) · [Build from source](#or-build-it-yourself) · [iPhone remote](#audiout-remote-for-iphone) · [Docs](#documentation)

<br>

![macOS 14.4+](https://img.shields.io/badge/macOS-14.4%2B-000000?style=flat-square&logo=apple&logoColor=white)
![Apple Silicon](https://img.shields.io/badge/Apple%20Silicon-native-333333?style=flat-square)
![Swift 5.10](https://img.shields.io/badge/Swift-5.10-F05138?style=flat-square&logo=swift&logoColor=white)
[![Licence: GPL-2.0-or-later](https://img.shields.io/badge/licence-GPL--2.0--or--later-4c8b2b?style=flat-square)](LICENSE)
[![€24.99 one-time](https://img.shields.io/badge/%E2%82%AC24.99-one--time-c9a227?style=flat-square)](https://audiout.app/buy)
[![audiout.app](https://img.shields.io/badge/audiout.app-1a1a1a?style=flat-square)](https://audiout.app)

<br>

<img src="docs/media/mixer.png" alt="The Audiout Mixer open from the menu bar. Main Audio is at 70 percent and plays to Selected Speakers. Under Output Speakers, MacBook Pro Speakers plays Safari at 65 percent, Bedroom HomePod and Living Room TV play system audio at 25 and 60 percent, and Mixer, Move 2 and Sonos Move are off. Under App Routing, Spotify follows the main output and Safari goes to MacBook Pro Speakers." width="600">

</div>

## What it does

Outside Apple's own Music and TV apps, macOS will only send audio to one output
at a time, unless you want to spend time fiddling with static aggregate devices.
Audiout takes the sound
leaving your Mac and plays it on every AirPlay, Bluetooth and Chromecast speaker
you pick, in sync. Each speaker gets its own fader and mute, and Main Audio sits
over all of them as a ceiling. AirPlay speakers get Apple Lossless.

It lives in the menu bar, in a popover you can pin open, with four tabs: Mixer,
Scenes, Speakers and Settings.

### Send one app somewhere else

Each app you add under App Routing gets its own fader and its own output.
Spotify can play in the kitchen while a call stays on your laptop. Chrome has no volume
control, so Audiout gives it one.

<p align="center">
<img src="docs/media/app-routing.png" alt="The App Routing section with Spotify's output menu open. Follows main output is ticked. Below it are MacBook Pro Speakers under This Mac, then Bedroom HomePod, Living Room TV, Mixer, Office and Sonos Move under AirPlay Speakers." width="640">
</p>

### Save speakers as scenes

A scene is a set of speakers saved under a name: Downstairs, Party, Whole House.
Set them up once on the Scenes tab. After that, pick one as Main Audio's output
in the Mixer and those speakers play.

<p align="center">
<img src="docs/media/scenes.png" alt="The Scenes tab with three scenes: Downstairs with 2 speakers, Party with 3 and Whole House with 7. Party is selected, with Bedroom HomePod, Kitchen and Sonos Move ticked." width="480">
</p>

### Bring a Bluetooth speaker into line

A Bluetooth speaker plays later than the rest of the house. Your Mac's microphone,
or your iPhone's, times the gap, and Audiout corrects it. You can also align a
speaker by ear. Audiout plays a click on it and on a second speaker about fifteen
times, you say which came first each time, and it narrows in on the offset.

<p align="center">
<img src="docs/media/align-by-ear.png" alt="Align Kitchen HomePod, marked Beta, on click 1 of about 15. A green light for Kitchen HomePod and a blue one for Office Sonos One sit on a line under the question Which clicked first. Below are a button for each speaker, Both at once, Undo and Stop." width="440">
</p>

### Shape each speaker's sound

Each speaker has its own ten-band equaliser, from 31 Hz to 16 kHz, with bass,
treble, balance and loudness above it. So does Main Audio.

<p align="center">
<img src="docs/media/equalizer.png" alt="The Speakers tab with Bedroom HomePod selected. Bass is at 4 dB, treble at 2 dB, balance centred and Loudness on. The advanced ten-band equaliser runs from 31 Hz to 16 kHz with nine bands set." width="480">
</p>

## Get Audiout

Try it free for 14 days, with every feature. No card, no email.

<div align="center">

### [Download free trial](https://audiout.app/download) · [Buy Audiout · €24.99](https://audiout.app/buy)

</div>

The first time it opens, a welcome window offers the trial or asks for a licence
key. When the trial ends, Audiout keeps playing on one speaker at a time. Buy a
key and everything you set up stays: your scenes, your speaker settings, your EQ.

The price is €24.99, once. No subscription. One licence covers every Mac you use
and every update to version 1. VAT is included for buyers in the EU, and your
local price and any tax are confirmed at checkout. Refunds are open for 14 days
after you buy, no reason needed ([refund policy](https://audiout.app/refund)).

You get a signed, notarised `.app` with every library it needs already inside
the bundle. No Homebrew, no toolchain, no build step. Updates arrive in the app.
The purchase pays for packaging, signing, notarising and supporting it, which is
the part a compiler cannot do for you.

## Or build it yourself

Audiout is GPL-2.0-or-later, and that is no technicality. **If you would rather
compile it than buy it, the source here is the whole app, and it is free.** No
feature is held back and no key is required. A build from source never shows the
welcome window or the one-speaker limit. See [docs/BUILDING.md](docs/BUILDING.md)
for the toolchain and the handful of Homebrew libraries the source build expects.

The paid download adds notarisation, bundled libraries and in-app updates. If
that is worth €24.99 to you, buy it. If it isn't, build it. That path is
supported and it always will be.

## Audiout Remote for iPhone

Audiout Remote mirrors the Mac fader for fader. Set each speaker's volume, send
an app to another room, or mute the whole house from wherever you're standing.

It also fixes a Bluetooth speaker that plays late. The Mac plays a test sound on
that speaker and on a reference speaker, the phone's microphone times the gap,
and the Mac corrects it. Only that timing goes to the Mac, never the sound.

It is free on the App Store, included with Audiout for Mac, and you allow it on
your Mac once. There's no account and no sign-in. The phone finds your Mac on the
same Wi-Fi, and the first time it connects, the Mac and the phone both show a
six-digit code. If they match, click Allow on the Mac. After that the phone
connects on its own. There's no per-seat limit: put it on every phone in the
house.

If you already bought Audiout, there is nothing to pay in the app. You can also
buy the Mac licence inside it, through Apple.

<p align="center">
<img src="docs/media/remote-speakers.webp" alt="Audiout Remote, Speakers tab: Kitchen HomePod and Kitchen JBL playing, This Mac and two Sonos One speakers ready, and Selected Speakers at 65 percent." width="180">
<img src="docs/media/remote-apps.webp" alt="Audiout Remote, Apps tab: Spotify sent to Sonos One (Left) and Safari following Main Audio, both at 100 percent." width="180">
<img src="docs/media/remote-scene.webp" alt="Audiout Remote, Scenes tab: one saved scene, Living Room, with 2 speakers and an Edit button." width="180">
<img src="docs/media/remote-align.webp" alt="Audiout Remote measuring Kitchen JBL against This Mac, with the line Playing the test sounds and a progress bar." width="180">
</p>

<p align="center">
<a href="https://apps.apple.com/app/audiout-remote/id6804838945">Audiout Remote on the App Store</a> · <a href="https://audiout.app/remote">audiout.app/remote</a>
</p>

> [!NOTE]
> Audiout Remote is a separate app and is not part of this repository. It has no
> audio path of its own. It is a remote control for a Mac running Audiout.

## Requirements

| | |
|---|---|
| **Mac** | Apple Silicon, macOS 14.4 or later. Intel Macs are not supported. |
| **Speakers** | Any AirPlay 2 speaker: HomePod, Sonos, Apple TV, AV receivers, smart TVs. AirPlay 1, Bluetooth and Chromecast work too. Chromecast plays the whole mix only, so it can't take one app on its own. [Which speakers work](https://audiout.app/speakers) |
| **Network** | Everything on the same Wi-Fi. Audiout asks for Local Network and system-audio recording permission on first run, and explains why. |
| **iPhone** | Optional. Audiout Remote needs iOS 18 or later. |

## Documentation

- [Building from source](docs/BUILDING.md)
- [The product spec](docs/SPEC.md)
- [PRODUCT.md](PRODUCT.md): who it's for, what it promises, and what it collects
- [Contributing](.github/CONTRIBUTING.md): how to file a bug or send a patch
- [Security](.github/SECURITY.md): reporting a vulnerability
- On the website: [FAQ](https://audiout.app/faq), [support pages](https://audiout.app/support), [release notes](https://audiout.app/releases)

## Privacy

Audio and control stay on your local network, and playback keeps going without
an internet connection. Apart from update checks, two things leave the Mac, and
both are described in full in [PRODUCT.md](PRODUCT.md#data-collection): anonymous
usage statistics (crash reports included) and a licence check-in that counts how
many machines a key is used on. A trial sends a one-way hash of the Mac's
hardware ID so the same Mac cannot start a second one. Neither stream ever
carries what you're playing or your speaker names. Nothing you type is sent
either, apart from an answer you choose to send in the survey shown when a trial
ends.

Usage statistics are on by default during the trial and can be switched off at
any time in Settings › General. A paid copy asks once before it sends anything. A
copy you build from this repository reports too, tagged as a source build: the
PostHog project token is committed in `scripts/make-app.sh` because it is a
write-only public key. Delete those two lines to build a copy that never reports.

## License

[GPL-2.0-or-later](LICENSE). The AirPlay 2 sender is derived in part from
[OwnTone](https://github.com/owntone/owntone-server) and bundles third-party code
under GPL, BSD and MIT terms. See [NOTICE](NOTICE) for the full accounting.
