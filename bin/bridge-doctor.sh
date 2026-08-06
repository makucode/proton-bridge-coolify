#!/usr/bin/env bash
#
# bridge-doctor — read-only diagnostics. Prints no secrets and changes nothing.
# First thing to run when something looks wrong.
set -Eeuo pipefail

# shellcheck source=bin/common.sh
. /usr/local/lib/proton-bridge/common.sh

trap common_cleanup_tmpfiles EXIT

section() { printf '\n== %s ==\n' "$*"; }
ok() { printf '  [ ok ] %s\n' "$*"; }
bad() { printf '  [FAIL] %s\n' "$*"; }
note() { printf '  [note] %s\n' "$*"; }

exit_code=0
check() {
    # check <description> <command...>
    local desc="$1"
    shift
    if "$@" >/dev/null 2>&1; then
        ok "${desc}"
    else
        bad "${desc}"
        exit_code=1
    fi
}

section "image"
printf '  bridge binary : %s\n' "${BRIDGE_BIN}"
printf '  bridge version: %s\n' "$(bridge_version || echo unknown)"
if [ -r /opt/proton-bridge/PROVENANCE.txt ]; then
    sed 's/^/  /' /opt/proton-bridge/PROVENANCE.txt
fi

section "process identity"
printf '  uid/gid : %s/%s (%s)\n' "$(id -u)" "$(id -g)" "$(id -un)"
if [ "$(id -u)" -eq 0 ]; then
    bad "running as root — the image is meant to run as an unprivileged user"
    exit_code=1
else
    ok "not running as root"
fi

section "persistent volume"
printf '  home    : %s\n' "${BRIDGE_HOME}"
check "home is writable" test -w "${BRIDGE_HOME}"
for d in "${BRIDGE_CONFIG_DIR}" "${BRIDGE_DATA_DIR}" "${BRIDGE_CACHE_DIR}" "${GNUPGHOME}" "${PASSWORD_STORE_DIR}"; do
    if [ -d "${d}" ]; then
        printf '  %s  %s\n' "$(stat -c '%A %U:%G' "${d}")" "${d}"
    else
        note "missing (created on first start): ${d}"
    fi
done

if [ -s "${BRIDGE_CONFIG_DIR}/vault.enc" ]; then
    ok "Bridge vault present ($(stat -c '%s bytes, mode %a' "${BRIDGE_CONFIG_DIR}/vault.enc"))"
else
    bad "no Bridge vault — the account has never been added (BRIDGE_MODE=init + bridge-cli -> login)"
    exit_code=1
fi

section "keyring"
if [ -s "${PASSWORD_STORE_DIR}/.gpg-id" ]; then
    ok "pass store initialised for key ...$(tail -c 17 "${PASSWORD_STORE_DIR}/.gpg-id" | tr -d '\n')"
else
    bad "pass store is not initialised — Bridge would fall back to an UNENCRYPTED vault"
    exit_code=1
fi
check "pass store is readable" pass ls
if [ -f "${BRIDGE_CONFIG_DIR}/keychain.json" ]; then
    printf '  selected backend: %s\n' "$(cat "${BRIDGE_CONFIG_DIR}/keychain.json")"
else
    note "keychain.json not written yet (Bridge writes it on first successful start)"
fi

section "processes"
if pgrep -u "$(id -u)" -x "$(basename "${BRIDGE_BIN}")" >/dev/null 2>&1; then
    ok "Bridge is running (pid $(pgrep -u "$(id -u)" -x "$(basename "${BRIDGE_BIN}")" | tr '\n' ' '))"
else
    if [ -e "${BRIDGE_HOME}/.init-mode" ]; then
        note "Bridge is not running — container is in initialisation mode"
    else
        bad "Bridge is not running"
        exit_code=1
    fi
fi
printf '  socat listeners: %s\n' "$(pgrep -u "$(id -u)" -c -x socat 2>/dev/null || echo 0)"

section "listeners"
printf '  configured: bridge %s:%s/%s, proxies %s:%s/%s\n' \
    "${BRIDGE_LOOPBACK_HOST}" "${BRIDGE_IMAP_PORT}" "${BRIDGE_SMTP_PORT}" \
    "${PROXY_BIND}" "${PROXY_IMAP_PORT}" "${PROXY_SMTP_PORT}"
ip="$(container_ip)"
printf '  container ip: %s\n' "${ip}"

if probe_imap "${BRIDGE_LOOPBACK_HOST}" "${BRIDGE_IMAP_PORT}"; then
    ok "Bridge IMAP ${BRIDGE_LOOPBACK_HOST}:${BRIDGE_IMAP_PORT}"
else
    bad "Bridge IMAP ${BRIDGE_LOOPBACK_HOST}:${BRIDGE_IMAP_PORT}"
    exit_code=1
fi
if probe_smtp "${BRIDGE_LOOPBACK_HOST}" "${BRIDGE_SMTP_PORT}"; then
    ok "Bridge SMTP ${BRIDGE_LOOPBACK_HOST}:${BRIDGE_SMTP_PORT}"
else
    bad "Bridge SMTP ${BRIDGE_LOOPBACK_HOST}:${BRIDGE_SMTP_PORT}"
    exit_code=1
fi
if probe_imap "${ip}" "${PROXY_IMAP_PORT}"; then
    ok "IMAP proxy ${ip}:${PROXY_IMAP_PORT}"
else
    bad "IMAP proxy ${ip}:${PROXY_IMAP_PORT}"
    exit_code=1
fi
if probe_smtp "${ip}" "${PROXY_SMTP_PORT}"; then
    ok "SMTP proxy ${ip}:${PROXY_SMTP_PORT}"
else
    bad "SMTP proxy ${ip}:${PROXY_SMTP_PORT}"
    exit_code=1
fi

report_loopback_listeners 2>&1 | sed 's/^.*\] //;s/^/  /' || true

section "TLS"
if [ -s "${TLS_CERT_FILE}" ]; then
    ok "generated certificate present: ${TLS_CERT_FILE}"
    openssl x509 -in "${TLS_CERT_FILE}" -noout -subject -dates -ext subjectAltName 2>/dev/null | sed 's/^/  /'
else
    note "no generated certificate — run bridge-cert-init, then 'cert import' in bridge-cli"
fi
if pgrep -u "$(id -u)" -x socat >/dev/null 2>&1; then
    /usr/local/bin/bridge-cert-show 2>&1 | sed 's/^/  /' || exit_code=1
fi

section "result"
if ((exit_code == 0)); then
    printf '  all checks passed\n'
else
    printf '  one or more checks failed — see [FAIL] lines above\n'
fi
exit "${exit_code}"
