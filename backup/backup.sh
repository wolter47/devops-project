#!/usr/bin/env bash
#
# Nachtelijke backup. Draait als root via borg-backup.service.
#
# Dumpt de databases, maakt er samen met de volumes en de secrets een archief
# van, en ruimt oude archieven op. Elke stap faalt hard: een half geslaagde
# backup is geen backup.
#
set -euo pipefail

. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib.sh"

load_env
need borg; need docker; need sqlite3

SUFFIX="${1:-}"   # leeg bij een gewone run, bv. "handmatig" bij een losse run

cleanup() {
    local rc=$?
    rm -rf "${DUMP_DIR:?}"/* 2>/dev/null || true
    if [ "$rc" -ne 0 ]; then
        log "backup is MISLUKT (exit $rc)"
        ping_health /fail
    fi
    exit "$rc"
}
trap cleanup EXIT

log "=== backup gestart ==="
take_lock
assert_repo

# De dumps staan hier maar even, en niemand anders mag ze lezen.
install -d -m 0700 "$DUMP_DIR"
rm -rf "${DUMP_DIR:?}/"*

# ------------------------------------------------------- MySQL (skinport)
log "dump MySQL"
# Het wachtwoord staat al in de omgeving van de container. Door het daar te
# laten expanderen komt het niet op de commandoregel van de host terecht.
docker exec -i "$(container_id skinport-db)" sh -c '
    MYSQL_PWD="$MYSQL_ROOT_PASSWORD" exec mysqldump \
        -uroot --single-transaction --routines --triggers \
        --no-tablespaces --databases "$MYSQL_DATABASE"
' > "$DUMP_DIR/skinport-mysql.sql"
grep -q 'Dump completed' "$DUMP_DIR/skinport-mysql.sql" ||
    die "de MySQL-dump is afgebroken (geen 'Dump completed' aan het eind)"
log "  skinport-mysql.sql -> $(du -h "$DUMP_DIR/skinport-mysql.sql" | cut -f1)"

# ------------------------------------------------------------ Vaultwarden
log "dump Vaultwarden"
VW_DATA="$(volume_source "$(container_id vaultwarden)" /data)"
sqlite_snapshot "$VW_DATA/db.sqlite3" "$DUMP_DIR/vaultwarden.sqlite3"

# ---------------------------------------------------------------- Jellyfin
# De bestandsnamen verschillen per major versie, dus we zoeken ze op.
log "dump Jellyfin"
JF_CONFIG="$(volume_source "$(container_id jellyfin)" /config)"
jf=0
while IFS= read -r -d '' db; do
    sqlite_snapshot "$db" "$DUMP_DIR/jellyfin/${db#"$JF_CONFIG"/}"
    jf=$((jf + 1))
done < <(find "$JF_CONFIG" -type f -name '*.db' -print0)
[ "$jf" -gt 0 ] || die "geen enkele Jellyfin-database gevonden onder $JF_CONFIG"

# ------------------------------------------------------------ versiestempel
{
    echo "backup:   $(date -Is)"
    if [ -r "$COMPOSE_DIR/.deployed-version" ]; then
        cat "$COMPOSE_DIR/.deployed-version"
    else
        echo "commit:   onbekend (.deployed-version ontbreekt)"
    fi
    compose images 2>/dev/null || true
} > "$DUMP_DIR/VERSION.txt"

# ------------------------------------------------------------- het archief
LE_DATA="$(volume_source "$(container_id traefik)" /letsencrypt)"

SOURCES=("$DUMP_DIR" "$VW_DATA" "$JF_CONFIG" "$LE_DATA")
# De zes bestanden die nergens anders bestaan. De rest van de repo staat in
# git; deze staan in .gitignore en blijven dus alleen op de server.
# backup/.env hoort er ook bij: zonder dat bestand weet je na een restore niet
# meer waar deze repository stond.
for f in .env cloudflared/.env API-skinport/.env vaultwarden/.env traefik/users \
         backup/.env; do
    [ -r "$COMPOSE_DIR/$f" ] || die "$COMPOSE_DIR/$f ontbreekt"
    SOURCES+=("$COMPOSE_DIR/$f")
done

ARCHIVE="{hostname}-{now:%Y-%m-%dT%H:%M:%S}"
[ -n "$SUFFIX" ] && ARCHIVE="${ARCHIVE}-${SUFFIX}"

log "borg create ::$ARCHIVE"
borg create --stats --show-rc \
    --compression "$BORG_COMPRESSION" \
    --numeric-ids --exclude-caches \
    --exclude "sh:$VW_DATA/db.sqlite3*" \
    --exclude "sh:$JF_CONFIG/**/*.db" \
    --exclude "sh:$JF_CONFIG/**/*.db-wal" \
    --exclude "sh:$JF_CONFIG/**/*.db-shm" \
    --exclude "sh:$JF_CONFIG/log" \
    "::$ARCHIVE" "${SOURCES[@]}"

# prune markeert alleen; pas compact geeft de ruimte echt vrij.
log "borg prune + compact"
borg prune --list --show-rc \
    --keep-daily "$KEEP_DAILY" \
    --keep-weekly "$KEEP_WEEKLY" \
    --keep-monthly "$KEEP_MONTHLY"
borg compact

log "=== backup klaar ==="
ping_health
