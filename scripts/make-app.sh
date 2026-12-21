#!/bin/bash
# make-app.sh — wrap the AudioutApp SwiftPM binary into a real,
# double-clickable macOS .app bundle and codesign it (Developer ID when the
# keychain has one, else ad-hoc).
#
# SPDX-License-Identifier: GPL-2.0-or-later
#
# RESOLVED Q1: the app ships as a SwiftPM executable + this bundle script (no
# Xcode project). This produces "Audiout.app" with an Info.plist
# (no LSUIElement: a regular app with a Dock icon), a stable bundle id, and a
# code signature (Developer ID when the keychain has one, else ad-hoc) so
# Gatekeeper lets it launch.
#
# Usage: scripts/make-app.sh [output-dir]   (default output dir: ./build)
# Env:
#   AUDIOUT_BUILD_LOCAL=1       compile here, never on the second Mac
#   AUDIOUT_BUNDLE_DYLIBS=1     bundle the Homebrew dylibs (Homebrew-less target)
#   AUDIOUT_NO_LIVETEST_LOCK=1  skip the live-test slot gate on the shared dev id
#                                 (see the "Live-test slot gate" section below, and
#                                 scripts/livetest.sh) — for a deliberate build when
#                                 you know nobody else is testing
# Every command below is a paste-proof one-liner — no backslash continuations.

set -euo pipefail

# A compiler orphaned by a killed wrapper holds the .build lock and makes
# this script hang with no output at all. Clear it first -- see
# scripts/reap-orphaned-swift.sh.
bash "$(dirname "${BASH_SOURCE[0]}")/reap-orphaned-swift.sh" || true

# --- Config ---------------------------------------------------------------
# APP_NAME / BUNDLE_ID honor env overrides so a side-by-side dev build can carry
# a distinct identity (its own menu-bar app + LaunchServices registration) and
# coexist with an installed copy that shares the default bundle id. Defaults are
# unchanged, so a normal `./scripts/make-app.sh` produces the usual Audiout.app.
APP_NAME="${APP_NAME:-Audiout}"
EXECUTABLE="AudioutApp"
BUNDLE_ID="${BUNDLE_ID:-com.audiout.Audiout}"
# The oldest macOS the app supports. 14.2, NOT 13.x: the native backend's
# whole-system audio capture uses Core Audio process taps
# (AudioHardwareCreateProcessTap / CATapDescription) — on 13.x the app launches
# and then crashes/misbehaves the moment it tries to capture. Advertising a
# floor here stops such a user installing a build that can't work
# (crash-hang.md M2). Feeds BOTH LSMinimumSystemVersion and actool's
# --minimum-deployment-target below.
#
# The floor is 14.4, not the tap API's own 14.2: the tap calls exist from 14.2,
# but consent for them is read through the private TCC framework, and 14.2/14.3
# file audio capture under different categories than the
# `kTCCServiceAudioCapture` bucket this app preflights — where an absent bucket
# reads back as a hard denial. AudioutCore/Package.swift carries the full
# reasoning and must hold the same number. Env-overridable, but don't drop
# below 14.4.
MIN_MACOS="${MIN_MACOS:-14.4}"
# Human-readable marketing version (CFBundleShortVersionString) and monotonic
# build number (CFBundleVersion). Env-overridable so a release can bump them
# without editing this script:
#   APP_VERSION=0.2.0 BUILD_NUMBER=7 scripts/make-app.sh
APP_VERSION="${APP_VERSION:-0.1.0}"
# Captured BEFORE the default is applied — once BUILD_NUMBER is set to 1 there is
# no way left to tell "the caller asked for 1" from "the caller said nothing".
BUILD_NUMBER_WAS_SET="${BUILD_NUMBER+set}"
BUILD_NUMBER="${BUILD_NUMBER:-1}"
# Shown in Finder's Get Info and the About window. Required for a GPL app that
# is being sold: the copyright line and the licence are what the user is owed.
HUMAN_COPYRIGHT="© 2026 Alec Henderson. Licensed under GPL-2.0-or-later."
# Fail fast, BEFORE any compile: a bad invocation must die in a second, not after
# a full build. Both guards below are about releases that look fine at build time
# and only break in the wild.
# https, not http: the appcast request carries "Authorization: Bearer <licence
# key>", and the download it names is what Sparkle will install. Plaintext leaks
# the key and lets anyone on the path serve the update.
case "${SPARKLE_FEED_URL:-}" in "") ;; https://*) ;; *) echo "ERROR: SPARKLE_FEED_URL must be https:// — the appcast request carries the licence key as a bearer token and names the update to install; plaintext leaks the key and lets the path serve its own build (got: $SPARKLE_FEED_URL)" >&2; exit 1;; esac
case "${AUDIOUT_LICENSE_URL:-}" in "") ;; https://*) ;; *) echo "ERROR: AUDIOUT_LICENSE_URL must be https:// — the licence key travels to this server on every check, and the Sparkle feed is derived from it (got: $AUDIOUT_LICENSE_URL)" >&2; exit 1;; esac
# A Sparkle release built on the default CFBundleVersion=1 is an update the
# updater will never offer: the appcast compares build numbers, so a release
# that didn't bump one is invisible to every existing install.
if [ -n "${SPARKLE_FEED_URL:-}" ] || [ -n "${SPARKLE_ED_PUBLIC_KEY:-}" ]; then [ -n "$BUILD_NUMBER_WAS_SET" ] || { echo "ERROR: a Sparkle release needs an explicit BUILD_NUMBER — the default CFBundleVersion=1 is an update the updater can never offer, since the appcast compares build numbers against what is already installed" >&2; exit 1; }; fi

# Linux (a cloud session) has no Xcode, AppKit or /usr/bin/shlock, so nothing
# here can compile and the permit wait would spin for 30 minutes. Stop now,
# after the input guards above: test-license-guards.sh runs those on Linux.
if [ "$(uname -s)" != Darwin ]; then
    echo "  make-app.sh: needs macOS; nothing builds on $(uname -s). The pull request's tests workflow is the check." >&2
    exit 3
fi

# Shown verbatim inside the macOS system-audio permission dialog. Written in the
# user's mental model ("send my audio to speakers"), not the OS's ("record"),
# and states the limit explicitly — this is the only text they get before
# deciding, so it has to do the whole job.
AUDIO_CAPTURE_USAGE="Audiout needs to capture your Mac's audio so it can send it to the AirPlay speakers you choose. Audio goes only to those speakers — it is never recorded, saved, or sent anywhere else."
# Shown INSIDE the macOS Local Network permission dialog. The app browses Bonjour
# (_airplay._tcp / _raop._tcp) to find AirPlay speakers; say that plainly.
LOCAL_NETWORK_USAGE="Audiout looks for AirPlay speakers on your local network so you can play your Mac's audio to them. It only finds speakers — it doesn't read or collect anything else about your network."
# Shown INSIDE the macOS Bluetooth permission dialog (BT-CONNECT,
# PLAN-UNIVERSAL-SYNC §B/§K). Same mental-model rule as the two above.
BLUETOOTH_USAGE="Audiout connects to Bluetooth speakers you've already paired so it can play your Mac's audio on them. It only reaches speakers you choose — it never scans for or reads anything else."

MICROPHONE_USAGE="Audiout can listen through your Mac's built-in microphone for a couple of seconds during speaker alignment, to measure how far apart your speakers sound. The recording is analysed on your Mac and thrown away — nothing is saved or sent anywhere."

# The privileged root PTP helper (T2/T5, ptp-helper-design.md §2). Lives in
# the AirPlayEngine package, not AudioutCore — a separate `swift build`
# invocation below. Label MUST equal the LaunchDaemons plist's own filename
# (SMAppService.daemon(plistName:) resolves it by exact name match).
#
# BUNDLE_ID-derived (not hardcoded): PTPHelperService.swift's default
# plistName mirrors this exact derivation (Bundle.main.bundleIdentifier +
# ".ptphelper.plist"), so a side-by-side dev build under a distinct
# BUNDLE_ID registers its OWN daemon identity instead of colliding with
# another Audiout copy that already claimed "com.audiout.Audiout.ptphelper"
# (2026-07-24 live-testing bug: the loser's SMAppService.register() silently
# no-ops instead of throwing, so the daemon never shows up in Login Items at
# all for the losing copy). Default BUNDLE_ID unset ⇒ identical to before.
HELPER_EXECUTABLE="ptp-helper"
HELPER_LABEL="${BUNDLE_ID}.ptphelper"

# Tiny, short-lived TCC-preflight probe (T14, TCCProbeRunner.swift): a
# brand-new process gets a brand-new `TCCAccessPreflight` cache, dodging the
# per-process staleness `TCCBucketDiagnostic.swift`'s header comment documents
# — `TCCProbeRunner` spawns this fresh, on demand, to get a live read with no
# app relaunch needed. Unlike ptp-helper above, it lives in the SAME package
# (AudioutCore) as the app executable, so it's built via the SAME `swift
# build` invocation/bin dir below rather than a second package build.
TCC_PROBE_EXECUTABLE="tcc-probe"

# SwiftPM resource bundles. SwiftPM emits each next to the app executable in
# the build's bin dir; the code resolves them from Contents/Resources at
# runtime — so each MUST be copied into the .app or its consumer breaks.
# AudioutSharedUI holds the in-app brand mark (blank if missing, BrandMark.swift);
# AudioutShared_AudioutField holds the emitter field's field.json (its absence
# fatalErrored the notarized 1.0.0 at first launch, before any window —
# Field.swift resolves Resources itself as of audiout-shared 0.8.1).
# The two PostHog bundles arrived with posthog-ios 3.69: PostHog_PostHog holds
# the SDK's privacy manifest, PostHog_PHPLCrashReporter the crash reporter's
# resources. Both are resolved with Bundle.module, so leaving either out is
# the same first-launch fatalError the field bundle once caused.
# Names are `<PackageName>_<TargetName>.bundle`, deterministic from Package.swift.
RESOURCE_BUNDLE_NAMES="AudioutCore_AudioutSharedUI.bundle AudioutShared_AudioutField.bundle PostHog_PostHog.bundle PostHog_PHPLCrashReporter.bundle"
# A bundle the build PRODUCES but this list omits is silently left out of the
# .app, and its consumer fatalErrors at first launch on a user's Mac — that is
# exactly how the notarized 1.0.0 shipped broken. The per-name `test -d` below
# cannot catch it: it only checks bundles already named here. So both build
# paths also count what SwiftPM emitted and compare against this.
RESOURCE_BUNDLE_COUNT="$(set -- $RESOURCE_BUNDLE_NAMES; echo $#)"

# Codesigning identity, resolved in priority order:
#   1. CODESIGN_IDENTITY from the environment — an explicit override. Set it to
#      "-" to force ad-hoc, or to a full identity string to pin a specific one.
#   2. Auto-detected "Developer ID Application" identity from the keychain — the
#      normal release path. A real Team ID is what lets the bundled SMAppService
#      LaunchDaemon actually register() and bind privileged PTP ports (ad-hoc
#      signatures have no Team ID, so the OS won't associate the daemon with the
#      app), AND produces a Gatekeeper-acceptable, notarization-ready build. The
#      identity is resolved BY NAME from the keychain, never a hardcoded hash, so
#      this works on any developer's machine that holds the cert.
#   3. Ad-hoc ("-") when no Developer ID identity is present (headless CI, a
#      machine without the cert) — still launches locally + covers the
#      unprivileged test paths; it just can't register the daemon.
# Both the app and the nested ptp-helper are signed with THIS identity so their
# Team IDs match.
if [ -n "${CODESIGN_IDENTITY:-}" ]; then
  echo "==> Codesign identity from environment: $CODESIGN_IDENTITY"
else
  # `|| true`: grep exits 1 when the keychain has no Developer ID identity, and
  # under `set -euo pipefail` a failing command substitution would abort the
  # build — we want the ad-hoc fallback instead. Prints the identity NAME (codesign
  # accepts it), picking the first if several are installed.
  CODESIGN_IDENTITY="$(security find-identity -v -p codesigning 2>/dev/null | grep -o '"Developer ID Application:[^"]*"' | head -1 | tr -d '"' || true)"
  if [ -n "$CODESIGN_IDENTITY" ]; then
    echo "==> Auto-detected Developer ID signing identity: $CODESIGN_IDENTITY"
  elif [ "${CODESIGN_REQUIRE_IDENTITY:-0}" = "1" ]; then
    # Strict opt-in for permission-dependent builds (live/on-device testing). A
    # Developer ID signature keys TCC grants to a STABLE Team ID + bundle id, so
    # a grant survives every rebuild; an ad-hoc signature re-pins to a fresh
    # cdhash each build, orphaning the grant and forcing re-onboarding. When
    # CODESIGN_REQUIRE_IDENTITY=1 we refuse to silently produce that throwaway
    # build — fail loudly so the tester notices the missing cert instead of
    # chasing "permissions denied" on a binary that can never keep them.
    echo "ERROR: CODESIGN_REQUIRE_IDENTITY=1 but no Developer ID Application identity is in the keychain." >&2
    echo "       An ad-hoc build's TCC grants re-pin to the binary and are lost on the next rebuild." >&2
    echo "       Install the Developer ID cert, or set CODESIGN_IDENTITY explicitly, or unset" >&2
    echo "       CODESIGN_REQUIRE_IDENTITY to allow the ad-hoc fallback." >&2
    exit 1
  else
    CODESIGN_IDENTITY="-"
    echo "==> No Developer ID Application identity in keychain — falling back to ad-hoc signing"
    echo "    NOTE: ad-hoc TCC grants re-pin to the binary and are LOST on the next rebuild." >&2
    echo "    For repeatable permission-dependent testing, sign with Developer ID" >&2
    echo "    (set CODESIGN_REQUIRE_IDENTITY=1 to make a missing cert a hard error)." >&2
  fi
fi
# Secure timestamp only with a real identity: Apple's timestamp service needs a
# trusted identity (and network), and ad-hoc signatures can't carry one. Empty
# for ad-hoc so the UNQUOTED expansion in each codesign call below adds no
# argument — a plain string, not a bash array, so it stays macOS bash-3.2 safe
# under `set -u` (an empty "${arr[@]}" would be an unbound-variable error there).
if [ "$CODESIGN_IDENTITY" = "-" ]; then TIMESTAMP_FLAG=""; else TIMESTAMP_FLAG="--timestamp"; fi

# The ptp-helper daemon only honours a release request from a peer whose code
# signature matches this build's identity (see ptp-helper.plist's
# AUDIOUT_PTP_PEER_REQUIREMENT and main.c's peer check). That requirement
# needs the Team ID, which only a Developer ID identity carries — an ad-hoc
# identity ("-") has none, so the requirement renders empty and the helper
# refuses every release, relying on idle exit alone.
TEAM_ID="$(printf '%s' "$CODESIGN_IDENTITY" | sed -n 's/.*(\([A-Z0-9]*\))$/\1/p')"
if [ -n "$TEAM_ID" ]; then
  PEER_REQUIREMENT="identifier \"$BUNDLE_ID\" and anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] and certificate leaf[field.1.2.840.113635.100.6.1.13] and certificate leaf[subject.OU] = \"$TEAM_ID\""
  echo "==> ptp-helper peer requirement (Team ID $TEAM_ID): $PEER_REQUIREMENT"
else
  PEER_REQUIREMENT=""
  echo "==> ptp-helper peer requirement is empty — signing identity carries no Team ID, so the helper will refuse every release"
fi

# --- Paths ----------------------------------------------------------------
# Resolve the repo root from this script's location so it runs from anywhere.
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
PACKAGE_DIR="$REPO_ROOT/AudioutCore"
ENGINE_PACKAGE_DIR="$REPO_ROOT/AirPlayEngine"
OUTPUT_DIR="${1:-$REPO_ROOT/build}"
APP_BUNDLE="$OUTPUT_DIR/$APP_NAME.app"
CONTENTS="$APP_BUNDLE/Contents"
MACOS_DIR="$CONTENTS/MacOS"
RESOURCES_DIR="$CONTENTS/Resources"
LAUNCH_DAEMONS_DIR="$CONTENTS/Library/LaunchDaemons"
HELPER_PLIST_SOURCE="$SCRIPT_DIR/ptp-helper.plist"
# Info.plist embedded into the ptp-helper Mach-O as a __TEXT,__info_plist
# section at link time (SMAppService requires a standalone-executable daemon to
# carry an embedded CFBundleIdentifier — see the file's header comment). A
# TEMPLATE, like the launchd plist above: its CFBundleIdentifier is
# `__BUNDLE_ID__.ptphelper`, rendered to HELPER_INFO_PLIST (in the build dir,
# next to the .app) by render_bundle_plist just before the link. Both plists
# carry the same token and go through the same substitution so the embedded
# identity, the launchd Label and the MachServices name can never disagree —
# they did until 2026-09-07, when the Info.plist hardcoded the default id and
# every .dev/.staging/handover build shipped a helper whose CFBundleIdentifier
# (and therefore its codesign Identifier) named ANOTHER daemon's label.
HELPER_INFO_PLIST_SOURCE="$SCRIPT_DIR/ptp-helper-info.plist"
HELPER_INFO_PLIST="$OUTPUT_DIR/ptp-helper-info.plist"

# render_bundle_plist <template> <output>: substitute __BUNDLE_ID__ with the
# real BUNDLE_ID. The ONE substitution both helper plists go through locally;
# the remote compile below inlines the identical sed so a remotely linked
# helper embeds exactly what a local one would. Refuses to leave a token
# behind, and refuses an output that does not name the label, so a template
# edit that breaks the token fails here rather than at SMAppService time.
render_bundle_plist() {
  test -f "$1" || { echo "error: plist template not found at $1" >&2; exit 1; }
  mkdir -p "$(dirname "$2")"
  sed "s/__BUNDLE_ID__/$BUNDLE_ID/g" "$1" > "$2"
  if grep -q '__BUNDLE_ID__' "$2"; then
    echo "error: __BUNDLE_ID__ survived rendering $1 → $2" >&2; exit 1
  fi
  # __TEAM_ID__ appears only in the ptp-helper launchd plist's peer
  # requirement; the Info.plist template has no such token, so this pass is a
  # no-op there. An empty TEAM_ID (ad-hoc build) blanks the whole requirement
  # string rather than leaving a requirement with an empty Team ID clause —
  # main.c treats only a truly empty value as "no requirement configured".
  if [ -n "$TEAM_ID" ]; then
    sed -i '' "s|__TEAM_ID__|$TEAM_ID|g" "$2"
  else
    sed -i '' 's#<string>.*__TEAM_ID__.*</string>#<string></string>#' "$2"
  fi
  if grep -q '__TEAM_ID__' "$2"; then
    echo "error: __TEAM_ID__ survived rendering $1 → $2" >&2; exit 1
  fi
  grep -q "<string>$HELPER_LABEL</string>" "$2" \
    || { echo "error: rendered $2 does not carry $HELPER_LABEL" >&2; exit 1; }
}
# Flattened 1024 "Default" (light) render exported from Icon Composer. See the
# app-icon step below for why we bake a classic .icns from this instead of
# compiling the .icon bundle directly.
ICON_SOURCE="$SCRIPT_DIR/Audiout-MacOS-Default-1024x1024@1x.png"
# Flattened 1024 "Dark" render from Icon Composer, paired with ICON_SOURCE to
# build a light/dark appearance-aware icon (see the app-icon step below).
ICON_SOURCE_DARK="$SCRIPT_DIR/Audiout-MacOS-Dark-1024x1024@1x.png"

# --- Live-test slot gate ---------------------------------------------------
# ONE agent at a time may build the SHARED dev id. Rebuilding it under a tester
# overwrites the .app he is using and starts a second copy fighting the running
# one for the same launchd daemon identity — see scripts/livetest.sh's header
# for why both failures are silent. Agents run in parallel worktrees with no
# shared memory, so this build script is the only place the rule can actually
# be enforced: the last common choke point before the .app appears on disk.
#
# ONLY the shared dev id is gated. A fresh per-handover id is a different .app
# in a different bundle and a different daemon identity, so it cannot clobber
# anything, and the default production id is the /Applications copy nobody
# should be rebuilding for a test anyway. Both paths run exactly as before —
# the check below is one `ps` and one `stat`, and it is placed here so it costs
# nothing when it refuses: before ffmpeg, before housekeeping, before any
# compile.
DEV_BUNDLE_ID="com.audiout.Audiout.dev"   # the standing dev id, CLAUDE.md "Build & run"
if [ "$BUNDLE_ID" = "$DEV_BUNDLE_ID" ] && [ "${AUDIOUT_NO_LIVETEST_LOCK:-0}" != "1" ]; then
  # Run the check from REPO_ROOT, not the caller's cwd: the slot is owned by a
  # worktree, and this build belongs to the worktree this script lives in
  # whatever directory it was invoked from.
  if ! ( cd "$REPO_ROOT" && "$SCRIPT_DIR/livetest.sh" check ); then
    echo "ERROR: refusing to build $DEV_BUNDLE_ID — you do not hold the live-test slot." >&2
    echo "       Take it:      bash scripts/livetest.sh acquire --label <your branch or task>" >&2
    echo "       Or check:     bash scripts/livetest.sh status" >&2
    echo "       Or sidestep:  build a FRESH handover id instead, which cannot clobber the" >&2
    echo "                     dev build — APP_NAME=\"Audiout <thing>\" BUNDLE_ID=\"com.audiout.Audiout.<thing>\" bash scripts/make-app.sh" >&2
    echo "       (AUDIOUT_NO_LIVETEST_LOCK=1 skips this when you know no one else is testing.)" >&2
    exit 1
  fi
fi

# --- Build (release) ------------------------------------------------------
# For a self-contained release bundle, build the minimal audio-only ffmpeg FIRST
# (idempotent — skips if already built; set FFMPEG_MIN_FORCE=1 to rebuild), so the
# app links ONLY the ALAC encoder statically and bundle-dylibs.sh finds zero
# video-codec dylibs — a ~30 MB smaller download. Package.swift auto-detects
# AirPlayEngine/vendor/ffmpeg-min/ and prefers it; absent, it falls back to
# Homebrew's fat ffmpeg unchanged. Gated to the bundling path only, since the trim
# is invisible when dylibs aren't bundled. See AirPlayEngine/docs/ffmpeg-minimal-build.md.
if [ "${AUDIOUT_BUNDLE_DYLIBS:-0}" = "1" ]; then
  echo "==> Building minimal audio-only ffmpeg for the release bundle (first run compiles from source; then cached)"
  "$SCRIPT_DIR/build-min-ffmpeg.sh"
fi

# Disk housekeeping (prune flagged worktrees, cap .build caches) before this
# build starts writing ~1 GB of artifacts. Best-effort: never fails the build.
if [ -x "$SCRIPT_DIR/housekeeping.sh" ]; then
  "$SCRIPT_DIR/housekeeping.sh" --current "$(cd "$SCRIPT_DIR/.." && pwd)" || true
fi

# --- Where to compile ------------------------------------------------------
# The three release compiles below are the expensive part of this script, and
# they answer to the SAME local-vs-remote rule as scripts/run-tests.sh — one
# shared decision in scripts/lib/remote.sh, so a machine judged too busy for a
# test run is not simultaneously judged fine for a release build.
#
# ONLY the compile moves. Assembly, dylib bundling and codesigning always happen
# here, for three separate reasons, each of which independently rules the remote
# out:
#   - Codesigning needs the login keychain, and over a non-interactive ssh
#     session `codesign --sign "Developer ID Application: ..."` fails with
#     errSecInternalComponent (keychain locked). Signing here keeps the identity
#     resolution above authoritative and the artifact byte-identical to a fully
#     local build.
#   - The .app has to exist on THIS machine to be launched, TCC-granted and
#     live-tested anyway.
#   - AUDIOUT_BUNDLE_DYLIBS=1 walks `otool -L` and copies the referenced
#     Homebrew dylibs from the LOCAL /opt/homebrew. A binary linked on the other
#     Mac records that machine's formula versions, which may not exist here — so
#     the bundling path opts out of the remote entirely (the condition below).
REMOTE_BUILT=0
# shellcheck source=lib/remote.sh
. "$SCRIPT_DIR/lib/remote.sh"
# Assigned for real in the icon section below; declared empty here so every
# EXIT trap installed below can safely expand it at exit time -- empty is a
# harmless `rm -rf ""`, a real path removes the icon section's temp dirs.
ICON_TMP=""
if [ "${AUDIOUT_BUILD_LOCAL:-0}" != "1" ] &&
   [ "${AUDIOUT_BUNDLE_DYLIBS:-0}" != "1" ] &&
   remote_wins; then
  echo "==> Compiling on remote $remote_host (assembly + signing stay here)"
  # Built from the repo root with --package-path, mirroring the local commands
  # below exactly. The products are staged into .remote-products/ inside the
  # synced tree so they can be fetched by a KNOWN relative path — parsing the
  # remote's --show-bin-path output would bake in an architecture triple.
  # \$ escapes keep PWD/BIN/HBIN for the remote shell; $EXECUTABLE and friends
  # expand here.
  #
  # The helper's Info.plist is rendered ON THE REMOTE, into .remote-products/
  # (created first, for that reason), with the same sed render_bundle_plist
  # runs here. Rendering locally and relying on the rsync would tie the link
  # to whether OUTPUT_DIR happens to sit inside the synced tree — it does not
  # when a caller passes one elsewhere — whereas scripts/ is always synced.
  # $BUNDLE_ID expands here, so the remote embeds this build's id, not the
  # remote checkout's idea of a default.
  REMOTE_CMD="R=\$PWD; \
swift build --package-path AudioutCore -c release --product $EXECUTABLE && \
swift build --package-path AudioutCore -c release --product $TCC_PROBE_EXECUTABLE && \
BIN=\$(swift build --package-path AudioutCore -c release --show-bin-path) && \
rm -rf .remote-products && mkdir -p .remote-products && \
sed \"s/__BUNDLE_ID__/$BUNDLE_ID/g\" \"\$R/scripts/ptp-helper-info.plist\" > \"\$R/.remote-products/ptp-helper-info.plist\" && \
grep -q \"<string>$HELPER_LABEL</string>\" \"\$R/.remote-products/ptp-helper-info.plist\" && \
swift build --package-path AirPlayEngine -c release --product $HELPER_EXECUTABLE \
  -Xlinker -sectcreate -Xlinker __TEXT -Xlinker __info_plist -Xlinker \"\$R/.remote-products/ptp-helper-info.plist\" && \
HBIN=\$(swift build --package-path AirPlayEngine -c release --show-bin-path) && \
cp \"\$BIN/$EXECUTABLE\" \"\$BIN/$TCC_PROBE_EXECUTABLE\" \"\$HBIN/$HELPER_EXECUTABLE\" .remote-products/ && \
for b in $RESOURCE_BUNDLE_NAMES; do cp -R \"\$BIN/\$b\" .remote-products/ || exit 1; done && \
{ N=\$(ls \"\$BIN\" | grep -c '\\.bundle\$' || true); [ \"\$N\" = $RESOURCE_BUNDLE_COUNT ] || { echo \"error: this build produced \$N SwiftPM resource bundles but make-app.sh ships $RESOURCE_BUNDLE_COUNT — add the new one to RESOURCE_BUNDLE_NAMES or it fatalErrors at first launch\" >&2; exit 1; }; }"

  RRC=0
  remote_run "$REPO_ROOT" "$REMOTE_CMD" || RRC=$?
  if [ "$RRC" -eq 0 ]; then
    STAGE="$OUTPUT_DIR/.remote-products"
    rm -rf "$STAGE"
    mkdir -p "$STAGE"
    # Fetched release binaries are ~6.5 MB and are dead the moment they have
    # been copied into the bundle. Disk pressure is a recurring problem on this
    # machine (scripts/housekeeping.sh exists for it), so clear them on EVERY
    # exit path rather than leaving a copy behind per build.
    trap 'rm -rf "$STAGE"; rm -rf "$ICON_TMP"' EXIT HUP INT TERM
    fetch_bundles() {
      local b
      for b in $RESOURCE_BUNDLE_NAMES; do
        remote_fetch "$REPO_ROOT" ".remote-products/$b" "$STAGE/$b" &&
          test -d "$STAGE/$b" || return 1
      done
    }
    if remote_fetch "$REPO_ROOT" ".remote-products/$EXECUTABLE" "$STAGE/$EXECUTABLE" &&
       remote_fetch "$REPO_ROOT" ".remote-products/$TCC_PROBE_EXECUTABLE" "$STAGE/$TCC_PROBE_EXECUTABLE" &&
       remote_fetch "$REPO_ROOT" ".remote-products/$HELPER_EXECUTABLE" "$STAGE/$HELPER_EXECUTABLE" &&
       fetch_bundles; then
      # NO trailing slash on the bundle source, and the `test -d` above is part
      # of the fetch condition rather than a later assertion. Both are the same
      # rsync rule seen from two sides: a trailing slash means "copy the
      # CONTENTS of this directory", so with it the bundle's files land loose in
      # $STAGE and $STAGE/<bundle> is never created. rsync still reports
      # SUCCESS, so without the `test -d` the fetch condition passes, the
      # graceful local-build fallback below is skipped, and the run dies ~70
      # lines on at the hard per-bundle `test -d` exit instead.
      # (`remote_fetch` hands rsync the destination's PARENT — see its own
      # contract — which is what makes the slash-free form correct here.)
      BUILT_BINARY="$STAGE/$EXECUTABLE"
      BUILT_TCC_PROBE="$STAGE/$TCC_PROBE_EXECUTABLE"
      BUILT_HELPER="$STAGE/$HELPER_EXECUTABLE"
      RESOURCE_BUNDLES_DIR="$STAGE"
      chmod +x "$BUILT_BINARY" "$BUILT_TCC_PROBE" "$BUILT_HELPER"
      REMOTE_BUILT=1
      echo "==> Fetched 3 products from $remote_host"
    else
      echo "==> Could not fetch products back — building locally instead" >&2
    fi
  elif [ "$RRC" -eq 2 ]; then
    # Compiled and FAILED there. Never report that as this build's verdict: both
    # Macs run Swift 6.4 but against different SDKs (macOS 27 here, macOS 26
    # there), and the remote has been out of disk and starved before,
    # so a remote-only error is as likely to be skew as a real break.
    # Same asymmetry run-tests.sh uses — accept a remote pass, re-confirm a
    # remote failure here.
    echo "==> Remote compile reported ERRORS — rebuilding locally to confirm" >&2
  else
    echo "==> Remote unavailable — building locally" >&2
  fi
fi

if [ "$REMOTE_BUILT" -eq 0 ]; then
# A release build takes one machine-wide permit like any other job (owner's
# call, 2026-09-10). The remote path takes its permit inside remote_run; this
# local compile took none. NO_TRAP=1 because the remote block may have left
# its STAGE-cleanup trap live (compiled there, fetch failed) and
# capacity_acquire's own trap would clobber it — so compose by hand.
AUDIOUT_CAPACITY_NO_TRAP=1 capacity_acquire make-app
if [ -n "$(trap -p EXIT)" ]; then
  trap 'rm -rf "$STAGE"; capacity_release; rm -rf "$ICON_TMP"' EXIT HUP INT TERM
else
  trap 'capacity_release; rm -rf "$ICON_TMP"' EXIT HUP INT TERM
fi
echo "==> Building $EXECUTABLE (release)"
# Build engine: the SwiftPM default (swiftbuild). These commands used to pin the
# old `native` engine, because swiftbuild did not forward a C target's cSettings
# unsafeFlags (AirPlayEngine/Package.swift's Homebrew -I paths for libevent/
# libsodium/libgcrypt/libplist) into the clang module dependency scan used by
# Swift targets that `import CAirPlayEngine` — <event2/thread.h> failed to
# resolve and the build died with "could not build module 'CAirPlayEngine'".
# Fixed as of Swift 6.4 — verified 2026-09-04. Keep this script, build.sh and
# run-tests.sh on the same engine: they keep SEPARATE ~1.3 GB caches.
swift build --package-path "$PACKAGE_DIR" -c release --product "$EXECUTABLE"
BIN_DIR="$(swift build --package-path "$PACKAGE_DIR" -c release --show-bin-path)"
BUILT_BINARY="$BIN_DIR/$EXECUTABLE"
RESOURCE_BUNDLES_DIR="$BIN_DIR"
test -x "$BUILT_BINARY" || { echo "error: built binary not found at $BUILT_BINARY" >&2; exit 1; }

# Same package as $EXECUTABLE, same release config — this lands in $BIN_DIR
# alongside it, no second package build needed (contrast with ptp-helper below).
echo "==> Building $TCC_PROBE_EXECUTABLE (release)"
swift build --package-path "$PACKAGE_DIR" -c release --product "$TCC_PROBE_EXECUTABLE"
BUILT_TCC_PROBE="$BIN_DIR/$TCC_PROBE_EXECUTABLE"
test -x "$BUILT_TCC_PROBE" || { echo "error: built binary not found at $BUILT_TCC_PROBE" >&2; exit 1; }

# Separate package (AirPlayEngine), separate `swift build` invocation — see
# HELPER_EXECUTABLE comment above for why this binary is built and signed
# apart from the app executable.
echo "==> Building $HELPER_EXECUTABLE (release)"
# -sectcreate __TEXT __info_plist bakes the daemon's Info.plist (CFBundleIdentifier
# etc.) into the Mach-O — mandatory for a standalone-executable SMAppService
# LaunchDaemon (§ HELPER_INFO_PLIST above). Rendered from the template with
# this build's BUNDLE_ID first — the embedded CFBundleIdentifier must equal
# HELPER_LABEL. Absolute path so it resolves regardless of the linker's working
# directory. Only this bundled/signed build carries the section; plain `swift
# build --product ptp-helper` (dev/tests) omits it, which is fine — the section
# only matters to SMAppService registration.
render_bundle_plist "$HELPER_INFO_PLIST_SOURCE" "$HELPER_INFO_PLIST"
swift build --package-path "$ENGINE_PACKAGE_DIR" -c release --product "$HELPER_EXECUTABLE" \
  -Xlinker -sectcreate -Xlinker __TEXT -Xlinker __info_plist -Xlinker "$HELPER_INFO_PLIST"
HELPER_BIN_DIR="$(swift build --package-path "$ENGINE_PACKAGE_DIR" -c release --show-bin-path)"
BUILT_HELPER="$HELPER_BIN_DIR/$HELPER_EXECUTABLE"
test -x "$BUILT_HELPER" || { echo "error: built helper not found at $BUILT_HELPER" >&2; exit 1; }
capacity_release
fi  # REMOTE_BUILT

# Whichever machine compiled them, the three products must now exist here — the
# rest of this script only ever refers to these three paths.
test -x "$BUILT_BINARY"    || { echo "error: app binary not found at $BUILT_BINARY" >&2; exit 1; }
test -x "$BUILT_TCC_PROBE" || { echo "error: tcc-probe not found at $BUILT_TCC_PROBE" >&2; exit 1; }
test -x "$BUILT_HELPER"    || { echo "error: ptp-helper not found at $BUILT_HELPER" >&2; exit 1; }
for b in $RESOURCE_BUNDLE_NAMES; do
  test -d "$RESOURCE_BUNDLES_DIR/$b" || { echo "error: resource bundle not found at $RESOURCE_BUNDLES_DIR/$b" >&2; exit 1; }
done
# Only meaningful on a local compile: a remote build's RESOURCE_BUNDLES_DIR is
# the fetch staging dir, which by construction holds exactly what was asked for.
# The remote compile runs the same count on its own machine instead.
# BIN_DIR is only assigned on the local-compile path, hence the :- guard.
if [ -n "${BIN_DIR:-}" ] && [ "$RESOURCE_BUNDLES_DIR" = "$BIN_DIR" ]; then
  PRODUCED="$(ls "$BIN_DIR" | grep -c '\.bundle$' || true)"
  [ "$PRODUCED" = "$RESOURCE_BUNDLE_COUNT" ] || { echo "error: this build produced $PRODUCED SwiftPM resource bundles but make-app.sh ships $RESOURCE_BUNDLE_COUNT ($RESOURCE_BUNDLE_NAMES) — add the new one, or its consumer fatalErrors at first launch on a user's Mac" >&2; exit 1; }
fi

# --- Assemble the bundle --------------------------------------------------
echo "==> Assembling $APP_BUNDLE"
rm -rf "$APP_BUNDLE"
mkdir -p "$MACOS_DIR"
cp "$BUILT_BINARY" "$MACOS_DIR/$EXECUTABLE"
chmod +x "$MACOS_DIR/$EXECUTABLE"

# ptp-helper ships alongside the app executable; the launchd plist below
# points BundleProgram at this exact bundle-relative path.
cp "$BUILT_HELPER" "$MACOS_DIR/$HELPER_EXECUTABLE"
chmod +x "$MACOS_DIR/$HELPER_EXECUTABLE"

# tcc-probe ships alongside the app executable too — TCCProbeRunner.locateHelper()
# resolves it at exactly Contents/MacOS/tcc-probe, relative to the running bundle.
cp "$BUILT_TCC_PROBE" "$MACOS_DIR/$TCC_PROBE_EXECUTABLE"
chmod +x "$MACOS_DIR/$TCC_PROBE_EXECUTABLE"

# SwiftPM resource bundles → Contents/Resources, the only place codesign accepts
# them (content at the .app root is refused: "unsealed contents present in the
# bundle root"). SwiftPM's own generated `Bundle.module` accessor does NOT look
# here — it checks `Bundle.main.bundleURL/<name>.bundle` (the .app ROOT for a
# bundled app) and then an absolute build-directory path baked in at compile
# time — which is why every consumer resolves its bundle itself rather than
# through `Bundle.module`: see BrandMark.swift and Field.swift (audiout-shared
# ≥ 0.8.1).
mkdir -p "$RESOURCES_DIR"
for b in $RESOURCE_BUNDLE_NAMES; do
  cp -R "$RESOURCE_BUNDLES_DIR/$b" "$RESOURCES_DIR/$b"
done

# --- Wordmark font (ClashDisplay-Semibold) ---------------------------------
# NOT in git and NOT in the SwiftPM resource bundle: the ITF Free Font License
# forbids redistributing the file through a public repository, so
# scripts/fetch-wordmark-font.sh pulls it from Fontshare at assembly (cached
# under build/, sha256-pinned; AUDIOUT_WORDMARK_FONT=<path> for offline) and
# Tokens.Font.wordmark finds it in Contents/Resources through Bundle.main.
# A missing or mismatched font FAILS the build: a shipped app must never
# fall back to the system face silently.
"$SCRIPT_DIR/fetch-wordmark-font.sh" "$RESOURCES_DIR" "$OUTPUT_DIR/font-cache"
test -f "$RESOURCES_DIR/ClashDisplay-Semibold.otf" || { echo "ERROR: ClashDisplay-Semibold.otf missing from $RESOURCES_DIR after fetch" >&2; exit 1; }

# --- SMAppService launchd daemon plist -------------------------------------
# Ships from scripts/ptp-helper.plist with __BUNDLE_ID__ substituted for the
# real BUNDLE_ID (see that file for the SMAppService shape rationale —
# ptp-helper-design.md §2.2, and the BUNDLE_ID-derivation rationale). The
# filename here MUST equal Label + ".plist"; SMAppService.daemon(plistName:)
# resolves the plist by that exact name, not by content.
echo "==> Installing LaunchDaemons plist"
render_bundle_plist "$HELPER_PLIST_SOURCE" "$LAUNCH_DAEMONS_DIR/$HELPER_LABEL.plist"

# --- Bundle Homebrew dylibs (opt-in) ---------------------------------------
# The executable currently links Homebrew dylibs (libevent, libsodium,
# libgcrypt, libgpg-error, libplist, ffmpeg + its transitive chain — see
# AirPlayEngine/Package.swift's brewLibFlags) via absolute paths under
# /opt/homebrew or /usr/local, which don't exist on a Mac without Homebrew.
# scripts/bundle-dylibs.sh copies every such dylib (walked transitively via
# otool -L, not a hardcoded list) into Contents/Frameworks and repoints the
# load commands at @rpath, making the bundle self-contained.
#
# Gated behind AUDIOUT_BUNDLE_DYLIBS=1 (default: skip) because it's a
# non-trivial extra step (walks + copies + relinks a whole dependency tree)
# that plain local dev builds don't need — Homebrew is already on the dev
# machine, so the fast unbundled build launches fine there. Set this env var
# for a release/distribution build that has to run on a machine without
# Homebrew. NOT signed here — codesign below still ad-hoc-signs the whole
# bundle (including these newly-added Frameworks) in one pass.
#
# PROVING it worked is a SEPARATE, deliberately manual step — NOT run here.
# `otool -L` / `codesign` below confirm the load commands LOOK right, but only
# on THIS machine, which has Homebrew. To actually prove the bundle launches on
# a Mac WITHOUT Homebrew, run:  scripts/verify-standalone-app.sh <this .app>
# It temporarily renames the Homebrew keg dirs this bundle used and launches the
# app with them gone. That's intentionally left out of the build because it
# moves real directories on the developer's disk (restored via a trap) and is
# slow/invasive — you don't want it firing on every AUDIOUT_BUNDLE_DYLIBS=1
# build. Invoke it by hand before shipping a distribution build.
if [ "${AUDIOUT_BUNDLE_DYLIBS:-0}" = "1" ]; then
  echo "==> Bundling Homebrew dylibs (AUDIOUT_BUNDLE_DYLIBS=1)"
  "$SCRIPT_DIR/bundle-dylibs.sh" "$APP_BUNDLE"
  echo "    (to PROVE this launches with no Homebrew present, run: scripts/verify-standalone-app.sh \"$APP_BUNDLE\")"
else
  echo "==> Skipping dylib bundling (set AUDIOUT_BUNDLE_DYLIBS=1 to bundle for a Homebrew-less target Mac)"
fi

# --- Sparkle.framework (unconditional) --------------------------------------
# The executable links Sparkle in EVERY build (Package.swift scopes it to the
# AudioutApp target), so the framework has to ship even when
# AUDIOUT_BUNDLE_DYLIBS is unset — an unbundled build would otherwise not
# launch at all. That is also why the @rpath is added here rather than left to
# bundle-dylibs.sh, which only runs on the bundling path.
#
# SwiftPM copies the macOS slice out of the downloaded xcframework, so the
# framework exists once the package has been built or resolved on this machine
# — which a remote-compiled build has not necessarily done. When it's absent we
# fetch it here with a local `swift package resolve`: that downloads and
# extracts the binary artifact (seconds, no compile) without disturbing the
# remote/local split above. NOT `scripts/build.sh` — that check may satisfy
# itself entirely on the remote and leave this machine's .build as cold as it
# found it, so telling the operator to run it would loop forever.
echo "==> Embedding Sparkle.framework"
find_sparkle() {
  if [ -n "${BIN_DIR:-}" ] && [ -d "$BIN_DIR/Sparkle.framework" ]; then
    printf '%s' "$BIN_DIR/Sparkle.framework"
  else
    find "$PACKAGE_DIR/.build/artifacts" -type d -name 'Sparkle.framework' -print -quit 2>/dev/null || true
  fi
}
SPARKLE_FRAMEWORK="$(find_sparkle)"
if [ -z "$SPARKLE_FRAMEWORK" ]; then
  echo "    not in this machine's .build — resolving the binary artifact locally"
  swift package resolve --package-path "$PACKAGE_DIR"
  SPARKLE_FRAMEWORK="$(find_sparkle)"
fi
[ -n "$SPARKLE_FRAMEWORK" ] && [ -d "$SPARKLE_FRAMEWORK" ] || {
  echo "ERROR: Sparkle.framework still not found under $PACKAGE_DIR/.build after 'swift package resolve' — run 'AUDIOUT_BUILD_LOCAL=1 bash scripts/build.sh' to force a local build that populates the artifacts" >&2
  exit 1
}
FRAMEWORKS_DIR="$CONTENTS/Frameworks"
mkdir -p "$FRAMEWORKS_DIR"
# -R (not -RL): a framework is a web of relative symlinks (Versions/Current,
# the top-level Sparkle/Autoupdate/Resources aliases) and resolving them would
# both double the size and break codesign's bundle-format check.
rm -rf "$FRAMEWORKS_DIR/Sparkle.framework"
cp -R "$SPARKLE_FRAMEWORK" "$FRAMEWORKS_DIR/Sparkle.framework"
test -x "$FRAMEWORKS_DIR/Sparkle.framework/Versions/B/Sparkle" || { echo "ERROR: Sparkle.framework copied but its binary is missing" >&2; exit 1; }
# Same idempotent otool guard bundle-dylibs.sh uses: install_name_tool errors
# out on a duplicate LC_RPATH, and that script may already have added this one.
if ! otool -l "$MACOS_DIR/$EXECUTABLE" | grep -A2 LC_RPATH | grep -q '@executable_path/../Frameworks'; then
  install_name_tool -add_rpath "@executable_path/../Frameworks" "$MACOS_DIR/$EXECUTABLE"
fi

# --- Now-playing helper library ----------------------------------------------
# Loaded by /usr/bin/perl, not by Audiout, so the Touch Bar can read macOS's
# real playing state (why: AudioutCore/Helpers/AudioutNowPlaying.m). Both
# architectures, because perl runs as whichever the Mac is. Compiled here and
# not by SwiftPM: nothing in the package links it. The Frameworks codesign
# loop below signs it with the other dylibs.
echo "==> Compiling libAudioutNowPlaying.dylib"
xcrun clang -dynamiclib -fobjc-arc -arch arm64 -arch x86_64 -mmacosx-version-min="$MIN_MACOS" \
  -framework Foundation -Wall -Werror \
  "$REPO_ROOT/AudioutCore/Helpers/AudioutNowPlaying.m" \
  -o "$FRAMEWORKS_DIR/libAudioutNowPlaying.dylib"

# --- App icon --------------------------------------------------------------
# The official icon is authored in Icon Composer (scripts/Audiout.icon) as a
# Liquid Glass icon. Compiling that bundle into the real Liquid Glass asset
# (Assets.car) requires Xcode 26's actool, and Liquid Glass only renders on
# macOS 26 anyway. IMPORTANT: the .icon must be authored in an Icon Composer
# whose format GENERATION matches the actool doing the compile — a mismatch
# makes actool crash with an unhelpful "insert nil object" backtrace (it's
# really "wrong format", surfaced as a crash rather than a clean error). This
# bundle is authored in Icon Composer 1.4 (the generation that ships inside
# Xcode 26.4.x), so Xcode 26.4.x's actool compiles it cleanly. (An earlier
# revision authored in the newer standalone Icon Composer 2.0 crashed 26.4.x's
# 1.4-generation actool for exactly this reason — see also the separate
# post-26.4.1 actool regression FB20183399 / github.com/expo/expo/issues/46121.)
# We ATTEMPT the compile opportunistically and fall back automatically to a
# classic .icns baked from Icon Composer's flattened 1024 "Default" render,
# which keeps the script working unmodified on an Xcode-15 machine (falls back
# every time) while an Xcode-26 machine gets the real Liquid Glass icon.
# This icon is what the Dock, ⌘-Tab, Finder, Get Info, the About box,
# notifications, and any Store/distribution listing use.
mkdir -p "$RESOURCES_DIR"

# --- Custom SF Symbols: one catalogue, compiled WITH the icon -----------------
# Every actool run REPLACES Assets.car — it merges its input catalogues, not
# its output file. The first version of this step compiled the symbols before
# the icon tiers below and shipped an app whose mute and Equalizer buttons drew
# nothing: the Liquid Glass tier rebuilt Assets.car from the icon alone, the
# per-symbol check had already passed against the earlier file, and the only
# symptom was two blank controls (2026-09-04). So the symbol catalogue rides as
# an EXTRA INPUT on whichever icon tier wins, the icns tier (which writes no
# Assets.car) gets a symbols-only compile afterwards, and the names are
# verified against the FINAL Assets.car, never an intermediate one.
SYMBOL_CATALOGUE="$REPO_ROOT/AudioutCore/Sources/AudioutSharedUI/Resources/Symbols.xcassets"
# Expanded at the call sites as ${SYMBOL_CATALOGUE_ARG:+"$SYMBOL_CATALOGUE_ARG"} —
# quoted-when-set, absent-when-empty. A bare $SYMBOL_CATALOGUE_ARG split this
# repo's space-carrying path into two arguments actool silently ignored, and
# only the final-file verification caught it (2026-09-05).
SYMBOL_CATALOGUE_ARG=""
[ -d "$SYMBOL_CATALOGUE" ] && SYMBOL_CATALOGUE_ARG="$SYMBOL_CATALOGUE"
ICON_MODE="icns"
ICON_BUNDLE_SRC="$SCRIPT_DIR/Audiout.icon"
XCODE_MAJOR="$(xcodebuild -version 2>/dev/null | head -1 | grep -oE '[0-9]+' | head -1 || true)"
ICON_TMP="$(mktemp -d)"
if [ -n "$XCODE_MAJOR" ] && [ "$XCODE_MAJOR" -ge 26 ] && [ -d "$ICON_BUNDLE_SRC" ]; then
  echo "==> Xcode $XCODE_MAJOR detected — attempting Liquid Glass icon compile via actool"
  ACTOOL_TMP="$ICON_TMP/actool"
  mkdir -p "$ACTOOL_TMP"
  if xcrun actool \
      --compile "$RESOURCES_DIR" \
      --platform macosx \
      --minimum-deployment-target "$MIN_MACOS" \
      --app-icon "$(basename "$ICON_BUNDLE_SRC" .icon)" \
      --output-partial-info-plist "$ACTOOL_TMP/partial-info.plist" \
      --output-format human-readable-text \
      --notices --warnings \
      "$ICON_BUNDLE_SRC" ${SYMBOL_CATALOGUE_ARG:+"$SYMBOL_CATALOGUE_ARG"} >"$ACTOOL_TMP/actool.log" 2>&1 \
    && [ -f "$RESOURCES_DIR/Assets.car" ]; then
    echo "    actool compiled Assets.car — using Liquid Glass icon"
    ICON_MODE="liquidglass"
  else
    echo "    actool did not produce Assets.car — falling back to classic .icns (log below)"
    sed 's/^/    actool: /' "$ACTOOL_TMP/actool.log" || true
  fi
fi

# Middle tier: a light/dark appearance-aware icon, built from Icon Composer's
# two flattened 1024 renders as a plain Xcode asset-catalog appiconset (NOT
# the Icon Composer .icon/Liquid Glass format above). This is a much older,
# stable actool code path — distinct from the actively-regressed
# Icon-Composer-specific compiler (see the Liquid Glass block's failure log,
# and https://github.com/expo/expo/issues/46121 / FB20183399 for the known
# Xcode 26.5 actool crash on ANY .icon input, confirmed content-independent).
# Not true dynamic Liquid Glass (no specular/refraction), but a real, correct
# light/dark-switching icon using both of Icon Composer's exported renders.
#
# GATED TO XCODE 16+: a confirmed real-world example (an "Add dark mode app
# icon for macOS Sequoia" PR — github.com/manaflow-ai/cmux/pull/702) uses this
# exact schema, and macOS Sequoia paired with roughly Xcode 16. LEARNED THE
# HARD WAY: on Xcode 15.4, actool ACCEPTS this schema and exits 0 with
# Assets.car produced — silently WITHOUT actually encoding a usable dark
# trait. Loading the compiled icon straight from the bundle's own asset
# catalog (Bundle(path:).image(forResource:)) and forcing both
# NSAppearance.aqua/.darkAqua drawing contexts rendered byte-identical PNGs —
# a real functional failure that a bare `[ -f Assets.car ]` check can't catch.
# So: gate on Xcode major version AND functionally verify light vs dark
# actually render differently before trusting this tier; fall through to the
# classic .icns fallback on either the version gate or the verification
# failing, rather than silently shipping a non-functional "success".
if [ "$ICON_MODE" = "icns" ] && [ -f "$ICON_SOURCE" ] && [ -f "$ICON_SOURCE_DARK" ] \
   && [ -n "$XCODE_MAJOR" ] && [ "$XCODE_MAJOR" -ge 16 ]; then
  echo "==> Xcode $XCODE_MAJOR detected — attempting light/dark appearance-aware icon compile via actool"
  XCASSETS_DIR="$ICON_TMP/Icons.xcassets"
  APPICONSET_DIR="$XCASSETS_DIR/AppIcon.appiconset"
  mkdir -p "$APPICONSET_DIR"
  cat > "$XCASSETS_DIR/Contents.json" << 'JEOF'
{
  "info" : {
    "author" : "xcode",
    "version" : 1
  }
}
JEOF
  for s in 16 32 128 256 512; do
    d=$((s * 2))
    sips -z "$s" "$s" "$ICON_SOURCE" --out "$APPICONSET_DIR/icon_${s}x${s}.png" >/dev/null
    sips -z "$d" "$d" "$ICON_SOURCE" --out "$APPICONSET_DIR/icon_${s}x${s}@2x.png" >/dev/null
    sips -z "$s" "$s" "$ICON_SOURCE_DARK" --out "$APPICONSET_DIR/icon_${s}x${s}_dark.png" >/dev/null
    sips -z "$d" "$d" "$ICON_SOURCE_DARK" --out "$APPICONSET_DIR/icon_${s}x${s}@2x_dark.png" >/dev/null
  done
  python3 - "$APPICONSET_DIR/Contents.json" << 'PYEOF'
import json, sys
path = sys.argv[1]
sizes = [16, 32, 128, 256, 512]
images = []
for s in sizes:
    images.append({"filename": f"icon_{s}x{s}.png", "idiom": "mac", "scale": "1x", "size": f"{s}x{s}"})
    images.append({"filename": f"icon_{s}x{s}@2x.png", "idiom": "mac", "scale": "2x", "size": f"{s}x{s}"})
    images.append({"filename": f"icon_{s}x{s}_dark.png", "idiom": "mac", "scale": "1x", "size": f"{s}x{s}",
                    "appearances": [{"appearance": "luminosity", "value": "dark"}]})
    images.append({"filename": f"icon_{s}x{s}@2x_dark.png", "idiom": "mac", "scale": "2x", "size": f"{s}x{s}",
                    "appearances": [{"appearance": "luminosity", "value": "dark"}]})
data = {"images": images, "info": {"author": "xcode", "version": 1}}
with open(path, "w") as f:
    json.dump(data, f, indent=2, sort_keys=True)
    f.write("\n")
PYEOF
  ACTOOL_LD_TMP="$ICON_TMP/actool-lightdark"
  mkdir -p "$ACTOOL_LD_TMP"
  if xcrun actool \
      --compile "$RESOURCES_DIR" \
      --platform macosx \
      --minimum-deployment-target "$MIN_MACOS" \
      --app-icon AppIcon \
      --output-partial-info-plist "$ACTOOL_LD_TMP/partial-info.plist" \
      --output-format human-readable-text \
      --notices --warnings \
      "$XCASSETS_DIR" ${SYMBOL_CATALOGUE_ARG:+"$SYMBOL_CATALOGUE_ARG"} >"$ACTOOL_LD_TMP/actool.log" 2>&1 \
    && [ -f "$RESOURCES_DIR/Assets.car" ]; then
    echo "    actool compiled Assets.car — verifying light and dark actually render differently"
    VERIFY_SWIFT="$ICON_TMP/verify_appearance.swift"
    cat > "$VERIFY_SWIFT" << 'SWIFTEOF'
import AppKit
import CryptoKit
let appPath = CommandLine.arguments[1]
guard let bundle = Bundle(path: appPath), let image = bundle.image(forResource: "AppIcon") else {
    print("LOADFAIL"); exit(1)
}
func hash(_ appearanceName: NSAppearance.Name) -> String {
    var data: Data? = nil
    NSAppearance(named: appearanceName)!.performAsCurrentDrawingAppearance {
        let size = NSSize(width: 256, height: 256)
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 256, pixelsHigh: 256,
                                    bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                    colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        image.draw(in: NSRect(origin: .zero, size: size))
        NSGraphicsContext.restoreGraphicsState()
        data = rep.representation(using: .png, properties: [:])
    }
    guard let d = data else { return "NONE" }
    return SHA256.hash(data: d).map { String(format: "%02x", $0) }.joined()
}
print(hash(.aqua) == hash(.darkAqua) ? "IDENTICAL" : "DIFFERS")
SWIFTEOF
    VERIFY_RESULT="$(swift "$VERIFY_SWIFT" "$APP_BUNDLE" 2>/dev/null | tail -1)"
    if [ "$VERIFY_RESULT" = "DIFFERS" ]; then
      echo "    verified: light and dark render differently — using light/dark appearance-aware icon"
      ICON_MODE="lightdark"
    else
      echo "    verification result='$VERIFY_RESULT' (expected DIFFERS) — actool silently produced a non-functional appearance-aware icon on this toolchain; falling back to classic .icns"
      rm -f "$RESOURCES_DIR/Assets.car"
    fi
  else
    echo "    actool did not produce Assets.car for light/dark catalog — falling back to classic .icns (log below)"
    sed 's/^/    actool: /' "$ACTOOL_LD_TMP/actool.log" || true
  fi
fi

if [ "$ICON_MODE" = "icns" ]; then
  echo "==> Generating app icon (.icns fallback)"
  test -f "$ICON_SOURCE" || { echo "error: icon source not found at $ICON_SOURCE" >&2; exit 1; }
  ICONSET_DIR="$ICON_TMP/AppIcon.iconset"
  mkdir -p "$ICONSET_DIR"
  for s in 16 32 128 256 512; do d=$((s * 2)); sips -z "$s" "$s" "$ICON_SOURCE" --out "$ICONSET_DIR/icon_${s}x${s}.png" >/dev/null; sips -z "$d" "$d" "$ICON_SOURCE" --out "$ICONSET_DIR/icon_${s}x${s}@2x.png" >/dev/null; done
  iconutil -c icns "$ICONSET_DIR" -o "$RESOURCES_DIR/AppIcon.icns"
  test -f "$RESOURCES_DIR/AppIcon.icns" || { echo "error: AppIcon.icns not generated" >&2; exit 1; }
fi

# --- Info.plist -----------------------------------------------------------
echo "==> Writing Info.plist"
PLIST="$CONTENTS/Info.plist"
/usr/libexec/PlistBuddy -c "Clear dict" "$PLIST" >/dev/null 2>&1 || printf '%s' '<?xml version="1.0" encoding="UTF-8"?><!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd"><plist version="1.0"><dict></dict></plist>' > "$PLIST"
/usr/libexec/PlistBuddy -c "Add :CFBundleName string $APP_NAME" "$PLIST"
/usr/libexec/PlistBuddy -c "Add :CFBundleDisplayName string $APP_NAME" "$PLIST"
/usr/libexec/PlistBuddy -c "Add :CFBundleExecutable string $EXECUTABLE" "$PLIST"
/usr/libexec/PlistBuddy -c "Add :CFBundleIdentifier string $BUNDLE_ID" "$PLIST"
/usr/libexec/PlistBuddy -c "Add :CFBundlePackageType string APPL" "$PLIST"
/usr/libexec/PlistBuddy -c "Add :CFBundleInfoDictionaryVersion string 6.0" "$PLIST"
/usr/libexec/PlistBuddy -c "Add :CFBundleShortVersionString string $APP_VERSION" "$PLIST"
/usr/libexec/PlistBuddy -c "Add :CFBundleVersion string $BUILD_NUMBER" "$PLIST"
/usr/libexec/PlistBuddy -c "Add :LSMinimumSystemVersion string $MIN_MACOS" "$PLIST"
/usr/libexec/PlistBuddy -c "Add :NSHighResolutionCapable bool true" "$PLIST"
# Point the bundle at whichever icon the app-icon step above produced:
# CFBundleIconName for either compiled-Assets.car mode (actool convention —
# name matches the --app-icon value passed for that mode: the .icon bundle's
# basename for liquidglass, "AppIcon" for the light/dark appiconset),
# CFBundleIconFile for the classic single-image .icns fallback (basename
# without extension, per convention).
if [ "$ICON_MODE" = "liquidglass" ]; then
  /usr/libexec/PlistBuddy -c "Add :CFBundleIconName string $(basename "$ICON_BUNDLE_SRC" .icon)" "$PLIST"
elif [ "$ICON_MODE" = "lightdark" ]; then
  /usr/libexec/PlistBuddy -c "Add :CFBundleIconName string AppIcon" "$PLIST"
else
  /usr/libexec/PlistBuddy -c "Add :CFBundleIconFile string AppIcon" "$PLIST"
fi

# Symbols when NO icon tier compiled a catalogue (classic .icns mode writes a
# .icns file, not an Assets.car) — and the final verification either way.
if [ -d "$SYMBOL_CATALOGUE" ]; then
  if [ ! -f "$RESOURCES_DIR/Assets.car" ]; then
    echo "==> Compiling custom SF Symbols (icns icon mode: symbols-only catalogue)"
    # ONLY the `platforms:` line — a naive `.macOS(` match reads the comment
    # above it about AirPlayEngine's floor and yields the wrong number
    # (caught 2026-09-04: 14.0 against the real 14.2).
    symbol_min_macos="$(grep -m1 'platforms:' "$REPO_ROOT/AudioutCore/Package.swift" \
      | sed -n 's/.*\.macOS("\([0-9.]*\)").*/\1/p;s/.*\.macOS(\.v\([0-9]*\)).*/\1.0/p')"
    [ -n "$symbol_min_macos" ] || { echo "FATAL: no macOS floor in Package.swift" >&2; exit 1; }
    xcrun actool "$SYMBOL_CATALOGUE" \
      --compile "$RESOURCES_DIR" \
      --platform macosx \
      --minimum-deployment-target "$symbol_min_macos" \
      --output-format human-readable-text >/dev/null
  fi
  [ -f "$RESOURCES_DIR/Assets.car" ] || {
    echo "FATAL: no Assets.car produced, custom symbols cannot ship" >&2; exit 1; }
  # Verify against the FINAL file — the bug this section exists to prevent was
  # a check that passed against an intermediate Assets.car a later tier replaced.
  # Read the catalogue ONCE, then match in the shell. Piping assetutil into
  # `grep -q` makes this check fail at random: grep exits on its first hit,
  # assetutil dies of SIGPIPE, and `set -o pipefail` reports the pipeline as
  # failed — so a symbol that IS present is declared missing, depending only
  # on whether assetutil had finished writing. It refused two good builds
  # before the cause was found (2026-09-05).
  ASSET_INFO="$(xcrun assetutil --info "$RESOURCES_DIR/Assets.car" 2>/dev/null || true)"
  for symbolset in "$SYMBOL_CATALOGUE"/*.symbolset; do
    [ -e "$symbolset" ] || continue
    name="$(basename "$symbolset" .symbolset)"
    case "$ASSET_INFO" in
      *"$name"*) ;;
      *) echo "FATAL: symbol '$name' missing from the final Assets.car" >&2; exit 1 ;;
    esac
  done
  echo "    custom SF Symbols verified in the final Assets.car"
fi

# The text macOS shows INSIDE the system-audio permission dialog. Without this
# key the prompt is a bare "wants to record" ask with no reason attached — and
# the permission lives in the "Screen & System Audio Recording" bucket, so the
# user sees this app listed next to actual screen recorders. Their mental model
# is "send my audio elsewhere", not "record me": say so, in their words, and say
# what we DON'T do. (The Phase 0 `audiocap` spike carried an equivalent string —
# see dev/audiocap/Sources/audiocap/Info.plist — which was lost in the port to
# the real .app bundle. Capture only ever runs while streaming to a speaker; see
# NativeBackend's capture gate.)
#
# plutil, NOT PlistBuddy, for this one key: PlistBuddy re-parses its own -c
# argument, so an apostrophe in the prose ("your Mac's audio") dies with
# "Parse Error: Unclosed Quotes" — AND EXITS 0, silently shipping a bundle with
# no usage string, which is invisible until a user meets a bare "wants to
# record" prompt. plutil takes the value as a real argv element, so ordinary
# English punctuation is safe. Don't "simplify" this back to PlistBuddy.
plutil -insert NSAudioCaptureUsageDescription -string "$AUDIO_CAPTURE_USAGE" "$PLIST"
# Assert it actually landed: this key failing silently is the exact bug above,
# and a missing permission rationale is not something to discover in the wild.
plutil -extract NSAudioCaptureUsageDescription raw -o - "$PLIST" >/dev/null || { echo "ERROR: NSAudioCaptureUsageDescription missing from Info.plist" >&2; exit 1; }

# Copyright + licence, shown in Finder's Get Info. plutil, not PlistBuddy, for
# the same reason as the string above: the value carries punctuation (©, a
# period-separated licence clause) that PlistBuddy re-parses and then exits 0 on.
plutil -insert NSHumanReadableCopyright -string "$HUMAN_COPYRIGHT" "$PLIST"
plutil -extract NSHumanReadableCopyright raw -o - "$PLIST" >/dev/null || { echo "ERROR: NSHumanReadableCopyright missing from Info.plist" >&2; exit 1; }

# Local Network: the app browses Bonjour to discover AirPlay speakers, which macOS
# gates behind the Local Network permission (a separate prompt from audio). Two
# keys are needed and BOTH must be present or discovery silently finds nothing:
#   NSLocalNetworkUsageDescription — the prompt's rationale (same plutil-not-
#     PlistBuddy reasoning as above: the prose has apostrophes).
#   NSBonjourServices — the service types we're allowed to use; without it the
#     operation is blocked even with the usage string. These MUST match every
#     type the app touches: _airplay._tcp for AirPlay 2 and _raop._tcp for AP1
#     (NativeDiscovery browses), _googlecast._tcp for Cast receivers
#     (CastDeviceEnumerator), the type CompanionServer ADVERTISES
#     (_audiout._tcp), and _audiout-pf._tcp — the service setup publishes
#     and then browses for on this same Mac to PROVE the permission was granted
#     (LocalNetworkPrimer's self-discovery). Leave that last one out and the
#     self-browse is silently blocked, so setup can never confirm a grant on a
#     network with no speaker switched on. That name is SHORT on purpose:
#     Bonjour caps a service name at 15 characters, and the longer
#     _audiout-preflight._tcp was rejected outright (BadParam), which is
#     exactly as invisible as leaving it out. Keep it in step with
#     LocalNetworkPrimer.selfServiceType.
#
#     _audiout._tcp is here because ADVERTISING is gated too, not just
#     browsing. An earlier research note claimed NSBonjourServices covered
#     browsing only, so a service the Mac merely advertises needed no entry.
#     That is WRONG on macOS 15+: proven live 2026-07-27, where NWListener
#     came up, logged success, and then failed asynchronously with
#     `-65555: NoAuth` (kDNSServiceErr_NoAuth) — no socket, no advertisement,
#     and nothing surfaced in the UI. Adding the type here fixes it.
plutil -insert NSLocalNetworkUsageDescription -string "$LOCAL_NETWORK_USAGE" "$PLIST"
plutil -insert NSBonjourServices -array "$PLIST"
plutil -insert NSBonjourServices.0 -string "_airplay._tcp" "$PLIST"
plutil -insert NSBonjourServices.1 -string "_raop._tcp" "$PLIST"
plutil -insert NSBonjourServices.2 -string "_audiout._tcp" "$PLIST"
#     _dacp._tcp is DACPServer's advertisement — the channel a speaker uses to
#     report ITS OWN volume change back to us (turn the knob on a Sonos). Found
#     failing `-65555: NoAuth` on every launch during the 2026-07-27 companion
#     live gate: a PRE-EXISTING bug in the shipping app, same root cause, not
#     introduced by the companion work. Without this entry speaker-initiated
#     volume never reaches the Mac and nothing reports why.
plutil -insert NSBonjourServices.3 -string "_dacp._tcp" "$PLIST"
plutil -insert NSBonjourServices.4 -string "_audiout-pf._tcp" "$PLIST"
plutil -insert NSBonjourServices.5 -string "_googlecast._tcp" "$PLIST"
plutil -extract NSLocalNetworkUsageDescription raw -o - "$PLIST" >/dev/null || { echo "ERROR: NSLocalNetworkUsageDescription missing from Info.plist" >&2; exit 1; }
plutil -extract NSBonjourServices.0 raw -o - "$PLIST" >/dev/null || { echo "ERROR: NSBonjourServices missing from Info.plist" >&2; exit 1; }
plutil -extract NSBonjourServices.2 raw -o - "$PLIST" >/dev/null || { echo "ERROR: NSBonjourServices is missing _audiout._tcp — the companion server cannot advertise without it (fails -65555 NoAuth)" >&2; exit 1; }
plutil -extract NSBonjourServices.4 raw -o - "$PLIST" >/dev/null || { echo "ERROR: NSBonjourServices is missing the setup self-discovery type — setup could not prove a Local Network grant" >&2; exit 1; }
plutil -extract NSBonjourServices.5 raw -o - "$PLIST" >/dev/null || { echo "ERROR: NSBonjourServices is missing _googlecast._tcp — Cast discovery would be silently blocked" >&2; exit 1; }

# Bluetooth (BT-CONNECT): reconnecting an already-paired speaker touches
# IOBluetooth, which macOS gates behind the Bluetooth TCC prompt — and a
# process WITHOUT this usage string is KILLED on its first touch (SIGABRT, no
# prompt, no error; live-verified 2026-08-07, dev/notes/bt-spike-findings-
# 2026-08-07.md). So this key is a hard requirement, not a nicety — hence the
# same plutil-plus-assert treatment as the audio-capture string above.
plutil -insert NSBluetoothAlwaysUsageDescription -string "$BLUETOOTH_USAGE" "$PLIST"
plutil -extract NSBluetoothAlwaysUsageDescription raw -o - "$PLIST" >/dev/null || { echo "ERROR: NSBluetoothAlwaysUsageDescription missing from Info.plist" >&2; exit 1; }

# Microphone (roadmap 064): the alignment wizard's mic-probe measurement
# records the BUILT-IN mic for a few seconds. A separate TCC bucket from
# System Audio Recording above — same plutil-plus-assert treatment, same
# reason (a silently missing rationale is a bare "wants to record" prompt,
# or on this key a capture that delivers only zeros).
plutil -insert NSMicrophoneUsageDescription -string "$MICROPHONE_USAGE" "$PLIST"
plutil -extract NSMicrophoneUsageDescription raw -o - "$PLIST" >/dev/null || { echo "ERROR: NSMicrophoneUsageDescription missing from Info.plist" >&2; exit 1; }

# --- audiout:// URL scheme (release builds only) ----------------------------
# The purchase flow's return path: the thanks page links
# `audiout://register?key=<key>`, LaunchServices hands that to the app as a
# kAEGetURL Apple Event, and Settings ▸ General opens the license sheet on the
# key (`AppDelegate.handleGetURLEvent`). Without this key LaunchServices has no
# claim on the scheme and the link does nothing at all — silently — so it gets
# the same plutil-plus-assert treatment as the usage strings above.
#
# Gated on AUDIOUT_LICENSE_URL, like the license keys below: LaunchServices
# hands `audiout://` to whichever bundle claimed it, so a throwaway test build
# that claims the scheme can capture a REAL purchase link — and it has no
# license server to register the key against anyway.
if [ -n "${AUDIOUT_LICENSE_URL:-}" ]; then
  echo "==> Registering the audiout:// URL scheme"
  plutil -insert CFBundleURLTypes -array "$PLIST"
  plutil -insert CFBundleURLTypes.0 -dictionary "$PLIST"
  plutil -insert CFBundleURLTypes.0.CFBundleURLName -string "$BUNDLE_ID" "$PLIST"
  plutil -insert CFBundleURLTypes.0.CFBundleURLSchemes -array "$PLIST"
  plutil -insert CFBundleURLTypes.0.CFBundleURLSchemes.0 -string "audiout" "$PLIST"
  plutil -extract CFBundleURLTypes.0.CFBundleURLSchemes.0 raw -o - "$PLIST" >/dev/null || { echo "ERROR: CFBundleURLTypes is missing the audiout:// scheme — the purchase return link would silently do nothing" >&2; exit 1; }
else
  echo "==> Skipping the audiout:// URL scheme (set AUDIOUT_LICENSE_URL for a build that handles purchase return links)"
fi

# --- License server + buy page (release builds only) ------------------------
# AUDIOUT_LICENSE_URL is the base URL of the license server (the Worker in
# ~/Projects/Audiout License Server). Its presence is the whole switch for the
# app's soft license check: with it the app validates the stored key, checks in,
# and can show the unregistered note; without it — a build run from source — it
# does none of those. AUDIOUT_BUY_URL is where "Buy Audiout…" sends the
# user; absent, every buy affordance stays hidden.
#
# Independent of the Sparkle pair below, EXCEPT that a license server already
# knows where its own appcast lives, so it supplies the feed URL when one wasn't
# given explicitly. The SPARKLE_ED_PUBLIC_KEY requirement still applies to that
# derived feed — an unverified update channel is never worth the convenience.
if [ -n "${AUDIOUT_LICENSE_URL:-}" ]; then
  echo "==> Writing AudioutLicenseServerURL ($AUDIOUT_LICENSE_URL)"
  plutil -insert AudioutLicenseServerURL -string "$AUDIOUT_LICENSE_URL" "$PLIST"
  plutil -extract AudioutLicenseServerURL raw -o - "$PLIST" >/dev/null || { echo "ERROR: AudioutLicenseServerURL missing from Info.plist" >&2; exit 1; }
  if [ -z "${SPARKLE_FEED_URL:-}" ]; then
    SPARKLE_FEED_URL="$AUDIOUT_LICENSE_URL/appcast.xml"
    echo "==> Defaulting SPARKLE_FEED_URL to the license server's appcast ($SPARKLE_FEED_URL)"
  fi
else
  echo "==> Skipping AudioutLicenseServerURL (set AUDIOUT_LICENSE_URL for a build that checks its license)"
fi

if [ -n "${AUDIOUT_BUY_URL:-}" ]; then
  echo "==> Writing AudioutBuyURL ($AUDIOUT_BUY_URL)"
  plutil -insert AudioutBuyURL -string "$AUDIOUT_BUY_URL" "$PLIST"
  plutil -extract AudioutBuyURL raw -o - "$PLIST" >/dev/null || { echo "ERROR: AudioutBuyURL missing from Info.plist" >&2; exit 1; }
else
  echo "==> Skipping AudioutBuyURL (set AUDIOUT_BUY_URL to offer a purchase link)"
fi

# --- Sparkle in-app updates (release builds only) ---------------------------
# Set BOTH SPARKLE_FEED_URL and SPARKLE_ED_PUBLIC_KEY to build an updating
# release; set neither for a dev/handover build, which then gets no updater at
# all (AppDelegate creates SPUStandardUpdaterController only when SUFeedURL is
# present, and Settings hides "Check for Updates…" when it didn't).
#
# One without the other is refused rather than defaulted: a feed with no key
# means Sparkle downloads updates it cannot verify, and a key with no feed
# means an updater that can never find anything. Both are silent at build time
# and only surface in a shipped app.
if [ -n "${SPARKLE_FEED_URL:-}" ] || [ -n "${SPARKLE_ED_PUBLIC_KEY:-}" ]; then
  [ -n "${SPARKLE_FEED_URL:-}" ] || { echo "ERROR: SPARKLE_ED_PUBLIC_KEY is set but SPARKLE_FEED_URL is not — an EdDSA key with no appcast is an updater that can never check" >&2; exit 1; }
  [ -n "${SPARKLE_ED_PUBLIC_KEY:-}" ] || { echo "ERROR: SPARKLE_FEED_URL is set but SPARKLE_ED_PUBLIC_KEY is not — an appcast with no EdDSA key means updates are installed unverified" >&2; exit 1; }
  echo "==> Writing Sparkle appcast keys (SUFeedURL, SUPublicEDKey)"
  plutil -insert SUFeedURL -string "$SPARKLE_FEED_URL" "$PLIST"
  plutil -insert SUPublicEDKey -string "$SPARKLE_ED_PUBLIC_KEY" "$PLIST"
  plutil -extract SUFeedURL raw -o - "$PLIST" >/dev/null || { echo "ERROR: SUFeedURL missing from Info.plist" >&2; exit 1; }
  plutil -extract SUPublicEDKey raw -o - "$PLIST" >/dev/null || { echo "ERROR: SUPublicEDKey missing from Info.plist" >&2; exit 1; }
  # Check daily without first asking permission, and download in the
  # background; Sparkle installs a downloaded update when the app quits.
  # AppDelegate's `willInstallUpdateOnQuit` asks the user to restart now or
  # later. A user who already answered Sparkle's own "check automatically?"
  # question keeps that answer: these are defaults, and the stored choice wins.
  plutil -insert SUEnableAutomaticChecks -bool YES "$PLIST"
  plutil -insert SUAutomaticallyUpdate -bool YES "$PLIST"
else
  echo "==> Skipping Sparkle appcast keys (set SPARKLE_FEED_URL + SPARKLE_ED_PUBLIC_KEY for an updating release build)"
fi

# --- LSEnvironment: release runtime defaults --------------------------------
# Environment variables LaunchServices injects when the app is launched by
# double-click / `open` (a bundled build), so the release default lives HERE
# rather than baked into the Swift, keeping dev overrides intact: a developer who
# runs the raw Mach-O directly does NOT go through LaunchServices, so LSEnvironment
# is NOT applied and the shell's own env wins (and `swift run`/tests never read
# Info.plist at all).
#
# PostHog must be present in a bundled release because double-clicked apps do not
# inherit the build shell's environment. CI supplies these values directly; local
# release builds may use the wizard-managed root .env; anything else gets the
# production defaults below.
#
# .env is gitignored, so a fresh `git worktree` never has one — only the
# primary checkout does. Every worktree shares that one repository, so the
# primary checkout is always findable from `--git-common-dir` (a worktree's is
# `<primary>/.git`; the primary's own is `.git` itself, whose parent is
# already $REPO_ROOT, so this is a no-op there). Missing this made the script
# exit here, before the codesign step, leaving a half-built `.app` that looked
# present and even launched but carried none of the entitlements below — see
# dev/notes/make-app-worktree-env-gap.md.
ENV_FILE="$REPO_ROOT/.env"
if [ ! -f "$ENV_FILE" ]; then
  PRIMARY_ROOT="$(cd "$(git -C "$REPO_ROOT" rev-parse --path-format=absolute --git-common-dir)/.." && pwd)"
  if [ -f "$PRIMARY_ROOT/.env" ] && [ "$PRIMARY_ROOT" != "$REPO_ROOT" ]; then
    echo "==> No .env in this worktree — using the primary checkout's ($PRIMARY_ROOT/.env)"
    ENV_FILE="$PRIMARY_ROOT/.env"
  fi
fi
if [ -f "$ENV_FILE" ]; then
  set -a
  . "$ENV_FILE"
  set +a
fi
# No .env and nothing exported (a plain checkout of the public repository):
# fall back to the production project. A PostHog project token is a write-only
# public key, the same thing every website ships in its page source, so it can
# live here — and it means a copy built straight from GitHub reports usage like
# a shipped one. The app stamps such copies `distribution: source` (it keys off
# the code signature, not this value). Delete the two lines to build a copy that
# never reports; the in-app Settings switch turns it off at runtime.
: "${POSTHOG_PROJECT_TOKEN:=phc_pC3ZshhGY9nzyvaUgUsxpvNYSYgfrQa8iwV2npeydU7P}"
: "${POSTHOG_HOST:=https://eu.i.posthog.com}"
#
#   AIRPLAY_BACKEND=native — a double-clicked release MUST drive real speakers.
#     BackendKind.resolved() already defaults to `.native` in code (mock is
#     opt-in only), so this is belt-and-suspenders: it makes the release intent
#     explicit AND is robust if the code default ever changes. (It also can't be
#     relied on ALONE — a shared-bundle-id LaunchServices collision can launch
#     this binary while resolving LSEnvironment from a different registration, so
#     the native code default is what actually guarantees real audio.) Override
#     in dev with `AIRPLAY_BACKEND=mock <binary>` (direct exec ignores
#     LSEnvironment) or by running via SwiftPM.
echo "==> Writing LSEnvironment (release backend default)"
plutil -insert LSEnvironment -dictionary "$PLIST"
plutil -insert LSEnvironment.AIRPLAY_BACKEND -string "native" "$PLIST"
plutil -insert LSEnvironment.POSTHOG_PROJECT_TOKEN -string "$POSTHOG_PROJECT_TOKEN" "$PLIST"
plutil -insert LSEnvironment.POSTHOG_HOST -string "$POSTHOG_HOST" "$PLIST"
plutil -extract LSEnvironment.AIRPLAY_BACKEND raw -o - "$PLIST" >/dev/null || { echo "ERROR: LSEnvironment.AIRPLAY_BACKEND missing from Info.plist — release builds must pin the native backend explicitly (belt-and-suspenders over the native code default)" >&2; exit 1; }
plutil -extract LSEnvironment.POSTHOG_PROJECT_TOKEN raw -o - "$PLIST" >/dev/null || { echo "ERROR: POSTHOG_PROJECT_TOKEN missing from Info.plist" >&2; exit 1; }
plutil -extract LSEnvironment.POSTHOG_HOST raw -o - "$PLIST" >/dev/null || { echo "ERROR: POSTHOG_HOST missing from Info.plist" >&2; exit 1; }

# Opt-in dev diagnostics, baked into LSEnvironment so an `open`-launched bundle
# still sees them: an `open`ed app does NOT inherit the shell env, and it MUST be
# launched via `open` (not the raw binary) for a correct TCC identity — so these
# can't be passed on the command line. Only written when set at build time, so a
# normal release carries none of them.
#   AUDIOUT_STATUS_LABEL — tags the menu-bar item so side-by-side dev builds
#     (which share the bundle id, hence collide in LaunchServices) are visually
#     distinguishable; see the multiple-app-copies-collide hazard.
#   AIRPLAYENGINE_LOG_FILE / _LEVEL — append engine + DACP diagnostics to a file
#     an `open`-launched session (stderr/os_log swallowed) can still be read from.
#   AUDIOUT_TCC_DIAG — starts `TCCBucketDiagnostic`'s once-per-second raw
#     TCC-bucket poll (T1); needed here for the same reason as the others — an
#     `open`ed bundle never sees the shell's env.
#   AIRPLAY_AUDIO_DIAG — `AudioDiag`'s coreaudiod-object event log + live-handle
#     counters, written to the file this names.
#   AIRPLAY_DEBUG_LATENCY — enables the engine's `WriteLatencyProbe`
#     (pts-freshness stats on the write path).
#
# A dev BUNDLE_ID without AUDIOUT_STATUS_LABEL gets one defaulted here (owner
# rule, 2026-07-29): an unlabeled dev build is visually indistinguishable from
# the live menu-bar app. APP_NAME override wins, else the BUNDLE_ID suffix.
if [ "$BUNDLE_ID" != "com.audiout.Audiout" ] && [ -z "${AUDIOUT_STATUS_LABEL:-}" ]; then
  if [ "$APP_NAME" != "Audiout" ]; then AUDIOUT_STATUS_LABEL="$APP_NAME"; else AUDIOUT_STATUS_LABEL="${BUNDLE_ID##*.}"; fi
  echo "==> AUDIOUT_STATUS_LABEL unset with dev BUNDLE_ID — defaulting to \"$AUDIOUT_STATUS_LABEL\""
fi
for diag in AUDIOUT_STATUS_LABEL AIRPLAYENGINE_LOG_FILE AIRPLAYENGINE_LOG_LEVEL AUDIOUT_TCC_DIAG \
            AIRPLAY_AUDIO_DIAG AIRPLAY_DEBUG_LATENCY; do
  eval "val=\${$diag:-}"
  if [ -n "$val" ]; then
    plutil -insert "LSEnvironment.$diag" -string "$val" "$PLIST"
    echo "==> LSEnvironment.$diag = $val (dev diagnostic)"
  fi
done

# --- Bundle content gate ----------------------------------------------------
# Every file that belongs in the .app is now in place and NOTHING has been
# signed yet — the last moment where a bundle can still be refused without
# having handed it this build's Developer ID identity. A signature is the point
# of no return: an unwanted file inside a signed bundle is a trusted,
# distributable artifact, so the gate runs here rather than after the codesign
# block below.
#
# WHY IT EXISTS (2026-09-05): a dev performance watchdog — a `perfwatch.sh` and
# a `com.audiouter.perfwatch` LaunchAgent — was found running on the owner's
# Mac for 6 days 22 hours, written there directly by some earlier dev session
# and never present in this repo. Nothing at build time would have stopped that
# same session from putting it inside the shipped bundle instead. Now something
# does. The checks and the reasoning are in scripts/verify-bundle.sh.
"$SCRIPT_DIR/verify-bundle.sh" "$APP_BUNDLE" "$HELPER_LABEL"

# --- Strip extended attributes ---------------------------------------------
# codesign refuses to sign anything carrying AppleDouble/resource-fork-style
# metadata ("resource fork, Finder information, or similar detritus not
# allowed") — e.g. a legacy FinderInfo custom-icon flag or an iCloud-sync
# attribute picked up by one of the icon assets (SVGs/PNGs) or the built
# .icns/Assets.car. Observed when building from a repo checkout under
# ~/Documents, which iCloud Drive commonly syncs and tags. `xattr -cr` strips
# extended attributes recursively across the whole bundle; harmless when
# there's nothing to strip.
#
# xattr -cr alone was NOT enough on an actual iCloud-synced checkout: the
# codesign error persisted even after it ran. That's because an AppleDouble
# sidecar (a literal hidden `._name` file living NEXT TO `name`, or a stray
# `.DS_Store`) is a separate file, not an extended attribute on an existing
# one — xattr has nothing to strip it of. Delete those outright too.
echo "==> Stripping extended attributes from bundle"
xattr -cr "$APP_BUNDLE"
find "$APP_BUNDLE" \( -name '._*' -o -name '.DS_Store' \) -delete

# --- Codesign (Developer ID when available, else ad-hoc; HARDENED RUNTIME) --
# Signs with $CODESIGN_IDENTITY, resolved up in Config: a Developer ID
# Application identity when the keychain has one (the release path — a real Team
# ID lets the SMAppService daemon register, and the build is Gatekeeper-
# acceptable + notarization-ready), else ad-hoc ("-") for a local/CI build.
# Notarization is a SEPARATE, later step (submit the signed .app to Apple's
# notary service); this script signs only.
#
# `--options runtime` (hardened runtime) is a SECURITY REQUIREMENT, not just a
# distribution one: this app holds the "System Audio Recording" TCC grant, and
# without the hardened runtime a local attacker could `DYLD_INSERT_LIBRARIES` a
# dylib into the process and inherit that grant. The hardened runtime makes dyld
# ignore DYLD_* env vars, closing that vector — as long as we withhold the
# allow-dyld-environment-variables entitlement (we do). Library validation is
# deliberately DISABLED in scripts/Audiout.entitlements even though bundled
# dylibs are re-signed here (inside-out): ad-hoc signatures have no Team ID, so
# library validation would reject them. Developer ID would allow re-enabling it.
# The DYLD_INSERT protection does NOT depend on library validation.
#
# NOT `--deep`: it is deprecated by Apple and signs nested code with the wrong
# (inherited) options. When AUDIOUT_BUNDLE_DYLIBS=1 the bundle now has ~20
# Mach-Os (main executable + every Homebrew dylib bundle-dylibs.sh copied into
# Contents/Frameworks) — so sign them explicitly INSIDE-OUT before this line,
# same rule this comment has always stated, now actually exercised.
#
# WHY ORDER MATTERS: `codesign --verify --strict` on the outer .app bundle
# checks the bundle's own signature AND that any nested code it embeds is
# itself validly signed. install_name_tool (in bundle-dylibs.sh) rewrote each
# dylib's LC_ID_DYLIB and every referencing load command — that invalidates
# whatever signature the dylib had from Homebrew, so each one must be
# (re-)signed before the outer bundle is signed. Sign the outer bundle first
# and `--verify --strict` fails (or, worse, silently ignores unsigned nested
# code depending on codesign version) — sign inside-out and it can't.
if [ -d "$CONTENTS/Frameworks" ] && [ -n "$(ls -A "$CONTENTS/Frameworks" 2>/dev/null)" ]; then
  echo "==> Codesigning bundled dylibs in Contents/Frameworks (identity: $CODESIGN_IDENTITY, inside-out, before the app)"
  # --options runtime for consistency with the hardened-runtime posture below;
  # these are library code, not the entitled executable, so no --entitlements
  # here — only the main executable needs the audio-capture / local-network /
  # disable-library-validation entitlements.
  find "$CONTENTS/Frameworks" -name '*.dylib' -print0 | while IFS= read -r -d '' dylib; do
    echo "    signing $(basename "$dylib")"
    codesign --force $TIMESTAMP_FLAG --options runtime --sign "$CODESIGN_IDENTITY" "$dylib"
  done
fi

# Sparkle.framework carries its OWN nested code — two XPC service bundles, the
# Updater.app progress UI and the Autoupdate installer helper — each of which
# is a separate signable unit that the outer app's `--verify --deep --strict`
# will inspect. Sparkle ships it pre-signed by the Sparkle project, but that
# signature is not ours: notarization requires every Mach-O in the bundle to
# carry this build's identity, so re-sign the lot with --force, innermost
# first (XPC services and helpers before the framework version that contains
# them) for the same reason the dylibs above are signed before the app.
#
# The framework's VERSION directory is what gets signed, not the top-level
# Sparkle.framework path: this is a versioned (Versions/B + Versions/Current)
# framework, where the signature belongs inside the version being signed.
#
# No --entitlements, same rule as the dylibs and helpers: only the main
# executable is entitled.
SPARKLE_VERSION_DIR="$CONTENTS/Frameworks/Sparkle.framework/Versions/B"
if [ -d "$SPARKLE_VERSION_DIR" ]; then
  echo "==> Codesigning Sparkle.framework (identity: $CODESIGN_IDENTITY, inside-out, before the app)"
  for nested in "$SPARKLE_VERSION_DIR/XPCServices/Downloader.xpc" \
                "$SPARKLE_VERSION_DIR/XPCServices/Installer.xpc" \
                "$SPARKLE_VERSION_DIR/Updater.app" \
                "$SPARKLE_VERSION_DIR/Autoupdate"; do
    test -e "$nested" || { echo "ERROR: expected Sparkle component missing: $nested" >&2; exit 1; }
    echo "    signing $(basename "$nested")"
    codesign --force $TIMESTAMP_FLAG --options runtime --sign "$CODESIGN_IDENTITY" "$nested"
  done
  echo "    signing Sparkle.framework/Versions/B"
  codesign --force $TIMESTAMP_FLAG --options runtime --sign "$CODESIGN_IDENTITY" "$SPARKLE_VERSION_DIR"
fi
# ptp-helper is a second Mach-O living directly in Contents/MacOS (not nested
# inside a Frameworks/Plugins bundle), so `codesign --deep` on the outer app
# would NOT reach it (--deep only recurses into nested bundles) — sign it
# explicitly here, inside-out, same rule as the Frameworks dylibs above and
# same reason ("WHY ORDER MATTERS" comment above still applies verbatim: this
# binary was copied after its own build, no re-signing-invalidation risk here,
# but the outer app's --verify --strict still expects everything under
# Contents to already carry a valid signature by the time IT is signed).
#
# No --entitlements: this is a plain root PTP/UDP daemon launched by launchd,
# not sandboxed, holds no TCC grant (no audio capture, no Bonjour/network-client
# API) and needs no keychain/JIT/etc access — the app's audio-capture and
# local-network entitlements are scoped to the main executable only. Confirmed
# by reading AirPlayEngine/Sources/ptp-helper/main.c: it only calls
# airptp_daemon_bind/airptp_daemon_start/airptp_end plus libc signal/socket
# calls. Do not add entitlements to this binary speculatively.
#
# --identifier "$HELPER_LABEL", explicitly: without it codesign takes the
# Identifier from the embedded __info_plist's CFBundleIdentifier, which the
# render step above already set to the same string — so for a correct build
# this changes nothing, and for a broken render it makes the disagreement fail
# the post-sign assert below instead of shipping a daemon whose signing
# identity names a different label than its launchd plist.
echo "==> Codesigning ptp-helper (identity: $CODESIGN_IDENTITY, inside-out, before the app)"
codesign --force $TIMESTAMP_FLAG --options runtime --identifier "$HELPER_LABEL" --sign "$CODESIGN_IDENTITY" "$MACOS_DIR/$HELPER_EXECUTABLE"
codesign --verify --strict "$MACOS_DIR/$HELPER_EXECUTABLE"
SIGNED_HELPER_ID="$(codesign --display --verbose=2 "$MACOS_DIR/$HELPER_EXECUTABLE" 2>&1 | sed -n 's/^Identifier=//p' || true)"
[ "$SIGNED_HELPER_ID" = "$HELPER_LABEL" ] || { echo "ERROR: ptp-helper signed as Identifier '$SIGNED_HELPER_ID', expected the launchd label '$HELPER_LABEL'" >&2; exit 1; }

# tcc-probe is the same shape as ptp-helper above: a second Mach-O directly in
# Contents/MacOS, so --deep on the outer app wouldn't reach it either — sign it
# here, inside-out, same reason. No --entitlements: it only calls the private
# read-only TCCAccessPreflight (see Sources/tcc-probe/main.swift) — no audio
# capture, no network, no keychain/JIT access — so, same as ptp-helper, it gets
# no entitlements of its own; the app's audio-capture/local-network entitlements
# stay scoped to the main executable only.
echo "==> Codesigning tcc-probe (identity: $CODESIGN_IDENTITY, inside-out, before the app)"
codesign --force $TIMESTAMP_FLAG --options runtime --sign "$CODESIGN_IDENTITY" "$MACOS_DIR/$TCC_PROBE_EXECUTABLE"
codesign --verify --strict "$MACOS_DIR/$TCC_PROBE_EXECUTABLE"

echo "==> Codesigning app (identity: $CODESIGN_IDENTITY, hardened runtime)"
ENTITLEMENTS="$SCRIPT_DIR/Audiout.entitlements"
test -f "$ENTITLEMENTS" || { echo "error: entitlements file not found at $ENTITLEMENTS" >&2; exit 1; }
codesign --force $TIMESTAMP_FLAG --options runtime --entitlements "$ENTITLEMENTS" --sign "$CODESIGN_IDENTITY" "$APP_BUNDLE"
codesign --verify --strict --verbose "$APP_BUNDLE"
# Assert the hardened runtime actually got applied — a signature silently missing
# the runtime flag would reopen the injection surface above. Capture first, then
# grep: piping straight into `grep -q` makes grep close the pipe early, codesign
# takes SIGPIPE, and `set -o pipefail` would flag that as a spurious failure.
SIG_INFO="$(codesign --display --verbose=2 "$APP_BUNDLE" 2>&1 || true)"
printf '%s\n' "$SIG_INFO" | grep -Eq 'flags=0x[0-9a-f]+\([^)]*runtime' || { echo "ERROR: hardened runtime flag not set on signature" >&2; exit 1; }
# The ptp-helper peer requirement above was rendered from CODESIGN_IDENTITY's
# Team ID; prove the app's actual signature carries that same Team ID, or the
# app would never satisfy its own helper's requirement.
if [ "$CODESIGN_IDENTITY" != "-" ]; then
  printf '%s\n' "$SIG_INFO" | grep -q "TeamIdentifier=$TEAM_ID" || { echo "ERROR: app signature does not carry TeamIdentifier=$TEAM_ID (ptp-helper peer requirement would never match)" >&2; exit 1; }
fi
# Assert the entitlements actually EMBEDDED. codesign exits 0 even when AMFI
# rejects a malformed entitlements plist (it just drops them), which would ship a
# hardened-runtime app with library validation still ON — and that app cannot
# load its Homebrew dylibs, so it would crash at launch. Verify the load-bearing
# key is present rather than trusting codesign's exit code.
EMBEDDED_ENTS="$(codesign -d --entitlements - "$APP_BUNDLE" 2>/dev/null || true)"
printf '%s' "$EMBEDDED_ENTS" | grep -q 'com.apple.security.cs.disable-library-validation' || { echo "ERROR: entitlements did not embed (AMFI likely rejected the plist) — app would fail to load Homebrew dylibs" >&2; exit 1; }

# Final nested-code check. `--verify --strict` above only checked the OUTER
# bundle's own signature; it does not recurse into Contents/Frameworks. Run a
# --deep verify now to prove every nested Mach-O (all the bundled dylibs, when
# present) is validly signed too — this is read-only VERIFICATION, which is
# fine; the `--deep` ban above is specifically about SIGNING with --deep
# (wrong inherited options), not about verifying with it. If this fails, the
# inside-out signing above didn't actually cover something nested.
echo "==> Verifying nested code (deep verify)"
codesign --verify --strict --verbose=4 "$APP_BUNDLE" || { echo "ERROR: codesign --verify --strict failed on $APP_BUNDLE" >&2; exit 1; }
codesign --verify --deep --strict "$APP_BUNDLE" || { echo "ERROR: codesign --verify --deep --strict failed — some nested Mach-O (likely a dylib in Contents/Frameworks) is unsigned or invalidly signed" >&2; exit 1; }

# ptp-helper isn't nested code (§ above), so the --deep verify above never looked
# at it — assert its bundled artifacts directly instead of trusting the copy step.
test -x "$MACOS_DIR/$HELPER_EXECUTABLE" || { echo "ERROR: $MACOS_DIR/$HELPER_EXECUTABLE missing after assembly" >&2; exit 1; }
test -f "$LAUNCH_DAEMONS_DIR/$HELPER_LABEL.plist" || { echo "ERROR: $LAUNCH_DAEMONS_DIR/$HELPER_LABEL.plist missing after assembly" >&2; exit 1; }
codesign --verify --strict "$MACOS_DIR/$HELPER_EXECUTABLE" || { echo "ERROR: codesign --verify --strict failed on ptp-helper" >&2; exit 1; }

# tcc-probe is the same shape (not nested code, so --deep never looked at it either).
test -x "$MACOS_DIR/$TCC_PROBE_EXECUTABLE" || { echo "ERROR: $MACOS_DIR/$TCC_PROBE_EXECUTABLE missing after assembly" >&2; exit 1; }
codesign --verify --strict "$MACOS_DIR/$TCC_PROBE_EXECUTABLE" || { echo "ERROR: codesign --verify --strict failed on tcc-probe" >&2; exit 1; }

echo "==> Done: $APP_BUNDLE"
