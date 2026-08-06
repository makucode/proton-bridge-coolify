# AGENTS.md

Guidance for AI coding agents working in this repository. Humans: `README.md`
is the manual, this file is the contributor briefing.

## What this repository is

A self-built, headless Docker image for **Proton Mail Bridge**, deployed as a
standalone Coolify resource. Another Coolify resource (the agent **Snelf**)
reaches Proton Mail over plain IMAP/SMTP on the internal docker network. No
port is ever published on the VPS.

This is **operations code**. A mistake here does not produce a failing test —
it produces a mailbox that is unreachable, a Proton session that has to be
re-established by hand, or credentials in a place they must not be. Prefer a
loud failure over a clever recovery.

## Hard invariants — do not break these

1. **No `ports:` in any compose file.** IMAP/SMTP are docker-network-only.
   `expose:` is documentation, not a mapping.
2. **No Proton credentials anywhere except an interactive terminal.** No
   `PROTON_PASSWORD`, no 2FA variable, no login automation, not even
   "optional". `BRIDGE_MODE=init` exists precisely so the login stays manual.
3. **No `latest` tag**, not for the image, not for a base image. Rollback must
   be able to name an exact image.
4. **Never weaken TLS verification.** No `TLS_VERIFY=false`, no
   `NODE_TLS_REJECT_UNAUTHORIZED=0`, no `-k`, no `verify_mode=CERT_NONE`. The
   certificate story in `bin/bridge-cert-init.sh` exists so this is never
   necessary.
5. **The container never runs as root.** `USER bridge:bridge` (uid/gid 10143)
   is set in the Dockerfile and there is no privilege drop at runtime, because
   there are no privileges to drop.
6. **No restart loop inside the container.** If Bridge or a proxy dies, the
   container must exit non-zero so the orchestrator and the healthcheck see it.
7. **Version and hash move together.** Changing `BRIDGE_VERSION` without
   re-deriving `BRIDGE_DEB_SHA256` is a security regression. Use
   `scripts/bump-version.sh`, which verifies the OpenPGP signature first and
   only then writes the files.
8. **`keys/bridge_pubkey.gpg` is the only key material in git.** It is Proton's
   public release key. Anything else that looks like a credential does not
   belong in a commit.

## Layout

| Path | Runs where | Purpose |
|---|---|---|
| `Dockerfile` | build | multi-stage: verify artefact → extract → slim runtime |
| `build/fetch-bridge.sh` | build stage | download, GPG-verify, SHA-256-verify, extract |
| `entrypoint.sh` | container PID 1 payload | init/daemon modes, process supervision |
| `healthcheck.sh` | container | docker HEALTHCHECK |
| `bin/*.sh` | container | installed to `/usr/local/bin` via symlinks |
| `bin/common.sh` | container | sourced by everything; defaults + helpers |
| `scripts/*.sh` | docker host | backup, restore, version bump, smoke test |
| `compose*.yaml` | Coolify / local | two networking variants, see README |

`bin/common.sh` is the single source of truth for defaults, paths and the
TCP-probing helpers. Add a shared default there, not in three scripts.

## Shell conventions

* **bash 5, never POSIX sh.** `.shellcheckrc` sets `shell=bash`. We rely on
  `/dev/tcp`, `wait -n -p`, named file descriptors and `${var,,}`.
* Every script starts with `set -Eeuo pipefail`.
* Quote everything. `mktemp` for temp files, registered in `_COMMON_TMPFILES`
  and cleaned via a trap.
* **No bare `|| true`.** If a failure is genuinely acceptable, write it as an
  explicit branch with a comment saying why (see the greeting write in
  `tcp_greeting`).
* Secrets go through environment variables or stdin, **never** through
  command-line arguments — `/proc/<pid>/cmdline` is readable by every process
  in the container.
* **LF line endings, always.** `.gitattributes` enforces this. A CRLF shebang
  fails inside the container with "No such file or directory". If you add a
  file type, make sure it is covered there.
* Two traps that bit us before, do not reintroduce them:
  * `exec {fd}<>file 2>/dev/null` applies the `2>/dev/null` to the **whole
    shell, permanently**. Group it: `{ exec {fd}<>file; } 2>/dev/null`.
  * `head` in a pipeline under `pipefail` can produce a non-zero exit via
    SIGPIPE. Assign with an explicit `|| var=''` and gate on emptiness.

## Before you claim something works

```bash
make lint          # shellcheck --severity=style, hadolint, compose config
make build
make smoke-test    # starts the image, no Proton account needed, no secrets
```

`make lint` must be clean at `--severity=style`. If a ShellCheck finding is
genuinely wrong, add a targeted `# shellcheck disable=SCxxxx` **with a comment
explaining why** — never a file-wide disable.

`scripts/smoke-test.sh` is the closest thing to an integration test: it checks
non-root, binary version, keyring round-trip, file modes, certificate SANs, the
healthcheck in init mode, and that daemon mode refuses to start without a
vault. Extend it when you add behaviour that can be verified without a Proton
account.

## Verifying Proton facts

Every claim about Bridge in `README.md` section 1 was checked against the
source at tag `v3.25.0`, not against documentation or blog posts. If you need
to re-check or update something:

```bash
git clone --depth 1 --branch v3.25.0 https://github.com/ProtonMail/proton-bridge
```

Load-bearing locations in that tree:

| Question | File |
|---|---|
| CLI flags, `--version` early return | `internal/app/app.go` |
| what `--cli` / `--noninteractive` do | `internal/app/frontend.go` |
| interactive CLI commands | `internal/frontend/cli/` |
| default ports, STARTTLS vs SSL, auto-update default | `internal/vault/types_settings.go` |
| config/data/cache paths | `internal/locations/` |
| keychain backends and the usability probe | `pkg/keychain/helper_linux.go` |
| **the TLS template (no DNS SAN)** | `internal/certs/tls.go` |
| custom-certificate fallback behaviour | `internal/vault/certs.go` |
| stdout vs file logging | `internal/logging/logging.go` |

**Do not "fix" a documented fact from memory.** If a version bump changes one
of these, re-read the source, update README section 1, and say what changed.

## Things that look like bugs but are not

* `bridge-cert-show` reads the certificate **off the wire**, not from disk.
  That is deliberate: Bridge silently falls back to its built-in certificate
  when it cannot read the imported files, and only the wire shows that.
* `check-mail-login` evaluates the IMAP/SMTP tagged response **before**
  openssl's exit code. `-verify_return_error` aborts the handshake on any
  certificate problem, so application data implies verification succeeded —
  while openssl 3.x exits non-zero on an ordinary close without `close_notify`.
* The healthcheck reports OK in init mode. Bridge is supposed to be down there.
* A required process exiting with code **0** is still a container failure. It
  had no business exiting.

## Known-unverified areas

* The Docker build and a real Coolify deployment were never executed by the
  original author (no Docker available). Treat the first `make build` as a
  test, not a formality.
* `BRIDGE_INSTALL_METHOD=source` (non-amd64) is experimental and untested.
* Whether Coolify preserves the compose network alias depends on the Coolify
  version. README section 4, step 15 has the verification command and fallback.

## Commit style

Imperative subject, one concern per commit. When you change a pinned version or
hash, say which artefact and that the signature was verified. When you change
behaviour that the README documents, update the README in the same commit —
this repository's documentation is part of the deliverable, not an afterthought.
