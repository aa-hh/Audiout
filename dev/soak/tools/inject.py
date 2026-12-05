# /// script
# requires-python = ">=3.10"
# dependencies = ["numpy", "scipy"]
# ///
"""Faulty copies of a real group recording, made by taking one speaker's predicted sound out.

    inject.py make MAP.pkl REC --source SRC --out-dir DIR [--seed N] [--copies 4] [--from 180 --to 1150]
    inject.py score FAULTS.json RESULT.json [--baseline BASE.json]

MAP.pkl comes from `analyze.py REC ... --save-map MAP.pkl` on the unmodified recording: each speaker's
tracked timing and gain and its roll-call templates (blended in time as analyze.py blends them).

A speaker silent for L ms from mic time t: the recording minus that speaker's predicted sound for the
source it would have played whose direct sound reaches the mic in t..t+L. The room's echoes of that
stretch go with it; echoes of what it played before stay, as they do when a real speaker drops out.
A timing step of D ms from t: its predicted sound from t on taken out and put back D ms later (a
repeat when D > 0, a skip when D < 0); after STEP_S seconds it steps back.

Fault types (per speaker, 10 of each unless --per says otherwise):
  a  one speaker silent 11.6 ms        b  one speaker silent 23.2 ms     d  one speaker silent 100 ms
  c  every speaker except the Bluetooth one silent 11.6 ms at the same source time (capture drop)
  e  one speaker's timing stepped by 11.6 ms (sign random), stepping back STEP_S later; both counted
Faults in one copy are at least GAP_S apart. Ground truth: <copy>.wav.faults.json.
"""
import argparse
import json
import os
import pickle
import shutil
import sys

import numpy as np
from scipy import signal
from scipy.io import wavfile

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import analyze as AN          # noqa: E402
import calibrate as C         # noqa: E402
from calibrate import FS, PRE, IRLEN   # noqa: E402

GAP_S = 20.0
STEP_S = 10.0
LOSS_MS = {"a": 11.6, "b": 23.2, "c": 11.6, "d": 100.0}
STEP_MS = 11.6


class Model:
    def __init__(self, path, src):
        m = pickle.load(open(path, "rb"))
        self.alpha, self.beta, self.segs = m["map"]
        self.rc, self.names, self.src = m["rc"], m["names"], src

    def seg(self, n):
        return min(self.segs, key=lambda s: 0 if s[0] <= n < s[1] else min(abs(n - s[0]), abs(n - s[1])))

    def tr(self, name, n):
        return self.seg(n)[2][name]

    def arrival(self, name, s_pos):
        """Mic sample where the direct sound of source position s_pos from this speaker arrives."""
        n = (s_pos - self.beta) / self.alpha
        for _ in range(4):
            n = (s_pos - self.beta) / self.alpha + float(AN.tau_at(self.tr(name, n), n))
        return n

    def sound(self, name, a, b, keep, extra=0.0):
        """Speaker `name`'s predicted sound on mic samples a..b, from the source it plays where
        keep(direct-arrival sample, source position) is true; timing moved by `extra` samples."""
        k = self.names.index(name)
        tr = self.tr(name, (a + b) / 2)
        n = np.arange(a - (IRLEN - 1 - PRE), b + PRE)
        pos = self.alpha * (n - AN.tau_at(tr, n) - extra) + self.beta
        x = C.warp(self.src.get, pos) * keep(n, pos)
        s = self.seg((a + b) / 2)          # the templates that stretch was analysed with
        h = (s[3][name] if len(s) > 3 else AN.temps_at(self.rc, self.names, (a + b) / 2 / FS)[k]["h"]).astype(np.float64)
        return signal.oaconvolve(x, h, "valid") * np.interp(np.arange(a, b), tr["cen"], tr["aref"])


def plan(names, bt, per, t0, t1, copies, rng):
    units = []
    for n in names:
        for t in "abd":
            units += [{"type": t, "speaker": n} for _ in range(per)]
        units += [{"type": "e", "speaker": n} for _ in range((per + 1) // 2)]
    units += [{"type": "c"} for _ in range(per)]
    rng.shuffle(units)
    out = [[] for _ in range(copies)]
    for i, u in enumerate(units):
        out[i % copies].append(u)
    for lst in out:
        need = sum(GAP_S + (STEP_S if u["type"] == "e" else 0) for u in lst)
        slack = (t1 - t0) - need
        if slack < 0:
            raise SystemExit(f"{len(lst)} faults do not fit in {t1 - t0:.0f} s; use more --copies")
        gaps = rng.dirichlet(np.ones(len(lst) + 1)) * slack
        t = t0
        for u, g in zip(lst, gaps):
            t += g
            u["t"] = round(float(t), 3)
            t += GAP_S + (STEP_S if u["type"] == "e" else 0)
    return out


def make(a):
    src = C.Audio(a.source)
    M = Model(a.map, src)
    bt = a.bluetooth
    rng = np.random.default_rng(a.seed)
    copies = plan(M.names, bt, a.per, a.t0, a.t1, a.copies, rng)
    rec = C.Audio(a.rec)
    os.makedirs(a.out_dir, exist_ok=True)
    for ci, lst in enumerate(copies):
        y = rec.get(0, rec.n)
        truth = []
        for u in lst:
            t = int(u["t"] * FS)
            if u["type"] in "abd":
                L = int(round(LOSS_MS[u["type"]] / 1000 * FS))
                lo, hi = t - PRE - 64, t + L + IRLEN
                y[lo:hi] -= M.sound(u["speaker"], lo, hi, lambda n, p: (n >= t) & (n < t + L))
                truth.append({"t": u["t"], "type": u["type"], "kind": "silence", "speaker": u["speaker"],
                              "dur_ms": LOSS_MS[u["type"]]})
            elif u["type"] == "c":
                L = int(round(LOSS_MS["c"] / 1000 * FS))
                ref = next(n for n in M.names if n != bt)
                s_pos = M.alpha * (t - float(AN.tau_at(M.tr(ref, t), t))) + M.beta   # source time at t for ref
                for n_ in M.names:
                    if n_ == bt:
                        continue
                    na = M.arrival(n_, s_pos)
                    lo, hi = int(na) - PRE - 64, int(na) + L + IRLEN
                    y[lo:hi] -= M.sound(n_, lo, hi, lambda n, p: (p >= s_pos) & (p < s_pos + L * M.alpha))
                    truth.append({"t": round(na / FS, 4), "type": "c", "kind": "silence", "speaker": n_,
                                  "dur_ms": LOSS_MS["c"], "source_s": round(s_pos / FS, 4)})
            else:
                D = float(rng.choice([-1, 1])) * STEP_MS
                Ds = D / 1000 * FS
                tb = t + int(STEP_S * FS)
                lo, hi = t - PRE - 64, tb + IRLEN + int(abs(Ds)) + 64
                keep = lambda n, p: (n >= t) & (n < tb)
                y[lo:hi] += M.sound(u["speaker"], lo, hi, keep, Ds) - M.sound(u["speaker"], lo, hi, keep)
                truth.append({"t": u["t"], "type": "e", "kind": "step", "speaker": u["speaker"], "dur_ms": 0,
                              "delta_ms": D})
                truth.append({"t": round(tb / FS, 3), "type": "e", "kind": "step", "speaker": u["speaker"],
                              "dur_ms": 0, "delta_ms": -D})
        out = os.path.join(a.out_dir, f"{os.path.splitext(os.path.basename(a.rec))[0]}-inj{ci}.wav")
        wavfile.write(out, FS, y.astype(np.float32))
        if os.path.exists(a.rec + ".json"):
            shutil.copy(a.rec + ".json", out + ".json")
        json.dump(sorted(truth, key=lambda f: f["t"]), open(out + ".faults.json", "w"), indent=1)
        print(f"{out}: {len(truth)} faults")


def events_of(res):
    return [e for inc in res["incidents"] for e in inc["events"]]


def score(a):
    truth = json.load(open(a.faults))
    res = json.load(open(a.result))
    ev = [e for e in events_of(res) if e["detector"] != "timing_drift"]
    base = [e for e in events_of(json.load(open(a.baseline)))] if a.baseline else []
    used = set()
    rows = []
    for f in truth:
        if f["kind"] == "silence":
            lo, hi = f["t"] - 0.05, f["t"] + f["dur_ms"] / 1000 + 0.05
        else:
            lo, hi = f["t"] - 0.3, f["t"] + 0.3
        near = [i for i, e in enumerate(ev) if e["t"] <= hi and e["end"] >= lo]
        mine = [i for i in near if ev[i].get("speaker") == f["speaker"]]
        if f["kind"] == "step":
            jumps = [i for i in mine if ev[i]["detector"] == "time_jump"]
            mine = jumps or mine
        used.update(near)
        hit = min(mine, key=lambda i: abs(ev[i]["t"] - f["t"])) if mine else None
        rows.append({**f, "found": hit is not None, "other_only": bool(near) and hit is None,
                     "err_ms": round((ev[hit]["t"] - f["t"]) * 1000, 1) if hit is not None else None,
                     "detector": ev[hit]["detector"] if hit is not None else None})
    # an event just after a loss (its echo, 0.5 s) or around a step (the tracker settling, 1 s) is that
    # fault's own consequence: counted apart, not as a false incident
    near = lambda e: any((f["t"] - 0.1 <= e["t"] <= f["t"] + f["dur_ms"] / 1000 + 0.5) if f["kind"] == "silence"
                         else abs(e["t"] - f["t"]) <= 1.0 for f in truth)
    rest = [e for i, e in enumerate(ev) if i not in used and not any(abs(e["t"] - b["t"]) < 0.5 for b in base)]
    side = [e for e in rest if near(e)]
    extra = [e for e in rest if not near(e)]
    out = {"rows": rows, "extra": extra, "side": side}
    if a.json:
        json.dump(out, open(a.json, "w"), indent=1)
    for r in rows:
        if not r["found"]:
            print(f"  MISSED {r['type']} {r['speaker']:<10} t={r['t']:8.3f}" + ("  (found on another speaker only)" if r["other_only"] else ""))
    print(f"  events next to a fault (its echo or the tracker settling): {len(side)}")
    print(f"  incidents matching no fault and not in the unmodified run: {len(extra)}")
    for e in extra:
        print(f"    extra {e['t']:.3f} s {e.get('speaker')} {e['detector']}")


def table(paths):
    rows = [r for p in paths for r in json.load(open(p))["rows"]]
    extra = sum(len(json.load(open(p))["extra"]) for p in paths)
    side = sum(len(json.load(open(p)).get("side", [])) for p in paths)
    spk = sorted({r["speaker"] for r in rows})
    print(f"{'speaker':<10} " + " ".join(f"{t:>22}" for t in "abcde"))
    for s in spk:
        cells = []
        for t in "abcde":
            rr = [r for r in rows if r["speaker"] == s and r["type"] == t]
            if not rr:
                cells.append(f"{'-':>22}")
                continue
            f = [r for r in rr if r["found"]]
            err = np.abs([r["err_ms"] for r in f]) if f else np.array([np.nan])
            cells.append(f"{len(f):>3}/{len(rr):<3} err {np.nanmedian(err):5.1f}/{np.nanmax(err):5.1f} ms")
        print(f"{s:<10} " + " ".join(cells))
    print(f"(cells: found on the right speaker/injected, timing error median/max; events next to a fault: {side}; "
          f"false incidents in all copies: {extra})")


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = ap.add_subparsers(dest="cmd", required=True)
    m = sub.add_parser("make")
    m.add_argument("map")
    m.add_argument("rec")
    m.add_argument("--source", required=True)
    m.add_argument("--out-dir", required=True)
    m.add_argument("--seed", type=int, default=1)
    m.add_argument("--copies", type=int, default=4)
    m.add_argument("--per", type=int, default=10)
    m.add_argument("--bluetooth", default="bose")
    m.add_argument("--from", dest="t0", type=float, default=180.0)
    m.add_argument("--to", dest="t1", type=float, default=1150.0)
    s = sub.add_parser("score")
    s.add_argument("faults")
    s.add_argument("result")
    s.add_argument("--baseline")
    s.add_argument("--json")
    t = sub.add_parser("table")
    t.add_argument("scores", nargs="+")
    a = ap.parse_args()
    {"make": make, "score": score, "table": lambda a: table(a.scores)}[a.cmd](a)


if __name__ == "__main__":
    main()
