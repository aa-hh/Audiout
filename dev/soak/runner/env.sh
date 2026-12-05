# env.sh: the soak scripts' settings. Sourced, never executed. Set any of them in the environment to override.
SOAK_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
: "${SOAK_DATA:=/Volumes/Space/audiout-soak}"
: "${SOAK_SOURCE:=$SOAK_DATA/sources/soak-3700-seed1.wav}"
: "${SOAK_MULE:=$(git -C "$SOAK_ROOT" config --get audiout.remoteHost 2>/dev/null)}"
: "${SOAK_MULE_DIR:=audiout-soak}"
: "${SOAK_CONF:=$SOAK_ROOT/speakers.conf}"
export SOAK_ROOT SOAK_DATA SOAK_SOURCE SOAK_MULE SOAK_MULE_DIR SOAK_CONF
[ -f "$SOAK_CONF" ] && . "$SOAK_CONF"
[[ "$SOAK_MULE_DIR" =~ ^[A-Za-z0-9._/-]+$ ]] || { echo "SOAK_MULE_DIR=$SOAK_MULE_DIR: use only letters, digits and . _ / -" >&2; exit 3; }
[ -d "$(dirname "$SOAK_DATA")" ] || { echo "SOAK_DATA=$SOAK_DATA: the folder that should contain it does not exist (drive not mounted?)" >&2; exit 3; }
need_mule() { [ -n "$SOAK_MULE" ] || { echo "no second Mac set: set SOAK_MULE or git config audiout.remoteHost" >&2; exit 3; }; }
