#!/usr/bin/env bash
#
# restore.sh — restore a backup created by scripts/backup.sh.
#
# Runs on the DOCKER HOST. Works both for "same server" and "new Coolify
# server": the archive is self-contained (vault, keyring, GPG key, mail cache),
# and the container image is rebuilt from git, so nothing else has to be moved.
#
# The target volume is overwritten. The script refuses to touch a non-empty
# volume unless --force is given, and it always stops the container first.
set -Eeuo pipefail

SCRIPT_NAME="$(basename "$0")"

: "${BRIDGE_CONTAINER:=}"
: "${BRIDGE_VOLUME:=}"
: "${ARCHIVE:=}"
: "${AGE_IDENTITY:=}"
: "${FORCE:=0}"
: "${BRIDGE_UID:=10143}"
: "${BRIDGE_GID:=10143}"

workdir=""
cleanup() {
    local rc=$?
    if [ -n "${workdir}" ] && [ -d "${workdir}" ]; then
        rm -rf -- "${workdir}"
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
Usage: ${SCRIPT_NAME} --archive FILE --volume NAME [options]

Required:
  --archive FILE          encrypted backup (.tar.gz.age or .tar.gz.gpg)
  --volume NAME           target docker volume (created if missing)

Options:
  --container NAME        container to stop before and start after the restore
  --age-identity FILE     age identity file; required for .age archives
  --uid UID --gid GID     ownership to enforce (default: ${BRIDGE_UID}:${BRIDGE_GID},
                          matching the image's bridge user)
  --force                 overwrite a volume that already has content
  -h, --help              this help

For .gpg archives the matching private key must be in your local gpg keyring.
EOF
}

while [ $# -gt 0 ]; do
    case "$1" in
    --archive)
        shift
        ARCHIVE="${1:?--archive needs a value}"
        ;;
    --volume)
        shift
        BRIDGE_VOLUME="${1:?--volume needs a value}"
        ;;
    --container)
        shift
        BRIDGE_CONTAINER="${1:?--container needs a value}"
        ;;
    --age-identity)
        shift
        AGE_IDENTITY="${1:?--age-identity needs a value}"
        ;;
    --uid)
        shift
        BRIDGE_UID="${1:?--uid needs a value}"
        ;;
    --gid)
        shift
        BRIDGE_GID="${1:?--gid needs a value}"
        ;;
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

command -v docker >/dev/null 2>&1 || die "docker not found in PATH"
[ -n "${ARCHIVE}" ] || {
    usage >&2
    die "--archive is required"
}
[ -n "${BRIDGE_VOLUME}" ] || {
    usage >&2
    die "--volume is required"
}
[ -r "${ARCHIVE}" ] || die "cannot read ${ARCHIVE}"

if [ -r "${ARCHIVE}.sha256" ]; then
    info "verifying checksum"
    (cd "$(dirname "${ARCHIVE}")" && sha256sum --check --strict --quiet "$(basename "${ARCHIVE}").sha256") \
        || die "checksum mismatch — the archive is corrupt or was tampered with"
else
    printf '%s: WARNING: no %s.sha256 next to the archive, integrity not verified\n' \
        "${SCRIPT_NAME}" "$(basename "${ARCHIVE}")" >&2
fi

trap cleanup EXIT
workdir="$(mktemp -d)"
chmod 0700 "${workdir}"
plain="${workdir}/restore.tar.gz"

case "${ARCHIVE}" in
*.age)
    command -v age >/dev/null 2>&1 || die "age not found in PATH"
    [ -n "${AGE_IDENTITY}" ] || die "--age-identity is required for .age archives"
    [ -r "${AGE_IDENTITY}" ] || die "cannot read identity file ${AGE_IDENTITY}"
    info "decrypting with age"
    age --decrypt --identity "${AGE_IDENTITY}" --output "${plain}" "${ARCHIVE}" \
        || die "age decryption failed"
    ;;
*.gpg)
    command -v gpg >/dev/null 2>&1 || die "gpg not found in PATH"
    info "decrypting with gpg"
    gpg --batch --yes --output "${plain}" --decrypt "${ARCHIVE}" \
        || die "gpg decryption failed"
    ;;
*)
    die "unsupported archive type: ${ARCHIVE} (expected .age or .gpg)"
    ;;
esac

if [ -n "${BRIDGE_CONTAINER}" ] && docker ps --format '{{.Names}}' | grep -qx -- "${BRIDGE_CONTAINER}"; then
    info "stopping ${BRIDGE_CONTAINER}"
    docker stop --timeout 90 "${BRIDGE_CONTAINER}" >/dev/null
fi

if ! docker volume inspect "${BRIDGE_VOLUME}" >/dev/null 2>&1; then
    info "creating volume ${BRIDGE_VOLUME}"
    docker volume create "${BRIDGE_VOLUME}" >/dev/null
fi

existing="$(docker run --rm --network none -v "${BRIDGE_VOLUME}:/data:ro" debian:trixie-slim \
    sh -c 'ls -A /data 2>/dev/null | head -n 1')"
if [ -n "${existing}" ] && ((FORCE == 0)); then
    die "volume ${BRIDGE_VOLUME} is not empty. Re-run with --force to overwrite it (this destroys the current Proton session)."
fi

info "restoring into ${BRIDGE_VOLUME}"
docker run --rm \
    --network none \
    -v "${BRIDGE_VOLUME}:/data" \
    -v "${workdir}:/backup:ro" \
    debian:trixie-slim \
    sh -c '
        set -e
        find /data -mindepth 1 -maxdepth 1 -exec rm -rf {} +
        tar -xzf /backup/restore.tar.gz --numeric-owner -p -C /data
        chown -R '"${BRIDGE_UID}:${BRIDGE_GID}"' /data
        chmod 0700 /data
        chmod -R go-rwx /data/.gnupg /data/.password-store 2>/dev/null || true
    ' || die "restore failed"

rm -f -- "${plain}"

if [ -n "${BRIDGE_CONTAINER}" ]; then
    info "starting ${BRIDGE_CONTAINER}"
    docker start "${BRIDGE_CONTAINER}" >/dev/null
fi

info "restore complete"
info ""
info "Verify now:"
info "  docker exec ${BRIDGE_CONTAINER:-<container>} bridge-doctor"
info "  docker exec ${BRIDGE_CONTAINER:-<container>} bridge-cert-show"
info "  docker exec -e MAIL_USERNAME=... -e MAIL_PASSWORD=... \\"
info "      ${BRIDGE_CONTAINER:-<container>} check-mail-login"
