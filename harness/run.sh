#!/usr/bin/env bash
# =============================================================================
#  🧪 HabenBuchhaltungServer – Mock-Harness
#  Testet install/haben.sh End-to-End gegen gemockte Proxmox-/Container-
#  Umgebung:
#   - `unshare -rm` mappt den Harness-User auf root (EUID-Prüfung des Scripts)
#   - pct/qm/pvesh/pvesm/pveam/curl/getent/sleep + Inner-Binaries
#     (docker, systemctl, apt-get, dpkg, hostname, ...) als Mocks
#   - Installer-Script läuft ECHT; heruntergeladene Release-Dateien kommen
#     aus harness/fixtures/ (echte v0.19.1-Vorlagen)
#  Usage: bash harness/run.sh [-v]   (Exit 0 = alle Cases grün)
# =============================================================================
set -u
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPT="$ROOT/install/haben.sh"
FIX="$ROOT/harness/fixtures"
[[ -f "$SCRIPT" ]] || { echo "✘ Installer nicht gefunden: $SCRIPT"; exit 1; }
[[ -f "$FIX/compose.yml" && -f "$FIX/compose.env.example" ]] || { echo "✘ Fixtures fehlen in $FIX"; exit 1; }
VERBOSE=0
[[ "${1:-}" == "-v" ]] && VERBOSE=1

MK=$(mktemp -d /tmp/haben-harness.XXXXXX)
KEEP="${HARNESS_KEEP:-0}"
trap 'if [[ "$KEEP" == "1" ]]; then echo "(Behalten: $MK)"; else rm -rf "$MK"; fi' EXIT
HS="$MK/state"
HOSTBIN="$MK/bin-host"
INNERBIN="$MK/bin-inner"
CASES="$MK/cases"

mkdir -p "$HS" "$HOSTBIN" "$INNERBIN" "$CASES"

PASSED=0; FAILED=0; CUR_NAME=""; CUR_DIR=""
pass() { PASSED=$((PASSED+1)); echo "  ✔ $CUR_NAME – $1"; }
fail() { FAILED=$((FAILED+1)); echo "  ✘ $CUR_NAME – $1"; [[ -n "${2:-}" ]] && echo "      ↳ $2"; }

t() { CUR_NAME="$1"; CUR_DIR=$(mktemp -d "$CASES/case.XXXXXX"); reset_state; }
assert_exit() {
    local want="$1" got="$2"
    if [[ "$got" == "$want" ]]; then pass "exit=$got (erwartet $want)"; else fail "exit=$got, erwartet $want"; fi
}
assert_out() {
    if grep -qF -- "$1" "$CUR_DIR/out.log" 2>/dev/null; then pass "Ausgabe enthält: $1"
    else fail "Ausgabe enthält NICHT: $1"; fi
}
assert_no_out() {
    if grep -qF -- "$1" "$CUR_DIR/out.log" 2>/dev/null; then fail "Ausgabe enthält (sollte nicht): $1"
    else pass "Ausgabe enthält nicht (korrekt): $1"; fi
}
assert_file() { if [[ -e "$1" ]]; then pass "Datei: ${1#"$MK"}"; else fail "Datei fehlt: ${1#"$MK"}"; fi; }
assert_no_file() { if [[ ! -e "$1" ]]; then pass "Datei fehlt (korrekt): ${1#"$MK"}"; else fail "Datei existiert (sollte nicht): ${1#"$MK"}"; fi; }
assert_fcontains() {
    if [[ -f "$1" ]] && grep -qF -- "$2" "$1"; then pass "$(basename "$1") enthält: $2"
    else fail "$(basename "$1") enthält NICHT: $2"; fi
}
assert_no_fcontains() {
    if [[ -f "$1" ]] && grep -qF -- "$2" "$1"; then fail "$(basename "$1") enthält (sollte nicht): $2"
    else pass "$(basename "$1") enthält nicht (korrekt): $2"; fi
}
assert_fregex() {
    if [[ -f "$1" ]] && grep -qE -- "$2" "$1"; then pass "$(basename "$1") matcht: $2"
    else fail "$(basename "$1") matcht NICHT: $2"; fi
}
assert_calls() { # >= count needle in $HS/$2 (default calls.log)
    local want="$1" needle="$2" logfile="${3:-calls.log}" got
    got=$(grep -cF -- "$needle" "$HS/$logfile" 2>/dev/null || true)
    if [[ "$got" -ge "$want" ]]; then pass "Calls ≥$want: $needle (ist $got)"
    else fail "Calls <$want: $needle (ist $got)"; fi
}
assert_no_calls() {
    local needle="$1" logfile="${2:-calls.log}" got
    got=$(grep -cF -- "$needle" "$HS/$logfile" 2>/dev/null || true)
    if [[ "$got" -eq 0 ]]; then pass "Calls 0: $needle"
    else fail "Calls >0 (unerwartet): $needle (ist $got)"; fi
}
assert_mode() { # file perm
    local perm
    perm=$(stat -c '%a' "$1" 2>/dev/null || echo "?")
    if [[ "$perm" == "$2" ]]; then pass "$(basename "$1") Rechte $perm"; else fail "$(basename "$1") Rechte $perm, erwartet $2"; fi
}
dump_case() {
    echo "---- out.log ($CUR_NAME) ----"; tail -n 80 "$CUR_DIR/out.log" 2>/dev/null
    echo "---- docker.log ----"; tail -n 30 "$HS/docker.log" 2>/dev/null
    echo "---- calls.log ----"; tail -n 40 "$HS/calls.log" 2>/dev/null
}

# ── Echte Binaries als Symlinks bereitstellen ───────────────────────────────
realbin() { env -i /bin/sh -c "command -v $1" || { echo "✘ real binary fehlt: $1" >&2; exit 1; }; }
link_real() {
    local dest="$1"; shift
    local b
    for b in "$@"; do ln -sf "$(realbin "$b")" "$dest/$b"; done
}
link_real "$HOSTBIN" bash sh env awk sed grep cut head tail tr od mktemp tee openssl \
    seq cat mv cp rm mkdir chmod dirname basename sort uniq readlink date printf ls touch \
    stat id uname wc sleep sha256sum ln base64 install timeout df
link_real "$INNERBIN" bash sh env awk sed grep cut head tail tr od mktemp tee openssl \
    seq cat mv cp rm mkdir chmod dirname basename sort uniq readlink date printf ls touch \
    stat id uname wc sleep sha256sum ln base64 install timeout df

# ── Mocks (Host + Inner teilen sich die State-Dateien) ─────────────────────
cat > "$MK/mock-sleep" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF

cat > "$MK/mock-pvesh" <<'EOF'
#!/usr/bin/env bash
HS="${HARNESS_STATE:?}"
echo "pvesh $*" >> "$HS/calls.log"
if [[ "$1 $2" == "get /cluster/nextid" ]]; then
    cat "$HS/next_id" 2>/dev/null || echo 113
    exit 0
fi
echo "{}"
exit 0
EOF

cat > "$MK/mock-qm" <<'EOF'
#!/usr/bin/env bash
HS="${HARNESS_STATE:?}"
echo "qm $*" >> "$HS/calls.log"
if [[ "${1:-}" == "list" ]]; then
    printf '      VMID NAME                 STATUS     MEM(MB)    BOOTDISK(GB) PID\n'
    exit 0
fi
exit 2
EOF

cat > "$MK/mock-pvesm" <<'EOF'
#!/usr/bin/env bash
HS="${HARNESS_STATE:?}"
echo "pvesm $*" >> "$HS/calls.log"
printf 'Name                    Type     Status           Total (KiB)      Used (KiB) Available (KiB)        %%\n'
if [[ -f "$HS/minimal_storage" ]]; then
    printf 'local                   dir      active              71126168        66000000         5126168    92.83%%\n'
    exit 0
fi
if [[ -f "$HS/no_thin" ]]; then
    printf 'local                   dir      active              71126168        28422604        39044812   39.96%%\n'
    exit 0
fi
printf 'local                   dir      active              71126168        28422604        39044812   39.96%%\n'
printf 'local-lvm               lvmthin  active             165195776       130355986        34839789   78.91%%\n'
exit 0
EOF

cat > "$MK/mock-pveam" <<'EOF'
#!/usr/bin/env bash
HS="${HARNESS_STATE:?}"
echo "pveam $*" >> "$HS/calls.log"
case "${1:-}" in
    update) exit 0 ;;
    available)
        [[ -f "$HS/no_debian13" ]] || echo "system          debian-13-standard_13.6-1_amd64.tar.zst  123456789"
        [[ -f "$HS/no_debian12" ]] || echo "system          debian-12-standard_12.12-1_amd64.tar.zst  123456789"
        [[ -f "$HS/no_debian13" ]] || echo "system          debian-13-standard_13.6-1_arm64.tar.zst  123456789"
        exit 0 ;;
    download)
        mkdir -p "$HS/templates"
        touch "$HS/templates/${3:-unknown}"
        exit 0 ;;
    list)
        if [[ -d "$HS/templates" ]]; then
            for f in "$HS/templates"/*; do
                [[ -e "$f" ]] || continue
                echo "local:vztmpl/$(basename "$f")  118.00MB"
            done
        fi
        exit 0 ;;
esac
exit 0
EOF

cat > "$MK/mock-pct" <<'EOF'
#!/usr/bin/env bash
# pct-Mock: State in $HARNESS_STATE, Mock-Root = dirname davon
set -u
HS="${HARNESS_STATE:?}"
MK="$(dirname "$HS")"
echo "pct $*" >> "$HS/calls.log"
cmd="${1:-}"; id="${2:-}"
[[ $# -gt 0 ]] && shift
[[ $# -gt 0 ]] && shift

rewrite_path() {
    local a="$1" mkapp="$MK/opt/haben"
    a="${a//"$mkapp"/@@APPDIR@@}"
    a="${a//\/opt\/haben/$MK/opt/haben}"
    a="${a//\/etc\//$MK/etc/}"
    a="${a//\/var\/log\//$MK/var/log/}"
    a="${a//\/root\//$MK/root/}"
    a="${a//@@APPDIR@@/$MK/opt/haben}"
    printf '%s' "$a"
}

case "$cmd" in
    list)
        printf 'VMID       Status     Lock Name\n'
        [[ -s "$HS/ct_list" ]] && cat "$HS/ct_list"
        exit 0 ;;
    status)
        f="$HS/ct_${id}.status"
        [[ -f "$f" ]] || exit 2
        echo "status: $(cat "$f")"; exit 0 ;;
    create)
        if [[ -f "$HS/create_fail" ]]; then echo "mock: create fehlgeschlagen" >&2; exit 255; fi
        tmpl="${1:-}"; [[ -n "${1:-}" ]] && shift
        tmpl_base="${tmpl##*/}"
        [[ -f "$HS/templates/$tmpl_base" ]] || { echo "mock: Template $tmpl nicht vorhanden" >&2; exit 2; }
        { echo "TEMPLATE=$tmpl"; echo "ARGS=$*"; } > "$HS/ct_${id}.create"
        hostname="ct-$id"; prev=""
        for a in "$@"; do
            if [[ "$prev" == "--hostname" ]]; then hostname="$a"; fi
            prev="$a"
        done
        {
            echo "hostname: $hostname"
            for key in cores memory; do
                prev=""
                for a in "$@"; do
                    [[ "$prev" == "--$key" ]] && echo "$key: $a"
                    prev="$a"
                done
            done
            prev=""
            for a in "$@"; do
                if [[ "$prev" == "--rootfs" ]]; then
                    st="${a%%:*}"; sz="${a##*:}"
                    [[ "$sz" =~ ^[0-9]+$ ]] && sz="${sz}G"
                    echo "rootfs: ${st}:vm-${id}-disk-0,size=${sz}"
                fi
                prev="$a"
            done
        } > "$HS/ct_${id}.conf"
        echo "$id running $hostname" >> "$HS/ct_list"
        echo "running" > "$HS/ct_${id}.status"
        echo "$hostname" > "$HS/ct_${id}.hostname"
        exit 0 ;;
    start)
        [[ -f "$HS/ct_${id}.status" ]] || { echo "mock: CT $id unbekannt" >&2; exit 2; }
        echo "running" > "$HS/ct_${id}.status"
        sed -i "s|^$id .*|$id running $(cat "$HS/ct_${id}.hostname" 2>/dev/null || echo ct-$id)|" "$HS/ct_list"
        exit 0 ;;
    stop)
        [[ -f "$HS/ct_${id}.status" ]] || { echo "mock: CT $id unbekannt" >&2; exit 2; }
        echo "stopped" > "$HS/ct_${id}.status"
        sed -i "s|^$id .*|$id stopped $(cat "$HS/ct_${id}.hostname" 2>/dev/null || echo ct-$id)|" "$HS/ct_list"
        exit 0 ;;
    destroy)
        sed -i "/^$id /d" "$HS/ct_list"
        rm -f "$HS/ct_${id}".status "$HS/ct_${id}".create "$HS/ct_${id}".hostname "$HS/ct_${id}".conf
        exit 0 ;;
    config)
        [[ -f "$HS/ct_${id}.conf" ]] && cat "$HS/ct_${id}.conf"
        exit 0 ;;
    push)
        src="${1:-}"; dst="${2:-}"; shift 2 2>/dev/null || true
        perms=""
        while [[ $# -gt 0 ]]; do
            case "$1" in
                --perms) perms="${2:-}"; shift 2 ;;
                *) shift ;;
            esac
        done
        rdst="$(rewrite_path "$dst")"
        mkdir -p "$(dirname "$rdst")"
        cp "$src" "$rdst"
        [[ -n "$perms" ]] && chmod "$perms" "$rdst"
        exit 0 ;;
    exec)
        [[ "${1:-}" == "--" ]] && shift
        if [[ ! -f "$HS/ct_${id}.status" || "$(cat "$HS/ct_${id}.status" 2>/dev/null)" != "running" ]]; then
            echo "mock: CT $id läuft nicht" >&2
            exit 255
        fi
        newargs=()
        for a in "$@"; do newargs+=("$(rewrite_path "$a")"); done
        exec env -i PATH="$MK/bin-inner" HARNESS_STATE="$HS" MKROOT="$MK" \
            HARNESS_FIXTURES="${HARNESS_FIXTURES:-}" \
            HOME="$MK/root" TERM=dumb LANG=C.UTF-8 \
            "${newargs[@]}"
        ;;
    *)
        exit 0 ;;
esac
EOF

cat > "$MK/mock-curl" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
FIX="${HARNESS_FIXTURES:-}"
echo "curl $*" >> "$HS/curl_calls.log"
out=""; url=""; wfmt=""
args=("$@"); i=0
while [[ $i -lt ${#args[@]} ]]; do
    a="${args[$i]}"
    case "$a" in
        -o) out="${args[$((i+1))]:-}"; i=$((i+2)) ;;
        -w) wfmt="${args[$((i+1))]:-}"; i=$((i+2)) ;;
        --max-time|--retry|--retry-delay|-H|-A|-u|--resolve|--connect-timeout) i=$((i+2)) ;;
        -*) i=$((i+1)) ;;
        *) url="$a"; i=$((i+1)) ;;
    esac
done
write_out() {
    if [[ "$out" == "/dev/null" ]]; then
        cat > /dev/null
    elif [[ -n "$out" ]]; then
        mkdir -p "$(dirname "$out")"
        cat > "$out"
    else
        cat
    fi
}
case "$url" in
    *api.github.com/repos/Speicherstadt/haben/releases/latest*)
        if [[ -f "$HS/api_fail" ]]; then exit 22; fi
        tag="$(cat "$HS/latest_tag" 2>/dev/null || echo v9.9.9)"
        printf '{"tag_name":"%s"}\n' "$tag" | write_out
        exit 0 ;;
    *github.com/Speicherstadt/haben/releases/latest*)
        tag="$(cat "$HS/latest_tag" 2>/dev/null || echo v9.9.9)"
        printf 'https://github.com/Speicherstadt/haben/releases/latest/tag/%s' "$tag"
        exit 0 ;;
    *raw.githubusercontent.com/Speicherstadt/haben/*)
        if [[ "$url" == *compose.env.example ]]; then src="$FIX/compose.env.example"; else src="$FIX/compose.yml"; fi
        cat "$src" | write_out
        exit 0 ;;
    *download.docker.com*)
        echo "-----BEGIN PGP PUBLIC KEY BLOCK-----" | write_out
        exit 0 ;;
    *api/health*)
        if [[ -f "$HS/health_fail" ]]; then exit 22; fi
        printf '{"status":"pass"}\n'
        exit 0 ;;
    *)
        printf '<html>Haben</html>\n'
        exit 0 ;;
esac
EOF

cat > "$MK/mock-getent" <<'EOF'
#!/usr/bin/env bash
HS="${HARNESS_STATE:?}"
if [[ "${1:-}" == "hosts" ]]; then
    case "${2:-}" in
        github.com) echo "140.82.121.4 github.com"; exit 0 ;;
        *)
            if [[ -f "$HS/dns_domain_ip" ]]; then echo "$(cat "$HS/dns_domain_ip") $2"; exit 0; fi
            exit 2 ;;
    esac
fi
exit 2
EOF

cat > "$MK/mock-hostname" <<'EOF'
#!/usr/bin/env bash
HS="${HARNESS_STATE:?}"
if [[ "${1:-}" == "-I" ]]; then
    cat "$HS/ct_ip" 2>/dev/null || echo 10.120.5.42
else
    echo haben
fi
EOF

cat > "$MK/mock-systemctl" <<'EOF'
#!/usr/bin/env bash
HS="${HARNESS_STATE:?}"
echo "systemctl $*" >> "$HS/systemctl.log"
case "${1:-}" in
    enable) exit 0 ;;
    daemon-reload) exit 0 ;;
    start|restart) touch "$HS/haben_active" "$HS/container_app_exists" "$HS/container_backup_exists" "$HS/container_caddy_exists"; exit 0 ;;
    stop) rm -f "$HS/haben_active"; exit 0 ;;
    is-active)
        if [[ "$*" == *"--quiet"* ]]; then
            [[ -f "$HS/haben_active" ]] && exit 0 || exit 3
        fi
        if [[ -f "$HS/haben_active" ]]; then echo active; exit 0; else echo inactive; exit 3; fi ;;
    status) [[ -f "$HS/haben_active" ]] && echo "active (running)" || echo "inactive"; exit 0 ;;
esac
exit 0
EOF

cat > "$MK/mock-aptget" <<'EOF'
#!/usr/bin/env bash
HS="${HARNESS_STATE:?}"
echo "apt-get $*" >> "$HS/apt.log"
exit 0
EOF

cat > "$MK/mock-timedatectl" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF

cat > "$MK/mock-dpkg" <<'EOF'
#!/usr/bin/env bash
if [[ "${1:-}" == "--print-architecture" ]]; then echo amd64; exit 0; fi
exit 0
EOF

cat > "$MK/mock-docker" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
echo "docker $*" >> "$HS/docker.log"
[[ "${1:-}" == "compose" ]] || exit 0
shift
joined=" $* "
if [[ "$joined" == *" version "* ]]; then echo "2.40.3"; exit 0; fi
if [[ "$joined" == *" config "* ]]; then
    [[ -f compose.yml && -f compose.override.yml && -f .env ]] || { echo "config: Datei fehlt" >&2; exit 1; }
    exit 0
fi
if [[ "$joined" == *" pull "* ]]; then
    [[ -f "$HS/pull_fail" ]] && exit 1
    exit 0
fi
if [[ "$joined" == *" ps "* ]]; then
    if [[ "$joined" == *"--status running -q"* || "$joined" == *" -aq "* ]]; then
        for last in "$@"; do :; done
        [[ -f "$HS/container_${last}_exists" ]] && echo "cid-${last}"
    else
        printf 'NAME        STATUS\nhaben-app   running\n'
    fi
    exit 0
fi
if [[ "$joined" == *" up "* ]]; then
    touch "$HS/container_db_exists"
    if [[ "$joined" == *"--wait db"* ]]; then :; fi
    exit 0
fi
if [[ "$joined" == *" stop "* || "$joined" == *" down "* ]]; then exit 0; fi
if [[ "$joined" == *" logs "* ]]; then echo "(mock log)"; exit 0; fi
if [[ "$joined" == *" backup.sh"* ]]; then
    [[ -f "$HS/backup_fail" ]] && exit 1
    echo "backup ok"; exit 0
fi
if [[ "$joined" == *" psql "* || "$joined" == *" createuser "* ]]; then
    # Unerweiterte Platzhalter im SQL (z. B. ${app_pw}) dürfen nie ankommen
    if [[ "$joined" == *'${app_pw}'* || "$joined" == *'$app_pw'* ]]; then
        echo "SQL enthält nicht expandiertes app_pw" >&2
        exit 1
    fi
    if [[ "$joined" == *"SELECT 1 FROM pg_roles"* ]]; then
        [[ -f "$HS/role_exists" ]] && echo 1
        exit 0
    fi
    if [[ "$joined" == *"CREATE ROLE haben_app"* ]]; then
        [[ "$joined" == *"PASSWORD '"* ]] || { echo "SQL ohne Passwort" >&2; exit 1; }
        touch "$HS/role_exists"
        echo "CREATE ROLE"
        exit 0
    fi
    if [[ "$joined" == *"ALTER ROLE haben_app"* ]]; then
        [[ "$joined" == *"PASSWORD '"* ]] || { echo "SQL ohne Passwort" >&2; exit 1; }
        echo "ALTER ROLE"
        exit 0
    fi
    exit 0
fi
exit 0
EOF

chmod +x "$MK"/mock-*
ln -sf "$MK/mock-sleep"      "$HOSTBIN/sleep"
ln -sf "$MK/mock-curl"       "$HOSTBIN/curl"
ln -sf "$MK/mock-pct"        "$HOSTBIN/pct"
ln -sf "$MK/mock-pveam"      "$HOSTBIN/pveam"
ln -sf "$MK/mock-pvesm"      "$HOSTBIN/pvesm"
ln -sf "$MK/mock-pvesh"      "$HOSTBIN/pvesh"
ln -sf "$MK/mock-qm"         "$HOSTBIN/qm"
ln -sf "$MK/mock-getent"     "$HOSTBIN/getent"

ln -sf "$MK/mock-sleep"      "$INNERBIN/sleep"
ln -sf "$MK/mock-curl"       "$INNERBIN/curl"
ln -sf "$MK/mock-systemctl"  "$INNERBIN/systemctl"
ln -sf "$MK/mock-aptget"     "$INNERBIN/apt-get"
ln -sf "$MK/mock-docker"     "$INNERBIN/docker"
ln -sf "$MK/mock-hostname"   "$INNERBIN/hostname"
ln -sf "$MK/mock-getent"     "$INNERBIN/getent"
ln -sf "$MK/mock-timedatectl" "$INNERBIN/timedatectl"
ln -sf "$MK/mock-dpkg"       "$INNERBIN/dpkg"

# ── State zurücksetzen ──────────────────────────────────────────────────────
reset_state() {
    rm -rf "${MK:?}/state" "${MK:?}/opt" "${MK:?}/etc" "${MK:?}/var" "${MK:?}/root" "${MK:?}/home" "${MK:?}/install.log"
    mkdir -p "$HS" "$MK/opt/haben" "$MK/etc/systemd/system" "$MK/etc/apt/sources.list.d" \
        "$MK/var/log" "$MK/root" "$MK/home" "$CASES"
    echo "10.120.5.42" > "$HS/ct_ip"
    echo "113" > "$HS/next_id"
    echo "v9.9.9" > "$HS/latest_tag"
    printf 'NAME="Debian GNU/Linux"\nVERSION_ID="13"\nVERSION_CODENAME=trixie\n' > "$MK/etc/os-release"
    : > "$HS/calls.log"
    : > "$HS/docker.log"
    : > "$HS/systemctl.log"
    : > "$HS/curl_calls.log"
}

# Installer in root-User-Namespace mit Mocks ausführen
run_installer() {
    local name="$1"; shift
    local want="${EXPECT_EXIT:-0}"
    local ec=0
    ( cd "$ROOT" && unshare -rm env -i \
        PATH="$HOSTBIN" \
        HARNESS_STATE="$HS" HARNESS_FIXTURES="$FIX" \
        HOME="$MK/home" TERM=dumb LANG=C.UTF-8 \
        APP_DIR="$MK/opt/haben" \
        CRED_FILE="$MK/root/haben-zugaenge.txt" \
        HABEN_LOG_FILE="$MK/install.log" \
        bash -c 'exec "$1" "${@:2}"' _ "$SCRIPT" "$@" ) > "$CUR_DIR/out.log" 2>&1 || ec=$?
    assert_exit "$want" "$ec"
    if [[ $VERBOSE == 1 || "$ec" != "$want" ]]; then
        [[ "$ec" != "$want" ]] && { echo "---- Ausgabe ($name) ----"; tail -n 60 "$CUR_DIR/out.log"; }
    fi
    return 0
}

# ══════════════════════════════════════════════════════════════════════════
echo "🧪 HabenBuchhaltungServer Mock-Harness"
echo "   Installer: $SCRIPT"
echo

# ── 1. Hilfe / Argumente ────────────────────────────────────────────────────
t "Hilfe"
run_installer "help" --help
assert_out "HabenBuchhaltungServer-Installer"
assert_out "--behind-proxy"
assert_out "--non-interactive"

t "Unbekannte Option"
EXPECT_EXIT=1 run_installer "unknown" --gibtsnicht
assert_out "Unbekannte Option"

t "Positionale ID"
EXPECT_EXIT=1 run_installer "positional" 113
assert_out "--id 113"

t "Nicht root"
ec=0
( cd "$ROOT" && env -i PATH="$HOSTBIN" HARNESS_STATE="$HS" HARNESS_FIXTURES="$FIX" \
    APP_DIR="$MK/opt/haben" CRED_FILE="$MK/root/haben-zugaenge.txt" HABEN_LOG_FILE="$MK/install.log" \
    bash "$SCRIPT" --status ) > "$CUR_DIR/out.log" 2>&1 || ec=$?
assert_exit 1 "$ec"
assert_out "als root"

t "Ungültiger Port"
EXPECT_EXIT=1 run_installer "port" --yes --port 80
assert_out "Ungültiger Port"

t "Ungültige Domain mit https://"
EXPECT_EXIT=1 run_installer "domain" --yes --domain https://haben.example.de
assert_out "Ungültige Domain"

t "Ungültige CT-ID"
EXPECT_EXIT=1 run_installer "ctid" --yes --id abc
assert_out "CTID muss numerisch"

t "Proxy ohne URL"
EXPECT_EXIT=1 run_installer "proxy-nourl" --yes --behind-proxy
assert_out "wird --url"

t "URL ohne Proxy"
EXPECT_EXIT=1 run_installer "url-alone" --yes --url https://haben.example.de
assert_out "gehört zu --behind-proxy"

t "Widersprüchliche Domain/URL"
EXPECT_EXIT=1 run_installer "proxy-mismatch" --yes --behind-proxy --domain a.example.de --url https://b.example.de
assert_out "widersprechen sich"

# ── 2. LAN-Installation (Default) ───────────────────────────────────────────
t "LAN-Installation (Default, --yes)"
run_installer "lan" --yes
assert_out "Haben – Installation abgeschlossen"
assert_out "http://10.120.5.42:8797"
assert_out "Einrichtungscode:"
assert_out "Erster Aufruf: http://10.120.5.42:8797/setup"
assert_out "Einrichtungscode: "
assert_calls 1 "pct create 113"
assert_fcontains "$HS/ct_113.create" "--hostname haben"
assert_fcontains "$HS/ct_113.create" "--features nesting=1,keyctl=1"
assert_fcontains "$HS/ct_113.create" "--onboot 1"
assert_fcontains "$HS/ct_113.create" "local-lvm:20"
assert_fcontains "$HS/ct_113.create" "--unprivileged 1"
assert_fcontains "$HS/ct_113.create" "debian-13-standard"
assert_fcontains "$HS/ct_113.create" "ip=dhcp"
assert_file "$MK/opt/haben/compose.yml"
assert_file "$MK/opt/haben/compose.override.yml"
assert_file "$MK/opt/haben/.env"
assert_mode "$MK/opt/haben/.env" 600
assert_file "$MK/opt/haben/url-sync.sh"
assert_mode "$MK/opt/haben/url-sync.sh" 755
assert_file "$MK/opt/haben/mode"
assert_fcontains "$MK/opt/haben/mode" "lan"
assert_file "$MK/opt/haben/version"
assert_fcontains "$MK/opt/haben/version" "v9.9.9"
assert_file "$MK/opt/haben/port"
assert_fcontains "$MK/opt/haben/port" "8797"
assert_no_file "$MK/opt/haben/.bootstrap-db.sh"
assert_fcontains "$MK/opt/haben/.env" "DOMAIN=10.120.5.42"
assert_fcontains "$MK/opt/haben/.env" "HABEN_PUBLIC_URL=http://10.120.5.42:8797"
assert_fregex "$MK/opt/haben/.env" "^DB_PASSWORD=[0-9a-f]{48}$"
assert_fregex "$MK/opt/haben/.env" "^DATABASE_URL=postgres://haben_app:[0-9a-f]{48}@db:5432/haben$"
assert_fregex "$MK/opt/haben/.env" "^MIGRATION_DATABASE_URL=postgres://haben:[0-9a-f]{48}@db:5432/haben$"
assert_fregex "$MK/opt/haben/.env" "^AUTH_SECRET=.{43,}$"
assert_fregex "$MK/opt/haben/.env" "^ENCRYPTION_KEY=.{43,}$"
assert_fregex "$MK/opt/haben/.env" "^RESTIC_PASSWORD=.{43,}$"
assert_fregex "$MK/opt/haben/.env" "^HABEN_SETUP_CODE=[0-9a-f]{16}$"
assert_fcontains "$MK/opt/haben/.env" "ERIC_AUTO_INSTALL="
assert_no_fcontains "$MK/opt/haben/.env" "ERIC_AUTO_INSTALL=ja"
assert_fcontains "$MK/opt/haben/compose.override.yml" "profiles: [\"caddy-deaktiviert\"]"
assert_fcontains "$MK/opt/haben/compose.override.yml" "\"8797:3000\""
assert_fcontains "$MK/opt/haben/compose.override.yml" "BETTER_AUTH_URL: \"\${HABEN_PUBLIC_URL}\""
assert_no_fcontains "$MK/opt/haben/compose.override.yml" "127.0.0.1:8797"
assert_fcontains "$MK/opt/haben/url-sync.sh" "PORT=\"8797\""
assert_fcontains "$MK/etc/systemd/system/haben.service" "ExecStartPre=$MK/opt/haben/url-sync.sh"
assert_fcontains "$MK/etc/systemd/system/haben.service" "docker compose --project-directory $MK/opt/haben"
assert_calls 1 "up -d --wait db" docker.log
assert_calls 1 "CREATE ROLE haben_app" docker.log
assert_calls 1 "pull" docker.log
assert_calls 1 "systemctl restart haben.service" systemctl.log
assert_calls 1 "systemctl enable haben.service" systemctl.log
assert_calls 1 "/api/health" curl_calls.log
assert_file "$MK/root/haben-zugaenge.txt"
assert_mode "$MK/root/haben-zugaenge.txt" 600
assert_fcontains "$MK/root/haben-zugaenge.txt" "URL       : http://10.120.5.42:8797"
assert_fcontains "$MK/root/haben-zugaenge.txt" "Einrichtungscode"
assert_fcontains "$MK/root/haben-zugaenge.txt" "ENCRYPTION_KEY="
assert_fcontains "$MK/root/haben-zugaenge.txt" "RESTIC_PASSWORD="
assert_fcontains "$MK/var/log/haben-setup.log" "DOCKER_INSTALL_OK"
assert_out "LAN-Modus: kein HTTPS"
assert_out "ERiC (ELSTER) ist nicht enthalten"

# ── 3. LAN: statische IP, eigener Port, kleines RAM-Warnung ────────────────
t "LAN mit statischer IP, Port 8801, 3072 MB RAM"
run_installer "lan-static" --yes --id 120 --ip 10.120.7.60/24 --gateway 10.120.7.1 --port 8801 --memory 3072
assert_out "Haben – Installation abgeschlossen"
assert_out "http://10.120.7.60:8801"
assert_out "empfohlen sind 4096 MB"
assert_fcontains "$HS/ct_120.create" "ip=10.120.7.60/24,gw=10.120.7.1"
assert_fcontains "$MK/opt/haben/.env" "HABEN_PUBLIC_URL=http://10.120.7.60:8801"
assert_fcontains "$MK/opt/haben/compose.override.yml" "\"8801:3000\""
assert_fcontains "$MK/opt/haben/port" "8801"

# ── 4. Domain-Modus ─────────────────────────────────────────────────────────
t "Domain-Modus (--domain) mit Caddy"
echo "10.120.5.42" > "$HS/dns_domain_ip"
echo "10.120.5.42" > "$HS/ct_ip"
run_installer "domain" --yes --id 114 --domain haben.example.de
assert_out "Haben – Installation abgeschlossen"
assert_out "https://haben.example.de"
assert_out "Modus: Domain"
assert_fcontains "$MK/opt/haben/.env" "DOMAIN=haben.example.de"
assert_no_fcontains "$MK/opt/haben/.env" "HABEN_PUBLIC_URL="
assert_fcontains "$MK/opt/haben/compose.override.yml" "127.0.0.1:8797:3000"
assert_no_fcontains "$MK/opt/haben/compose.override.yml" "caddy-deaktiviert"
assert_fcontains "$MK/opt/haben/mode" "domain"
assert_calls 1 "ps --status running -q caddy" docker.log
assert_calls 1 "https://haben.example.de/api/health" curl_calls.log
assert_out "HTTPS über Caddy erreichbar"
assert_out "DNS: haben.example.de → 10.120.5.42"

# ── 5. Domain-Modus: DNS zeigt woanders hin → Warnung, kein Fehler ─────────
t "Domain-Modus mit falscher DNS-Auflösung"
echo "203.0.113.5" > "$HS/dns_domain_ip"
run_installer "domain-dns" --yes --id 115 --domain buch.example.de
assert_out "Haben – Installation abgeschlossen"
assert_out "zeigt auf 203.0.113.5"
assert_no_fcontains "$MK/opt/haben/.env" "HABEN_PUBLIC_URL="

# ── 6. Behind-Proxy-Modus ──────────────────────────────────────────────────
t "Behind-Proxy-Modus (--behind-proxy --url)"
run_installer "proxy" --yes --id 116 --behind-proxy --url https://rechnung.example.de
assert_out "Haben – Installation abgeschlossen"
assert_out "https://rechnung.example.de"
assert_out "Modus: Behind-Proxy"
assert_fcontains "$MK/opt/haben/.env" "DOMAIN=rechnung.example.de"
assert_fcontains "$MK/opt/haben/.env" "HABEN_PUBLIC_URL=https://rechnung.example.de"
assert_fcontains "$MK/opt/haben/compose.override.yml" "profiles: [\"caddy-deaktiviert\"]"
assert_fcontains "$MK/opt/haben/compose.override.yml" "\"8797:3000\""
assert_fcontains "$MK/opt/haben/compose.override.yml" "BETTER_AUTH_URL: \"\${HABEN_PUBLIC_URL}\""
assert_fcontains "$MK/opt/haben/mode" "proxy"
assert_no_calls "ps --status running -q caddy" docker.log

# ── 7. ERiC-Option ─────────────────────────────────────────────────────────
t "--eric setzt ERIC_AUTO_INSTALL=ja"
run_installer "eric" --yes --id 117 --eric
assert_out "Haben – Installation abgeschlossen"
assert_fcontains "$MK/opt/haben/.env" "ERIC_AUTO_INSTALL=ja"
assert_out "ERIC_AUTO_INSTALL=ja gesetzt"

# ── 8. Storage-/Template-Wahl ──────────────────────────────────────────────
t "Storage: Thin-Pool bevorzugt"
run_installer "thin" --yes --id 118
assert_fcontains "$HS/ct_118.create" "local-lvm:20"
assert_out "Storage automatisch gewählt: local-lvm"

t "Storage: kein Thin-Pool → dir"
touch "$HS/no_thin"
run_installer "nothin" --yes --id 119
assert_fcontains "$HS/ct_119.create" "local:20"

t "Storage: zu wenig Platz → Fehler"
touch "$HS/minimal_storage"
EXPECT_EXIT=1 run_installer "small" --yes --id 121
assert_out "Kein Storage mit rootdir-Unterstützung"
assert_no_calls "pct create 121"

t "Template: Debian-13 fehlt → Debian-12"
touch "$HS/no_debian13"
run_installer "deb12" --yes --id 122
assert_fcontains "$HS/ct_122.create" "debian-12-standard"
assert_out "debian-12-standard"

# ── 9. Update-Flow ─────────────────────────────────────────────────────────
t "Update: Backup, Pull, Neustart, Version"
reset_state
run_installer "upd-install" --yes --id 130
: > "$HS/calls.log"; : > "$HS/docker.log"; : > "$HS/systemctl.log"
echo "v9.9.8" > "$HS/latest_tag"
run_installer "upd" --update --id 130 --yes
assert_out "Update abgeschlossen: v9.9.9 → v9.9.8"
assert_out "Haben – Update abgeschlossen"
assert_calls 1 "backup.sh" docker.log
assert_calls 1 "pull" docker.log
assert_calls 1 "up -d" docker.log
assert_fcontains "$MK/opt/haben/version" "v9.9.8"
assert_fcontains "$MK/opt/haben/compose.yml" "tristanteu/haben"

t "Update: Backup-Fehler, --force, feste Version"
run_installer "upd-install2" --yes --id 131
: > "$HS/calls.log"; : > "$HS/docker.log"
touch "$HS/backup_fail"
EXPECT_EXIT=1 run_installer "upd-backupfail" --update --id 131 --yes
assert_out "Vorab-Backup fehlgeschlagen"
assert_no_calls "pull" docker.log
assert_fcontains "$MK/opt/haben/version" "v9.9.9"

: > "$HS/calls.log"; : > "$HS/docker.log"
run_installer "upd-force" --update --id 131 --yes --force
assert_out "--force: Vorab-Backup wird übersprungen"
assert_out "Update abgeschlossen"
assert_calls 1 "pull" docker.log

rm -f "$HS/backup_fail"
: > "$HS/calls.log"; : > "$HS/docker.log"
run_installer "upd-ver" --update --id 131 --yes --version 0.19.1
assert_out "Ziel: v0.19.1"
assert_fcontains "$MK/opt/haben/version" "v0.19.1"

# ── 10. Idempotenz: existierender CT → Update ──────────────────────────────
t "Installation auf vorhandenen CT → Update"
reset_state
run_installer "idem-install" --yes --id 132
: > "$HS/calls.log"; : > "$HS/docker.log"
run_installer "idem-again" --yes --id 132
assert_out "existiert bereits"
assert_out "Update abgeschlossen"
assert_no_calls "pct create 132"

t "Unvollständige Installation fortsetzen (Secrets + Rolle bleiben)"
reset_state
mkdir -p "$HS/templates"
touch "$HS/templates/debian-13-standard_13.6-1_amd64.tar.zst"
HARNESS_STATE="$HS" "$MK/mock-pct" create 140 local:vztmpl/debian-13-standard_13.6-1_amd64.tar.zst \
    --hostname haben --cores 2 --memory 4096 --rootfs local-lvm:20 --password x >/dev/null 2>&1
cat > "$MK/opt/haben/.env" <<'ENVEOF'
DOMAIN=alt
DB_PASSWORD=111111111111111111111111111111111111111111111111
DATABASE_URL=postgres://haben_app:222222222222222222222222222222222222222222222222@db:5432/haben
MIGRATION_DATABASE_URL=postgres://haben:111111111111111111111111111111111111111111111111@db:5432/haben
AUTH_SECRET=resume-auth-secret-0123456789012345678901234567
ENCRYPTION_KEY=resume-encryption-key-0123456789012345678901
RESTIC_PASSWORD=resume-restic-password-0123456789012345678901
HABEN_SETUP_CODE=resumecode123456
ENVEOF
touch "$HS/role_exists"
: > "$HS/calls.log"
run_installer "resume" --yes --id 140
assert_out "unvollständig"
assert_out "Setze unvollständige Installation"
assert_out "vorhandene Secrets bleiben erhalten"
assert_out "Haben – Installation abgeschlossen"
assert_no_calls "pct create 140"
assert_fcontains "$MK/opt/haben/.env" "HABEN_PUBLIC_URL=http://10.120.5.42:8797"
assert_fcontains "$MK/opt/haben/.env" "DB_PASSWORD=111111111111111111111111111111111111111111111111"
assert_fcontains "$MK/opt/haben/.env" "DATABASE_URL=postgres://haben_app:222222222222222222222222222222222222222222222222@db:5432/haben"
assert_fcontains "$MK/opt/haben/.env" "HABEN_SETUP_CODE=resumecode123456"
assert_fcontains "$MK/root/haben-zugaenge.txt" "resumecode123456"
assert_calls 1 "ALTER ROLE haben_app" docker.log
assert_calls 1 "PASSWORD '222222222222222222222222222222222222222222222222'" docker.log
assert_no_calls "CREATE ROLE haben_app" docker.log
assert_file "$MK/root/haben-zugaenge.txt"

t "Fremder Container mit gleicher ID wird nicht angefasst"
reset_state
mkdir -p "$HS/templates"
touch "$HS/templates/debian-13-standard_13.6-1_amd64.tar.zst"
HARNESS_STATE="$HS" "$MK/mock-pct" create 141 local:vztmpl/debian-13-standard_13.6-1_amd64.tar.zst \
    --hostname fremd --cores 2 --memory 4096 --rootfs local-lvm:20 --password x >/dev/null 2>&1
: > "$HS/calls.log"
EXPECT_EXIT=1 run_installer "fremd" --yes --id 141
assert_out "gehört nicht zu Haben"
assert_no_calls "pct destroy 141"

# ── 11. Status ─────────────────────────────────────────────────────────────
t "Status nach Installation"
reset_state
run_installer "status-install" --yes --id 133
: > "$HS/calls.log"
run_installer "status" --status --id 133
assert_out "Haben – Status"
assert_out "systemd-Unit haben.service aktiv"
assert_out "Health: {\"status\":\"pass\"}"
assert_out "Von außen erreichbar: http://10.120.5.42:8797/api/health"
assert_out "Version   : v9.9.9"

t "Status: CT existiert nicht"
EXPECT_EXIT=1 run_installer "status-missing" --status --id 199
assert_out "existiert nicht"

# ── 12. Deinstallieren ─────────────────────────────────────────────────────
t "Uninstall: ohne --yes verweigert, mit --yes gelöscht"
run_installer "uninst-install" --yes --id 134
EXPECT_EXIT=1 run_installer "uninst-noyes" --uninstall --id 134 < /dev/null
assert_out "--yes angeben"
assert_file "$HS/ct_134.status"

: > "$HS/calls.log"
run_installer "uninst" --uninstall --id 134 --yes
assert_out "Container 134 gelöscht"
assert_calls 1 "pct stop 134"
assert_calls 1 "pct destroy 134 --purge"
assert_no_file "$HS/ct_134.status"
assert_no_file "$MK/root/haben-zugaenge.txt"

# ── 13. Fehlerfälle ────────────────────────────────────────────────────────
t "Create-Fehler liefert Fehlerkette"
reset_state
touch "$HS/create_fail"
EXPECT_EXIT=255 run_installer "createfail" --yes --id 135
assert_out "Installationsfehler"

t "Health-Fehler bricht ab"
reset_state
touch "$HS/health_fail"
EXPECT_EXIT=1 run_installer "healthfail" --yes --id 136
assert_out "Health-Endpunkt antwortet nicht"

# ── 14. Seed: API nicht erreichbar → Redirect-Fallback ─────────────────────
t "GitHub-API down → Fallback über releases/latest"
reset_state
touch "$HS/api_fail"
run_installer "apifallback" --yes --id 137
assert_out "Ziel-Release: v9.9.9"
assert_out "Haben – Installation abgeschlossen"

# ══════════════════════════════════════════════════════════════════════════
echo
echo "Ergebnis: ${PASSED} bestanden, ${FAILED} fehlgeschlagen"
if [[ "$FAILED" -gt 0 ]]; then
    echo "Verbleibender Mock-Root: $MK"
    KEEP=1
    exit 1
fi
exit 0
