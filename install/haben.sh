#!/usr/bin/env bash
# =============================================================================
#  🧾 Haben – One-Click-Installer (Proxmox VE, LXC)
#  https://github.com/HatchetMan111/HabenBuchhaltungServer
#
#  Installiert Haben (https://github.com/Speicherstadt/haben, AGPL-3.0) als
#  unprivilegierten LXC-Container: selbst gehostete Buchhaltung für
#  Freiberufler, Selbstständige und kleine GmbHs/UGs – E-Rechnung (ZUGFeRD,
#  XRechnung), Belege, Bankabgleich, EÜR/Bilanz, ELSTER-Anbindung, GoBD.
#
#  Architektur im Container:
#    - Docker CE + Compose-Plugin aus dem offiziellen Docker-Apt-Repo
#      (Features nesting=1,keyctl=1; kein GPU-/Kernel-Modul nötig)
#    - Offizieller Upstream-Stack aus dem letzten GitHub-Release (deploy/):
#      4 Container – tristanteu/haben (App, Port 3000), tristanteu/haben-db
#      (PostgreSQL 19), tristanteu/haben-backup (restic, täglich 03:15),
#      caddy:2 (HTTPS). Kein Build im CT, keine Secrets im Repo.
#    - Drei Betriebsmodi:
#        lan    (Default) App direkt auf http://<CT-IP>:8797, Caddy aus.
#               Passkeys/PWA brauchen HTTPS und gehen im LAN-Modus nicht;
#               Passwort-Anmeldung funktioniert.
#        domain --domain haben.example.de: mitgelieferter Caddy holt das
#               Let's-Encrypt-Zertifikat (Ports 80/443 müssen ankommen).
#        proxy  --behind-proxy --url https://haben.example.de: Caddy aus,
#               App auf Port 8797 für einen externen Reverse Proxy.
#    - Getrennte Datenbankrollen (haben = Eigentümer/Migration, haben_app =
#      App), Secrets automatisch erzeugt, .env 0600, url-sync.sh hält die
#      öffentliche Adresse bei DHCP-Wechsel aktuell, systemd-Unit haben.service.
#    - ERiC (ELSTER) ist aus Lizenzgründen nicht enthalten: standardmäßig aus,
#      per --eric beim Start nachladen (Zustimmung zu den ELSTER-Bedingungen)
#      oder später unter Einstellungen › ELSTER › ERiC herunterladen.
#
#  Installation (auf dem Proxmox-Host als root):
#    bash -c "$(wget --no-cache --no-cookies --header="Cache-Control: no-cache" -qLO - https://raw.githubusercontent.com/HatchetMan111/HabenBuchhaltungServer/main/install/haben.sh)"
#
#  Mit Optionen (direkt hinter dem schließenden Anführungszeichen):
#    ... " --id 113 --domain haben.example.de
#    ... " --id 113 --behind-proxy --url https://haben.example.de
#    ... " --id 113 --ip 10.120.1.60/24 --gateway 10.120.1.1 --eric
#
#  Update / Status / Deinstall / Debug:
#    ... " --update | ... " --status | ... " --uninstall | ... " --debug
# =============================================================================

# shellcheck disable=SC1111  # deutsche Anführungszeichen („…“) sind Absicht
set -Eeuo pipefail

# ── Defaults ────────────────────────────────────────────────────────────────
INSTALLER_VERSION="1.0.0"
APP_NAME="Haben"
APP_SLUG="haben"
UPSTREAM_OWNER="Speicherstadt"
UPSTREAM_REPO="haben"
UPSTREAM_LICENSE="AGPL-3.0"
FALLBACK_VERSION="v0.19.1"          # Fallback, wenn GitHub-Release-API nicht antwortet

# Pfade (per env überschreibbar – der Mock-Harness nutzt das)
APP_DIR="${APP_DIR:-/opt/haben}"
SERVICE_NAME="${SERVICE_NAME:-haben}"
UNIT_PATH="${UNIT_PATH:-/etc/systemd/system/haben.service}"
HEALTH_PATH="/api/health"
MODE_FILE="${APP_DIR}/mode"
VERSION_FILE="${APP_DIR}/version"
PORT_FILE="${APP_DIR}/port"
CRED_FILE="${CRED_FILE:-}"

# Host-/CT-Einstellungen (Defaults per Umgebungsvariable überschreibbar)
CT_ID="${CT_ID:-${CTID:-}}"            # leer = nächste freie ID
CT_HOSTNAME="${CT_HOSTNAME:-$APP_SLUG}"
CT_STORAGE="${CT_STORAGE:-${STORAGE:-}}"   # leer = automatisch (Thin-Pool zuerst)
CT_ROOTFS="${CT_ROOTFS:-${DISK:-20}}"      # GB – OS + Docker + Images + Belege/Backups
CT_CORES="${CT_CORES:-${CPU:-2}}"          # vCPU – App + Postgres + Caddy + Backup
CT_MEMORY="${CT_MEMORY:-${RAM:-4096}}"     # MB – App (Empfehlung mem_limit 2g) + Postgres + Rest
CT_SWAP="${CT_SWAP:-${SWAP:-2048}}"        # MB Puffer für Pull-/Start-Spitzen
CT_BRIDGE="${CT_BRIDGE:-${BRIDGE:-vmbr0}}"
CT_IP="${CT_IP:-${STATIC_IP:-dhcp}}"       # dhcp oder CIDR, z. B. 10.120.1.60/24
CT_GATEWAY="${CT_GATEWAY:-${GATEWAY:-}}"   # nur bei statischer IP nötig
CT_PASSWORD="${CT_PASSWORD:-}"             # leer = automatisch generieren
CT_SSHKEY="${CT_SSHKEY:-}"                 # Pfad ODER URL zu einer Public-Key-Datei (optional)
UNPRIV="${UNPRIV:-1}"                      # 0 nur mit --privileged (nicht empfohlen)
SSH_KEY_FILE=""

# Betriebsmodus / Netzwerk
PORT="${PORT:-8797}"                       # veröffentlichter App-Port (innen 3000)
DOMAIN="${DOMAIN:-}"                       # FQDN für den Caddy/HTTPS-Modus
BEHIND_PROXY="${BEHIND_PROXY:-0}"          # 1 = externer Reverse Proxy, Caddy aus
PUBLIC_URL="${PUBLIC_URL:-}"               # öffentliche URL im Proxy-Modus (https://…)
MODE="lan"                                 # lan | domain | proxy (abgeleitet)
ERIC_AUTO="${ERIC_AUTO:-0}"                # 1 = ERiC beim Start nachladen (Lizenzzustimmung!)
VERSION="${HABEN_VERSION:-}"               # leer = neueste Version von GitHub

# Aktionen
UPDATE=false
UNINSTALL=false
STATUS_CHECK=false
FORCE=false
ASSUME_YES=false
NON_INTERACTIVE=false
INTERACTIVE=false

TMP_DIR=""
LOG_FILE="${HABEN_LOG_FILE:-/tmp/${APP_SLUG}-installer-$(date +%Y%m%d-%H%M%S).log}"
CT_IP_RESOLVED=""
TEMPLATE_VOLID=""
TPL_STORAGE=""
ARCH=""
RESOLVED_TAG=""
SELF_PATH=""

# Der fertige Einzeiler für Hinweise/Fehlerausgaben – exakt kopierbar.
# shellcheck disable=SC2016  # Absicht: Literal, das zum Ausgeben gedacht ist
ONE_LINER='bash -c "$(wget --no-cache --no-cookies --header="Cache-Control: no-cache" -qLO - https://raw.githubusercontent.com/HatchetMan111/HabenBuchhaltungServer/main/install/haben.sh)"'

# ── Farben & Logging ───────────────────────────────────────────────────────
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
BLUE='\033[0;34m'; CYAN='\033[0;36m'; NC='\033[0m'; BOLD='\033[1m'

info()  { echo -e "${BLUE}ℹ${NC}  $1"; }
ok()    { echo -e "${GREEN}✔${NC}  $1"; }
warn()  { echo -e "${YELLOW}⚠${NC}  $1"; }
err()   { echo -e "${RED}✘${NC}  $1" >&2; }
die()   { err "$1"; exit 1; }
header(){ echo -e "\n${CYAN}${BOLD}━━━ $1 ━━━${NC}"; }

# ── Vollständiges Log mitschneiden (Debugging-Anforderung) ─────────────────
mkdir -p "$(dirname "$LOG_FILE")" 2>/dev/null || true
exec > >(tee "$LOG_FILE") 2>&1

# ── Cleanup & Fehlerkette ──────────────────────────────────────────────────
cleanup() {
    if [[ -n "${TMP_DIR:-}" && -d "$TMP_DIR" ]]; then
        rm -rf "$TMP_DIR"
    fi
}
trap cleanup EXIT

on_error() {
    local ec=$1 line=$2 cmd=$3
    err "Installationsfehler – Exit-Code ${ec} in Zeile ${line}"
    err "Fehlgeschlagener Befehl: ${cmd}"
    if [[ -f "$LOG_FILE" ]]; then
        info "Letzte Logzeilen (${LOG_FILE}):"
        tail -n 30 "$LOG_FILE" | sed 's/^/    /' || true
    fi
    if [[ -n "${CT_ID:-}" ]] && pct status "$CT_ID" &>/dev/null; then
        info "Container-Diagnose (Stack, Service, Logs):"
        pct exec "$CT_ID" -- bash -c '
            cd /opt/haben 2>/dev/null || exit 0
            echo "--- docker compose ps -a ---"
            timeout 20 docker compose -f compose.yml -f compose.override.yml ps -a 2>&1 || true
            echo "--- docker compose logs (letzte 40 Zeilen je Dienst) ---"
            for svc in app db backup caddy; do
                echo "### $svc"
                timeout 20 docker compose -f compose.yml -f compose.override.yml logs --tail 40 "$svc" 2>&1 || true
            done
            echo "--- systemctl status haben ---"
            systemctl status haben --no-pager -l 2>&1 | tail -n 15 || true
            echo "--- /var/log/haben-setup.log ---"
            tail -n 25 /var/log/haben-setup.log 2>/dev/null || true
        ' 2>/dev/null | sed 's/^/    /' || true
        info "Container $CT_ID wurde NICHT gelöscht – Inspektion: pct enter $CT_ID"
        info "Aufräumen: pct stop $CT_ID && pct destroy $CT_ID --purge"
    fi
    info "Vollständiges Log: $LOG_FILE"
    info "Neu ausführen mit vollem bash -x-Trace (exakter Befehl):"
    echo "    ${ONE_LINER} --debug"
    exit "$ec"
}
trap 'on_error $? $LINENO "$BASH_COMMAND"' ERR

# Debug-Modus schon vor dem Argument-Parsen (bash -c setzt $0 auf "--debug")
if [[ "${1:-}" == "--debug" || "$0" == "--debug" ]]; then
    set -x
fi

# ── Hilfe ──────────────────────────────────────────────────────────────────
print_help() {
    cat <<EOF
HabenBuchhaltungServer-Installer v${INSTALLER_VERSION} (Proxmox VE, LXC)

Installiert ${APP_NAME} (${UPSTREAM_OWNER}/${UPSTREAM_REPO}, ${UPSTREAM_LICENSE}) als
unprivilegierten LXC-Container mit Docker Compose. Standard: LAN-Modus
(http://<CT-IP>:${PORT}); für HTTPS/Passkeys --domain nutzen.

Aufruf:
  bash $0 [Optionen]

Aktionen:
  --update             Vorhandene Installation aktualisieren (Backup, Pull, Neustart)
  --status             Zustand, Health-Check, Version und URL anzeigen
  --uninstall          Container + Daten löschen (braucht --yes)
  --debug              Vollständiger bash -x-Trace
  --yes, -y            Keine Rückfragen; Defaults/Umgebungsvariablen verwenden
  --non-interactive    Wie --yes (Automation)
  --force              Bei --update: fehlgeschlagenes Vorab-Backup überspringen
  -h, --help           Diese Hilfe

Container:
  --id, --ctid <ID>    CT-ID (Default: nächste freie ID)
  --hostname <NAME>    Hostname im CT (Default: ${APP_SLUG})
  --storage <NAME>     Storage für rootfs (Default: Thin-Pool zuerst)
  --rootfs <GB>        Disk-Größe (Default: ${CT_ROOTFS} GB, min. 12)
  --cores <N>          CPU-Kerne (Default: ${CT_CORES})
  --memory <MB>        RAM (Default: ${CT_MEMORY} MB, min. 2048)
  --swap <MB>          Swap (Default: ${CT_SWAP} MB)
  --bridge <BR>        Netzwerk-Bridge (Default: ${CT_BRIDGE})
  --ip <CIDR|dhcp>     IP-Adresse (Default: dhcp)
  --gateway <IP>       Gateway (bei statischer IP)
  --password <PW>      Root-Passwort im CT (Default: generieren)
  --sshkey <PFAD|URL>  Public-Key-Datei für /root/.ssh/authorized_keys
  --privileged         Privilegierten Container erstellen (nicht empfohlen)

Haben / Netz:
  --port <PORT>        App-Port im LAN/Proxy-Modus (Default: ${PORT})
  --domain <FQDN>      Mitgelieferter Caddy + Let's Encrypt auf Port 80/443
  --behind-proxy       Externen Reverse Proxy nutzen (Caddy aus)
  --url <URL>          Öffentliche HTTPS-URL bei --behind-proxy (https://…)
  --eric               ERiC beim ersten Start von download.elster.de laden
                       (Zustimmung zu den Nutzungsbedingungen von ERiC)
  --version <TAG>      Upstream-Release-Tag (Default: neuestes Release)

Umgebungsvariablen (für --non-interactive):
  CTID/CT_ID CPU/RAM/DISK STORAGE STATIC_IP GATEWAY BRIDGE CT_PASSWORD
  PORT DOMAIN BEHIND_PROXY PUBLIC_URL ERIC_AUTO UNPRIV

Beispiele:
  bash -c "\$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/HabenBuchhaltungServer/main/install/haben.sh)"
  bash -c "\$(wget -qLO - …)" --domain haben.example.de --id 113
  bash -c "\$(wget -qLO - …)" --behind-proxy --url https://haben.example.de
  bash -c "\$(wget -qLO - …)" --ip 10.120.1.60/24 --gateway 10.120.1.1 --yes
EOF
}

# ── Hilfsfunktionen ────────────────────────────────────────────────────────
next_free_id() {
    local id="" used
    if command -v pvesh >/dev/null 2>&1; then
        id=$(pvesh get /cluster/nextid 2>/dev/null | tr -d '[:space:]"' || true)
    fi
    if [[ "$id" =~ ^[0-9]+$ && "$id" -ge 100 ]]; then
        echo "$id"
        return 0
    fi
    used=$({ pct list 2>/dev/null; qm list 2>/dev/null; } | awk 'NR>1 {print $1}' || true)
    id=100
    while grep -qx "$id" <<< "$used"; do
        id=$((id + 1))
    done
    echo "$id"
}

find_free_id() { next_free_id; }

ct_hostname_of() {
    pct config "$1" 2>/dev/null | awk -F': ' '$1 == "hostname" {print $2}' || true
}

find_ct_id_by_hostname() {
    local id
    id=$(pct list 2>/dev/null | awk -v h="$CT_HOSTNAME" '$NF==h {print $1; exit}' || true)
    if [[ -n "$id" ]]; then
        echo "$id"
        return 0
    fi
    for id in $(pct list 2>/dev/null | awk 'NR>1 {print $1}' || true); do
        if [[ "$(ct_hostname_of "$id")" == "$CT_HOSTNAME" ]]; then
            echo "$id"
            return 0
        fi
    done
    return 0
}

resolve_ct_id() {
    if [[ -n "$CT_ID" ]]; then
        return 0
    fi
    CT_ID=$(find_ct_id_by_hostname)
    [[ -n "$CT_ID" ]] || die "Kein Container mit Hostname '${CT_HOSTNAME}' gefunden. Bitte --id <CTID> angeben."
}

get_ct_ip() {
    local id="$1"
    if [[ "$CT_IP" != "dhcp" && -n "$CT_IP" ]]; then
        echo "${CT_IP%%/*}"
        return 0
    fi
    pct exec "$id" -- hostname -I 2>/dev/null | awk '{print $1}' || true
}

wait_for_ct_network() {
    local id="$1" tries=0 ip=""
    info "Warte auf Netzwerk im Container (DHCP) ..."
    while true; do
        ip=$(pct exec "$id" -- hostname -I 2>/dev/null | awk '{print $1}' || true)
        if [[ -n "$ip" ]]; then
            ok "Container-IP: $ip"
            return 0
        fi
        tries=$((tries + 1))
        if [[ $tries -ge 60 ]]; then
            err "Container hat nach 60 s keine IP bekommen."
            info "Prüfe: pct exec $id -- ip a   und DHCP am Bridge-Interface ($CT_BRIDGE)"
            return 1
        fi
        sleep 1
    done
}

verify_ct_dns() {
    local id="$1" ok_count=0 tries=0
    info "Prüfe DNS im Container (3x hintereinander) ..."
    while true; do
        if pct exec "$id" -- getent hosts github.com >/dev/null 2>&1; then
            ok_count=$((ok_count + 1))
            if [[ $ok_count -ge 3 ]]; then
                ok "DNS im Container funktioniert (3x bestätigt)"
                return 0
            fi
        else
            ok_count=0
        fi
        tries=$((tries + 1))
        if [[ $tries -ge 10 ]]; then
            break
        fi
        sleep 2
    done
    local host_ns ns_list
    host_ns=$(grep -h '^nameserver' /etc/resolv.conf 2>/dev/null | awk '{print $2}' | grep -v '^127\.' | head -1 || true)
    ns_list="1.1.1.1 8.8.8.8 9.9.9.9"
    if [[ -n "$host_ns" ]]; then
        ns_list="$host_ns $ns_list"
    fi
    warn "DNS im Container defekt – schreibe Fallback-Nameserver ($ns_list) nach /etc/resolv.conf"
    pct exec "$id" -- sh -c "printf 'nameserver %s\n' $ns_list > /etc/resolv.conf"
    pct exec "$id" -- bash -c 'mkdir -p /etc/dhcp/dhclient-enter-hooks.d && printf "make_resolv_conf() { :; }\n" > /etc/dhcp/dhclient-enter-hooks.d/no-dns'
    if pct exec "$id" -- getent hosts github.com >/dev/null 2>&1; then
        ok "DNS-Fallback aktiv und gegen DHCP-Überschreiben geschützt – Auflösung funktioniert"
        return 0
    fi
    die "DNS im Container weiterhin ohne Funktion (auch mit Fallback).
  Prüfe: pct exec $id -- cat /etc/resolv.conf && pct exec $id -- ping -c2 1.1.1.1
  Firewall/Router: ausgehende DNS-Anfragen (Port 53) am Bridge-Netz erlauben."
}

ensure_ct_running() {
    local ct_id="$1"
    local state
    state=$(pct status "$ct_id" 2>/dev/null || echo "unknown")
    state="${state#status: }"
    if [[ "$state" == *"running"* ]]; then
        return 0
    fi
    warn "Container $ct_id läuft nicht (Status: ${state}) – starte ihn ..."
    pct start "$ct_id" 2>&1 | tail -2 || true
    info "Warte auf Netzwerk des Containers ..."
    local i ip=""
    for i in $(seq 1 60); do
        ip=$(pct exec "$ct_id" -- hostname -I 2>/dev/null | tr -d ' \n' || true)
        if [[ -n "$ip" ]]; then
            ok "Container läuft (IP: ${ip%% *})"
            return 0
        fi
        sleep 1
    done
    die "Container $ct_id hat nach 60 s keine IP (Bridge/Netz prüfen: pct exec $ct_id -- ip a)"
}

host_arch() {
    case "$(uname -m 2>/dev/null || echo unbekannt)" in
        x86_64|amd64)    echo "amd64" ;;
        aarch64|arm64)   echo "arm64" ;;
        *)               echo "" ;;
    esac
}

verify_ct_started() {
    local id="$1" state out=""
    state=$(pct status "$id" 2>/dev/null | awk '{print $2}' || true)
    if [[ "$state" == "running" ]]; then
        ok "Container $id läuft (Status: running)"
        return 0
    fi
    warn "Container $id läuft NICHT (Status: ${state:-unbekannt}) – 'pct create --start 1' hat es nicht gestartet."
    out=$(pct start "$id" 2>&1 || true)
    while IFS= read -r line; do
        echo "    $line"
    done <<< "$out"
    if pct status "$id" 2>/dev/null | grep -q 'status: running'; then
        warn "Container $id läuft nach manuellem pct start – fahre fort."
        return 0
    fi
    die "Container $id startet nicht.
  pct start sagte: ${out:-<keine Ausgabe>}
  Häufigste Ursache: Template-Architektur ≠ Host-Architektur ($(uname -m) → $(host_arch || echo unbekannt)).
  Manuell prüfen: pct start $id && pct status $id"
}

# ── Storage: Thin-Pools vor dir-Storages, mit Platzprüfung ────────────────
storage_rank() {
    case "$1" in
        lvmthin)                     echo 0 ;;
        zfspool)                     echo 1 ;;
        btrfs)                       echo 2 ;;
        lvm)                         echo 3 ;;
        cephfs)                      echo 4 ;;
        rbd)                         echo 5 ;;
        nfs|cifs|glusterfs|sheepdog) echo 6 ;;
        dir)                         echo 9 ;;
        *)                           echo 7 ;;
    esac
}

size_to_mb() {
    local v="$1" unit n
    if [[ "$v" =~ ^[0-9]+$ ]]; then
        echo $(( v / 1024 ))
        return 0
    fi
    unit="${v: -1}"
    n="${v%[A-Za-z]}"
    n="${n%%.*}"
    if ! [[ "$n" =~ ^[0-9]+$ ]]; then
        echo 0
        return 0
    fi
    case "$unit" in
        K|k) echo $(( n / 1024 )) ;;
        M|m) echo "$n" ;;
        G|g) echo $(( n * 1024 )) ;;
        T|t) echo $(( n * 1024 * 1024 )) ;;
        *)   echo 0 ;;
    esac
}

storage_avail_kib() {
    local -a c=()
    read -r -a c <<< "${1:-}" || true
    if [[ "${c[2]:-}" == "active" || "${c[2]:-}" == "inactive" ]]; then
        echo "${c[5]:-}"
    else
        echo "${c[4]:-}"
    fi
}

detect_storage() {
    local out="" best="" best_rank=99 best_avail=-1
    local line name type avail mb rank
    local -a c=()
    local need_mb=$(( (CT_ROOTFS + 4) * 1024 ))
    out=$(pvesm status --content rootdir 2>/dev/null || true)
    if [[ -z "$out" ]]; then
        out=$(pvesm status 2>/dev/null || true)
    fi
    while IFS= read -r line; do
        [[ -n "$line" ]] || continue
        read -r -a c <<< "$line" || true
        name="${c[0]:-}"; type="${c[1]:-}"
        if [[ -z "$name" || "$name" == "Name" || "$line" == *error* ]]; then
            continue
        fi
        avail=$(storage_avail_kib "$line")
        mb=$(size_to_mb "$avail")
        if [[ "$mb" -lt "$need_mb" ]]; then
            warn "Storage '${name}' (${type}) hat nur ${mb} MB frei (< ${need_mb} MB für ${CT_ROOTFS} GB + Puffer) – übersprungen." >&2
            continue
        fi
        rank=$(storage_rank "$type")
        if [[ $rank -lt $best_rank || ( $rank -eq $best_rank && $mb -gt $best_avail ) ]]; then
            best="$name"
            best_rank=$rank
            best_avail=$mb
        fi
    done <<< "$out"
    echo "$best"
}

storage_free_mb() {
    local storage="$1" line avail
    line=$(pvesm status 2>/dev/null | awk -v s="$storage" '$1==s {print; exit}' || true)
    avail=$(storage_avail_kib "$line")
    size_to_mb "${avail:--}"
}

find_template_storage() {
    local s=""
    s=$(pvesm status --content vztmpl 2>/dev/null | awk 'NR>1 && $1=="local" {print $1; exit}' || true)
    if [[ -z "$s" ]]; then
        s=$(pvesm status --content vztmpl 2>/dev/null | awk 'NR>1 {print $1; exit}' || true)
    fi
    echo "${s:-local}"
}

pick_template_name() {
    # Debian 13 bevorzugt, Fallback 12 – exakt passend zur Host-Architektur
    local arch="$1" out="" ver tpl=""
    out=$(pveam available --section system 2>/dev/null || true)
    for ver in 13 12; do
        tpl=$(printf '%s\n' "$out" \
            | awk -v v="$ver" -v a="$arch" '$2 ~ ("^debian-" v "-standard_.*_" a "\\.tar\\.[a-z]+$") {print $2}' \
            | sort -V | tail -n1 || true)
        if [[ -n "$tpl" ]]; then
            echo "$tpl"
            return 0
        fi
    done
    return 1
}

# ── Upstream-Release ───────────────────────────────────────────────────────
resolve_release_tag() {
    local want="${1:-}" json="" tag="" url=""
    if [[ -n "$want" ]]; then
        tag="${want#v}"
        for cand in "v${tag}" "${tag}"; do
            if curl -fsSL --max-time 15 -o /dev/null "https://raw.githubusercontent.com/${UPSTREAM_OWNER}/${UPSTREAM_REPO}/${cand}/deploy/compose.yml" 2>/dev/null; then
                echo "$cand"
                return 0
            fi
        done
        return 1
    fi
    json=$(curl -fsSL --max-time 15 "https://api.github.com/repos/${UPSTREAM_OWNER}/${UPSTREAM_REPO}/releases/latest" 2>/dev/null || true)
    tag=$(printf '%s' "$json" | sed -n 's/.*"tag_name"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -1)
    if [[ ! "$tag" =~ ^[A-Za-z0-9._-]+$ ]]; then
        url=$(curl -fsSL --max-time 15 -o /dev/null -w '%{url_effective}' "https://github.com/${UPSTREAM_OWNER}/${UPSTREAM_REPO}/releases/latest" 2>/dev/null || true)
        tag="${url##*/}"
    fi
    if [[ ! "$tag" =~ ^[A-Za-z0-9._-]+$ ]]; then
        tag="$FALLBACK_VERSION"
    fi
    echo "$tag"
}

download_release_files() {
    # $1 = Zielordner, $2 = Tag
    local dir="$1" tag="$2" base
    mkdir -p "$dir"
    base="https://raw.githubusercontent.com/${UPSTREAM_OWNER}/${UPSTREAM_REPO}/${tag}/deploy"
    curl -fsSL --retry 3 --retry-delay 2 --max-time 30 "${base}/compose.yml" -o "$dir/compose.yml"
    curl -fsSL --retry 3 --retry-delay 2 --max-time 30 "${base}/compose.env.example" -o "$dir/compose.env.example"
    [[ -s "$dir/compose.yml" ]] || die "compose.yml für Tag ${tag} ist leer."
    [[ -s "$dir/compose.env.example" ]] || die "compose.env.example für Tag ${tag} ist leer."
    grep -q 'tristanteu/haben' "$dir/compose.yml" || die "compose.yml für Tag ${tag} sieht nicht nach Haben aus."
    grep -q '^DOMAIN=' "$dir/compose.env.example" || die "compose.env.example für Tag ${tag} enthält kein DOMAIN=."
    ok "Upstream-Dateien geladen (Tag ${tag})"
}

# ── .env setzen (sicher für Sonderzeichen) ────────────────────────────────
set_env_value() { # <datei> <key> <value>
    local file="$1" key="$2" val="$3" tmp="${1}.tmp"
    if grep -q "^${key}=" "$file"; then
        K="$key" V="$val" awk 'BEGIN{k=ENVIRON["K"];v=ENVIRON["V"]} $0 ~ "^" k "=" {print k "=" v; next} {print}' "$file" > "$tmp"
        mv "$tmp" "$file"
    else
        printf '%s=%s\n' "$key" "$val" >> "$file"
    fi
}

# ── Modus-/Options-Validierung ─────────────────────────────────────────────
valid_fqdn() {
    [[ "$1" =~ ^[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?)+$ ]]
}

derive_domain_from_url() {
    local url="$1" host
    host="${url#https://}"
    host="${host%%/*}"
    host="${host%%:*}"
    echo "$host"
}

compute_mode() {
    if [[ "$BEHIND_PROXY" == "1" || "$BEHIND_PROXY" == "true" ]]; then
        MODE="proxy"
    elif [[ -n "$DOMAIN" ]]; then
        MODE="domain"
    else
        MODE="lan"
    fi
}

validate_options() {
    compute_mode

    # Proxy-Modus: öffentliche URL und Domain zusammenbringen
    if [[ "$MODE" == "proxy" ]]; then
        if [[ -z "$PUBLIC_URL" ]]; then
            if [[ -n "$DOMAIN" ]]; then
                PUBLIC_URL="https://${DOMAIN}"
            else
                die "Für --behind-proxy wird --url https://<domain> (oder --domain) benötigt."
            fi
        fi
        if [[ ! "$PUBLIC_URL" =~ ^https://[A-Za-z0-9.-]+(/[A-Za-z0-9._~/%+-]*)?$ ]]; then
            die "--url muss eine https://-Adresse ohne Port und Zugangsdaten sein, z. B. https://haben.example.de (erhalten: '${PUBLIC_URL}')."
        fi
        local url_host
        url_host=$(derive_domain_from_url "$PUBLIC_URL")
        if [[ -n "$DOMAIN" ]]; then
            if [[ "$DOMAIN" != "$url_host" ]]; then
                die "DOMAIN '${DOMAIN}' und --url '${PUBLIC_URL}' widersprechen sich (Host: ${url_host})."
            fi
        else
            DOMAIN="$url_host"
        fi
    elif [[ "$PUBLIC_URL" != "" && "$MODE" != "proxy" ]]; then
        die "--url gehört zu --behind-proxy. Für einen eigenen Domain-/Caddy-Betrieb bitte --domain <fqdn> nutzen."
    fi

    if [[ "$MODE" == "domain" || "$MODE" == "proxy" ]]; then
        DOMAIN="${DOMAIN,,}"
        valid_fqdn "$DOMAIN" || die "Ungültige Domain '${DOMAIN}' (erwartet z. B. haben.example.de, ohne https://)."
        [[ "$MODE" == "domain" ]] && PUBLIC_URL="https://${DOMAIN}"
    fi

    [[ "$PORT" =~ ^[0-9]+$ ]] && ((PORT >= 1024 && PORT <= 65535)) || die "Ungültiger Port '${PORT}' (1024–65535 erwartet)."
    for p in "$CT_ROOTFS" "$CT_CORES" "$CT_MEMORY" "$CT_SWAP"; do
        [[ "$p" =~ ^[0-9]+$ ]] || die "Ungültiger Zahlenwert: '${p}'"
    done
    ((CT_ROOTFS >= 12)) || die "--rootfs: mindestens 12 GB (OS + Docker + Images + Belege/Backups)."
    ((CT_MEMORY >= 2048)) || die "--memory: mindestens 2048 MB (Postgres + App; empfohlen 4096)."
    ((CT_MEMORY >= 4096)) || warn "--memory ${CT_MEMORY} MB ist knapp; empfohlen sind 4096 MB (App-Empfehlung mem_limit 2g + Postgres)."
    ((CT_CORES >= 1 && CT_CORES <= 64)) || die "--cores: zwischen 1 und 64."
    [[ "$UNPRIV" == "0" || "$UNPRIV" == "1" ]] || die "UNPRIV muss 0 oder 1 sein."
    if [[ "$CT_IP" != "dhcp" && ! "$CT_IP" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+/[0-9]{1,2}$ ]]; then
        die "--ip erwartet 'dhcp' oder CIDR wie 10.120.1.60/24 (erhalten: '${CT_IP}')."
    fi
    if [[ "$CT_IP" != "dhcp" && -n "$CT_GATEWAY" && ! "$CT_GATEWAY" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
        die "Ungültiges Gateway '${CT_GATEWAY}'."
    fi
    if [[ -n "$CT_SSHKEY" && "$CT_SSHKEY" != http://* && "$CT_SSHKEY" != https://* && ! -f "$CT_SSHKEY" ]]; then
        die "--sshkey: Datei nicht gefunden: ${CT_SSHKEY}"
    fi
}

# ── Interaktion ─────────────────────────────────────────────────────────────
ask() { # <prompt> <default> <zielvariable>
    local prompt="$1" default="$2" __var="$3" answer=""
    if [[ "$INTERACTIVE" != "1" || "$ASSUME_YES" == "true" || "$NON_INTERACTIVE" == "true" ]]; then
        printf -v "$__var" '%s' "$default"
        return
    fi
    if [[ -n "$default" ]]; then
        read -erp "${prompt} [${default}]: " answer || true
    else
        read -erp "${prompt}: " answer || true
    fi
    printf -v "$__var" '%s' "${answer:-$default}"
}

ask_yes_no() { # <prompt> <default: y|n>
    local prompt="$1" default="${2:-n}" answer=""
    if [[ "$INTERACTIVE" != "1" || "$ASSUME_YES" == "true" || "$NON_INTERACTIVE" == "true" ]]; then
        [[ "$default" == "y" ]]
        return
    fi
    if [[ "$default" == "y" ]]; then
        read -r -p "${prompt} [J/n]: " answer || true
        answer="${answer:-j}"
    else
        read -r -p "${prompt} [j/N]: " answer || true
        answer="${answer:-n}"
    fi
    [[ "$answer" =~ ^[jJyY]$ ]]
}

prompt_install() {
    [[ "$INTERACTIVE" == "1" ]] || return 0
    header "Installations-Parameter (Enter übernimmt den Vorschlag)"
    [[ -n "$CT_ID" ]] || CT_ID=$(find_free_id)
    ask "Container-ID" "$CT_ID" CT_ID
    ask "CPU-Kerne" "$CT_CORES" CT_CORES
    ask "RAM in MB" "$CT_MEMORY" CT_MEMORY
    ask "Disk in GB" "$CT_ROOTFS" CT_ROOTFS
    if [[ "$BEHIND_PROXY" == "1" ]]; then
        ask "Öffentliche HTTPS-Adresse (Reverse Proxy, z. B. https://haben.example.de)" "$PUBLIC_URL" PUBLIC_URL
    else
        ask "Domain für HTTPS (leer = LAN-Betrieb ohne HTTPS)" "$DOMAIN" DOMAIN
        if [[ -z "$DOMAIN" && "$PUBLIC_URL" == "" ]]; then
            ask "LAN-Port" "$PORT" PORT
        fi
    fi
    local ip_default="$CT_IP" ip_answer=""
    [[ "$ip_default" == "dhcp" ]] && ip_default=""
    ask "Statische IP (CIDR, leer = DHCP)" "$ip_default" ip_answer
    if [[ -n "$ip_answer" ]]; then
        CT_IP="$ip_answer"
        ask "Gateway" "$CT_GATEWAY" CT_GATEWAY
    else
        CT_IP="dhcp"
    fi
    if ask_yes_no "Unprivileged Container (empfohlen)?" y; then
        UNPRIV=1
    else
        UNPRIV=0
        warn "Privileged Container: mehr Rechte im Host-Kernel. Nur wenn die App es zwingend braucht."
    fi
    ask "Root-Passwort für den Container (leer = generieren)" "$CT_PASSWORD" CT_PASSWORD
}

# ── Argumente parsen ────────────────────────────────────────────────────────
parse_args() {
    local args=("$@")
    if [[ "$0" == -* ]]; then
        args=("$0" "$@")
    fi
    local i=0 arg val
    while [[ $i -lt ${#args[@]} ]]; do
        arg="${args[$i]}"
        case "$arg" in
            --id|--ctid)        CT_ID="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --hostname)         CT_HOSTNAME="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --storage)          CT_STORAGE="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --rootfs)           CT_ROOTFS="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --cores|cpu)        CT_CORES="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --memory|ram)       CT_MEMORY="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --swap)             CT_SWAP="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --bridge)           CT_BRIDGE="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --ip)               CT_IP="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --gateway)          CT_GATEWAY="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --password)         CT_PASSWORD="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --sshkey)           CT_SSHKEY="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --port)             PORT="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --domain)           DOMAIN="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --behind-proxy)     BEHIND_PROXY=1; i=$((i+1)) ;;
            --url)              PUBLIC_URL="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --eric)             ERIC_AUTO=1; i=$((i+1)) ;;
            --version)          VERSION="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --privileged)       UNPRIV=0; i=$((i+1)) ;;
            --force)            FORCE=true; i=$((i+1)) ;;
            --yes|-y)           ASSUME_YES=true; i=$((i+1)) ;;
            --non-interactive)  NON_INTERACTIVE=true; ASSUME_YES=true; i=$((i+1)) ;;
            --update)           UPDATE=true; i=$((i+1)) ;;
            --uninstall)        UNINSTALL=true; i=$((i+1)) ;;
            --status)           STATUS_CHECK=true; i=$((i+1)) ;;
            --debug|-x)         set -x; i=$((i+1)) ;;
            --)                 i=$((i+1)) ;;
            --help|-h)          print_help; exit 0 ;;
            *)
                if [[ "$arg" =~ ^[0-9]+$ ]]; then
                    die "Unerwartetes Argument '${arg}'. Container-ID bitte mit --id ${arg} angeben."
                fi
                die "Unbekannte Option: ${arg}  (--help zeigt alle Optionen)" ;;
        esac
    done

    local actions=0
    [[ "$UPDATE" == "true" ]] && actions=$((actions + 1))
    [[ "$UNINSTALL" == "true" ]] && actions=$((actions + 1))
    [[ "$STATUS_CHECK" == "true" ]] && actions=$((actions + 1))
    if [[ $actions -gt 1 ]]; then
        die "--update, --uninstall und --status schließen sich gegenseitig aus."
    fi
}

# ── Secrets & Dateien ───────────────────────────────────────────────────────
generate_secrets() {
    DB_PASSWORD=$(openssl rand -hex 24)
    APP_DB_PASSWORD=$(openssl rand -hex 24)
    AUTH_SECRET=$(openssl rand -base64 32 | tr -d '\n')
    ENCRYPTION_KEY=$(openssl rand -base64 32 | tr -d '\n')
    RESTIC_PASSWORD=$(openssl rand -base64 32 | tr -d '\n')
    SETUP_CODE=$(openssl rand -hex 8)
    [[ -z "$CT_PASSWORD" ]] && CT_PASSWORD=$(openssl rand -hex 8)
    return 0
}

load_existing_secrets() {
    # Für die Fortsetzung einer abgebrochenen Installation: vorhandene Werte aus
    # /opt/haben/.env übernehmen, damit z. B. das DB-Passwort zum initialisierten
    # Postgres-Volume passt (POSTGRES_PASSWORD wird nur beim ersten Start gesetzt).
    local envl
    envl=$(pct exec "$CT_ID" -- cat "${APP_DIR}/.env" 2>/dev/null || true)
    [[ -n "$envl" ]] || return 1
    DB_PASSWORD=$(printf '%s\n' "$envl" | sed -n 's/^DB_PASSWORD=//p' | head -n1 || true)
    APP_DB_PASSWORD=$(printf '%s\n' "$envl" | sed -n 's|^DATABASE_URL=postgres://haben_app:\([^@]*\)@db:5432/haben$|\1|p' | head -n1 || true)
    AUTH_SECRET=$(printf '%s\n' "$envl" | sed -n 's/^AUTH_SECRET=//p' | head -n1 || true)
    ENCRYPTION_KEY=$(printf '%s\n' "$envl" | sed -n 's/^ENCRYPTION_KEY=//p' | head -n1 || true)
    RESTIC_PASSWORD=$(printf '%s\n' "$envl" | sed -n 's/^RESTIC_PASSWORD=//p' | head -n1 || true)
    SETUP_CODE=$(printf '%s\n' "$envl" | sed -n 's/^HABEN_SETUP_CODE=//p' | head -n1 || true)
    return 0
}

write_env_file() { # <env-example> <ziel> <env-domain> <public-url>
    local src="$1" dst="$2" env_domain="$3" public_url="$4"
    cp "$src" "$dst"
    chmod 600 "$dst"
    set_env_value "$dst" DOMAIN "$env_domain"
    set_env_value "$dst" DB_PASSWORD "$DB_PASSWORD"
    set_env_value "$dst" DATABASE_URL "postgres://haben_app:${APP_DB_PASSWORD}@db:5432/haben"
    set_env_value "$dst" MIGRATION_DATABASE_URL "postgres://haben:${DB_PASSWORD}@db:5432/haben"
    set_env_value "$dst" AUTH_SECRET "$AUTH_SECRET"
    set_env_value "$dst" ENCRYPTION_KEY "$ENCRYPTION_KEY"
    set_env_value "$dst" RESTIC_PASSWORD "$RESTIC_PASSWORD"
    set_env_value "$dst" HABEN_SETUP_CODE "$SETUP_CODE"
    if [[ "$ERIC_AUTO" == "1" ]]; then
        set_env_value "$dst" ERIC_AUTO_INSTALL "ja"
    else
        set_env_value "$dst" ERIC_AUTO_INSTALL ""
    fi
    if [[ -n "$public_url" ]]; then
        set_env_value "$dst" HABEN_PUBLIC_URL "$public_url"
    fi
}

write_override_file() { # <ziel> <mode> <port> [public-url]
    local dst="$1" mode="$2" port="$3" public_url="${4:-}"
    case "$mode" in
        domain)
            cat > "$dst" <<EOF
# Generiert von HabenBuchhaltungServer Installer v${INSTALLER_VERSION} (Modus: domain)
# Caddy läuft mit Let's Encrypt auf Port 80/443. Die App ist zusätzlich nur
# lokal im Container auf 127.0.0.1:${port} erreichbar (Health-Check).
services:
  app:
    ports:
      - "127.0.0.1:${port}:3000"
EOF
            ;;
        proxy)
            cat > "$dst" <<EOF
# Generiert von HabenBuchhaltungServer Installer v${INSTALLER_VERSION} (Modus: proxy)
# Kein mitgelieferter Caddy: ein externer Reverse Proxy leitet ${public_url}
# an http://<CT-IP>:${port}/ weiter (X-Forwarded-For setzen, 50 MB Uploads).
services:
  caddy:
    profiles: ["caddy-deaktiviert"]
  app:
    ports:
      - "${port}:3000"
    environment:
      BETTER_AUTH_URL: "\${HABEN_PUBLIC_URL}"
EOF
            ;;
        *)
            cat > "$dst" <<EOF
# Generiert von HabenBuchhaltungServer Installer v${INSTALLER_VERSION} (Modus: lan)
# Kein HTTPS/keine Passkeys: Haben läuft direkt auf http://<CT-IP>:${port}
# (Passwort-Anmeldung). url-sync.sh hält HABEN_PUBLIC_URL bei DHCP-Wechsel aktuell.
services:
  caddy:
    profiles: ["caddy-deaktiviert"]
  app:
    ports:
      - "${port}:3000"
    environment:
      BETTER_AUTH_URL: "\${HABEN_PUBLIC_URL}"
EOF
            ;;
    esac
    chmod 644 "$dst"
}

write_url_sync_script() { # <ziel> <port>
    local dst="$1" port="$2"
    cat > "$dst" <<EOF
#!/usr/bin/env bash
# Hält HABEN_PUBLIC_URL im LAN-Modus bei DHCP-Wechsel aktuell (von HabenBuchhaltungServer).
set -Eeuo pipefail
APP_DIR="${APP_DIR}"
MODE_FILE="${MODE_FILE}"
PORT="${port}"
[[ "\$(cat "\$MODE_FILE" 2>/dev/null || echo lan)" == "lan" ]] || exit 0
IP="\$(hostname -I 2>/dev/null | awk '{print \$1}')"
[[ -n "\$IP" ]] || { echo "haben-url-sync: keine IPv4-Adresse gefunden" >&2; exit 0; }
WANT="http://\${IP}:\${PORT}"
CUR="\$(sed -n 's/^HABEN_PUBLIC_URL=//p' "\$APP_DIR/.env" | head -n1)"
[[ "\$CUR" == "\$WANT" ]] && exit 0
sed -i "s|^HABEN_PUBLIC_URL=.*|HABEN_PUBLIC_URL=\${WANT}|" "\$APP_DIR/.env"
cd "\$APP_DIR"
docker compose --project-directory "\$APP_DIR" -f compose.yml -f compose.override.yml up -d --no-deps app
echo "haben-url-sync: HABEN_PUBLIC_URL -> \${WANT}"
EOF
    chmod 755 "$dst"
}

write_systemd_unit() { # <ziel>
    local dst="$1"
    cat > "$dst" <<EOF
[Unit]
Description=${APP_NAME} Buchhaltung (Docker Compose)
Requires=docker.service
After=docker.service network-online.target
Wants=network-online.target

[Service]
Type=oneshot
RemainAfterExit=yes
WorkingDirectory=${APP_DIR}
ExecStartPre=${APP_DIR}/url-sync.sh
ExecStart=/usr/bin/docker compose --project-directory ${APP_DIR} -f ${APP_DIR}/compose.yml -f ${APP_DIR}/compose.override.yml up -d
ExecStop=/usr/bin/docker compose --project-directory ${APP_DIR} -f ${APP_DIR}/compose.yml -f ${APP_DIR}/compose.override.yml stop
TimeoutStartSec=0

[Install]
WantedBy=multi-user.target
EOF
    chmod 644 "$dst"
}

write_db_bootstrap_script() { # <ziel> <app-pw>
    local dst="$1" app_pw="$2"
    cat > "$dst" <<EOF
#!/usr/bin/env bash
# Legt die getrennte App-Datenbankrolle einmalig an (idempotent).
set -Eeuo pipefail
cd ${APP_DIR}
dc() { docker compose -f compose.yml -f compose.override.yml "\$@"; }
exists=\$(dc exec -T db psql -U haben -d haben -tAc "SELECT 1 FROM pg_roles WHERE rolname='haben_app'" | tr -d '[:space:]' || true)
if [[ "\$exists" == "1" ]]; then
    dc exec -T db psql -U haben -d haben -v ON_ERROR_STOP=1 \\
        -c "ALTER ROLE haben_app WITH LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE PASSWORD '${app_pw}';"
    echo "Rolle haben_app existiert bereits (Passwort abgeglichen)."
else
    dc exec -T db psql -U haben -d haben -v ON_ERROR_STOP=1 \\
        -c "CREATE ROLE haben_app LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE PASSWORD '${app_pw}';"
    echo "Rolle haben_app angelegt."
fi
EOF
    chmod 600 "$dst"
}

# ── Container erstellen ─────────────────────────────────────────────────────
select_storage() {
    if [[ -n "$CT_STORAGE" ]]; then
        pvesm status --content rootdir 2>/dev/null | awk 'NR>1 {print $1}' | grep -qx "$CT_STORAGE" || \
            die "Storage '${CT_STORAGE}' existiert nicht oder unterstützt kein rootdir."
        return 0
    fi
    header "Storage-Auswahl"
    CT_STORAGE=$(detect_storage)
    if [[ -z "$CT_STORAGE" ]]; then
        die "Kein Storage mit rootdir-Unterstützung und genug freiem Platz gefunden (benötigt ~$((CT_ROOTFS + 4)) GB)."
    fi
    local stype
    stype=$(pvesm status 2>/dev/null | awk -v s="$CT_STORAGE" '$1==s {print $2; exit}' || true)
    ok "Storage automatisch gewählt: ${CT_STORAGE} (${stype:-?}, $(storage_free_mb "$CT_STORAGE") MB frei)"
}

select_template() {
    header "Template"
    ARCH=$(host_arch)
    [[ -n "$ARCH" ]] || die "Host-Architektur '$(uname -m)' wird nicht unterstützt."
    if [[ "$ARCH" == "arm64" ]]; then
        warn "arm64-Host: Haben läuft, ERiC/ELSTER braucht aber die x86_64-Emulation (docs/installation-anbindungen.md, „ELSTER auf arm64“)."
    fi
    TPL_STORAGE=$(find_template_storage)
    info "Aktualisiere Template-Liste (pveam update)"
    pveam update >/dev/null 2>&1 || true
    local tpl
    tpl=$(pick_template_name "$ARCH") || die "Kein passendes Debian-Template (13 oder 12, ${ARCH}) verfügbar."
    info "Lade Template ${tpl} nach ${TPL_STORAGE}"
    pveam download "$TPL_STORAGE" "$tpl" >/dev/null 2>&1 || true
    TEMPLATE_VOLID=$(pveam list "$TPL_STORAGE" 2>/dev/null | awk '{print $1}' | grep -F "$tpl" | head -n1 || true)
    [[ -n "$TEMPLATE_VOLID" ]] || die "Template ${tpl} wurde in '${TPL_STORAGE}' nicht gefunden.
  Debug: pveam list ${TPL_STORAGE} | grep -F ${tpl}"
    ok "Template: ${TEMPLATE_VOLID} (Debian, ${ARCH})"
}

create_container() {
    header "Container ${CT_ID}"
    local net="name=eth0,bridge=${CT_BRIDGE}"
    if [[ "$CT_IP" == "dhcp" ]]; then
        net+=",ip=dhcp"
    else
        net+=",ip=${CT_IP}"
        [[ -n "$CT_GATEWAY" ]] && net+=",gw=${CT_GATEWAY}"
    fi
    local -a args=(
        "$CT_ID" "$TEMPLATE_VOLID"
        --hostname "$CT_HOSTNAME"
        --cores "$CT_CORES"
        --memory "$CT_MEMORY"
        --swap "$CT_SWAP"
        --rootfs "${CT_STORAGE}:${CT_ROOTFS}"
        --net0 "$net"
        --unprivileged "$UNPRIV"
        --features "nesting=1,keyctl=1"
        --onboot 1
        --start 1
        --password "$CT_PASSWORD"
        --description "${APP_NAME} – ${UPSTREAM_OWNER}/${UPSTREAM_REPO} (${UPSTREAM_LICENSE}), HabenBuchhaltungServer Installer v${INSTALLER_VERSION}"
    )
    if [[ -n "$CT_SSHKEY" ]]; then
        if [[ "$CT_SSHKEY" == http://* || "$CT_SSHKEY" == https://* ]]; then
            SSH_KEY_FILE="$TMP_DIR/sshkey.pub"
            curl -fsSL --max-time 15 "$CT_SSHKEY" -o "$SSH_KEY_FILE" || die "SSH-Key konnte nicht geladen werden: ${CT_SSHKEY}"
        else
            SSH_KEY_FILE="$CT_SSHKEY"
        fi
        [[ -s "$SSH_KEY_FILE" ]] || die "SSH-Key-Datei ist leer: ${SSH_KEY_FILE}"
        args+=(--ssh-public-keys "$SSH_KEY_FILE")
    fi
    info "Erstelle Container ${CT_ID}: ${CT_CORES} vCPU, ${CT_MEMORY} MB RAM, ${CT_ROOTFS} GB Disk, ${CT_STORAGE}, ${net}"
    pct create "${args[@]}"
    verify_ct_started "$CT_ID"
}

wait_for_container() {
    wait_for_ct_network "$CT_ID"
    verify_ct_dns "$CT_ID"
}

# ── Installation im CT ──────────────────────────────────────────────────────
setup_base_in_ct() {
    header "Basis & Docker im Container"
    info "Installiere ca-certificates, curl, gnupg, openssl und Docker CE + Compose-Plugin ..."
    pct exec "$CT_ID" -- bash -c '
        set -Eeuo pipefail
        export DEBIAN_FRONTEND=noninteractive
        LOG=/var/log/haben-setup.log
        : > "$LOG"
        exec >>"$LOG" 2>&1
        timedatectl set-timezone Europe/Berlin 2>/dev/null || true
        apt-get update -qq
        apt-get install -y -qq ca-certificates curl gnupg openssl
        install -m 0755 -d /etc/apt/keyrings
        curl -fsSL --retry 3 --max-time 30 https://download.docker.com/linux/debian/gpg -o /etc/apt/keyrings/docker.asc
        chmod a+r /etc/apt/keyrings/docker.asc
        # shellcheck disable=SC1091
        . /etc/os-release
        echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/debian ${VERSION_CODENAME} stable" > /etc/apt/sources.list.d/docker.list
        apt-get update -qq
        apt-get install -y -qq docker-ce docker-ce-cli containerd.io docker-compose-plugin
        systemctl enable --now docker
        echo "DOCKER_INSTALL_OK"
    ' || {
        err "Docker-Installation im Container fehlgeschlagen."
        pct exec "$CT_ID" -- tail -n 40 /var/log/haben-setup.log 2>/dev/null | sed 's/^/    /' || true
        return 1
    }
    ok "Docker + Compose-Plugin installiert"

    local ver major minor
    ver=$(pct exec "$CT_ID" -- docker compose version --short 2>/dev/null | tr -d 'v[:space:]' || true)
    [[ -n "$ver" ]] || die "docker compose (v2-Plugin) fehlt im Container.
  Debug: pct exec ${CT_ID} -- docker compose version && ls /usr/libexec/docker/cli-plugins/"
    major="${ver%%.*}"
    minor="${ver#*.}"; minor="${minor%%.*}"
    if [[ ! "$major" =~ ^[0-9]+$ || ! "$minor" =~ ^[0-9]+$ ]] || (( major < 2 || (major == 2 && minor < 23) )); then
        die "Docker Compose ${ver} ist zu alt – Haben braucht ≥ 2.23 (eingebettete Caddy-Konfiguration).
  Debug: pct exec ${CT_ID} -- apt-cache policy docker-compose-plugin"
    fi
    ok "Docker Compose ${ver} (≥ 2.23)"
}

check_host_arch_for_eric() {
    if [[ "$ARCH" == "arm64" ]]; then
        warn "ERiC (ELSTER) ist nur für x86_64 – auf arm64 nur simuliert oder per QEMU-Emulation (siehe Haben-Doku)."
    fi
}

push_file() { # <hostdatei> <ctziel> <perms>
    pct push "$CT_ID" "$1" "$2" --perms "$3"
}

deploy_config_files() {
    header "Konfiguration & Upstream-Dateien"
    pct exec "$CT_ID" -- mkdir -p "$APP_DIR"

    # Modusabhängige Werte
    local env_domain public_url
    if [[ "$MODE" == "domain" ]]; then
        env_domain="$DOMAIN"
        public_url=""
    elif [[ "$MODE" == "proxy" ]]; then
        env_domain="$DOMAIN"
        public_url="$PUBLIC_URL"
    else
        env_domain="$CT_IP_RESOLVED"
        public_url="http://${CT_IP_RESOLVED}:${PORT}"
    fi

    write_env_file "$TMP_DIR/compose.env.example" "$TMP_DIR/env.new" "$env_domain" "$public_url"
    write_override_file "$TMP_DIR/compose.override.yml" "$MODE" "$PORT" "$public_url"
    write_url_sync_script "$TMP_DIR/url-sync.sh" "$PORT"
    write_systemd_unit "$TMP_DIR/haben.service"
    write_db_bootstrap_script "$TMP_DIR/bootstrap-db.sh" "$APP_DB_PASSWORD"
    printf '%s\n' "$MODE" > "$TMP_DIR/mode"
    printf '%s\n' "$RESOLVED_TAG" > "$TMP_DIR/version"
    printf '%s\n' "$PORT" > "$TMP_DIR/port"

    push_file "$TMP_DIR/compose.yml" "$APP_DIR/compose.yml" 644
    push_file "$TMP_DIR/compose.env.example" "$APP_DIR/compose.env.example" 644
    push_file "$TMP_DIR/compose.override.yml" "$APP_DIR/compose.override.yml" 644
    push_file "$TMP_DIR/env.new" "$APP_DIR/.env" 600
    push_file "$TMP_DIR/mode" "$MODE_FILE" 644
    push_file "$TMP_DIR/version" "$VERSION_FILE" 644
    push_file "$TMP_DIR/port" "$PORT_FILE" 644
    push_file "$TMP_DIR/url-sync.sh" "$APP_DIR/url-sync.sh" 755
    push_file "$TMP_DIR/haben.service" "$UNIT_PATH" 644
    push_file "$TMP_DIR/bootstrap-db.sh" "$APP_DIR/.bootstrap-db.sh" 600

    pct exec "$CT_ID" -- bash -c '
        set -Eeuo pipefail
        cd /opt/haben
        docker compose -f compose.yml -f compose.override.yml config -q
        systemctl daemon-reload
        systemctl enable haben.service
    '
    ok "compose.yml, compose.override.yml, .env (0600), heruntergeladen (Tag ${RESOLVED_TAG}); systemd-Unit aktiviert"
    case "$MODE" in
        lan)    info "Modus: LAN – http://${CT_IP_RESOLVED}:${PORT} (kein HTTPS, keine Passkeys; Passwort-Anmeldung)" ;;
        domain) info "Modus: Domain – https://${DOMAIN} über mitgelieferten Caddy (Let's Encrypt, Port 80/443)" ;;
        proxy)  info "Modus: Behind-Proxy – https://${DOMAIN} → externer Reverse Proxy an http://${CT_IP_RESOLVED}:${PORT}" ;;
    esac
}

compose_ct() { # <args...>
    pct exec "$CT_ID" -- bash -c "cd '${APP_DIR}' && docker compose -f compose.yml -f compose.override.yml $*"
}

wait_for_health() {
    local tries="${1:-120}" i body="" url="http://127.0.0.1:${PORT}${HEALTH_PATH}"
    info "Warte auf Haben (${url} im Container) ..."
    for ((i = 1; i <= tries; i++)); do
        body=$(pct exec "$CT_ID" -- curl -fsS --max-time 5 "$url" 2>/dev/null || true)
        if [[ "$body" == *'"pass"'* ]]; then
            ok "Health-Check: {\"status\":\"pass\"} (nach ~$((i * 2)) s)"
            return 0
        fi
        sleep 2
    done
    return 1
}

start_stack() {
    header "Stack starten"
    info "Starte Datenbank und warte auf Health ..."
    if ! compose_ct "up -d --wait db > /var/log/haben-db-start.log 2>&1"; then
        pct exec "$CT_ID" -- tail -n 20 /var/log/haben-db-start.log 2>/dev/null | sed 's/^/    /' || true
        die "Datenbank startet nicht (docker compose up -d --wait db)."
    fi
    ok "PostgreSQL bereit"

    info "Lege getrennte Datenbankrolle haben_app an ..."
    if ! pct exec "$CT_ID" -- bash "$APP_DIR/.bootstrap-db.sh"; then
        err "Anlegen der App-Datenbankrolle fehlgeschlagen."
        return 1
    fi
    pct exec "$CT_ID" -- rm -f "$APP_DIR/.bootstrap-db.sh"
    ok "Datenbankrollen getrennt (haben = Eigentümer, haben_app = App)"

    info "Lade Docker-Images (kann ein paar Minuten dauern) ..."
    local attempt
    for attempt in 1 2 3; do
        if compose_ct "pull --quiet > /var/log/haben-pull.log 2>&1"; then
            break
        fi
        if [[ $attempt -eq 3 ]]; then
            pct exec "$CT_ID" -- tail -n 20 /var/log/haben-pull.log 2>/dev/null | sed 's/^/    /' || true
            die "docker compose pull nach 3 Versuchen fehlgeschlagen.
  Debug: pct exec ${CT_ID} -- cd ${APP_DIR} && docker compose -f compose.yml -f compose.override.yml pull
  (Exit 137 = OOM/externer Kill: CT-RAM erhöhen, z. B. --memory 6144)"
        fi
        warn "Pull-Versuch ${attempt} fehlgeschlagen – neuer Versuch in 5 s ..."
        sleep 5
    done
    ok "Images geladen"

    info "Starte Stack über systemd (haben.service) ..."
    if ! pct exec "$CT_ID" -- systemctl restart haben.service; then
        err "systemctl restart haben.service fehlgeschlagen."
        return 1
    fi
    pct exec "$CT_ID" -- systemctl is-active --quiet haben.service || die "haben.service ist nicht aktiv."
    ok "haben.service aktiv"
}

verify_services() {
    local svcs="db app backup"
    [[ "$MODE" == "domain" ]] && svcs="db app backup caddy"
    local s
    for s in $svcs; do
        if [[ -z "$(compose_ct "ps --status running -q ${s}" 2>/dev/null | tr -d '[:space:]')" ]]; then
            err "Service ${s} läuft nicht."
            compose_ct "ps -a" || true
            return 1
        fi
    done
    ok "Container laufen: ${svcs// /, }"
}

verify_install() {
    header "Verifikation"
    local okflag=1
    if pct exec "$CT_ID" -- systemctl is-active --quiet "$SERVICE_NAME"; then
        ok "systemd-Unit ${SERVICE_NAME}.service ist aktiv"
    else
        err "systemd-Unit ${SERVICE_NAME}.service ist NICHT aktiv"
        okflag=0
    fi

    if verify_services; then
        :
    else
        okflag=0
    fi

    if wait_for_health 150; then
        :
    else
        err "Health-Endpunkt antwortet nicht mit status=pass."
        okflag=0
    fi

    # Erreichbarkeit von außen (Host-Sicht)
    if [[ "$MODE" == "lan" || "$MODE" == "proxy" ]]; then
        local body=""
        body=$(curl -fsS --max-time 10 "http://${CT_IP_RESOLVED}:${PORT}${HEALTH_PATH}" 2>/dev/null || true)
        if [[ "$body" == *'"pass"'* ]]; then
            ok "Health von außen erreichbar: http://${CT_IP_RESOLVED}:${PORT}${HEALTH_PATH}"
        else
            err "Health von außen nicht erreichbar: http://${CT_IP_RESOLVED}:${PORT}${HEALTH_PATH}"
            okflag=0
        fi
    elif [[ "$MODE" == "domain" ]]; then
        local body=""
        body=$(curl -fsS --max-time 10 --resolve "${DOMAIN}:443:${CT_IP_RESOLVED}" "https://${DOMAIN}${HEALTH_PATH}" 2>/dev/null || true)
        if [[ "$body" == *'"pass"'* ]]; then
            ok "HTTPS über Caddy erreichbar: https://${DOMAIN}${HEALTH_PATH}"
        else
            warn "https://${DOMAIN}${HEALTH_PATH} antwortet noch nicht (DNS zeigt evtl. nicht auf ${CT_IP_RESOLVED}, Port 80/443 nicht erreichbar oder Zertifikat wird noch geholt)."
            warn "Die App selbst läuft (Health lokal bestätigt). Caddy-Logs: pct exec ${CT_ID} -- docker compose -f ${APP_DIR}/compose.yml -f ${APP_DIR}/compose.override.yml logs caddy"
        fi
    fi

    if [[ "$MODE" == "domain" ]]; then
        local resolved=""
        resolved=$(getent hosts "$DOMAIN" 2>/dev/null | awk '{print $1}' | head -n1 || true)
        if [[ -z "$resolved" ]]; then
            warn "DNS: ${DOMAIN} löst (noch) nicht auf. Für Let's Encrypt A/AAAA-Record auf ${CT_IP_RESOLVED} setzen und Ports 80/443 weiterleiten."
        elif [[ "$resolved" != "$CT_IP_RESOLVED" ]]; then
            warn "DNS: ${DOMAIN} zeigt auf ${resolved}, der Container hat ${CT_IP_RESOLVED}. Let's Encrypt braucht die richtige Adresse (sonst --behind-proxy nutzen)."
        else
            ok "DNS: ${DOMAIN} → ${resolved}"
        fi
    fi

    if ((okflag == 0)); then
        err "Installation unvollständig – siehe Ausgabe oben."
        return 1
    fi
    return 0
}

public_url_of_mode() {
    case "$MODE" in
        domain) echo "https://${DOMAIN}" ;;
        proxy)  echo "${PUBLIC_URL}" ;;
        *)      echo "http://${CT_IP_RESOLVED}:${PORT}" ;;
    esac
}

set_cred_file_path() {
    if [[ -z "${CRED_FILE:-}" ]]; then
        CRED_FILE="/root/haben-zugaenge-${CT_ID}.txt"
    fi
}

save_credentials() {
    local url="$1"
    umask 077
    {
        echo "${APP_NAME} – Zugangsdaten (Installer v${INSTALLER_VERSION})"
        echo "Erstellt: $(date '+%Y-%m-%d %H:%M:%S')"
        echo
        echo "Container : CT ${CT_ID} (${CT_HOSTNAME}), ${CT_CORES} vCPU, ${CT_MEMORY} MB RAM, ${CT_ROOTFS} GB Disk (${CT_STORAGE})"
        echo "IP        : ${CT_IP_RESOLVED}"
        echo "URL       : ${url}"
        echo "Modus     : ${MODE}"
        echo
        echo "Einrichtungscode (erster Aufruf /setup): ${SETUP_CODE}"
        echo "Root-Passwort im Container: ${CT_PASSWORD}"
        echo
        echo "DB_PASSWORD (Postgres-Eigentümer haben): ${DB_PASSWORD}"
        echo "App-DB-Passwort (Rolle haben_app): ${APP_DB_PASSWORD}"
        echo "DATABASE_URL=postgres://haben_app:${APP_DB_PASSWORD}@db:5432/haben"
        echo "MIGRATION_DATABASE_URL=postgres://haben:${DB_PASSWORD}@db:5432/haben"
        echo "AUTH_SECRET=${AUTH_SECRET}"
        echo "ENCRYPTION_KEY=${ENCRYPTION_KEY}"
        echo "RESTIC_PASSWORD=${RESTIC_PASSWORD}"
        echo
        echo "WICHTIG: AUTH_SECRET, ENCRYPTION_KEY und RESTIC_PASSWORD zusätzlich an einem"
        echo "zweiten Ort (Passwortmanager) sichern – ohne sie sind verschlüsselte Daten"
        echo "und das Backup nach einem Verlust nicht wiederherstellbar."
        echo "Die Datei /opt/haben/.env im Container (0600) enthält dieselben Werte."
    } > "$CRED_FILE"
    chmod 600 "$CRED_FILE"
    ok "Zugangsdaten gespeichert: ${CRED_FILE} (0600)"
}

summary() { # <url> [action-label]
    local url="$1" label="${2:-Installation}"
    printf '\n'
    ok "${APP_NAME} – ${label} abgeschlossen."
    printf '  URL       : %b%s%b\n' "$GREEN" "$url" "$NC"
    printf '  Modus     : %s\n' "$MODE"
    printf '  Einrichtungscode: %b%s%b (für den ersten Aufruf %s/setup)\n' "$BOLD" "$SETUP_CODE" "$NC" "$url"
    printf '  Hostname  : %s\n' "$CT_HOSTNAME"
    printf '  CTID      : %s\n' "$CT_ID"
    printf '  IP        : %s\n' "$CT_IP_RESOLVED"
    printf '  Ressourcen: %s vCPU, %s MB RAM, %s GB Disk (%s)\n' "$CT_CORES" "$CT_MEMORY" "$CT_ROOTFS" "$CT_STORAGE"
    printf '  Version   : %s\n' "${RESOLVED_TAG:-unbekannt}"
    printf '  Zugänge   : %s (0600)\n' "$CRED_FILE"
    printf '  Diagnose  : pct exec %s -- docker compose -f %s/compose.yml -f %s/compose.override.yml ps\n' "$CT_ID" "$APP_DIR" "$APP_DIR"
    printf '  Logs      : pct exec %s -- docker compose -f %s/compose.yml -f %s/compose.override.yml logs -f\n' "$CT_ID" "$APP_DIR" "$APP_DIR"
    local self="${SELF_PATH:-$0}"
    printf '  Status    : %s --status\n' "$self"
    printf '  Update    : %s --update\n' "$self"
    printf '  Entfernen : %s --uninstall --yes\n' "$self"
    if [[ "$MODE" == "lan" ]]; then
        printf '\n'
        warn "LAN-Modus: kein HTTPS – Passkeys und App-Installation gehen nicht."
        info "Für HTTPS: --domain <fqdn> (Caddy) oder --behind-proxy --url https://… neu installieren."
    fi
    if [[ "$ERIC_AUTO" != "1" ]]; then
        info "ERiC (ELSTER) ist nicht enthalten. Nachladen: Einstellungen › ELSTER › ERiC"
        info "oder ERIC_AUTO_INSTALL=ja in /opt/haben/.env setzen und App neu starten (Zustimmung zu ELSTER-Bedingungen)."
    fi
    info "Backup: restic täglich 03:15 im Volume; für den Ernstfall RESTIC_REPOSITORY auf ein zweites System setzen (Haben-Doku)."
    printf '\n'
    printf '  ────────────────────────────────────────────────────────────\n'
    printf '   Erster Aufruf: %s/setup\n' "$url"
    printf '   Einrichtungscode: %b%s%b\n' "$BOLD" "$SETUP_CODE" "$NC"
    printf '   (gilt bis zum Anlegen des ersten Kontos; auch in %s)\n' "$CRED_FILE"
    printf '  ────────────────────────────────────────────────────────────\n'
}

save_self() {
    # Kopie des Installers als Helfer auf dem Host ablegen (/root/haben-install.sh),
    # damit Status/Update/Deinstall ohne erneuten Download funktionieren.
    local dst="/root/haben-install.sh" tmp="/root/.haben-install.sh.tmp"
    [[ -d /root && -w /root ]] || return 0
    if [[ "$0" == "$dst" && -f "$dst" ]]; then
        SELF_PATH="$dst"
        return 0
    fi
    rm -f "$tmp" 2>/dev/null || true
    if [[ -f "$0" && "$0" == *.sh ]]; then
        cp "$0" "$tmp" 2>/dev/null || return 0
    else
        curl -fsSL --max-time 15 "https://raw.githubusercontent.com/HatchetMan111/HabenBuchhaltungServer/main/install/haben.sh" -o "$tmp" 2>/dev/null || { rm -f "$tmp"; return 0; }
    fi
    if [[ -s "$tmp" ]] && head -n1 "$tmp" 2>/dev/null | grep -q '^#!'; then
        mv "$tmp" "$dst"
        chmod 700 "$dst"
        SELF_PATH="$dst"
    else
        rm -f "$tmp"
    fi
    return 0
}

ct_is_haben() {
    local id="$1" host desc
    host=$(pct config "$id" 2>/dev/null | awk -F': ' '$1=="hostname"{print $2}' || true)
    desc=$(pct config "$id" 2>/dev/null | awk -F': ' '$1=="description"{print $2}' || true)
    [[ "$host" == "$CT_HOSTNAME" || "$desc" == *Haben* ]]
}

# ── Haupt-Installation ──────────────────────────────────────────────────────
install_haben() {
    require_root
    validate_options

    # CT-ID wählen/validieren
    if [[ -z "$CT_ID" ]]; then
        CT_ID=$(find_free_id)
    fi
    [[ "$CT_ID" =~ ^[0-9]+$ ]] || die "CTID muss numerisch sein."
    ((CT_ID >= 100)) || die "CTID muss ≥ 100 sein."
    set_cred_file_path

    # Idempotenz: existierender Container → Update anbieten bzw. unvollständige
    # Installation fortsetzen (z. B. wenn SSH/Netz während der Installation abbrach)
    local resume=0
    if pct status "$CT_ID" &>/dev/null; then
        if ! ct_is_haben "$CT_ID"; then
            die "Container ${CT_ID} existiert bereits und gehört nicht zu ${APP_NAME} (Hostname/Beschreibung passt nicht). Bitte eine freie CT-ID mit --id wählen."
        fi
        ensure_ct_running "$CT_ID"
        if pct exec "$CT_ID" -- bash -c "test -f '${APP_DIR}/.env' && test -f '${APP_DIR}/compose.yml' && cd '${APP_DIR}' && [ -n \"\$(docker compose -f compose.yml -f compose.override.yml ps -aq app 2>/dev/null)\" ]" 2>/dev/null; then
            msg="Container ${CT_ID} existiert bereits."
            warn "$msg"
            if ask_yes_no "Update von ${APP_NAME} in ${CT_ID} durchführen?" y; then
                update_haben
                return 0
            fi
            info "Kein Update gewünscht – beende."
            return 0
        fi
        warn "Container ${CT_ID} existiert, die Installation ist aber unvollständig (ohne ${APP_DIR}/.env)."
        if ask_yes_no "Installation im vorhandenen Container fortsetzen?" y; then
            resume=1
        else
            info "Abgebrochen – nichts geändert."
            return 0
        fi
    fi

    TMP_DIR=$(mktemp -d /tmp/haben-installer.XXXXXX)
    chmod 700 "$TMP_DIR"

    header "Upstream-Release ermitteln"
    RESOLVED_TAG=$(resolve_release_tag "$VERSION") || die "Release-Tag '${VERSION}' ist nicht verfügbar (GitHub)."
    ok "Ziel-Release: ${RESOLVED_TAG} (${UPSTREAM_OWNER}/${UPSTREAM_REPO})"
    download_release_files "$TMP_DIR" "$RESOLVED_TAG"

    if ((resume == 1)); then
        DB_PASSWORD=""; APP_DB_PASSWORD=""; AUTH_SECRET=""; ENCRYPTION_KEY=""; RESTIC_PASSWORD=""; SETUP_CODE=""
        load_existing_secrets || true
        [[ -n "$CT_PASSWORD" ]] || CT_PASSWORD=$(openssl rand -hex 8)
        printf 'root:%s\n' "$CT_PASSWORD" | pct exec "$CT_ID" -- chpasswd 2>/dev/null || true
        [[ -n "$DB_PASSWORD" ]] || DB_PASSWORD=$(openssl rand -hex 24)
        [[ -n "$APP_DB_PASSWORD" ]] || APP_DB_PASSWORD=$(openssl rand -hex 24)
        [[ -n "$AUTH_SECRET" ]] || AUTH_SECRET=$(openssl rand -base64 32 | tr -d '\n')
        [[ -n "$ENCRYPTION_KEY" ]] || ENCRYPTION_KEY=$(openssl rand -base64 32 | tr -d '\n')
        [[ -n "$RESTIC_PASSWORD" ]] || RESTIC_PASSWORD=$(openssl rand -base64 32 | tr -d '\n')
        [[ -n "$SETUP_CODE" ]] || SETUP_CODE=$(openssl rand -hex 8)
        info "Setze unvollständige Installation in CT ${CT_ID} fort (vorhandene Secrets bleiben erhalten) ..."
        wait_for_container
        load_ct_config
    else
        generate_secrets
        select_storage
        select_template
        create_container
        wait_for_container
        load_ct_config
    fi
    CT_IP_RESOLVED=$(get_ct_ip "$CT_ID")
    [[ -n "$CT_IP_RESOLVED" ]] || die "Konnte die IP des Containers nicht ermitteln."
    ok "Container-IP: ${CT_IP_RESOLVED}"

    setup_base_in_ct
    check_host_arch_for_eric
    deploy_config_files
    start_stack

    if [[ "$ERIC_AUTO" == "1" ]]; then
        warn "ERIC_AUTO_INSTALL=ja gesetzt: Der erste Start lädt ERiC (~300 MB) von download.elster.de."
    fi
    local url
    url=$(public_url_of_mode)
    verify_install
    save_credentials "$url"
    save_self
    summary "$url" "Installation"
}

load_ct_config() {
    # Ressourcen für Summary/Status aus der echten CT-Konfiguration lesen
    local cfg c m r storage size
    cfg=$(pct config "$CT_ID" 2>/dev/null || true)
    c=$(printf '%s\n' "$cfg" | awk -F': ' '/^cores:/{print $2; exit}' || true)
    m=$(printf '%s\n' "$cfg" | awk -F': ' '/^memory:/{print $2; exit}' || true)
    r=$(printf '%s\n' "$cfg" | awk -F': ' '/^rootfs:/{print $2; exit}' || true)
    [[ -n "$c" ]] && CT_CORES="$c"
    [[ -n "$m" ]] && CT_MEMORY="$m"
    if [[ -n "$r" ]]; then
        storage="${r%%:*}"
        [[ -n "$storage" ]] && CT_STORAGE="$storage"
        size="${r##*size=}"
        if [[ "$size" =~ ^([0-9]+)G$ ]]; then
            CT_ROOTFS="${BASH_REMATCH[1]}"
        fi
    fi
    return 0
}

# ── Update ──────────────────────────────────────────────────────────────────
update_haben() {
    header "Update ${APP_NAME}"
    resolve_ct_id
    set_cred_file_path
    pct status "$CT_ID" &>/dev/null || die "Container ${CT_ID} existiert nicht."
    ensure_ct_running "$CT_ID"
    load_ct_config
    CT_IP_RESOLVED=$(get_ct_ip "$CT_ID")
    [[ -n "$CT_IP_RESOLVED" ]] || die "Konnte die Container-IP nicht ermitteln."

    local old_tag new_tag
    old_tag=$(pct exec "$CT_ID" -- cat "$VERSION_FILE" 2>/dev/null | tr -d '[:space:]' || true)
    new_tag=$(resolve_release_tag "$VERSION") || die "Release-Tag '${VERSION}' ist nicht verfügbar (GitHub)."
    RESOLVED_TAG="$new_tag"
    info "Installiert: ${old_tag:-unbekannt} → Ziel: ${new_tag}"

    TMP_DIR=$(mktemp -d /tmp/haben-update.XXXXXX)
    chmod 700 "$TMP_DIR"
    download_release_files "$TMP_DIR" "$RESOLVED_TAG"

    # Vor dem Update: Backup (offizielle Empfehlung), außer --force
    if [[ "$FORCE" == "true" ]]; then
        warn "--force: Vorab-Backup wird übersprungen."
    else
        info "Lege Vorab-Backup an (docker compose exec backup backup.sh) ..."
        if ! pct exec "$CT_ID" -- bash -c "cd '${APP_DIR}' && timeout 600 docker compose -f compose.yml -f compose.override.yml exec -T backup backup.sh"; then
            die "Vorab-Backup fehlgeschlagen – Update abgebrochen.
  Mit --force überspringen (nicht empfohlen). Debug: pct exec ${CT_ID} -- docker compose -f ${APP_DIR}/compose.yml -f ${APP_DIR}/compose.override.yml logs backup"
        fi
        ok "Vorab-Backup abgeschlossen"
    fi

    info "Aktualisiere compose.yml und Version ..."
    push_file "$TMP_DIR/compose.yml" "$APP_DIR/compose.yml" 644
    push_file "$TMP_DIR/compose.env.example" "$APP_DIR/compose.env.example" 644
    printf '%s\n' "$RESOLVED_TAG" > "$TMP_DIR/version"
    push_file "$TMP_DIR/version" "$VERSION_FILE" 644

    pct exec "$CT_ID" -- bash -c "cd '${APP_DIR}' && docker compose -f compose.yml -f compose.override.yml config -q"

    # Adresse bei DHCP-Wechsel angleichen (LAN-Modus; sonst No-op)
    pct exec "$CT_ID" -- "$APP_DIR/url-sync.sh" || warn "url-sync.sh meldete einen Warnhinweis."

    info "Lade neue Images ..."
    local attempt
    for attempt in 1 2 3; do
        if compose_ct "pull --quiet > /var/log/haben-pull.log 2>&1"; then
            break
        fi
        if [[ $attempt -eq 3 ]]; then
            pct exec "$CT_ID" -- tail -n 20 /var/log/haben-pull.log 2>/dev/null | sed 's/^/    /' || true
            die "docker compose pull nach 3 Versuchen fehlgeschlagen."
        fi
        warn "Pull-Versuch ${attempt} fehlgeschlagen – neuer Versuch in 5 s ..."
        sleep 5
    done

    info "Starte Container mit neuen Images neu ..."
    compose_ct "up -d" || die "docker compose up -d fehlgeschlagen."
    pct exec "$CT_ID" -- systemctl is-active --quiet "$SERVICE_NAME" || warn "systemd-Unit ${SERVICE_NAME} ist nicht aktiv."

    local mode
    mode=$(pct exec "$CT_ID" -- cat "$MODE_FILE" 2>/dev/null | tr -d '[:space:]' || echo lan)
    MODE="${mode:-lan}"
    PORT=$(pct exec "$CT_ID" -- cat "$PORT_FILE" 2>/dev/null | tr -d '[:space:]' || true)
    PORT="${PORT:-$DEFAULT_PORT_FALLBACK}"
    if [[ "$MODE" == "domain" ]]; then
        DOMAIN=$(pct exec "$CT_ID" -- sed -n 's/^DOMAIN=//p' "$APP_DIR/.env" 2>/dev/null | head -n1 || true)
        PUBLIC_URL="https://${DOMAIN}"
    elif [[ "$MODE" == "proxy" ]]; then
        PUBLIC_URL=$(pct exec "$CT_ID" -- sed -n 's/^HABEN_PUBLIC_URL=//p' "$APP_DIR/.env" 2>/dev/null | head -n1 || true)
        DOMAIN=$(derive_domain_from_url "$PUBLIC_URL")
    fi
    local url
    url=$(public_url_of_mode)

    # Verifikation
    if ! wait_for_health 180; then
        die "Health-Check nach Update fehlgeschlagen.
  Debug: pct exec ${CT_ID} -- docker compose -f ${APP_DIR}/compose.yml -f ${APP_DIR}/compose.override.yml ps -a && pct exec ${CT_ID} -- docker compose -f ${APP_DIR}/compose.yml -f ${APP_DIR}/compose.override.yml logs --tail 80 app"
    fi
    verify_services || die "Nicht alle Container laufen nach dem Update."

    SETUP_CODE=$(pct exec "$CT_ID" -- sed -n 's/^HABEN_SETUP_CODE=//p' "$APP_DIR/.env" 2>/dev/null | head -n1 || true)
    save_self
    ok "Update abgeschlossen: ${old_tag:-unbekannt} → ${RESOLVED_TAG}"
    summary "$url" "Update"
}

# ── Status ──────────────────────────────────────────────────────────────────
status_haben() {
    header "${APP_NAME} – Status"
    resolve_ct_id
    if ! pct status "$CT_ID" &>/dev/null; then
        err "Container ${CT_ID} existiert nicht."
        exit 1
    fi
    local state
    state=$(pct status "$CT_ID" 2>/dev/null | awk '{print $2}' || echo unknown)
    printf '  CT        : %s (%s)\n' "$CT_ID" "$state"
    if [[ "$state" != "running" ]]; then
        err "Container läuft nicht. Start: pct start ${CT_ID}"
        exit 1
    fi
    CT_IP_RESOLVED=$(get_ct_ip "$CT_ID")
    [[ -n "$CT_IP_RESOLVED" ]] || CT_IP_RESOLVED="?"
    local mode version url setup_code
    mode=$(pct exec "$CT_ID" -- cat "$MODE_FILE" 2>/dev/null | tr -d '[:space:]' || echo lan)
    mode="${mode:-lan}"
    version=$(pct exec "$CT_ID" -- cat "$VERSION_FILE" 2>/dev/null | tr -d '[:space:]' || echo unbekannt)
    case "$mode" in
        domain)
            DOMAIN=$(pct exec "$CT_ID" -- sed -n 's/^DOMAIN=//p' "$APP_DIR/.env" 2>/dev/null | head -n1 || true)
            url="https://${DOMAIN}"
            ;;
        proxy)
            url=$(pct exec "$CT_ID" -- sed -n 's/^HABEN_PUBLIC_URL=//p' "$APP_DIR/.env" 2>/dev/null | head -n1 || true)
            ;;
        *)
            url=$(pct exec "$CT_ID" -- sed -n 's/^HABEN_PUBLIC_URL=//p' "$APP_DIR/.env" 2>/dev/null | head -n1 || true)
            [[ -n "$url" ]] || url="http://${CT_IP_RESOLVED}:${PORT}"
            ;;
    esac
    setup_code=$(pct exec "$CT_ID" -- sed -n 's/^HABEN_SETUP_CODE=//p' "$APP_DIR/.env" 2>/dev/null | head -n1 || true)
    printf '  Modus     : %s\n' "$mode"
    printf '  Version   : %s\n' "$version"
    printf '  URL       : %s\n' "$url"
    printf '  Einrichtungscode: %s\n' "${setup_code:-<nicht gesetzt>}"
    printf '  Ressourcen: %s\n' "$(pct config "$CT_ID" 2>/dev/null | awk -F': ' '/^cores:|^memory:|^rootfs:/ {printf "%s=%s ", $1, $2}' || true)"

    local rc=0
    if pct exec "$CT_ID" -- systemctl is-active --quiet "$SERVICE_NAME"; then
        ok "systemd-Unit ${SERVICE_NAME}.service aktiv"
    else
        err "systemd-Unit ${SERVICE_NAME}.service NICHT aktiv"
        rc=1
    fi
    echo "--- docker compose ps ---"
    pct exec "$CT_ID" -- bash -c "cd '${APP_DIR}' && docker compose -f compose.yml -f compose.override.yml ps -a" 2>/dev/null | sed 's/^/  /' || true

    local port
    port=$(pct exec "$CT_ID" -- cat "$PORT_FILE" 2>/dev/null | tr -d '[:space:]' || true)
    port="${port:-$PORT}"
    local body=""
    body=$(pct exec "$CT_ID" -- curl -fsS --max-time 5 "http://127.0.0.1:${port}${HEALTH_PATH}" 2>/dev/null || true)
    if [[ "$body" == *'"pass"'* ]]; then
        ok "Health: ${body}"
    else
        err "Health-Endpunkt antwortet nicht mit pass (Port ${port})"
        rc=1
    fi

    if [[ "$mode" == "lan" || "$mode" == "proxy" ]]; then
        body=$(curl -fsS --max-time 8 "http://${CT_IP_RESOLVED}:${port}${HEALTH_PATH}" 2>/dev/null || true)
        if [[ "$body" == *'"pass"'* ]]; then
            ok "Von außen erreichbar: http://${CT_IP_RESOLVED}:${port}${HEALTH_PATH}"
        else
            err "Von außen nicht erreichbar: http://${CT_IP_RESOLVED}:${port}${HEALTH_PATH}"
            rc=1
        fi
    else
        body=$(curl -fsS --max-time 8 --resolve "${DOMAIN}:443:${CT_IP_RESOLVED}" "https://${DOMAIN}${HEALTH_PATH}" 2>/dev/null || true)
        if [[ "$body" == *'"pass"'* ]]; then
            ok "HTTPS erreichbar: https://${DOMAIN}${HEALTH_PATH}"
        else
            warn "https://${DOMAIN}${HEALTH_PATH} nicht erreichbar (DNS/Zertifikat/Proxy prüfen)."
        fi
    fi

    echo "--- Speicher im CT ---"
    pct exec "$CT_ID" -- df -h / 2>/dev/null | sed 's/^/  /' || true
    return "$rc"
}

# ── Deinstallieren ──────────────────────────────────────────────────────────
uninstall_haben() {
    header "${APP_NAME} deinstallieren"
    resolve_ct_id
    set_cred_file_path
    if ! pct status "$CT_ID" &>/dev/null; then
        die "Container ${CT_ID} existiert nicht."
    fi
    warn "Dies löscht Container ${CT_ID} mit Datenbank, Belegen, ERiC und lokalem Backup-Volume unwiderruflich!"
    warn "Ein externes RESTIC_REPOSITORY bleibt bestehen. Vorher ggf. Backup: pct exec ${CT_ID} -- docker compose -f ${APP_DIR}/compose.yml exec backup backup.sh"
    if [[ "$ASSUME_YES" != "true" ]]; then
        if [[ "$INTERACTIVE" == "1" ]]; then
            if ! ask_yes_no "Wirklich löschen?" n; then
                info "Abgebrochen – nichts gelöscht."
                return 0
            fi
        else
            die "Zum Deinstallieren --yes angeben (löscht Container ${CT_ID} und alle Daten)."
        fi
    fi
    if pct status "$CT_ID" 2>/dev/null | grep -q running; then
        info "Stoppe Container ${CT_ID} ..."
        pct stop "$CT_ID" || true
    fi
    pct destroy "$CT_ID" --purge
    ok "Container ${CT_ID} gelöscht"
    if [[ -f "$CRED_FILE" ]]; then
        rm -f "$CRED_FILE"
        ok "Zugangsdatei entfernt: ${CRED_FILE}"
    fi
}

# ── Voraussetzungen ─────────────────────────────────────────────────────────
require_root() {
    if [[ ${EUID:-$(id -u)} -ne 0 ]]; then
        die "Bitte als root auf dem Proxmox-VE-Host ausführen (Proxmox-Shell oder sudo -i)."
    fi
    command -v pct >/dev/null 2>&1 || die "pct nicht gefunden – läuft das auf einem Proxmox-VE-Host?"
    command -v pvesm >/dev/null 2>&1 || die "pvesm nicht gefunden – bitte auf dem Proxmox-VE-Host ausführen."
    command -v pveam >/dev/null 2>&1 || die "pveam nicht gefunden – bitte auf dem Proxmox-VE-Host ausführen."
    command -v openssl >/dev/null 2>&1 || die "openssl nicht gefunden."
    command -v curl >/dev/null 2>&1 || die "curl nicht gefunden."
}

# ── Hauptablauf ─────────────────────────────────────────────────────────────
main() {
    parse_args "$@"

    if [[ "$NON_INTERACTIVE" != "true" && "$ASSUME_YES" != "true" && -t 0 && -t 1 ]]; then
        INTERACTIVE=1
    fi

    if [[ "$UPDATE" == "true" || "$UNINSTALL" == "true" || "$STATUS_CHECK" == "true" ]]; then
        require_root
        if [[ "$UPDATE" == "true" ]]; then update_haben; fi
        if [[ "$STATUS_CHECK" == "true" ]]; then status_haben || exit $?; fi
        if [[ "$UNINSTALL" == "true" ]]; then uninstall_haben; fi
        exit 0
    fi

    require_root
    prompt_install
    install_haben
}

DEFAULT_PORT_FALLBACK="${PORT}"
main "$@"
