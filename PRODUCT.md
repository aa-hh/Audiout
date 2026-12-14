# Product

<!-- impeccable:product-schema 1 -->

## Platform

adaptive

Two native Apple surfaces, one product: a macOS menu-bar app (AppKit) and an iPhone companion remote (SwiftUI, iOS 18+, iPhone-only — iPad runs it in compatibility mode). No Android, no web surface. Each platform speaks its own native design language; the shared identity is the Warm Signal layer (see Brand Commitments).

## Users

**Primary — the design target.** General Mac users with more than one AirPlay speaker at home — people frustrated that Spotify, a browser, or a game can only reach one output while the Music app gets multi-room. Zero audio-engineering vocabulary can be assumed for anything a decision hangs on. Confirmed 2026-08-10; supersedes the spec's original single-user framing.

**Secondary audiences (confirmed 2026-08-12).** Real, worth reaching, but they do not move the design target above:

- **People living the iPhone/Mac AirPlay gap** — users who get real AirPlay control on iOS and find the Mac can't match it. The parity complaint is its own reason to install.
- **Audiophiles and hi-fi listeners** — care about lossless on the wire, per-device EQ, and delay trim. Loud and underserved per the competitor research.
- **Small venues, offices, retail, studios** — one Mac driving multi-room audio all day; uptime and unattended reliability matter more than tinkering.
- **Sonos owners specifically** — people escaping the post-rewrite Sonos app. Large, angry, and findable.

## Product Purpose

Send all system audio (not just Music/TV) to multiple AirPlay 2 speakers in perfect sync, with per-device volume and mute, saved scenes, and per-app routing. Success: a household drives its whole speaker set from the menu bar (or the phone) without thinking about how.

## Positioning

**The mixer for your house.** Not just "AirPlay to two speakers": scenes, per-device volume/EQ, per-app routing (Spotify → kitchen while Zoom stays local), master volume, and a phone remote — a mixing desk for the home, end to end. (Confirmed 2026-08-10 over the alternatives "free AirPlay 2 sync" and "routing is the moat".)

Design tension to protect, not resolve by accident: mixer-grade capability with general-consumer language. The power is the desk; the words are not allowed to be.

## Operating Context

- Primary surface: macOS menu-bar popover (one-surface direction: pinnable popover hosting Mixer/Groups/Settings — roadmap 032); a fuller window exists for groups/settings.
- Companion: iPhone app discovers the Mac over Bonjour and remote-controls it; it has no audio path of its own.
- Audio is live in other rooms while the UI is used — volume and mute are high-stakes, time-pressured actions (dinner party, blasting speaker).
- macOS TCC permissions gate the core capability (system audio capture, `kTCCServiceAudioCapture` on macOS 14.4+; Local Network on macOS 15+); permission UX is part of the product. The Mac app ships as a signed Developer ID `.app` because those grants require it.
- ~1–2 s AirPlay buffer is accepted; audio only, video explicitly out of scope.
- **Release status (2026-08-12): nothing is public.** No download, no public repo release, no TestFlight. The only builds in existence are the owner's own live tests. No product surface, copy, or metric may imply that users, downloads, or reviews exist.

## Capabilities and Constraints

- AirPlay 2 multi-room sync is the shipping path (vendored OwnTone sender). AirPlay 1 (RAOP) and Bluetooth are supported, and both may take a single app's audio; Cast may not, having no per-app delivery path.
- **Bluetooth output sync is a shipping capability** (owner's call, 2026-08-12): Bluetooth speakers join a synced group like any AirPlay device, and future work may assume it. Roadmap 004; the code lives on `claude/foreman-roadmap-004-bt` awaiting merge, with the phone-side wiring landing separately. Audiout Remote measures a Bluetooth speaker's delay with the iPhone's microphone: two test sweeps play from the Mac at the same moment, and the gap between their arrivals becomes that speaker's offset, in seconds. AirPlay and Chromecast speakers are not measured this way; without an iPhone, the Mac's Align by ear finds the offset from paired clicks.
- Volume model: sent level = Main × Group × Device (Main acts as ceiling).
- License: GPL-2.0-or-later (forced by the vendored GPL sender). AirPlayEngine is a separate package as a licensing boundary — no app concepts inside it. This licence is what makes paid enforcement unavailable — see Business Model.
- Distribution: open source, direct download for the Mac app. The Mac App Store is **foreclosed, not merely declined**: detecting the system-audio grant needs a private path with no public API, and the owner confirmed Developer ID only. The owner personally owns App Store Connect/TestFlight for the iOS companion.
- **iPhone companion is mid-build (2026-08-12):** connection and core control work end to end; several screens are still being built. It now ships from its own repository, `aa-hh/audiout-remote`.
- Terminology in product: "Main Audio" (master output), "scenes" (saved named speaker sets; "group" is a code name only), "per-app routing". The Mac's snapshot is the single source of truth; the phone renders it and never invents state.

## Business Model

Confirmed 2026-08-12. **The model is "free from source, paid binary" — the Ardour model** (owner's call, chosen over an honour-system paid app). It constrains product surfaces (a purchase flow, a download gate, a telemetry consent prompt) that do not exist yet.

- **Two paths to the same software.** The source is free: anyone willing to clone the public repo and build it themselves pays nothing — GPL-2.0-or-later requires that and it is not begrudged. The **product** is the paid thing: a signed, notarised, ready-to-run `.app` (Homebrew-free, dylibs bundled), plus updates and support. What is sold is not the software but the convenience of not compiling it.
- **Updates are free for every buyer, with no limit.** (owner's call, 2026-11-01, to win early buyers; replaces the website's earlier version-1-only scope.) A purchase covers every update released, including any future major version, at no extra charge. The website's Terms §4, /pricing, /buy, FAQ and support pages say the same.
- **Why this and not a hard lock.** (Revised 2026-08-23 after legal research — `dev/notes/license-key-backend-brief-2026-08-23.md`.) GPL forbids *license terms* that restrict use, not the program *containing* a key check whose source ships — so a check is permitted, but never enforceable: anyone may legally strip it and redistribute, and GPL-2.0-**or-later** means the GPLv3 anti-circumvention waiver applies. A hard "won't run without key" therefore stays off the table (zero precedent, trivially stripped, worst community optics — Ardour explicitly disavows it). The Ardour model still carries the revenue: charging for genuine work (packaging, signing, notarising, updating, supporting) that a free rebuild does not get. Never attach an EULA or no-redistribution term to the binary, and never revoke a key *because* someone shared it — revocation is for leaked/refunded keys' access to downloads and updates.
- **Price: €24.99, one-time** (changed 2026-09-21 from €30, the owner's call of 2026-08-24 that fixed the old "~$25–35, not yet fixed" band). Deliberately under Airfoil ($35), the incumbent that does the same job from a twenty-year-old studio: a brand-new name with a free source path prices under the thing people already trust, and a price can be raised later far more comfortably than it can be cut. Sandbox price `pri_01m0pkeeq1hw4wg7055aekgev6` carries per-market overrides ($30 USD, £25 GBP). No subscription; pay-what-you-want was considered and not taken.
- **Purchased builds gate at first open; source builds never do.** (owner's call, 2026-08-30 — narrows the 2026-08-23 "the app never blocks" line to the source path.) An official build (the one carrying `AudioutLicenseServerURL`) opens to a blocking welcome window that asks for the licence key before anything else runs; a build from source never sees it. The gate is offline-tolerant — a key the server can't be reached to verify is saved and passes, checked on a later launch — and a 14-day free trial now starts from that gate (next bullet). Past the gate, an install that later reads unregistered (a refunded or revoked key, or an ended trial) keeps running on one speaker at a time with a standing note carrying Buy Audiout and I have a key (the trial's days-left pill and its one-time nudges carry the same two). A refused key's note names the server's reason: refunded, payment reversed, or otherwise revoked; entering a purchased key lifts the limit (owner's call 2026-09-26, `dev/notes/unregistered-mode-spec-2026-09-26.md`). The key is an opaque random string the license server looks up (`/v1/validate`; offline, the app keeps its last known answer) and it gates the download portal and the Sparkle update feed server-side. A licence check-in records how many devices a licence appears on so the owner can *see* sharing — telemetry, not a gate.
- **A 14-day free trial, no card and no email** (owner's call, 2026-09-05/06; design record `dev/notes/trial-spec-2026-09-05.md`). The welcome gate's "Try Audiout free for 14 days" button asks for nothing at all. The licence server issues a trial key (`POST /v1/trial/start`) tied to a one-way hash of the Mac's hardware UUID, so the same machine cannot start a second trial. A trial may start with no network and registers once the server is reachable; the server's dates always win over the device's own clock, so a clock set backwards buys no days. At day 14 the app keeps running on one speaker at a time, exactly as an unregistered copy does; the gate is first-open only (owner's call 2026-09-26, `dev/notes/unregistered-mode-spec-2026-09-26.md`). Buying from inside a running trial needs no key pasted anywhere: every Buy Audiout link carries the trial's key to the checkout as a URL parameter once the server has issued it, the checkout marks that trial converted, and the app picks up the paid key on its next check with the server.
- **A clean-room sender is on the cards, not scheduled.** Replacing the vendored GPL sender would free the licence and open other models. It is a large, separate project; nothing may be planned as if it is happening.
- **Promotion (all three, no priority set):** the marketing site plus organic/AI search visibility (separate repo, `~/Projects/Audiout Website`); Mac community channels (Hacker News, r/macapps, r/sonos, MacRumors, Mac newsletters); and open-source discovery (the repo itself, Homebrew cask, awesome-lists, word of mouth).

## Data Collection

Confirmed 2026-08-12. **Two separate streams, and users are told about each one plainly.**

1. **Anonymous feature telemetry — on by default through the free trial, paid users asked once** (owner's ruling 2026-09-12). An install with no key yet, or any install carrying a trial expiry, collects by default; the Settings › General toggle is always live and turns it off at any time. A paid install is asked once and collects nothing until it says yes: a direct buyer on the last card of first-run Setup, a trial that converts through a one-time ask right after the paid key is accepted. A decline after conversion stops all future collection; what was collected during the trial stays. Answers feature usage, feature discoverability, uninstall rate, and month-over-month users.

   **What it actually sends** (audited against a real ingested event 2026-08-29, and widened by the owner that day after that audit — the earlier "feature counts only, no network identifiers" line was never true of the shipped payload, because the SDK autocaptures more than the app asks it to): the event name, the app version and **bundle id**, the Mac model, macOS version, locale, timezone, **network type**, **licence status**, and a random per-install ID. Coarse **location** is enriched server-side from the IP and is deliberately limited to ONE event per launch (`app:launched`); every other event registers `$geoip_disable`. That location resolves to postal-code precision, which is why the user-facing copy says "city" rather than "region".

   **Crashes and handled failures too** (added 2026-09-05). The SDK has reported unhandled crashes since analytics first shipped (`errorTrackingConfig.autoCapture`); `Analytics.captureError` adds the six failures the app catches and recovers from: an AirPlay session dropping mid-stream, an AirPlay speaker failing to connect, a Bluetooth speaker failing to connect, system audio capture failing, a settings file that cannot be saved, and a settings file that cannot be read at launch. Each carries a fixed failure name and the same enum-like properties every other event may carry. It carries no usable stack trace: the report is sent from the queue that writes the local diagnostic log, so the trace the SDK builds describes that queue and not the code that failed. The failure name is the only locator; the detail sits in the `telemetry.jsonl` line at `level:error` on the user's own Mac. Cocoa error descriptions are never sent: they embed local file paths.

   **The diagnostic log itself never leaves the Mac** (owner's ruling 2026-09-10). 1.1.1 forwarded every `Telemetry` line to PostHog Logs minus six field names, and that strip leaked bundle ids, speaker names and raw error strings. The forward is gone. A failure line names its shareable fields explicitly (`Telemetry.fail(local:shared:)`) and only those reach PostHog, as the failure report above. Everything else stays in `~/Library/Logs/Audiout/` until the user saves it themselves (see "Diagnostics you send us" below).

   **Connection events follow what the user selected** (2026-09-10). `connection:failed` and `connection:connected` are captured only for a speaker the user wants audio on, meaning selected, a redirect target, or a member of the scene Main Out is playing to, so a speaker nobody selected losing its Bonjour advert no longer produces an event. The PostHog SDK's feature-flag preload is switched off in the same change (`preloadFeatureFlags = false`), so an install that declined tracking makes no request at launch; the SDK made one regardless of the opt-out until now.

   **Bluetooth speaker timing** (`AudioutCore/Sources/AudioutCore/BTSpeakerTiming.swift`, shipped 2026-09-10 and documented here 2026-09-11). Once per Bluetooth link-up, `bt_sync:link_settled` reports how long that speaker took to settle and how far its timing was out — both as coarse buckets, never the raw figures — the codec in use, how many times the speaker's clock stepped, and `speaker`, a number this install mints for that speaker and keeps in its own trims file. The speaker's Bluetooth address, which its device id is derived from, never leaves the Mac, and neither does its name. `bt_sync:offset_applied` fires when an offset goes back on the sink and carries only that offset's bucket and where the number came from (measured, first pass, from last time, or by ear).

   **Still never sent, and this is the line that matters:** audio content, what is playing, speaker or device names, and anything the user types. One exception, approved 2026-12-14: the free-text answers typed into any in-app survey are sent with that survey's `survey sent` event when the user sends them. Surveys are shown whether or not usage statistics are on (owner's call, 2026-12-14). They carry no name, email or licence key: they are tied only to the install's random ID, like every other usage event. With usage statistics off, only the answers the user sends go to PostHog, under that same random ID, and no event says a survey was shown or dismissed. An email address typed into a survey goes only to Audiout's own server, which sends a confirmation email, and never to PostHog. Nothing else typed anywhere in the app leaves the Mac. **No license KEY** is attached — `licence status` is a coarse state, not the key.

   The user-facing statement is deliberately split (owner's call, 2026-09-11, on the Setup card staying short): `UsageStatsConsentCard.bodyText` summarises what is sent, and the website's privacy and support pages itemise it. Change what is sent and all of them change.
2. **License activation check-ins — identified by purchase.** Ties a license ID to a device count. This is not anonymous and must never be described as such. **Not opt-in** (owner's call, 2026-08-24): unlike stream 1, this is abuse detection — a license appearing on far more devices than one buyer plausibly owns — so it cannot be a toggle an abuser simply switches off. It runs unconditionally whenever a key and a check-in endpoint exist, the same way any paid app's license check does; users are told about it (this document, the source), not asked to consent to it. A trial is identified the same way and for the same reason: the trial-start request carries a SHA-256 hash of the Mac's `IOPlatformUUID`, salted with a fixed public string, alongside the same install id the check-in sends and the trial's local start date. The raw hardware UUID never leaves the Mac, and the check-in carries the same hash. The hash is used only to refuse a second trial, and any trial on a Mac that has ever checked in with a paid licence, refunded or not (owner's call, 2026-11-01). It is **not opt-in** either, and by the same reasoning: abuse prevention an abuser can switch off prevents nothing.

**Diagnostics you send us — your click, your file.** Settings › About › "Save diagnostics…" writes one zip to a place you choose and sends nothing. It holds the app's two local logs (`telemetry.jsonl`, `engine.log`), a snapshot of the app's state (version, macOS, which speakers are selected and their connection state, every audio device the Mac lists, consent and licence STATUS), the process's own tail of the macOS unified log, and the names of recent Audiout crash reports. Speaker names and app names are in it in cleartext — they are what make a failure legible — and the row in About says so before you save. Never in it: the licence key, the iPhone companion token, the approved-phone list, and any path under your home folder (replaced with `~`). It leaves the Mac only when you attach it to an email (added 2026-09-06, docs/plans/PLAN-LIVE-DIAGNOSTICS.md C4).

The "no cloud" advantage over Sonos survives but must be stated precisely: **no cloud in the audio or control path.** Discovery, routing, volume, and playback stay entirely local and keep working with the machine offline. Telemetry and activation are the only network calls that leave the LAN, and the first is optional.

**The iPhone remote trusts your local network** (added 2026-09-02 from the pre-launch security review). While "Allow control from iPhone on this network" is on in Settings › Audiout Remote, the Mac and an approved phone talk over a WebSocket inside TLS on the local network, and a phone is admitted only after it signs the Mac's challenge with its own key, so a recorded connection cannot be replayed to get in. What stays true: every approved phone receives the names of your speakers and of the apps currently playing. That is the home-Wi-Fi assumption the feature is built on. The checkbox is on by default (owner's call, 2026-08-06, T22); a phone still connects only after the user clicks Allow for it once. Any unknown phone on the network can raise that prompt by opening Audiout Remote; the Mac and the phone both show a six-digit code to compare. An allowed phone stays allowed until it is removed in Settings › Audiout Remote, a "Don't Allow" is not remembered, and three "Don't Allow"s within ten minutes make the Mac turn new phones away for fifteen (owner's call, 2026-10-20). The user should switch the checkbox off on a network shared with strangers.

## Success Metrics

Confirmed as the metrics that matter (2026-08-12). **No numeric bar is set for any of them — the bar is owed.** Future work must not invent a target and must not claim one is met.

- **Product:** feature usage, feature discoverability, uninstall rate, month-over-month users, and license-ID device spread (how widely a single license travels).
- **Technical:** room-to-room sync accuracy, end-to-end latency and buffer, CPU / memory / battery cost of running the tap and senders all day, and reliability (dropouts per hour, reconnect success, speakers silently vanishing).

Measurements exist in the repo but were never promoted to targets — see `dev/notes/audio-scheduling-measurement.md` and the judder diagnosis notes. Setting the bars is open work.

## Brand Commitments

- Name: **Audiout**.
- Visual identity: **Warm Signal** — a cool near-neutral chassis in both appearances (`#0A0A0C` dark, `#FAFAFB` light), with warmth reserved for wherever sound is going and gold for audio state and calls to action. Structure and controls stay native (stock AppKit / SF Symbols on Mac; HIG-conformant SwiftUI on iOS). The design authority is the iPhone companion's `DESIGN.md` (`aa-hh/audiout-remote`) for the shared rules and this repo's `DESIGN.md` for the Mac (written from shipped code at the end of the 2026-09-03 migration). Binding per the owner, 2026-09-03.
- **Both appearances are cool-neutral** (owner's call, 2026-09-03; supersedes the Circuit light of 2026-08-07 and the warm near-black dark): the scaffolding tokens — canvas, panels, wells, edges — take the iPhone companion's values in light and dark; light is one flat ground and separation there is edge weight, not fill. The name "Circuit" is retired with it.
- **Instruments never theme.** The gold family, failure, rings, meters, fader hardware and permission hues carry meaning, so they keep their authored values in every mode and are never remapped by a theme. Contrast is measured, not eyeballed.
- App icon: flat 2D mark, master in Figma (locked); never AI-generate icons.
- Numeric controls show bare numbers/units rather than named presets (localization stance).
- **Voice: the hybrid, and it binds both platforms** (confirmed 2026-08-12; closes the open decision of 2026-08-10). Console flavor is allowed on chrome — fixed labels, section headers, hardware nameplates like "MAIN OUT" — where it sets the mixing-desk tone and nothing is being decided. Anything a user acts on reads in plain speech: states ("Playing", "Ready"), failures, permission prompts, empty states, buttons, and every decision-bearing string. This governs the Mac app and the iPhone app alike; the Mac's Settings and Groups work already behaves this way ("one header voice, one readout voice", the "Playing now" badge).

## Evidence on Hand

- Working product: live multi-room playback verified on real hardware repeatedly; first live phone↔Mac connection achieved 2026-08.
- docs/SPEC.md (draft v0.1, 2026-07-09) — original requirements interview; partially superseded (it predates the phone app decision).
- `DESIGN.md` (Mac, lands with the migration's final PR) and `aa-hh/audiout-remote` `DESIGN.md` (shared rules; the authority the Mac migrated to on 2026-09-03). The scoping that drove the migration is in `dev/notes/design-migration-scoping/`. Design intent history in `docs/warm-signal-v3.md`. The Figma design system (file `aGvr1qZ3tbqGD2e3jmA1Ru`) is abandoned and no longer mirrors code.
- Snapshot PNGs under dev/notes/*-snapshots/ (popover, window, settings, onboarding — light and dark), written locally by the `*-snapshot` executables in AudioutCore; dev/notes/ is gitignored, so they are not on GitHub.
- **Competitor and feature-parity research:** `dev/notes/competitor-parity-research-2026-08-05.md` — 80 findings across Sonos, Rogue Amoeba, open-source multiroom, native platform baselines, and small-vendor casting peers, with per-finding evidence URLs in `competitor-sweeps-raw-2026-08-05.json`. It is the market-position evidence base; point-in-time as of 2026-08-05, so re-verify any specific competitor claim before building or marketing against it.
- **No users, no downloads, no reviews, no press, no testimonials, no case studies — nothing has shipped.** Do not fabricate any, and do not write copy that implies an installed base.

## Product Principles

1. **Mixer power, household words.** Capability of a console; vocabulary a first-time Mac user decides with. Jargon may flavor chrome, never carry a decision — settled 2026-08-12, see Voice under Brand Commitments.
2. **The UI never lies.** What's shown is what's known: optimistic echoes are explicitly bounded, refusals surface with the Mac's own reason, empty states are honest, and the phone never invents server state.
3. **Native first, identity in the open layer.** Platform conventions carry structure, navigation, and controls; Warm Signal expresses through the layer the platform leaves open (ground, accent, type voice, motion).
4. **Live audio is high-stakes.** Sound is playing in other rooms while the user acts; kill-switch controls (mute, master volume) stay one gesture away and are never buried.
5. **Sync is sacred.** Rooms playing together is the product's core promise; no feature ships that audibly breaks it.

## Accessibility & Inclusion

Practiced commitment (no formal standard mandated): WCAG-level contrast floors (4.5:1 text / 3:1 non-text) in both appearances, full Dynamic Type on iOS, VoiceOver parity with visible state (spoken state derives from the same source the screen draws), Reduce Motion honored at every animation site, 44 pt touch floors. A 92-finding accessibility audit and wave plan exists for the Mac app (branch claude/accessibility-compliance-audit-ca6e08, unmerged).
