# Audiout

## Purpose

A native AppKit macOS app for sending system audio to several AirPlay 2 speakers
at once — per-device volume, mute, saved groups, per-app routing, multi-room
sync. [docs/SPEC.md](docs/SPEC.md) is the source of truth for *what* to build; this file
orients an agent to where things live and the rules that apply everywhere.

## What belongs in an AGENTS.md (HARD RULE)

An AGENTS.md tells an agent what the **code cannot**, before it edits that
folder. It is not a summary of the code.

**The test, applied to every line: would this become wrong if someone changed the
code without thinking about docs?** If yes, it does not belong. Document intent,
constraints and traps — never implementation.

**Three sections, ≤300 words per folder AGENTS.md:**

1. **Purpose** — what lives here, why it is separate, what it must never do.
2. **Rules** — constraints an agent breaks by accident: architectural
   boundaries, invariants, and **traps** (where the obvious reading is wrong).
   This is the highest-value content in the file; give the *why* in a clause.
3. **Map** — one line per type, ≤12 words: name → what it is.

**Never document:** signatures, parameters, defaults or types (the compiler owns
them) · what a function does step by step (read it) · flows narrating a call
chain (they rot on every refactor) · dates, changelogs, "NEW", task or decision
ids (git owns history) · test-coverage tables (the test names own that) ·
diagrams that restate imports.

**Every symbol you name is a rot point** — Guard 2 verifies each one exists, so
name only what earns it. Over budget means you are describing code.

**Over-budget history goes in a sibling file, never here.** The dated decisions, incident write-ups and long-form trap explanations a folder accumulates live in that folder's `AGENTS-HISTORY.md` (archived verbatim, not maintained, never scanned by Guard 2) and `AGENTS.md` links it in one line. A one-line trap may keep its date. This root file carries repo-wide policy and is exempt from the three-section cap.

Corollary for readers: **docs orient, code decides.** If an AGENTS.md names a
symbol you cannot find in source, believe the source and fix the doc.

## Folder Map

- [AudioutCore/](AudioutCore/AGENTS.md) — the Swift package:
  the `Device` model, the `OutputBackend` seam and its implementations, per-app
  routing, the AppKit UI targets, and the shipping app target. This is the app.
Not a folder here, but linked into the app: **`AudioutProtocol`**, the wire
contract for the Mac↔iPhone companion app (messages, commands, snapshot
schema), lives in https://github.com/aa-hh/audiout-shared. MIT, not GPL,
because the closed-source iPhone app links the same code, and a repository of
its own because SwiftPM cannot depend on a package inside a subdirectory of
another repo. `AudioutCore` pins it by version.

### Shared-code changes (AudioutProtocol / ProbeKit)

The pin above makes `audiout-shared` read-only from inside this repo, which
is exactly why a local copy of one of its types is the path of least
resistance — and exactly what `.githooks/guard-shared-leak.sh` blocks. The
sanctioned path for a wire-format field, a protocol case, or a ProbeKit
tweak:

1. Edit it in `~/Projects/audiout-shared` directly — never here.
2. Test there: `swift test` (no wrapper scripts in that repo).
3. Tag and push: `git tag X.Y.Z && git push origin main --tags`. Whether
   that also needs a `CompanionProto.version` bump is audiout-shared's own
   rule — see its AGENTS.md, don't re-derive it here.
4. Bump the pin in **both** consumers in the same session — this repo
   (`AudioutCore/Package.swift` + `Package.resolved`) and audiout-remote's
   Xcode package pin. A protocol change ships to both apps together or not
   at all.
- [AirPlayEngine/](AirPlayEngine/AGENTS.md) — standalone package: a vendored
  AirPlay 2 sender wrapped in a Swift `actor`. No OwnTone runtime dependency.
Not a folder here, but linked into the app: **`ProbeKit`**, the sync-probe DSP
(sweep synthesis + matched filter), lives in https://github.com/aa-hh/audiout-shared
together with the companion wire protocol. MIT, not GPL, because the
closed-source iPhone app links the same code, and a repository of its own
because SwiftPM cannot depend on a package inside a subdirectory of another
repo. `AudioutCore` pins it by version.
- [dev/](dev/AGENTS.md) — offline dev tooling, plus `dev/notes/`, the home for
  research briefs and phase write-ups, kept in the main checkout only (gitignored, never on GitHub).
- [scripts/make-app.sh](scripts/make-app.sh) — wraps the executable into a real
  `.app` with a stable bundle id, signed with a Developer ID identity when one
  is present in the keychain (auto-detected, override with `CODESIGN_IDENTITY`),
  else ad-hoc. Required for the `native` backend's TCC-gated process tap; a
  bare `swift run` loses the grant. **Needs `POSTHOG_PROJECT_TOKEN` and
  `POSTHOG_HOST`, unconditionally — not gated for dev builds like the
  license/buy/Sparkle keys are.** They come from `.env` at the repo root;
  `.env` is gitignored, so a fresh `git worktree` never has its own copy, and
  the script falls back to the primary checkout's automatically (finds it via
  `--git-common-dir`, no action needed). Missing it entirely makes the script
  exit before the codesign step, leaving a half-built `.app` that ran through
  none of the entitlements/hardened-runtime signing below — it will look
  present (and even launch) but hold none of the TCC entitlements, so treat a
  `make-app.sh` run
  as failed unless you check its actual exit code, never a file-freshness
  heuristic.
- [docs/SPEC.md](docs/SPEC.md) — the product spec. Code cites its sections ("SPEC.md §9").

## Rules (all targets)

- **Three backends, one seam.** `OutputBackend` is the only protocol the UI
  depends on; `makeBackend()` resolves the concrete type from `AIRPLAY_BACKEND`.
  Target `MockBackend` for UI/control work — never assume hardware. Only the
  native backend opens real sockets and needs a TCC grant; treat it differently.
- **The engine is a separate package on purpose.** It knows nothing about
  `Device`, groups, or the UI. Never add AirPlay-protocol logic to
  `AudioutCore`, or `Device`/UI-shaped concepts to `AirPlayEngine`. It
  is also a licensing boundary — it vendors GPL/MIT/BSD source.
- **Vendored C stays byte-identical.** Fixes belong in the shims or the Swift
  hosting layer; any exception is ledgered in
  `AirPlayEngine/docs/VENDORED-DIFFS.md` with license, rationale and hunk.
- **UI targets depend on the model, never the reverse.** The
  `AudioutCore` library target imports no AppKit, and that is verified.
- **Every build runs the iPhone companion server, but shows the phone app only
  when `app-config.json` says so.** `AppSettings.remoteAppIsOffered` is `true`,
  so the server follows the Allow switch as before. Everything that names the
  phone app — the Setup card, the Settings › Audiout Remote section, the
  alignment wizard's iPhone link, the licence gate's phone line — asks
  `AppSettings.remoteAppIsVisible(settings:)` instead, which is true only for
  `"mac": {"remote": {"visible": true}}` in the website's file, a dev build, or
  `AUDIOUT_COMPANION=on`. A NEW surface mentioning the phone must ask it too. A
  dev build (bundle id `com.audiout.Audiout.<suffix>`) has the Settings switch
  defaulting OFF; `AUDIOUT_COMPANION=on`/`off` still overrides everything.
- **Read `dev/notes/` before a non-trivial phase** — briefs exist to de-risk work
  before it starts. They live in the main checkout only, so a worktree reads them
  at `~/Projects/AirPlay Controller/dev/notes/`.
- **"Does this code exist anywhere?" needs more than `git grep`.**
  `git rev-list --all` and `git grep <branch>` cannot see unreachable commits or
  other worktrees' uncommitted work — a dropped stash once made a shipped feature
  look as though it had never existed. Also check `git fsck --unreachable`,
  `git stash list`, the reflog, and the other worktrees. Quote every path: this
  repo's own path contains a space, which silently breaks unquoted loops.
- **When a fix rests on a claim about live system state, verify that claim with a
  real command before writing the fix.** Much of what decides behavior here lives
  outside the code — which device macOS currently treats as the default output,
  what the public aggregate device is made of, which permissions are granted. The
  tests that run routinely cannot see any of it (the real-hardware suite is
  opt-in and skips by default), so they encode what you believed rather than
  what is true, and the suite stays green while the app is broken. Check against
  a running system sitting in the failing state instead of inferring from source:
  `system_profiler SPAudioDataType | grep -B3 "Default Output Device: Yes"` names
  the device macOS is really playing through, and
  `AUDIOUT_CORE_AUDIO_DIAGNOSTIC=1 swift run --package-path AudioutCore
  core-audio-diagnostic` lists the Core Audio process objects behind per-app
  routing.
- **Inner-loop test command:** see [AudioutCore/AGENTS.md](AudioutCore/AGENTS.md) for
  guidance on scoping tests with `--filter`, and for the "tests must stay
  invisible" rule every UI test has to obey.
- **New tests buy their place (owner's call, 2026-09-04).** The suite is ~3,500 tests
  and every one is a permanent tax on every commit, so:
  1. A new test NAMES ITS DEFECT — one comment sentence stating the code change
     that would turn it red. Can't write that sentence, don't write the test.
  2. Test the axis that varies. A value constant across appearances gets one
     assertion, not one per appearance cell; a sweep is justified only when
     each cell can break independently (the Increase-Contrast seam qualifies).
  3. Extend before adding: a row in an existing table (the contrast matrix)
     beats a new test; a new test beats a new suite.
  4. A test that cannot fail is deleted, not patched — self-comparisons,
     assertions of a constructor's own argument, reads of a value the code
     just wrote. One review found six in a single day's work; they read as
     coverage and cover nothing. If the intent is real, rewrite it to read the
     DRAWN or observed result.
  5. A test that waits for time drives the backend's `uptimeClock`/`delayClock`
     through `ManualDelayClock.advance(by:)`, never the wall clock. Guard 11
     refuses sleeps, `asyncAfter`, `SuiteWait.settle(`, every `.wait(timeout:`
     and fractional-second Timeout/Delay/Deadline/Interval/Grace/Window/Seconds
     values; a hang ceiling is a valid `real-time-ok:` reason.
- **How a test waits without the wall clock.** Each case has one helper:
  1. When the delay is a background queue rather than a timer, wait for the
     event with `pollUntil` or `SuiteWait.until`. Both return the moment the
     condition holds; the 120 s ceiling only bites when it never does. The
     test telemetry sink delivers on its own queue, so wait for a log line
     before reading it.
  2. `ManualDelayClock` runs fired jobs on the caller's thread. When the job
     touches state owned by `stateQueue`, `captureControlQueue` or main, pass
     its `queueHoppingClock` instead of `clock`.
  3. A fake engine call has finished only when `opsInFlight(for:)` reads 0,
     not when its side effects show.
  4. Drain a queue that holds a lock before acting on what it guards, as
     `test_waitForPendingRebuild()` drains the Bluetooth sink's graph queue.
  5. UI timers do not run in tests: they check `HeadlessRuntime.isActive`.
  6. When real-time timing is the thing under test, keep it real and mark the
     line `// real-time-ok: <reason>`; never fake it.
- **Touching code a real-time test drives means fixing that test.** When a
  change edits production code that a test still exercises through the real
  clock (a line Guard 11 would refuse today, or one carrying `real-time-ok:`),
  the same PR converts that test to the helpers above. If that is out of
  scope, add a roadmap entry naming the test (file:line), its wait, and the
  code that drives it:
  `echo '{"title":"...","why":"...","what":"...","source":"claude-suggested","status":"planned"}' | node ~/.claude/plugins/cache/foundry/foreman/0.46.0-alpha/scripts/roadmap.js add`.
  Never hand-edit `ROADMAP.jsonl`. `bash scripts/real-time-tests.sh <changed
  source files>` lists those tests' waits: it matches the types the files
  declare at top level against test files, so read each hit before acting.
  `bash scripts/test-real-time-tests.sh` tests it.
- **Flag finished worktrees `.prunable`; never hand-delete them.** Fifteen
  worktrees' SwiftPM caches once filled the disk to zero bytes free mid-build.
  `scripts/housekeeping.sh` (invoked automatically by `scripts/run-tests.sh`
  and `scripts/make-app.sh` whenever a build starts) does two things: it
  removes any worktree whose root contains a `.prunable` marker — but only if
  it is clean, holds no gitignored internal docs, is unreferenced by any
  running process, and its HEAD is merged into `main` or pushed — and it sweeps build caches machine-wide. What counts
  as a cache: every `.build` under any checkout (found by search, so the
  spike packages under `dev/` are included, not just the three top-level
  ones), plus Xcode's own `iOS DeviceSupport` and `DerivedData` directories,
  which the iPhone work fills at ~1.5 GB per attach and which once hit 6.4 GB.
  Any of them untouched for `AUDIOUT_CACHE_MAX_AGE_DAYS` (7) is deleted, and
  below `AUDIOUT_MIN_FREE_GB` (8) free disk they go cheapest-to-lose first —
  Xcode's ahead of any warm `.build`, since a re-attach costs nobody's time
  and a cold rebuild costs ~95s per commit. **The floor is headroom the script
  guarantees with the caches it owns, not a claim on the disk** — when
  reclaiming everything still would not reach it, the shortfall came from
  elsewhere, so the caches stay warm and it says so instead of thrashing.
  Below `AUDIOUT_CRITICAL_FREE_GB` (2) it takes everything anyway. The
  building checkout and any checkout a live process references are never
  touched, Xcode's caches are left alone entirely while Xcode is running, and
  the simulator runtime image (~7.5 GB) and simulator devices are never
  touched at all — those are downloads and test state, not build output.
  When a branch is merged AND live-verified (or abandoned with everything
  pushed), `touch .claude/worktrees/<slug>/.prunable` and let the system
  collect it. The flag is a request, not a command — a dirty or unpushed
  worktree is refused with the reason printed.
- **Every compile and test takes one capacity permit from a machine-wide pool.**
  Local pool (this machine): `git config audiout.localSlots` (set to 2).
  Mule pool (remote M3 Air): `git config audiout.remoteSlots` (set to 2).
  Entry points: `scripts/run-tests.sh`, `scripts/build.sh`, `scripts/make-app.sh`,
  `scripts/ios.sh`, `scripts/run-app.sh`, and pre-commit Guard 6 all acquire a
  permit before work starts. A full suite run on the mule takes one permit per
  shard (up to three). Mule-full falls back to local at once (no wait).
  Local-full waits up to 1800s, printing progress; ceiling reached → proceeds
  uncapped with a loud warning (never refuses). While it waits, a build or test
  run checks the mule once a minute and moves there if a mule permit frees
  first (build.sh and run-tests.sh only). Sweep on acquire reclaims stale
  permits (dead holder, unrecognised job, or held >45 min). `bash scripts/capacity.sh status`
  shows local and mule permits; `bash scripts/test-capacity.sh` self-tests the pool.
- **A green run is reused, not repeated.** `run-tests.sh` stamps each pass by
  source hash and what it covered, so a later run on the same sources skips
  what already passed: a full pass covers any filter, and a `--filter A` pass
  leaves a later `--filter A|B` running only `B`. Run the filter for what you
  changed once; Guard 4 at commit reuses it. `bash scripts/test-suite-cache.sh`
  and `bash scripts/test-guard-test-scope.sh` self-test the cache and the
  commit-time scoping.
- **The full suite runs on GitHub, not at a local merge.** The `tests`
  workflow runs it on every pull request and again in the merge queue; it and
  the `review` status are the two checks `main` requires. A test that fails in
  the queue and passes on rerun is quarantined: skipped with a dated reason
  and a GitHub issue. `AUDIOUT_TEST_MODE=serial` is for flake hunting only,
  never for a gate.
- **Hold the live-test slot before building or launching the shared dev id.**
  Only one native Audiout can run at a time (the PTP helper binds UDP 319/320
  exclusively) and the dev loop reuses one bundle id,
  `com.audiout.Audiout.dev`, so its permissions survive rebuilds. Two agents
  therefore cannot both be live-testing: the second overwrites the first's
  `.app` and its copy fights the running one for the same daemon identity,
  and both failures are silent. `scripts/livetest.sh acquire --label <branch>`
  takes the machine-wide slot, `status` says who holds it and who is waiting,
  `done` frees it — and `scripts/make-app.sh` refuses to build that one bundle
  id unless you hold it. **Acquisition never blocks**: exit 2 means busy, so
  report your queue position and go do other work rather than waiting. Free it
  as soon as the owner gives a verdict. Details and the 45-minute expiry rule are in
  [CLAUDE.md](CLAUDE.md) under "Build & run"; the traps are in the script's own
  header. A fresh per-handover bundle id is a different daemon identity and
  needs no slot.
- **Sweep stale PTP-helper daemons routinely — and always before a native live
  test.** Old dev builds and side-by-side copies leave `*.ptphelper` launchd
  jobs bound to UDP 319/320; a single stale one makes a healthy on-demand helper
  look broken (they have piled up 16-deep). `scripts/purge-stale-ptp-helpers.sh`
  lists them (dry-run, no sudo — safe to run anytime, so run it periodically);
  `scripts/purge-stale-ptp-helpers.sh --apply` boots them out. `--apply` needs
  `sudo`, so it prompts and cannot run unattended — an agent runs it only where a
  human can enter the password. Never `--apply` while a live Audiout session is
  actively streaming: it unloads the running helper too. It only ever touches
  `*.ptphelper` jobs. `--keep <label>` spares one exact label.
- **Uninstall dead hand-off builds with `scripts/purge-dev-installs.sh`.** Each
  throwaway id leaves permanent residue that trashing the `.app` does not remove: a
  preferences domain, TCC grants (a dead row in System Settings › Privacy &
  Security forever), a PUBLIC aggregate audio device that keeps appearing in
  Sound settings, a root PTP-helper daemon, and, in the login keychain, a stored
  AirPlay speaker password plus the licence key and companion token under
  `<bundle id>.license`. This script finds every non-shipping
  `com.audiout.*` identity across all five surfaces, unions them, and removes
  the lot — plus the preference domains leaked by the test
  suites (`swift test` creates a per-test `UserDefaults` suite and never
  removes it; this had reached **48,769 plists**, 98% of everything in
  `~/Library/Preferences`). Dry-run by default; `--apply` to act. The shipping
  id is a hardcoded literal it refuses to touch, and
  `~/Library/Application Support/Audiout/` (the real saved groups and routes)
  is never in scope — bar one exception, a loose `*.sh` or `perfwatch*` entry
  sitting directly in it, which the app never writes and which is therefore
  somebody's dev script. The pre-rename `Audiouter/` data directory is listed
  with a warning and never deleted: nothing migrated it, so it can still be the
  only copy of an older Mac's saved groups. Two traps it already handles, both learned the hard way:
  CoreAudio silently refuses to destroy an aggregate that is the current system
  output — it returns `noErr` and the device is still there — so the script
  switches the system back to the built-in speakers first; and `cfprefsd`
  rewrites deleted plists from its in-memory cache, so `defaults delete`
  precedes every file removal and the daemon is restarted at the end.

- **Dev tooling that outlives its session must be labelled, parked outside the
  app's data, and purgeable (owner's call, 2026-09-05).** A dev performance watchdog —
  `~/Library/Application Support/Audiouter/perfwatch.sh`, kept alive by
  `~/Library/LaunchAgents/com.audiouter.perfwatch.plist` — ran unnoticed for 6
  days 22 hours: never committed, written straight onto the machine, dropped
  into the app's own live data folder, and hidden by the product rename. So
  anything that keeps running after the session that made it — a launchd agent
  or daemon, a login item, a cron entry, a file watcher, a watchdog — must
  (a) carry a label starting `com.audiout.dev.`, (b) live in
  `~/Library/Application Support/AudioutDev/` or in the repo's `dev/`, never
  inside the app's own Application Support directory, and (c) be added to
  `scripts/purge-dev-installs.sh` in the same change that introduces it.

## `main` accepts nothing but the merge queue (HARD RULE)

**Never commit, merge or push onto `main` yourself.** Everything — code, docs,
one-line fixes — is authored and committed in your own worktree and reaches
`main` only through a pull request and GitHub's merge queue. Guard 1 refuses
any commit on `main`; GitHub's ruleset refuses a push. End every task with:

```bash
git push -u origin HEAD
gh pr create --fill
bash scripts/review-branch.sh   # run the passes it prints as subagents, then: bash scripts/review-branch.sh --continue
```

Then **stop and ask the owner before merging.** Only after a clear yes, run
`gh pr merge --merge --auto`.

Local `main` is a fast-forward mirror of `origin/main`, kept by
`scripts/sync-main.sh` on a 2-minute launchd timer; never commit on it (Guard 1
still refuses), and cut worktrees from `origin/main` after `git fetch`.

`tests` (the full suite, on GitHub) and `review` (the status
`review-branch.sh --continue` posts) are the two required checks; `--auto`
queues the PR to land on its own once both are green, which is why it waits for
the owner's yes. The merge-approval hook asks on `gh pr merge` either way.

**Do not work in the `main` checkout at all.** Merely *editing* it starts the
accident, even if you never commit. The one exception is the gitignored internal
docs (handoffs, `.scratch/`, `dev/notes/`, `docs/plans/`, `docs/notes/`): write
those in the main checkout, because an ignored file in a worktree dies with it.
Only the main session writes there; a subagent cannot write outside its
worktree, so it returns the text to the session that started it.

**If you find uncommitted edits in the `main` checkout that are in your way:
stop and ask.** Never `reset --hard` / `checkout --` / `stash` them away. They
belong to another session and are unrecoverable once discarded — unstaged work
was never hashed.

**Why this is non-negotiable — the repo's most expensive failure, which nobody
decided to do:** someone edited AGENTS.md directly in the `main` checkout,
describing code that lived in a different session's worktree. An unrelated agent
then couldn't merge past those loose edits, so it did the tidy-looking thing and
committed them (`f1f3e94`: five AGENTS.md, zero `.swift`). `main` now documented
a feature present in no source file, and every agent that read it believed it.
The code survived only as a dropped stash; recovering it cost a full session.
**The half-save was the shape of the accident, not anyone's intent — committing
loose edits looks like helpfulness.**

Landing only through the queue makes docs-ahead-of-code structurally
impossible: a doc and its code ride the same branch and become true on `main`
in the same instant.

**Pre-commit guards** (`.githooks/pre-commit`; enable once per clone with
`git config core.hooksPath .githooks`, override once with `--no-verify`). The
ones that shape how you work, plus the review; the rest (test suites 4/6,
warn-only 3/5) are documented in the hook file itself:

- **Guard 1 blocks** any commit on `main`, merges included; it never fires in a
  worktree.
- **Guard 2 warns** when an AGENTS.md names a symbol absent from that commit's
  own source — catching a name wrong from birth (`d033466`) or a doc left stale
  after a deletion. It checks the commit you are creating: not `main` (unmerged
  truth is still true) and not the working tree (which would have let `f1f3e94`
  through). Known false positives: AppKit types named as design guidance but used
  nowhere.
- **Guard 7 blocks** a Swift commit whose added comments match near-certain
  slop patterns (`slop-ok` exempts a line; rubric
  [docs/REVIEW-RUBRIC.md](docs/REVIEW-RUBRIC.md)).
- **Guard 11 blocks** a commit whose new `@Test` has no comment sentence naming
  the code change that turns it red, a `print(` in a test (`print-ok` exempts),
  a new test file holding one test (`new-suite-ok` exempts), or a real-time
  wait in a test (`Task.sleep`, `Thread.sleep`, `usleep`, `sleep(`,
  `asyncAfter`, `SuiteWait.settle(`, any `.wait(timeout:`, or a
  Timeout/Delay/Deadline/Interval/Grace/Window/Seconds value set to a fraction
  of a second; `real-time-ok: <reason>` exempts a line, and a hang ceiling is a
  reason);
  `bash scripts/test-guard-test-discipline.sh` self-tests it.
- **Guard 12 blocks** a folder AGENTS.md that gains ruling phrasing or grows
  while over its 300-word budget, and any removed line in an AGENTS-HISTORY.md;
  it warns on a new date. Root `AGENTS.md` and merges are exempt;
  `bash scripts/test-guard-agents-docs.sh` self-tests it.
- **The review** (`scripts/review-branch.sh`, not a hook) posts the `review`
  status. It picks skip, cheap (one sonnet pass) or full (four parallel
  reviewers plus a confidence scorer, instructions in `docs/review/`) from the
  diff, thresholds and risk paths at the top of the script. The reviewers run
  as subagents of the session, because headless `claude -p` is refused on this
  account: the script prints each pass's model, prompt file and reply path,
  the session runs them and saves the replies, and `--continue` reads them
  (exit 3 means more passes to run). It then logs one line to
  `.git/audiout-branch-reviews.log`, posts one PR comment with the findings
  grouped HIGH, MEDIUM, LOW, and sets the status on HEAD. Only a surviving HIGH
  fails it (exit 1, with fix groups, one per file, for builder subagents);
  fix, commit, push and run it again, and round 2 reviews only the fix. A
  third run refuses. The round is read from a marker line at the top of the
  script's own PR comments, not from local files, so a fresh checkout counts
  the same. A push clears the status, since a status belongs to one commit;
  run the script again, and if the branch's own non-Markdown lines are
  unchanged (the marker's `changes=` patch id, e.g. after merging main in) it
  re-posts the last round's status on the new HEAD without using a round. `bash scripts/test-review-branch.sh` self-tests it.
  A cloud session's proxy refuses status writes, so there the script posts only
  the comment, and the `review-status` workflow (`scripts/review-status.sh`)
  posts the status from the newest `aa-hh` marker, on every new marker and
  every push; `bash scripts/test-review-status.sh` self-tests it.
- **A change inside a review risk path is scoped before it is built.** The
  paths are the `is_risk_path` list at the top of `scripts/review-branch.sh`
  (the Bluetooth sinks, the sync and drift code, `NativeBackend*`, the capture
  coordinators, the stores, licence and trial, AirPlayEngine). However small
  the finding reads, the first launch is a scoper (`fable-scoper` or
  `/scope-and-run`) that states the function's invariants and enumerates the
  cases; the builder writes those cases as tests first, then the code. On
  2026-10-04 a "one-line" safety-margin clamp in `BTSyncedSink` took six
  builder rounds and six reviews because each review's smallest fix became
  the next spec instead of one design pass up front.

## UI / Design Conventions (all targets)

This app must feel like a native macOS citizen, not a cross-platform port.

- **Stock AppKit before custom drawing.** Reach for `NSSwitch`, `NSSlider`,
  `NSPopUpButton`, `NSButton` bezel styles, `NSVisualEffectView` and
  `NSStackView` before writing a custom `NSView` with manual `draw(_:)`. Custom
  drawing is justified only when no system control expresses the design — and
  even then, compose system chrome rather than hand-rolling colors.
- **SF Symbols for every glyph**, template-rendered so tint and appearance track
  automatically. Don't ship custom assets for something SF Symbols covers.
  **One sanctioned exception:** the menu-bar icon (`StatusItemIcon`) is drawn in code, because no SF Symbol shows a hi-fi speaker with three rings beside it that light with volume; it stays a template image.
- **System colors and materials, never hardcoded hex** — so Dark Mode, accent
  color and contrast settings all work for free. **One sanctioned exception:**
  `Tokens` (`AudioutCore/Sources/AudioutSharedUI/Tokens.swift`, sub-namespaces
  `Tokens.Color`, `Tokens.Font`, `Tokens.Layout`, `Tokens.Material`) is the
  only place a custom palette value may ever live. Everywhere else in the app
  stays plain semantic `NSColor`/`NSFont`/`NSVisualEffectView.Material` — do not
  add a second token module or a raw hex/RGB literal anywhere outside this file.
  Any custom color the module ever holds must ship light, dark, and Increase
  Contrast variants plus a written contrast rationale before it lands.
- **Respect system settings**: Reduce Motion, Increase Contrast, Reduce
  Transparency.
- **"Match Control Center / System Settings" is retired as guidance.** For the
  sanctioned custom-drawn Warm Signal pieces (canvas, connection ring, signal
  dot, meter, bus control, fader skin, shell bubble fill) the design authority
  is `DESIGN.md` at the repo root once the 2026-09-03 migration lands it, and
  until then the iPhone companion's `DESIGN.md` (`aa-hh/audiout-remote`) plus
  `docs/design-migration-decisions.md`. `docs/warm-signal-v3.md`
  is the historical spec, not the authority. Stock AppKit behavior, controls,
  and accessibility remain mandatory regardless: the design record governs
  paint, not interaction model.
- **`DESIGN.md` records the shipped design; nothing mirrors it elsewhere.**
  The Figma design system was abandoned on 2026-09-03. When a change to
  `Tokens`, `PopoverColumnGrid`, a custom-drawn view, or a screen lands, the
  same commit updates the sections of `DESIGN.md` that describe it, written
  from the code as shipped; it never describes a planned change, and never
  restates a rule into a folder AGENTS.md.
- Deviating is fine when the system has no equivalent — but note *why* in the
  nearest AGENTS.md, so the next agent doesn't "fix" it back to a system control
  that doesn't fit.
- **Gold-budget house rules, in short:**
  1. Stock AppKit controls before custom drawing, everywhere except the
     sanctioned Warm Signal surfaces.
  2. All custom color lives in `Tokens` and nowhere else.
  3. Every `Tokens.Color` case ships light + dark + Increase Contrast variants
     with a documented contrast rationale.
  4. Warm Signal spec (`docs/warm-signal-v3.md`) governs the sanctioned
     custom pieces; Control Center is no longer the reference.
  5. SF Symbols, template-rendered, for every glyph (the menu-bar icon is the one drawn exception).
  6. Respect Reduce Motion, Increase Contrast, Reduce Transparency.
  7. No second token module, ever — `Tokens` is the one governed exception.
  8. Any other deviation from system chrome gets a documented "why" in the
     nearest AGENTS.md.
