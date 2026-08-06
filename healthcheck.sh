#!/usr/bin/env bash
#
# healthcheck.sh — container-level health probe (docker HEALTHCHECK).
#
# In daemon mode it verifies, in this order:
#   1. the Bridge process exists
#   2. both socat proxy processes exist
#   3. Bridge's loopback IMAP listener answers with an IMAP greeting
#   4. Bridge's loopback SMTP listener answers with an SMTP greeting
#   5. the IMAP proxy answers on the docker-network address
#   6. the SMTP proxy answers on the docker-network address
#
# Steps 3-6 read the actual protocol greeting, so a socket that accepts
# connections but no longer serves anything is reported unhealthy.
#
# This probe performs no authentication and touches no mailbox. Use
# `check-mail-login` for an end-to-end login test.
set -Eeuo pipefail

# shellcheck source=bin/common.sh
. /usr/local/lib/proton-bridge/common.sh

# The healthcheck must stay quick and must never write to the volume.
BRIDGE_PROBE_TIMEOUT="${BRIDGE_PROBE_TIMEOUT:-5}"

fail() {
    printf 'UNHEALTHY: %s\n' "$*" >&2
    exit 1
}

if [ -e "${BRIDGE_HOME}/.init-mode" ] || [ "${BRIDGE_MODE,,}" = "init" ]; then
    printf 'OK: initialisation mode — Bridge is intentionally not running\n'
    exit 0
fi

# The extracted Proton binary is literally called "bridge", so matching the
# process name exactly is both precise and cheap.
uid="$(id -u)"
pgrep -u "${uid}" -x "$(basename "${BRIDGE_BIN}")" >/dev/null 2>&1 \
    || fail "Bridge process is not running"

proxy_count="$(pgrep -u "${uid}" -c -x socat 2>/dev/null || true)"
[ -n "${proxy_count}" ] || proxy_count=0
# socat forks one child per accepted connection, so >= 2 listeners is the floor.
if ((proxy_count < 2)); then
    fail "expected 2 socat proxy listeners, found ${proxy_count}"
fi

probe_imap "${BRIDGE_LOOPBACK_HOST}" "${BRIDGE_IMAP_PORT}" \
    || fail "Bridge IMAP on ${BRIDGE_LOOPBACK_HOST}:${BRIDGE_IMAP_PORT} did not return an IMAP greeting"

probe_smtp "${BRIDGE_LOOPBACK_HOST}" "${BRIDGE_SMTP_PORT}" \
    || fail "Bridge SMTP on ${BRIDGE_LOOPBACK_HOST}:${BRIDGE_SMTP_PORT} did not return an SMTP greeting"

ip="$(container_ip)"

probe_imap "${ip}" "${PROXY_IMAP_PORT}" \
    || fail "IMAP proxy on ${ip}:${PROXY_IMAP_PORT} did not return an IMAP greeting"

probe_smtp "${ip}" "${PROXY_SMTP_PORT}" \
    || fail "SMTP proxy on ${ip}:${PROXY_SMTP_PORT} did not return an SMTP greeting"

printf 'OK: bridge %s:%s/%s, proxies %s:%s/%s\n' \
    "${BRIDGE_LOOPBACK_HOST}" "${BRIDGE_IMAP_PORT}" "${BRIDGE_SMTP_PORT}" \
    "${ip}" "${PROXY_IMAP_PORT}" "${PROXY_SMTP_PORT}"
