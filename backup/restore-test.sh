#!/usr/bin/env bash
#
# Zet het laatste archief echt terug en controleert of de inhoud bruikbaar is.
# Een backup die nooit teruggezet is, telt niet.
#
# Wordt wekelijks aangeroepen door borg-maintenance.service, en kan handmatig:
#   sudo ./backup/restore-test.sh
#
set -euo pipefail

. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib.sh"

load_env
need borg; need docker; need sqlite3

: "${RESTORE_TEST_DIR:=/var/tmp}"
WORK=""
MYSQL_CT="restore-test-mysql-$$"
FAILURES=0

fail() { log "  GEFAALD: $*"; FAILURES=$((FAILURES + 1)); }
pass() { log "  ok: $*"; }

cleanup() {
    local rc=$?
    docker rm -f "$MYSQL_CT" >/dev/null 2>&1 || true
    [ -n "$WORK" ] && [ -d "$WORK" ] && rm -rf "$WORK"
    exit "$rc"
}
trap cleanup EXIT

take_lock
assert_repo

ARCHIVE="$(borg list --last 1 --format '{archive}')"
[ -n "$ARCHIVE" ] || die "de repository bevat geen enkel archief"
log "=== restore-test op ::$ARCHIVE ==="

WORK="$(mktemp -d "$RESTORE_TEST_DIR/restore-test.XXXXXX")"
chmod 700 "$WORK"

# Alleen de dumps terugzetten, niet de volledige volumes: de dumps zijn wat we
# moeten kunnen inladen, en de rest maakt de test onnodig traag.
# Het pad in het archief is DUMP_DIR zonder leidende /, en we strippen precies
# zoveel componenten als dat pad diep is. Hardcoderen liep uit de pas met .env.
log "extract dumps"
DUMP_REL="${DUMP_DIR#/}"
DUMP_DEPTH="$(awk -F/ '{print NF}' <<<"$DUMP_REL")"
( cd "$WORK" && borg extract --strip-components "$DUMP_DEPTH" "::$ARCHIVE" "$DUMP_REL" )

# ------------------------------------------------------------------ MySQL
log "MySQL-dump inladen in een wegwerpcontainer"
DUMP="$WORK/skinport-mysql.sql"
if [ ! -s "$DUMP" ]; then
    fail "skinport-mysql.sql ontbreekt in het archief"
else
    DBNAME="$(sed -n 's/^CREATE DATABASE.*`\([^`]*\)`.*/\1/p' "$DUMP" | head -n1)"
    [ -n "$DBNAME" ] || DBNAME="CS2-MARKET"

    # Wegwerpwachtwoord voor een container die een paar minuten leeft en geen
    # enkele poort publiceert.
    TMP_PW="$(head -c 18 /dev/urandom | base64 | tr -d '/+=')"
    docker run -d --rm --name "$MYSQL_CT" \
        --network none \
        -e MYSQL_ROOT_PASSWORD="$TMP_PW" \
        mysql:8.0 >/dev/null

    log "  wachten tot de testdatabase klaar is"
    ready=0
    for _ in $(seq 1 60); do
        if docker exec -e MYSQL_PWD="$TMP_PW" "$MYSQL_CT" \
             mysqladmin ping -uroot --silent >/dev/null 2>&1; then
            ready=1; break
        fi
        sleep 2
    done

    if [ "$ready" -ne 1 ]; then
        fail "de testdatabase is niet opgestart"
    else
        docker exec -i -e MYSQL_PWD="$TMP_PW" "$MYSQL_CT" \
            mysql -uroot < "$DUMP" || fail "de dump kon niet ingeladen worden"

        q() { docker exec -e MYSQL_PWD="$TMP_PW" "$MYSQL_CT" \
                mysql -uroot -N -B -e "$1" 2>/dev/null; }

        for t in tblSkinportData tblSkinport_last_90_days tblSkinport_last_30_days \
                 tblSkinport_last_7_days tblSkinport_last_24_hours; do
            n="$(q "SELECT count(*) FROM information_schema.tables \
                   WHERE table_schema='$DBNAME' AND table_name='$t'")"
            if [ "${n:-0}" -eq 1 ]; then pass "tabel $t aanwezig"
            else fail "tabel $t ontbreekt na de restore"; fi
        done

        rows="$(q "SELECT COALESCE(SUM(c),0) FROM (
                     SELECT count(*) c FROM \`$DBNAME\`.tblSkinportData
                     UNION ALL SELECT count(*) FROM \`$DBNAME\`.tblSkinport_last_24_hours
                   ) x")"
        if [ "${rows:-0}" -gt 0 ]; then pass "$rows rijen teruggezet"
        else fail "alle tabellen zijn leeg - dit is geen bruikbare backup"; fi
    fi
fi

# ------------------------------------------------------- SQLite-databases
log "SQLite-databases controleren"
shopt -s nullglob globstar
sqlite_found=0
for db in "$WORK/vaultwarden.sqlite3" "$WORK"/jellyfin/**/*.db; do
    [ -f "$db" ] || continue
    sqlite_found=$((sqlite_found + 1))
    name="${db#"$WORK"/}"
    if sqlite3 "$db" 'PRAGMA integrity_check' 2>/dev/null | grep -qx 'ok'; then
        tables="$(sqlite3 "$db" "SELECT count(*) FROM sqlite_master WHERE type='table'")"
        if [ "${tables:-0}" -gt 0 ]; then pass "$name ($tables tabellen)"
        else fail "$name bevat geen tabellen"; fi
    else
        fail "$name komt niet door integrity_check"
    fi
done
[ "$sqlite_found" -gt 0 ] || fail "geen enkele SQLite-database in het archief gevonden"

# ------------------------------------------------------------- de secrets
# Deze staan buiten dumps/, dus we pakken ze niet uit maar controleren dat ze
# in het archief zitten. Zonder deze zes bestanden is de repo onbruikbaar.
log "secrets in het archief controleren"
LISTING="$WORK/.archive-listing"
borg list --format '{path}{NL}' "::$ARCHIVE" > "$LISTING"
for f in /.env /cloudflared/.env /API-skinport/.env /vaultwarden/.env \
         /traefik/users /backup/.env; do
    if grep -qF -- "${COMPOSE_DIR#/}$f" "$LISTING"; then pass "${f#/} aanwezig"
    else fail "${f#/} ontbreekt in het archief"; fi
done

# ------------------------------------------------------------------ uitslag
if [ "$FAILURES" -gt 0 ]; then
    die "restore-test GEFAALD: $FAILURES probleem(en)"
fi
log "=== restore-test geslaagd ==="
