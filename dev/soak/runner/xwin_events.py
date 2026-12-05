"""xwin_events.py REC.wav OFFSET T:LABEL ... : xwin.py's numbers for the 2.8 s around each time T."""
import subprocess, sys, os
here = os.path.dirname(os.path.abspath(__file__)); sys.path.insert(0, here)
import soakconf
rec = sys.argv[1]; off = sys.argv[2]; src = soakconf.get("SOAK_SOURCE")
for spec in sys.argv[3:]:
    t, lab = spec.split(":", 1); t = float(t)
    r = subprocess.run(["uv", "run", "-q", os.path.join(here, "xwin.py"), rec, src, off, str(t - 1.2), str(t + 1.6), "100", "50"], capture_output=True, text=True)
    if r.returncode: sys.exit(r.stderr.strip())
    lines = r.stdout.splitlines(); cols = lines[0].split()[2:] if lines else []; out = lines[1:]
    v = [[float(x) for x in l.split()] for l in out]
    if not v: print(lab, "no data"); continue
    lv = [r[1] for r in v]
    print("%-36s level %.1f..%.1f | lowest presence dB: " % ("%s @ %.2f" % (lab, t), min(lv), max(lv))
          + "  ".join("%s %+5.1f" % (c, min(r[2 + i] for r in v)) for i, c in enumerate(cols)))
