#!/usr/bin/env bash
#
# bridge-logs — show Proton Bridge's own log file.
#
# Bridge writes its full log to a rotating file under
#   ~/.local/share/protonmail/bridge-v3/logs/
# and mirrors only warn/error/fatal/panic to stdout (internal/logging). So
# `docker logs` shows this container's own lifecycle messages plus Bridge's
# warnings and errors, while the detailed Bridge log lives here.
#
# The log contains mailbox metadata (folder names, message counts, user IDs).
# It does not contain passwords, tokens or message bodies at the default level.
# Do not paste it into public issue trackers without reviewing it.
set -Eeuo pipefail

# shellcheck source=bin/common.sh
. /usr/local/lib/proton-bridge/common.sh

FOLLOW=0
LINES=200
LIST=0

usage() {
    cat <<EOF
Usage: bridge-logs [-f] [-n LINES] [--list]

  -f, --follow   follow the newest log file
  -n LINES       number of trailing lines (default: ${LINES})
  --list         list available log files and exit
EOF
}

while [ $# -gt 0 ]; do
    case "$1" in
    -f | --follow) FOLLOW=1 ;;
    -n)
        shift
        [ $# -gt 0 ] || die "-n needs a value"
        LINES="$1"
        ;;
    --list) LIST=1 ;;
    -h | --help)
        usage
        exit 0
        ;;
    *)
        usage >&2
        die "unknown argument: $1"
        ;;
    esac
    shift
done

[ -d "${BRIDGE_LOG_DIR}" ] || die "no log directory at ${BRIDGE_LOG_DIR} — Bridge has never started in this volume"

if ((LIST == 1)); then
    ls -lh --time-style=long-iso "${BRIDGE_LOG_DIR}"
    exit 0
fi

# The pipeline may exit non-zero under pipefail (SIGPIPE from `head`); the
# emptiness check below is the real gate.
newest=''
newest="$(find "${BRIDGE_LOG_DIR}" -maxdepth 1 -type f -name '*.log' -printf '%T@ %p\n' 2>/dev/null \
    | sort -rn | head -n 1 | cut -d' ' -f2-)" || newest=''

[ -n "${newest}" ] || die "no *.log file found in ${BRIDGE_LOG_DIR}"

printf '# %s\n' "${newest}" >&2

if ((FOLLOW == 1)); then
    exec tail -n "${LINES}" -F "${newest}"
fi
exec tail -n "${LINES}" "${newest}"
