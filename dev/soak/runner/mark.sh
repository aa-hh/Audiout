#!/bin/bash
# mark.sh MARKFILE LABEL  -> appends "LABEL <epoch>"
python3 -c 'import sys,time;open(sys.argv[1],"a").write(f"{sys.argv[2]} {time.time():.3f}\n")' "$1" "$2"
