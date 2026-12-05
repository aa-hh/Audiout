#!/usr/bin/env python3
"""pcap_rtp.py PCAP T0 T1 DST_IP [DST_IP ...] : RTP audio packets sent to each speaker between two epoch times.
Per speaker and destination port: packet count, sequence-number gaps or repeats, largest send gap, and any
send gap over 30 ms with its time. Classic pcap, Ethernet."""
import sys, struct, socket, collections
path, t0, t1 = sys.argv[1], float(sys.argv[2]), float(sys.argv[3]); want = set(sys.argv[4:])
f = open(path, "rb"); gh = f.read(24); magic = struct.unpack("<I", gh[:4])[0]
nano = magic == 0xa1b23c4d; streams = collections.defaultdict(list)
while True:
    ph = f.read(16)
    if len(ph) < 16: break
    ts, tsf, incl, orig = struct.unpack("<IIII", ph); t = ts + tsf / (1e9 if nano else 1e6)
    if t > t1 + 1: break
    data = f.read(incl)
    if t < t0 or len(data) < 54: continue
    if data[12:14] != b"\x08\x00" or data[23] != 17: continue
    ihl = (data[14] & 15) * 4; dst = socket.inet_ntoa(data[30:34])
    if dst not in want: continue
    u = 14 + ihl; sport, dport, ulen = struct.unpack(">HHH", data[u:u+6]); p = data[u+8:]
    if len(p) < 12 or p[0] & 0xC0 != 0x80: continue
    pt = p[1] & 0x7F; seq = struct.unpack(">H", p[2:4])[0]; rts = struct.unpack(">I", p[4:8])[0]
    streams[(dst, dport, pt)].append((t, seq, rts, len(p)))
for (dst, dport, pt), v in sorted(streams.items()):
    if len(v) < 50: continue
    gaps = []; seqbad = []; mx = 0
    for (ta, sa, ra, la), (tb, sb, rb, lb) in zip(v, v[1:]):
        d = tb - ta; mx = max(mx, d)
        if d > 0.030: gaps.append((round(tb - t0, 3), round(d * 1000, 1)))
        if (sb - sa) & 0xFFFF != 1: seqbad.append((round(tb - t0, 3), sa, sb))
    sizes = collections.Counter(l for *_, l in v).most_common(3)
    print(f"{dst}:{dport} pt={pt} packets={len(v)} rate={len(v)/(v[-1][0]-v[0][0]):.1f}/s maxSendGap={mx*1000:.1f} ms seqBreaks={len(seqbad)} sizes={sizes}")
    if gaps: print("   send gaps > 30 ms (t rel, ms):", gaps[:12])
    if seqbad: print("   sequence breaks (t rel, prev, next):", seqbad[:12])
