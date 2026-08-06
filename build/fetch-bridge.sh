#!/usr/bin/env bash
#
# fetch-bridge.sh — download, verify and unpack the official Proton Mail Bridge
# Debian package. Runs inside the "bridge-deb" build stage only.
#
# Verification is two-layered and both layers must pass:
#   1. OpenPGP detached signature (<deb>.sig) against the Proton release key,
#      with an explicit check that the signature was made by the pinned key
#      fingerprint. This is the authenticity check.
#   2. A pinned SHA-256 digest of the .deb. This is the reproducibility check:
#      it fails the build if Proton ever re-publishes a different artifact
#      under the same version tag.
#
# Requires: bash, curl, gpg, gpgv, dpkg-deb, tar, sha256sum
set -Eeuo pipefail

: "${BRIDGE_VERSION:?BRIDGE_VERSION build arg is required}"
: "${BRIDGE_DEB_REVISION:?BRIDGE_DEB_REVISION build arg is required}"
: "${BRIDGE_DEB_SHA256:?BRIDGE_DEB_SHA256 build arg is required}"
: "${BRIDGE_SIGNING_KEY_FPR:?BRIDGE_SIGNING_KEY_FPR build arg is required}"
: "${BRIDGE_PUBKEY_PATH:=/tmp/bridge_pubkey.asc}"
: "${BRIDGE_DEB_ARCH:=amd64}"
: "${OUT_DIR:=/out}"

BASE_URL="https://github.com/ProtonMail/proton-bridge/releases/download/v${BRIDGE_VERSION}"
DEB_NAME="protonmail-bridge_${BRIDGE_VERSION}-${BRIDGE_DEB_REVISION}_${BRIDGE_DEB_ARCH}.deb"

workdir=""
cleanup() {
    if [ -n "${workdir}" ] && [ -d "${workdir}" ]; then
        rm -rf -- "${workdir}"
    fi
}
trap cleanup EXIT

die() {
    printf 'fetch-bridge: ERROR: %s\n' "$*" >&2
    exit 1
}

info() {
    printf 'fetch-bridge: %s\n' "$*"
}

workdir="$(mktemp -d)"

info "downloading ${DEB_NAME}"
curl --fail --show-error --silent --location --proto '=https' --tlsv1.2 \
    --retry 3 --retry-delay 2 --retry-connrefused \
    -o "${workdir}/${DEB_NAME}" "${BASE_URL}/${DEB_NAME}"

info "downloading ${DEB_NAME}.sig"
curl --fail --show-error --silent --location --proto '=https' --tlsv1.2 \
    --retry 3 --retry-delay 2 --retry-connrefused \
    -o "${workdir}/${DEB_NAME}.sig" "${BASE_URL}/${DEB_NAME}.sig"

info "verifying pinned SHA-256"
printf '%s  %s\n' "${BRIDGE_DEB_SHA256}" "${workdir}/${DEB_NAME}" | sha256sum --check --strict --quiet \
    || die "SHA-256 mismatch for ${DEB_NAME}. Expected ${BRIDGE_DEB_SHA256}. Refusing to build."

info "verifying OpenPGP signature"
# gpgv needs a binary keyring; the shipped Proton key is ASCII armoured.
gpg --batch --quiet --yes --dearmor --output "${workdir}/keyring.gpg" <"${BRIDGE_PUBKEY_PATH}" \
    || die "could not convert ${BRIDGE_PUBKEY_PATH} into a binary keyring"

if ! gpgv --status-fd 3 --keyring "${workdir}/keyring.gpg" \
    "${workdir}/${DEB_NAME}.sig" "${workdir}/${DEB_NAME}" 3>"${workdir}/gpg.status" >/dev/null 2>&1; then
    cat "${workdir}/gpg.status" >&2 || true
    die "OpenPGP signature verification failed for ${DEB_NAME}"
fi

# VALIDSIG's first field is the fingerprint of the key that actually signed.
if ! grep -Fq "[GNUPG:] VALIDSIG ${BRIDGE_SIGNING_KEY_FPR} " "${workdir}/gpg.status"; then
    cat "${workdir}/gpg.status" >&2
    die "signature is valid but was not made by the pinned key ${BRIDGE_SIGNING_KEY_FPR}"
fi

info "signature OK (key ${BRIDGE_SIGNING_KEY_FPR})"

mkdir -p "${OUT_DIR}"

# The .deb ships three executables:
#   usr/lib/protonmail/bridge/bridge        -> the Bridge application itself
#   usr/lib/protonmail/bridge/proton-bridge -> the self-updating launcher
#   usr/lib/protonmail/bridge/bridge-gui    -> the Qt desktop GUI
# We extract only "bridge". Skipping the launcher is deliberate: the launcher is
# what would execute a Bridge build downloaded at runtime into the updates
# directory. Running "bridge" directly makes in-container self-replacement
# structurally impossible. The Qt GUI is useless in a headless container.
info "extracting usr/lib/protonmail/bridge/bridge"
dpkg-deb --fsys-tarfile "${workdir}/${DEB_NAME}" \
    | tar -x -C "${OUT_DIR}" --strip-components=4 ./usr/lib/protonmail/bridge/bridge

[ -x "${OUT_DIR}/bridge" ] || die "extraction produced no executable at ${OUT_DIR}/bridge"

cat >"${OUT_DIR}/PROVENANCE.txt" <<EOF
source          = official Proton Debian package
package         = ${DEB_NAME}
url             = ${BASE_URL}/${DEB_NAME}
sha256          = ${BRIDGE_DEB_SHA256}
openpgp_key_fpr = ${BRIDGE_SIGNING_KEY_FPR}
extracted_file  = usr/lib/protonmail/bridge/bridge
EOF

info "done"
