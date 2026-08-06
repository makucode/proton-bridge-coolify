#!/usr/bin/env bash
#
# bump-version.sh — pin this repository to a new Proton Bridge release.
#
# Downloads the official .deb and its detached signature, verifies the signature
# against the shipped Proton release key, computes the SHA-256, and rewrites the
# pinned values in Dockerfile, compose files and .env.example.
#
# It never trusts the network for the *decision*: the signature must be good and
# must come from the pinned key fingerprint, otherwise nothing is written.
set -Eeuo pipefail

SCRIPT_NAME="$(basename "$0")"
REPO_ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"

: "${VERSION:=}"
: "${DEB_REVISION:=1}"
: "${SIGNING_KEY_FPR:=D51E64D3E63EDC3EEF7864CEE2C75D68E6234B07}"
: "${DRY_RUN:=0}"

workdir=""
cleanup() {
    local rc=$?
    [ -n "${workdir}" ] && [ -d "${workdir}" ] && rm -rf -- "${workdir}"
    exit "${rc}"
}
trap cleanup EXIT

die() {
    printf '%s: ERROR: %s\n' "${SCRIPT_NAME}" "$*" >&2
    exit 1
}
info() { printf '%s: %s\n' "${SCRIPT_NAME}" "$*"; }

usage() {
    cat <<EOF
Usage: ${SCRIPT_NAME} --version X.Y.Z [--deb-revision N] [--dry-run]

Verifies the official Proton artefact and updates the pinned version and
SHA-256 in Dockerfile, compose.yaml, compose.coolify-managed-network.yaml
and .env.example.

Find the current release first:
  curl -fsSL https://api.github.com/repos/ProtonMail/proton-bridge/releases/latest | grep '"tag_name"'
EOF
}

while [ $# -gt 0 ]; do
    case "$1" in
    --version)
        shift
        VERSION="${1:?--version needs a value}"
        ;;
    --deb-revision)
        shift
        DEB_REVISION="${1:?--deb-revision needs a value}"
        ;;
    --dry-run) DRY_RUN=1 ;;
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

[ -n "${VERSION}" ] || {
    usage >&2
    die "--version is required"
}
[[ ${VERSION} =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "version must look like 3.25.0 (got '${VERSION}')"

for tool in curl gpg gpgv sha256sum; do
    command -v "${tool}" >/dev/null 2>&1 || die "${tool} not found in PATH"
done

pubkey="${REPO_ROOT}/keys/bridge_pubkey.gpg"
[ -r "${pubkey}" ] || die "missing ${pubkey}"

workdir="$(mktemp -d)"
deb="protonmail-bridge_${VERSION}-${DEB_REVISION}_amd64.deb"
base="https://github.com/ProtonMail/proton-bridge/releases/download/v${VERSION}"

info "downloading ${deb}"
curl --fail --show-error --silent --location --proto '=https' --tlsv1.2 \
    -o "${workdir}/${deb}" "${base}/${deb}" \
    || die "download failed — does release v${VERSION} exist with revision ${DEB_REVISION}?"

info "downloading ${deb}.sig"
curl --fail --show-error --silent --location --proto '=https' --tlsv1.2 \
    -o "${workdir}/${deb}.sig" "${base}/${deb}.sig" \
    || die "signature download failed"

info "verifying signature"
gpg --batch --quiet --yes --dearmor --output "${workdir}/keyring.gpg" <"${pubkey}" \
    || die "could not dearmor ${pubkey}"

gpgv --status-fd 3 --keyring "${workdir}/keyring.gpg" \
    "${workdir}/${deb}.sig" "${workdir}/${deb}" 3>"${workdir}/status" >/dev/null 2>&1 \
    || {
        cat "${workdir}/status" >&2 || true
        die "signature verification failed"
    }

grep -Fq "[GNUPG:] VALIDSIG ${SIGNING_KEY_FPR} " "${workdir}/status" \
    || die "signature is valid but not from the pinned key ${SIGNING_KEY_FPR}"

sha="$(sha256sum "${workdir}/${deb}" | cut -d' ' -f1)"
info "signature OK, sha256 = ${sha}"

if ((DRY_RUN == 1)); then
    info "dry run — no files changed"
    info "BRIDGE_VERSION=${VERSION}"
    info "BRIDGE_DEB_REVISION=${DEB_REVISION}"
    info "BRIDGE_DEB_SHA256=${sha}"
    exit 0
fi

update_file() {
    local file="$1"
    [ -f "${file}" ] || die "expected file not found: ${file}"
    # Only touch the pinned values; nothing else in these files matches.
    sed -i \
        -e "s/^\(ARG BRIDGE_VERSION=\).*/\1${VERSION}/" \
        -e "s/^\(ARG BRIDGE_DEB_REVISION=\).*/\1${DEB_REVISION}/" \
        -e "s/^\(ARG BRIDGE_DEB_SHA256=\).*/\1${sha}/" \
        -e "s/^\(BRIDGE_VERSION=\).*/\1${VERSION}/" \
        -e "s/^\(BRIDGE_DEB_REVISION=\).*/\1${DEB_REVISION}/" \
        -e "s/^\(BRIDGE_DEB_SHA256=\).*/\1${sha}/" \
        -e "s/BRIDGE_VERSION:-[0-9]\+\.[0-9]\+\.[0-9]\+/BRIDGE_VERSION:-${VERSION}/g" \
        -e "s/BRIDGE_DEB_REVISION:-[0-9]\+/BRIDGE_DEB_REVISION:-${DEB_REVISION}/g" \
        -e "s/BRIDGE_DEB_SHA256:-[0-9a-f]\{64\}/BRIDGE_DEB_SHA256:-${sha}/g" \
        "${file}"
    info "updated ${file#"${REPO_ROOT}/"}"
}

update_file "${REPO_ROOT}/Dockerfile"
update_file "${REPO_ROOT}/compose.yaml"
update_file "${REPO_ROOT}/compose.coolify-managed-network.yaml"
update_file "${REPO_ROOT}/.env.example"

info ""
info "Pinned Proton Mail Bridge ${VERSION} (deb revision ${DEB_REVISION})."
info "Next:"
info "  1. bump IMAGE_REVISION back to 1 if you want, then: make build"
info "  2. make smoke-test"
info "  3. scripts/backup.sh ...   (before touching production)"
info "  4. commit, push, redeploy in Coolify"
info "  5. docker exec <container> bridge-doctor"
