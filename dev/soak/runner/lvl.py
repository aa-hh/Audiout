# /// script
# dependencies = ["numpy","soundfile","scipy"]
# ///
"""lvl.py REC T0 T1 [STEP_MS] : band-limited (300-8000 Hz) RMS in dBFS per step between T0 and T1 (recording seconds)."""
import sys, numpy as np, soundfile as sf
from scipy import signal
rec, t0, t1 = sys.argv[1], float(sys.argv[2]), float(sys.argv[3]); step = float(sys.argv[4]) if len(sys.argv) > 4 else 10
info = sf.info(rec); fs = info.samplerate
x, _ = sf.read(rec, start=int((t0 - 0.5) * fs), stop=int((t1 + 0.5) * fs), dtype="float32")
sos = signal.butter(4, [300, 8000], btype="band", fs=fs, output="sos"); y = signal.sosfiltfilt(sos, x)[int(0.5 * fs):-int(0.5 * fs)]
n = int(fs * step / 1000); k = len(y) // n; r = 10 * np.log10((y[:k * n].reshape(k, n) ** 2).mean(1) + 1e-14)
med = np.median(r); print(f"{rec} {t0}-{t1}s step {step} ms: median {med:.1f} dBFS, min {r.min():.1f}, max {r.max():.1f}")
line = "".join("#" if v > med + 6 else ("." if v > med - 6 else ("o" if v > med - 12 else "_")) for v in r)
for i in range(0, len(line), 100): print(f"{t0 + i * step / 1000:9.3f} {line[i:i + 100]}")
