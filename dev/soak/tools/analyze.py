# /// script
# requires-python = ">=3.10"
# dependencies = ["numpy", "scipy"]
# ///
"""Check a group recording speaker by speaker against the known source.

    analyze.py REC --source SRC --templates A.npz [B.npz ...] [--json OUT]
               [--expect FAULTS_JSON --expect-speaker NAME] [--start-wallclock ISO]
               [--from T0 --to T1] [--self-calibrate SECONDS]

Model: rec(t) = sum_k a_k(t) * (h_k (*) src)(t - tau_k(t)) + residual, with
h_k from each speaker's roll-call template. Gains and timing are tracked in
0.5 s blocks (50 % overlap); faults are found as abrupt changes in each
speaker's short-time contribution, steps in its timing, and sounds the model
cannot explain. Everything runs on whitened signals (pink tilt removed).

Exit 0 clean, 1 incidents or a speaker that cannot be verified, 2 error.
"""
import argparse
import datetime
import json
import os
import sys
import time
from collections import deque

import numpy as np
from scipy import fft as sfft
from scipy import ndimage, signal

import calibrate as C
from calibrate import FS, PRE, IRLEN, Fail

# ---- tuning (all thresholds in one place) ----------------------------------
BLOCK = FS // 2                 # tracking block, 0.5 s
HOP = BLOCK // 2
TRACK_M = int(0.002 * FS)       # per-block timing search +- 2 ms
WIDE_M = int(0.100 * FS)        # re-acquire search +- 100 ms
ACQ_S, ACQ_LAG_S = 6.0, 1.0     # initial search: 6 s of audio, +- 1 s around the loudest arrival
ACQ_MIN = 0.03                  # weakest normalised match accepted at start
ACQ_RATES = np.arange(-300, 301, 50) * 1e-6   # timing slide rates tried at start (speaker clock vs mic)
LOST_Q = 0.5                    # wide search when block match falls below this x its usual value
CLOSE_MS = 0.0                  # (coupling close speakers was tried and made tracking worse; off)
NEAR_OTHER_MS = 1.0             # never move a speaker onto another speaker's arrival
GAIN_MED_BLOCKS = 41            # reference gain = median over +-5 s of blocks
RATE_WARP = 40e-6               # above 40 ppm of drift, model the drift inside each block
JUMP_MIN_MS = 0.5               # timing step between blocks that counts as a jump
CHUNK_S, MARGIN_S = 10.0, 1.5   # fine-detection chunk and context
G_DIP, Z_DIP, EDGE_G = 0.6, 6.0, 0.8   # dip: gain < 0.6, 6 sigma, near-normal 10-20 ms before
DIP_MIN_MS = 2
LEVEL_DB, LEVEL_MIN_MS = 3.0, 30
GONE_DB, GONE_MIN_MS = -10.0, 100
SPIKE_DB = 8.0                  # residual 2 ms energy over its +-1 s median
WANDER_MS, RATE_MS_S = 3.0, 1.0
MERGE_S = 0.060
EDGE_IGNORE_S = 1.0


def runs(mask, gap=0):
    d = np.diff(np.r_[0, np.asarray(mask, np.int8), 0])
    out = [[s, e] for s, e in zip(np.flatnonzero(d == 1), np.flatnonzero(d == -1))]
    merged = []
    for s, e in out:
        if merged and s - merged[-1][1] <= gap:
            merged[-1][1] = e
        else:
            merged.append([s, e])
    return merged


def rmed(x, half, block):
    """Approximate running median over +-half samples (median of block medians)."""
    n = len(x)
    if n == 0:
        return x
    nb = -(-n // block)
    pad = np.pad(x, (0, nb * block - n), mode="edge")
    bm = np.median(pad.reshape(nb, block), axis=1)
    rm = ndimage.median_filter(bm, size=2 * max(1, half // block) + 1, mode="mirror")
    return np.interp(np.arange(n), (np.arange(nb) + 0.5) * block - 0.5, rm)


def boxsum(x, w, axis=0):
    """Centred moving sum of w bins along axis."""
    c = np.cumsum(np.insert(x, 0, 0, axis=axis), axis=axis)
    n = x.shape[axis]
    i = np.arange(n)
    hi = np.clip(i + w // 2 + 1, 0, n)
    lo = np.clip(i - (w - 1) // 2, 0, n)
    return np.take(c, hi, axis=axis) - np.take(c, lo, axis=axis)


class Ctx:
    """Everything shared by the passes."""

    def __init__(self, rec, src, temps, n_lo, n_hi):
        self.rec, self.src, self.temps = rec, src, temps
        self.n_lo, self.n_hi = int(n_lo), int(n_hi)
        self.K = len(temps)
        self.names = [t["name"] for t in temps]
        self.h = [t["h"].astype(np.float64) for t in temps]
        # direct sound and first reflections only: what a short loss takes away (the room's echo of what
        # the speaker played before keeps sounding through a short gap, so the whole response hides it)
        self.h_early = [np.where(np.arange(len(h)) < PRE + int(EARLY_MS * FS / 1000), h, 0.0) for h in self.h]

    def y(self, i0, i1):
        """Whitened recording, zero outside the analysed span."""
        a, b = max(i0, self.n_lo), min(i1, self.n_hi)
        out = np.zeros(i1 - i0)
        if b > a:
            out[a - i0:b - i0] = C.get_w(self.rec, a, b)
        return out

    def xr(self, i0, i1):
        out = np.zeros(i1 - i0)
        a, b = max(i0, self.xr0), min(i1, self.xr0 + len(self.xrbuf))
        if b > a:
            out[a - i0:b - i0] = self.xrbuf[a - self.xr0:b - self.xr0]
        return out


class UCache:
    """u_k[m] = sum_j h[j] x_r[m - j + PRE]: the source as speaker k would sound at zero delay."""

    def __init__(self, ctx, k):
        self.ctx, self.h = ctx, ctx.h[k]
        self.lo = self.hi = 0
        self.buf = None

    def get(self, m0, m1):
        if self.buf is None or m0 < self.lo or m1 > self.hi:
            lo, hi = m0 - FS // 2, max(m1, m0 + 20 * FS)
            xs = self.ctx.xr(lo - (IRLEN - 1 - PRE), hi + PRE)
            self.buf, self.lo, self.hi = signal.oaconvolve(xs, self.h, "valid"), lo, hi
        return self.buf[m0 - self.lo:m1 - self.lo]


# ---- step 1: global clock ---------------------------------------------------
def global_clock(ctx):
    rec, src = ctx.rec, ctx.src
    span = ctx.n_hi - ctx.n_lo
    coarse = None
    for frac in (0.0, 0.5, 0.25, 0.75):
        p0 = ctx.n_lo + int(1.5 * FS + frac * max(0, span - 6 * FS))
        coarse = C.locate(ctx.y, src, p0)
        if coarse is not None:
            first = p0
            break
    if coarse is None:
        raise Fail("source not found in the recording")
    if not getattr(ctx, "vouched", False):
        C.check_capture(rec, src, ctx.n_lo, ctx.n_hi, coarse, windows=8)
    # follow ONE arrival from probe to probe (speakers can have near-equal arrivals 7-66 ms apart; a
    # probe that hops between them bends the clock fit): narrow windows, gaps doubling from 5 s
    step = max(5 * FS, span // 40)
    pos0, cc0 = C.local_offset(ctx.y(first, first + FS), src, int(first + coarse), int(0.01 * FS))
    ns, ss, cs = [first], [pos0], [cc0]
    for direction in (1, -1):
        pts_n, pts_l = [first], [pos0 - first]
        n, gap = first, 5 * FS
        while True:
            n = n + direction * gap
            if not (ctx.n_lo + FS <= n <= ctx.n_hi - 2 * FS):
                break
            if len(pts_n) >= 2:
                c = np.polyfit(np.array(pts_n, float) - first, pts_l, 1)
                guess_lag = np.polyval(c, n - first)
                W = int(0.002 * FS + 50e-6 * abs(n - pts_n[-1]))
            else:
                guess_lag = pts_l[-1]
                W = int(0.002 * FS + 300e-6 * abs(n - pts_n[-1]))
            pos, cc = C.local_offset(ctx.y(n, n + FS), src, int(round(n + guess_lag)), W)
            if cc > 0.05:
                pts_n.append(n)
                pts_l.append(pos - n)
                ns.append(n)
                ss.append(pos)
                cs.append(cc)
            gap = min(step, gap * 2)
    good = np.array(cs) >= 0.3 * np.median(cs)
    if good.sum() < 2:
        raise Fail("source found only once; cannot fit the clock")
    alpha, beta, keep = C.fit_clock(np.array(ns)[good], np.array(ss)[good])
    C.check_clock_ppm(alpha)
    return alpha, beta


def build_xr(ctx, alpha, beta):
    pad = int(2.5 * FS) + IRLEN
    ctx.xr0 = ctx.n_lo - pad
    n = ctx.n_hi + pad - ctx.xr0
    path = f"{C._tmpdir()}/xr{time.time_ns()}.f32"
    ctx.xrbuf = np.memmap(path, mode="w+", dtype=np.float32, shape=(n,))
    os.remove(path)                    # stays readable while mapped; gone when the run ends
    srcw = lambda i0, i1: C.get_w(ctx.src, i0, i1)
    for m0 in range(0, n, 10 * FS):
        m = np.arange(m0, min(n, m0 + 10 * FS)) + ctx.xr0
        ctx.xrbuf[m0:m0 + len(m)] = C.warp(srcw, alpha * m + beta)
    ctx.alpha, ctx.beta = alpha, beta


# ---- shared block helpers ---------------------------------------------------
WIN = signal.windows.hann(BLOCK, sym=False)


class Seg:
    """A stretch of u_k around one block: useg[t + M] = u(s + t - ti)."""

    def __init__(self, useg, M):
        self.M = M
        self.NF = sfft.next_fast_len(len(useg))
        self.U = sfft.rfft(useg, self.NF)
        self.w = 2 * np.pi * np.arange(len(self.U)) / self.NF

    def pred(self, extra):
        """u(s + t - ti - extra) for t in [0, BLOCK), and its derivative with respect to extra."""
        i = int(np.floor(extra))
        V = self.U * np.exp(-1j * self.w * (extra - i))
        v = sfft.irfft(V, self.NF)[self.M - i:self.M - i + BLOCK]
        d = sfft.irfft(-1j * self.w * V, self.NF)[self.M - i:self.M - i + BLOCK]
        return v, d


def shifted(useg, M, tau_frac_total):
    return Seg(useg, M).pred(tau_frac_total)[0]


def xcorr_peak(e, useg, M, excl=()):
    """Best extra delay l in [-M, M] for useg vs e (useg[t+M] at zero extra delay). Returns (l, quality)."""
    NF = sfft.next_fast_len(len(useg) + BLOCK)
    c = sfft.irfft(np.conj(sfft.rfft(e, NF)) * sfft.rfft(useg, NF), NF)[:2 * M + 1]
    lags = M - np.arange(2 * M + 1)
    for lo, hi in excl:
        c[(lags >= lo) & (lags <= hi)] = -np.inf
    d = int(np.argmax(c))
    if not np.isfinite(c[d]) or c[d] <= 0:
        return 0.0, 0.0
    frac = 0.0
    if 0 < d < len(c) - 1 and np.isfinite(c[d - 1]) and np.isfinite(c[d + 1]):
        y0, y1, y2 = c[d - 1:d + 2]
        den = y0 - 2 * y1 + y2
        frac = 0.5 * (y0 - y2) / den if den else 0.0
    seg = useg[d:d + BLOCK] * WIN
    q = c[d] / (np.sqrt(np.sum(e ** 2) * np.sum(seg ** 2)) + 1e-30)
    return float(M - d - frac), float(q)


# ---- step 2: initial timing of every speaker --------------------------------
def acquire(ctx, uc):
    a0 = ctx.n_lo + int(1.0 * FS)
    N = int(ACQ_S * FS)
    L = int(ACQ_LAG_S * FS)
    y = ctx.y(a0, a0 + N)
    res = y.copy()
    taus, found = [None] * ctx.K, [False] * ctx.K
    NF = sfft.next_fast_len(N + 2 * L)
    # each speaker's sound as it would be if its timing slid steadily at each trial rate (a speaker whose
    # clock runs 260 ppm off slides 1.6 ms in 6 s, which smears a plain match below ACQ_MIN)
    m = np.arange(a0 - L, a0 + N + L, dtype=float)
    mid = a0 + N / 2
    useg = [[C.warp(uc[k].get, m - r * (m - mid)) if r else uc[k].get(a0 - L, a0 + N + L) for r in ACQ_RATES]
            for k in range(ctx.K)]
    Useg = [[sfft.rfft(u, NF) for u in us] for us in useg]
    unorm = [[np.sqrt(np.sum(u[L:L + N] ** 2)) + 1e-30 for u in us] for us in useg]
    lags = L - np.arange(2 * L + 1)
    pick = [0] * ctx.K
    for _ in range(ctx.K):
        best = (0, None, None, 0)
        rn = np.sqrt(np.sum(res ** 2)) + 1e-30
        R = np.conj(sfft.rfft(res, NF))
        for k in range(ctx.K):
            if found[k]:
                continue
            for ri in range(len(ACQ_RATES)):
                c = sfft.irfft(R * Useg[k][ri], NF)[:2 * L + 1] / (rn * unorm[k][ri])
                for j in range(ctx.K):
                    if found[j]:
                        c[np.abs(lags - taus[j]) <= NEAR_OTHER_MS * FS / 1000] = 0
                d = int(np.argmax(c))
                if c[d] > best[0]:
                    frac = 0.0
                    if 0 < d < len(c) - 1:
                        y0, y1, y2 = c[d - 1:d + 2]
                        den = y0 - 2 * y1 + y2
                        frac = 0.5 * (y0 - y2) / den if den else 0.0
                    best = (c[d], k, L - d - frac, ri)
        if best[1] is None or best[0] < ACQ_MIN:
            break
        k = best[1]
        pick[k] = best[3]
        # timing at the start of the stretch (the match measured it at the middle of the 6 s)
        taus[k], found[k] = best[2] + ACQ_RATES[best[3]] * (ctx.n_lo - mid), True
        # refit all found speakers jointly, subtract
        cols = []
        for j in range(ctx.K):
            if found[j]:
                tj = taus[j] - ACQ_RATES[pick[j]] * (ctx.n_lo - mid)     # back to the middle of the 6 s
                cols.append(_shift_long(useg[j][pick[j]], L, tj, N))
        P = np.array(cols).T
        coef, *_ = np.linalg.lstsq(P, y, rcond=None)
        res = y - P @ coef
    return taus, found


def _shift_long(useg, L, tau, N):
    i = int(np.floor(tau))
    f = tau - i
    NF = sfft.next_fast_len(len(useg))
    U = sfft.rfft(useg, NF)
    if f:
        U = U * np.exp(-2j * np.pi * np.arange(len(U)) * f / NF)
    return sfft.irfft(U, NF)[L - i:L - i + N]


# ---- step 3: block tracking -------------------------------------------------
def track(ctx, uc, taus, found):
    ks = [k for k in range(ctx.K) if found[k]]
    nb = int(np.ceil((ctx.n_hi - ctx.n_lo) / HOP)) + 2
    T = np.full((ctx.K, nb), np.nan)
    A = np.zeros((ctx.K, nb))
    Q = np.zeros((ctx.K, nb))
    tau = {k: float(taus[k]) for k in ks}
    gain = {k: 1.0 for k in ks}
    qhist = {k: deque(maxlen=40) for k in ks}
    Tc = np.full((ctx.K, nb), np.nan)
    Qt = np.full(nb, np.nan)              # how well all speakers together match the block
    M = TRACK_M
    # usual block energy of each speaker's prediction; blocks far below it (source silent) are skipped
    eexp = {}
    for k in ks:
        vals = [np.mean(uc[k].get(int(c - taus[k]), int(c - taus[k]) + FS) ** 2)
                for c in np.linspace(ctx.n_lo + 2 * FS, max(ctx.n_lo + 2 * FS, ctx.n_hi - 3 * FS), 6)]
        eexp[k] = np.median(vals) * np.sum(WIN ** 2)
    tpos = np.arange(BLOCK)
    last_jump = None                            # (block, delta) of the latest speaker found again after a jump
    rate = {k: 0.0 for k in ks}                 # timing change per sample, from recent blocks
    hist = {k: deque(maxlen=8) for k in ks}

    def load(k, s):
        if abs(rate[k]) < RATE_WARP:
            ti = int(np.floor(tau[k]))
            useg = uc[k].get(s - ti - M, s - ti + BLOCK + M)
            v, d = Seg(useg, M).pred(tau[k] - ti)
            return ti, useg, v * WIN, d * WIN
        # drifting fast: build the block with the timing changing across it, so it does not smear
        c = s + BLOCK // 2
        n = np.arange(s - M - (IRLEN - 1 - PRE), s + BLOCK + M + PRE)
        useg = signal.oaconvolve(C.warp(ctx.xr, n - (tau[k] + rate[k] * (n - c))), ctx.h[k], "valid")
        v, d = Seg(useg, M).pred(0.0)
        return tau[k], useg, v * WIN, d * WIN

    for b in range(nb):
        s = ctx.n_lo + b * HOP - HOP
        y = ctx.y(s, s + BLOCK) * WIN
        for k in ks:
            tau[k] += rate[k] * HOP                 # expected position this block
        st = {k: load(k, s) for k in ks}
        V = {k: st[k][2] for k in ks}
        order = [k for k in sorted(ks, key=lambda k: -gain[k] ** 2 * np.sum(V[k] ** 2))
                 if np.sum(V[k] ** 2) >= 0.05 * eexp[k]]
        if not order:
            for k in ks:
                T[k, b], A[k, b], Q[k, b] = tau[k], np.nan, np.nan
            continue
        coef = _gains(y, [V[k] for k in order])
        for k, c in zip(order, coef):
            gain[k] = c
        Qb, moved = {}, {}
        for k in order:
            e = y - sum(gain[j] * V[j] for j in order if j != k)
            ti, useg = st[k][0], st[k][1]
            excl = [(tau[j] - ti - NEAR_OTHER_MS * FS / 1000, tau[j] - ti + NEAR_OTHER_MS * FS / 1000)
                    for j in ks if j != k]
            coh = lambda: float(np.dot(e, st[k][2]) / (np.linalg.norm(e) * np.linalg.norm(st[k][2]) + 1e-30))
            qmed = np.median(qhist[k]) if len(qhist[k]) >= 5 else None
            tau0, rate0 = tau[k], rate[k]

            def refine():
                ti, useg = st[k][0], st[k][1]
                q0 = coh()
                l, _ = xcorr_peak(e, useg, M, excl)
                if abs(ti + l - tau[k]) > 1.0:            # moved by more than a sample: take the peak
                    keep = tau[k]
                    tau[k] = ti + l
                    st[k] = load(k, s)
                    if coh() < q0:
                        tau[k] = keep
                        st[k] = load(k, s)
                if abs(gain[k]) > 1e-9:
                    # sub-sample timing by Gauss-Newton (the correlation peak alone is good to ~0.2 sample)
                    for _ in range(2):
                        v, d = st[k][2], st[k][3]
                        gd = gain[k] * d
                        step = float(np.dot(e - gain[k] * v, gd) / (np.dot(gd, gd) + 1e-30))
                        tau[k] += float(np.clip(step, -0.5, 0.5))
                        st[k] = load(k, s)
                return coh()

            q_before = coh()
            near = [j for j in moved if abs(tau0 - moved[j][0]) < CLOSE_MS * FS / 1000]
            if near:
                # arriving within 1.5 ms of a louder speaker: their timings cannot be told apart in one
                # block, so follow that speaker's step instead of refining on our own
                j = near[0]
                tau[k] = tau0 + (moved[j][1] - moved[j][0])
                st[k] = load(k, s)
                q = coh()
            else:
                q = refine()
            if q < q_before and not near:                # refinement made it worse: undo
                tau[k] = tau0
                st[k] = load(k, s)
                q = q_before
            tau1, rate1 = tau[k], rate[k]
            present = qmed is None or q >= LOST_Q * qmed or bool(near)
            if not present and last_jump is not None and b - last_jump[0] <= 4:
                # a skip or repeat in the shared stream moves every speaker by the same amount: try the
                # jump another speaker just made before searching widely (where a louder neighbour can win)
                tau[k], rate[k] = tau0 + last_jump[1], 0.0
                st[k] = load(k, s)
                qj = refine()
                # right after a shared skip every match is weak (the others are still subtracted at their old
                # timing), so the same jump needs less: a quarter of the usual match and twice the current one
                if qj >= max(2 * q, 0.5 * LOST_Q * qmed):
                    q, present = qj, True
                    hist[k].clear()
                else:
                    tau[k], rate[k] = tau1, rate1
                    st[k] = load(k, s)
                    q = coh()
            if not present:
                tf = int(np.floor(tau0))
                uw = uc[k].get(s - tf - WIDE_M, s - tf + BLOCK + WIDE_M)
                lw, _ = xcorr_peak(e, uw, WIDE_M, excl)
                tau[k], rate[k] = tf + lw, 0.0
                st[k] = load(k, s)
                qw = refine()
                if qw > max(2 * q, LOST_Q * qmed):       # found again somewhere else
                    q, present = qw, True
                    if abs(tau[k] - tau0) > JUMP_MIN_MS * FS / 1000:
                        hist[k].clear()
                        last_jump = (b, tau[k] - tau0)
                    else:
                        rate[k] = rate0
                else:                                    # absent or changed: keep the best nearby timing
                    tau[k], rate[k] = tau1, rate1
                    st[k] = load(k, s)
                    q = coh()
            V[k] = st[k][2]
            Qb[k] = q
            moved[k] = (tau0, tau[k])

            if present:
                qhist[k].append(q)
                hist[k].append((s + BLOCK / 2, tau[k]))
                if len(hist[k]) >= 6:
                    hc, ht = np.array(hist[k]).T
                    rate[k] = float(np.polyfit(hc - hc[-1], ht, 1)[0])
        coef = _gains(y, [V[k] for k in order])
        for k in ks:
            T[k, b], A[k, b], Q[k, b] = tau[k], np.nan, np.nan
        vsum = sum(c * V[k] for k, c in zip(order, coef))
        Qt[b] = float(np.dot(y, vsum) / (np.linalg.norm(y) * np.linalg.norm(vsum) + 1e-30))
        for k, c in zip(order, coef):
            gain[k] = c
            A[k, b], Q[k, b] = c, Qb[k]
            e2 = V[k] ** 2
            Tc[k, b] = s + np.dot(tpos, e2) / (e2.sum() + 1e-30)   # where this block's evidence sits
    return T, A, Q, Tc, Qt


def _gains(y, cols):
    P = np.array(cols)
    G = P @ P.T
    G += np.eye(len(cols)) * 1e-6 * (np.trace(G) / len(cols) + 1e-30)
    return np.linalg.solve(G, P @ y)


# ---- step 4: turn block tracks into smooth timing with jumps ---------------
def centres(ctx, nb):
    return ctx.n_lo + np.arange(nb) * HOP - HOP + BLOCK // 2


def tracks_post(ctx, T, A, Q, Tc, found):
    nb = T.shape[1]
    cen = centres(ctx, nb)
    out = []
    for k in range(ctx.K):
        if not found[k]:
            out.append(None)
            continue
        q, a, tau = Q[k], A[k], T[k]
        fin = np.isfinite(q) & np.isfinite(a)
        if not fin.any():
            out.append(None)
            continue
        rel = fin & (np.nan_to_num(q) > 0.3 * np.median(q[fin])) & (np.nan_to_num(a) > 0.3 * np.median(a[fin]))
        idx = np.flatnonzero(rel)
        jumps = []
        i = 1
        while i < len(idx):
            if abs(tau[idx[i]] - tau[idx[i - 1]]) > JUMP_MIN_MS * FS / 1000:
                old = np.median(tau[idx[max(0, i - 3):i]])
                new = np.median(tau[idx[i:i + 3]])
                if abs(new - old) > JUMP_MIN_MS * FS / 1000:
                    jumps.append({"bA": int(idx[i - 1]), "bB": int(idx[i]), "delta": float(new - old)})
            i += 1
        dj = tau.copy()
        for j in jumps:
            dj[j["bB"]:] -= j["delta"]
        if len(idx) == 0:
            idx = np.flatnonzero(fin)
        tc = np.maximum.accumulate(Tc[k, idx])
        tv = despike(dj[idx])
        sl = [0.0, 0.0]
        if len(idx) >= 8:                      # continue the trend past the first/last good block
            sl = [np.polyfit(tc[:8], tv[:8], 1)[0], np.polyfit(tc[-8:], tv[-8:], 1)[0]]
        tr = {"tc": tc, "tv": tv, "sl": sl}
        sm = tau_smooth(tr, cen)
        fi = np.flatnonzero(fin)
        af = np.interp(np.arange(nb), fi, a[fin])
        aref = np.interp(np.arange(nb), fi, ndimage.median_filter(a[fin], size=GAIN_MED_BLOCKS, mode="mirror"))
        tr.update({"cen": cen, "dj": sm, "jumps": jumps, "aref": aref, "rel": rel, "gain": af, "q": q})
        out.append(tr)
    return out


def despike(x, tol=0.3):
    """Replace single block timing values that leave the line through their neighbours by > tol samples."""
    x = np.array(x, float)
    if len(x) < 3:
        return x
    pred = np.r_[2 * x[1] - x[2], (x[:-2] + x[2:]) / 2, 2 * x[-2] - x[-3]]
    bad = np.abs(x - pred) > tol
    x[bad] = pred[bad]
    return x


def tau_smooth(tr, n):
    n = np.asarray(n, float)
    if tr.get("pw") is not None:                 # straight pieces joined by clock trims
        return _pw_eval(tr["pw"], n)
    tc, tv, sl = tr["tc"], tr["tv"], tr["sl"]
    t = np.interp(n, tc, tv)
    t = np.where(n < tc[0], tv[0] + sl[0] * (n - tc[0]), t)
    return np.where(n > tc[-1], tv[-1] + sl[1] * (n - tc[-1]), t)


def tau_at(tr, n, splice_override=None):
    t = tau_smooth(tr, n)
    for i, j in enumerate(tr["jumps"]):
        ts = j.get("t", np.inf)
        if splice_override is not None and splice_override[0] == i:
            ts = splice_override[1]
        t = t + j["delta"] * (n >= ts)
    return t


def predict(ctx, k, tr, n0, n1, splice_override=None, early=False):
    n = np.arange(n0 - (IRLEN - 1 - PRE), n1 + PRE)
    xk = C.warp(ctx.xr, n - tau_at(tr, n, splice_override))
    p = signal.oaconvolve(xk, ctx.h_early[k] if early else ctx.h[k], "valid")
    return p * np.interp(np.arange(n0, n1), tr["cen"], tr["aref"])


def place_splices(ctx, tr_all):
    """For each timing jump find the sample where the old timing stops fitting and the new one starts."""
    for k, tr in enumerate(tr_all):
        if tr is None:
            continue
        for i, j in enumerate(tr["jumps"]):
            a = int(tr["cen"][j["bA"]] - BLOCK // 2)
            b = int(tr["cen"][j["bB"]] + BLOCK // 2)
            y = ctx.y(a, b)
            for kk, o in enumerate(tr_all):
                if o is not None and kk != k:
                    y = y - predict(ctx, kk, o, a, b)
            e_old = (y - predict(ctx, k, tr, a, b, (i, np.inf))) ** 2
            e_new = (y - predict(ctx, k, tr, a, b, (i, -np.inf))) ** 2
            cost = np.cumsum(e_old) + (np.sum(e_new) - np.cumsum(e_new))
            j["t"] = a + int(np.argmin(cost)) + 1
    # the same jump on several speakers at the same source position is one fault in the common
    # source: give every speaker the instant found on the loudest of them (weak speakers place it badly)
    jl = []
    for k, tr in enumerate(tr_all):
        if tr is None:
            continue
        loud = float(np.median(tr["aref"]) ** 2 * np.sum(ctx.h[k] ** 2))
        for i, j in enumerate(tr["jumps"]):
            old = float(tau_at(tr, j["t"], (i, np.inf)))
            jl.append({"tr": tr, "i": i, "j": j, "loud": loud, "src": j["t"] - old})
    for x in sorted(jl, key=lambda x: -x["loud"]):
        if x.get("done"):
            continue
        for y in jl:
            if y is not x and not y.get("done") and abs(y["j"]["delta"] - x["j"]["delta"]) < 0.3 * FS / 1000 \
                    and abs(y["src"] - x["src"]) < FS:
                y["j"]["t"] = int(round(x["src"] + float(tau_at(y["tr"], y["j"]["t"], (y["i"], np.inf)))))
                y["done"] = True
        x["done"] = True


TRIM_MIN = 1.5              # timing steps from 1.5 samples up to the jump threshold are clock trims
FINE_WIN = FS // 20         # 50 ms timing resolution for trims


def _fine_timing(ctx, tr_all, k, ks, gn=False):
    """Speaker k's timing every 50 ms by Gauss-Newton against what the model leaves (de-jumped units)."""
    step, marg = int(CHUNK_S * FS), FS // 2
    ts, vs = [], []
    for c0 in range(ctx.n_lo, ctx.n_hi, step):
        c1 = min(c0 + step, ctx.n_hi)
        a, b = c0 - marg, c1 + marg
        y = ctx.y(a, b)
        P = {j: predict(ctx, j, tr_all[j], a, b) for j in ks}
        e = y - sum(P[j] for j in ks if j != k)        # speaker k alone, plus whatever is left
        pk = P[k]
        lags = np.arange(-4, 5)
        if gn:                                         # close to right: Gauss-Newton is unbiased
            NF = sfft.next_fast_len(len(pk))
            d = -sfft.irfft(1j * 2 * np.pi * sfft.rfftfreq(NF) * sfft.rfft(pk, NF), NF)[:len(pk)]
            r = e - pk
            for w in range(marg, marg + c1 - c0 - FINE_WIN + 1, FINE_WIN):
                g = d[w:w + FINE_WIN]
                den = np.dot(g, g)
                if den > 0:
                    n = a + w + FINE_WIN // 2
                    ts.append(n)
                    vs.append(float(tau_smooth(tr_all[k], n)) + float(np.clip(np.dot(r[w:w + FINE_WIN], g) / den, -1, 1)))
            continue
        for w in range(marg, marg + c1 - c0 - FINE_WIN + 1, FINE_WIN):
            seg_e = e[w:w + FINE_WIN]
            c = np.array([np.dot(seg_e, pk[w - l:w - l + FINE_WIN]) for l in lags])
            i = int(np.argmax(c))
            if c[i] <= 0:
                continue
            frac = 0.0
            if 0 < i < len(c) - 1:
                den = c[i - 1] - 2 * c[i] + c[i + 1]
                frac = 0.5 * (c[i - 1] - c[i + 1]) / den if den else 0.0
            n = a + w + FINE_WIN // 2
            ts.append(n)
            vs.append(float(tau_smooth(tr_all[k], n)) + lags[i] + frac)
    return np.array(ts), np.array(vs)


def _pw_eval(pw, n):
    edges, a, b, ref = pw
    i = np.clip(np.searchsorted(edges, n, side="right") - 1, 0, len(a) - 1)
    return a[i] + b[i] * (np.asarray(n, float) - ref[i])


def _model_error(ctx, tr_all, ks, k=None, pw=None):
    """Residual energy (dB) over a few 2 s stretches, optionally with speaker k's timing swapped."""
    keep = tr_all[k].get("pw") if k is not None else None
    if k is not None:
        tr_all[k]["pw"] = pw
    tot = 0.0
    for c in np.linspace(ctx.n_lo + 2 * FS, max(ctx.n_lo + 2 * FS, ctx.n_hi - 4 * FS), 5).astype(int):
        y = ctx.y(c, c + 2 * FS)
        tot += np.sum((y - sum(predict(ctx, j, tr_all[j], c, c + 2 * FS) for j in ks)) ** 2)
    if k is not None:
        tr_all[k]["pw"] = keep
    return 10 * np.log10(tot + 1e-30)


def clock_trims(ctx, tr_all):
    """Find a speaker trimming its clock by a few samples at a time (timing that slides steadily and
    then steps back) and model it as straight pieces joined by steps placed where the residual says."""
    ks = [k for k in range(ctx.K) if tr_all[k] is not None]
    jump = JUMP_MIN_MS * FS / 1000
    for k in ks:
        tr = tr_all[k]
        tr["trims"] = []
        for it in range(2):
            ts, vs = _fine_timing(ctx, tr_all, k, ks)
            if len(ts) < 20:
                break
            x = (ts - ts[0]) / FS
            steps, i = [], 4
            while i < len(vs) - 4:
                lb, la = np.polyfit(x[i - 4:i], vs[i - 4:i], 1), np.polyfit(x[i + 1:i + 5], vs[i + 1:i + 5], 1)
                ok = np.ptp(vs[i - 4:i] - np.polyval(lb, x[i - 4:i])) < 0.6 and \
                    np.ptp(vs[i + 1:i + 5] - np.polyval(la, x[i + 1:i + 5])) < 0.6
                d = np.polyval(la, x[i]) - np.polyval(lb, x[i])
                if ok and TRIM_MIN <= abs(d) < jump:
                    steps.append((int(ts[max(0, i - 2)]), int(ts[min(len(ts) - 1, i + 2)])))
                    i += 4
                else:
                    i += 1
            if len(steps) < 3:
                break
            sizes = np.array([np.polyval(np.polyfit(x[i + 1:i + 5], vs[i + 1:i + 5], 1), x[i]) -
                              np.polyval(np.polyfit(x[i - 4:i], vs[i - 4:i], 1), x[i])
                              for i in [int(np.searchsorted(ts, (a_ + b_) / 2)) for a_, b_ in steps]
                              if 4 <= i < len(vs) - 4])
            if len(sizes) < 3 or np.std(sizes) > 0.5:       # a clock trims by one fixed amount
                break
            old_pw = tr.get("pw")
            edges = [ctx.n_lo - 10 * FS] + [(a_ + b_) // 2 for a_, b_ in steps] + [ctx.n_hi + 10 * FS]
            A_, B_, R_ = [], [], []
            for j in range(len(edges) - 1):
                m = (ts >= edges[j] + FINE_WIN) & (ts < edges[j + 1] - FINE_WIN)
                ref = (max(edges[j], ctx.n_lo) + min(edges[j + 1], ctx.n_hi)) / 2
                if m.sum() >= 2:
                    c = np.polyfit((ts[m] - ref) / FS, vs[m], 1)
                    A_.append(c[1]), B_.append(c[0] / FS), R_.append(ref)
                else:
                    A_.append(float(tau_smooth(tr, ref))), B_.append(0.0), R_.append(ref)
            A_, B_, R_ = np.array(A_), np.array(B_), np.array(R_)
            # place each step at the sample that fits best, judged on the direct sound only (a test
            # prediction with one timing throughout gets the echo of earlier audio wrong)
            h_full = ctx.h[k]
            ctx.h[k] = np.where(np.arange(len(h_full)) < PRE + int(0.005 * FS), h_full, 0.0)
            for j, (a_, b_) in enumerate(steps):
                lo_, hi_ = a_ - FINE_WIN, b_ + FINE_WIN
                y = ctx.y(lo_, hi_)
                others = sum(predict(ctx, q, tr_all[q], lo_, hi_) for q in ks if q != k)
                errs = []
                for side in (j, j + 1):
                    tr["pw"] = (np.array([-np.inf, np.inf]), A_[[side, side]], B_[[side, side]], R_[[side, side]])
                    errs.append((y - others - predict(ctx, k, tr, lo_, hi_)) ** 2)
                cost = np.cumsum(errs[0]) + (np.sum(errs[1]) - np.cumsum(errs[1]))
                edges[j + 1] = lo_ + int(np.argmin(cost)) + 1
            ctx.h[k] = h_full
            tr["pw"] = (np.array(edges, float), A_, B_, R_)
            # keep the staircase only if it explains the recording better than what we had
            if _model_error(ctx, tr_all, ks) > _model_error(ctx, tr_all, ks, k, old_pw) - 1.0:
                tr["pw"] = old_pw
                break
            tr["trims"] = [{"t": round(edges[j + 1] / FS, 3),
                            "samples": round(float(_pw_eval(tr["pw"], edges[j + 1] + 1) - _pw_eval(tr["pw"], edges[j + 1] - 1)), 2)}
                           for j in range(len(steps))]


def regain(ctx, tr_all):
    """Block gains again, from predictions with the final timing (the tracker assumed constant
    timing inside each block, which reads low when a speaker trims its clock)."""
    ks = [k for k in range(ctx.K) if tr_all[k] is not None]
    cen = tr_all[ks[0]]["cen"]
    G = {k: np.full(len(cen), np.nan) for k in ks}
    step, marg = int(CHUNK_S * FS), FS // 2
    for c0 in range(ctx.n_lo, ctx.n_hi, step):
        c1 = min(c0 + step, ctx.n_hi)
        a, b = c0 - marg, c1 + marg
        y = ctx.y(a, b)
        P = np.array([predict(ctx, k, tr_all[k], a, b) / np.maximum(np.interp(np.arange(a, b), tr_all[k]["cen"],
                                                                                   tr_all[k]["aref"]), 1e-9)
                      for k in ks])
        for i, c in enumerate(cen):
            if not (c0 <= c < c1):
                continue
            lo_, hi_ = int(c - BLOCK // 2 - a), int(c + BLOCK // 2 - a)
            if lo_ < 0 or hi_ > len(y):
                continue
            g = _gains(y[lo_:hi_] * WIN, [p[lo_:hi_] * WIN for p in P])
            for j, k in enumerate(ks):
                G[k][i] = g[j]
    for k in ks:
        fin = np.isfinite(G[k])
        if fin.sum() > 5:
            fi = np.flatnonzero(fin)
            tr_all[k]["aref"] = np.interp(np.arange(len(cen)), fi, ndimage.median_filter(G[k][fin], size=GAIN_MED_BLOCKS, mode="mirror"))


# ---- step 5: fine detection, chunk by chunk ---------------------------------
EARLY_MS = 10.0                 # losses are judged on the first 10 ms of each speaker's response
N_EFF_PER_MS = 2 * 13300 / 1000   # independent samples per ms in the whitened 200 Hz-13.5 kHz band
ACTIVE_FRAC = 0.1               # a speaker counts as playing where its prediction is within 10 dB of usual


def usual_levels(ctx, tr_all, ks):
    """Median 30 ms prediction energy of each speaker, sampled at a few places in the span."""
    vals = [[] for _ in ks]
    for c in np.linspace(ctx.n_lo + 2 * FS, max(ctx.n_lo + 2 * FS, ctx.n_hi - 3 * FS), 6).astype(int):
        for i, k in enumerate(ks):
            p = predict(ctx, k, tr_all[k], c, c + FS)
            vals[i].append(np.median(boxsum(np.sum(p[:FS // 48 * 48].reshape(-1, 48) ** 2, 1), 30)))
    return np.array([np.median(v) for v in vals])


def fine_pass(ctx, tr_all):
    ks = [k for k in range(ctx.K) if tr_all[k] is not None]
    eref = usual_levels(ctx, tr_all, ks)
    events, levels, playing = [], [], []
    step, marg = int(CHUNK_S * FS), int(MARGIN_S * FS)
    for c0 in range(ctx.n_lo, ctx.n_hi, step):
        c1 = min(c0 + step, ctx.n_hi)
        a, b = c0 - marg, c1 + marg
        y = ctx.y(a, b)
        P = np.array([predict(ctx, k, tr_all[k], a, b) for k in ks])
        r = y - P.sum(axis=0)
        nbin = len(r) // 48
        rb = r[:nbin * 48].reshape(nbin, 48)
        Pb = P[:, :nbin * 48].reshape(len(ks), nbin, 48)
        PPd = np.einsum("ibs,ibs->bi", Pb, Pb)
        # losses and level changes are fitted against each speaker's direct sound and first reflections
        Pe = np.array([predict(ctx, k, tr_all[k], a, b, early=True) for k in ks])[:, :nbin * 48].reshape(len(ks), nbin, 48)
        PP = np.einsum("ibs,jbs->bij", Pe, Pe)
        RP = np.einsum("bs,ibs->bi", rb, Pe)
        RR = np.sum(rb ** 2, axis=1)
        core = slice((c0 - a) // 48, (c0 - a) // 48 + (c1 - c0) // 48)
        t0 = a / FS
        tb = t0 + (np.arange(nbin) + 0.5) * 48 / FS

        def gfit(w):
            G = boxsum(PP, w)
            q = boxsum(RP, w)
            G = G + np.eye(len(ks))[None] * (1e-3 * np.einsum("bii->b", G)[:, None, None] / len(ks) + 1e-30)
            Gi = np.linalg.inv(G)
            c = np.einsum("bij,bj->bi", Gi, q)
            unexpl = np.maximum(boxsum(RR, w) - np.einsum("bi,bi->b", c, q), 0)
            # noise of each speaker's gain estimate from what the joint fit leaves unexplained (the full
            # inverse: speakers whose sound overlaps share the evidence and are each less certain)
            sig = np.sqrt(unexpl[:, None] * np.einsum("bii->bi", Gi) / (N_EFF_PER_MS * w))
            return 1.0 + c, sig
        (g3, s3), (g10, s10), (g20, s20), (g30, _) = gfit(3), gfit(10), gfit(20), gfit(30)
        # how surely a whole 11.6 ms loss of each speaker would show here: the 10 ms gain's noise
        # (fit noise or its measured scatter, whichever is larger) under 1 / (Z_DIP + 2.33) catches 99 %
        sd10 = np.array([np.maximum(1.4826 * rmed(np.abs(g10[:, i] - rmed(g10[:, i], 1000, 50)), 1000, 50), s10[:, i])
                         for i in range(len(ks))]).T
        catch = sd10 <= 1 / (Z_DIP + 2.33)
        # residual floor and speaker levels (30 ms scale) for verifiability
        e30 = boxsum(RR, 30)
        p30 = boxsum(PPd, 30)
        act = p30 >= ACTIVE_FRAC * eref[None, :]
        anyact = p30.sum(1) >= ACTIVE_FRAC * eref.sum()
        if anyact[core].any():
            on = np.flatnonzero(anyact[core])
            playing += [tb[core][on[0]], tb[core][on[-1]]]
        for i in range(core.start, core.stop, 1000):
            sl = slice(i, min(i + 1000, core.stop))
            pk = np.array([np.median(p30[sl][act[sl, j], j]) if act[sl, j].mean() > 0.5 else np.nan
                           for j in range(len(ks))])
            cf = np.array([np.mean(catch[sl][act[sl, j], j]) if act[sl, j].mean() > 0.5 else np.nan
                           for j in range(len(ks))])
            levels.append((tb[sl.start], np.median(e30[sl]), pk, cf))
        # residual spikes
        e2 = RR + np.r_[RR[1:], RR[-1]]
        fill = np.median(e2[anyact]) if anyact.any() else np.median(e2)
        ref = rmed(np.where(anyact, e2, fill), 1000, 50)        # floor from playing stretches only
        exc = 10 * np.log10((e2 + 1e-30) / (ref + 1e-30))
        for s, e in runs((exc > SPIKE_DB) & anyact, gap=5):
            if not (core.start <= s < core.stop):
                continue
            ev = {"t": tb[s] - 0.0005, "end": tb[e - 1] + 0.0015, "detector": "unexplained_sound",
                  "excess_db": float(exc[s:e].max())}
            ev.update(attribute(ctx, ks, tr_all, r, P, int(ev["t"] * FS) - a, int(ev["end"] * FS) - a))
            events.append(ev)
        # per-speaker gain events
        for ii, k in enumerate(ks):
            name = ctx.names[k]
            # dips judged at 3, 10 and 20 ms: a loss stands out best at about its own length
            low, zs = np.zeros(len(g3), bool), []
            for g, sw in ((g3, s3), (g10, s10), (g20, s20)):
                c = g[:, ii] - 1
                sig = np.maximum(np.maximum(1.4826 * rmed(np.abs(c - rmed(c, 1000, 50)), 1000, 50), sw[:, ii]), 1e-3)
                lw = (g[:, ii] < G_DIP) & ((1 - g[:, ii]) > Z_DIP * sig)
                low |= lw
                zs.append(np.where(lw, (1 - g[:, ii]) / sig, 0))
            zmax = np.max(zs, axis=0)
            for s, e in runs(low, gap=5):
                if e - s < DIP_MIN_MS or not (core.start <= s < core.stop) or not act[s, ii]:
                    continue
                before = g3[max(0, s - 20):max(1, s - 10), ii].mean()
                if before < EDGE_G:
                    continue
                inside = np.flatnonzero(g3[s:e, ii] < G_DIP)       # start where the 3 ms gain drops
                s0 = s + int(inside[0]) if len(inside) else s
                depth = float(min(g3[s:e, ii].min(), g10[s:e, ii].min(), g20[s:e, ii].min()))
                kind = "dropout" if depth < 0.3 else "level_dip"
                events.append({"t": tb[s0] - 0.0005, "end": tb[e - 1] + 0.0005, "detector": kind,
                               "speaker": name, "depth_db": float(20 * np.log10(max(depth, 1e-3))),
                               "z": float(zmax[s:e].max())})
            ldb = 20 * np.log10(np.maximum(g20[:, ii], 1e-3))
            sure = np.abs(g20[:, ii] - 1) > Z_DIP * s20[:, ii]      # change well beyond the fit noise
            for s, e in runs((np.abs(ldb) >= LEVEL_DB) & sure, gap=5):
                if e - s < LEVEL_MIN_MS or not (core.start <= s < core.stop) or not act[s, ii]:
                    continue
                before = g3[max(0, s - 25):max(1, s - 15), ii].mean()
                after = g3[s + 2:min(len(g3), s + 15), ii].mean()
                step_db = np.median(ldb[s:e])
                adb = 20 * np.log10(max(after, 1e-3))
                if abs(20 * np.log10(max(before, 1e-3))) > 1.5 or adb * step_db <= 0 or abs(adb) < 0.4 * abs(step_db):
                    continue
                events.append({"t": tb[s], "end": tb[e - 1], "detector": "level_step", "speaker": name,
                               "step_db": float(np.median(ldb[s:e]))})
            for s, e in runs((ldb < GONE_DB) & sure, gap=5):
                if e - s >= GONE_MIN_MS and core.start <= s < core.stop and act[s, ii]:
                    events.append({"t": tb[s], "end": tb[e - 1], "detector": "disappearance", "speaker": name,
                                   "depth_db": float(np.median(ldb[s:e]))})
    play = (min(playing), max(playing)) if playing else (ctx.n_lo / FS, ctx.n_hi / FS)
    return events, levels, play


def attribute(ctx, ks, tr_all, r, P, i0, i1):
    """Which speaker (if any) explains a burst of residual between r[i0:i1]."""
    a, b = max(0, i0 - 240), min(len(r), i1 + 240)
    rr = r[a:b]
    K = len(ks)
    # each speaker can explain it by a level change (its prediction) or a small timing slip (its derivative)
    Pw = np.hstack([P[:, a:b].T, np.gradient(P[:, a:b], axis=1).T])
    c, *_ = np.linalg.lstsq(Pw, rr, rcond=None)
    tot = np.sum(rr ** 2) + 1e-30
    r2 = 1 - np.sum((rr - Pw @ c) ** 2) / tot
    if r2 >= 0.5:
        contrib = np.array([np.sum((Pw[:, [i, K + i]] @ c[[i, K + i]]) ** 2) for i in range(K)])
        j = int(np.argmax(contrib))
        if contrib[j] >= 0.7 * contrib.sum():
            return {"speaker": ctx.names[ks[j]], "confidence": round(float(r2), 2),
                    "how": f"level coef {c[j]:+.2f}, timing coef {c[K + j]:+.3f} samples"}
    # short sound: which speaker's room response, driven by a short unknown excitation, fits best
    if True:
        # the excitation of a click or burst is short; what follows is its echo in the room
        exc_len = min(i1 - i0, int(0.014 * FS)) + int(0.006 * FS)
        st = max(0, i0 - int(0.003 * FS))
        win = r[st:min(len(r), st + exc_len + int(0.060 * FS))]
        fits = []
        for k in ks:
            hh = ctx.h[k][PRE - 48:PRE - 48 + len(win)]
            H = np.zeros((len(win), exc_len))
            for j in range(exc_len):
                n = min(len(hh), len(win) - j)
                H[j:j + n, j] = hh[:n]
            e, *_ = np.linalg.lstsq(H, win, rcond=None)
            fits.append(1 - np.sum((win - H @ e) ** 2) / (np.sum(win ** 2) + 1e-30))
        o = np.argsort(fits)[::-1]
        if fits[o[0]] >= 0.6 and (len(o) == 1 or (1 - fits[o[1]]) >= 2 * (1 - fits[o[0]])):
            return {"speaker": ctx.names[ks[o[0]]], "confidence": round(float(fits[o[0]]), 2),
                    "how": "room-response fit " + ", ".join(f"{ctx.names[ks[i]]}={fits[i]:.2f}" for i in o)}
        return {"speaker": None, "confidence": round(float(fits[o[0]]), 2),
                "how": "room-response fit " + ", ".join(f"{ctx.names[ks[i]]}={fits[i]:.2f}" for i in o)}


# ---- step 6: timing events --------------------------------------------------
def timing_events(ctx, tr_all):
    ks = [k for k in range(ctx.K) if tr_all[k] is not None]
    events = []
    for k in ks:
        for j in tr_all[k]["jumps"]:
            t = j["t"] / FS
            d = j["delta"] / FS * 1000
            events.append({"t": t, "end": t, "detector": "time_jump", "speaker": ctx.names[k],
                           "delta_ms": round(d, 2), "meaning": "later (repeat)" if d > 0 else "earlier (skip)"})
    stats = {}             # wander is judged over the whole run, in summarise()
    return events, stats


MISMATCH_Q, MISMATCH_S = 0.8, 5.0
LONG_GONE_S = 1.0


def long_disappearances(ctx, A, found):
    """Block gain more than 10 dB under the speaker's usual gain for 1 s or more. The fine
    detector sees short ones; this keeps a long absence one incident from start to end."""
    out = []
    cen = centres(ctx, A.shape[1]) / FS
    for k in range(ctx.K):
        if not found[k]:
            continue
        a = A[k]
        fin = np.isfinite(a)
        if not fin.any():
            continue
        usual = np.nanpercentile(np.abs(a[fin]), 90)
        gone = fin & (np.nan_to_num(a) < usual * 10 ** (GONE_DB / 20))
        for s, e in runs(gone, gap=2):
            if (e - s) * HOP / FS >= LONG_GONE_S:
                out.append({"t": float(cen[s] - HOP / FS / 2), "end": float(cen[e - 1] + HOP / FS / 2),
                            "detector": "disappearance", "speaker": ctx.names[k],
                            "depth_db": round(float(20 * np.log10(max(np.median(np.abs(a[s:e])) / usual, 1e-6))), 1)})
    return out


def templates_stop_matching(ctx, Q, A, found, q_frac=None, Qt=None):
    """Spans where at least half the speakers (2 or more) still sound but no longer match their
    templates: the room or the mic changed (moved laptop, door, person), so nothing is verifiable."""
    ks = [k for k in range(ctx.K) if found[k]]
    if len(ks) < 2:
        return []
    bad = np.zeros(Q.shape[1], int)
    for k in ks:
        q, a = Q[k], A[k]
        fin = np.isfinite(q) & np.isfinite(a)
        if not fin.any():
            continue
        good_q = np.nanpercentile(q[fin], 90)
        good_a = np.nanpercentile(np.abs(a[fin]), 90)
        qq = np.nan_to_num(q)
        still_there = (qq > 0.15 * good_q) | (np.abs(np.nan_to_num(a)) > good_a * 10 ** (-6 / 20))
        bad += fin & (qq < (q_frac or MISMATCH_Q) * good_q) & still_there
    cen = centres(ctx, Q.shape[1]) / FS
    need = max(2, int(np.ceil(len(ks) / 2)))
    lost = bad >= need
    if Qt is not None and np.isfinite(Qt).any():
        # speakers arriving close together can swap explanation between them while their sum still
        # fits: only a drop of the whole model's match is a room change
        good_t = np.nanpercentile(Qt[np.isfinite(Qt)], 90)
        lost &= np.nan_to_num(Qt) < (q_frac or MISMATCH_Q) ** 0.5 * good_t
    return [(float(cen[s]), float(cen[e - 1])) for s, e in runs(lost, gap=4)
            if (e - s) * HOP / FS >= MISMATCH_S]


def merge(events):
    events = sorted(events, key=lambda e: e["t"])
    incs = []
    for e in events:
        spk = e.get("speaker")
        hit = None
        for inc in incs[::-1]:
            if e["t"] - inc["end"] > MERGE_S and inc["end"] < e["t"] - 5:
                break
            close = e["t"] <= inc["end"] + MERGE_S and e["end"] >= inc["start"] - MERGE_S
            same = spk == inc["speaker"] or spk is None or inc["speaker"] is None
            if close and same:
                hit = inc
                break
        if hit is None:
            incs.append({"start": e["t"], "end": e["end"], "speaker": spk, "events": [e]})
        else:
            hit["start"] = min(hit["start"], e["t"])
            hit["end"] = max(hit["end"], e["end"])
            hit["events"].append(e)
            if hit["speaker"] is None and spk is not None:
                hit["speaker"] = spk
    for inc in incs:
        inc["detectors"] = sorted({e["detector"] for e in inc["events"]})
        confs = [e.get("confidence", 1.0) for e in inc["events"] if e.get("speaker") == inc["speaker"]]
        inc["confidence"] = round(float(max(confs)) if confs else 0.0, 2) if inc["speaker"] else 0.0
        inc["duration_ms"] = round((inc["end"] - inc["start"]) * 1000, 1)
        if inc["speaker"] is None:
            inc["speaker"] = "unattributed"
    return incs


# ---- driver: segments, room changes, adaptive templates -------------------
BLEND_STEP_S = 60.0         # templates blended between roll calls are refreshed this often
ADAPT_WIN_S = 10.0          # group audio used to re-learn templates after a room change
ADAPT_MISMATCH_Q = 0.6      # re-learned templates match less tightly: only a bigger drop is a new change
MU_REL, MASK_MUL = 0.01, 100.0   # pull towards the old templates; much more at others' direct sound (else a template learns its neighbour and tracking follows it)
ADAPT_SEG_S = 20.0          # in adaptive mode, templates are re-learned every 20 s
LEAD_S = 2.0                # overlap so stretch boundaries cost no checked time
MIN_SEG_S = 12.0            # shortest stretch analysed on its own
CHECKED_FRAC = 0.98         # CLEAN needs every speaker checked for 98 % of the span
SAME_SPOT_MS = 15.0         # speakers arriving this close together are hard to tell apart


def run_segment(base, temps, lo, hi, seed=None, q_frac=None):
    """Full pipeline on rec samples lo..hi with the given templates (clock and source from base).
    seed: {speaker: timing} known from just before, so those speakers need no search."""
    ctx = Ctx(base.rec, base.src, temps, lo, hi)
    ctx.xr0, ctx.xrbuf, ctx.alpha, ctx.beta = base.xr0, base.xrbuf, base.alpha, base.beta
    uc = [UCache(ctx, k) for k in range(ctx.K)]
    taus, found = acquire(ctx, uc)
    for k, t in (seed or {}).items():
        taus[k], found[k] = float(t), True
    if not any(found):
        return None
    T, A, Q, Tc, Qt = track(ctx, uc, taus, found)
    tr_all = tracks_post(ctx, T, A, Q, Tc, found)
    found = [found[k] and tr_all[k] is not None for k in range(ctx.K)]
    place_splices(ctx, tr_all)
    clock_trims(ctx, tr_all)
    if any(tr is not None and tr.get("trims") for tr in tr_all):
        regain(ctx, tr_all)
    fine_events, levels, play = fine_pass(ctx, tr_all)
    tev, tstats = timing_events(ctx, tr_all)
    tev += long_disappearances(ctx, A, found)
    # a short residual burst at a modelled clock trim is the trim itself (placed to within a sample)
    trims = [t["t"] for tr in tr_all if tr is not None for t in tr.get("trims", [])]
    if trims:
        tt = np.array(sorted(trims))
        def at_trim(e):
            i = np.searchsorted(tt, e["t"])
            near = [tt[j] for j in (i - 1, i) if 0 <= j < len(tt)]
            if e["detector"] in ("unexplained_sound", "level_dip", "dropout") and e["end"] - e["t"] < 0.05 \
                    and any(abs(x - e["t"]) < 0.025 for x in near):
                return True
            return False
        fine_events = [e for e in fine_events if not at_trim(e)]
    # a small, short residual that a sub-half-sample timing slip of one speaker explains is not a
    # dropout, repeat or skip (those explain as a level change or a large jump): noted, not an incident
    def slip(e):
        how = e.get("how", "")
        if e["detector"] == "unexplained_sound" and "timing coef" in how and e.get("excess_db", 99) < 12 \
                and e["end"] - e["t"] < 0.1:
            return abs(float(how.split("timing coef")[1].split()[0])) < 0.5
        return False
    slips = [{"t": round(e["t"], 3), "speaker": e.get("speaker"), "how": e.get("how")} for e in fine_events if slip(e)]
    fine_events = [e for e in fine_events if not slip(e)]
    return {"ctx": ctx, "lo": lo, "hi": hi, "tr": tr_all, "found": found, "T": T,
            "events": fine_events + tev, "levels": levels, "play": play, "tstats": tstats,
            "lost": templates_stop_matching(ctx, Q, A, found, q_frac, Qt), "timing_slips": slips}


def _time_map(seg, k, T, w0, w1):
    """Speaker k's timing over the re-learning window: a robust curve through the tracker's own
    block timings there (it still follows the direct sound after a room change); if those are too
    scattered, a line through the last 20 s before T moved to their median."""
    tr = seg["tr"][k]
    cen, raw = tr["cen"], seg["T"][k]
    inw = (cen >= w0 - HOP) & (cen <= w1 + HOP) & np.isfinite(raw)
    x, v = (cen[inw] - T) / FS, raw[inw]
    if len(x) >= 6:
        keep = np.ones(len(x), bool)
        for _ in range(3):
            c = np.polyfit(x[keep], v[keep], 2)
            keep = np.abs(v - np.polyval(c, x)) < 3.0
            if keep.sum() < 6:
                break
        if keep.sum() >= 0.6 * len(x):
            return lambda n: np.polyval(c, (np.asarray(n, float) - T) / FS)
    sel = tr["rel"] & (cen < T) & (cen > T - 20 * FS)
    c = np.polyfit((cen[sel] - T) / FS, tr["dj"][sel], 1) if sel.sum() >= 4 else np.array([0.0, float(tau_at(tr, T - HOP))])
    off = float(np.median(v - np.polyval(c, x))) if len(x) else 0.0
    return lambda n: np.polyval(c, (np.asarray(n, float) - T) / FS) + off


def reanchor(base, seg, temps, T, w0=None, w1=None, iters=2, before=None, tmap=None, wt=None):
    """New templates from the group recording just after a room change. All speakers' responses
    are fitted jointly, each driven by the source as that speaker plays it (its own timing), and
    each pulled gently towards its old template: the data decides what it can tell apart, the old
    template decides the rest. Timing is then refined per 0.5 s and the fit repeated."""
    known = before if before is not None else seg
    ks = [k for k in range(len(temps)) if known["found"][k]]
    w0 = T + int(0.5 * FS) if w0 is None else w0
    w1 = min(base.n_hi, w0 + int(ADAPT_WIN_S * FS)) if w1 is None else w1
    N, L = w1 - w0, IRLEN
    y = base.y(w0, w1)
    wt = np.ones(N) if wt is None else wt          # 0 where the audio must not be learned from
    idx = np.arange(w0 - (L - 1 - PRE), w1 + PRE)
    if tmap is None:                    # after a room change: a curve through the tracker's block timings
        tmap = {k: _time_map(seg if seg["found"][k] else known, k, T, w0, w1) for k in ks}
    shift = {k: np.zeros(len(idx)) for k in ks}
    # speaker gains from a steady stretch: the 20 s before a room change, else the window itself
    gs = before if before is not None else seg
    gain = {}
    for k in ks:
        tr = gs["tr"][k] if gs["found"][k] else seg["tr"][k]
        sel = (tr["cen"] < T - FS) & (tr["cen"] > T - 20 * FS) & tr["rel"] if gs is before else \
            (tr["cen"] >= w0) & (tr["cen"] <= w1) & tr["rel"]
        gain[k] = max(float(np.median(tr["gain"][sel])) if sel.any() else float(np.interp(T, tr["cen"], tr["aref"])), 1e-6)
    prior = {k: gain[k] * temps[k]["h"].astype(np.float64) for k in ks}
    M = sfft.next_fast_len(N + 2 * L)
    H = {k: prior[k].copy() for k in ks}
    for it in range(iters + 1):
        X = {k: sfft.rfft(C.warp(base.xr, idx - tmap[k](idx) - shift[k]), M) for k in ks}
        A = lambda Hd: sum(sfft.irfft(X[k] * sfft.rfft(Hd[k], M), M)[L - 1:L - 1 + N] for k in ks)
        At = lambda r: {k: sfft.irfft(np.conj(sfft.rfft(r, M)) * X[k], M)[:L][::-1] for k in ks}
        mu0 = MU_REL * N * np.mean(y ** 2) / max(1e-30, np.mean([np.sum(p ** 2) for p in prior.values()]))
        # a template may not grow another speaker's direct sound: heavy pull at those delays
        mu = {}
        e_mean = np.mean([np.sum(prior[j] ** 2) for j in ks])
        for k in ks:
            # relative pull: a quiet speaker must not soak up its louder neighbours' sound
            m = np.full(L, mu0 * e_mean / max(np.sum(prior[k] ** 2), 1e-30))
            for j in ks:
                if j != k:
                    d = PRE + int(round(tmap[j](w0) - tmap[k](w0)))
                    a_, b_ = max(0, d - 48), min(L, d + 48)
                    if b_ > a_ and np.max(np.abs(prior[k][a_:b_])) < 0.25 * np.max(np.abs(prior[k])):
                        m[a_:b_] = MASK_MUL * mu0
            mu[k] = m
        # solve (A'A + mu) D = A'(y - A prior), H = prior + D, by conjugate gradients
        r0 = At(wt * (y - A(prior)))
        D = {k: np.zeros(L) for k in ks}
        R = {k: r0[k].copy() for k in ks}
        Pd = {k: r0[k].copy() for k in ks}
        rr = sum(np.dot(R[k], R[k]) for k in ks)
        for _ in range(50):
            AtAp = At(wt * A(Pd))
            Q = {k: AtAp[k] + mu[k] * Pd[k] for k in ks}
            al = rr / (sum(np.dot(Pd[k], Q[k]) for k in ks) + 1e-30)
            for k in ks:
                D[k] += al * Pd[k]
                R[k] -= al * Q[k]
            rr2 = sum(np.dot(R[k], R[k]) for k in ks)
            if rr2 < 1e-10 * rr:
                break
            for k in ks:
                Pd[k] = R[k] + (rr2 / rr) * Pd[k]
            rr = rr2
        H = {k: prior[k] + D[k] for k in ks}
        if it == iters:
            break
        # timing per 0.5 s block for each speaker by Gauss-Newton on what the joint fit leaves
        r = wt * (y - A(H))
        w = 2 * np.pi * sfft.rfftfreq(M)
        for k in ks:
            dyk = -sfft.irfft(X[k] * 1j * w * sfft.rfft(H[k], M), M)[L - 1:L - 1 + N]
            cs, ds = [], []
            for c in range(0, N - FS // 2 + 1, FS // 4):
                g = dyk[c:c + FS // 2]
                cs.append(w0 + c + FS // 4)
                ds.append(np.dot(r[c:c + FS // 2], g) / (np.dot(wt[c:c + FS // 2] * g, g) + 1e-30))
            ds = ndimage.median_filter(np.clip(ds, -2, 2), size=3, mode="nearest")
            shift[k] = shift[k] + np.interp(idx, cs, ds)
    fit = 10 * np.log10(np.sum(wt * y ** 2) / (np.sum(wt * (y - A(H)) ** 2) + 1e-30))
    seeds = {k: float(tmap[k](w0) + shift[k][w0 - idx[0]]) for k in ks}
    out = []
    for k in range(len(temps)):
        t = dict(temps[k])
        t.setdefault("roll_energy", float(np.sum(temps[k]["h"].astype(np.float64) ** 2)))
        tracked = True
        if seg["found"][k] and before is None:             # rolling update: only speakers followed well
            tr = seg["tr"][k]
            inw = (tr["cen"] >= w0) & (tr["cen"] <= w1) & np.isfinite(tr["q"])
            good = np.nanpercentile(tr["q"][np.isfinite(tr["q"])], 90) if np.isfinite(tr["q"]).any() else 0
            tracked = inw.any() and np.nanmean(tr["q"][inw]) >= 0.5 * good
        if k in ks and tracked and np.sum(H[k] ** 2) >= 0.1 * np.sum(prior[k] ** 2):   # a silent speaker is not learned away
            t["h"] = (H[k] / gain[k]).astype(np.float32)
            t["adapted"] = True
        out.append(t)
    return out, fit, seeds


RELEARN_S = 20.0            # group audio each stretch's templates are re-learned from
RELEARN_GAIN_DB = 1.0       # re-learned templates are kept only if they explain that audio this much better


def relearn(base, seg, temps, w0, w1, mask_events=True):
    """Templates re-learned from the group audio on rec samples w0..w1, starting from `temps`, or None
    when the new templates do not explain that audio clearly better. Moments around incidents (0.3 s)
    and timing jumps (1 s) are left out of the learning, so a fault is not learned into a template; a
    window that is more than half such moments is not learned from. A speaker's sound at the mic in
    a group run is not quite its sound in its roll call (in q1-quad-all-four the roll-call templates
    explained 4.6 dB of the group, re-learned ones 17.8 dB of audio they had not seen)."""
    ks = [k for k in range(len(temps)) if seg["found"][k]]
    if len(ks) < 2 or w1 - w0 < 8 * FS:
        return None
    wt = np.ones(w1 - w0)
    hi_ok = seg["hi"] - FS // 4          # the stretch's own last moments always look like a loss
    for e in seg["events"] if mask_events else []:     # (not when they come from templates known not to fit)
        if e["t"] * FS < hi_ok:
            wt[max(0, int((e["t"] - 0.3) * FS) - w0):max(0, int((e["end"] + 0.3) * FS) - w0)] = 0
    for k in ks:
        for j in seg["tr"][k]["jumps"]:
            t = j.get("t")
            if t is not None:
                wt[max(0, int(t - FS) - w0):max(0, int(t + FS) - w0)] = 0
    if wt.mean() < 0.5:
        return None
    ctx = seg["ctx"]
    y = base.y(w0, w1)
    old = 10 * np.log10(np.sum(wt * y ** 2) / (np.sum(wt * (y - sum(predict(ctx, k, seg["tr"][k], w0, w1) for k in ks)) ** 2) + 1e-30))
    # timing as tracked (accurate here; a smooth curve through it misses a speaker wandering by ms)
    tmap = {k: (lambda tr: lambda n: tau_at(tr, np.asarray(n, float)))(seg["tr"][k]) for k in ks}
    new, fit, _ = reanchor(base, seg, temps, w0, w0, w1, tmap=tmap, wt=wt)
    if os.environ.get("SOAK_DEBUG"):
        print(f"relearn {w0 / FS:.1f}-{w1 / FS:.1f} s ({100 * wt.mean():.0f} % used): old {old:.1f} dB, new {fit:.1f} dB",
              file=sys.stderr)
    return new if fit >= old + RELEARN_GAIN_DB else None


def cut(seg, a, b, edge_hi=False):
    """Keep a segment's results between rec samples a and b only."""
    s = dict(seg)
    s["edge_hi"] = edge_hi
    s["lo"], s["hi"] = a, b
    s["events"] = [e for e in seg["events"] if a / FS <= e["t"] < b / FS - 0.2]
    s["levels"] = [l for l in seg["levels"] if a / FS <= l[0] < b / FS]
    return s


def load_rollcalls(rec, src, specs, temps_from_files):
    """--rollcall NAME:T0:T1 -> {name: [(centre_s, template), ...]}; template files count as time -inf."""
    rc = {}
    for t in temps_from_files:
        rc.setdefault(t["name"], []).append((-np.inf, t))
    for spec in specs:
        try:
            name, a, b = spec.split(":")
            a, b = float(a), float(b)
        except ValueError:
            raise Fail(f"--rollcall wants NAME:T0:T1, got {spec!r}")
        try:
            t = C.calibrate_best(rec, src, int(a * FS), int(b * FS), name, vouched=getattr(Ctx, "vouched", False))
        except Fail as e:                     # one bad roll call must not stop the others being judged
            print(f"WARNING: roll call {spec}: {e}", file=sys.stderr)
            rc.setdefault(name, [])
            continue
        print(f"roll call {name} {a:.1f}-{b:.1f} s: best stretch {t['from_s']:.1f}-{t['to_s']:.1f} s explains "
              f"{t['srr_db']:.1f} dB, level {t['level_dbfs']:.1f} dBFS" + ("  POOR: speaker cannot be verified" if t["poor"] else ""),
              file=sys.stderr)
        rc.setdefault(name, []).append(((a + b) / 2, t))
    for v in rc.values():
        v.sort(key=lambda x: x[0])
        # later roll calls anchored like the first (a speaker with near-equal arrivals can lock on another)
        for i in range(1, len(v)):
            if np.isfinite(v[i][0]) and np.isfinite(v[0][0]):
                ref, h = v[0][1]["h"].astype(np.float64), v[i][1]["h"].astype(np.float64)
                W = int(0.03 * FS)
                c = signal.correlate(h, ref, "full", method="fft")[len(ref) - 1 - W:len(ref) + W]
                lag = int(np.argmax(c)) - W
                if lag:
                    h = np.roll(h, -lag)
                    h[-lag:] = 0 if lag > 0 else h[-lag:]
                    if lag < 0:
                        h[:-lag] = 0
                    t = dict(v[i][1], h=h.astype(np.float32), anchor_shift_ms=round(lag / FS * 1000, 2))
                    v[i] = (v[i][0], t)
    return rc


SETTLE_S = 3.0              # first seconds after playback starts: reported as START, not judged


def playback_start(rec, n_lo, n_hi):
    """First 50 ms frame 15 dB over the quiet floor that stays up for 1 s; n_lo if already playing."""
    x = rec.get(n_lo, min(n_hi, n_lo + 30 * FS))
    x = signal.sosfiltfilt(signal.butter(4, [150, 14000], "bandpass", fs=FS, output="sos"), x)
    fr = FS // 20
    e = 10 * np.log10(np.add.reduceat(x ** 2, np.arange(0, len(x) - fr + 1, fr)) + 1e-20)
    floor = np.percentile(e[:max(1, min(len(e), 40))], 5)
    up = e > floor + 15
    for i in range(len(up) - 20):
        if up[i:i + 20].all():
            return n_lo + i * fr if i > 0 else n_lo
    return n_lo


def evidence(rec, t0, t1):
    """Raw-recording band levels during an incident against the second before it."""
    a, b = int(t0 * FS), max(int(t1 * FS), int(t0 * FS) + FS // 100)
    x = rec.get(a - FS - 2048, b + 2048)
    out = {}
    for name, sos in (("below_150Hz", signal.butter(4, 150, "lowpass", fs=FS, output="sos")),
                      ("in_band", signal.butter(4, [150, 14000], "bandpass", fs=FS, output="sos")),
                      ("above_14_5kHz", signal.butter(4, 14500, "highpass", fs=FS, output="sos"))):
        y = signal.sosfiltfilt(sos, x)[2048:-2048]
        ev, pre = y[FS:FS + b - a], y[:FS]
        n = len(ev)
        ref = np.median([np.mean(pre[i:i + n] ** 2) for i in range(0, FS - n, max(1, n // 2))]) if n < FS else np.mean(pre ** 2)
        out[name + "_db"] = round(float(10 * np.log10((np.mean(ev ** 2) + 1e-20) / (ref + 1e-20))), 1)
    return out


def temps_at(rc, names, t_s):
    """Each speaker's template at time t_s: between two roll calls a time-weighted blend of them
    (speakers' sound drifts slowly over a run), otherwise the nearest roll call."""
    out = []
    for n in names:
        v = [x for x in rc[n] if np.isfinite(x[0])]
        before = [x for x in v if x[0] <= t_s]
        after = [x for x in v if x[0] > t_s]
        if before and after:
            (ta, A), (tb, B) = before[-1], after[0]
            w = (t_s - ta) / (tb - ta)
            out.append(dict(A, h=((1 - w) * A["h"].astype(np.float64) + w * B["h"].astype(np.float64)).astype(np.float32),
                            blend=round(w, 3)))
        else:
            out.append(min(rc[n], key=lambda x: abs(x[0] - t_s))[1])
    return out


def analyze(rec_path, src_path, template_paths, t0=None, t1=None, self_cal=None, rollcalls=(), adapt=True,
            settle=SETTLE_S, relearn_templates=True):
    started = time.time()
    vouched = C.check_sidecar(rec_path)
    rec, src = C.Audio(rec_path), C.Audio(src_path)
    Ctx.vouched = vouched
    n_lo = int((t0 or 0) * FS)
    n_hi = min(rec.n, int(t1 * FS)) if t1 else rec.n
    if n_hi - n_lo < 10 * FS:
        raise Fail("analysed span is shorter than 10 s")
    files = [C.load_template(p) for p in template_paths]
    n_play = playback_start(rec, n_lo, n_hi)
    if self_cal:                       # learn the speaker after the start-up settle window
        c0 = n_play + int((settle if n_play > n_lo else 0) * FS)
        files.append(C.calibrate(rec, src, c0, min(n_hi, c0 + int(self_cal * FS)), "self", vouched=vouched))
    rc = load_rollcalls(rec, src, rollcalls, files)
    if not rc:
        raise Fail("no templates (give --templates, --rollcall or --self-calibrate)")
    missing = [n for n, v in rc.items() if not v]
    rc = {n: v for n, v in rc.items() if v}
    if not rc:
        raise Fail("no usable roll call or template")
    names = list(rc)
    temps = temps_at(rc, names, (n_lo / FS + min(n_hi / FS, n_lo / FS + BLEND_STEP_S)) / 2)
    base = Ctx(rec, src, temps, n_lo, n_hi)
    alpha, beta = global_clock(base)
    build_xr(base, alpha, beta)
    base.alpha, base.beta = alpha, beta
    # with two or more roll calls for a speaker, templates are blended in time: refresh every 60 s
    multi = any(sum(np.isfinite(x[0]) for x in v) >= 2 for v in rc.values())
    roll = relearn_templates and len(names) >= 2
    bounds = list(range(n_lo + int(BLEND_STEP_S * FS), n_hi - int(MIN_SEG_S * FS), int(BLEND_STEP_S * FS))) \
        if multi or roll else []
    segs, room_changes, unchecked = [], [], []
    s0, mode, guard, fresh, settle_from, seed, learned_q = n_lo, "full", 0, True, None, None, {}
    while s0 < n_hi - MIN_SEG_S * FS and guard < 1000:
        guard += 1
        nb = next((b for b in bounds if b > s0 + MIN_SEG_S * FS), n_hi)
        s1 = nb if mode == "full" else min(nb, s0 + int(ADAPT_SEG_S * FS))
        if n_hi - s1 < MIN_SEG_S * FS:
            s1 = n_hi
        seg = run_segment(base, temps, s0 if fresh else max(n_lo, s0 - int(LEAD_S * FS)), s1,
                          None if fresh else seed, ADAPT_MISMATCH_Q if mode == "adaptive" else None)
        if seg is None:
            if guard == 1:
                raise Fail("none of the templates matches the recording")
            unchecked.append((s0, s1))
            s0, fresh = s1, True
            continue
        if roll and not segs and mode == "full":
            # first stretch: the roll-call templates may not fit the group at all; learn from up to 40 s
            # of it (whatever it holds: there is nothing better to start from), analyse it again, and
            # learn once more from that better-followed timing
            w0 = seg["lo"] + 2 * FS
            for it in range(2):
                new = relearn(base, seg, temps, w0, min(s1 - FS, w0 + int(2 * RELEARN_S * FS)), mask_events=it > 0)
                if new is None:
                    break
                temps = new
                seg = run_segment(base, temps, seg["lo"], s1) or seg
        seg["mode"], seg["edge_lo"] = mode, fresh
        lost = [l for l in seg["lost"] if l[1] * FS > s0] if adapt else []
        if lost:
            Tc = max(s0, int(lost[0][0] * FS) - HOP)
            Te = int(lost[0][1] * FS)
            settling = fresh and room_changes and settle_from == s0    # same change, still re-learning
            if Tc - s0 >= 2 * FS:
                segs.append(cut(seg, s0, Tc, edge_hi=True))
            elif settling and s0 in room_changes:
                unchecked.append((s0, Te))         # re-learning right after a change did not hold
                Tc = Te
            elif Tc > s0:
                unchecked.append((s0, Tc))
            if n_hi - Tc < MIN_SEG_S * FS:
                unchecked.append((Tc, n_hi))
                s0 = n_hi
                break
            # tracks with the old templates just after the change give each speaker's timing there
            w0 = Tc + int(0.5 * FS)
            w1 = min(n_hi, w0 + int(ADAPT_WIN_S * FS))
            probe = run_segment(base, temps, Tc, min(n_hi, w1 + 2 * FS)) or seg
            temps, fit, seed = reanchor(base, probe, temps, Tc, w0, w1, before=seg)
            if not settling:
                room_changes.append(Tc)
            settle_from, learned_q = Tc, {}
            s0, mode, fresh = Tc, "adaptive", True
            continue
        segs.append(cut(seg, s0, s1))
        if adapt and mode == "adaptive" and s1 < n_hi:
            # keep learning: next stretch's templates from the last clean 10 s of this one
            w1 = s1 - int(0.5 * FS)
            w0 = w1 - int(ADAPT_WIN_S * FS)
            busy = any(w0 / FS - 0.5 <= e["t"] <= w1 / FS + 0.5 for e in seg["events"])
            slipping = False                    # re-learn only when the templates have started to slip
            for k in range(len(temps)):
                if seg["found"][k]:
                    tr = seg["tr"][k]
                    inw = (tr["cen"] >= w0) & (tr["cen"] <= w1) & np.isfinite(tr["q"])
                    if inw.any() and np.nanmean(tr["q"][inw]) < 0.95 * learned_q.get(k, 1.0):
                        slipping = True
            if w0 > seg["lo"] + FS and not busy:
                temps, fit, _ = reanchor(base, seg, temps, w0, w0, w1)
                learned_q = {}
            for k in range(len(temps)):
                if seg["found"][k] and k not in learned_q:
                    tr = seg["tr"][k]
                    inw = (tr["cen"] >= w0) & (tr["cen"] <= w1) & np.isfinite(tr["q"])
                    if inw.any():
                        learned_q[k] = float(np.nanmean(tr["q"][inw]))
            seed = {k: float(tau_at(seg["tr"][k], max(n_lo, s1 - int(LEAD_S * FS)))) for k in range(len(temps)) if seg["found"][k]}
        if mode != "adaptive":
            seed = {k: float(tau_at(seg["tr"][k], max(n_lo, s1 - int(LEAD_S * FS)))) for k in range(len(temps)) if seg["found"][k]}
        if roll and mode == "full" and s1 < n_hi:
            # next stretch: templates re-learned from the last 20 s of this one (kept as they are when
            # that audio held an incident, a timing jump, or the new ones fit no better)
            w1 = s1 - FS // 2
            new = relearn(base, seg, temps, max(seg["lo"] + FS, w1 - int(RELEARN_S * FS)), w1)
            if new is not None:
                temps = new
        elif s1 == nb and s1 < n_hi and nb in bounds:   # blended roll-call templates for the next stretch
            temps, mode = temps_at(rc, names, (s1 + min(n_hi, s1 + BLEND_STEP_S * FS)) / 2 / FS), "full"
        s0, fresh = s1, False
    if s0 < n_hi and (not segs or segs[-1]["hi"] < n_hi) and not any(b >= n_hi for a, b in unchecked):
        unchecked.append((s0, n_hi))
    if not segs:
        raise Fail("no stretch of the recording could be checked")
    res = summarise(base, names, rc, segs, room_changes, unchecked, n_lo, n_hi, alpha, beta,
                    rec_path, src_path, started, adapt, n_play, settle)
    for n in names:                           # a speaker whose roll call explains < 10 dB is never verified
        fits = [round(float(t["srr_db"]), 1) for _, t in rc[n]]
        res["speakers"][n]["rollcall_fit_db"] = fits
        if any(t.get("poor") for _, t in rc[n]):
            res["speakers"][n]["verifiable"] = False
            res["speakers"][n]["why_unverifiable"] = "roll-call model explains < 10 dB"
    for n in missing:
        res["speakers"][n] = {"found": False, "verifiable": False, "level_re_floor_db": None,
                              "why_unverifiable": "no usable roll call", "incidents": 0,
                              "clock_trims": {"count": 0, "total_ms": 0, "list": []}}
    res["_rc"] = rc
    return res


def run_timing(segs, names, lo_ok, hi_ok):
    """Timing over the whole run, once per second, continuous across stretches, with each speaker's
    timing jumps taken out (those are reported as jumps). Two or more speakers: drift is the change in
    their offsets (a common drift against the source is the clock, not a fault); one speaker: the
    departure from a straight line. Excursions beyond 3 ms, or faster than 1 ms/s, are incidents."""
    K = len(names)
    secs = np.arange(np.ceil(lo_ok), np.floor(hi_ok))
    full = np.full((K, len(secs)), np.nan)          # timing including jumps (the real offsets)
    dj = np.full((K, len(secs)), np.nan)            # timing with jumps taken out
    carry = np.zeros(K)
    for s in segs:
        m = (secs >= s["lo"] / FS) & (secs < s["hi"] / FS)
        for k in range(K):
            if not s["found"][k]:
                continue
            tr, n = s["tr"][k], secs[m] * FS
            full[k, m] = tau_at(tr, n) / FS * 1000
            inside = sum(j["delta"] * (n >= j.get("t", np.inf)) for j in tr["jumps"])
            dj[k, m] = (tau_at(tr, n) - inside) / FS * 1000 - carry[k]
        for k in range(K):
            if s["found"][k]:
                carry[k] += sum(j["delta"] for j in s["tr"][k]["jumps"]) / FS * 1000
    events, timing = [], {"pairs": {}, "speakers": {}}
    def excursions(x, who, t):
        ok = np.isfinite(x)
        if ok.sum() < 10:
            return
        dev = x - np.nanmedian(x)
        rate = np.gradient(ndimage.uniform_filter1d(np.where(ok, x, np.nanmedian(x)), 9, mode="nearest"))
        for mask, what in ((np.abs(dev) > WANDER_MS, "wander"), (np.abs(rate) > RATE_MS_S, "rate")):
            for a, b in runs(mask & ok, gap=2):
                events.append({"t": float(t[a]), "end": float(t[b - 1]) + 1, "detector": "timing_drift",
                               "speaker": who, "kind": what,
                               "max_dev_ms": round(float(np.nanmax(np.abs(dev[a:b]))), 2),
                               "max_rate_ms_per_s": round(float(np.nanmax(np.abs(rate[a:b]))), 2)})
    if K == 1:
        ok = np.isfinite(dj[0])
        if ok.sum() >= 10:
            c = np.polyfit(secs[ok], dj[0][ok], 1)
            excursions(dj[0] - np.polyval(c, secs), names[0], secs)
    elif K == 2:
        excursions(dj[1] - dj[0], names[0] + "+" + names[1], secs)
    else:
        common = np.nanmedian(dj - np.nanmedian(dj, axis=1, keepdims=True), axis=0)
        for k in range(K):
            excursions(dj[k] - np.nanmedian(dj[k]) - common, names[k], secs)
    for i in range(K):
        x = dj[i] - np.nanmedian(dj[i])
        timing["speakers"][names[i]] = {"max_dev_ms": round(float(np.nanmax(np.abs(x))), 2) if np.isfinite(x).any() else None}
        for j in range(i + 1, K):
            d = full[j] - full[i]
            ok = np.isfinite(d)
            if ok.sum() < 2:
                continue
            med = float(np.median(d[ok]))
            far = runs(ok & (np.abs(d - med) > WANDER_MS))
            longest = max(far, key=lambda r: r[1] - r[0]) if far else None
            timing["pairs"][f"{names[j]} minus {names[i]}"] = {
                "min_ms": round(float(d[ok].min()), 2), "median_ms": round(med, 2), "max_ms": round(float(d[ok].max()), 2),
                "longest_beyond_3ms": ({"from_s": float(secs[longest[0]]), "seconds": int(longest[1] - longest[0]),
                                        "max_ms_from_median": round(float(np.abs(d[longest[0]:longest[1]] - med).max()), 2)}
                                       if longest else None)}
    return events, timing


def summarise(base, names, rc, segs, room_changes, unchecked, n_lo, n_hi, alpha, beta,
              rec_path, src_path, started, adapt, n_play, settle):
    K = len(names)
    play0 = min(s["play"][0] for s in segs)
    play1 = max(s["play"][1] for s in segs)
    lo_ok = max(n_lo / FS, play0) + EDGE_IGNORE_S
    # playback starting inside the span: its first `settle` seconds are described, not judged
    start_from = n_play / FS if n_play > n_lo else None
    if start_from is not None:
        lo_ok = max(lo_ok, start_from + settle)
    hi_ok = min(n_hi / FS, play1) - EDGE_IGNORE_S
    events, start_events = [], []
    first = segs[0]
    arrival = {names[k]: float(tau_at(first["tr"][k], first["lo"] + FS)) / FS * 1000
               for k in range(K) if first["found"][k]}
    for s in segs:
        a = max(lo_ok, s["lo"] / FS + (EDGE_IGNORE_S if s.get("edge_lo") else 0))
        b = min(hi_ok, s["hi"] / FS - (EDGE_IGNORE_S if s.get("edge_hi") else 0))
        for e in s["events"]:
            if start_from is not None and start_from - 0.5 <= e["t"] < lo_ok:
                start_events.append(e)
            if a <= e["t"] <= b:
                e = dict(e)
                if s["mode"] == "adaptive" and e.get("speaker"):
                    e["attribution"] = "reduced: templates re-learned from the group audio after a room change"
                events.append(e)
        if not adapt:
            for la, lb in s["lost"]:
                events = [e for e in events if not la - 0.5 <= e["t"] <= lb + 0.5]
                events.append({"t": la, "end": lb, "detector": "templates_stop_matching",
                               "note": "most speakers still sound but no longer match their templates"})
    tdrift, timing = run_timing(segs, names, lo_ok, hi_ok)
    events += tdrift
    incidents = merge(events)
    start = merge(start_events) if start_events else []
    for inc in incidents + start:
        if inc["speaker"] == "unattributed" or any(e["detector"] == "unexplained_sound" for e in inc["events"]):
            inc["evidence"] = evidence(base.rec, inc["start"], inc["end"])
            fits = [e.get("how") for e in inc["events"] if e.get("how")]
            if fits:
                inc["evidence"]["fit"] = fits[0]
    for inc in incidents:
        if any("attribution" in e for e in inc["events"]) and inc["speaker"] in arrival:
            near = [n for n, t in arrival.items() if abs(t - arrival[inc["speaker"]]) <= SAME_SPOT_MS]
            inc["attribution"] = "reduced (after a room change)"
            if len(near) > 1:
                inc["one_of"] = near
    # seconds checked per speaker: full mode, adaptive mode, not at all
    secs = np.arange(np.ceil(lo_ok), np.floor(hi_ok))
    mode_at = np.full(len(secs), "", dtype=object)
    for s in segs:
        a = s["lo"] / FS + (EDGE_IGNORE_S if s.get("edge_lo") else 0)
        b = s["hi"] / FS - (EDGE_IGNORE_S if s.get("edge_hi") else 0)
        mode_at[(secs >= max(a, lo_ok)) & (secs < b)] = s["mode"]
        if not adapt:
            for la, lb in s["lost"]:
                mode_at[(secs >= la) & (secs < lb)] = ""
    for a, b in unchecked:
        mode_at[(secs >= a / FS) & (secs < b / FS)] = ""
    speakers, spans_total = {}, len(secs)
    for k, name in enumerate(names):
        snr_at = np.full(len(secs), np.nan)
        caught_at = np.full(len(secs), np.nan)
        seen = np.zeros(len(secs), bool)
        gains, floors = [], []
        for s in segs:
            if not s["found"][k]:
                continue
            ks = [j for j in range(K) if s["found"][j]]
            i = ks.index(k)
            tk = s["ctx"].temps[k]          # after re-learning, judge by the roll-call level
            scale = tk.get("roll_energy", 1.0) / max(float(np.sum(tk["h"].astype(np.float64) ** 2)), 1e-30) \
                if "roll_energy" in tk else 1.0
            for (lt, fl, pk, cf) in s["levels"]:
                j = int(np.floor(lt)) - int(np.floor(lo_ok))
                if 0 <= j < len(secs) and np.isfinite(pk[i]):
                    snr_at[j] = 10 * np.log10((pk[i] * scale + 1e-30) / (fl + 1e-30))
                if 0 <= j < len(secs):
                    caught_at[j] = cf[i]
                    seen[j] = True
            tr = s["tr"][k]
            gains += list(tr["gain"][tr["rel"]] if tr["rel"].any() else tr["gain"])
        # checked = a whole 11.6 ms loss of this speaker would have been caught (99 %) through at least
        # 90 % of that second; a second in which the source gave it nothing to play counts as checked
        ok = seen & np.where(np.isfinite(caught_at), caught_at >= 0.9, True)
        full = int(np.sum(ok & (mode_at == "full")))
        adap = int(np.sum(ok & (mode_at == "adaptive")))
        frac = (full + adap) / max(1, spans_total)
        sp = {"found": any(s["found"][k] for s in segs),
              "level_re_floor_db": round(float(np.nanmedian(snr_at)), 1) if np.isfinite(snr_at).any() else None,
              "gain_db_re_template": round(float(20 * np.log10(max(np.median(gains), 1e-6))), 1) if gains else None,
              "checked_full_s": full, "checked_adaptive_s": adap, "not_checked_s": spans_total - full - adap,
              "checked_fraction": round(frac, 4), "verifiable": frac >= CHECKED_FRAC,
              "loss_11ms_caught_fraction": round(float(np.mean(ok)), 4),
              "unverifiable_spans_s": [[float(secs[a]), float(secs[b - 1] + 1)] for a, b in runs(~ok | (mode_at == ""))],
              "arrival_ms": round(arrival.get(name, np.nan), 2)}
        sp["max_dev_ms"] = timing["speakers"].get(name, {}).get("max_dev_ms")
        trims = [t for s in segs if s["found"][k] for t in s["tr"][k].get("trims", [])]
        sp["clock_trims"] = {"count": len(trims), "total_ms": round(sum(t["samples"] for t in trims) / FS * 1000, 2),
                             "list": trims[:200]}
        sp["sub_sample_timing_slips"] = sum(1 for s in segs for x in s.get("timing_slips", [])
                                            if x["speaker"] == name and lo_ok <= x["t"] <= hi_ok)
        sp["incidents"] = sum(1 for inc in incidents if inc["speaker"] == name)
        speakers[name] = sp
    ref = next((k for k in range(K) if first["found"][k]), 0)
    series = {"t_s": [float(t) for t in secs]}
    for k in range(K):
        col_t, col_g = [], []
        for t in secs:
            s = next((s for s in segs if s["lo"] / FS <= t < s["hi"] / FS), None)
            if s is None or not (s["found"][k] and s["found"][ref]):
                col_t.append(None)
                col_g.append(None)
                continue
            n = t * FS
            col_t.append(round(float(tau_at(s["tr"][k], n) - tau_at(s["tr"][ref], n)) / FS * 1000, 3))
            col_g.append(round(float(20 * np.log10(max(np.interp(n, s["tr"][k]["cen"], s["tr"][k]["gain"]), 1e-6))), 2))
        series[names[k] + "_minus_" + names[ref] + "_ms"] = col_t
        series[names[k] + "_gain_db"] = col_g
    return {
        "recording": rec_path, "source": src_path, "span_s": [n_lo / FS, n_hi / FS],
        "checked_span_s": [lo_ok, hi_ok],
        "clock_ppm": round((1 / alpha - 1) * 1e6, 2),
        "source_offset_s": round(float((n_lo - (alpha * n_lo + beta)) / FS), 4),
        "room_changes_s": [round(t / FS, 2) for t in room_changes],
        "timing": timing,
        "playback_start_s": round(n_play / FS, 2) if n_play > n_lo else None,
        "settle_s": settle, "start": start,
        "segments": [{"from_s": round(s["lo"] / FS, 2), "to_s": round(s["hi"] / FS, 2), "mode": s["mode"]} for s in segs],
        "not_checked_s": [[round(a / FS, 2), round(b / FS, 2)] for a, b in unchecked],
        "speakers": speakers, "incidents": incidents, "timing_series": series,
        "runtime_s": round(time.time() - started, 1),
        "_map": (alpha, beta, [(s["lo"], s["hi"], {names[k]: s["tr"][k] for k in range(K) if s["found"][k]},
                                {names[k]: s["ctx"].temps[k]["h"] for k in range(K)})
                               for s in segs]),
    }


def rec_to_source_s(res, name, t):
    alpha, beta, segs = res["_map"]
    out = []
    for x in np.atleast_1d(t):
        n = x * FS
        lo, hi, trs = min(segs, key=lambda s: 0 if s[0] <= n < s[1] else min(abs(n - s[0]), abs(n - s[1])))[:3]
        tr = trs.get(name) or next(iter(trs.values()))
        out.append((alpha * (n - float(tau_at(tr, n))) + beta) / FS)
    return np.array(out)


def check_expect(res, faults, speaker):
    out, used = [], set()
    known = {n for s in res["_map"][2] for n in s[2]}
    windows = [(f["t"] - 0.1, f["t"] + f["dur_ms"] / 1000 + 0.1) for f in faults]
    for f, (lo, hi) in zip(faults, windows):
        found = attributed = False
        on = set()
        for i, inc in enumerate(res["incidents"]):
            # map through the incident's own speaker timing (speakers can be far apart in time)
            who = inc["speaker"] if inc["speaker"] in known else speaker
            s, e = rec_to_source_s(res, who, [inc["start"], inc["end"]])
            if s <= hi and e >= lo:
                found = True
                used.add(i)
                on.add(inc["speaker"])
                attributed |= inc["speaker"] == speaker or speaker in inc.get("one_of", [])
        out.append({**f, "found": found, "attributed": attributed, "found_on": sorted(on)})
    extra = [inc for i, inc in enumerate(res["incidents"]) if i not in used]
    return out, extra


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("rec")
    ap.add_argument("--source", required=True)
    ap.add_argument("--templates", nargs="*", default=[])
    ap.add_argument("--json")
    ap.add_argument("--expect")
    ap.add_argument("--expect-speaker")
    ap.add_argument("--start-wallclock")
    ap.add_argument("--from", dest="t0", type=float)
    ap.add_argument("--to", dest="t1", type=float)
    ap.add_argument("--self-calibrate", type=float)
    ap.add_argument("--rollcall", action="append", default=[], metavar="NAME:T0:T1",
                    help="a stretch where only NAME plays; repeat for each speaker, and again later in the run")
    ap.add_argument("--no-adapt", action="store_true", help="do not re-learn templates after a room change")
    ap.add_argument("--settle", type=float, default=SETTLE_S,
                    help="seconds after playback starts that are described under START but not judged (default 3)")
    ap.add_argument("--fixed-templates", action="store_true",
                    help="use the roll-call templates throughout (by default, with two or more speakers, each "
                         "60 s stretch uses templates re-learned from the 20 s of group audio before it)")
    ap.add_argument("--save-map",help="write the tracked timing, gains and templates here (for inject.py)")
    a = ap.parse_args()
    try:
        res = analyze(a.rec, a.source, a.templates, a.t0, a.t1, a.self_calibrate, a.rollcall, not a.no_adapt,
                      a.settle, not a.fixed_templates)
    except Fail as e:
        print(f"ERROR: {e}", file=sys.stderr)
        sys.exit(2)
    wall = None
    if a.start_wallclock:
        wall = datetime.datetime.fromisoformat(a.start_wallclock)
        for inc in res["incidents"]:
            inc["wallclock"] = (wall + datetime.timedelta(seconds=inc["start"])).isoformat()
    if a.expect:
        faults = json.load(open(a.expect))
        spk = a.expect_speaker or next(iter(res["speakers"]))
        res["expect"], extra = check_expect(res, faults, spk)
        res["expect_extra"] = extra
    sp = res["speakers"]
    print(f"span {res['span_s'][0]:.1f}-{res['span_s'][1]:.1f} s, clock {res['clock_ppm']:+.1f} ppm, "
          f"source offset {res['source_offset_s']:+.3f} s, runtime {res['runtime_s']} s")
    print("  segments: " + ", ".join(f"{g['from_s']:.1f}-{g['to_s']:.1f} s {g['mode']}" for g in res["segments"])
          + (f"; not checked: {res['not_checked_s']}" if res["not_checked_s"] else ""))
    for name, s in sp.items():
        if not s["found"]:
            print(f"  {name}: NOT FOUND in the recording - UNVERIFIABLE" +
                  (f" ({s['why_unverifiable']})" if s.get("why_unverifiable") else ""))
            continue
        if s.get("why_unverifiable"):
            print(f"  {name}: UNVERIFIABLE - {s['why_unverifiable']} (roll-call fits {s.get('rollcall_fit_db')})")
        lvl = f"{s['level_re_floor_db']:+.1f}" if s["level_re_floor_db"] is not None else "n/a"
        print(f"  {name}: gain {s['gain_db_re_template']:+.1f} dB re roll call, {lvl} dB over residual floor, "
              f"arrival {s['arrival_ms']:+.2f} ms, "
              f"checked {s['checked_full_s']} s full + {s['checked_adaptive_s']} s adaptive, {s['not_checked_s']} s not "
              f"({100 * s['checked_fraction']:.1f} %), an 11.6 ms loss would be caught through "
              f"{100 * s['loss_11ms_caught_fraction']:.1f} % of the run, verifiable {'yes' if s['verifiable'] else 'NO'}, "
              f"incidents {s['incidents']}"
              + (f", clock trims {s['clock_trims']['count']} ({s['clock_trims']['total_ms']:+.2f} ms in all)"
                 if s["clock_trims"]["count"] else ""))
    def describe(inc):
        txt = ""
        for e in inc["events"]:
            if "delta_ms" in e:
                txt += f" jump {e['delta_ms']:+.2f} ms"
            if "depth_db" in e:
                txt += f" depth {e['depth_db']:.1f} dB"
            if "step_db" in e:
                txt += f" step {e['step_db']:+.1f} dB"
        ev = inc.get("evidence")
        if ev:
            txt += (f"\n      evidence: vs the second before, below 150 Hz {ev['below_150Hz_db']:+.1f} dB, in band "
                    f"{ev['in_band_db']:+.1f} dB, above 14.5 kHz {ev['above_14_5kHz_db']:+.1f} dB"
                    + (f"; {ev['fit']}" if ev.get("fit") else "")
                    + " (a knock or room noise shows below 150 Hz, where the source is silent; a sound the speaker "
                      "made fits that speaker's room response)")
        return txt

    if res.get("playback_start_s") is not None:
        st = res["start"]
        print(f"START: playback began at {res['playback_start_s']:.2f} s; first {res['settle_s']:.1f} s described, "
              f"not judged: " + ("nothing notable" if not st else f"{len(st)} event(s)"))
        for inc in st:
            print(f"START:   {inc['start']:.3f} s +{inc['duration_ms']:.0f} ms  {inc['speaker']}  "
                  f"{', '.join(inc['detectors'])}{describe(inc)}")
    for inc in res["incidents"]:
        det = ", ".join(inc["detectors"])
        extra = describe(inc)
        w = f" [{inc['wallclock']}]" if "wallclock" in inc else ""
        att = (f" one of: {', '.join(inc['one_of'])};" if inc.get("one_of") else "") + \
              (f" [{inc['attribution']}]" if inc.get("attribution") else "")
        print(f"  incident {inc['start']:.3f} s{w} +{inc['duration_ms']:.0f} ms  {inc['speaker']} "
              f"(conf {inc['confidence']}){att}  {det}{extra}")
    if "expect" in res:
        for f in res["expect"]:
            print(f"  expected {f['kind']:<11} t={f['t']:6.1f}: {'found' if f['found'] else 'MISSED'}"
                  f"{', attributed' if f['attributed'] else (', NOT attributed' if f['found'] else '')}"
                  f"{' (on: ' + ', '.join(f['found_on']) + ')' if f['found'] else ''}")
        print(f"  incidents matching no expected fault: {len(res['expect_extra'])}")
    out = {k: v for k, v in res.items() if not k.startswith("_")}
    if a.save_map:                       # timing, gains and templates, for inject.py
        import pickle
        with open(a.save_map, "wb") as fh:
            pickle.dump({"map": res["_map"], "rc": res["_rc"], "names": list(res["speakers"])}, fh)
    if a.json:
        with open(a.json, "w") as fh:
            json.dump(out, fh, indent=1, default=lambda o: o.tolist() if hasattr(o, "tolist") else str(o))
    unver = [n for n, s in sp.items() if not s["verifiable"]]
    print(f"total: {len(res['incidents'])} incidents, {len(unver)} unverifiable speakers")
    for pair, p in res.get("timing", {}).get("pairs", {}).items():
        lb = p["longest_beyond_3ms"]
        print(f"TIMING: {pair}: min {p['min_ms']:+.2f} / median {p['median_ms']:+.2f} / max {p['max_ms']:+.2f} ms; "
              + (f"longest stretch beyond 3 ms from the median: {lb['seconds']} s from {lb['from_s']:.0f} s "
                 f"(up to {lb['max_ms_from_median']:.2f} ms)" if lb else "never beyond 3 ms from the median"))
    rcs = res["room_changes_s"]
    print(f"ROOM_CHANGES: {len(rcs)}" + (" at " + ", ".join(f"{t:.1f} s" for t in rcs) if rcs else ""))
    v = verdict(res)
    print(v)
    sys.exit(0 if v == "VERDICT: CLEAN" else 1)


def verdict(res):
    unver = [n for n, s in res["speakers"].items() if not s["verifiable"]]
    if unver:
        return f"VERDICT: UNVERIFIABLE ({', '.join(unver)})"
    n = len(res["incidents"])
    return f"VERDICT: {n} INCIDENTS" if n else "VERDICT: CLEAN"


if __name__ == "__main__":
    main()
