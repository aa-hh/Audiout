#!/bin/bash
# mule_queue.sh RUN JOBFILE : JOBFILE lines are "TAG analyze-args"; runs them on the second Mac three at a
# time with two math threads each (eight at once drove its load over 250). Results: results/RUN-TAG/.
# Refuses (exit 2) while soak.sh check runs there, or when it would put more than 3 analysis jobs there.
set -u; . "$(dirname "$0")/env.sh"; need_mule; cd "$SOAK_DATA" || exit 1; M="$SOAK_MULE"; D="$SOAK_MULE_DIR"; run="$1"; jobs="$2"
n=$(grep -c . "$jobs"); want=$(( n < 3 ? n : 3 ))
rsync -a --partial -L "runs/$run.wav" "runs/$run.wav.json" "${M}:$D/runs/" || exit 2
# The code goes to a folder named after its checksum, so a later start never replaces files a running queue uses.
sum=$(cat "$SOAK_ROOT"/tools/*.py "$SOAK_ROOT/runner/mule_job.sh" | shasum | cut -c1-12); T="tmp/tools-$sum"
rsync -a --exclude __pycache__ "$SOAK_ROOT/tools/" "$SOAK_ROOT/runner/mule_job.sh" "${M}:$D/$T/" || exit 2
scp -q "$jobs" "${M}:$D/tmp/queue-$run.txt" || exit 2
# Count and start under one lock, held until the new jobs' markers exist, so two starts cannot both pass the limit.
res=$(ssh -o BatchMode=yes "$M" bash -s -- "$D" "$run" "$want" "$T" <<'EOS'
cd "$1" || exit 1; run="$2"; want="$3"; T="$4"; L=tmp/queue.lock
find "$L" -maxdepth 0 -mmin +10 -exec rmdir {} \; 2>/dev/null
mkdir "$L" 2>/dev/null || { echo locked; exit 0; }; trap 'rmdir "$L"' EXIT
if [ -f tmp/check/pid ] && kill -0 "$(cat tmp/check/pid)" 2>/dev/null; then echo check; exit 0; fi
count() { n=0; for f in tmp/jobs/*; do [ -e "$f" ] || continue; if kill -0 "${f##*/}" 2>/dev/null; then n=$((n+1)); else rm -f "$f"; fi; done; echo $n; }
busy=$(count)
[ $(( busy + want )) -gt 3 ] && { echo "full $busy"; exit 0; }
touch "$T"; find tmp -maxdepth 1 -name 'tools-*' -mtime +2 -exec rm -rf {} + 2>/dev/null
(nohup sh -c 'sed -n "/[^[:space:]]/s/^/$1 /p" "tmp/queue-$1.txt" | xargs -P 3 -L 1 bash "$2/mule_job.sh" "$PWD"' _ "$run" "$T" < /dev/null > "tmp/queue-$run.log" 2>&1 &)
i=0; while [ "$(count)" -lt $(( busy + want )) ] && [ $i -lt 30 ]; do sleep 1; i=$((i+1)); done
echo started
EOS
) || { echo "mule_queue.sh: cannot reach the second Mac ($M)"; exit 2; }
case "$res" in
  started) ;;
  locked) echo "mule_queue.sh: another analysis or check is starting on the second Mac; try again in a minute"; exit 2 ;;
  check) echo "mule_queue.sh: soak.sh check is running on the second Mac; try again when it has finished"; exit 2 ;;
  "full "*) echo "mule_queue.sh: ${res#full } analysis jobs already run on the second Mac; $want more would pass the limit of 3"; exit 2 ;;
  *) echo "mule_queue.sh: could not start the jobs on the second Mac"; exit 2 ;;
esac
echo "queued on the second Mac: $n jobs for $run"
