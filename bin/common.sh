#!/usr/bin/env bash
#
# common.sh — shared helpers for every script in this image.
# Requires bash 5.x (Debian trixie ships 5.2). Not POSIX sh: we rely on
# /dev/tcp, `wait -n -p`, and named file descriptors.
#
# This file is sourced, never executed. It deliberately defines no secrets and
# prints no credential values.

# shellcheck shell=bash

# ---------------------------------------------------------------------------
# Configuration (single source of truth; every default is documented in
# .env.example and README.md).
# ---------------------------------------------------------------------------

: "${BRIDGE_HOME:=/home/bridge}"
: "${BRIDGE_BIN:=/opt/proton-bridge/bridge}"

# Where Proton Bridge itself listens. Bridge binds only 127.0.0.1
# (internal/constants: Host = "127.0.0.1") and stores the chosen ports in its
# encrypted vault, so these values must match what Bridge actually uses.
: "${BRIDGE_LOOPBACK_HOST:=127.0.0.1}"
: "${BRIDGE_IMAP_PORT:=1143}"
: "${BRIDGE_SMTP_PORT:=1025}"

# Where the proxies listen for other containers on the docker network.
# Deliberately different from the loopback ports so the two layers can never be
# confused in logs, firewall rules or client configuration.
: "${PROXY_BIND:=0.0.0.0}"
: "${PROXY_IMAP_PORT:=2143}"
: "${PROXY_SMTP_PORT:=2025}"
: "${PROXY_MAX_CHILDREN:=64}"
# Number of -d flags handed to socat. 2 = "notice", which logs listener start
# and each accepted connection (peer IP and port only, never payload).
: "${PROXY_LOG_LEVEL:=2}"

: "${BRIDGE_MODE:=daemon}"
: "${BRIDGE_LOG_LEVEL:=info}"
: "${BRIDGE_STARTUP_TIMEOUT:=300}"
: "${BRIDGE_SHUTDOWN_TIMEOUT:=45}"
: "${BRIDGE_PROBE_TIMEOUT:=5}"
# Streaming Bridge's own rotating log file to stdout is opt-in: at info level it
# contains mailbox metadata (folder names, message counts, user IDs).
: "${BRIDGE_STREAM_LOGS:=false}"

# Hostname other containers use. Also the primary SAN of the generated
# certificate, because Bridge's built-in certificate carries no DNS SAN at all.
: "${BRIDGE_SERVICE_HOSTNAME:=proton-bridge}"
: "${BRIDGE_TLS_EXTRA_HOSTNAMES:=}"
: "${BRIDGE_TLS_DIR:=${BRIDGE_HOME}/tls}"
: "${BRIDGE_TLS_DAYS:=3650}"

export HOME="${BRIDGE_HOME}"
export XDG_CONFIG_HOME="${XDG_CONFIG_HOME:-${BRIDGE_HOME}/.config}"
export XDG_DATA_HOME="${XDG_DATA_HOME:-${BRIDGE_HOME}/.local/share}"
export XDG_CACHE_HOME="${XDG_CACHE_HOME:-${BRIDGE_HOME}/.cache}"
export GNUPGHOME="${GNUPGHOME:-${BRIDGE_HOME}/.gnupg}"
export PASSWORD_STORE_DIR="${PASSWORD_STORE_DIR:-${BRIDGE_HOME}/.password-store}"

# Paths Bridge v3 actually uses (internal/locations, constants ConfigName
# "bridge-v3", VendorName "protonmail").
BRIDGE_CONFIG_DIR="${XDG_CONFIG_HOME}/protonmail/bridge-v3"
BRIDGE_DATA_DIR="${XDG_DATA_HOME}/protonmail/bridge-v3"
BRIDGE_CACHE_DIR="${XDG_CACHE_HOME}/protonmail/bridge-v3"
BRIDGE_LOG_DIR="${BRIDGE_DATA_DIR}/logs"
TLS_CERT_FILE="${BRIDGE_TLS_DIR}/cert.pem"
TLS_KEY_FILE="${BRIDGE_TLS_DIR}/key.pem"
TLS_FINGERPRINT_FILE="${BRIDGE_TLS_DIR}/cert.sha256"

# These are consumed by the scripts that source this file, not by this file.
# shellcheck disable=SC2034
readonly BRIDGE_CONFIG_DIR BRIDGE_DATA_DIR BRIDGE_CACHE_DIR BRIDGE_LOG_DIR \
    TLS_CERT_FILE TLS_KEY_FILE TLS_FINGERPRINT_FILE

# ---------------------------------------------------------------------------
# Logging. Everything goes to stdout except warnings and errors, which go to
# stderr so `docker logs` and Coolify can colour them. No secret is ever passed
# to these functions.
# ---------------------------------------------------------------------------

# Temporary files created by helpers in this library. Every script that sources
# common.sh installs common_cleanup_tmpfiles as part of its EXIT trap.
_COMMON_TMPFILES=()

common_cleanup_tmpfiles() {
    local f
    for f in "${_COMMON_TMPFILES[@]-}"; do
        [ -n "${f}" ] || continue
        rm -f -- "${f}"
    done
    _COMMON_TMPFILES=()
}

_log() {
    local level="$1"
    shift
    printf '%s [%-5s] %s\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" "${level}" "$*"
}

log_info() { _log INFO "$@"; }
log_warn() { _log WARN "$@" >&2; }
log_error() { _log ERROR "$@" >&2; }

die() {
    log_error "$@"
    exit 1
}

# ---------------------------------------------------------------------------
# TCP probing. Uses bash's /dev/tcp so the healthcheck needs no extra binary,
# and reads the protocol greeting so a hung-but-listening socket is detected.
# ---------------------------------------------------------------------------

# tcp_greeting <host> <port> <expected-prefix> <farewell-line>
# Returns 0 on a matching greeting, non-zero otherwise. Never prints payload.
tcp_greeting() {
    local host="$1" port="$2" want="$3" bye="$4"
    local line='' fd=''

    # The braces matter: `exec redir` without a command applies the redirection
    # to the *current shell permanently*, so a bare `2>/dev/null` here would
    # silence this script's stderr for good. Grouping keeps it scoped to the
    # connect attempt while still opening the fd in this shell.
    if ! { exec {fd}<>"/dev/tcp/${host}/${port}"; } 2>/dev/null; then
        return 1
    fi

    if ! IFS= read -r -t "${BRIDGE_PROBE_TIMEOUT}" -u "${fd}" line; then
        exec {fd}>&-
        return 2
    fi

    # Be polite: a clean logout/quit keeps Bridge's own log free of
    # "unexpected EOF" noise on every healthcheck. The peer may already have
    # gone away, and that is not a health signal — the greeting above was.
    if ! { printf '%s\r\n' "${bye}" >&"${fd}"; } 2>/dev/null; then
        : # ignored on purpose, see above
    fi
    exec {fd}>&-

    case "${line}" in
    "${want}"*) return 0 ;;
    *) return 3 ;;
    esac
}

probe_imap() { tcp_greeting "$1" "$2" '* OK' 'a LOGOUT'; }
probe_smtp() { tcp_greeting "$1" "$2" '220' 'QUIT'; }

# wait_for_listener <kind:imap|smtp> <host> <port> <timeout-seconds> <label>
wait_for_listener() {
    local kind="$1" host="$2" port="$3" timeout="$4" label="$5"
    local deadline=$((SECONDS + timeout)) rc=0

    log_info "waiting for ${label} on ${host}:${port} (timeout ${timeout}s)"
    while ((SECONDS < deadline)); do
        rc=0
        case "${kind}" in
        imap) probe_imap "${host}" "${port}" || rc=$? ;;
        smtp) probe_smtp "${host}" "${port}" || rc=$? ;;
        *) die "wait_for_listener: unknown kind '${kind}'" ;;
        esac
        if ((rc == 0)); then
            log_info "${label} is accepting connections on ${host}:${port}"
            return 0
        fi
        sleep 1
    done

    log_error "${label} did not become ready on ${host}:${port} within ${timeout}s (last probe rc=${rc})"
    return 1
}

# Reports which loopback TCP ports are actually bound, straight from
# /proc/net/tcp. Used to produce an actionable error when Bridge picked
# different ports than configured.
report_loopback_listeners() {
    local line state local_addr hex_ip hex_port port
    log_error "loopback TCP listeners currently present in this container:"
    while read -r line; do
        # shellcheck disable=SC2086 # deliberate word splitting of the proc line
        set -- ${line}
        local_addr="${2:-}"
        state="${4:-}"
        [ "${state}" = "0A" ] || continue # 0A = TCP_LISTEN
        hex_ip="${local_addr%%:*}"
        hex_port="${local_addr##*:}"
        [ "${hex_ip}" = "0100007F" ] || [ "${hex_ip}" = "00000000" ] || continue
        port=$((16#${hex_port}))
        log_error "  - port ${port}"
    done < <(tail -n +2 /proc/net/tcp 2>/dev/null || true)
}

# ---------------------------------------------------------------------------
# Environment preparation
# ---------------------------------------------------------------------------

assert_home_writable() {
    if [ ! -d "${BRIDGE_HOME}" ]; then
        die "${BRIDGE_HOME} does not exist. Mount the persistent volume there."
    fi
    if [ ! -w "${BRIDGE_HOME}" ]; then
        die "${BRIDGE_HOME} is not writable by uid $(id -u):$(id -g). If you use a bind mount instead of a named volume, run: chown -R $(id -u):$(id -g) <host-path>"
    fi
}

prepare_directories() {
    umask 0077
    mkdir -p \
        "${BRIDGE_CONFIG_DIR}" \
        "${BRIDGE_DATA_DIR}" \
        "${BRIDGE_CACHE_DIR}" \
        "${GNUPGHOME}" \
        "${PASSWORD_STORE_DIR}" \
        "${BRIDGE_TLS_DIR}"
    chmod 0700 \
        "${BRIDGE_HOME}" \
        "${BRIDGE_CONFIG_DIR}" \
        "${BRIDGE_DATA_DIR}" \
        "${BRIDGE_CACHE_DIR}" \
        "${GNUPGHOME}" \
        "${PASSWORD_STORE_DIR}" \
        "${BRIDGE_TLS_DIR}"
}

# ---------------------------------------------------------------------------
# Keyring bootstrap
#
# Bridge on Linux accepts three keychain backends (pkg/keychain/helper_linux.go):
#   secret-service-dbus, secret-service (gnome-keyring), pass-app (pass).
# Only "pass" works without a desktop session bus, and Bridge prefers it when
# available. Bridge probes the backend by writing, reading and deleting a test
# credential, so the GPG key backing the pass store must be usable with no
# interaction at all -> it is created without a passphrase.
#
# RISK, stated plainly: the key that decrypts the Bridge vault key lives
# unprotected inside the persistent volume. Anyone who can read the volume (root
# on the host, a volume backup, a stolen disk image) can decrypt the vault and
# therefore obtain the Proton session. Mitigations available to us: no root at
# runtime, 0600/0700 permissions, no docker socket, no host network, and
# mandatory encryption of every backup. There is no unattended alternative:
# any passphrase would have to be supplied on every container start.
# ---------------------------------------------------------------------------

ensure_keyring() {
    local keyid=''

    cat >"${GNUPGHOME}/gpg-agent.conf" <<'EOF'
# Container keyring: no passphrase exists, so no pinentry is ever invoked.
default-cache-ttl 34560000
max-cache-ttl 34560000
allow-loopback-pinentry
EOF
    chmod 0600 "${GNUPGHOME}/gpg-agent.conf"

    if [ -s "${PASSWORD_STORE_DIR}/.gpg-id" ]; then
        keyid="$(head -n 1 "${PASSWORD_STORE_DIR}/.gpg-id")"
        if gpg --batch --quiet --list-secret-keys "${keyid}" >/dev/null 2>&1; then
            log_info "keyring ready: pass store initialised for GPG key ${keyid:(-16)}"
            return 0
        fi
        die "pass store references GPG key ${keyid:(-16)} but the secret key is missing from ${GNUPGHOME}. The persistent volume is inconsistent — restore it from backup instead of re-initialising, otherwise the Bridge vault becomes unreadable."
    fi

    if [ -n "$(find "${PASSWORD_STORE_DIR}" -name '*.gpg' -print -quit 2>/dev/null)" ]; then
        die "${PASSWORD_STORE_DIR} contains entries but no .gpg-id. Refusing to re-initialise a partially restored store."
    fi

    log_info "no keyring found — generating a passphrase-less GPG key (first start only)"

    local params rc=0
    params="$(mktemp "${TMPDIR:-/tmp}/bridge-gpg-params.XXXXXXXX")"
    _COMMON_TMPFILES+=("${params}")

    cat >"${params}" <<'EOF'
%no-protection
Key-Type: RSA
Key-Length: 4096
Key-Usage: sign
Subkey-Type: RSA
Subkey-Length: 4096
Subkey-Usage: encrypt
Name-Real: Proton Bridge Container Keyring
Name-Email: bridge@proton-bridge.internal
Expire-Date: 0
%commit
EOF

    gpg --batch --quiet --gen-key "${params}" || rc=$?
    common_cleanup_tmpfiles
    ((rc == 0)) || die "GPG key generation failed (exit ${rc})"

    keyid="$(gpg --batch --with-colons --list-secret-keys 'bridge@proton-bridge.internal' \
        | awk -F: '/^fpr:/ { print $10; exit }')"
    [ -n "${keyid}" ] || die "could not determine the fingerprint of the generated GPG key"

    pass init "${keyid}" >/dev/null \
        || die "pass init failed for key ${keyid:(-16)}"

    log_info "keyring created: pass store initialised for GPG key ${keyid:(-16)}"
    log_warn "the GPG key protecting the Bridge vault has NO passphrase — treat ${BRIDGE_HOME} and every backup of it as highly sensitive"
}

verify_keyring_usable() {
    local probe="proton-bridge-coolify/selftest"
    if ! printf 'selftest\n' | pass insert -f -m "${probe}" >/dev/null 2>&1; then
        die "pass store is not writable — Bridge would fall back to an UNENCRYPTED vault"
    fi
    if ! pass show "${probe}" >/dev/null 2>&1; then
        pass rm -f "${probe}" >/dev/null 2>&1 || true
        die "pass store cannot be decrypted — Bridge would fall back to an UNENCRYPTED vault"
    fi
    pass rm -f "${probe}" >/dev/null 2>&1 \
        || log_warn "could not remove the keyring self-test entry ${probe}"
    log_info "keyring self-test passed (write, read, delete)"
}

# ---------------------------------------------------------------------------
# Misc
# ---------------------------------------------------------------------------

bridge_version() {
    "${BRIDGE_BIN}" --version 2>/dev/null | head -n 1
}

# Best-effort IPv4 address of this container on the docker network. Used to
# verify that the proxies really are reachable from outside loopback.
container_ip() {
    local ip
    ip="$(getent ahostsv4 "$(hostname)" 2>/dev/null | awk '/STREAM/ { print $1; exit }')"
    if [ -z "${ip}" ] || [ "${ip}" = "127.0.0.1" ]; then
        printf '%s\n' "127.0.0.1"
    else
        printf '%s\n' "${ip}"
    fi
}

require_bash5() {
    if ((BASH_VERSINFO[0] < 5)); then
        die "bash >= 5 required (found ${BASH_VERSION})"
    fi
}
