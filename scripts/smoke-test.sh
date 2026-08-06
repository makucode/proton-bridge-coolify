#!/usr/bin/env bash
#
# smoke-test.sh — start the built image without any Proton account and verify
# everything that can be verified without credentials.
#
# Checks:
#   * the image runs as the unprivileged bridge user, not root
#   * the extracted Bridge binary is the pinned version
#   * a fresh volume gets a working pass/GPG keyring
#   * init mode comes up and stays up
#   * TLS certificate generation produces the expected SANs
#   * daemon mode refuses to start without a vault, with a useful message
#
# Needs no Proton credentials and no network access to Proton. Suitable for CI.
set -Eeuo pipefail

SCRIPT_NAME="$(basename "$0")"
IMAGE="${1:-${IMAGE_TAG:-}}"
EXPECT_VERSION="${EXPECT_VERSION:-}"

[ -n "${IMAGE}" ] || {
    printf 'usage: %s <image-tag>\n' "${SCRIPT_NAME}" >&2
    exit 1
}

container=""
volume=""
failures=0

# Invoked via trap; shellcheck cannot see that.
# shellcheck disable=SC2317
cleanup() {
    local rc=$?
    if [ -n "${container}" ]; then
        docker rm -f "${container}" >/dev/null 2>&1 || true
    fi
    if [ -n "${volume}" ]; then
        docker volume rm "${volume}" >/dev/null 2>&1 || true
    fi
    exit "${rc}"
}
trap cleanup EXIT

info() { printf '%s: %s\n' "${SCRIPT_NAME}" "$*"; }
pass_() { printf '  [ ok ] %s\n' "$*"; }
fail_() {
    printf '  [FAIL] %s\n' "$*" >&2
    failures=$((failures + 1))
}

# Deterministic names so a killed CI job leaves nothing behind that a rerun
# cannot clean up.
container="proton-bridge-smoke-$$"
volume="proton-bridge-smoke-vol-$$"

info "image: ${IMAGE}"
docker volume create "${volume}" >/dev/null

info "starting the container in initialisation mode"
docker run -d \
    --name "${container}" \
    --network none \
    -e BRIDGE_MODE=init \
    -e BRIDGE_SERVICE_HOSTNAME=proton-bridge \
    -e BRIDGE_TLS_EXTRA_HOSTNAMES=proton-bridge.internal \
    -v "${volume}:/home/bridge" \
    "${IMAGE}" >/dev/null

# The keyring bootstrap generates a 4096-bit RSA key; give it room.
info "waiting for initialisation to finish"
deadline=$((SECONDS + 180))
ready=0
while ((SECONDS < deadline)); do
    if docker logs "${container}" 2>&1 | grep -q 'INITIALISATION MODE'; then
        ready=1
        break
    fi
    if ! docker ps --format '{{.Names}}' | grep -qx -- "${container}"; then
        break
    fi
    sleep 2
done

if ((ready == 0)); then
    fail_ "container did not reach initialisation mode"
    docker logs "${container}" 2>&1 | tail -n 40 >&2
    exit 1
fi
pass_ "initialisation mode reached"

info "running checks"

# --- identity --------------------------------------------------------------
uid="$(docker exec "${container}" id -u)"
if [ "${uid}" = "0" ]; then
    fail_ "container runs as root"
else
    pass_ "runs as uid ${uid} (not root)"
fi

# --- binary ----------------------------------------------------------------
version_line="$(docker exec "${container}" /opt/proton-bridge/bridge --version 2>/dev/null | head -n 1 || true)"
if [ -n "${version_line}" ]; then
    pass_ "bridge --version: ${version_line}"
    if [ -n "${EXPECT_VERSION}" ] && ! printf '%s' "${version_line}" | grep -qF "${EXPECT_VERSION}"; then
        fail_ "expected version ${EXPECT_VERSION} in '${version_line}'"
    fi
else
    fail_ "bridge --version produced no output"
fi

if docker exec "${container}" test -r /opt/proton-bridge/PROVENANCE.txt; then
    pass_ "provenance file present"
else
    fail_ "provenance file missing"
fi

# --- keyring ---------------------------------------------------------------
if docker exec "${container}" test -s /home/bridge/.password-store/.gpg-id; then
    pass_ "pass store initialised"
else
    fail_ "pass store was not initialised"
fi

if docker exec "${container}" bash -c 'printf smoke | pass insert -f -m smoke/test >/dev/null && pass show smoke/test >/dev/null && pass rm -f smoke/test >/dev/null'; then
    pass_ "keyring write/read/delete works"
else
    fail_ "keyring round-trip failed — Bridge would fall back to an unencrypted vault"
fi

# --- permissions -----------------------------------------------------------
mode="$(docker exec "${container}" stat -c '%a' /home/bridge/.gnupg 2>/dev/null || echo '?')"
if [ "${mode}" = "700" ]; then
    pass_ "/home/bridge/.gnupg is 0700"
else
    fail_ "/home/bridge/.gnupg has mode ${mode}, expected 700"
fi

# --- TLS certificate -------------------------------------------------------
if docker exec "${container}" test -s /home/bridge/tls/cert.pem; then
    pass_ "TLS certificate generated"
    sans="$(docker exec "${container}" openssl x509 -in /home/bridge/tls/cert.pem -noout -ext subjectAltName 2>/dev/null || true)"
    for expected in 'DNS:proton-bridge' 'DNS:localhost' 'DNS:proton-bridge.internal' 'IP Address:127.0.0.1'; do
        if printf '%s' "${sans}" | grep -qF "${expected}"; then
            pass_ "SAN present: ${expected}"
        else
            fail_ "SAN missing: ${expected} (got: ${sans//$'\n'/ })"
        fi
    done
    keymode="$(docker exec "${container}" stat -c '%a' /home/bridge/tls/key.pem)"
    if [ "${keymode}" = "600" ]; then
        pass_ "private key is 0600"
    else
        fail_ "private key has mode ${keymode}, expected 600"
    fi
else
    fail_ "no TLS certificate was generated"
fi

# --- healthcheck in init mode ---------------------------------------------
if docker exec "${container}" proton-bridge-healthcheck >/dev/null 2>&1; then
    pass_ "healthcheck reports OK in initialisation mode"
else
    fail_ "healthcheck failed in initialisation mode"
fi

# --- daemon mode without a vault ------------------------------------------
info "verifying that daemon mode refuses to start without a Proton login"
docker rm -f "${container}" >/dev/null 2>&1
out="$(docker run --rm --network none \
    -e BRIDGE_MODE=daemon \
    -v "${volume}:/home/bridge" \
    "${IMAGE}" 2>&1 || true)"
container=""

if printf '%s' "${out}" | grep -q 'never been initialised'; then
    pass_ "daemon mode fails fast with an actionable message"
else
    fail_ "daemon mode did not produce the expected error"
    printf '%s\n' "${out}" | tail -n 20 >&2
fi

printf '\n'
if ((failures == 0)); then
    info "smoke test passed"
    exit 0
fi
info "smoke test FAILED (${failures} check(s))"
exit 1
