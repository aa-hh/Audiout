#!/usr/bin/env python3
"""soakconf.py: settings and the speakers list for the other scripts (import it), or as a command:
  soakconf.py list           AirPlay speakers the app has seen, from the engine log, with their type
  soakconf.py set ENTRY...   check the entries and write them to $SOAK_CONF
ENTRY = analysis name|name shown in the app's mixer|airplay or bluetooth|distance_m|arrival_ms|level_dbfs|fit_db
(the last four may be empty)."""
import os, re, shlex, subprocess, sys

HERE = os.path.dirname(os.path.abspath(__file__))
VAR = "SOAK_SPEAKERS"
FIELDS = ("name", "app", "kind", "distance_m", "arrival_ms", "level_dbfs", "fit_db")
LOG = os.path.expanduser("~/Library/Logs/Audiout/engine-debug.log")


def get(key):
    """A setting: from the environment when set, else from env.sh (which also reads $SOAK_CONF)."""
    if key in os.environ:
        return os.environ[key]
    r = subprocess.run(["bash", "-c", f'source "$1" && printf %s "${{{key}:-}}"', "soakconf", os.path.join(HERE, "env.sh")],
                       capture_output=True, text=True)
    if r.returncode:
        sys.exit(r.stderr.strip() or f"could not read {key} from env.sh")
    return r.stdout


def parse(text):
    out = []
    for e in text.split(";"):
        if not e.strip():
            continue
        f = e.split("|")
        if len(f) < 3 or len(f) > len(FIELDS):
            raise ValueError(f"entry {e!r} wants {len(FIELDS)} fields separated by |")
        out.append(dict(zip(FIELDS, [x.strip() for x in f] + [""] * (len(FIELDS) - len(f)))))
    return out


def speakers():
    try:
        return parse(get(VAR))
    except ValueError as e:
        sys.exit(f"{VAR} in {get('SOAK_CONF')}: {e}")


def check(sp):
    names = [s["name"] for s in sp]
    for s in sp:
        if not re.fullmatch(r"[a-z0-9]+", s["name"]):
            raise ValueError(f"analysis name {s['name']!r}: lowercase letters and digits only")
        if not s["app"]:
            raise ValueError(f"{s['name']}: the name shown in the app's mixer is empty")
        if s["kind"] not in ("airplay", "bluetooth"):
            raise ValueError(f"{s['name']}: kind must be airplay or bluetooth, got {s['kind']!r}")
        if s["distance_m"]:
            try:
                float(s["distance_m"])
            except ValueError:
                raise ValueError(f"{s['name']}: distance_m must be empty or a number, got {s['distance_m']!r}")
    if sum(s["kind"] == "bluetooth" for s in sp) > 1:
        raise ValueError("at most one bluetooth speaker")
    if len(set(names)) != len(names):
        raise ValueError("an analysis name is used twice")


def write(sp):
    """Rewrite only the speakers assignment in $SOAK_CONF, creating the file when missing."""
    conf = get("SOAK_CONF")
    line = f"{VAR}={shlex.quote(';'.join('|'.join(s[k] for k in FIELDS) for s in sp))}\n"
    lines = open(conf).readlines() if os.path.exists(conf) else []
    hit = [i for i, l in enumerate(lines) if l.startswith(VAR + "=")]
    if hit:
        lines[hit[0]] = line
    else:
        lines.append(line)
    with open(conf, "w") as fh:
        fh.writelines(lines)
    return conf


def by_name():
    return {s["name"]: s for s in speakers()}


def main():
    cmd = sys.argv[1] if len(sys.argv) > 1 else ""
    if cmd == "list":
        if not os.path.exists(LOG):
            print(f"no engine log at {LOG}: build the dev app with AIRPLAYENGINE_LOG_LEVEL=4 "
                  f"AIRPLAYENGINE_LOG_FILE=~/Library/Logs/Audiout/engine-debug.log and open its mixer once")
            return 0
        seen = {}
        for l in open(LOG, errors="replace"):
            m = re.search(r"Adding AirPlay device '(.+)': features.*?type ([^,]+),", l)
            if m:
                seen[m.group(1)] = m.group(2).strip()
        for n, t in seen.items():
            print(f"{n}\t(type {t})")
        return 0
    if cmd == "set":
        try:
            sp = parse(";".join(sys.argv[2:]))
            check(sp)
        except ValueError as e:
            print(f"soakconf set: {e}", file=sys.stderr)
            return 2
        print(f"wrote {len(sp)} speakers to {write(sp)}")
        return 0
    print(__doc__)
    return 0 if cmd in ("-h", "--help") else 2


if __name__ == "__main__":
    sys.exit(main())
