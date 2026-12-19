# 🧾 HabenBuchhaltungServer

Ein **One-Click-Installer für Proxmox VE (LXC)**, der
**[Haben](https://github.com/Speicherstadt/haben)** als unprivilegierten
Container einrichtet: selbst gehostete Buchhaltung für Freiberufler,
Selbstständige, Kleinunternehmer und kleine GmbHs/UGs – E-Rechnung (ZUGFeRD,
XRechnung), Belege, Bankabgleich, EÜR/Bilanz, ELSTER-Anbindung, GoBD-Festschreibung
und DATEV-Export. Open-Source-Alternative zu Lexware Office und sevDesk.

- Upstream: `Speicherstadt/haben` (AGPL-3.0, Beta) · Ziel-Release in diesem Lauf: **v0.19.1**
- Installer-Lizenz: MIT (dieses Repository)
- Kein Build im Container: der offizielle Upstream-Stack wird als fertige Images bezogen.

## Schnellstart

Auf dem **Proxmox-VE-Host als root** (Proxmox-Shell oder `sudo -i`):

```bash
bash -c "$(wget --no-cache --no-cookies --header="Cache-Control: no-cache" -qLO - https://raw.githubusercontent.com/HatchetMan111/HabenBuchhaltungServer/main/install/haben.sh)"
```

Das Script fragt interaktiv nach CT-ID (Vorschlag: nächste freie), CPU, RAM,
Disk, Domain (leer = LAN-Modus), optional statischer IP und Root-Passwort und
erledigt dann alles Weitere: Storage-/Template-Wahl, LXC anlegen, Docker CE +
Compose installieren, Release-Dateien laden, Secrets erzeugen, Datenbankrollen
trennen, Stack starten, Health-Check und Zugangsdaten sichern.

Ohne Rückfragen (Automation):

```bash
bash -c "$(wget --no-cache --no-cookies --header="Cache-Control: no-cache" -qLO - https://raw.githubusercontent.com/HatchetMan111/HabenBuchhaltungServer/main/install/haben.sh)" --yes
```

Mit Domain (HTTPS über mitgelieferten Caddy, Let's Encrypt):

```bash
bash -c "$(wget --no-cache --no-cookies --header="Cache-Control: no-cache" -qLO - https://raw.githubusercontent.com/HatchetMan111/HabenBuchhaltungServer/main/install/haben.sh)" --domain haben.example.de
```

Hinter einem vorhandenen Reverse Proxy (Caddy deaktiviert, App auf Port 8797):

```bash
bash -c "$(wget --no-cache --no-cookies --header="Cache-Control: no-cache" -qLO - https://raw.githubusercontent.com/HatchetMan111/HabenBuchhaltungServer/main/install/haben.sh)" --behind-proxy --url https://haben.example.de
```

> Optionen werden direkt hinter dem schließenden Anführungszeichen angehängt
> (`... " --id 120 --yes`), alternativ als `$0`-Fallback oder mit `--` davor.

## Was ist Haben?

Haben ist eine vollständige, selbst gehostete Buchhaltungs-Web-App (Bun/TypeScript
+ PostgreSQL 19). Der offizielle Betriebs-Stack besteht aus **vier Containern**:

| Container | Image | Aufgabe |
|---|---|---|
| `app` | `tristanteu/haben:latest` | Web-App auf Port 3000 (schreibgeschützt, `cap_drop: ALL`, User `bun`) |
| `db` | `tristanteu/haben-db:latest` | PostgreSQL 19 (hebt ältere Volumes beim Start selbst an) |
| `backup` | `tristanteu/haben-backup:latest` | tägliches restic-Backup (03:15 Berlin), Test-Restore alle 7 Tage |
| `caddy` | `caddy:2` | TLS/Reverse-Proxy auf 80/443 – nur im Domain-Modus aktiv |

Funktionen (Auswahl): Rechnungen mit ZUGFeRD/XRechnung, Angebote, Belege
(Upload/Kamera/E-Mail, optionale KI-Auslesung), Bankabgleich (Enable Banking,
FinTS, CAMT.053, CSV …), Umsatzsteuer-Voranmeldung, EÜR, Bilanz/E-Bilanz,
ELSTER (ERiC), Lohn, Anlagen/AfA, Kasse, DATEV-Export, REST-API, Webhooks,
MCP-Assistenten, Leserolle für Steuerberatung, GoBD-Audit-Log.

## Betriebsmodi

| Modus | Aktivierung | Ports | URL | Passkeys/PWA |
|---|---|---|---|---|
| **LAN** (Default) | keine Option | `8797/tcp` (App direkt) | `http://<CT-IP>:8797` | ❌ (kein HTTPS; Passwort-Anmeldung geht) |
| **Domain** | `--domain haben.example.de` | `80/tcp`, `443/tcp`, `443/udp` (Caddy) | `https://haben.example.de` | ✅ |
| **Behind-Proxy** | `--behind-proxy --url https://haben.example.de` | `8797/tcp` (App) | `https://haben.example.de` (externer Proxy) | ✅ |

- **Domain-Modus:** Die Domain muss auf die CT-IP zeigen und Ports 80/443 müssen
  von außen beim CT ankommen (NAT-/Firewall-Weiterleitung), damit Caddy ein
  Let's-Encrypt-Zertifikat holen kann. Im LAN ohne öffentliche Erreichbarkeit
  lieber `--behind-proxy` mit einem vorhandenen Proxy + Zertifikat nutzen.
- **Behind-Proxy:** Der externe Proxy leitet die Domain an `http://<CT-IP>:8797`
  weiter. Pflicht laut Upstream-Doku: `Host` erhalten, `X-Forwarded-For` setzen
  (Standard vertraut privaten Netzen), Uploads bis **50 MB** erlauben, HSTS +
  `X-Content-Type-Options: nosniff`, `Referrer-Policy: same-origin`,
  `X-Frame-Options: SAMEORIGIN` (nicht `DENY` – sonst bleiben PDF-Vorschauen leer),
  nichts cachen und den Port 3000/8797 nicht direkt ins Internet stellen.
- **LAN-Modus:** `url-sync.sh` aktualisiert `HABEN_PUBLIC_URL` bei DHCP-Wechsel
  automatisch (getestet per Reboot mit verfälschtem Wert). Für dauerhaften Betrieb
  empfiehlt sich trotzdem eine statische IP (`--ip 10.120.1.60/24 --gateway 10.120.1.1`).
- Ein Unterpfad (`example.de/haben`) funktioniert bei Haben nicht – immer eine
  eigene Subdomain/Domain verwenden.

## Optionen

| Option | Bedeutung |
|---|---|
| `--id, --ctid <ID>` | CT-ID (Default: `pvesh get /cluster/nextid`) |
| `--hostname <NAME>` | Hostname im CT (Default: `haben`) |
| `--storage <NAME>` | Storage für rootfs (Default: Thin-Pool zuerst: `lvmthin`, `zfspool`, `btrfs` vor `dir`/`lvm`) |
| `--rootfs <GB>` | Disk (Default: `20`, min. 12) |
| `--cores <N>` / `--memory <MB>` / `--swap <MB>` | Default: `2` / `4096` / `2048` (RAM min. 2048) |
| `--bridge <BR>` | Default: `vmbr0` |
| `--ip <CIDR\|dhcp>` / `--gateway <IP>` | Default: DHCP |
| `--password <PW>` | Root-Passwort im CT (Default: generiert, landet in `/root/haben-zugaenge-<CTID>.txt`) |
| `--sshkey <PFAD\|URL>` | Public Key für `/root/.ssh/authorized_keys` |
| `--privileged` | Privilegierten CT erstellen (nicht empfohlen, nicht nötig) |
| `--port <PORT>` | App-Port in LAN/Proxy-Modus (Default: `8797`) |
| `--domain <FQDN>` | Domain-Modus mit Caddy + Let's Encrypt |
| `--behind-proxy` / `--url <URL>` | Proxy-Modus, öffentliche HTTPS-URL |
| `--eric` | ERiC beim ersten Start von `download.elster.de` laden (Zustimmung zu den ELSTER-Nutzungsbedingungen; ~300 MB Download, ~800 MB Volume) |
| `--version <TAG>` | Upstream-Release-Tag (Default: neuestes GitHub-Release, Fallback `v0.19.1`) |
| `--yes`, `-y`, `--non-interactive` | Keine Rückfragen; Defaults/Umgebungsvariablen verwenden |
| `--update` | Backup + neues Release/Images + Health-Check |
| `--status` | Service, Container, Health, Version, URL, Speicher |
| `--uninstall [--yes]` | Container + alle Daten löschen (Vorsicht!) |
| `--force` | Bei `--update` fehlgeschlagenes Vorab-Backup überspringen (nicht empfohlen) |
| `--debug` | vollständiger `bash -x`-Trace |

Umgebungsvariablen (für `--non-interactive`): `CTID`/`CT_ID`, `CPU`/`CT_CORES`,
`RAM`/`CT_MEMORY`, `DISK`/`CT_ROOTFS`, `STORAGE`/`CT_STORAGE`,
`STATIC_IP`/`CT_IP`, `GATEWAY`/`CT_GATEWAY`, `CT_PASSWORD`, `DOMAIN`, `PORT`,
`BEHIND_PROXY`, `PUBLIC_URL`, `ERIC_AUTO`, `UNPRIV`.

## Ressourcen

| Lastprofil | vCPU | RAM | Disk |
|---|---|---|---|
| leicht (Test/Einzelplatz, wenige Belege) | 2 | 2048 MB | 16 GB |
| **Default / empfohlen** (normaler Einzelbetrieb) | **2** | **4096 MB** | **20 GB** |
| größer (viele Belege, großer Umzug, KI-Auslesung) | 2–4 | 4096–6144 MB | 40 GB+ |

Gemessen im Live-Betrieb (CT 120, v0.19.1): **352 MB RAM** im CT,
davon App ~231 MB, Postgres ~95 MB, Backup ~15 MB; Disk nach Installation
**3,1 GB** von 20 GB belegt. Upstream empfiehlt für die App ein `mem_limit: 2g`.
Docker braucht ~1,2 GB für Images; ERiC belegt zusätzlich ~800 MB im Volume
`eric`; Backups wachsen mit den Belegen (14 tägliche, 24 monatliche, 11
jährliche Stände im Volume `backups`).

## Wie der Installer arbeitet

1. **Vorprüfung & Release:** neuestes GitHub-Release von `Speicherstadt/haben`
   (API, Fallback Redirect, Fallback `v0.19.1`); `compose.yml` und
   `compose.env.example` aus `deploy/` des Release-Tags.
2. **LXC:** Debian 13 (Fallback 12) passend zur Host-Architektur, unprivilegiert,
   `features nesting=1,keyctl=1`, `onboot=1`, Zeitzone `Europe/Berlin`.
3. **Docker:** Docker CE + Compose-Plugin aus dem offiziellen Docker-Apt-Repo;
   prüft Compose ≥ 2.23 (Haben nutzt eingebettete Caddy-Konfiguration).
4. **Secrets & Konfiguration:** erzeugt `DB_PASSWORD`, App-DB-Passwort,
   `AUTH_SECRET`, `ENCRYPTION_KEY`, `RESTIC_PASSWORD`, `HABEN_SETUP_CODE` und
   ein CT-Root-Passwort; schreibt `/opt/haben/.env` (0600) aus der offiziellen
   Vorlage und `/opt/haben/compose.override.yml` je Modus.
5. **Datenbankrollen:** `haben` = Eigentümer/Migrationen (Rollenvollmacht),
   `haben_app` = eingeschränkte App-Rolle ohne Superuser/CREATEDB/CREATEROLE
   (`LOGIN` only) – wie von Haben für GoBD empfohlen.
6. **Start:** `systemd`-Unit `haben.service` (Docker Compose, `ExecStartPre=url-sync.sh`),
   `docker compose up -d --wait db`, Rolle anlegen, Images laden (`pull --quiet`),
   Stack starten, auf `{"status":"pass"}` unter `/api/health` warten.
7. **Verifikation:** systemd aktiv, Container laufen (inkl. `caddy` im
   Domain-Modus), Health lokal und von außen, optional HTTPS/DNS-Check,
   Credentials nach `/root/haben-zugaenge-<CTID>.txt` (0600, pro CT getrennt,
   damit mehrere Instanzen sich nicht überschreiben).
8. **Update:** Vorab-Backup (`docker compose exec backup backup.sh`), neue
   `compose.yml` + Images, `docker compose up -d`, Health-Check.
   **Deinstall:** `pct stop` + `pct destroy --purge` (löscht auch Belege und
   lokales Backup-Volume!).

Dateien im Container:

```
/opt/haben/
├── compose.yml            # Upstream (Release-Tag), bei --update erneuert
├── compose.env.example    # Upstream-Referenz
├── compose.override.yml   # vom Installer: Modus, Port, BETTER_AUTH_URL
├── .env                   # 0600: Secrets + Optionen (z. B. RESTIC_REPOSITORY)
├── mode                   # lan | domain | proxy
├── port                   # veröffentlichter App-Port (Default 8797)
├── version                # installierter Release-Tag
└── url-sync.sh            # hält HABEN_PUBLIC_URL im LAN-Modus aktuell
/etc/systemd/system/haben.service
```

## Nach der Installation

1. Im Browser die ausgegebene URL öffnen → **Erster Aufruf `/setup`** →
   Einrichtungscode eingeben. Der Code wird am Ende der Installation **und**
   im `--status` als „Einrichtungscode“ angezeigt und steht in
   `/root/haben-zugaenge-<CTID>.txt` auf dem Host; er gilt bis zum Anlegen des ersten Kontos.
   Der Code wird am Ende der Installation in einem hervorgehobenen Kasten sowie
   bei `--status` unter „Einrichtungscode“ angezeigt.
2. Konto anlegen (E-Mail + Passwort ≥ 12 Zeichen), Firmendaten, Nummernkreis
   und optional ELSTER einrichten – siehe Upstream-Doku
   [Erste Schritte](https://haben.app/einrichtung.html).
3. **ERiC (ELSTER):** standardmäßig nicht installiert (Lizenz). Nachladen unter
   **Einstellungen › ELSTER › ERiC** oder `ERIC_AUTO_INSTALL=ja` in
   `/opt/haben/.env` + App neu starten (Zustimmung zu den Nutzungsbedingungen).
4. **Backup:** Der Dienst `backup` sichert täglich 03:15 Datenbank + Belege
   verschlüsselt mit restic. Für den Ernstfall `RESTIC_REPOSITORY` auf ein
   zweites System setzen (SFTP/S3/R2/rest/rclone, siehe
   [Upstream-Doku](https://haben.app/installation-backup.html)).
   **`AUTH_SECRET`, `ENCRYPTION_KEY` und `RESTIC_PASSWORD` unbedingt zusätzlich
   im Passwortmanager sichern** – ohne sie sind verschlüsselte Daten und Backups
   nicht wiederherstellbar.
5. Wiederherstellen (offizieller Weg): `docker compose stop app` und
   `docker compose run --rm restore latest`, danach `docker compose start app`
   (im CT unter `/opt/haben`).

## Update, Status, Deinstallieren

```bash
# Status: Service, Container, Health, Version, URL, Speicher
bash /root/haben-install.sh --status --id 120     # oder ohne --id per Hostname „haben“

# Update: Vorab-Backup, neue compose.yml + Images, Health-Check
bash /root/haben-install.sh --update --id 120

# Update auf festen Release-Tag
bash /root/haben-install.sh --update --id 120 --version 0.19.1

# Deinstallieren (löscht CT 120 inkl. Datenbank, Belegen, lokalem Backup!)
bash /root/haben-install.sh --uninstall --id 120 --yes
```

Alternativ direkt per One-Liner mit `--update` / `--status` / `--uninstall`.
Der Installer legt bei Installation/Update eine Kopie von sich unter
`/root/haben-install.sh` ab, damit die Befehle oben ohne erneuten Download
funktionieren (auch wenn der ursprüngliche One-Liner aus der Shell-History
nicht mehr da ist). Ein bereits vorhandener Container mit derselben ID wird
**nie überschrieben**: bei erneutem Installationsaufruf bietet der Installer
das Update an. Bricht eine Installation vorzeitig ab (z. B. SSH-Verbindung weg),
erkennt der Installer den unvollständigen Container und setzt die Installation
fort, statt ihn anzufassen oder zu überschreiben.

Hinweis: Da `compose.yml` die Image-Tags `:latest` nutzt, holt `--update` den
aktuellen Stand der Images. Für reproduzierbare Versionen `TAG=vx.y.z` setzen
und die Images in `compose.override.yml` pinnen (`tristanteu/haben:x.y.z` usw.).

## Sicherheit & Zugriff von außen

- **Unprivileged** CT (Standard), App-Container läuft schreibgeschützt mit
  `cap_drop: ALL` und `no-new-privileges`.
- DB-App-Rolle ist von der Eigentümerrolle getrennt (`haben_app` ohne
  Superuser/CREATEDB/CREATEROLE) – GoBD-Trigger bleiben auch bei einer
  App-Lücke geschützt.
- `.env` ist `0600` (root), `/root/haben-zugaenge-<CTID>.txt` ist `0600` (pro CT getrennt).
- **Port 8797 bzw. 3000 nicht direkt ins Internet freigeben:** dort gibt es kein
  HTTPS; für öffentlichen Betrieb `--domain` oder `--behind-proxy` nutzen.
- Einrichtung sofort abschließen (bis dahin ist `/setup` mit Einrichtungscode
  erreichbar). Nur 80/443 (Domain-Modus) bzw. den Reverse-Proxy-Port freigeben;
  SSH mit Schlüssel; starkes, einzigartiges Passwort + Passkeys (HTTPS nötig).
- Docker im CT veröffentlicht Ports an einer internen Firewall vorbei – im
  LAN-Betrieb ist Port 8797 im CT-Netz erreichbar; CT-Netz segmentieren.
- Vor Updates **Backup** (macht `--update` automatisch) und beachten, dass
  Haben **Beta** ist: Upstream-Migrationen lassen sich nicht zurückspielen.

## Bekannte Stolpersteine

| Thema | Problem | Lösung hier |
|---|---|---|
| HTTPS | Passkeys/PWA brauchen HTTPS; LAN-Modus hat keins | `--domain` (Caddy) oder `--behind-proxy --url https://…`; im LAN tut es Passwort-Anmeldung |
| Domain-Modus | Caddy bekommt kein Zertifikat, wenn DNS nicht auf CT-IP zeigt oder 80/443 nicht ankommen | Installer warnt bei falscher DNS; Ports 80/443 (und 443/udp) zum CT weiterleiten |
| Reverse Proxy | `X-Frame-Options: DENY` lässt PDF-Vorschauen leer; zu kleine Uploads | `SAMEORIGIN`, 50 MB, `X-Forwarded-For`, kein Cache; Details in Upstream-Doku |
| LXC/Docker | Docker braucht `nesting=1,keyctl=1` | setzt der Installer; unprivileged getestet |
| ERiC | nur Linux x86_64; nicht im Image (Lizenz); arm64 nur emuliert | Default aus; `--eric` oder UI-Download; arm64-Warnung im Installer |
| PostgreSQL 19 | Major-Upgrade kann beim ersten Start nach Image-Update Minuten dauern | `healthcheck` hat `start_period: 10m`, Installer wartet auf Health |
| DHCP | `BETTER_AUTH_URL` muss zur aufgerufenen IP passen, sonst Login-/Passkey-Fehler | `url-sync.sh` aktualisiert bei Boot; statische IP empfohlen |
| Docker-Pull | Fortschrittsausgabe pro Layer ist über SSH sehr langsam | Installer nutzt `docker compose pull --quiet` mit Log unter `/var/log/haben-pull.log` |
| Storage knapp | Thin-Pool frei < Disk + 4 GB Puffer → Fallback auf `local` (dir) mit Warnung | `--rootfs 16` wählen (passt eher in den Thin-Pool) oder Thin-Pool aufräumen; Host-Root-Disk im Blick behalten |
| Backup | Lokales Volume liegt im selben CT wie die Daten | `RESTIC_REPOSITORY` extern setzen (SFTP/S3/R2/rest); Keys extern sichern |
| Beta | Datenmodell/Migrationen ändern sich, kein Rollback | Vor jedem Update Backup (macht `--update`), Release-Tag ggf. pinnen |

## Tests & Live-Nachweis

- `bash -n install/haben.sh` + `shellcheck -S warning` → sauber.
- **Mock-Harness:** `bash harness/run.sh` → **203/203 bestanden** (Hilfe/Argumente,
  LAN-/Domain-/Proxy-Modus, `.env`-Secrets, Override-Dateien, Rollen-Anlage,
  Update inkl. Backup-Fehler/`--force`/`--version`, Status, Uninstall,
  Storage-/Template-Wahl, Fehlerkette, API-Fallback, **Wiederaufnahme nach
  Abbruch inkl. Erhalt vorhandener Secrets und `ALTER ROLE`-Passwortabgleich,
  Schutz fremder CTs**). Fixtures sind die echten `deploy/`-Dateien v0.19.1.
- **Veröffentlichter GitHub-One-Liner** (`HatchetMan111/HabenBuchhaltungServer`,
  Raw-URL HTTP 200, Download per `wget --no-cache --no-cookies --header=…`):
  - **Frischer CT 120** auf ProxSmartHome (`10.120.1.11`, PVE 9.1.1), Hostname
    `haben`, Debian 13, 2 vCPU / 4096 MB / 20 GB, `features: nesting=1,keyctl=1`,
    `onboot: 1`, unprivileged.
  - Interaktiver Lauf mit den Defaults (Enter für CT-ID, CPU, RAM, Disk, LAN,
    Port, DHCP, unprivileged, Passwort) legte CT 120 an, installierte Docker und
    startete die Installation. Wegen hoher Host-Last riss mein SSH-Timeout den
    Test ab; der **zweite Aufruf desselben One-Liners** erkannte die
    unvollständige Installation automatisch, setzte sie fort (vorhandene Secrets
    inkl. DB-Passwort blieben erhalten, `ALTER ROLE`-Abgleich) und lief durch:
    `Haben – Installation abgeschlossen`, URL **http://10.120.1.46:8797**,
    `Health-Check: {"status":"pass"}` nach ~6 s.
  - Dabei gefundene und behobene Bugs: nicht expandiertes `\${app_pw}` im
    `ALTER ROLE`-SQL, Verwerfen vorhandener Secrets bei Wiederaufnahme,
    `systemctl start` als No-op bei bereits aktiver Oneshot-Unit (jetzt
    `systemctl restart`), Zugangsdatei überschrieb fremde CTs (jetzt pro CT-ID).
  - `systemd`: aktiv und enabled; Container `db`, `app`, `backup` running/healthy;
    `/setup` HTTP 200, `/login` → 307 auf `/setup`.
  - **Reboot-Test:** `pct reboot 120` → Health nach ~18 s wieder `pass`,
    `onboot=1`, systemd `active`, alle Container laufen.
  - `/root/haben-install.sh` wird vom One-Liner selbst aus GitHub aktualisiert
    (MD5 identisch zum Repo) und `--status --id 120` zeigt CT, Version, URL,
    **Einrichtungscode**, Container, Health und Speicher.
- **Frühere Live-Prüfung (CT 114, `local-lvm`, inzwischen mit Benutzerkonto):**
  Installation `--yes --id 114`, Update mit restic-Backup + **Test-Restore
  bestanden** (218 Tabellen, Kette bis Nr. 44), Reboot-Test inkl. `url-sync.sh`
  (absichtlich verfälschte `HABEN_PUBLIC_URL` wurde korrekt zurückgesetzt),
  getrennte Rollen (`haben` Owner, `haben_app` LOGIN-only), Mobile-Check mit
  Playwright/Chromium (`is_mobile`, `has_touch`, DPR 3) auf `/setup`, `/login`,
  `/` bei **320/360/375/390/414/430 px**: kein horizontaler Overflow
  (`scrollWidth <= innerWidth`, `scrollX == 0`), alle sichtbaren Inputs 16 px,
  keine überstehenden Elemente. (Upstream setzt kein `overflow-x: clip` /
  `overscroll-behavior-x: none` auf `<html>`; funktional gab es in keiner Breite
  Overflow – Upstream-CSS, nicht Teil dieses Installers.)
- **Storage-Hinweis aus dem Live-Lauf:** Da der Thin-Pool `local-lvm` nur noch
  ~20,3 GB frei hatte (< 20 GB Disk + 4 GB Puffer), wählte der Installer mit
  Warnung `local` (dir) und legte die 20-GB-Disk dort an. Auf Hosts mit knappem
  Thin-Pool ggf. `--rootfs 16` (passt in den Thin-Pool) oder Platz schaffen.
- Nicht live getestet (Mock/Harness geprüft): Domain-Modus mit echtem
  Let's-Encrypt-Zertifikat (keine öffentliche Test-Domain) und `--eric`
  (300-MB-Download von ELSTER).

Log-Auszug (CT 120, gekürzt):

```
⚠  Container 120 existiert, die Installation ist aber unvollständig (ohne /opt/haben/.env).
✔  Ziel-Release: v0.19.1 (Speicherstadt/haben)
ℹ  Setze unvollständige Installation in CT 120 fort (vorhandene Secrets bleiben erhalten) ...
✔  Docker Compose 5.8.1 (≥ 2.23)
✔  PostgreSQL bereit
ALTER ROLE
Rolle haben_app existiert bereits (Passwort abgeglichen).
✔  Datenbankrollen getrennt (haben = Eigentümer, haben_app = App)
✔  Images geladen
✔  systemd-Unit haben.service ist aktiv
✔  Container laufen: db, app, backup
✔  Health-Check: {"status":"pass"} (nach ~6 s)
✔  Health von außen erreichbar: http://10.120.1.46:8797/api/health
✔  Zugangsdaten gespeichert: /root/haben-zugaenge-120.txt (0600)
```

## Lizenz

- **Installer & Harness:** MIT (siehe `LICENSE`).
- **Haben:** AGPL-3.0 (`Speicherstadt/haben`). Die Images werden unverändert
  von Docker Hub (`tristanteu/haben*`) bezogen; ERiC wird nicht mitgeliefert und
  darf nur nach Zustimmung zu den ELSTER-Nutzungsbedingungen geladen werden.
