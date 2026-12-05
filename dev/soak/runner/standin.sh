#!/bin/bash
# standin.sh ap1|ap2 start|stop [TARGET]
# Announces (or withdraws) a stand-in speaker entry "Race Test" from this Mac that points at a REAL
# speaker, so a test can decide the order in which the app sees its AirPlay 1 and AirPlay 2 listings.
# No root needed (dns-sd -P). The stand-in has its own made-up device id; sound comes from the real speaker.
#   ap1 = _raop._tcp listing, ap2 = _airplay._tcp listing. Each start/stop is logged to runs/standin.log
#   with a wall-clock time. Always stop both when done: bash runner/standin.sh all stop
set -u; . "$(dirname "$0")/env.sh"; cd "$SOAK_DATA" || exit 1; mkdir -p runs; what="$1"; act="$2"; tgt="${3:-${SOAK_STANDIN_DEFAULT:-}}"
ID="02AAAA000001"; IDC="02:AA:AA:00:00:01"; NAME="Race Test"; HOST="race-test-speaker.local"
stamp() { python3 -c 'import sys,time,datetime;t=time.time();print("%.3f %s %s"%(t,datetime.datetime.utcfromtimestamp(t).strftime("%H:%M:%S.%f")[:-3]+"Z"," ".join(sys.argv[1:])))' "$@" >> runs/standin.log; }
start() { # $1 = ap1|ap2
  [ -n "$tgt" ] || { echo "standin.sh: no TARGET given and SOAK_STANDIN_DEFAULT is not set"; exit 2; }
  [[ "$tgt" =~ ^[A-Za-z0-9_]+$ ]] || { echo "standin.sh: TARGET must be letters, digits or _"; exit 2; }
  local v n; for v in IP AP1TXT AP2TXT; do n="SOAK_STANDIN_${tgt}_$v"; [ -n "${!n:-}" ] || { echo "standin.sh: $n is not set"; exit 2; }; done
  n="SOAK_STANDIN_${tgt}_IP"; IP="${!n}"; n="SOAK_STANDIN_${tgt}_AP1TXT"; read -ra AP1TXT <<< "${!n}"
  n="SOAK_STANDIN_${tgt}_AP2TXT"; read -ra AP2TXT <<< "deviceid=$IDC ${!n}"
  [ -f runs/standin.$1.pid ] && kill -0 "$(cat runs/standin.$1.pid)" 2>/dev/null && { echo "$1 already announced"; return; }
  if [ "$1" = ap1 ]; then nohup dns-sd -P "$ID@$NAME" _raop._tcp local 7000 "$HOST" "$IP" "${AP1TXT[@]}" > runs/standin.ap1.out 2>&1 &
  else nohup dns-sd -P "$NAME" _airplay._tcp local 7000 "$HOST" "$IP" "${AP2TXT[@]}" > runs/standin.ap2.out 2>&1 & fi
  echo $! > runs/standin.$1.pid; stamp "$1" start "$tgt"; echo "$1 announced for $tgt"; }
stop() { [ -f runs/standin.$1.pid ] && kill "$(cat runs/standin.$1.pid)" 2>/dev/null; rm -f runs/standin.$1.pid; stamp "$1" stop; echo "$1 withdrawn"; }
case "$what" in all) for w in ap1 ap2; do "$act" $w; done ;; ap1|ap2) "$act" "$what" ;; *) echo "usage: standin.sh ap1|ap2|all start|stop [TARGET]"; exit 2 ;; esac
