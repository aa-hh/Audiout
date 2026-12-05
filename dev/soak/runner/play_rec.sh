#!/bin/bash
# play_rec.sh OUTPREFIX SOURCE.wav SECONDS : record mic (native, integrity-checked) for SECONDS while playing SOURCE; marks in OUTPREFIX.marks
# OUTPREFIX.r0 holds the epoch time of the recording's first sample: an estimate while it records, the recorder's own value after.
set -u; here="$(cd "$(dirname "$0")" && pwd)"; . "$here/env.sh"; out="$1"; src="$2"; secs="$3"; rec="$SOAK_DATA/bin/micrec2"
if [ ! -x "$rec" ] || [ "$rec" -ot "$here/micrec2.swift" ]; then echo "play_rec.sh: $rec is missing or older than micrec2.swift: run soak.sh setup" >&2; exit 2; fi
if [ -e "$out.wav" ]; then echo "play_rec.sh: $out.wav already exists: pick another name" >&2; exit 2; fi
[ -f "$src" ] || { echo "play_rec.sh: no signal at $src: run soak.sh setup" >&2; exit 2; }
: > "$out.marks"
python3 -c 'import time;print(time.time())' > "$out.r0"
"$rec" "$out.wav" "$secs" > "$out.rec.log" 2>&1 & REC=$!
sleep 3; "$here/mark.sh" "$out.marks" play_start; afplay "$src" & AP=$!
wait $REC; RC=$?; kill $AP 2>/dev/null; "$here/mark.sh" "$out.marks" end
python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["first_sample_wallclock"])' "$out.wav.json" > "$out.r0.new" 2>/dev/null && mv "$out.r0.new" "$out.r0" || rm -f "$out.r0.new"
cat "$out.rec.log"; echo "recorder rc=$RC"; cat "$out.marks"
