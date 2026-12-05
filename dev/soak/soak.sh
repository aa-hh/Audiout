#!/bin/bash
# soak.sh: the one entry point for the speaker soak test. "soak.sh --help" lists the subcommands;
# "soak.sh SUBCOMMAND --help" prints one subcommand's usage. Settings live in runner/env.sh.
set -u
ROOT="$(cd "$(dirname "$0")" && pwd)"; RUN="$ROOT/runner"

usage() {
  case "${1:-}" in
    setup) echo "usage: soak.sh setup
  Makes the data folders under \$SOAK_DATA, builds the recorder, makes the test signal when missing,
  and prepares the second Mac (\$SOAK_MULE): folders, analysis code, test signal. Safe to run again." ;;
    speakers) echo "usage: soak.sh speakers            list the speakers the app has seen and choose which to test
       soak.sh speakers set ENTRY...  write the list directly
  ENTRY = analysis name|name shown in the app's mixer|airplay or bluetooth|distance_m|arrival_ms|level_dbfs|fit_db
  (the last four may be empty; soak.sh placement measure fills the last three)" ;;
    placement) echo "usage: soak.sh placement record [SECONDS]
       soak.sh placement measure RUN [--rollcall NAME:T0:T1 ... --from S --to S]
  record: records while you play every configured speaker together, then each alone, then together again.
  measure: finds each speaker's arrival, level and roll-call fit in that recording, writes them to
  speakers.conf and warns about speakers placed where the analyzer cannot tell them apart or hear them." ;;
    record) echo "usage: soak.sh record NAME SECONDS
  Records the microphone for SECONDS while playing the test signal, into \$SOAK_DATA/runs/NAME.wav,
  then prints the recorder's integrity line and the app-log summary." ;;
    rollcalls) echo "usage: soak.sh rollcalls RUN NAMES
  Prints --rollcall NAME:T0:T1 arguments for RUN, found from the app's mute commands.
  NAMES is a comma list of analysis names from speakers.conf." ;;
    analyze) echo "usage: soak.sh analyze RUN TAG ARGS...       one analysis of RUN on the second Mac
       soak.sh analyze --jobs RUN JOBFILE      several (JOBFILE lines are \"TAG ARGS...\"), three at a time
       soak.sh analyze --fetch RUN-TAG         copy a result back and print its verdict
  Results land in \$SOAK_DATA/results/RUN-TAG/. Refused while soak.sh check runs there or when it would
  put more than 3 analysis jobs on the second Mac." ;;
    check) echo "usage: soak.sh check [--fresh]
  Runs the selftest and the fixture recordings through this folder's tools/ on the second Mac (about an
  hour) and compares the scores with check-fixtures.conf. Interrupt and run again to resume; a finished
  run on the same tools is reused unless --fresh is given.
  Exit 0 PASS, 1 FAIL, 2 the second Mac is busy, 3 it cannot be reached, fixtures are missing or the
  drive holding \$SOAK_DATA is not mounted." ;;
    *) echo "usage: soak.sh SUBCOMMAND ...   (soak.sh SUBCOMMAND --help for one subcommand)
  setup                                   folders, recorder, test signal, second Mac
  speakers [set ENTRY...]                 choose the speakers to test
  placement record [SECONDS]              record a placement check
  placement measure RUN [ARGS...]         judge the speakers' placement from it
  record NAME SECONDS                     record while playing the test signal
  rollcalls RUN NAMES                     roll-call arguments from the app's mute commands
  analyze RUN TAG ARGS... | --jobs RUN JOBFILE | --fetch RUN-TAG
  check [--fresh]                         check the detector against the fixtures" ;;
  esac
}

for a in "$@"; do [ "$a" = --help ] && { usage "${1:-}"; exit 0; }; done
[ $# -ge 1 ] || { usage; exit 2; }
. "$RUN/env.sh"

names() { python3 -c 'import sys; sys.path.insert(0, sys.argv[1]); import soakconf; print("\n".join(s["name"] for s in soakconf.speakers()))' "$RUN"; }
die() { echo "soak.sh: $*" >&2; exit 2; }

setup() {
  mkdir -p "$SOAK_DATA"/{runs,results,sources,tmp,bin} || exit 1; echo "folders: $SOAK_DATA/{runs,results,sources,tmp,bin}"
  local bin="$SOAK_DATA/bin/micrec2"
  if [ -x "$bin" ] && ! [ "$bin" -ot "$RUN/micrec2.swift" ]; then echo "recorder: $bin is up to date"
  else nice -n 15 swiftc -O -o "$bin" "$RUN/micrec2.swift" > "$SOAK_DATA/tmp/micrec2-build.log" 2>&1 \
         || { cat "$SOAK_DATA/tmp/micrec2-build.log"; die "recorder build failed"; }
       echo "recorder: built $bin (compiler output in tmp/micrec2-build.log)"; fi
  if [ -f "$SOAK_SOURCE" ]; then echo "signal: $SOAK_SOURCE is present"
  else mkdir -p "$(dirname "$SOAK_SOURCE")"; uv run -q "$ROOT/tools/make_signal.py" --duration 3700 --seed 1 --out "$SOAK_SOURCE" > "$SOAK_DATA/tmp/make_signal.log" 2>&1 \
         || { cat "$SOAK_DATA/tmp/make_signal.log"; die "making the signal failed"; }
       echo "signal: made $SOAK_SOURCE"; fi
  local D="$SOAK_MULE_DIR" M="$SOAK_MULE" there here
  [ -n "$M" ] || { echo "second Mac: none set (set SOAK_MULE or git config audiout.remoteHost); skipped"; return 0; }
  if ! ssh -o BatchMode=yes -o ConnectTimeout=10 "$M" bash -s -- "$D" <<'EOS'
mkdir -p "$1/tools" "$1/sources" "$1/runs" "$1/results" "$1/tmp" "$1/fixtures"
EOS
  then echo "second Mac: cannot reach $M (asleep?); analyse with runner/local_one.sh until it is back"; return 0; fi
  echo "second Mac: folders ready under ~/$D"
  rsync -a --exclude __pycache__ "$ROOT/tools/" "${M}:$D/tools/" || die "copying tools/ to the second Mac failed"
  echo "second Mac: tools/ copied"
  there=$(ssh -o BatchMode=yes "$M" bash -s -- "$D" <<'EOS'
md5 -q "$1/sources/soak-3700-seed1.wav" 2>/dev/null
EOS
)
  here=$(md5 -q "$SOAK_SOURCE")
  if [ "$there" = "$here" ]; then echo "second Mac: signal already there"
  else rsync -a --partial "$SOAK_SOURCE" "${M}:$D/sources/soak-3700-seed1.wav" || die "copying the signal failed"
       echo "second Mac: signal copied"; fi
}

speakers() {
  if [ "${1:-}" = set ]; then shift; exec python3 "$RUN/soakconf.py" set "$@"; fi
  [ $# -eq 0 ] || { usage speakers; exit 2; }
  local list; list=$(python3 "$RUN/soakconf.py" list) || exit 2
  echo "$list"
  echo
  echo "entry format: analysis name|name shown in the app's mixer|airplay or bluetooth|distance_m|arrival_ms|level_dbfs|fit_db"
  echo "write them with: soak.sh speakers set ENTRY..."
  [ -t 0 ] || return 0
  local entries=() app ans name dist
  while IFS=$'\t' read -r app _; do
    [ -n "$app" ] || continue
    read -r -p "Test '$app'? [y/N] " ans < /dev/tty; [[ "$ans" =~ ^[Yy] ]] || continue
    name=$(printf %s "$app" | tr '[:upper:]' '[:lower:]' | tr -cd 'a-z0-9')
    read -r -p "  analysis name [$name]: " ans < /dev/tty; name="${ans:-$name}"
    read -r -p "  distance from the microphone in metres (optional): " dist < /dev/tty
    entries+=("$name|$app|airplay|$dist|||")
  done < <(printf '%s\n' "$list" | grep $'\t')
  read -r -p "Bluetooth speaker's name as shown in the app (optional, Enter for none): " app < /dev/tty
  if [ -n "$app" ]; then
    name=$(printf %s "$app" | tr '[:upper:]' '[:lower:]' | tr -cd 'a-z0-9')
    read -r -p "  analysis name [$name]: " ans < /dev/tty; name="${ans:-$name}"
    read -r -p "  distance from the microphone in metres (optional): " dist < /dev/tty
    entries+=("$name|$app|bluetooth|$dist|||")
  fi
  [ ${#entries[@]} -gt 0 ] || { echo "no speaker chosen; nothing written"; return 0; }
  python3 "$RUN/soakconf.py" set "${entries[@]}"
}

placement() {
  local sub="${1:-}"; shift || true
  case "$sub" in
    record)
      local n secs name; n=$(names | grep -c .)
      [ "$n" -ge 1 ] || die "no speakers configured: run soak.sh speakers first"
      secs="${1:-$(( 90 + 45 * n + 60 ))}"
      echo "In the app's mixer, with every configured speaker ticked and playing:"
      echo "  1. wait 60 s with all playing;"
      echo "  2. play each speaker alone for at least 30 s by muting the others, in any order;"
      echo "  3. unmute them all and let them play together for the last 60 s."
      name="placement-$(date -u +%Y%m%d-%H%M%S)"
      "$RUN/run.sh" "$name" "$secs" || exit
      echo "run name: $name" ;;
    measure)
      [ $# -ge 1 ] || { usage placement; exit 2; }
      local run="$1"; shift; local args=("$@") nm out
      local json="$SOAK_DATA/runs/$run.wav.json"
      [ -f "$SOAK_DATA/runs/$run.wav" ] && [ -f "$json" ] || die "no $SOAK_DATA/runs/$run.wav with its .wav.json"
      if [[ " $* " != *" --rollcall "* ]] && [[ " $* " == *" --from "* || " $* " == *" --to "* ]]; then
        die "--from and --to need --rollcall NAME:T0:T1 for every configured speaker; give both, or neither"
      fi
      if [[ " $* " != *" --rollcall "* ]]; then
        local rc; rc=$(python3 "$RUN/rollcalls.py" "$json" "$(names | paste -sd, -)") || exit 2
        read -ra args <<< "$rc"
        local span; span=$(python3 - "$json" "$rc" <<'PY'
import sys, json
m = json.load(open(sys.argv[1])); dur = m["frames"] / m["sr"]
ends = [float(a.split(":")[2]) for a in sys.argv[2].split() if a.count(":") == 2]
if ends: print(f"--from {max(ends) + 5:.1f} --to {dur - 3:.1f}")
PY
)
        [ -n "$span" ] || die "no roll calls found in the engine log for $run"
        read -ra sp <<< "$span"; args+=("${sp[@]}")
      fi
      for nm in $(names); do
        [[ " ${args[*]} " == *" --rollcall $nm:"* ]] || die "no roll call for configured speaker $nm (play it alone for at least 12 s; with only one AirPlay speaker none is found, so pass --rollcall NAME:T0:T1 for every speaker by hand)"
      done
      out="$SOAK_DATA/results/$run-placement"; mkdir -p "$out" "$SOAK_DATA/tmp/placement"; rm -f "$out/group.json"
      echo "analysing $run on this Mac: ${args[*]}"
      VECLIB_MAXIMUM_THREADS=2 OMP_NUM_THREADS=2 OPENBLAS_NUM_THREADS=2 TMPDIR="$SOAK_DATA/tmp/placement" SOAK_TMP="$SOAK_DATA/tmp/placement" \
        nice -n 5 uv run -q "$ROOT/tools/analyze.py" "$SOAK_DATA/runs/$run.wav" --source "$SOAK_SOURCE" "${args[@]}" --no-adapt \
        --json "$out/group.json" > "$out/output.txt" 2>&1
      [ -f "$out/group.json" ] || { tail -20 "$out/output.txt"; die "the analysis failed (output in $out/output.txt)"; }
      uv run -q "$RUN/placement.py" "$out/group.json" "$out/output.txt"; exit $? ;;
    *) usage placement; exit 2 ;;
  esac
}

analyze() {
  case "${1:-}" in
    --jobs) [ $# -eq 3 ] || { usage analyze; exit 2; }; [ -f "$3" ] || die "no job file $3"
            exec "$RUN/mule_queue.sh" "$2" "$(cd "$(dirname "$3")" && pwd)/$(basename "$3")" ;;
    --fetch) [ $# -eq 2 ] || { usage analyze; exit 2; }; exec "$RUN/mule_fetch.sh" "$2" ;;
  esac
  [ $# -ge 3 ] || { usage analyze; exit 2; }
  local run="$1" tag="$2" known a v prev=""; shift 2; known=" $(names | tr '\n' ' ') "
  [[ "$run" =~ ^[A-Za-z0-9._/-]+$ && "$tag" =~ ^[A-Za-z0-9._/-]+$ ]] || die "RUN and TAG may use only letters, digits and . _ / -"
  for a in "$@"; do
    v=""; [ "$prev" = --rollcall ] && v="$a"; [[ "$a" == --rollcall=* ]] && v="${a#--rollcall=}"
    if [ -n "$v" ] && [[ "$known" != *" ${v%%:*} "* ]]; then die "--rollcall $v: ${v%%:*} is not a speaker in speakers.conf"; fi
    prev="$a"
  done
  local jobs="$SOAK_DATA/tmp/analyze-$run-$tag.jobs"
  printf '%s\n' "$tag $*" > "$jobs"
  exec "$RUN/mule_queue.sh" "$run" "$jobs"
}

check() {
  local fresh=0
  case "${1:-}" in --fresh) fresh=1 ;; "") ;; *) usage check; exit 2 ;; esac
  need_mule; local M="$SOAK_MULE" D="$SOAK_MULE_DIR" sum state i
  local SSH=(ssh -o BatchMode=yes -o ConnectTimeout=10 "$M")
  . "$ROOT/check-fixtures.conf"
  sum=$(cat "$ROOT"/tools/{analyze,calibrate,inject,make_signal,selftest}.py "$ROOT/check-fixtures.conf" | md5 -q)
  state=$("${SSH[@]}" bash -s -- "$D" <<'EOS'
cd "$1" 2>/dev/null || { echo none; exit 0; }
C=tmp/check
if [ -f $C/done ]; then echo "done $(cat $C/checksum 2>/dev/null)"
elif [ -f $C/pid ] && kill -0 "$(cat $C/pid)" 2>/dev/null; then echo "running $(cat $C/checksum 2>/dev/null)"
else echo none; fi
EOS
) || { echo "cannot reach the second Mac ($M); it may be asleep"; exit 3; }
  if [ "${state%% *}" = running ]; then
    [ "$state" = "running $sum" ] || { echo "the second Mac is busy with a check of other tools or fixtures; try again when it has finished"; exit 2; }
    echo "a check of these tools is already running on the second Mac; following it"
  elif [ "$state" = "done $sum" ] && [ $fresh = 0 ]; then echo "reusing the finished run on the second Mac (same tools and fixtures)"
  else
    local spec=("fixtures/$CHECK_BASE.wav=$CHECK_MD5_base" "fixtures/$CHECK_BASE.wav.json=" "sources/soak-3700-seed1.wav=$CHECK_MD5_source")
    for i in $CHECK_COPIES; do
      local m="CHECK_MD5_$i"
      spec+=("fixtures/$CHECK_BASE-inj$i.wav=${!m:-}" "fixtures/$CHECK_BASE-inj$i.wav.json=" "fixtures/$CHECK_BASE-inj$i.wav.faults.json=")
    done
    local bad; bad=$("${SSH[@]}" bash -s -- "$D" "${spec[@]}" <<'EOS'
cd "$1" 2>/dev/null || { echo "BAD ~/$1 does not exist"; exit 0; }; shift
for s in "$@"; do f="${s%%=*}"; m="${s#*=}"
  if [ ! -f "$f" ]; then echo "BAD missing: $f"
  elif [ -n "$m" ] && [ "$(md5 -q "$f")" != "$m" ]; then echo "BAD md5 differs: $f"; fi
done
EOS
) || { echo "lost the second Mac ($M); it may be asleep"; exit 3; }
    if grep -q '^BAD' <<< "$bad"; then echo "fixtures on the second Mac (~/$D):"; grep '^BAD' <<< "$bad" | sed 's/^BAD /  /'; exit 3; fi
    "${SSH[@]}" "mkdir -p '$D/tmp/check'" || exit 3
    rsync -a --delete --exclude __pycache__ "$ROOT/tools/" "${M}:$D/tmp/check/tools/" || exit 3
    rsync -a "$ROOT/check-fixtures.conf" "$RUN/mule_check.sh" "${M}:$D/tmp/check/" || exit 3
    local started; started=$("${SSH[@]}" bash -s -- "$D" "$sum" <<'EOS'
cd "$1" || exit 1; L=tmp/queue.lock
find "$L" -maxdepth 0 -mmin +10 -exec rmdir {} \; 2>/dev/null
mkdir "$L" 2>/dev/null || { echo LOCKED; exit 0; }; trap 'rmdir "$L"' EXIT
if [ -f tmp/check/pid ] && kill -0 "$(cat tmp/check/pid)" 2>/dev/null; then echo CHECK; exit 0; fi
n=0; for f in tmp/jobs/*; do [ -e "$f" ] || continue; if kill -0 "${f##*/}" 2>/dev/null; then n=$((n+1)); else rm -f "$f"; fi; done
[ $n = 0 ] || { echo "JOBS $n"; exit 0; }
rm -f tmp/check/done && echo "$2" > tmp/check/checksum && (nohup bash tmp/check/mule_check.sh "$PWD" < /dev/null > tmp/check/mule_check.log 2>&1 & echo $! > tmp/check/pid) && echo STARTED
EOS
) || { echo "lost the second Mac ($M); it may be asleep"; exit 3; }
    case "$started" in
      STARTED) ;;
      LOCKED) echo "another analysis or check is starting on the second Mac; try again in a minute"; exit 2 ;;
      CHECK) echo "another check started on the second Mac meanwhile; try again when it has finished"; exit 2 ;;
      "JOBS "*) echo "the second Mac is busy: ${started#JOBS } analysis jobs are running there; try again later"; exit 2 ;;
      *) echo "could not start the check on the second Mac"; exit 3 ;;
    esac
    echo "started the check on the second Mac (about an hour); progress every 30 s. Interrupt and run soak.sh check again to resume."
  fi

  local shown=0 out lines status
  while :; do
    out=$("${SSH[@]}" bash -s -- "$D" <<'EOS'
cd "$1/tmp/check" || exit 1
cat progress 2>/dev/null
if [ -f done ]; then echo "@@done"; elif [ -f pid ] && kill -0 "$(cat pid)" 2>/dev/null; then echo "@@running"; else echo "@@stopped"; fi
EOS
) || { echo "lost the second Mac ($M); run soak.sh check again to resume"; exit 3; }
    status=$(tail -1 <<< "$out"); lines=$(sed '$d' <<< "$out")
    if [ -n "$lines" ]; then
      local count; count=$(grep -c . <<< "$lines")
      [ "$count" -gt "$shown" ] && { sed -n "$((shown + 1)),\$p" <<< "$lines" | sed 's/^/  progress: /'; shown=$count; }
    fi
    [ "$status" = "@@done" ] && break
    [ "$status" = "@@stopped" ] && { echo "the check stopped without finishing; see ~/$D/tmp/check/mule_check.log on the second Mac"; echo "CHECK: FAIL"; exit 1; }
    sleep 30
  done

  local R="$SOAK_DATA/results/check"; rm -rf "$R"; mkdir -p "$R"
  local files=(progress summary table.txt selftest.txt base.txt) f
  for i in $CHECK_COPIES; do files+=("score$i.txt"); done
  for f in "${files[@]}"; do
    rsync -a "${M}:$D/tmp/check/$f" "$R/" 2>/dev/null && continue
    case "$f" in progress|summary) echo "could not copy $f from the second Mac; run soak.sh check again"; exit 3 ;; esac
    echo "(no $f on the second Mac)"
  done

  local k v
  while IFS='=' read -r k v; do case "$k" in GOT_[A-Z0-9_]*) printf -v "$k" '%s' "$v" ;; esac; done < "$R/summary"
  local pass=1 better=0
  compare() { # LABEL GOT EXPECTED eq|le
    local st got="$2"
    if ! [[ "$got" =~ ^[0-9]+$ ]]; then st=WORSE; got=missing
    elif [ "$got" -eq "$3" ]; then st=ok
    elif [ "$4" = le ] && [ "$got" -lt "$3" ]; then st=better; better=1
    else st=WORSE; fi
    [ "$st" = WORSE ] && pass=0
    printf '%-7s %s: got %s, expected %s\n' "$st" "$1" "$got" "$3"
  }
  local missing=""
  for f in selftest base $(for i in $CHECK_COPIES; do echo "copy$i"; done); do grep -q "^$f rc=" "$R/progress" || missing+=" $f"; done
  if [ -n "$missing" ]; then printf '%-7s %s\n' WORSE "commands that never finished:$missing"; pass=0
  else printf '%-7s %s\n' ok "all six commands finished"; fi
  compare "selftest exit status" "${GOT_SELFTEST_RC:-}" 0 eq
  compare "unmodified recording, incidents" "${GOT_BASE_INCIDENTS:-}" "$EXPECT_BASE_INCIDENTS" le
  compare "unmodified recording, unverifiable speakers" "${GOT_BASE_UNVERIFIABLE:-}" "$EXPECT_BASE_UNVERIFIABLE" le
  for i in $CHECK_COPIES; do
    local ef="EXPECT_FAULTS_$i" em="EXPECT_MISSED_$i" ex="EXPECT_EXTRA_$i" gf="GOT_FAULTS_$i" gm="GOT_MISSED_$i" gx="GOT_EXTRA_$i"
    compare "copy $i, faults injected" "${!gf:-}" "${!ef}" eq
    compare "copy $i, faults missed" "${!gm:-}" "${!em}" le
    compare "copy $i, incidents matching no fault" "${!gx:-}" "${!ex}" le
  done
  echo
  cat "$R/table.txt" 2>/dev/null
  echo "(outputs in $R)"
  [ $better = 1 ] && echo "Some scores are better than expected: update check-fixtures.conf (and the selftest's expectations) in the same change."
  if [ $pass = 1 ]; then echo "CHECK: PASS"; exit 0; else echo "CHECK: FAIL"; exit 1; fi
}

cmd="$1"; shift
case "$cmd" in
  setup) [ $# -eq 0 ] || { usage setup; exit 2; }; setup ;;
  speakers) speakers "$@" ;;
  placement) placement "$@" ;;
  record) [ $# -eq 2 ] || { usage record; exit 2; }; exec "$RUN/run.sh" "$1" "$2" ;;
  rollcalls) [ $# -eq 2 ] || { usage rollcalls; exit 2; }; exec python3 "$RUN/rollcalls.py" "$SOAK_DATA/runs/$1.wav.json" "$2" ;;
  analyze) analyze "$@" ;;
  check) check "$@" ;;
  *) usage; exit 2 ;;
esac
