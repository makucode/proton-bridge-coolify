#!/usr/bin/env bash
#
# backup.sh — consistent, encrypted backup of the Proton Bridge volume.
#
# Runs on the DOCKER HOST (the Coolify server), not inside the container.
#
# What it does:
#   1. stops the bridge container so nothing writes during the copy
#   2. tars the whole volume from a throwaway helper container
#   3. encrypts the archive with age or gpg
#   4. starts the container again
#   5. prints a SHA-256 of the encrypted archive
#
# THE BACKUP CONTAINS: the Proton session, the Bridge vault, the
# passphrase-less GPG key that decrypts that vault, the Bridge-generated
# IMAP/SMTP password and the local copy of your mail. Anyone holding an
# unencrypted copy holds your mailbox. Encryption is therefore mandatory and
# this script refuses to write a plaintext archive.
set -Eeuo pipefail

SCRIPT_NAME="$(basename "$0")"

: "${BRIDGE_CONTAINER:=}"
: "${BRIDGE_VOLUME:=}"
: "${BACKUP_DIR:=./backups}"
: "${AGE_RECIPIENT:=}"
: "${GPG_RECIPIENT:=}"
: "${BACKUP_TIMESTAMP:=}"
: "${SKIP_STOP:=0}"

workdir=""
started_container=0
cleanup() {
    local rc=$?
    if [ -n "${workdir}" ] && [ -d "${workdir}" ]; then
        rm -rf -- "${workdir}"
    fi
    if ((started_container == 0)) && ((SKIP_STOP == 0)) && [ -n "${BRIDGE_CONTAINER}" ]; then
        printf '%s: restarting %s after failure\n' "${SCRIPT_NAME}" "${BRIDGE_CONTAINER}" >&2
        docker start "${BRIDGE_CONTAINER}" >/dev/null 2>&1 || true
    fi
    exit "${rc}"
}

die() {
    printf '%s: ERROR: %s\n' "${SCRIPT_NAME}" "$*" >&2
    exit 1
}
info() { printf '%s: %s\n' "${SCRIPT_NAME}" "$*"; }

usage() {
    cat <<EOF
Usage: ${SCRIPT_NAME} --container NAME --volume NAME (--age-recipient KEY | --gpg-recipient ID) [options]

Required:
  --container NAME        running bridge container (docker ps | grep proton-bridge)
  --volume NAME           docker volume mounted at /home/bridge
  --age-recipient KEY     age public key (age1...) — preferred
  --gpg-recipient ID      OpenPGP recipient, alternative to age

Options:
  --backup-dir DIR        output directory (default: ${BACKUP_DIR})
  --skip-stop             do not stop the container (INCONSISTENT BACKUP, test use only)
  -h, --help              this help

Every option can also be given as an environment variable:
  BRIDGE_CONTAINER, BRIDGE_VOLUME, AGE_RECIPIENT, GPG_RECIPIENT, BACKUP_DIR, SKIP_STOP
EOF
}

while [ $# -gt 0 ]; do
    case "$1" in
    --container)
        shift
        BRIDGE_CONTAINER="${1:?--container needs a value}"
        ;;
    --volume)
        shift
        BRIDGE_VOLUME="${1:?--volume needs a value}"
        ;;
    --age-recipient)
        shift
        AGE_RECIPIENT="${1:?--age-recipient needs a value}"
        ;;
    --gpg-recipient)
        shift
        GPG_RECIPIENT="${1:?--gpg-recipient needs a value}"
        ;;
    --backup-dir)
        shift
        BACKUP_DIR="${1:?--backup-dir needs a value}"
        ;;
    --skip-stop) SKIP_STOP=1 ;;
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

command -v docker >/dev/null 2>&1 || die "docker not found in PATH"
[ -n "${BRIDGE_CONTAINER}" ] || {
    usage >&2
    die "--container is required"
}
[ -n "${BRIDGE_VOLUME}" ] || {
    usage >&2
    die "--volume is required"
}

if [ -n "${AGE_RECIPIENT}" ]; then
    command -v age >/dev/null 2>&1 || die "age not found in PATH (apt install age)"
elif [ -n "${GPG_RECIPIENT}" ]; then
    command -v gpg >/dev/null 2>&1 || die "gpg not found in PATH"
else
    usage >&2
    die "refusing to write an unencrypted backup — provide --age-recipient or --gpg-recipient"
fi

docker volume inspect "${BRIDGE_VOLUME}" >/dev/null 2>&1 \
    || die "docker volume '${BRIDGE_VOLUME}' does not exist"

trap cleanup EXIT

[ -n "${BACKUP_TIMESTAMP}" ] || BACKUP_TIMESTAMP="$(date -u '+%Y%m%dT%H%M%SZ')"
mkdir -p "${BACKUP_DIR}"
workdir="$(mktemp -d "${BACKUP_DIR}/.tmp.XXXXXXXX")"
chmod 0700 "${workdir}"

archive="${workdir}/proton-bridge-${BACKUP_TIMESTAMP}.tar.gz"

if ((SKIP_STOP == 0)); then
    if docker ps --format '{{.Names}}' | grep -qx -- "${BRIDGE_CONTAINER}"; then
        info "stopping ${BRIDGE_CONTAINER} for a consistent snapshot"
        docker stop --timeout 90 "${BRIDGE_CONTAINER}" >/dev/null
    else
        info "${BRIDGE_CONTAINER} is not running — continuing"
        SKIP_STOP=1
    fi
else
    printf '%s: WARNING: --skip-stop given, the archive may be inconsistent\n' "${SCRIPT_NAME}" >&2
fi

info "archiving volume ${BRIDGE_VOLUME}"
# --numeric-owner preserves the 10143:10143 ownership even on a host that has
# no such user. -p keeps the 0600/0700 modes that protect the keyring.
docker run --rm \
    --network none \
    -v "${BRIDGE_VOLUME}:/data:ro" \
    -v "${workdir}:/backup" \
    debian:trixie-slim \
    tar -czf "/backup/$(basename "${archive}")" \
    --numeric-owner -p -C /data . \
    || die "tar failed"

if ((SKIP_STOP == 0)); then
    info "starting ${BRIDGE_CONTAINER} again"
    docker start "${BRIDGE_CONTAINER}" >/dev/null
fi
started_container=1

if [ -n "${AGE_RECIPIENT}" ]; then
    out="${BACKUP_DIR}/$(basename "${archive}").age"
    info "encrypting with age"
    age --encrypt --recipient "${AGE_RECIPIENT}" --output "${out}" "${archive}" \
        || die "age encryption failed"
else
    out="${BACKUP_DIR}/$(basename "${archive}").gpg"
    info "encrypting with gpg"
    gpg --batch --yes --trust-model always \
        --recipient "${GPG_RECIPIENT}" \
        --output "${out}" --encrypt "${archive}" \
        || die "gpg encryption failed"
fi

# Remove the plaintext archive before anything else can read it.
rm -f -- "${archive}"
chmod 0600 "${out}"

sha="$(sha256sum "${out}" | cut -d' ' -f1)"
printf '%s  %s\n' "${sha}" "$(basename "${out}")" >"${out}.sha256"

info "backup written: ${out}"
info "sha256        : ${sha}"
info ""
info "Store this file somewhere your Coolify server cannot reach, verify the"
info "checksum after every transfer, and test a restore at least once per"
info "quarter (scripts/restore.sh)."
