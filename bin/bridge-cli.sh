#!/usr/bin/env bash
#
# bridge-cli — open the interactive Proton Bridge CLI inside this container.
# Also installed as `protonmail-bridge` so the command from Proton's own
# documentation (`protonmail-bridge -c`) works here too.
#
# Proton Bridge takes a single-instance lock. Running this while the daemon is
# up will fail, which is why the interactive login happens in BRIDGE_MODE=init.
set -Eeuo pipefail

# shellcheck source=bin/common.sh
. /usr/local/lib/proton-bridge/common.sh

trap common_cleanup_tmpfiles EXIT

if [ ! -t 0 ]; then
    die "bridge-cli needs an interactive terminal. Use 'docker exec -it <container> bridge-cli' or the Coolify terminal."
fi

assert_home_writable
prepare_directories
ensure_keyring
verify_keyring_usable

if pgrep -u "$(id -u)" -x "$(basename "${BRIDGE_BIN}")" >/dev/null 2>&1; then
    log_error "Proton Bridge is already running in this container."
    log_error "Bridge allows only one instance. Set BRIDGE_MODE=init, redeploy, and try again."
    exit 1
fi

cat <<EOF

  Proton Mail Bridge — interactive CLI
  -----------------------------------
  Useful commands inside the shell that opens next:

    login                          add your Proton account (password + 2FA,
                                   typed here and nowhere else)
    info                           show the IMAP/SMTP hostname, ports, username
                                   and the Bridge-generated password
    list                           list connected accounts
    change imap-port / smtp-port   change Bridge's loopback ports
    change imap-security           toggle STARTTLS vs implicit SSL for IMAP
    change smtp-security           toggle STARTTLS vs implicit SSL for SMTP
    cert export                    write cert.pem/key.pem to a directory
    cert import                    use your own certificate (recommended here:
                                   ${TLS_CERT_FILE}
                                   ${TLS_KEY_FILE})
    updates autoupdates disable    stop Bridge from downloading updates itself
    updates check                  check for a new Bridge release
    help                           full command list
    exit                           leave the CLI

  The Bridge password shown by 'info' is a secret. Do not paste it into logs,
  tickets or chat.

EOF

# `--cli` is always passed. Drop a user-supplied -c/--cli so the command from
# Proton's own documentation, `protonmail-bridge -c`, works verbatim here.
extra_args=()
for arg in "$@"; do
    case "${arg}" in
    -c | --cli) ;;
    *) extra_args+=("${arg}") ;;
    esac
done

log_info "starting: ${BRIDGE_BIN} --cli --log-level ${BRIDGE_LOG_LEVEL}"
exec "${BRIDGE_BIN}" --cli --log-level "${BRIDGE_LOG_LEVEL}" ${extra_args[@]+"${extra_args[@]}"}
