#!/bin/bash
# mule_check.sh DIR : the detector self-check, run on the second Mac from DIR by soak.sh check, which has
# just copied tools/, check-fixtures.conf and this script into DIR/tmp/check/. Runs the selftest and the
# analyzer on the fixture recording and its four faulty copies, three at a time, then scores the copies.
# Each finished command appends "NAME rc=N HH:MM" to tmp/check/progress; tmp/check/done marks the end.
# (mule_check.sh DIR one NAME runs one of the six commands; the main run calls itself that way.)
export PATH=/opt/homebrew/bin:$HOME/.local/bin:$PATH VECLIB_MAXIMUM_THREADS=2 OMP_NUM_THREADS=2 OPENBLAS_NUM_THREADS=2
cd "$1" || exit 1; C="$PWD/tmp/check"; . "$C/check-fixtures.conf"
export TMPDIR="$C/scratch" SOAK_TMP="$C/st"
SRC=sources/soak-3700-seed1.wav

if [ "${2:-}" = one ]; then
  n="$3"
  case "$n" in
    selftest) nice -n 10 uv run -q "$C/tools/selftest.py" $CHECK_SELFTEST_ROWS > "$C/selftest.txt" 2>&1 ;;
    base) nice -n 10 uv run -q "$C/tools/analyze.py" "fixtures/$CHECK_BASE.wav" --source "$SRC" $CHECK_ARGS --json "$C/base.json" > "$C/base.txt" 2>&1 ;;
    copy*) nice -n 10 uv run -q "$C/tools/analyze.py" "fixtures/$CHECK_BASE-inj${n#copy}.wav" --source "$SRC" $CHECK_ARGS --json "$C/$n.json" > "$C/$n.txt" 2>&1 ;;
  esac
  echo "$n rc=$? $(date +%H:%M)" >> "$C/progress"; exit 0
fi

echo $$ > "$C/pid"
find "$C" -mindepth 1 -maxdepth 1 ! -name tools ! -name check-fixtures.conf ! -name mule_check.sh ! -name checksum \
  ! -name pid ! -name mule_check.log -exec rm -rf {} +
mkdir -p "$TMPDIR" "$SOAK_TMP"
printf '%s\n' selftest base $(for i in $CHECK_COPIES; do echo "copy$i"; done) | xargs -P 3 -n 1 bash "$C/mule_check.sh" "$PWD" one

: > "$C/summary"
t=$(grep '^total:' "$C/base.txt" | tail -1)
echo "GOT_BASE_INCIDENTS=$(echo "$t" | sed -n 's/^total: \([0-9]*\) incidents.*/\1/p')" >> "$C/summary"
echo "GOT_BASE_UNVERIFIABLE=$(echo "$t" | sed -n 's/.*, \([0-9]*\) unverifiable speakers.*/\1/p')" >> "$C/summary"
for i in $CHECK_COPIES; do
  F="fixtures/$CHECK_BASE-inj$i.wav.faults.json"
  nice -n 10 uv run -q "$C/tools/inject.py" score "$F" "$C/copy$i.json" --baseline "$C/base.json" --json "$C/score$i.json" > "$C/score$i.txt" 2>&1
  echo "GOT_FAULTS_$i=$(python3 -c 'import json, sys; print(len(json.load(open(sys.argv[1]))))' "$F")" >> "$C/summary"
  echo "GOT_MISSED_$i=$(grep -c MISSED "$C/score$i.txt")" >> "$C/summary"
  echo "GOT_EXTRA_$i=$(sed -n 's/.*incidents matching no fault and not in the unmodified run: \([0-9]*\)$/\1/p' "$C/score$i.txt")" >> "$C/summary"
done
nice -n 10 uv run -q "$C/tools/inject.py" table $(for i in $CHECK_COPIES; do echo "$C/score$i.json"; done) > "$C/table.txt" 2>&1
echo "GOT_SELFTEST_RC=$(sed -n 's/^selftest rc=\([0-9]*\) .*/\1/p' "$C/progress")" >> "$C/summary"
rm -rf "$C/scratch" "$C/st"
rm -f "$C/pid"
date > "$C/done"
