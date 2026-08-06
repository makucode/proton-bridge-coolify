# proton-bridge-coolify

Selbst gebautes, headless Docker-Image für **Proton Mail Bridge**, ausgelegt als
eigenständige Coolify-Resource. Andere Container – hier: der Agent **Snelf** –
erreichen Proton Mail über normales IMAP und SMTP im internen Docker-Netz.
Am VPS wird **kein** Port veröffentlicht.

Diese README setzt keinerlei Projektkontext voraus.

---

## Inhalt

1. [Verifizierte Proton-Bridge-Eigenschaften](#1-verifizierte-proton-bridge-eigenschaften)
2. [Architektur und Entscheidungen](#2-architektur-und-entscheidungen)
3. [Verzeichnisbaum](#3-verzeichnisbaum)
4. [Coolify-Ersteinrichtung Schritt für Schritt](#4-coolify-ersteinrichtung-schritt-für-schritt)
5. [Snelf anbinden](#5-snelf-anbinden)
6. [TLS-Zertifikat](#6-tls-zertifikat)
7. [Updates](#7-updates)
8. [Backup, Restore, Rollback](#8-backup-restore-rollback)
9. [Betrieb, Logging, Diagnose](#9-betrieb-logging-diagnose)
10. [Bekannte Einschränkungen und Restrisiken](#10-bekannte-einschränkungen-und-restrisiken)
11. [Referenz: Environment-Variablen](#11-referenz-environment-variablen)

---

## 1. Verifizierte Proton-Bridge-Eigenschaften

Alles in diesem Abschnitt wurde am **6. August 2026** gegen das offizielle
Proton-Repository (`github.com/ProtonMail/proton-bridge`) und die offiziellen
Release-Artefakte geprüft – nicht aus Blogposts oder Community-Images
übernommen. Wo etwas nicht belastbar feststellbar war, steht das ausdrücklich
dabei.

### Version und Artefakte

| Punkt | Befund |
|---|---|
| Aktuelle stabile Version | **v3.25.0** („Bridge Oberbaum"), veröffentlicht 2026-06-01 |
| Offizielle Linux-Pakete | `protonmail-bridge_3.25.0-1_amd64.deb`, `protonmail-bridge-3.25.0-1.x86_64.rpm`, `PKGBUILD` |
| Architekturen | **ausschließlich amd64/x86_64.** Es gibt kein offizielles arm64-Paket. |
| Signaturen | Jedes Artefakt hat eine detached OpenPGP-Signatur `<datei>.sig` |
| Signierschlüssel | `D51E64D3E63EDC3EEF7864CEE2C75D68E6234B07` – „Proton Technologies AG (ProtonMail Bridge developers) `<bridge@protonmail.ch>`" |
| SHA-256 des DEB | `6b0318f4f425ef1a19b63e2bd589bc1036d95f073cb9ac26b42c0fc63a8bc275` |

Signatur wurde geprüft, nicht angenommen:

```
gpgv: Good signature from "Proton Technologies AG (ProtonMail Bridge developers) <bridge@protonmail.ch>"
[GNUPG:] VALIDSIG D51E64D3E63EDC3EEF7864CEE2C75D68E6234B07 ...
```

### Inhalt des offiziellen DEB

```
/usr/bin/protonmail-bridge                  -> Symlink auf proton-bridge
/usr/lib/protonmail/bridge/proton-bridge    13,6 MB  Launcher (führt Updates aus)
/usr/lib/protonmail/bridge/bridge           46,1 MB  die Bridge-Anwendung selbst
/usr/lib/protonmail/bridge/bridge-gui       28,6 MB  Qt-GUI
+ ca. 200 MB Qt-Bibliotheken
```

Die dynamischen Abhängigkeiten von `bridge` (aus dem ELF-Header ausgelesen):

```
libfido2.so.1  libresolv.so.2  libsecret-1.so.0
libgobject-2.0.so.0  libglib-2.0.so.0  libpthread.so.0  libdl.so.2  libc.so.6
```

**Kein Qt.** Erforderliche glibc-Symbolversionen: maximal `GLIBC_2.28`.

### CLI-Parameter (aus `internal/app/app.go`, v3.25.0)

| Flag | Kurz | Bedeutung |
|---|---|---|
| `--cli` | `-c` | interaktive Kommandozeile starten |
| `--noninteractive` | `-n` | headless, ohne jedes Frontend |
| `--grpc` | `-g` | gRPC-Dienst für die GUI |
| `--log-level` | `-l` | `panic\|fatal\|error\|warn\|info\|debug` |
| `--log-imap`, `--log-smtp` | | Protokoll-Mitschnitt (nicht im Produktivbetrieb) |
| `--version` | `-v` | Version ausgeben |
| `--no-window`, `--launcher`, `--parent-pid`, `--session-id` | | versteckt, für den Launcher |

Ohne eines von `--cli`, `--grpc`, `--noninteractive` bricht Bridge mit
`no frontend specified` ab.

### Interne Ports

Aus `internal/vault/types_settings.go`:

```go
imapPort := ports.FindFreePortFrom(1143)
smtpPort := ports.FindFreePortFrom(1025, imapPort)
IMAPSSL:  false,
SMTPSSL:  false,
```

* Standard: **IMAP 1143**, **SMTP 1025**, gebunden an **127.0.0.1**
  (`internal/constants`: `Host = "127.0.0.1"`).
* **STARTTLS ist der Default**, nicht implizites TLS.
* Die Ports werden bei der ersten Vault-Erstellung ermittelt und danach **im
  verschlüsselten Vault gespeichert**. In einem frischen Container ist nichts
  anderes auf 1143/1025 → es werden zuverlässig 1143/1025. Es gibt **kein**
  offizielles CLI-Flag und keine Konfigurationsdatei, um die Ports vorab
  festzulegen; sie lassen sich nur nachträglich per `change imap-port` /
  `change smtp-port` in der Bridge-CLI ändern.
  → Deshalb sind die Ports hier über `BRIDGE_IMAP_PORT`/`BRIDGE_SMTP_PORT`
  konfigurierbar, und der Entrypoint gibt bei Abweichung die tatsächlich
  belegten Ports aus `/proc/net/tcp` aus.

### Keyring-Backends

Aus `pkg/keychain/helper_linux.go`:

| Backend | Konstante | Voraussetzung |
|---|---|---|
| Secret Service über D-Bus | `secret-service-dbus` | Session-Bus |
| Secret Service über libsecret | `secret-service` | `gnome-keyring` im PATH |
| **pass** | `pass-app` | `pass` im PATH |

Ist `pass` verfügbar, wird es zum Default-Backend. Bridge prüft jedes Backend
mit einem echten Schreib-/Lese-/Löschzyklus (`isUsable`). Ohne funktionierendes
Backend läuft Bridge weiter, aber mit **unverschlüsseltem Vault**
(`ErrVaultInsecure`) – deshalb prüft dieses Image den Keyring beim Start selbst
und bricht bei Fehlern ab.

Die gewählte Backend-Auswahl landet in `keychain.json` im Config-Verzeichnis.

### Speicherorte (aus `internal/locations`, `constants.ConfigName = "bridge-v3"`)

| Zweck | Pfad (Linux) |
|---|---|
| Vault (`vault.enc`), `keychain.json`, `imap-sync/`, `cache/` | `~/.config/protonmail/bridge-v3/` |
| Gluon (lokale Mail-Datenbank + Message-Cache) | `~/.local/share/protonmail/bridge-v3/gluon/` |
| Logs | `~/.local/share/protonmail/bridge-v3/logs/` |
| heruntergeladene Updates | `~/.local/share/protonmail/bridge-v3/updates/` |
| Locks, Unleash-Cache, Observability-Cache | `~/.cache/protonmail/bridge-v3/` |
| pass-Store (Vault-Schlüssel) | `~/.password-store/` |
| GPG-Schlüssel | `~/.gnupg/` |

Alle Verzeichnisse werden von Bridge mit `0700` angelegt. XDG-Variablen werden
respektiert (`XDG_CONFIG_HOME`, `XDG_DATA_HOME`, `XDG_CACHE_HOME`).

**Konsequenz:** ein einziges Volume auf `$HOME` deckt alles ab.

### Headless-Verhalten

`internal/app/frontend.go`:

```go
case c.Bool(flagNonInteractive):
    <-quitCh
    return nil
```

Bridge blockiert im Headless-Modus einfach. Wichtig und im gesamten Quellcode
verifiziert: **es gibt keinen einzigen `signal.Notify`-Aufruf.** Bridge
installiert also keinen SIGTERM-Handler; ein SIGTERM beendet den Prozess über
die Go-Standardbehandlung, ohne geordnetes Herunterfahren. Siehe
[Restrisiken](#10-bekannte-einschränkungen-und-restrisiken).

### Automatische Updates

* Vault-Default: `AutoUpdate: true`.
* Abschaltbar **offiziell über die CLI**: `updates` → `autoupdates` → `disable`
  (`internal/frontend/cli/updates.go`, `SetAutoUpdate(false)`, persistiert im
  Vault). Also: in der Bridge-CLI `updates autoupdates disable` eingeben.
* Zusätzlich strukturell abgesichert: Updates werden nach
  `~/.local/share/.../updates/<version>/` installiert und **vom Launcher**
  (`proton-bridge`) ausgeführt. Dieses Image installiert den Launcher gar nicht
  und startet direkt `bridge`. Selbst ein heruntergeladenes Update kann damit
  nicht zur Ausführung kommen.

### TLS-Zertifikat

`internal/certs/tls.go`, `NewTLSTemplate()`:

```go
Subject: CN = "127.0.0.1", O = "Proton AG"
IPAddresses: []net.IP{net.ParseIP("127.0.0.1")}
IsCA: true, NotAfter: +20 Jahre
```

**Das eingebaute Zertifikat hat keinen einzigen DNS-SAN.** Ein Client, der
`proton-bridge:2143` anspricht und korrekt verifiziert, scheitert an der
Hostname-Prüfung – auch wenn er das Zertifikat als CA vertraut. Das ist der
Grund für die Zertifikatslösung in [Abschnitt 6](#6-tls-zertifikat).

Bridge unterstützt offiziell eigene Zertifikate: `cert import` (Pfade werden im
Vault gespeichert), `cert export` (schreibt `cert.pem` und `key.pem` mit `0600`
in ein anzugebendes Verzeichnis).

### Logging

`internal/logging/logging.go`: der vollständige Log geht in rotierende Dateien,
**nur `warn`/`error`/`fatal`/`panic` gehen zusätzlich nach stdout**. `docker
logs` zeigt daher die Meldungen dieses Images plus Bridge-Warnungen und
-Fehler; der Detail-Log liegt in der Datei (`bridge-logs`).

---

## 2. Architektur und Entscheidungen

```text
Coolify-Server
│
├── Resource: proton-bridge  (diese Repository)
│   │
│   ├── Container (User bridge, uid/gid 10143, niemals root)
│   │   ├── tini (PID 1)
│   │   │   └── entrypoint.sh
│   │   │        ├── bridge --noninteractive        127.0.0.1:1143 / :1025
│   │   │        ├── socat  0.0.0.0:2143 -> 127.0.0.1:1143
│   │   │        └── socat  0.0.0.0:2025 -> 127.0.0.1:1025
│   │   │
│   │   └── Volume proton-bridge-data -> /home/bridge
│   │        ├── .config/protonmail/bridge-v3/   Vault, keychain.json
│   │        ├── .local/share/protonmail/bridge-v3/  Gluon-DB, Logs
│   │        ├── .cache/protonmail/bridge-v3/    Locks, Caches
│   │        ├── .gnupg/                         GPG-Schlüssel
│   │        ├── .password-store/                pass-Store (Vault-Key)
│   │        └── tls/                            eigenes Server-Zertifikat
│   │
│   └── keine ports:, kein Host-Binding
│
├── Docker-Netzwerk "coolify"   (Alias: proton-bridge)
│
└── Resource: snelf-agent
     ├── IMAP -> proton-bridge:2143  (STARTTLS)
     └── SMTP -> proton-bridge:2025  (STARTTLS)
```

### Entscheidung 1: offizielles DEB statt Source-Build

Verwendet wird das offizielle, signierte DEB – aber es wird **nicht
installiert**. Ein Builder-Stage verifiziert Signatur und SHA-256 und extrahiert
genau eine Datei: `usr/lib/protonmail/bridge/bridge`.

*Begründung:* Das DEB ist das Artefakt, das Proton baut, signiert und testet.
Ein Source-Build müsste Go-Toolchain, `libsecret-dev`, `libfido2-dev`,
`libcbor-dev`, `libssl-dev` und einen generierten `credits.go` reproduzieren und
liefert am Ende dasselbe Binary – mit mehr Angriffsfläche und ohne Signatur.
Das Extrahieren statt Installieren spart ~200 MB Qt und, wichtiger, lässt den
**Launcher weg**, der Self-Updates ausführen würde.

Für Nicht-amd64 gibt es einen ausdrücklich als **experimentell** markierten
Source-Stage (`--build-arg BRIDGE_INSTALL_METHOD=source`). Proton veröffentlicht
kein arm64-Paket; auf amd64 bricht der Build bei falscher Architektur mit einer
klaren Meldung ab, statt still etwas Kaputtes zu bauen.

### Entscheidung 2: ein einziges Home-Volume

Bridges Zustand verteilt sich über `~/.config`, `~/.local/share` und `~/.cache`,
dazu kommen `~/.gnupg` und `~/.password-store`. Diese Teile sind
**kryptografisch voneinander abhängig**: der pass-Store enthält den
Vault-Schlüssel, der GPG-Schlüssel entschlüsselt den pass-Store, der Vault
verweist auf den Gluon-Pfad.

Mehrere Volumes würden bedeuten, dass ein Teil-Restore oder ein vergessenes
Volume einen unlesbaren Vault hinterlässt – ohne dass das sofort auffällt. Ein
Volume auf `/home/bridge` macht diesen Fehler unmöglich.

Auch `~/.cache` gehört dazu: dort liegt der Single-Instance-Lock, und ein
Neuaufbau der Caches kostet bei großen Postfächern spürbar Zeit.

### Entscheidung 3: socat als Proxy, andere Ports nach außen

Bridge lauscht nur auf Loopback. `socat` reicht dafür vollständig aus: reine
TCP-Weiterleitung, wartete Debian-Paketierung, `fork` pro Verbindung,
`max-children` als Begrenzung, sauberes Verhalten bei SIGTERM. Ein
TLS-terminierender Proxy wäre die Alternative gewesen – er müsste aber
STARTTLS-Verhandlung für IMAP und SMTP nachbauen und würde die Ende-zu-Ende-TLS
zwischen Snelf und Bridge aufbrechen. Das ist die schlechtere Lösung.

Die Ports nach außen (**2143/2025**) unterscheiden sich bewusst von den
Loopback-Ports (**1143/1025**). Dadurch ist in Logs, Fehlermeldungen und
Client-Konfigurationen immer eindeutig, welche Ebene gemeint ist.

### Entscheidung 4: Prozessverwaltung mit tini + Shell-Supervisor

`tini -g` ist PID 1 (Zombie-Reaping, Signalweiterleitung an die Prozessgruppe).
Der Entrypoint startet Bridge, wartet auf beide Loopback-Listener, startet die
Proxys, wartet auf deren Listener, und geht dann in `wait -n -p`. Stirbt einer
der drei erforderlichen Prozesse, wird der Rest beendet und der Container endet
**mit Exit-Code ungleich 0** – auch wenn der Prozess selbst sauber mit 0
beendet wurde, denn er hätte gar nicht enden dürfen. Es gibt bewusst **keine
Restart-Schleife im Container**: das würde eine abstürzende Bridge vor Coolify
und vor dem Healthcheck verstecken.

### Entscheidung 5: eigenes Server-Zertifikat statt abgeschalteter Prüfung

Siehe [Abschnitt 6](#6-tls-zertifikat). Kurz: Bridges eingebautes Zertifikat
kann von einem Container, der `proton-bridge:2143` anspricht, nicht korrekt
verifiziert werden. Statt die Prüfung abzuschalten, bekommt Bridge über den
offiziellen Befehl `cert import` ein Zertifikat, das den Servicenamen führt.

---

## 3. Verzeichnisbaum

```text
proton-bridge-coolify/
├── Dockerfile                              Multi-Stage-Build, Signaturprüfung
├── compose.yaml                            Standard: externes Netz + Alias
├── compose.coolify-managed-network.yaml    Variante ohne eigenes Netz
├── entrypoint.sh                           init-/daemon-Modus, Supervisor
├── healthcheck.sh                          Container-Healthcheck
├── Makefile                                build, lint, test, run, backup, ...
├── README.md                               diese Datei
├── .env.example                            alle Variablen, keine Secrets
├── AGENTS.md                               Briefing für Mitwirkende und Agenten
├── .dockerignore
├── .gitignore
├── .gitattributes                          erzwingt LF (CRLF bricht Shebangs)
├── .shellcheckrc                           bash 5, nicht POSIX sh
├── .hadolint.yaml                          begründete Ausnahmen
│
├── keys/
│   └── bridge_pubkey.gpg                   offizieller Proton-Release-Key
│
├── build/
│   └── fetch-bridge.sh                     Download + GPG + SHA-256 + Extraktion
│
├── bin/                                    Skripte im Image (/usr/local/bin)
│   ├── common.sh                           gemeinsame Funktionen und Defaults
│   ├── bridge-cli.sh                       interaktive Bridge-CLI
│   ├── bridge-cert-init.sh                 Server-Zertifikat erzeugen
│   ├── bridge-cert-show.sh                 tatsächlich serviertes Zertifikat
│   ├── bridge-doctor.sh                    Diagnose, read-only
│   ├── bridge-logs.sh                      Bridge-eigener Logfile
│   └── check-mail-login.sh                 Ende-zu-Ende IMAP-/SMTP-Login
│
├── scripts/                                Skripte für den Host
│   ├── backup.sh                           konsistentes, verschlüsseltes Backup
│   ├── restore.sh                          Restore auf gleichem/neuem Server
│   ├── bump-version.sh                     neue Bridge-Version pinnen
│   └── smoke-test.sh                       Starttest ohne Proton-Login
│
├── examples/
│   └── snelf.env.example                   Beispielkonfiguration für Snelf
│
└── .github/workflows/
    └── ci.yml                              Lint, Build, Smoke-Test, Publish
```

---

## 4. Coolify-Ersteinrichtung Schritt für Schritt

### Schritt 1 – Repository anlegen

```bash
cd proton-bridge-coolify
git init
git branch -M main
git remote add origin git@github.com:<dein-account>/proton-bridge-coolify.git
```

### Schritt 2 – Dateien committen

```bash
git add .
git status            # muss .env NICHT enthalten
git commit -m "Proton Mail Bridge 3.25.0 als Coolify-Resource"
git push -u origin main
```

Prüfen, dass nichts Sensibles mitgeht:

```bash
git ls-files | grep -E '\.(env|pem|key)$'    # muss leer sein
```

### Schritt 3 – Neue Coolify-Resource anlegen

In Coolify: **Project → Environment → + New → Application → Private/Public
Repository** → Repository auswählen, Branch `main`.

### Schritt 4 – Compose-Deployment auswählen

**Build Pack: `Docker Compose`**
**Docker Compose Location: `/compose.yaml`**
**Base Directory: `/`**

Coolify liest damit `compose.yaml` und baut das Image aus dem `build:`-Block.

### Schritt 5 – Build-Argumente und Environment-Variablen setzen

**Configuration → Environment Variables.** Die Build-relevanten Variablen
müssen als *Build Variable* markiert werden (Schalter neben dem Eintrag),
damit Coolify sie an `docker build` weitergibt.

| Variable | Wert | Build Variable? |
|---|---|---|
| `BRIDGE_VERSION` | `3.25.0` | ja |
| `BRIDGE_DEB_REVISION` | `1` | ja |
| `BRIDGE_DEB_SHA256` | `6b0318f4f425ef1a19b63e2bd589bc1036d95f073cb9ac26b42c0fc63a8bc275` | ja |
| `BRIDGE_SIGNING_KEY_FPR` | `D51E64D3E63EDC3EEF7864CEE2C75D68E6234B07` | ja |
| `IMAGE_REVISION` | `1` | ja |
| `BRIDGE_MODE` | **`init`** (zunächst!) | nein |
| `BRIDGE_SERVICE_HOSTNAME` | `proton-bridge` | nein |
| `COOLIFY_NETWORK_NAME` | `coolify` | nein |
| `PROXY_IMAP_PORT` | `2143` | nein |
| `PROXY_SMTP_PORT` | `2025` | nein |

Alle Werte haben Defaults im Dockerfile; setzen ist trotzdem sinnvoll, damit
Änderungen später sichtbar an einer Stelle liegen.

**Es gibt keine Variable für Proton-Passwort oder 2FA. Lege auch keine an.**

### Schritt 6 – Persistente Volumes prüfen

Coolify übernimmt das benannte Volume `proton-bridge-data` aus `compose.yaml`.
Unter **Storages** muss genau ein Eintrag stehen:

```
proton-bridge-data  ->  /home/bridge
```

Falls du stattdessen einen Bind-Mount einträgst, muss das Host-Verzeichnis dem
Container-User gehören, sonst startet nichts:

```bash
mkdir -p /data/coolify/proton-bridge
chown -R 10143:10143 /data/coolify/proton-bridge
chmod 700 /data/coolify/proton-bridge
```

### Schritt 7 – Gemeinsames internes Netzwerk konfigurieren

`compose.yaml` tritt dem externen Netz bei und setzt den Alias:

```yaml
networks:
  coolify:
    aliases:
      - proton-bridge
...
networks:
  coolify:
    external: true
    name: ${COOLIFY_NETWORK_NAME:-coolify}
```

Zusätzlich bei **beiden** Resources einschalten:
**Configuration → Advanced → „Connect To Predefined Network" = ON**
(bei `proton-bridge` **und** bei `snelf-agent`).

> **Hinweis zu Coolify.** Coolify legt für jede Compose-Resource ein eigenes
> Netz mit der Resource-UUID an und benennt Container in `<service>-<uuid>` um.
> Die offizielle Coolify-Dokumentation rät generell davon ab, eigene Netze in
> der Compose-Datei zu definieren – das Argument dort ist, dass Traefik dann
> ggf. das falsche Interface wählt und HTTP-Requests in 504 laufen.
> **Für diese Resource trifft das Argument nicht zu:** proton-bridge hat keine
> Domain, keinen Port und wird von Traefik überhaupt nicht geroutet. Der
> stabile Alias ist hier den Ausschlag gebend, deshalb ist die Variante mit
> explizitem Netz der Standard.
>
> Der Alias ist trotzdem nach jedem Deployment zu **verifizieren** (Schritt 15).
> Falls deine Coolify-Version den Block entfernt, siehe
> [Fallback ohne Alias](#fallback-falls-der-alias-nicht-ankommt).

### Schritt 8 – Initialisierungsmodus starten

`BRIDGE_MODE=init` ist gesetzt (Schritt 5). **Deploy** klicken.

Im Log muss stehen:

```
[INFO ] proton-bridge-coolify starting
[INFO ]   mode          : init
[INFO ]   user          : uid=10143 gid=10143
[INFO ] no keyring found — generating a passphrase-less GPG key (first start only)
[INFO ] keyring created: pass store initialised for GPG key ...
[INFO ] keyring self-test passed (write, read, delete)
[INFO ] generating the internal TLS certificate for 'proton-bridge'
[INFO ] INITIALISATION MODE — Bridge is intentionally NOT running.
```

Die Schlüsselerzeugung (RSA 4096) dauert einige Sekunden.

### Schritt 9 – Coolify-Terminal öffnen

**Resource → Terminal** (alternativ auf dem Server):

```bash
docker ps --format '{{.Names}}' | grep proton-bridge
docker exec -it <container-name> bash
```

### Schritt 10 – Proton-Konto interaktiv anmelden

Im Terminal:

```bash
bridge-cli
```

Dann in der Bridge-Shell:

```
>>> login
Username: dein.name@proton.me
Password: ********                 # wird nicht angezeigt
2FA code: 123456                   # falls aktiviert
```

Danach direkt die beiden Einstellungen setzen:

```
>>> updates autoupdates disable
>>> cert import
Enter the path to the cert.pem file: /home/bridge/tls/cert.pem
Enter the path to the key.pem file: /home/bridge/tls/key.pem
```

`cert import` antwortet mit *„TLS certificate imported. Restart Bridge to use
it."* – der Neustart passiert automatisch beim Wechsel in den Daemon-Modus.

Passwort und 2FA werden **ausschließlich hier** eingegeben. Sie stehen in
keiner Datei, keiner Variable und keinem Log.

### Schritt 11 – Bridge-Zugangsdaten auslesen

Weiterhin in der Bridge-Shell:

```
>>> info
```

Ausgabe (gekürzt):

```
Configuration for dein.name@proton.me
IMAP Settings
Address:   127.0.0.1
IMAP port: 1143
Username:  dein.name@proton.me
Password:  xxxxxxxxxxxxxxxxxxxxxx
Security:  STARTTLS
SMTP Settings
Address:   127.0.0.1
SMTP port: 1025
...
```

* **Username** und **Password** notieren – das Passwort ist ein Secret und
  gehört gleich in die Snelf-Resource.
* Die angezeigten Ports (1143/1025) sind die **Loopback**-Ports. Snelf
  verwendet 2143/2025.
* Weichen sie von 1143/1025 ab, entweder hier mit `change imap-port` /
  `change smtp-port` korrigieren oder `BRIDGE_IMAP_PORT`/`BRIDGE_SMTP_PORT` in
  Coolify entsprechend setzen.

Bridge-Shell verlassen:

```
>>> exit
```

### Schritt 12 – Initialisierungsmodus beenden

Terminal schließen. Nichts weiter zu tun – der Modus wird über die Variable
umgeschaltet.

### Schritt 13 – Daemon-Modus aktivieren

**Configuration → Environment Variables:**

```
BRIDGE_MODE=daemon
```

### Schritt 14 – Resource neu deployen

**Redeploy** klicken. Erwartetes Log:

```
[INFO ]   mode          : daemon
[INFO ] starting Proton Bridge (headless, --noninteractive, log-level=info)
[INFO ] proton-bridge started (pid 12)
[INFO ] waiting for Bridge IMAP on 127.0.0.1:1143 (timeout 300s)
[INFO ] Bridge IMAP is accepting connections on 127.0.0.1:1143
[INFO ] Bridge SMTP is accepting connections on 127.0.0.1:1025
[INFO ] starting IMAP proxy 0.0.0.0:2143 -> 127.0.0.1:1143
[INFO ] starting SMTP proxy 0.0.0.0:2025 -> 127.0.0.1:1025
[INFO ] READY
```

Healthcheck prüfen:

```bash
docker inspect --format '{{.State.Health.Status}}' <container-name>
# healthy

docker exec <container-name> bridge-doctor
```

### Schritt 15 – DNS-Auflösung aus dem Snelf-Container testen

Zuerst den Alias auf dem Server verifizieren:

```bash
docker inspect <proton-bridge-container> \
  --format '{{range $net,$cfg := .NetworkSettings.Networks}}{{$net}} -> {{$cfg.Aliases}}{{"\n"}}{{end}}'
```

Erwartet: eine Zeile `coolify -> [proton-bridge ...]`.

Dann aus dem Snelf-Container:

```bash
docker exec -it <snelf-container> sh -c 'getent hosts proton-bridge'
# 172.18.0.7      proton-bridge
```

#### Fallback, falls der Alias nicht ankommt

Wenn `getent hosts proton-bridge` nichts liefert, den echten Namen ermitteln:

```bash
docker ps --format '{{.Names}}' | grep '^proton-bridge'
# proton-bridge-h4k8s0wgc4kws0c88oo4wwso
```

Dann in Snelf `MAIL_IMAP_HOST` / `MAIL_SMTP_HOST` auf diesen Namen setzen und
das Bridge-Zertifikat auf denselben Namen ausstellen:

```bash
docker exec <proton-bridge-container> \
  env BRIDGE_SERVICE_HOSTNAME=proton-bridge-h4k8s0wgc4kws0c88oo4wwso \
  bridge-cert-init --force
```

Anschließend Schritt 10 (`cert import`) und Schritt 14 wiederholen. Sauberer
ist es, den Namen von Anfang an mitzugeben:
`BRIDGE_TLS_EXTRA_HOSTNAMES=proton-bridge-<uuid>`.

Diese Namen ändern sich, wenn die Resource in Coolify gelöscht und neu angelegt
wird – nicht bei Redeploys.

### Schritt 16 – IMAP- und SMTP-Verbindung testen

Aus dem Snelf-Container:

```bash
nc -vz proton-bridge 2143
nc -vz proton-bridge 2025
```

TLS und Zertifikat (STARTTLS, nicht implizites TLS):

```bash
# IMAP
openssl s_client -starttls imap -connect proton-bridge:2143 \
  -CAfile /etc/ssl/certs/proton-bridge-ca.pem \
  -verify_hostname proton-bridge -verify_return_error </dev/null

# SMTP
openssl s_client -starttls smtp -connect proton-bridge:2025 \
  -CAfile /etc/ssl/certs/proton-bridge-ca.pem \
  -verify_hostname proton-bridge -verify_return_error </dev/null
```

Erwartet: `Verify return code: 0 (ok)`.

Vollständiger Login-Test (im Bridge-Container, Zugangsdaten nur über
Environment, nie als Argument):

```bash
docker exec \
  -e MAIL_USERNAME='dein.name@proton.me' \
  -e MAIL_PASSWORD='<bridge-passwort>' \
  <proton-bridge-container> check-mail-login --smtp
```

### Schritt 17 – TLS-Zertifikat in Snelf einbinden

Siehe [Abschnitt 6](#6-tls-zertifikat).

---

## 5. Snelf anbinden

Vollständiges Beispiel: [`examples/snelf.env.example`](examples/snelf.env.example).

```env
MAIL_IMAP_HOST=proton-bridge
MAIL_IMAP_PORT=2143
MAIL_IMAP_SECURITY=STARTTLS

MAIL_SMTP_HOST=proton-bridge
MAIL_SMTP_PORT=2025
MAIL_SMTP_SECURITY=STARTTLS

MAIL_USERNAME=dein.name@proton.me
MAIL_PASSWORD=<SECRET: von "info" in der Bridge-CLI>

MAIL_CA_FILE=/etc/ssl/certs/proton-bridge-ca.pem
```

**`MAIL_PASSWORD` ist ein Secret.** In Coolify als Secret markieren, nie
committen, nie loggen. Es ist nicht das Proton-Kontopasswort, sondern ein von
Bridge erzeugtes, nur lokal gültiges Passwort. Rotation: in der Bridge-CLI
`logout` und erneut `login`.

**Security-Einstellung:** Bridge v3.25.0 verwendet per Default **STARTTLS** auf
beiden Protokollen (`IMAPSSL: false`, `SMTPSSL: false`). Implizites TLS ist
möglich, muss aber explizit in der Bridge-CLI umgestellt werden
(`change imap-security`, `change smtp-security`); dann in Snelf auf
`SSL`/`TLS` umstellen. Solange du nichts umstellst, ist STARTTLS korrekt.

Snelf muss auf demselben Netz sein: **Snelf-Resource → Configuration →
Advanced → „Connect To Predefined Network" = ON**. An Snelfs Compose-Datei ist
sonst nichts zu ändern.

---

## 6. TLS-Zertifikat

### Das Problem

Bridge erzeugt bei der ersten Vault-Erstellung ein selbstsigniertes Zertifikat
mit `CN=127.0.0.1` und **ausschließlich** `SAN = IP:127.0.0.1`. Für einen
Desktop-Client auf 127.0.0.1 passt das. Ein Container, der `proton-bridge:2143`
anspricht, scheitert selbst dann an der Hostname-Prüfung, wenn er das
Zertifikat als vertrauenswürdige CA hinterlegt – es gibt schlicht keinen
passenden Namen im Zertifikat.

Eine globale Abschaltung der Zertifikatsprüfung (`TLS_VERIFY=false`,
`NODE_TLS_REJECT_UNAUTHORIZED=0`) wäre die falsche Antwort: sie würde die
Prüfung für **alle** ausgehenden Verbindungen von Snelf deaktivieren, nicht nur
für diese eine.

### Die Lösung

Bridge unterstützt offiziell eigene Zertifikate. Dieses Image erzeugt eines,
das den Servicenamen führt, und importiert es über die Bridge-CLI.

```bash
# im Container, passiert im init-Modus automatisch
bridge-cert-init
```

Ergebnis in `/home/bridge/tls/`:

| Datei | Inhalt | Rechte |
|---|---|---|
| `cert.pem` | selbstsigniertes Zertifikat, `CA:TRUE`, 10 Jahre, SAN: `DNS:proton-bridge`, `DNS:localhost`, `IP:127.0.0.1` + `BRIDGE_TLS_EXTRA_HOSTNAMES` | `0600` |
| `key.pem` | privater Schlüssel – verlässt das Volume nie | `0600` |
| `cert.sha256` | Fingerprint zur Änderungserkennung | `0600` |

Weil das Zertifikat `CA:TRUE` hat, dient **dieselbe** `cert.pem` als Trust
Anchor für Snelf. Ein separates CA-Konstrukt ist nicht nötig.

Aktivierung (einmalig, im init-Modus, siehe Schritt 10):

```
>>> cert import
/home/bridge/tls/cert.pem
/home/bridge/tls/key.pem
```

### Export für Snelf

Immer über `bridge-cert-show`. Das Skript liest das Zertifikat **von der
Leitung**, nicht von der Platte – das ist der Punkt: wenn Bridge die
importierten Dateien nicht lesen kann, fällt es laut `internal/vault/certs.go`
still auf das eingebaute Zertifikat zurück. Ein Blick in die Datei würde diesen
Fehler nicht zeigen, ein Blick auf die Leitung schon.

```bash
# Auf dem Coolify-Server
docker exec <proton-bridge-container> bridge-cert-show --pem \
  > /data/coolify/proton-bridge-ca.pem
chmod 644 /data/coolify/proton-bridge-ca.pem
```

Zusammenfassung mit Fingerprint-Abgleich:

```bash
docker exec <proton-bridge-container> bridge-cert-show
```

Exit-Code 2 und eine `WARNING`-Zeile bedeuten: Bridge serviert **nicht** das
erzeugte Zertifikat → `cert import` fehlt oder die Dateien sind nicht lesbar.

Alternativ funktioniert auch der Bridge-eigene Befehl `cert export` in der CLI
(schreibt `cert.pem` und `key.pem` in ein anzugebendes Verzeichnis). Für den
Export nach Snelf ist `bridge-cert-show --pem` vorzuziehen, weil er den
privaten Schlüssel gar nicht erst anfasst.

### Einbinden in Snelf

In Snelfs Compose-Datei:

```yaml
services:
  snelf:
    volumes:
      - /data/coolify/proton-bridge-ca.pem:/etc/ssl/certs/proton-bridge-ca.pem:ro
    environment:
      MAIL_CA_FILE: /etc/ssl/certs/proton-bridge-ca.pem
      # je nach Stack zusätzlich einer davon:
      # NODE_EXTRA_CA_CERTS: /etc/ssl/certs/proton-bridge-ca.pem
      # SSL_CERT_FILE:       /etc/ssl/certs/proton-bridge-ca.pem
```

Oder systemweit in einem Debian-basierten Snelf-Image:

```bash
cp proton-bridge-ca.pem /usr/local/share/ca-certificates/proton-bridge.crt
update-ca-certificates
```

### Wann wechselt das Zertifikat?

| Ereignis | Wechsel? |
|---|---|
| Container-Neustart | nein |
| Redeploy / Image-Rebuild | nein – das Zertifikat liegt im Volume |
| `bridge-cert-init --force` | **ja** |
| Volume gelöscht / Neuinitialisierung | **ja** (neues Zertifikat, neuer Vault) |
| Restore aus Backup | nein – das Backup enthält das Zertifikat |
| Ablauf nach 10 Jahren | ja, dann `--force` und neu verteilen |

Das eingebaute Bridge-Zertifikat wechselt zusätzlich bei jeder
Vault-Neuerstellung – ein weiterer Grund, das eigene zu verwenden.

### Zertifikatswechsel erkennen und behandeln

Erkennung – der Fingerprint auf der Leitung gegen den hinterlegten:

```bash
docker exec <proton-bridge-container> bridge-cert-show | tail -n 5
```

Für Monitoring (Exit-Code 0 = unverändert, 2 = abweichend):

```bash
docker exec <proton-bridge-container> bridge-cert-show >/dev/null || \
  echo "ALARM: proton-bridge liefert ein unerwartetes Zertifikat"
```

Auf Snelf-Seite scheitert ein Wechsel sichtbar mit einem TLS-Verify-Fehler –
genau so soll es sein. Behandlung: neu exportieren, in Snelf austauschen, Snelf
neu starten.

---

## 7. Updates

Grundsatz: **Bridge aktualisiert sich nicht selbst.** Jedes Update ist ein
neuer, reproduzierbarer Image-Build mit gepinnter Version und gepinntem Hash.

Abgesichert auf zwei Ebenen:

1. `updates autoupdates disable` in der Bridge-CLI (offiziell unterstützt,
   persistiert im Vault).
2. Der Launcher, der Updates ausführen würde, ist in diesem Image gar nicht
   vorhanden.

### Ablauf

**1. Neue Version ermitteln**

```bash
curl -fsSL https://api.github.com/repos/ProtonMail/proton-bridge/releases/latest \
  | grep '"tag_name"'
```

**2. Version pinnen (prüft Signatur, berechnet Hash, schreibt die Dateien)**

```bash
make bump-version VERSION=3.26.0
# oder:
./scripts/bump-version.sh --version 3.26.0
```

Das Skript bricht ab, wenn die Signatur fehlt, ungültig ist oder von einem
anderen Schlüssel als `D51E64D3E63EDC3EEF7864CEE2C75D68E6234B07` stammt. Nur bei
Erfolg werden `Dockerfile`, beide Compose-Dateien und `.env.example`
aktualisiert.

**3. Lokal bauen**

```bash
make build
```

**4. Smoke-Test (ohne Proton-Login, ohne Secrets)**

```bash
make smoke-test
```

Prüft: kein Root, Binary-Version, Keyring-Roundtrip, Dateirechte,
Zertifikats-SANs, Healthcheck im init-Modus, und dass der Daemon-Modus ohne
Vault mit verständlicher Meldung abbricht.

**5. Persistente Daten sichern – bevor Produktion angefasst wird**

```bash
./scripts/backup.sh \
  --container <proton-bridge-container> \
  --volume <proton-bridge-volume> \
  --age-recipient age1... \
  --backup-dir /secure/backups
```

**6. Aktuelles Image für den Rollback notieren**

```bash
docker inspect --format '{{.Image}} {{index .Config.Image}}' <proton-bridge-container>
docker images proton-bridge --format '{{.Repository}}:{{.Tag}} {{.ID}}'
```

**7. Committen, pushen, in Coolify redeployen**

```bash
git add -A
git commit -m "Bridge 3.26.0"
git push
```

In Coolify `BRIDGE_VERSION`, `BRIDGE_DEB_SHA256` und `IMAGE_REVISION`
aktualisieren, dann **Redeploy**.

**8. Verifizieren**

```bash
docker inspect --format '{{.State.Health.Status}}' <container>   # healthy
docker exec <container> bridge-doctor
docker exec <container> bridge-cert-show
docker exec -e MAIL_USERNAME=... -e MAIL_PASSWORD=... <container> check-mail-login --smtp
```

### Rollback

Der Rollback ist deshalb einfach, weil jedes Image einen eindeutigen Tag hat
(`proton-bridge:<bridge-version>-<image-revision>`) und **nie nur `latest`**
veröffentlicht wird.

```bash
# 1. Git zurück auf den letzten funktionierenden Stand
git revert <commit>        # oder: git checkout <tag> -- Dockerfile compose.yaml .env.example

# 2. In Coolify BRIDGE_VERSION / BRIDGE_DEB_SHA256 / IMAGE_REVISION zurücksetzen
# 3. Redeploy
```

Wenn auch die Daten beschädigt sind (selten – Bridge migriert Vaults
vorwärts, nicht rückwärts):

```bash
./scripts/restore.sh \
  --archive /secure/backups/proton-bridge-<zeitstempel>.tar.gz.age \
  --volume <proton-bridge-volume> \
  --container <proton-bridge-container> \
  --age-identity /secure/keys/backup.key \
  --force
```

> **Wichtig:** Ein Downgrade der Bridge-Version bei bereits migriertem Vault ist
> nicht unterstützt. Deshalb: immer erst Backup, dann Update.

---

## 8. Backup, Restore, Rollback

> **Backups dieses Volumes enthalten die vollständige Kontrolle über das
> Postfach:** die Proton-Sitzung, den Bridge-Vault, den passphrasenlosen
> GPG-Schlüssel der diesen Vault entschlüsselt, das Bridge-IMAP/SMTP-Passwort
> und eine lokale Kopie der Mails. Sie sind **immer verschlüsselt** zu
> speichern, getrennt vom Coolify-Server aufzubewahren und wie Produktions-
> Zugangsdaten zu behandeln. `scripts/backup.sh` verweigert die Arbeit, wenn
> weder ein age- noch ein GPG-Empfänger angegeben ist.

### Backup

```bash
# Einmalig: Schlüsselpaar für Backups erzeugen (NICHT auf dem Coolify-Server)
age-keygen -o backup.key            # gibt "Public key: age1..." aus
chmod 600 backup.key

# Auf dem Coolify-Server
./scripts/backup.sh \
  --container proton-bridge-<uuid> \
  --volume proton-bridge-data \
  --age-recipient age1xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx \
  --backup-dir /secure/backups
```

Was passiert:

1. Container wird gestoppt (konsistente Sicht auf die Gluon-Datenbank),
2. das Volume wird aus einem Wegwerf-Container heraus getarrt
   (`--numeric-owner -p`, damit UID 10143 und die `0600`/`0700`-Rechte erhalten
   bleiben),
3. Container wird wieder gestartet,
4. Archiv wird verschlüsselt, das Klartext-Archiv sofort gelöscht,
5. `.sha256` wird daneben geschrieben.

Ohne `age`: `--gpg-recipient <key-id>`.

### Restore auf demselben Server

```bash
./scripts/restore.sh \
  --archive /secure/backups/proton-bridge-20260806T101500Z.tar.gz.age \
  --volume proton-bridge-data \
  --container proton-bridge-<uuid> \
  --age-identity /secure/keys/backup.key \
  --force
```

### Restore auf einem neuen Coolify-Server

```bash
# 1. Resource wie in Abschnitt 4, Schritte 1-7 anlegen, aber NICHT deployen
#    (oder deployen und danach stoppen)

# 2. Volume-Namen des neuen Servers ermitteln
docker volume ls | grep proton-bridge

# 3. Archiv übertragen und Prüfsumme kontrollieren
scp /secure/backups/proton-bridge-*.tar.gz.age* neuer-server:/tmp/
ssh neuer-server 'cd /tmp && sha256sum -c proton-bridge-*.tar.gz.age.sha256'

# 4. Restore
./scripts/restore.sh \
  --archive /tmp/proton-bridge-20260806T101500Z.tar.gz.age \
  --volume <neuer-volume-name> \
  --age-identity /secure/keys/backup.key \
  --force

# 5. BRIDGE_MODE=daemon setzen und deployen
```

Ein erneuter Proton-Login ist **nicht** nötig: Sitzung, Vault und GPG-Schlüssel
kommen aus dem Archiv.

Falls sich der Hostname geändert hat (andere Coolify-UUID), das Zertifikat neu
ausstellen und importieren – siehe
[Fallback](#fallback-falls-der-alias-nicht-ankommt).

### Funktionsprüfung nach jedem Restore

```bash
docker exec <container> bridge-doctor
docker exec <container> bridge-cert-show
docker exec -e MAIL_USERNAME=... -e MAIL_PASSWORD=... <container> check-mail-login --smtp
docker exec -it <snelf-container> sh -c 'getent hosts proton-bridge && nc -vz proton-bridge 2143'
```

### Restore-Test als Wartungsaufgabe

Ein Backup, das nie zurückgespielt wurde, ist kein Backup. Empfohlener
Rhythmus: **einmal pro Quartal**, gegen ein Wegwerf-Volume, ohne die
Produktion anzufassen:

```bash
docker volume create proton-bridge-restore-test
./scripts/restore.sh \
  --archive /secure/backups/<neuestes>.tar.gz.age \
  --volume proton-bridge-restore-test \
  --age-identity /secure/keys/backup.key

docker run --rm -d --name pb-restore-test \
  -e BRIDGE_MODE=daemon \
  -v proton-bridge-restore-test:/home/bridge \
  proton-bridge:3.25.0-1

sleep 60
docker exec pb-restore-test bridge-doctor
docker rm -f pb-restore-test
docker volume rm proton-bridge-restore-test
```

Ergebnis dokumentieren (Datum, Archiv, Ergebnis).

---

## 9. Betrieb, Logging, Diagnose

### Was wo landet

| Quelle | Ziel | Inhalt |
|---|---|---|
| entrypoint.sh | stdout → `docker logs` / Coolify | Prozessstarts, Listener-Zustände, Shutdown |
| Bridge (warn/error/fatal) | stdout → `docker logs` | Fehlermeldungen |
| Bridge (vollständig) | Datei im Volume | Detail-Log, per `bridge-logs` |
| socat | stderr → `docker logs` | Listener-Start, akzeptierte Verbindungen |

**Was nie geloggt wird:** Passwörter, Tokens, private Schlüssel,
Nachrichteninhalte. Die Skripte übergeben Zugangsdaten ausschließlich über
Environment oder stdin, nie als Prozessargument (Argumente sind in `/proc` für
jeden Prozess im Container sichtbar).

Bridges eigener Log enthält auf `info`-Level Postfach-Metadaten (Ordnernamen,
Nachrichtenzahlen, User-IDs), aber keine Nachrichtentexte. Deshalb ist das
Spiegeln nach stdout **standardmäßig aus** (`BRIDGE_STREAM_LOGS=false`).

### Befehle

```bash
docker logs -f <container>                       # Container-Log
docker exec <container> bridge-logs -f           # Bridge-Detail-Log
docker exec <container> bridge-logs --list       # verfügbare Logdateien
docker exec <container> bridge-doctor            # vollständige Diagnose
docker exec <container> proton-bridge-healthcheck # Healthcheck manuell
docker exec <container> bridge-cert-show         # serviertes Zertifikat
```

Lokal per Makefile: `make logs`, `make logs-bridge`, `make doctor`,
`make health`, `make cert`.

### Healthcheck

**Container-Healthcheck** (`healthcheck.sh`, alle 30 s):

1. Bridge-Prozess existiert,
2. mindestens zwei socat-Listener existieren,
3. `127.0.0.1:1143` antwortet mit einem IMAP-Greeting (`* OK`),
4. `127.0.0.1:1025` antwortet mit einem SMTP-Greeting (`220`),
5. `<container-ip>:2143` antwortet mit einem IMAP-Greeting,
6. `<container-ip>:2025` antwortet mit einem SMTP-Greeting.

Es wird also das **Protokoll-Greeting** gelesen, nicht nur ein `connect()`
gemacht. Ein Socket, der annimmt aber nichts mehr liefert, gilt als unhealthy.
Im init-Modus meldet der Healthcheck bewusst OK, weil Bridge dort absichtlich
nicht läuft.

**Ende-zu-Ende-Check** (`check-mail-login`, manuell/Monitoring): echter
IMAP-LOGIN über STARTTLS mit voller Zertifikats- **und** Hostname-Prüfung,
optional zusätzlich SMTP `AUTH PLAIN`. **Es wird nie eine Mail versendet** und
kein Postfach synchronisiert. Zugangsdaten kommen aus `MAIL_USERNAME` /
`MAIL_PASSWORD` oder aus `MAIL_USERNAME_FILE` / `MAIL_PASSWORD_FILE`
(gemountete Secret-Dateien).

Deshalb ist dieser Check **nicht** Teil des Docker-Healthchecks: ein Login alle
30 Sekunden würde Bridge und die Proton-API unnötig belasten.

### Neustart-Verhalten

* `restart: unless-stopped` – Docker/Coolify startet den Container neu.
* Stirbt Bridge oder ein Proxy, endet der Container mit Exit-Code ≠ 0.
  Der Grund steht als `[ERROR]`-Zeile im Log:
  `proton-bridge (pid 12) exited with code 1 — stopping the container`.
* Der Container enthält bewusst **keine** eigene Restart-Schleife.

---

## 10. Bekannte Einschränkungen und Restrisiken

### R1 – Passphrasenloser GPG-Schlüssel im Volume (hoch)

Bridge braucht einen Keyring, der ohne Interaktion funktioniert. Auf Linux ist
das nur `pass` mit einem passphrasenlosen GPG-Schlüssel. Dieser Schlüssel liegt
in `/home/bridge/.gnupg` und entschlüsselt den pass-Store, in dem der
Vault-Schlüssel liegt.

**Wer das Volume lesen kann, kann die Proton-Sitzung übernehmen.** Der Schutz
beruht auf:

* Container-Isolation (kein Docker-Socket, kein Host-Netz, kein `privileged`,
  `cap_drop: ALL`, `no-new-privileges`),
* Dateirechten (`0700` Verzeichnisse, `0600` Dateien, uid 10143),
* Host-Sicherheit – **root auf dem Host liest das Volume ungehindert**,
* verschlüsselten Backups.

Eine Alternative gibt es für unbeaufsichtigten Betrieb nicht: jede Passphrase
müsste bei jedem Containerstart eingegeben werden.

### R2 – Kein SIGTERM-Handler in Bridge (mittel)

Im gesamten Quellcode von v3.25.0 gibt es keinen `signal.Notify`-Aufruf. Bridge
wird bei SIGTERM also von der Go-Runtime beendet, ohne geordnetes Schließen der
Gluon-Datenbank. Diese ist transaktional ausgelegt, ein abrupter Stopp sollte
sie nicht beschädigen – garantieren lässt sich das aber nicht.

Maßnahmen hier: SIGTERM, dann Wartezeit (`BRIDGE_SHUTDOWN_TIMEOUT=45`), dann
erst SIGKILL; `stop_grace_period: 90s` in compose; und Backups grundsätzlich
mit gestopptem Container.

### R3 – Bridge-Ports stehen im verschlüsselten Vault (mittel)

Es gibt keinen offiziellen Weg, die Loopback-Ports vorab festzulegen. In einem
frischen Container ergibt `FindFreePortFrom(1143)` zuverlässig 1143 – aber das
ist eine Ableitung aus dem Quellcode, keine dokumentierte Zusage.

Maßnahme: `BRIDGE_IMAP_PORT`/`BRIDGE_SMTP_PORT` sind konfigurierbar, und bei
Abweichung listet der Entrypoint die tatsächlich belegten Ports aus
`/proc/net/tcp` samt Handlungsanweisung. Kein Raten, kein automatisches
„Port-Sniffing".

### R4 – Coolify-Alias nicht garantiert (mittel)

Coolifys eigene Dokumentation rät davon ab, Netze in der Compose-Datei zu
definieren, und benennt Container in `<service>-<uuid>` um. Ob der
`aliases:`-Block in deiner Coolify-Version erhalten bleibt, hängt von der
Version ab und wurde hier nicht auf einem echten Coolify-Server geprüft.

Maßnahme: Verifikationsschritt (Schritt 15), dokumentierter Fallback auf
`proton-bridge-<uuid>`, und
`compose.coolify-managed-network.yaml` als Alternative.

### R5 – Nur amd64 (mittel)

Proton veröffentlicht kein arm64-Linux-Paket. Der Source-Build-Stage im
Dockerfile ist vorhanden, aber **experimentell und vom Autor dieses Repositories
nicht getestet** – es gab keine arm64-Umgebung zur Verifikation. Auf amd64
bricht der Build bei fremder Architektur mit klarer Meldung ab.

### R6 – Nicht auf einem echten Coolify-Server getestet

**Verifiziert** (gegen Proton-Quellcode, offizielle Artefakte und lokal
ausgeführte Tests):

* OpenPGP-Signatur und SHA-256 des DEB, Fingerprint des Signierschlüssels,
* Inhalt des DEB, ELF-Abhängigkeiten und glibc-Anforderungen von `bridge`,
* Pfade, Ports, CLI-Flags, Keyring-Logik, Zertifikatsvorlage, Logging und das
  Fehlen jedes SIGTERM-Handlers – jeweils im Quellcode von v3.25.0,
* alle Shell-Skripte: ShellCheck (`--severity=style`) sauber, `bash -n` sauber,
* die Protokoll-Proben: korrektes Greeting → OK, falsches Protokoll → Fehler,
  annehmender aber stummer Socket → Timeout-Fehler, geschlossener Port → Fehler,
* der Supervisor: Absturz eines Pflichtprozesses → Exit ≠ 0, sauberes Beenden
  eines Pflichtprozesses → trotzdem Exit ≠ 0, SIGTERM → geordneter Exit 0,
  fremder Kindprozess → wird protokolliert, beendet den Container aber nicht,
* die Zertifikatserzeugung: SANs, `CA:TRUE`, Key Usage,
* die TLS-Kernaussage: ein Client, der `cert.pem` als Trust Anchor lädt,
  verifiziert `proton-bridge` erfolgreich und weist einen falschen Hostnamen ab,
* `bridge-cert-show`: PEM-Export, Fingerprint-Abgleich, Erkennung eines
  abweichenden Zertifikats (Exit 2),
* `check-mail-login`: erfolgreicher Login, abgelehnte Zugangsdaten und
  fehlgeschlagene Zertifikatsprüfung werden unterschieden – ohne Ausgabe von
  Zugangsdaten.

**Nicht verifiziert:** der Docker-Build selbst (keine Docker-Umgebung
verfügbar) und ein Deployment in Coolify. Führe vor dem Produktivbetrieb aus:

```bash
make lint
make smoke-test
```

Der Smoke-Test deckt alles ab, was ohne Proton-Konto prüfbar ist.

### R7 – Fallback auf unverschlüsselten Vault (mittig, entschärft)

Bridge läuft weiter, wenn kein Keyring funktioniert – dann aber mit
unverschlüsseltem Vault (`ErrVaultInsecure`), und das nur als Warnung.
Maßnahme: der Entrypoint testet den pass-Store vor jedem Bridge-Start selbst
(Schreiben, Lesen, Löschen) und bricht bei Fehlern ab, statt still unsicher
weiterzulaufen.

### R8 – Stiller Fallback auf das eingebaute Zertifikat (niedrig, entschärft)

Kann Bridge die importierten Zertifikatsdateien nicht lesen, verwendet es
kommentarlos sein eingebautes Zertifikat. Maßnahme: `bridge-cert-show`
vergleicht den Fingerprint auf der Leitung mit dem hinterlegten und meldet die
Abweichung mit Exit-Code 2.

### R9 – Base-Image nicht per Digest gepinnt

Standard ist `debian:trixie-slim` – ein versionierter Tag, kein `latest`, aber
kein Digest. Für vollständige Reproduzierbarkeit:

```bash
docker pull debian:trixie-slim
docker inspect --format '{{index .RepoDigests 0}}' debian:trixie-slim
make build BASE_IMAGE=debian@sha256:<digest>
```

---

## 11. Referenz: Environment-Variablen

### Build-Argumente

| Variable | Default | Bedeutung |
|---|---|---|
| `BRIDGE_VERSION` | `3.25.0` | Proton-Bridge-Release |
| `BRIDGE_DEB_REVISION` | `1` | Debian-Revision des Pakets |
| `BRIDGE_DEB_SHA256` | `6b0318f4…` | gepinnter Hash des DEB |
| `BRIDGE_SIGNING_KEY_FPR` | `D51E64D3…` | erwarteter Signaturschlüssel |
| `BRIDGE_INSTALL_METHOD` | `deb` | `deb` oder `source` (experimentell) |
| `BASE_IMAGE` | `debian:trixie-slim` | Basisimage, Digest empfohlen |
| `GO_IMAGE` | `golang:1.26-trixie` | nur für `source` |
| `IMAGE_REVISION` | `1` | Revision dieses Repositories |
| `BRIDGE_UID` / `BRIDGE_GID` | `10143` | fixe IDs für Volume-Kompatibilität |

### Laufzeit

| Variable | Default | Bedeutung |
|---|---|---|
| `BRIDGE_MODE` | `daemon` | `init` oder `daemon` |
| `BRIDGE_IMAP_PORT` | `1143` | Bridges Loopback-IMAP-Port |
| `BRIDGE_SMTP_PORT` | `1025` | Bridges Loopback-SMTP-Port |
| `PROXY_IMAP_PORT` | `2143` | IMAP im Docker-Netz |
| `PROXY_SMTP_PORT` | `2025` | SMTP im Docker-Netz |
| `PROXY_BIND` | `0.0.0.0` | Bind-Adresse der Proxys (containerintern) |
| `PROXY_MAX_CHILDREN` | `64` | maximale gleichzeitige Verbindungen je Proxy |
| `PROXY_LOG_LEVEL` | `2` | Anzahl `-d`-Flags für socat |
| `BRIDGE_SERVICE_HOSTNAME` | `proton-bridge` | Netzwerkalias und primärer DNS-SAN |
| `BRIDGE_TLS_EXTRA_HOSTNAMES` | – | weitere DNS-SANs, kommagetrennt |
| `BRIDGE_TLS_DAYS` | `3650` | Gültigkeit des erzeugten Zertifikats |
| `BRIDGE_LOG_LEVEL` | `info` | Bridge-Loglevel |
| `BRIDGE_STREAM_LOGS` | `false` | Bridge-Logdatei nach stdout spiegeln |
| `BRIDGE_STARTUP_TIMEOUT` | `300` | Sekunden auf die Loopback-Listener |
| `BRIDGE_SHUTDOWN_TIMEOUT` | `45` | Sekunden zwischen SIGTERM und SIGKILL |
| `BRIDGE_PROBE_TIMEOUT` | `5` | Sekunden je TCP-Probe |
| `COOLIFY_NETWORK_NAME` | `coolify` | Name des gemeinsamen Docker-Netzes |

### Nur für `check-mail-login`

| Variable | Bedeutung |
|---|---|
| `MAIL_USERNAME` / `MAIL_USERNAME_FILE` | Proton-Adresse |
| `MAIL_PASSWORD` / `MAIL_PASSWORD_FILE` | **Secret** – Bridge-generiertes Passwort |
| `MAIL_IMAP_HOST` / `MAIL_IMAP_PORT` | Ziel für den IMAP-Test |
| `MAIL_SMTP_HOST` / `MAIL_SMTP_PORT` | Ziel für den SMTP-Test |
| `MAIL_CA_FILE` | Trust Anchor (Default: `/home/bridge/tls/cert.pem`) |

**Es gibt keine Variable für das Proton-Kontopasswort oder 2FA. Führe keine
ein.**

---

## Lizenz und Herkunft

Dieses Repository enthält Build- und Betriebswerkzeuge. Proton Mail Bridge
selbst ist GPL-3.0 und wird als offizielles, signiertes Artefakt von
[github.com/ProtonMail/proton-bridge](https://github.com/ProtonMail/proton-bridge)
bezogen. `keys/bridge_pubkey.gpg` ist der öffentliche Release-Schlüssel von
Proton, unverändert aus dem Release v3.25.0.
