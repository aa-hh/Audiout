# /// script
# requires-python = ">=3.10"
# dependencies = ["numpy", "scipy"]
# ///
"""Offline self-test: simulated rooms and speakers, no sound played, no mic used.

    selftest.py [ROW ...]      rows: a b c d d2 e f g h i j k l m n o (default: all)

Each simulated speaker = source, own timing (direct delay + slow +-0.3 ms
wander), optional AAC 128 kb/s round trip (stands in for Bluetooth), own
room response (exponentially decaying random reflections, RT60 0.4 s, direct
and reverberant energy equal), own gain. The mix gets pink room noise 35 dB
under the loudest speaker, a +60 ppm clock offset, and is scaled to peak near
-20 dBFS. Templates come from separate simulated roll calls: each speaker alone,
a different source and noise, same room. Prints one table.
"""
import os
import subprocess
import sys
import tempfile
import time

import numpy as np
from scipy import signal
from scipy.io import wavfile

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import analyze as AN          # noqa: E402
import calibrate as C         # noqa: E402
import make_signal as MS      # noqa: E402

FS = 48000
PPM = 60.0
GROUP_LATENCY = 0.35          # group plays later than the roll call did
LEAD = 1.0                    # recording starts this long before playback
TMP = os.environ.get("SOAK_TMP") or tempfile.mkdtemp(prefix="soak-selftest-")
REQ_GROUP = {"silence30", "silence100", "silence300", "stutter", "skip", "level_drop"}
FOUND_ONLY = {"silence10", "click", "noise_burst"}


def key(f):
    return f["kind"] + (str(f["dur_ms"]) if f["kind"] == "silence" else "")


def room_ir(seed, double=None):
    rng = np.random.default_rng(seed)
    n = int(0.5 * FS)
    t = np.arange(n) / FS
    rev = rng.standard_normal(n) * np.exp(-6.9 * t / 0.4)
    rev[: int(0.001 * FS)] = 0
    rev *= 1 / np.sqrt(np.sum(rev ** 2))          # reverberant energy = direct energy
    rev[0] = 1.0
    if double:                                    # a second strong arrival (ms, amplitude)
        rev[int(double[0] / 1000 * FS)] += double[1]
    return rev


def aac(x):
    a, b = os.path.join(TMP, "aac_in.wav"), os.path.join(TMP, "aac.m4a")
    wavfile.write(a, FS, x.astype(np.float32))
    subprocess.run([C.FFMPEG, "-v", "error", "-y", "-i", a, "-c:a", "aac", "-b:a", "128k", b], check=True)
    r = subprocess.run([C.FFMPEG, "-v", "error", "-i", b, "-f", "f32le", "-ac", "1", "-ar", str(FS), "-"],
                       capture_output=True, check=True)
    y = np.frombuffer(r.stdout, np.float32).astype(np.float64)
    return np.pad(y, (0, max(0, len(x) - len(y))))[: len(x)]


def speaker_out(spk, src, n, latency, extra=None):
    """What one speaker contributes at the mic, before gain scaling, over n samples of recording."""
    t = np.arange(n) / FS
    rng = np.random.default_rng(spk["seed"] + 7)
    per, ph = rng.uniform(50, 80), rng.uniform(0, 2 * np.pi)
    wander = 0.0003 * np.sin(2 * np.pi * t / per + ph)
    d = spk["delay_ms"] / 1000 + latency + LEAD + wander + (extra(t) if extra else 0)
    pos = (t / (1 + PPM * 1e-6) - d) * FS
    x = C.warp(lambda i0, i1: _get(src, i0, i1), pos)
    if spk.get("gate") is not None:
        x *= spk["gate"](t)
    if spk.get("aac"):
        x = aac(x)
    y = signal.oaconvolve(x, room_ir(spk["seed"], spk.get("double")))[:n]
    if spk.get("lam") is not None:              # the room changes: blend towards a second response
        lam = spk["lam"](t)
        ir2 = room_ir(spk["seed"], spk["double2"]) if spk.get("double2") else room_ir(spk["seed"] + 1000)
        y = (1 - lam) * y + lam * signal.oaconvolve(x, ir2)[:n]
    return y * 10 ** (spk["gain_db"] / 20)


def _get(src, i0, i1):
    out = np.zeros(i1 - i0)
    a, b = max(i0, 0), min(i1, len(src))
    if b > a:
        out[a - i0:b - i0] = src[a:b]
    return out


def pink(n, seed):
    return signal.lfilter(MS.PINK_B, MS.PINK_A, np.random.default_rng(seed).standard_normal(n))


def write(path, x):
    wavfile.write(path, FS, x.astype(np.float32))
    return path


class Scene:
    def __init__(self, speakers, dur, noise_seed=5):
        self.speakers, self.dur, self.noise_seed = speakers, dur, noise_seed
        self.src = MS.generate(dur, seed=11)
        self.src_path = os.path.join(TMP, f"src{int(dur)}.wav")
        if not os.path.exists(self.src_path):
            MS.write_wav(self.src_path, [self.src])
        self.scale = None

    def mix(self, sources=None, extras=None, add=None, name="mix"):
        n = int((self.dur + LEAD + GROUP_LATENCY + 1.0) * FS)
        outs = []
        for i, s in enumerate(self.speakers):
            src = sources[i] if sources and sources[i] is not None else self.src
            outs.append(speaker_out(s, src, n, GROUP_LATENCY, (extras or {}).get(i)))
        loud = max(np.sqrt(np.mean(o ** 2)) for o in outs)
        self.noise_rms = loud * 10 ** (-35 / 20)
        y = sum(outs)
        if add is not None:
            y = y + add(y)
        nz = pink(n, self.noise_seed)
        y = y + nz * self.noise_rms / np.sqrt(np.mean(nz ** 2))
        if self.scale is None:
            self.scale = 10 ** (-20 / 20) / np.abs(y).max()
        return write(os.path.join(TMP, name + ".wav"), y * self.scale)

    def templates(self):
        if self.scale is None:
            self.mix()
        paths = []
        roll = MS.generate(14, seed=101)
        rpath = os.path.join(TMP, "roll.wav")
        MS.write_wav(rpath, [roll])
        for i, s in enumerate(self.speakers):
            n = int(16 * FS)
            y = speaker_out(s, roll, n, 0.0)
            nz = pink(n, 900 + i)
            y = (y + nz * self.noise_rms / np.sqrt(np.mean(nz ** 2))) * self.scale
            rec = write(os.path.join(TMP, f"roll_{s['name']}.wav"), y)
            t = C.calibrate(C.Audio(rec), C.Audio(rpath), int(2 * FS), int(14 * FS), s["name"])
            p = os.path.join(TMP, f"{s['name']}.npz")
            C.save_template(t, p)
            paths.append(p)
        self.tpaths = paths
        return paths

    def run(self, rec, t0=None, t1=None):
        return AN.analyze(rec, self.src_path, self.tpaths, t0, t1)


def spk(name, gain, delay, seed, **kw):
    return {"name": name, "gain_db": gain, "delay_ms": delay, "seed": seed, **kw}


ONE = [spk("solo", 0, 5, 21)]
TWO = [spk("loud", 0, 6, 31), spk("quiet", -12, 19, 32)]
FOUR = [spk("s0", 0, 4, 41), spk("s5", -5, 11, 42), spk("s9aac", -9, 17, 43, aac=True), spk("s14", -14, 26, 44)]

ROWS = []


def row(name, desc, ok, detail):
    ROWS.append((name, desc, "PASS" if ok is True else ("FAIL" if ok is False else "INFO"), detail))
    print(f"[{name}] {ROWS[-1][2]} {desc}: {detail}", file=sys.stderr, flush=True)


def summary(res):
    return AN.verdict(res).replace("VERDICT: ", "")


def inc_list(res):
    return "; ".join(f"{i['start']:.2f}s {i['speaker']} {'/'.join(i['detectors'])}" for i in res["incidents"][:6])


def fault_row(name, desc, scene, faulty_idx, required_attr, required_found, best_effort_ok=True):
    srcs = [None] * len(scene.speakers)
    srcs[faulty_idx] = MS.apply_faults(scene.src[: int(120 * FS)])
    res = scene.run(scene.mix(srcs, name=name))
    spkname = scene.speakers[faulty_idx]["name"]
    ex, extra = AN.check_expect(res, MS.FAULTS, spkname)
    miss_req = [key(f) for f in ex if key(f) in required_attr and not (f["found"] and f["attributed"])]
    miss_found = [key(f) for f in ex if key(f) in required_found and not f["found"]]
    marks = " ".join(f"{key(f)}:{'A' if f['attributed'] else ('f' if f['found'] else '-')}" for f in ex)
    ok = not miss_req and not miss_found and not extra
    row(name, desc, ok, f"{marks} | extra {len(extra)}" + (f" [{inc_list({'incidents': extra})}]" if extra else ""))


ROOM_T = 240.0 + LEAD + GROUP_LATENCY       # rec time of the room change in rows j-l
ROOM_SHIFT = [0.25e-3, -0.40e-3, 0.30e-3, -0.45e-3]   # direct delays move as the laptop moves


def adaptive_rows(want):
    sc = Scene(FOUR, 600)
    sc.templates()

    def scene(step=True, extra_k=None):
        sp = [dict(s) for s in FOUR]
        if step:
            lam = lambda t: np.clip((t - ROOM_T) / 0.5, 0, 1)
        else:                                    # slow drift: 5 minutes from one room to the other
            lam = lambda t: np.clip((t - 120 - LEAD) / 300, 0, 1)
        ext = {}
        for i, s in enumerate(sp):
            s["lam"] = lam
            ext[i] = (lambda d, f: (lambda t: d * f(t)))(ROOM_SHIFT[i], lam)
        if extra_k:
            i, fn = extra_k
            ext[i] = (lambda a, b: (lambda t: a(t) + b(t)))(ext[i], fn)
        s2 = Scene(sp, 600)
        s2.scale, s2.tpaths = sc.scale, sc.tpaths
        return s2, ext

    def rc(res):
        return f"room changes at {res['room_changes_s']}"

    if "j" in want:
        s2, ext = scene()
        res = s2.run(s2.mix(extras=ext, name="j"))
        ok = len(res["room_changes_s"]) == 1 and summary(res) == "CLEAN"
        row("j", "4 speakers 10 min, room change at 4 min", ok, f"{summary(res)}, {rc(res)} {inc_list(res)}")
    if "k" in want:
        steps = [ROOM_T + 120 + 5 * i for i in range(3)]
        flt = [{"t": 300.3, "kind": "silence", "dur_ms": 30}, {"t": 320.3, "kind": "silence", "dur_ms": 100},
               {"t": 340.3, "kind": "skip", "dur_ms": 20}]
        s2, ext = scene(extra_k=(2, lambda t: 0.0116 * sum((t >= x) for x in steps)))
        srcs = [None] * 4
        srcs[2] = MS.apply_faults(sc.src, faults=flt)
        res = s2.run(s2.mix(srcs, extras=ext, name="k"))
        ex, extra = AN.check_expect(res, flt, "s9aac")
        jumps = []
        for x in steps:
            hit = [i for i in res["incidents"] for e in i["events"] if e["detector"] == "time_jump"
                   and abs(e["t"] - x) < 0.6 and abs(e["delta_ms"] - 11.6) < 1.0]
            jumps.append(hit[0] if hit else None)
        ok = all(f["found"] for f in ex) and all(jumps)
        detail = " ".join(f"{key(f)}:{'found on ' + '/'.join(f['found_on']) if f['found'] else 'MISSED'}" for f in ex)
        detail += " | +11.6 ms steps: " + " ".join(
            (f"{j['speaker']}" + (f"(one of {'/'.join(j['one_of'])})" if j.get("one_of") else "")) if j else "MISSED"
            for j in jumps)
        row("k", "as j + faults on the -9 dB speaker after the change", ok,
            f"{detail} | {rc(res)} | other incidents {len(extra) - sum(1 for j in jumps if j)}")
    if "l" in want:
        flt = [{"t": 400.3, "kind": "silence", "dur_ms": 11.6}]
        s2, ext = scene()
        res = s2.run(s2.mix([MS.apply_faults(sc.src, faults=flt)] * 4, extras=ext, name="l"))
        ex, extra = AN.check_expect(res, flt, "s0")
        row("l", "as j + 11.6 ms silence on all speakers after the change", all(f["found"] for f in ex),
            " ".join(f"silence:{'found on ' + '/'.join(f['found_on']) if f['found'] else 'MISSED'}" for f in ex)
            + f" | {rc(res)} | other incidents {len(extra)}")
    if "m" in want:
        s2, ext = scene(step=False)
        res = s2.run(s2.mix(extras=ext, name="m"))
        row("m", "4 speakers 10 min, room drifts over 5 min", summary(res) == "CLEAN",
            f"{summary(res)}, {rc(res)} {inc_list(res)}")


P_LOSSES = [("p0", 60.3, 11.6), ("p1", 90.3, 23.2), ("p2bt", 120.3, 11.6), ("p3", 150.3, 23.2),
            ("p1", 200.3, 11.6), ("p0", 230.3, 23.2), ("p3", 255.3, 11.6), ("p2bt", 270.3, 23.2)]


def p_row():
    """Four speakers within 3 dB of each other, like the real four-speaker run: one 240 ms later than the
    rest with its own clock drifting 6 ms over 5 min and an AAC round trip (Bluetooth), one wandering
    +-10 ms over 4 min, and the room's echo in the group half changed from the roll calls. Single-speaker
    silences of 11.6 and 23.2 ms; only those, and timing drift on the two drifting speakers, may be reported."""
    base = [spk("p0", 0, 4, 61), spk("p1", -2, 11, 62), spk("p2bt", -3, 240, 63, aac=True), spk("p3", -1, 26, 64)]
    sc = Scene(base, 300)
    sc.templates()
    T0 = LEAD + GROUP_LATENCY
    sp = [dict(s, lam=lambda t: 0.5 + 0 * t) for s in base]
    for name, t, d in P_LOSSES:
        i = [s["name"] for s in sp].index(name)
        old = sp[i].get("gate")
        sp[i]["gate"] = (lambda o, a, b: lambda tt: (o(tt) if o else 1.0) * ((tt < a) | (tt >= b)).astype(float))(
            old, T0 + t, T0 + t + d / 1000)
    s2 = Scene(sp, 300)
    s2.scale, s2.tpaths = sc.scale, sc.tpaths
    ext = {1: lambda t: 0.010 * np.sin(2 * np.pi * t / 240), 2: lambda t: 20e-6 * t}
    res = s2.run(s2.mix(extras=ext, name="p"))
    hits, used = [], set()
    for name, t, d in P_LOSSES:
        a, b = T0 + t - 0.05, T0 + t + d / 1000 + 0.05
        m = [i for i, inc in enumerate(res["incidents"]) if inc["start"] <= b and inc["end"] >= a]
        used.update(m)
        hits.append(any(res["incidents"][i]["speaker"] == name for i in m))
    drifting = {"p1", "p2bt"}
    extra = [inc for i, inc in enumerate(res["incidents"]) if i not in used
             and not (inc["detectors"] == ["timing_drift"] and set(inc["speaker"].split("+")) <= drifting)]
    caught = {n: s["loss_11ms_caught_fraction"] for n, s in res["speakers"].items()}
    row("p", "4 speakers, wandering timing, changed room, 11.6/23.2 ms losses", all(hits) and not extra,
        " ".join(f"{n}@{t:.0f}/{d}ms:{'A' if h else '-'}" for (n, t, d), h in zip(P_LOSSES, hits))
        + f" | extra {len(extra)} [{inc_list({'incidents': extra})}] | 11.6 ms caught "
        + ", ".join(f"{n} {100 * v:.0f}%" for n, v in caught.items()) + f" | {summary(res)}")


def main():
    want = set(sys.argv[1:]) or set("a b c d d2 e f g h i j k l m n o p".split())
    t_start = time.time()
    if want & {"a", "b"}:
        sc = Scene(ONE, 120)
        sc.templates()
        if "a" in want:
            res = sc.run(sc.mix(name="a"))
            row("a", "1 speaker clean", summary(res) == "CLEAN", summary(res) + " " + inc_list(res))
        if "b" in want:
            fault_row("b", "1 speaker, all faults", sc, 0, REQ_GROUP | FOUND_ONLY, set())
    if "c" in want:
        sc = Scene(TWO, 120)
        sc.templates()
        res = sc.run(sc.mix(name="c0"))
        row("c-clean", "2 speakers 0/-12 dB clean", summary(res) == "CLEAN", summary(res) + " " + inc_list(res))
        fault_row("c-quiet", "2 speakers, faults on -12 dB one", sc, 1, REQ_GROUP, FOUND_ONLY)
        fault_row("c-loud", "2 speakers, faults on 0 dB one", sc, 0, REQ_GROUP, FOUND_ONLY)
    if want & {"d", "d2", "f", "g", "h"}:
        sc = Scene(FOUR, 120)
        sc.templates()
        if "d" in want:
            res = sc.run(sc.mix(name="d0"))
            row("d-clean", "4 speakers 0/-5/-9(AAC)/-14 dB clean", summary(res) == "CLEAN",
                summary(res) + " " + inc_list(res))
            req = {"silence100", "silence300", "stutter", "skip"}
            fault_row("d-14", "4 speakers, faults on -14 dB one", sc, 3, req, set())
            fault_row("d-aac", "4 speakers, faults on AAC one", sc, 2, req, set())
        if "d2" in want:
            common = [{"t": 30.3, "kind": "silence", "dur_ms": 11.6}, {"t": 70.3, "kind": "skip", "dur_ms": 11.6}]
            src = MS.apply_faults(sc.src, faults=common)
            res = sc.run(sc.mix([src] * 4, name="d2"))
            ex, extra = AN.check_expect(res, common, "s0")
            ok = all(f["found"] for f in ex) and not extra
            row("d2", "4 speakers, 11.6 ms silence + 11.6 ms skip on all at once", ok,
                " ".join(f"{f['kind']}:{'found' if f['found'] else 'MISSED'}" for f in ex)
                + f" | extra {len(extra)} | {inc_list(res)}")
        if "f" in want:
            def bang(y):
                rng = np.random.default_rng(77)
                b = np.zeros(len(y))
                i0, n = int((60.3 + LEAD + GROUP_LATENCY) * FS), int(0.05 * FS)
                b[i0:i0 + n] = rng.standard_normal(n) * np.hanning(n)
                b = signal.oaconvolve(b, room_ir(999))[: len(y)]
                mix_rms = np.sqrt(np.mean(y ** 2))
                return b * (mix_rms * 10 ** (-10 / 20)) / np.sqrt(np.mean(b[i0:i0 + n] ** 2))
            res = sc.run(sc.mix(add=bang, name="f"))
            ok = len(res["incidents"]) == 1 and res["incidents"][0]["speaker"] == "unattributed"
            row("f", "4 speakers + 50 ms bang from no speaker", ok, summary(res) + " " + inc_list(res))
        if "g" in want:
            T0 = 40.0 + LEAD + GROUP_LATENCY
            gate = lambda t: ((t < T0) | (t >= T0 + 3)).astype(float)
            sp = [dict(s) for s in FOUR]
            sp[1]["gate"] = gate
            sc2 = Scene(sp, 120)
            sc2.scale, sc2.tpaths = sc.scale, sc.tpaths
            res = sc2.run(sc2.mix(extras={1: lambda t: 0.040 * (t >= T0 + 3)}, name="g"))
            s5 = [i for i in res["incidents"] if i["speaker"] == "s5"]
            others = [i for i in res["incidents"] if i["speaker"] != "s5"]
            dets = set(d for i in s5 for d in i["detectors"])
            ok = {"disappearance", "time_jump"} <= dets and not others
            row("g", "4 speakers, s5 gone 3 s, back +40 ms late", ok,
                f"s5: {sorted(dets)}; others: {len(others)} | {inc_list(res)}")
        if "h" in want:
            ramp = lambda t: 0.008 * np.clip((t - 30) / 60, 0, 1)
            res = sc.run(sc.mix(extras={1: ramp}, name="h"))
            s5 = [i for i in res["incidents"] if i["speaker"] == "s5" and "timing_drift" in i["detectors"]]
            others = [i for i in res["incidents"] if i["speaker"] != "s5"]
            row("h", "4 speakers, s5 drifts 8 ms over 60 s", bool(s5) and not others,
                f"s5 drift incidents {len(s5)}, others {len(others)} | {inc_list(res)}")
    if "n" in want:
        sc = Scene(ONE, 120)
        sc.templates()
        stair = lambda t: 3 / FS * np.floor(np.clip(t - 2.0, 0, None) / 0.5)
        try:
            res = sc.run(sc.mix(extras={0: stair}, name="n"))
            trims = res["speakers"]["solo"]["clock_trims"]["count"]
            row("n", "1 speaker, timing steps 3 samples every 0.5 s", summary(res) == "CLEAN",
                f"{summary(res)}, clock trims modelled {trims} {inc_list(res)}")
        except C.Fail as e:
            row("n", "1 speaker, timing steps 3 samples every 0.5 s", False, f"ERROR {e}")
    if "o" in want:
        # roll calls at both ends; each speaker has two near-equal arrivals whose balance drifts, so
        # the start roll call anchors on one arrival and the end roll call on the other
        T0 = LEAD + GROUP_LATENCY
        span = lambda t, a, b: ((t >= T0 + a) & (t < T0 + b)).astype(float)
        lam = lambda t: np.clip(t / 380.0, 0, 1)
        sp = [spk("a", 0, 6, 51, double=(10, 0.85), double2=(10, 1.18), lam=lam,
                  gate=lambda t: span(t, 0, 20) + span(t, 40, 340) + span(t, 340, 360)),
              spk("b", -3, 14, 52, double=(9, 0.85), double2=(9, 1.18), lam=lam,
                  gate=lambda t: span(t, 20, 40) + span(t, 40, 340) + span(t, 360, 380))]
        sc = Scene(sp, 380)
        rec = sc.mix(name="o")
        rcs = [f"a:{T0 + 2}:{T0 + 18}", f"b:{T0 + 22}:{T0 + 38}", f"a:{T0 + 342}:{T0 + 358}", f"b:{T0 + 362}:{T0 + 378}"]
        res = AN.analyze(rec, sc.src_path, [], T0 + 42, T0 + 338, rollcalls=rcs, adapt=False)
        drift = [i for i in res["incidents"] if "timing_drift" in i["detectors"]]
        p = next(iter(res["timing"]["pairs"].values()))
        row("o", "2 speakers, start/end roll calls anchored on different arrivals", summary(res) == "CLEAN" and not drift,
            f"{summary(res)}, timing incidents {len(drift)}, offset min/median/max {p['min_ms']}/{p['median_ms']}/{p['max_ms']} ms")
    if "p" in want:
        p_row()
    if want & {"j", "k", "l", "m"}:
        adaptive_rows(want)
    if "e" in want:
        sc = Scene(FOUR, 1200)
        sc.templates()
        t = time.time()
        res = sc.run(sc.mix(name="e"))
        rt = time.time() - t
        row("e", "4 speakers clean, 20 min", summary(res) == "CLEAN",
            f"{summary(res)} analyze {rt:.0f} s ({rt / 20:.1f} s per audio minute) {inc_list(res)}")
    if "i" in want:
        sc = Scene([spk("loud", 0, 6, 31), spk("faint", -30, 19, 32)], 120)
        sc.templates()
        res = sc.run(sc.mix(name="i"))
        row("i", "2 speakers, one at -30 dB", summary(res).startswith("UNVERIFIABLE"),
            summary(res) + f" (faint {res['speakers']['faint'].get('level_re_floor_db')} dB over floor)")
    print()
    print(f"{'row':<8} {'result':<6} {'case':<58} detail")
    for name, desc, res, detail in ROWS:
        print(f"{name:<8} {res:<6} {desc:<58} {detail}")
    print(f"selftest runtime {time.time() - t_start:.0f} s")
    sys.exit(0 if all(r[2] != "FAIL" for r in ROWS) else 1)


if __name__ == "__main__":
    main()
