#!/usr/bin/env bash
#
# entrypoint.sh — PID-1 payload for the Proton Mail Bridge container.
# tini is the actual PID 1 (see Dockerfile ENTRYPOINT) and forwards signals to
# this script's process group.
#
# Two modes, selected by BRIDGE_MODE:
#
#   init    Prepares the persistent volume (directories, keyring, TLS material)
#           and then idles. Bridge itself is NOT started, because Bridge takes a
#           single-instance lock and the interactive CLI has to own it. The
#           operator opens a terminal and runs `bridge-cli` to log in.
#           This mode never reads Proton credentials from the environment.
#
#   daemon  Starts Bridge headless, waits for its loopback IMAP and SMTP
#           listeners, starts the socat proxies, then supervises all three.
#           If any of them exits, the container exits non-zero.
#
# Requires bash 5.
set -Eeuo pipefail

# shellcheck source=bin/common.sh
. /usr/local/lib/proton-bridge/common.sh

require_bash5

BRIDGE_PID=0
IMAP_PROXY_PID=0
SMTP_PROXY_PID=0
LOGTAIL_PID=0
SHUTTING_DOWN=0

# ---------------------------------------------------------------------------
# Child process handling
# ---------------------------------------------------------------------------

child_label() {
    case "$1" in
    "${BRIDGE_PID}") printf 'proton-bridge' ;;
    "${IMAP_PROXY_PID}") printf 'imap-proxy' ;;
    "${SMTP_PROXY_PID}") printf 'smtp-proxy' ;;
    "${LOGTAIL_PID}") printf 'log-tail' ;;
    *) printf 'pid-%s' "$1" ;;
    esac
}

# Required children: their death is a container failure.
required_pids() {
    local p
    for p in "${BRIDGE_PID}" "${IMAP_PROXY_PID}" "${SMTP_PROXY_PID}"; do
        ((p > 0)) && printf '%s\n' "${p}"
    done
    return 0
}

all_pids() {
    local p
    for p in "${BRIDGE_PID}" "${IMAP_PROXY_PID}" "${SMTP_PROXY_PID}" "${LOGTAIL_PID}"; do
        ((p > 0)) && printf '%s\n' "${p}"
    done
    return 0
}

stop_children() {
    local pid deadline alive

    while read -r pid; do
        if kill -0 "${pid}" 2>/dev/null; then
            log_info "sending SIGTERM to $(child_label "${pid}") (pid ${pid})"
            kill -TERM "${pid}" 2>/dev/null || true
        fi
    done < <(all_pids)

    deadline=$((SECONDS + BRIDGE_SHUTDOWN_TIMEOUT))
    while ((SECONDS < deadline)); do
        alive=0
        while read -r pid; do
            kill -0 "${pid}" 2>/dev/null && alive=1
        done < <(all_pids)
        ((alive == 0)) && return 0
        sleep 1
    done

    while read -r pid; do
        if kill -0 "${pid}" 2>/dev/null; then
            log_warn "$(child_label "${pid}") (pid ${pid}) did not stop within ${BRIDGE_SHUTDOWN_TIMEOUT}s — sending SIGKILL"
            kill -KILL "${pid}" 2>/dev/null || true
        fi
    done < <(all_pids)
    return 0
}

on_signal() {
    local sig="$1"
    if ((SHUTTING_DOWN == 1)); then
        return 0
    fi
    SHUTTING_DOWN=1
    log_info "received SIG${sig} — shutting down"
    stop_children
}

on_exit() {
    common_cleanup_tmpfiles
}

trap 'on_signal TERM' TERM
trap 'on_signal INT' INT
trap on_exit EXIT

# ---------------------------------------------------------------------------
# Startup steps shared by both modes
# ---------------------------------------------------------------------------

banner() {
    log_info "proton-bridge-coolify starting"
    log_info "  mode          : ${BRIDGE_MODE}"
    log_info "  user          : uid=$(id -u) gid=$(id -g)"
    log_info "  bridge binary : ${BRIDGE_BIN}"
    log_info "  bridge version: $(bridge_version || echo 'unknown')"
    log_info "  home volume   : ${BRIDGE_HOME}"
    if [ -r /opt/proton-bridge/PROVENANCE.txt ]; then
        while IFS= read -r line; do
            log_info "  provenance    : ${line}"
        done <"/opt/proton-bridge/PROVENANCE.txt"
    fi
}

common_setup() {
    assert_home_writable
    prepare_directories
    ensure_keyring
    verify_keyring_usable
}

# Bridge writes its full log to a rotating file and mirrors only
# warn/error/fatal/panic to stdout. Streaming the file is opt-in because at info
# level it contains mailbox metadata.
start_log_tail() {
    case "${BRIDGE_STREAM_LOGS,,}" in
    1 | true | yes | on) ;;
    *) return 0 ;;
    esac

    log_warn "BRIDGE_STREAM_LOGS is enabled — Bridge's own log (mailbox metadata, no message bodies, no passwords) will be mirrored to stdout"
    (
        # Follow whatever session log file appears; -F survives rotation.
        # The pipeline is allowed to fail (directory not created yet, or SIGPIPE
        # from `head` under pipefail) — that just means "wait and look again".
        while :; do
            newest=''
            newest="$(find "${BRIDGE_LOG_DIR}" -maxdepth 1 -type f -name '*.log' -printf '%T@ %p\n' 2>/dev/null \
                | sort -rn | head -n 1 | cut -d' ' -f2-)" || newest=''
            if [ -n "${newest}" ]; then
                exec tail -n 0 -F "${newest}"
            fi
            sleep 5
        done
    ) &
    LOGTAIL_PID=$!
    log_info "log tail started (pid ${LOGTAIL_PID})"
}

# ---------------------------------------------------------------------------
# init mode
# ---------------------------------------------------------------------------

run_init() {
    : >"${BRIDGE_HOME}/.init-mode"

    log_info "===================================================================="
    log_info "INITIALISATION MODE — Bridge is intentionally NOT running."
    log_info ""
    log_info "Open a terminal in this container (Coolify: Terminal, or"
    log_info "  docker exec -it <container> bash) and run:"
    log_info ""
    log_info "    bridge-cli"
    log_info ""
    log_info "Then, inside the Bridge CLI:"
    log_info "    login                        # Proton address, password, 2FA"
    log_info "    updates autoupdates disable  # updates happen via image rebuild"
    log_info "    cert import                  # ${TLS_CERT_FILE}"
    log_info "                                 # ${TLS_KEY_FILE}"
    log_info "    info                         # read the generated IMAP/SMTP password"
    log_info "    exit"
    log_info ""
    log_info "Proton password and 2FA are entered interactively only. This"
    log_info "container never reads them from the environment."
    log_info ""
    log_info "Afterwards set BRIDGE_MODE=daemon and redeploy."
    log_info "===================================================================="

    if [ ! -s "${TLS_CERT_FILE}" ]; then
        log_info "generating the internal TLS certificate for '${BRIDGE_SERVICE_HOSTNAME}'"
        /usr/local/bin/bridge-cert-init
    else
        log_info "internal TLS certificate already present at ${TLS_CERT_FILE}"
    fi

    # Idle until signalled. `sleep infinity` in the background + wait keeps the
    # signal traps responsive (a foreground sleep would not be interruptible in
    # the same way under set -e).
    sleep infinity &
    local idle_pid=$!
    wait "${idle_pid}" || true
    kill -TERM "${idle_pid}" 2>/dev/null || true
    log_info "initialisation mode terminated"
    return 0
}

# ---------------------------------------------------------------------------
# daemon mode
# ---------------------------------------------------------------------------

start_bridge() {
    if [ -e "${BRIDGE_HOME}/.init-mode" ]; then
        rm -f -- "${BRIDGE_HOME}/.init-mode"
    fi

    if [ ! -s "${BRIDGE_CONFIG_DIR}/vault.enc" ]; then
        die "no Bridge vault at ${BRIDGE_CONFIG_DIR}/vault.enc — this deployment has never been initialised. Set BRIDGE_MODE=init, redeploy, and complete the interactive login first."
    fi

    log_info "starting Proton Bridge (headless, --noninteractive, log-level=${BRIDGE_LOG_LEVEL})"
    "${BRIDGE_BIN}" --noninteractive --log-level "${BRIDGE_LOG_LEVEL}" &
    BRIDGE_PID=$!
    log_info "proton-bridge started (pid ${BRIDGE_PID})"
}

start_proxies() {
    local dopts=()
    local i
    for ((i = 0; i < PROXY_LOG_LEVEL; i++)); do
        dopts+=("-d")
    done

    log_info "starting IMAP proxy ${PROXY_BIND}:${PROXY_IMAP_PORT} -> ${BRIDGE_LOOPBACK_HOST}:${BRIDGE_IMAP_PORT}"
    socat "${dopts[@]}" -ls \
        "TCP4-LISTEN:${PROXY_IMAP_PORT},bind=${PROXY_BIND},fork,reuseaddr,keepalive,max-children=${PROXY_MAX_CHILDREN}" \
        "TCP4:${BRIDGE_LOOPBACK_HOST}:${BRIDGE_IMAP_PORT},keepalive" &
    IMAP_PROXY_PID=$!

    log_info "starting SMTP proxy ${PROXY_BIND}:${PROXY_SMTP_PORT} -> ${BRIDGE_LOOPBACK_HOST}:${BRIDGE_SMTP_PORT}"
    socat "${dopts[@]}" -ls \
        "TCP4-LISTEN:${PROXY_SMTP_PORT},bind=${PROXY_BIND},fork,reuseaddr,keepalive,max-children=${PROXY_MAX_CHILDREN}" \
        "TCP4:${BRIDGE_LOOPBACK_HOST}:${BRIDGE_SMTP_PORT},keepalive" &
    SMTP_PROXY_PID=$!

    log_info "imap-proxy pid ${IMAP_PROXY_PID}, smtp-proxy pid ${SMTP_PROXY_PID}"
}

supervise() {
    local exited_pid='' rc=0 label=''

    log_info "supervising: proton-bridge=${BRIDGE_PID} imap-proxy=${IMAP_PROXY_PID} smtp-proxy=${SMTP_PROXY_PID}"

    while :; do
        exited_pid=''
        rc=0
        # `wait -n -p` needs bash >= 5.1. A signal interrupts wait and leaves
        # exited_pid empty; the trap has then already set SHUTTING_DOWN.
        wait -n -p exited_pid || rc=$?

        if ((SHUTTING_DOWN == 1)); then
            log_info "shutdown complete"
            return 0
        fi

        if ((rc == 127)) && [ -z "${exited_pid}" ]; then
            log_error "no supervised children left — treating as failure"
            return 1
        fi

        if [ -z "${exited_pid}" ]; then
            # Interrupted by a signal we do not handle; keep supervising.
            continue
        fi

        label="$(child_label "${exited_pid}")"

        if [ "${exited_pid}" = "${LOGTAIL_PID}" ]; then
            log_warn "log-tail exited with code ${rc} — continuing without log mirroring"
            LOGTAIL_PID=0
            continue
        fi

        # Only bridge and the two proxies are load-bearing. Anything else that
        # bash happens to reap here is reported, not treated as an outage.
        if ! required_pids | grep -qx -- "${exited_pid}"; then
            log_warn "untracked child ${exited_pid} exited with code ${rc} — ignoring"
            continue
        fi

        log_error "${label} (pid ${exited_pid}) exited with code ${rc} — stopping the container"
        SHUTTING_DOWN=1
        stop_children
        # A required process must not exit at all, so a clean exit is still a
        # container failure. Never loop and restart here: that would hide a
        # crashing Bridge from the orchestrator.
        if ((rc == 0)); then
            return 1
        fi
        return "${rc}"
    done
}

run_daemon() {
    start_bridge
    start_log_tail

    if ! wait_for_listener imap "${BRIDGE_LOOPBACK_HOST}" "${BRIDGE_IMAP_PORT}" "${BRIDGE_STARTUP_TIMEOUT}" "Bridge IMAP"; then
        report_loopback_listeners
        log_error "Bridge did not expose IMAP on ${BRIDGE_LOOPBACK_HOST}:${BRIDGE_IMAP_PORT}."
        log_error "Bridge stores its ports in the encrypted vault and only falls back to 1143/1025 on a fresh vault."
        log_error "Fix with BRIDGE_MODE=init + 'bridge-cli' -> 'change imap-port', or set BRIDGE_IMAP_PORT to the port listed above."
        SHUTTING_DOWN=1
        stop_children
        return 1
    fi

    if ! wait_for_listener smtp "${BRIDGE_LOOPBACK_HOST}" "${BRIDGE_SMTP_PORT}" "${BRIDGE_STARTUP_TIMEOUT}" "Bridge SMTP"; then
        report_loopback_listeners
        log_error "Bridge did not expose SMTP on ${BRIDGE_LOOPBACK_HOST}:${BRIDGE_SMTP_PORT}. See the hint above; the CLI command is 'change smtp-port'."
        SHUTTING_DOWN=1
        stop_children
        return 1
    fi

    start_proxies

    local ip
    ip="$(container_ip)"
    if ! wait_for_listener imap "${ip}" "${PROXY_IMAP_PORT}" 30 "IMAP proxy"; then
        SHUTTING_DOWN=1
        stop_children
        return 1
    fi
    if ! wait_for_listener smtp "${ip}" "${PROXY_SMTP_PORT}" 30 "SMTP proxy"; then
        SHUTTING_DOWN=1
        stop_children
        return 1
    fi

    log_info "===================================================================="
    log_info "READY"
    log_info "  IMAP  ${BRIDGE_SERVICE_HOSTNAME}:${PROXY_IMAP_PORT}  (STARTTLS)"
    log_info "  SMTP  ${BRIDGE_SERVICE_HOSTNAME}:${PROXY_SMTP_PORT}  (STARTTLS)"
    log_info "  reachable on the docker network only — no host ports are published"
    log_info "===================================================================="

    supervise
}

# ---------------------------------------------------------------------------

main() {
    banner
    common_setup

    case "${BRIDGE_MODE,,}" in
    init)
        run_init
        ;;
    daemon)
        run_daemon
        ;;
    *)
        die "BRIDGE_MODE must be 'init' or 'daemon' (got '${BRIDGE_MODE}')"
        ;;
    esac
}

main "$@"
