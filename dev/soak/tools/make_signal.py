# /// script
# requires-python = ">=3.10"
# dependencies = ["numpy", "scipy"]
# ///
"""Write the soak-test source: seeded, non-repeating pink noise.

    make_signal.py --duration SECONDS --seed N --out PATH [--faults]

48 kHz, 16-bit stereo WAV, L == R. Gaussian noise from the seed, tilted
-3 dB/octave, band-limited 150 Hz - 14 kHz, RMS -20 dBFS, peaks soft-limited
to -3 dBFS, 50 ms fades. Written block by block, so 2 hours needs little
memory. The same seed and duration always give the same file.

--faults: 120 s file with the faults in FAULTS cut in, listed in
<out>.faults.json (times are file times). apply_faults() is importable so a
test can damage one simulated speaker's copy only.
"""
import argparse
import json
import sys
import wave

import numpy as np
from scipy import signal

FS = 48000
RMS = 10 ** (-20 / 20)
LIMIT = 10 ** (-3 / 20)
KNEE = 0.5
FADE_S = 0.050
BLOCK = 10 * FS                       # fixed, so the random stream is reproducible
PINK_B = [0.049922035, -0.095993537, 0.050612699, -0.004408786]   # -3 dB/octave
PINK_A = [1, -2.494956002, 2.017265875, -0.522189400]
BAND_SOS = signal.butter(4, [150, 14000], btype="bandpass", fs=FS, output="sos")
FAULT_DURATION = 120.0
FAULTS = [
    {"t": 10.3, "kind": "silence", "dur_ms": 10},
    {"t": 20.3, "kind": "silence", "dur_ms": 30},
    {"t": 30.3, "kind": "silence", "dur_ms": 100},
    {"t": 40.3, "kind": "click", "dur_ms": 0},
    {"t": 50.3, "kind": "stutter", "dur_ms": 20},
    {"t": 60.3, "kind": "skip", "dur_ms": 20},
    {"t": 70.3, "kind": "silence", "dur_ms": 300},
    {"t": 80.3, "kind": "level_drop", "dur_ms": 500},
    {"t": 90.3, "kind": "silence", "dur_ms": 5},
    {"t": 100.3, "kind": "noise_burst", "dur_ms": 2},
]


def _gain():
    imp = np.zeros(1 << 18)
    imp[0] = 1.0
    h = signal.sosfilt(BAND_SOS, signal.lfilter(PINK_B, PINK_A, imp))
    return RMS / np.sqrt(np.sum(h ** 2))


def _limit(x):
    a = np.abs(x)
    over = a > KNEE
    a[over] = KNEE + (LIMIT - KNEE) * np.tanh((a[over] - KNEE) / (LIMIT - KNEE))
    return np.sign(x) * a


def blocks(duration, seed):
    """Yield the signal in blocks of float64 samples."""
    total = int(round(duration * FS))
    rng = np.random.default_rng(seed)
    zp = signal.lfilter_zi(PINK_B, PINK_A) * 0
    zb = np.zeros((BAND_SOS.shape[0], 2))
    g = _gain()
    fade = int(round(FADE_S * FS))
    # run the filters 1 s before the file starts so the start is not a filter transient
    _, zp = signal.lfilter(PINK_B, PINK_A, rng.standard_normal(FS), zi=zp)
    for n0 in range(0, total, BLOCK):
        w = rng.standard_normal(BLOCK)[: min(BLOCK, total - n0)]
        p, zp = signal.lfilter(PINK_B, PINK_A, w, zi=zp)
        x, zb = signal.sosfilt(BAND_SOS, p, zi=zb)
        x = _limit(x * g)
        n = np.arange(n0, n0 + len(x))
        ramp = lambda m: 0.5 - 0.5 * np.cos(np.pi * np.clip(m, 0, fade) / fade)
        yield x * ramp(n) * ramp(total - 1 - n)


def generate(duration, seed):
    return np.concatenate(list(blocks(duration, seed)))


def apply_faults(x, rng=None, faults=FAULTS, fs=FS):
    """Return a copy of x with each fault cut in at its file time, in list order."""
    rng = rng or np.random.default_rng(1)
    x = np.array(x, dtype=np.float64)
    for f in faults:
        i0 = int(round(f["t"] * fs))
        n = int(round(f["dur_ms"] * fs / 1000))
        kind = f["kind"]
        if kind == "silence":
            x[i0:i0 + n] = 0.0
        elif kind == "click":
            x[i0] = 0.9
        elif kind == "stutter":                       # previous n samples played again
            x = np.concatenate([x[:i0], x[i0 - n:i0], x[i0:]])
        elif kind == "skip":                          # n samples never played
            x = np.concatenate([x[:i0], x[i0 + n:]])
        elif kind == "level_drop":
            x[i0:i0 + n] *= 10 ** (-6 / 20)
        elif kind == "noise_burst":                   # uniform noise, RMS -6 dBFS
            x[i0:i0 + n] = rng.uniform(-1, 1, n) * 0.5 * np.sqrt(3)
        else:
            raise ValueError(kind)
    return x


def write_wav(path, chunks):
    with wave.open(path, "wb") as w:
        w.setnchannels(2)
        w.setsampwidth(2)
        w.setframerate(FS)
        for x in chunks:
            pcm = np.clip(np.round(x * 32767), -32768, 32767).astype("<i2")
            w.writeframes(np.repeat(pcm, 2).tobytes())


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--duration", type=float, help="seconds (--faults always makes 120 s)")
    ap.add_argument("--seed", type=int, default=1)
    ap.add_argument("--out", required=True)
    ap.add_argument("--faults", action="store_true")
    a = ap.parse_args()
    if not a.faults and not a.duration:
        ap.error("--duration is required without --faults")
    if a.faults:
        write_wav(a.out, [apply_faults(generate(FAULT_DURATION, a.seed))])
        with open(a.out + ".faults.json", "w") as fh:
            json.dump(FAULTS, fh, indent=1)
    else:
        write_wav(a.out, blocks(a.duration, a.seed))
    print(f"wrote {a.out}", file=sys.stderr)


if __name__ == "__main__":
    main()
