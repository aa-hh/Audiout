# /// script
# requires-python = ">=3.10"
# dependencies = ["numpy", "scipy"]
# ///
"""placement.py RESULT.json OUTPUT.txt : judge where the configured speakers stand, from one analyzer run
(--json RESULT.json, its printed output saved as OUTPUT.txt). Writes each speaker's arrival (ms after the
earliest speaker), roll-call level and fit into speakers.conf, prints a table, then any warnings.
Exit 0 = no warning, 1 = a warning, 2 = error."""
import json, math, os, re, sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "tools"))
sys.path.insert(0, HERE)
import analyze as AN          # noqa: E402  (only for its limits)
import calibrate as C         # noqa: E402
import soakconf               # noqa: E402

NEAR, SAME, MIN_FIT = AN.NEAR_OTHER_MS, AN.SAME_SPOT_MS, C.MIN_SRR_DB


def fail(msg):
    print(f"placement.py: {msg}", file=sys.stderr)
    sys.exit(2)


def main():
    if len(sys.argv) != 3:
        fail("usage: placement.py RESULT.json OUTPUT.txt")
    res = json.load(open(sys.argv[1]))["speakers"]
    text = open(sys.argv[2], errors="replace").read()
    sp = soakconf.speakers()
    if not sp:
        fail("no speakers configured: run soak.sh speakers")
    arr, lvl, fit = {}, {}, {}
    for s in sp:
        n = s["name"]
        if n not in res:
            fail(f"{n} is configured but missing from {sys.argv[1]}")
        a = res[n].get("arrival_ms")
        fits = res[n].get("rollcall_fit_db") or []
        m = re.search(rf"^roll call {re.escape(n)} \S+ s: best stretch .*? explains (-?[0-9.]+) dB, level (-?[0-9.]+) dBFS",
                      text, re.M)
        if a is None or (isinstance(a, float) and math.isnan(a)) or not fits or not m:
            fail(f"{n}: no arrival, roll-call fit or roll-call level in the analyzer output (did its roll call fail?)")
        arr[n], fit[n], lvl[n] = float(a), float(fits[0]), float(m.group(2))
    first = min(arr.values())
    for n in arr:
        arr[n] -= first
    for s in sp:
        n = s["name"]
        s["arrival_ms"], s["level_dbfs"], s["fit_db"] = f"{arr[n]:.2f}", f"{lvl[n]:.1f}", f"{fit[n]:.1f}"
    soakconf.write(sp)

    print(f"{'speaker':<14} {'arrival ms':>10} {'level dBFS':>10} {'fit dB':>7} {'distance_m':>10}")
    for s in sorted(sp, key=lambda s: arr[s["name"]]):
        n = s["name"]
        print(f"{n:<14} {arr[n]:>10.2f} {lvl[n]:>10.1f} {fit[n]:>7.1f} {s['distance_m'] or '-':>10}")
    warned = False
    names = [s["name"] for s in sp]
    for i, a in enumerate(names):
        for b in names[i + 1:]:
            d = abs(arr[a] - arr[b])
            if d < NEAR:
                q = a if lvl[a] < lvl[b] else b
                print(f"WARNING: {a} and {b} arrive {d:.2f} ms apart; the analyzer cannot tell speakers apart "
                      f"under {NEAR:g} ms. Move {q}.")
                warned = True
            elif d < SAME:
                print(f'note: {a} and {b} arrive {d:.2f} ms apart (under {SAME:g} ms): a fault after a room change '
                      f'is reported as "one of" these two.')
    for n in names:
        if fit[n] < MIN_FIT:
            print(f"WARNING: {n}'s roll call explains only {fit[n]:.1f} dB (under {MIN_FIT:g} dB): it cannot be "
                  f"verified. Move it closer to the microphone or raise its volume.")
            warned = True
    return 1 if warned else 0


if __name__ == "__main__":
    sys.exit(main())
