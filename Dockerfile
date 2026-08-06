# syntax=docker/dockerfile:1.7
#
# Proton Mail Bridge — headless container image for Coolify.
#
# Verified against Proton Mail Bridge v3.25.0 (tag v3.25.0, released 2026-06-01)
# and the official GitHub release assets. See README.md, section
# "Verified Proton Bridge facts", for the evidence behind every choice here.
#
# BuildKit is required (syntax directive, COPY --chmod, stage selection by
# build arg). It is the default in Docker 23+ and in current Coolify.

# Base images are pinned to a Debian release codename, never to :latest.
# For a fully reproducible build, override BASE_IMAGE with a digest, e.g.
#   --build-arg BASE_IMAGE=debian@sha256:<digest>
ARG BASE_IMAGE=debian:trixie-slim
ARG GO_IMAGE=golang:1.26-trixie

# "deb"    -> install the official, GPG-signed Proton Debian package (default,
#             amd64 only, this is what Proton actually publishes and tests)
# "source" -> build from the official Proton source tag (EXPERIMENTAL, see README)
ARG BRIDGE_INSTALL_METHOD=deb


###############################################################################
# Stage bridge-deb — official Proton artefact (default path)
###############################################################################
FROM ${BASE_IMAGE} AS bridge-deb

ARG BRIDGE_VERSION=3.25.0
ARG BRIDGE_DEB_REVISION=1
# sha256 of protonmail-bridge_3.25.0-1_amd64.deb from the official GitHub release.
ARG BRIDGE_DEB_SHA256=6b0318f4f425ef1a19b63e2bd589bc1036d95f073cb9ac26b42c0fc63a8bc275
# Fingerprint of "Proton Technologies AG (ProtonMail Bridge developers)
# <bridge@protonmail.ch>", the key that signs the Linux release artefacts.
ARG BRIDGE_SIGNING_KEY_FPR=D51E64D3E63EDC3EEF7864CEE2C75D68E6234B07
ARG TARGETARCH

SHELL ["/bin/bash", "-Eeuo", "pipefail", "-c"]

RUN apt-get update \
    && apt-get install -y --no-install-recommends \
        ca-certificates \
        curl \
        gnupg \
        gpgv \
    && rm -rf /var/lib/apt/lists/*

# Proton publishes exactly one Linux package architecture: amd64. There is no
# official arm64/armhf .deb or .rpm. Failing loudly here beats silently
# producing a broken image.
# TARGETARCH is only populated by BuildKit; fall back to the image's own
# architecture so the check is still meaningful without it.
RUN arch="${TARGETARCH:-}"; \
    if [ -z "${arch}" ]; then arch="$(dpkg --print-architecture)"; fi; \
    if [ "${arch}" != "amd64" ]; then \
        echo "ERROR: Proton publishes no official Linux package for architecture '${arch}'." >&2; \
        echo "       Build on amd64, or opt into the experimental source build with" >&2; \
        echo "       --build-arg BRIDGE_INSTALL_METHOD=source (see README.md)." >&2; \
        exit 1; \
    fi

COPY keys/bridge_pubkey.gpg /tmp/bridge_pubkey.asc
COPY build/fetch-bridge.sh /tmp/fetch-bridge.sh

ENV BRIDGE_VERSION=${BRIDGE_VERSION} \
    BRIDGE_DEB_REVISION=${BRIDGE_DEB_REVISION} \
    BRIDGE_DEB_SHA256=${BRIDGE_DEB_SHA256} \
    BRIDGE_SIGNING_KEY_FPR=${BRIDGE_SIGNING_KEY_FPR} \
    BRIDGE_DEB_ARCH=amd64 \
    BRIDGE_PUBKEY_PATH=/tmp/bridge_pubkey.asc \
    OUT_DIR=/out

RUN chmod 0755 /tmp/fetch-bridge.sh && /tmp/fetch-bridge.sh


###############################################################################
# Stage bridge-source — EXPERIMENTAL build from official Proton sources
#
# Opt in with --build-arg BRIDGE_INSTALL_METHOD=source. This path exists so
# non-amd64 hosts are not a dead end. It has NOT been validated by the author of
# this repository; treat it as unsupported until you have run the smoke test on
# your own hardware. The .deb path above is the supported one.
###############################################################################
FROM ${GO_IMAGE} AS bridge-source

ARG BRIDGE_VERSION=3.25.0

SHELL ["/bin/bash", "-Eeuo", "pipefail", "-c"]

RUN apt-get update \
    && apt-get install -y --no-install-recommends \
        ca-certificates \
        git \
        libcbor-dev \
        libfido2-dev \
        libsecret-1-dev \
        libssl-dev \
        pkg-config \
    && rm -rf /var/lib/apt/lists/*

WORKDIR /src
RUN git clone --depth 1 --branch "v${BRIDGE_VERSION}" \
        https://github.com/ProtonMail/proton-bridge.git .

# internal/bridge/credits.go is generated, not committed. The upstream Makefile
# target "gofiles" runs exactly this.
RUN cd utils && ./credits.sh bridge

# Linker flags mirror the upstream Makefile's Linux branch
# (LIBFIDO2_LDFLAGS + the constants injected via GO_LDFLAGS).
RUN mkdir -p /out \
    && CGO_ENABLED=1 CGO_LDFLAGS="-lfido2 -lcbor -lssl -lcrypto" \
       go build -trimpath \
         -ldflags "-X github.com/ProtonMail/proton-bridge/v3/internal/constants.Version=${BRIDGE_VERSION} \
                   -X github.com/ProtonMail/proton-bridge/v3/internal/constants.Tag=v${BRIDGE_VERSION} \
                   -X 'github.com/ProtonMail/proton-bridge/v3/internal/constants.FullAppName=Proton Mail Bridge' \
                   -X github.com/ProtonMail/proton-bridge/v3/internal/constants.BuildEnv=container" \
         -o /out/bridge ./cmd/Desktop-Bridge/ \
    && printf 'source          = official Proton git tag v%s\nbuild           = EXPERIMENTAL container source build\n' \
         "${BRIDGE_VERSION}" > /out/PROVENANCE.txt


###############################################################################
# Stage bridge-bin — selects one of the two stages above.
# BuildKit only materialises the stage that is actually referenced.
###############################################################################
# hadolint ignore=DL3006
FROM bridge-${BRIDGE_INSTALL_METHOD} AS bridge-bin


###############################################################################
# Stage runtime
###############################################################################
FROM ${BASE_IMAGE} AS runtime

ARG BRIDGE_VERSION=3.25.0
ARG IMAGE_REVISION=1
ARG BRIDGE_UID=10143
ARG BRIDGE_GID=10143

LABEL org.opencontainers.image.title="proton-bridge-coolify" \
      org.opencontainers.image.description="Headless Proton Mail Bridge with internal IMAP/SMTP TCP proxies" \
      org.opencontainers.image.version="${BRIDGE_VERSION}-${IMAGE_REVISION}" \
      org.opencontainers.image.licenses="GPL-3.0-only" \
      org.opencontainers.image.source="https://github.com/ProtonMail/proton-bridge"

SHELL ["/bin/bash", "-Eeuo", "pipefail", "-c"]

# Runtime dependencies, derived from the ELF DT_NEEDED entries of the shipped
# "bridge" binary (libfido2.so.1, libresolv.so.2, libsecret-1.so.0,
# libgobject-2.0.so.0, libglib-2.0.so.0, libpthread, libdl, libc) plus the
# tooling this image needs:
#   libsecret-1-0    -> DT_NEEDED; also pulls libglib2.0-0t64/libgobject
#   libfido2-1       -> DT_NEEDED (Bridge links libfido2 for FIDO2 2FA)
#   pass + gnupg     -> the only unattended-capable keychain backend on Linux;
#                       "pass" Depends on gnupg and tree, and Bridge's helper
#                       calls `pass ls` during its usability probe
#   socat            -> internal loopback -> docker-network TCP proxies
#   tini             -> PID 1, reaps zombies, forwards signals
#   openssl          -> STARTTLS diagnostics and certificate generation/export
#   netcat-openbsd   -> documented connectivity checks from inside the container
#   procps           -> pgrep, used by the healthcheck
#   ca-certificates  -> Bridge talks to the Proton API over TLS
RUN apt-get update \
    && apt-get install -y --no-install-recommends \
        ca-certificates \
        gnupg \
        libfido2-1 \
        libsecret-1-0 \
        netcat-openbsd \
        openssl \
        pass \
        procps \
        socat \
        tini \
        tree \
    && rm -rf /var/lib/apt/lists/*

# Fixed UID/GID so a persisted volume keeps working across image rebuilds.
RUN groupadd --gid "${BRIDGE_GID}" bridge \
    && useradd --uid "${BRIDGE_UID}" --gid "${BRIDGE_GID}" \
        --home-dir /home/bridge --create-home --shell /bin/bash bridge \
    && chmod 0700 /home/bridge

COPY --from=bridge-bin --chown=root:root --chmod=0755 /out/bridge /opt/proton-bridge/bridge
COPY --from=bridge-bin --chown=root:root --chmod=0644 /out/PROVENANCE.txt /opt/proton-bridge/PROVENANCE.txt

# Fail the build, not the deployment, if a shared library is missing. `--version`
# returns before Bridge touches any location or keychain (verified in
# internal/app/app.go), so this writes nothing and needs no state.
RUN /opt/proton-bridge/bridge --version

COPY --chown=root:root --chmod=0755 entrypoint.sh   /usr/local/lib/proton-bridge/entrypoint.sh
COPY --chown=root:root --chmod=0755 healthcheck.sh  /usr/local/lib/proton-bridge/healthcheck.sh
COPY --chown=root:root --chmod=0755 bin/            /usr/local/lib/proton-bridge/

RUN chmod 0755 /usr/local/lib/proton-bridge/*.sh \
    && ln -s /usr/local/lib/proton-bridge/entrypoint.sh      /usr/local/bin/proton-bridge-entrypoint \
    && ln -s /usr/local/lib/proton-bridge/healthcheck.sh     /usr/local/bin/proton-bridge-healthcheck \
    && ln -s /usr/local/lib/proton-bridge/bridge-cli.sh      /usr/local/bin/bridge-cli \
    && ln -s /usr/local/lib/proton-bridge/bridge-cli.sh      /usr/local/bin/protonmail-bridge \
    && ln -s /usr/local/lib/proton-bridge/bridge-cert-init.sh /usr/local/bin/bridge-cert-init \
    && ln -s /usr/local/lib/proton-bridge/bridge-cert-show.sh /usr/local/bin/bridge-cert-show \
    && ln -s /usr/local/lib/proton-bridge/bridge-doctor.sh   /usr/local/bin/bridge-doctor \
    && ln -s /usr/local/lib/proton-bridge/bridge-logs.sh     /usr/local/bin/bridge-logs \
    && ln -s /usr/local/lib/proton-bridge/check-mail-login.sh /usr/local/bin/check-mail-login

ENV BRIDGE_HOME=/home/bridge \
    BRIDGE_BIN=/opt/proton-bridge/bridge \
    HOME=/home/bridge \
    XDG_CONFIG_HOME=/home/bridge/.config \
    XDG_DATA_HOME=/home/bridge/.local/share \
    XDG_CACHE_HOME=/home/bridge/.cache \
    GNUPGHOME=/home/bridge/.gnupg \
    PASSWORD_STORE_DIR=/home/bridge/.password-store \
    BRIDGE_MODE=daemon \
    BRIDGE_LOG_LEVEL=info \
    BRIDGE_IMAP_PORT=1143 \
    BRIDGE_SMTP_PORT=1025 \
    PROXY_IMAP_PORT=2143 \
    PROXY_SMTP_PORT=2025 \
    BRIDGE_SERVICE_HOSTNAME=proton-bridge \
    LANG=C.UTF-8

# Documentation only. These are NOT published to the host; compose has no
# "ports:" mapping, so they are reachable on the docker network exclusively.
EXPOSE 2143/tcp 2025/tcp

VOLUME ["/home/bridge"]

USER bridge:bridge
WORKDIR /home/bridge

# No secrets are baked into any layer: the image contains the Proton public
# release key (public by definition) and nothing else credential-like.

HEALTHCHECK --interval=30s --timeout=15s --start-period=180s --retries=3 \
    CMD ["/usr/local/bin/proton-bridge-healthcheck"]

ENTRYPOINT ["/usr/bin/tini", "-g", "--", "/usr/local/bin/proton-bridge-entrypoint"]
CMD []
