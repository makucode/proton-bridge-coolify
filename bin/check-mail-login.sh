#!/usr/bin/env bash
#
# check-mail-login — optional end-to-end verification.
#
# Performs a real IMAP LOGIN (and optionally an authenticated SMTP handshake)
# using Bridge-generated credentials, over STARTTLS, with full certificate and
# hostname verification.
#
# It is deliberately NOT part of the docker HEALTHCHECK: an IMAP login makes
# Bridge touch the account, and running that every 30 seconds is both wasteful
# and noisy. Run it manually, from a monitoring job, or after an update.
#
# Credentials come from environment variables or from files, never from
# command-line arguments (arguments are visible in /proc to every process in the
# container). Nothing credential-like is printed.
#
#   MAIL_USERNAME        / MAIL_USERNAME_FILE
#   MAIL_PASSWORD        / MAIL_PASSWORD_FILE   (the Bridge-generated password)
#   MAIL_IMAP_HOST       default: ${BRIDGE_SERVICE_HOSTNAME}
#   MAIL_IMAP_PORT       default: ${PROXY_IMAP_PORT}
#   MAIL_SMTP_HOST/PORT  default: same host, ${PROXY_SMTP_PORT}
#   MAIL_CA_FILE         PEM trust anchor (default: ${BRIDGE_HOME}/tls/cert.pem)
set -Eeuo pipefail

# shellcheck source=bin/common.sh
. /usr/local/lib/proton-bridge/common.sh

trap common_cleanup_tmpfiles EXIT

WITH_SMTP=0
usage() {
    cat <<EOF
Usage: check-mail-login [--smtp]

  --smtp   additionally verify SMTP: STARTTLS, EHLO and AUTH PLAIN.
           No message is ever sent.
EOF
}

while [ $# -gt 0 ]; do
    case "$1" in
    --smtp) WITH_SMTP=1 ;;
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

read_secret() {
    # read_secret <VAR_NAME>; echoes the value of VAR or the content of VAR_FILE
    local var="$1" file_var="$1_FILE" value='' file=''
    value="${!var-}"
    file="${!file_var-}"
    if [ -n "${file}" ]; then
        [ -r "${file}" ] || die "${file_var} points to ${file}, which is not readable"
        # Strip a single trailing newline, nothing else.
        value="$(cat -- "${file}")"
    fi
    [ -n "${value}" ] || die "neither ${var} nor ${file_var} is set"
    printf '%s' "${value}"
}

MAIL_IMAP_HOST="${MAIL_IMAP_HOST:-${BRIDGE_SERVICE_HOSTNAME}}"
MAIL_IMAP_PORT="${MAIL_IMAP_PORT:-${PROXY_IMAP_PORT}}"
MAIL_SMTP_HOST="${MAIL_SMTP_HOST:-${MAIL_IMAP_HOST}}"
MAIL_SMTP_PORT="${MAIL_SMTP_PORT:-${PROXY_SMTP_PORT}}"
MAIL_CA_FILE="${MAIL_CA_FILE:-${TLS_CERT_FILE}}"

[ -r "${MAIL_CA_FILE}" ] \
    || die "trust anchor ${MAIL_CA_FILE} is not readable. Export it with 'bridge-cert-show --pem' and point MAIL_CA_FILE at it."

username="$(read_secret MAIL_USERNAME)"
password="$(read_secret MAIL_PASSWORD)"

# IMAP quoted-string escaping: backslash and double quote.
imap_quote() {
    local s="$1"
    s="${s//\\/\\\\}"
    s="${s//\"/\\\"}"
    printf '%s' "${s}"
}

# Prints the diagnostic lines of a transcript. openssl never echoes what it
# reads from stdin, so no credential can reach this output; the explicit
# allow-list of patterns keeps it that way even if that ever changed.
show_transcript_errors() {
    local file="$1"
    if ! grep -aE 'verify error|verify return:[^1]|unable to|Connection refused|certificate verify failed|no peer certificate|^[45][0-9][0-9]|^a1 (NO|BAD)|error:' "${file}" >&2; then
        printf '  (no recognisable diagnostic in the transcript)\n' >&2
    fi
}

out="$(mktemp "${TMPDIR:-/tmp}/bridge-check.XXXXXXXX")"
_COMMON_TMPFILES+=("${out}")

log_info "IMAP: connecting to ${MAIL_IMAP_HOST}:${MAIL_IMAP_PORT} (STARTTLS, verifying against ${MAIL_CA_FILE})"

rc=0
{
    printf 'a1 LOGIN "%s" "%s"\r\n' "$(imap_quote "${username}")" "$(imap_quote "${password}")"
    # Give the server a moment to answer before we close the pipe.
    sleep 2
    printf 'a2 LOGOUT\r\n'
    sleep 1
} | openssl s_client \
    -starttls imap \
    -connect "${MAIL_IMAP_HOST}:${MAIL_IMAP_PORT}" \
    -CAfile "${MAIL_CA_FILE}" \
    -verify_return_error \
    -verify_hostname "${MAIL_IMAP_HOST}" \
    -quiet >"${out}" 2>&1 || rc=$?

# The tagged response is evaluated before openssl's exit code, on purpose.
# -verify_return_error aborts the handshake on any certificate or hostname
# problem, so application data can only exist if verification succeeded.
# openssl 3.x meanwhile exits non-zero on a perfectly normal server-side close
# without close_notify ("unexpected eof while reading"), which must not be
# reported as a TLS failure.
if grep -aq '^a1 OK' "${out}"; then
    log_info "IMAP: LOGIN OK, TLS certificate and hostname verified"
elif grep -aqE '^a1 (NO|BAD)' "${out}"; then
    log_error "IMAP: server rejected the credentials. Re-read the Bridge password with 'bridge-cli' -> 'info'."
    exit 1
else
    log_error "IMAP: no tagged response to LOGIN (openssl exit ${rc}) — connection, STARTTLS or certificate verification failed"
    show_transcript_errors "${out}"
    exit 1
fi

if ((WITH_SMTP == 0)); then
    exit 0
fi

log_info "SMTP: connecting to ${MAIL_SMTP_HOST}:${MAIL_SMTP_PORT} (STARTTLS, verifying against ${MAIL_CA_FILE})"

# AUTH PLAIN payload: \0user\0pass, base64. Built on stdin only.
auth_plain="$(printf '\0%s\0%s' "${username}" "${password}" | openssl base64 -A)"

rc=0
{
    printf 'EHLO proton-bridge-check\r\n'
    sleep 1
    printf 'AUTH PLAIN %s\r\n' "${auth_plain}"
    sleep 2
    printf 'QUIT\r\n'
    sleep 1
} | openssl s_client \
    -starttls smtp \
    -connect "${MAIL_SMTP_HOST}:${MAIL_SMTP_PORT}" \
    -CAfile "${MAIL_CA_FILE}" \
    -verify_return_error \
    -verify_hostname "${MAIL_SMTP_HOST}" \
    -quiet >"${out}" 2>&1 || rc=$?

unset auth_plain

# Same reasoning as for IMAP above: the protocol reply decides, not the
# openssl exit code.
if grep -aq '^235' "${out}"; then
    log_info "SMTP: authentication accepted (no message was sent)"
elif grep -aqE '^(535|530|4[0-9][0-9]|5[0-9][0-9])' "${out}"; then
    log_error "SMTP: server rejected the authentication"
    show_transcript_errors "${out}"
    exit 1
else
    log_error "SMTP: no AUTH response (openssl exit ${rc}) — connection, STARTTLS or certificate verification failed"
    show_transcript_errors "${out}"
    exit 1
fi
