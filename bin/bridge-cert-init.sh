#!/usr/bin/env bash
#
# bridge-cert-init — generate the TLS certificate Bridge should serve to other
# containers, and store it in the persistent volume.
#
# WHY THIS EXISTS
# ---------------
# Proton Bridge generates its own self-signed certificate on first vault
# creation (internal/certs/tls.go). That certificate has:
#     Subject CN = 127.0.0.1
#     SAN        = IP:127.0.0.1        <- no DNS name at all
#     IsCA       = true, valid 20 years
# It is fine for a desktop client talking to 127.0.0.1, but a container
# connecting to "proton-bridge:2143" cannot pass hostname verification against
# it — there is no DNS SAN to match. The only ways out would be to disable
# certificate verification (forbidden here) or to give Bridge a certificate
# that actually names the service.
#
# Bridge supports the latter officially: the CLI command `cert import` stores a
# custom cert/key path in the vault, and Bridge serves that certificate on IMAP
# and SMTP. This script produces such a certificate.
#
# The certificate is self-signed with CA:TRUE, so the very same cert.pem doubles
# as the trust anchor you hand to Snelf.
set -Eeuo pipefail

# shellcheck source=bin/common.sh
. /usr/local/lib/proton-bridge/common.sh

trap common_cleanup_tmpfiles EXIT

FORCE=0
usage() {
    cat <<EOF
Usage: bridge-cert-init [--force]

  --force   Regenerate even if a certificate already exists. Every client that
            pinned the old certificate must be updated afterwards, and Bridge
            must be restarted.

Environment:
  BRIDGE_SERVICE_HOSTNAME      primary DNS name (default: proton-bridge)
  BRIDGE_TLS_EXTRA_HOSTNAMES   comma-separated additional DNS names
  BRIDGE_TLS_DAYS              validity in days (default: 3650)
  BRIDGE_TLS_DIR               output directory (default: \${BRIDGE_HOME}/tls)
EOF
}

while [ $# -gt 0 ]; do
    case "$1" in
    --force) FORCE=1 ;;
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

umask 0077
mkdir -p "${BRIDGE_TLS_DIR}"
chmod 0700 "${BRIDGE_TLS_DIR}"

if [ -s "${TLS_CERT_FILE}" ] && ((FORCE == 0)); then
    log_info "certificate already present at ${TLS_CERT_FILE} — nothing to do (use --force to regenerate)"
    exit 0
fi

# Build the SAN list: the service alias, localhost, plus anything the operator
# added, plus the loopback IP so local diagnostics keep verifying cleanly.
declare -a dns_names=("${BRIDGE_SERVICE_HOSTNAME}" "localhost")
if [ -n "${BRIDGE_TLS_EXTRA_HOSTNAMES}" ]; then
    IFS=',' read -r -a extra <<<"${BRIDGE_TLS_EXTRA_HOSTNAMES}"
    for name in "${extra[@]}"; do
        name="${name// /}"
        [ -n "${name}" ] && dns_names+=("${name}")
    done
fi

san=""
for name in "${dns_names[@]}"; do
    san="${san}DNS:${name},"
done
san="${san}IP:127.0.0.1"

conf="$(mktemp "${TMPDIR:-/tmp}/bridge-tls.XXXXXXXX.cnf")"
_COMMON_TMPFILES+=("${conf}")

cat >"${conf}" <<EOF
[req]
distinguished_name = dn
x509_extensions    = ext
prompt             = no

[dn]
C  = CH
O  = Proton Bridge (self-hosted container)
CN = ${BRIDGE_SERVICE_HOSTNAME}

[ext]
basicConstraints       = critical, CA:TRUE
keyUsage               = critical, digitalSignature, keyEncipherment, keyCertSign
extendedKeyUsage       = serverAuth, clientAuth
subjectAltName         = ${san}
subjectKeyIdentifier   = hash
EOF

log_info "generating a ${BRIDGE_TLS_DAYS}-day self-signed certificate for: ${san}"

openssl req -x509 -newkey rsa:4096 -sha256 \
    -days "${BRIDGE_TLS_DAYS}" \
    -nodes \
    -keyout "${TLS_KEY_FILE}" \
    -out "${TLS_CERT_FILE}" \
    -config "${conf}" >/dev/null 2>&1 \
    || die "openssl failed to generate the certificate"

chmod 0600 "${TLS_KEY_FILE}" "${TLS_CERT_FILE}"

openssl x509 -in "${TLS_CERT_FILE}" -noout -fingerprint -sha256 \
    | tr -d ' ' | cut -d= -f2- >"${TLS_FINGERPRINT_FILE}"
chmod 0600 "${TLS_FINGERPRINT_FILE}"

log_info "certificate : ${TLS_CERT_FILE}"
log_info "private key : ${TLS_KEY_FILE} (never leaves this volume)"
log_info "sha256      : $(cat "${TLS_FINGERPRINT_FILE}")"
log_info ""
log_info "Next step — tell Bridge to use it (BRIDGE_MODE=init, then 'bridge-cli'):"
log_info "    cert import"
log_info "    ${TLS_CERT_FILE}"
log_info "    ${TLS_KEY_FILE}"
log_info "Bridge must be restarted afterwards for the certificate to take effect."
