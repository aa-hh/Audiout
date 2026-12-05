# /// script
# requires-python = ">=3.10"
# dependencies = ["numpy", "scipy"]
# ///
"""Measure one speaker's path to the mic from a stretch where it plays alone.

    calibrate.py REC --source SRC --name NAME --out NAME.npz [--from T0 --to T1]

Finds where in SRC the recording is (whole-file search), the clock-rate
offset, and the impulse response h (20 ms before the direct sound + 400 ms
after) by regularised least squares. Prints and stores delay, level at the
mic, how much of the recording the model explains (model-to-residual ratio,
measured on the whitened 150 Hz-14 kHz band) and the band magnitude response.
Exit 2 if the model explains less than 10 dB.

This file also holds the audio helpers analyze.py imports.
"""
import argparse
import atexit
import os
import shutil
import subprocess
import sys
import tempfile

import numpy as np
from scipy import fft as sfft
from scipy import ndimage, signal
from scipy.io import wavfile

FS = 48000
PRE = int(0.060 * FS)                 # template samples before the anchor arrival (60 ms: some speakers,
                                      # e.g. the Sonos Move, have strong arrivals 10-20 ms apart)
IRLEN = PRE + int(0.400 * FS)
MIN_SRR_DB = 10.0
TIMING_ITERS = 3
FFMPEG = shutil.which("ffmpeg") or "/opt/homebrew/bin/ffmpeg"
FFPROBE = shutil.which("ffprobe") or "/opt/homebrew/bin/ffprobe"

# Whitening: zero-phase FIR, gain ~ sqrt(f) inside 200 Hz-13.5 kHz, so the pink
# source becomes roughly flat. Applied identically to recording and source, so
# the speaker model is unchanged; it only sharpens timing and short-time fits.
_f = np.array([0, 100, 200, 300, 1000, 3000, 13500, 14500, 24000])
_g = np.sqrt(np.clip(_f, 200, 13500) / 1000.0)
_g[[0, 1, -2, -1]] = 0             # nothing below 100 Hz or above 14.5 kHz, where the source is too
WH = signal.firwin2(4095, _f, _g, fs=FS)   # weak to pin the speaker model down
WH_HALF = len(WH) // 2


class Fail(Exception):
    """Error that should end the run with exit code 2."""


_tmp = []


def _tmpdir():
    if not _tmp:
        _tmp.append(tempfile.mkdtemp(prefix="soak-"))
        atexit.register(shutil.rmtree, _tmp[0], True)
    return _tmp[0]


class Audio:
    """Mono 48 kHz float view of a file; random access, bounded memory."""

    def __init__(self, path):
        if not os.path.exists(path):
            raise Fail(f"no such file: {path}")
        self.path = path
        try:
            import warnings
            with warnings.catch_warnings():
                warnings.simplefilter("ignore")
                rate, data = wavfile.read(path, mmap=True)
            ok = rate == FS and data.dtype in (np.int16, np.int32, np.float32)
        except Exception:
            ok = False
        if ok:
            self.rate_in = rate
            self.data = data if data.ndim == 2 else data[:, None]
            self.scale = {np.dtype(np.int16): 1 / 32768, np.dtype(np.int32): 1 / 2 ** 31}.get(data.dtype, 1.0)
        else:
            self.rate_in = self._probe_rate()
            if self.rate_in < 44100:
                raise Fail(f"{path}: sample rate {self.rate_in} Hz is below 44.1 kHz")
            raw = os.path.join(_tmpdir(), f"dec{len(os.listdir(_tmpdir()))}.f32")
            with open(raw, "wb") as fh:          # mono mix at the file's own rate
                r = subprocess.run([FFMPEG, "-v", "error", "-i", path, "-ac", "1", "-f", "f32le", "-"],
                                   stdout=fh, stderr=subprocess.PIPE)
            if r.returncode != 0:
                raise Fail(f"ffmpeg could not decode {path}: {r.stderr.decode()[-300:]}")
            if self.rate_in != FS:
                raw = _resample_file(raw, self.rate_in)
            self.data = np.memmap(raw, dtype=np.float32, mode="r")[:, None]
            self.scale = 1.0
        self.n = self.data.shape[0]

    def _probe_rate(self):
        r = subprocess.run([FFPROBE, "-v", "error", "-select_streams", "a:0", "-show_entries",
                            "stream=sample_rate", "-of", "csv=p=0", self.path], capture_output=True, text=True)
        try:
            return int(r.stdout.strip().split(",")[0])
        except ValueError:
            raise Fail(f"{self.path}: not an audio file ffprobe can read")

    def get(self, i0, i1):
        """Samples i0..i1-1 as float64; zeros outside the file."""
        i0, i1 = int(i0), int(i1)
        out = np.zeros(max(0, i1 - i0))
        a, b = max(i0, 0), min(i1, self.n)
        if b > a:
            out[a - i0:b - i0] = self.data[a:b].mean(axis=1) * self.scale
        return out


def _resample_file(raw, rate):
    """Exact rational resampling of a raw float32 file to 48 kHz, chunk by chunk (polyphase FIR)."""
    from math import gcd
    g = gcd(FS, rate)
    up, down = FS // g, rate // g
    x = np.memmap(raw, dtype=np.float32, mode="r")
    n_out = len(x) * up // down
    out_path = raw + ".48k"
    out = np.memmap(out_path, dtype=np.float32, mode="w+", shape=(n_out,))
    step, pad = down * 2000, down * 20            # chunk and margin, whole multiples of `down`
    for i0 in range(0, len(x), step):
        a = max(0, i0 - pad)
        seg = np.asarray(x[a:i0 + step + pad], dtype=np.float64)
        y = signal.resample_poly(seg, up, down, window=("kaiser", 10.0))
        o0 = (i0 - a) * up // down
        m = min(step * up // down, n_out - i0 * up // down)
        out[i0 * up // down:i0 * up // down + m] = y[o0:o0 + m]
    out.flush()
    return out_path


def whiten(x):
    return signal.oaconvolve(x, WH)[WH_HALF:WH_HALF + len(x)]


def get_w(audio, i0, i1):
    """Whitened samples i0..i1-1 (edges computed with real neighbouring samples)."""
    return whiten(audio.get(i0 - WH_HALF, i1 + WH_HALF))[WH_HALF:WH_HALF + i1 - i0]


# --- band-limited interpolation (Kaiser-windowed sinc, 24 taps, 1024 phases) ---
_TAPS, _HALF, _PH = 24, 12, 1024


def _table():
    off = np.arange(_TAPS) - (_HALF - 1)
    d = off[None, :] - (np.arange(_PH) / _PH)[:, None]
    cut = 0.9
    w = np.i0(8.0 * np.sqrt(np.clip(1 - (d / _HALF) ** 2, 0, 1))) / np.i0(8.0)
    t = cut * np.sinc(cut * d) * w
    return t / t.sum(axis=1, keepdims=True)


_TAB = _table()


def warp(get, pos):
    """Evaluate a signal at fractional sample positions. get(i0, i1) returns samples."""
    pos = np.asarray(pos, dtype=np.float64)
    if pos.size == 0:
        return np.zeros(0)
    i = np.floor(pos).astype(np.int64)
    p = np.rint((pos - i) * _PH).astype(np.int64)
    i += p // _PH
    p %= _PH
    lo = int(i.min()) - _HALF + 1
    buf = get(lo, int(i.max()) + _HALF + 1)
    base = i - lo - _HALF + 1
    out = np.zeros(pos.size)
    for j in range(_TAPS):
        out += _TAB[p, j] * buf[base + j]
    return out


# --- alignment ---------------------------------------------------------------
def coarse_offset(probe_w, src):
    """Search all of src for a whitened probe. Returns (source index of the probe start, significance)."""
    pd = signal.resample_poly(probe_w, 1, 4)
    P = len(pd)
    step = 60 * FS
    best_v, best_i, meds = 0.0, None, []
    for c in range(0, src.n, step):
        seg = src.get(c - 4096, c + step + 4 * P + 4096)
        segd = signal.resample_poly(whiten(seg), 1, 4)[1024:]
        if len(segd) <= P:
            continue
        M = sfft.next_fast_len(len(segd) + P)
        cc = sfft.irfft(sfft.rfft(segd, M) * np.conj(sfft.rfft(pd, M)), M)[:len(segd) - P + 1]
        a = np.abs(cc)
        meds.append(np.median(a))
        k = int(np.argmax(a))
        if a[k] > best_v:
            best_v, best_i = a[k], c + 4 * k
    if best_i is None:
        raise Fail("source is shorter than the probe")
    return best_i, best_v / (np.median(meds) + 1e-30)


def locate(rec_w_get, src, p0):
    """Source index minus recording index near recording sample p0, or None.
    A 3 s probe first; if the recording loses samples that probe smears, so try 0.4 s."""
    # noise alone reaches ~8-9x the median over a long source, hence 12
    s0, sig = coarse_offset(rec_w_get(p0, p0 + 3 * FS), src)
    if sig >= 12:
        return s0 - p0
    hits = []
    for i in range(6):
        p = p0 + i * FS // 2
        s, sg = coarse_offset(rec_w_get(p, p + int(0.15 * FS)), src)
        if sg >= 10:
            hits.append((p, s - p))
    if len(hits) >= 3:
        med = np.median([h[1] for h in hits])
        near = [h for h in hits if abs(h[1] - med) < 0.5 * FS]
        if len(near) >= 3:
            return near[0][1]
    return None


def local_offset(rec_w, src, s_guess, W):
    """Source position (float) best matching rec_w, searched within s_guess +- W. Returns (pos, corr coef)."""
    N = len(rec_w)
    seg = get_w(src, s_guess - W, s_guess + N + W)
    M = sfft.next_fast_len(len(seg) + N)
    cc = sfft.irfft(sfft.rfft(seg, M) * np.conj(sfft.rfft(rec_w, M)), M)[:2 * W + 1]
    k = int(np.argmax(np.abs(cc)))
    frac = 0.0
    if 0 < k < len(cc) - 1:
        y0, y1, y2 = np.abs(cc[k - 1:k + 2])
        den = y0 - 2 * y1 + y2
        frac = 0.5 * (y0 - y2) / den if den != 0 else 0.0
    norm = np.sqrt(np.sum(rec_w ** 2) * np.sum(seg[k:k + N] ** 2)) + 1e-30
    return s_guess - W + k + frac, abs(cc[k]) / norm


def fit_clock(ns, ss):
    """Robust straight line s = alpha*n + beta through (rec index, source position) pairs."""
    ns, ss = np.asarray(ns, float), np.asarray(ss, float)
    keep = np.ones(len(ns), bool)
    for _ in range(3):
        A = np.c_[ns[keep], np.ones(keep.sum())]
        (alpha, beta), *_ = np.linalg.lstsq(A, ss[keep], rcond=None)
        res = ss - (alpha * ns + beta)
        keep = np.abs(res - np.median(res[keep])) < max(10.0, 4 * np.median(np.abs(res[keep])))
        if keep.sum() < 2:
            raise Fail("could not fit the clock: timing measurements disagree")
    return alpha, beta, keep


# --- capture-loss guard ------------------------------------------------------
MIN_LOSS_STEP = 64            # dropped capture blocks are >= 64 samples; Bluetooth clock trims are a few
MAX_CLOCK_PPM = 1000          # real clocks differ by < 200 ppm; more means lost or added samples


def check_sidecar(path):
    """<rec>.json written by the recorder: refuse recordings it says lost samples.
    Returns True when a sidecar vouches for the recording (then the timing heuristic is skipped)."""
    side = path + ".json"
    if not os.path.exists(side):
        return False
    import json
    m = json.load(open(side))
    if m.get("missing_frames"):
        raise Fail(f"recording is lossy: {m['missing_frames']} missing frames per {side}")
    if m.get("gaps"):
        raise Fail(f"recording is lossy: {len(m['gaps'])} gaps listed in {side}")
    if m.get("overflows"):
        raise Fail(f"recording is lossy: {len(m['overflows'])} input overflows listed in {side}")
    if m.get("config_changes"):
        raise Fail(f"recording is lossy: the audio hardware changed {len(m['config_changes'])} times per {side}")
    if "device_clock_span_frames" in m and m.get("frames") != m["device_clock_span_frames"]:
        raise Fail(f"recording is lossy: {m.get('frames')} frames captured but the device clock spans "
                   f"{m['device_clock_span_frames']} per {side}")
    r = m.get("ratio")
    if r is not None and abs(r - 1) > 0.001 + 2 * 4096 / max(m.get("expected_frames_from_wallclock", 1), 1):
        raise Fail(f"recording is lossy: captured {m.get('frames')} frames but the wall clock implies "
                   f"{m.get('expected_frames_from_wallclock')} (ratio {r:.5f}) per {side}")
    return True


def check_capture(rec, src, n0, n1, coarse, windows=8):
    """Recordings that drop whole capture buffers show the source lag stepping forward by the
    same amount again and again. Probe 50 ms pieces every 25 ms in a few 2 s windows."""
    P, hop, W = int(0.05 * FS), int(0.025 * FS), int(0.015 * FS)
    span = n1 - n0 - 4 * FS
    for w in range(windows):
        a = n0 + FS + int(w * max(0, span) / max(1, windows - 1)) if span > 0 else n0
        # re-find the timing here; allow for up to 15 % lost samples since the coarse match
        Wb = int(min(3 * FS, 0.02 * FS + 0.15 * abs(a - n0)))
        pos, cc = local_offset(get_w(rec, a, a + int(0.15 * FS)), src, int(a + coarse), Wb)
        lag, lags, ccs = (pos - a if cc > 0.05 else coarse), [], []
        for c in range(a, min(a + 2 * FS, n1 - P), hop):
            pos, cc = local_offset(get_w(rec, c, c + P), src, int(c + lag), W)
            lags.append(pos - c)
            ccs.append(cc)
            if cc > 0.1:
                lag = pos - c                 # follow the timing so steps stay inside the search
        if len(ccs) < 10:
            continue
        ccs, lags = np.array(ccs), np.array(lags)
        good = ccs > max(0.3 * np.median(ccs), 0.05)
        lg = lags[good]
        if len(lg) < 10:
            continue
        # plateaus: runs of >= 2 probes agreeing within a sample; loss = equal steps that add up
        plat, run = [], [lg[0]]
        for v in lg[1:]:
            if abs(v - run[-1]) <= 1.0:
                run.append(v)
            else:
                if len(run) >= 2:
                    plat.append(np.median(run))
                run = [v]
        if len(run) >= 2:
            plat.append(np.median(run))
        steps = np.round(np.diff(plat))
        steps = steps[np.abs(steps) >= MIN_LOSS_STEP]      # a capture block, not a speaker's clock trim
        if len(steps) >= 3:
            vals, counts = np.unique(steps, return_counts=True)
            i = int(np.argmax(counts))
            net = plat[-1] - plat[0]
            if counts[i] >= 3 and net * vals[i] > 0 and abs(net) >= 2 * abs(vals[i]):
                raise Fail(f"recording is lossy: near {a / FS:.1f} s the timing against the source jumps "
                           f"by {vals[i]:+.0f} samples ({vals[i] / FS * 1000:+.2f} ms) {counts[i]} times in 2 s; "
                           "the recorder is dropping or repeating capture buffers")


def check_clock_ppm(alpha):
    ppm = (1 / alpha - 1) * 1e6
    if abs(ppm) > MAX_CLOCK_PPM:
        raise Fail(f"recording is lossy or has the wrong sample rate: it runs {ppm:+.0f} ppm against the "
                   f"source (real clocks stay within +-200 ppm)")


# --- impulse response by regularised least squares (conjugate gradients) -----
def estimate_ir(y, xs, L=IRLEN, lam_rel=1e-3, iters=80):
    """h (length L) minimising |y - (xs*h)[valid]|^2 + lam|h|^2, len(xs) == len(y)+L-1."""
    N = len(y)
    M = sfft.next_fast_len(N + 2 * L)
    X = sfft.rfft(xs, M)
    A = lambda h: sfft.irfft(X * sfft.rfft(h, M), M)[L - 1:L - 1 + N]
    At = lambda r: sfft.irfft(np.conj(sfft.rfft(r, M)) * X, M)[:L][::-1]
    lam = lam_rel * N * np.mean(xs ** 2)
    h = np.zeros(L)
    r = At(y)
    p = r.copy()
    rr = r @ r
    for _ in range(iters):
        q = At(A(p)) + lam * p
        al = rr / (p @ q)
        h += al * p
        r -= al * q
        rr2 = r @ r
        if rr2 < 1e-12 * rr:
            break
        p = r + (rr2 / rr) * p
        rr = rr2
    return h, A(h)


def band_response(h):
    H = np.abs(sfft.rfft(h, 1 << 16)) ** 2
    f = sfft.rfftfreq(1 << 16, 1 / FS)
    centres = 1000 * 2.0 ** (np.arange(-8, 12) / 3)
    centres = centres[(centres >= 150) & (centres <= 14000)]
    db = [10 * np.log10(H[(f >= c / 2 ** (1 / 6)) & (f < c * 2 ** (1 / 6))].mean() + 1e-30) for c in centres]
    return centres, np.array(db)


def level_dbfs(x):
    y = signal.sosfiltfilt(signal.butter(4, [150, 14000], "bandpass", fs=FS, output="sos"), x)
    return 20 * np.log10(np.sqrt(np.mean(y ** 2)) + 1e-12)


def calibrate(rec, src, n0, n1, name="speaker", coarse=None, vouched=False, h_fixed=None, keep_arrays=False):
    """Build a template from rec samples n0..n1 where one speaker plays alone."""
    if n1 - n0 < 8 * FS:
        raise Fail(f"calibration stretch is {(n1 - n0) / FS:.1f} s; need at least 8 s")
    # 1. coarse: a 3 s probe from the middle, searched over the whole source
    mid = (n0 + n1) // 2
    if coarse is None:
        coarse = locate(lambda i0, i1: get_w(rec, i0, i1), src, mid - FS)   # source index - rec index
        if coarse is None:
            raise Fail("source not found in the recording")
        if not vouched:
            check_capture(rec, src, n0, n1, coarse, windows=3)
    # 2. fine: 1 s probes every second -> clock rate and offset
    # follow one arrival: after the first probe search only +-1 ms around the predicted timing,
    # so a speaker heard by several paths of similar strength does not flip between them
    ns, ss = [], []
    lag, W = float(coarse), int(0.01 * FS)
    for c in range(n0 + FS // 2, n1 - 3 * FS // 2, FS):
        pos, cc = local_offset(get_w(rec, c, c + FS), src, int(round(c + lag)), W)
        if cc > 0.05:
            ns.append(c)
            ss.append(pos)
            lag, W = pos - c, int(0.001 * FS)
    if len(ns) < 4:
        raise Fail("too few timing measurements in the calibration stretch")
    alpha, beta, keep = fit_clock(ns, ss)
    check_clock_ppm(alpha)
    ns_k, ss_k = np.asarray(ns, float)[keep], np.asarray(ss, float)[keep]
    curve = np.polyfit((ns_k - ns_k.mean()) / FS, ss_k - (alpha * ns_k + beta), min(3, len(ns_k) - 1))
    # 3. impulse response, source resampled onto the recording clock
    a, b = n0 + int(0.5 * FS), n1 - int(0.5 * FS)
    y = get_w(rec, a, b)
    idx = np.arange(a - (IRLEN - 1 - PRE), b + PRE)
    srcw = lambda i0, i1: get_w(src, i0, i1)
    # timing need not be a straight line (speaker clocks wander): start from a smooth curve through
    # the 1 s probes, then refine: estimate h, measure the timing error per 0.5 s by Gauss-Newton
    pos = alpha * idx + beta + np.polyval(curve, (idx - ns_k.mean()) / FS)
    t = (idx - idx.mean()) / FS
    blk = FS // 2
    for it in range(TIMING_ITERS + 1):
        xs = warp(srcw, pos)
        if h_fixed is not None:                         # judge a given response on this stretch
            h = np.asarray(h_fixed, float)
            yhat = signal.oaconvolve(xs, h, "valid")
            if it == 0:                                 # align the response first (+-20 ms)
                W = int(0.02 * FS)
                Mx = sfft.next_fast_len(len(y) + 2 * W)
                cc = sfft.irfft(sfft.rfft(np.pad(y, (W, W)), Mx) * np.conj(sfft.rfft(yhat, Mx)), Mx)[:2 * W + 1]
                lag = int(np.argmax(cc)) - W
                if lag:
                    pos = pos - lag
                    xs = warp(srcw, pos)
                    yhat = signal.oaconvolve(xs, h, "valid")
        else:
            h, yhat = estimate_ir(y, xs, iters=40 if it < TIMING_ITERS else 80)
        if it == TIMING_ITERS:
            break
        NF = sfft.next_fast_len(len(xs))
        dxs = sfft.irfft(1j * 2 * np.pi * sfft.rfftfreq(NF) * sfft.rfft(xs, NF), NF)[:len(xs)]
        dy = signal.oaconvolve(dxs, h, "valid")             # change of the model per sample of delay
        r = y - yhat
        cs, ds = [], []
        for c in range(0, len(y) - blk + 1, blk // 2):
            g = dy[c:c + blk]
            cs.append(c + blk / 2)
            ds.append(np.dot(r[c:c + blk], g) / (np.dot(g, g) + 1e-30))
        cs, ds = np.array(cs), np.clip(ds, -2, 2)
        tc = (cs + (IRLEN - 1 - PRE) - (idx.mean() - idx[0])) / FS
        ds = ndimage.median_filter(ds, size=3, mode="nearest")   # follow the timing block by block
        pos = pos + np.interp(t, tc, ds)
    shift = 0          # keep the arrival the timing locked on at PRE; the pre-roll holds earlier ones
    if shift > 0:                                     # direct sound back to index PRE
        h = np.concatenate([h[shift:], np.zeros(shift)])
    elif shift < 0:
        h = np.concatenate([np.zeros(-shift), h[:shift]])
    srr = 10 * np.log10(np.sum(y ** 2) / (np.sum((y - yhat) ** 2) + 1e-30))
    nc = (a + b) / 2
    bf, bdb = band_response(h)
    return {
        "name": name, "h": h.astype(np.float32), "fs": FS, "pre": PRE,
        "delay_s": (nc - (alpha * nc + beta)) / FS + shift / FS,
        "clock_ppm": (1 / alpha - 1) * 1e6,
        "level_dbfs": level_dbfs(rec.get(a, b)),
        "srr_db": srr, "band_hz": bf, "band_db": bdb,
        "from_s": n0 / FS, "to_s": n1 / FS,
        **({"_y": y, "_yhat": yhat, "_xs": xs, "_pos": pos} if keep_arrays else {}),
    }


def calibrate_best(rec, src, n0, n1, name="speaker", vouched=False, win_s=8.0, step_s=4.0):
    """Calibrate on the whole span and on 8 s sub-windows (4 s apart); keep the best fit.
    A speaker whose best model explains < MIN_SRR_DB is returned with "poor": True, not raised."""
    cands = [(n0, n1)]
    w, st = int(win_s * FS), int(step_s * FS)
    if n1 - n0 > w + st // 2:
        cands += [(a, a + w) for a in range(n0, n1 - w + 1, st)]
    best, tried = None, []
    # find the source once (a whole-source search per window cost most of the roll-call time)
    coarse = locate(lambda i0, i1: get_w(rec, i0, i1), src, (n0 + n1) // 2 - FS)
    if coarse is not None and not vouched:
        check_capture(rec, src, n0, n1, coarse, windows=3)
    for a, b in cands:
        try:
            t = calibrate(rec, src, a, b, name, coarse=coarse, vouched=vouched)
        except Fail as e:
            tried.append((a / FS, b / FS, None, str(e)))
            continue
        tried.append((a / FS, b / FS, round(float(t["srr_db"]), 1), ""))
        if best is None or t["srr_db"] > best["srr_db"]:
            best = t
    if best is None:
        raise Fail(f"{name}: no part of {n0 / FS:.1f}-{n1 / FS:.1f} s gives a model ({tried[0][3]})")
    best["tried"] = tried
    best["poor"] = bool(best["srr_db"] < MIN_SRR_DB)
    return best


def save_template(t, path):
    np.savez(path, **{k: np.asarray(v) for k, v in t.items()})


def load_template(path):
    z = np.load(path, allow_pickle=False)
    t = {k: z[k] for k in z.files}
    t["name"] = str(t["name"])
    pre = int(t.get("pre", PRE))
    if pre != PRE:                                    # templates saved with another pre-roll
        h = np.concatenate([np.zeros(max(0, PRE - pre)), t["h"][max(0, pre - PRE):]])
        t["h"] = np.pad(h, (0, max(0, IRLEN - len(h))))[:IRLEN].astype(np.float32)
        t["pre"] = PRE
    if int(t["fs"]) != FS:
        raise Fail(f"{path}: template sample rate {int(t['fs'])} != {FS}")
    return t


def describe(t):
    return (f"{t['name']}: delay {t['delay_s'] * 1000:.1f} ms, level {t['level_dbfs']:.1f} dBFS, "
            f"model explains {t['srr_db']:.1f} dB, clock {t['clock_ppm']:+.1f} ppm")


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("rec")
    ap.add_argument("--source", required=True)
    ap.add_argument("--name", required=True)
    ap.add_argument("--out", required=True)
    ap.add_argument("--from", dest="t0", type=float)
    ap.add_argument("--to", dest="t1", type=float)
    a = ap.parse_args()
    try:
        vouched = check_sidecar(a.rec)
        rec, src = Audio(a.rec), Audio(a.source)
        n0 = int((a.t0 or 0) * FS)
        n1 = min(rec.n, int(a.t1 * FS)) if a.t1 else rec.n
        t = calibrate_best(rec, src, n0, n1, a.name, vouched=vouched)
        print(describe(t) + f" (best of {len(t['tried'])} stretches: {t['from_s']:.1f}-{t['to_s']:.1f} s)")
        t.pop("tried", None)
        print("band response dB: " + " ".join(f"{f:.0f}:{d:.1f}" for f, d in zip(t["band_hz"], t["band_db"])))
        if t["srr_db"] < MIN_SRR_DB:
            raise Fail(f"model explains only {t['srr_db']:.1f} dB (< {MIN_SRR_DB} dB): wrong stretch, "
                       "more than one speaker playing, or too quiet")
        save_template(t, a.out)
    except Fail as e:
        print(f"ERROR: {e}", file=sys.stderr)
        sys.exit(2)


if __name__ == "__main__":
    main()
