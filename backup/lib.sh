#!/usr/bin/env bash
# Gedeelde functies. Wordt gesourcet, niet rechtstreeks uitgevoerd.

BACKUP_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

log() { printf '[%(%F %T)T] %s\n' -1 "$*"; }
die() { printf '[%(%F %T)T] FOUT: %s\n' -1 "$*" >&2; exit 1; }

# Alles wat instelbaar is staat in backup/.env.
load_env() {
    local env_file="$BACKUP_DIR/.env"
    [ -r "$env_file" ] || die "$env_file ontbreekt. Kopieer backup/env.example."
    # shellcheck disable=SC1090
    set -a; . "$env_file"; set +a

    : "${BORG_REPO:?BORG_REPO staat niet in backup/.env}"
    : "${COMPOSE_DIR:=/srv/devops-project}"
    : "${BORG_PASSCOMMAND:=cat /etc/borg/passphrase}"
    : "${KEEP_DAILY:=7}"
    : "${KEEP_WEEKLY:=4}"
    : "${KEEP_MONTHLY:=6}"
    : "${BORG_COMPRESSION:=zstd,3}"
    : "${HEALTHCHECK_URL:=}"
    : "${LOCK_FILE:=/var/lock/devops-project.lock}"
    : "${LOCK_WAIT:=1800}"
    : "${DUMP_DIR:=/var/backups/devops}"
    # Borg bewaart cache en config standaard onder /root; daar moet het niet staan.
    : "${BORG_BASE_DIR:=/var/lib/borg}"

    mkdir -p "$BORG_BASE_DIR"
    export BORG_REPO BORG_PASSCOMMAND BORG_BASE_DIR
    export BORG_LOCK_WAIT="${BORG_LOCK_WAIT:-$LOCK_WAIT}"

    [ -d "$COMPOSE_DIR" ] || die "COMPOSE_DIR $COMPOSE_DIR bestaat niet"
}

need() { command -v "$1" >/dev/null 2>&1 || die "$1 is niet geinstalleerd (zie backup/install.sh)"; }

# Een backup die stil faalt is erger dan geen backup.
ping_health() {
    [ -n "$HEALTHCHECK_URL" ] || return 0
    curl -fsS -m 10 --retry 3 -o /dev/null "${HEALTHCHECK_URL}${1:-}" ||
        log "waarschuwing: ping naar de monitoring is mislukt"
}

# Neemt dezelfde lock als de deploy-workflow, zodat een push de database niet
# herstart terwijl de dump loopt.
take_lock() {
    # maintenance.sh roept restore-test.sh aan en houdt de lock dan al vast.
    # Zonder deze controle zou het kind op zichzelf staan te wachten.
    [ "${LOCK_HELD:-0}" = "1" ] && return 0
    exec 9>"$LOCK_FILE"
    flock -w "$LOCK_WAIT" 9 || die "kon de deploy-lock niet nemen binnen ${LOCK_WAIT}s"
    export LOCK_HELD=1
}

assert_repo() {
    case "$BORG_REPO" in ssh://*) return 0 ;; esac
    [ -d "$BORG_REPO" ] || die "repository $BORG_REPO niet gevonden. Is 'borg init' al gedraaid?"
}

# Containernamen en volumenamen krijgen een prefix van de compose-projectnaam.
# Niets hiervan wordt hardcoded: we vragen het aan Docker zelf.
compose() { docker compose --project-directory "$COMPOSE_DIR" "$@"; }

container_id() {
    local id; id="$(compose ps -q "$1" 2>/dev/null | head -n1)"
    [ -n "$id" ] || die "container voor service '$1' draait niet"
    printf '%s' "$id"
}

# Hostpad van het volume dat in de container op $2 gemount staat.
volume_source() {
    local src
    src="$(docker inspect -f \
        "{{range .Mounts}}{{if eq .Destination \"$2\"}}{{.Source}}{{end}}{{end}}" "$1")"
    [ -n "$src" ] && [ -d "$src" ] || die "geen volume gevonden op $2 in container $1"
    printf '%s' "$src"
}

# VACUUM INTO in plaats van een bestandskopie: deze databases staan in
# WAL-modus, en een rauwe kopie levert een half geschreven bestand op dat pas
# bij een restore blijkt te falen.
sqlite_snapshot() {
    local src="$1" dst="$2" tables
    mkdir -p "$(dirname "$dst")"
    sqlite3 -readonly -cmd ".timeout 30000" "$src" "VACUUM INTO '$dst'" ||
        die "VACUUM INTO van $src is mislukt"
    [ -s "$dst" ] || die "de kopie van $src is leeg"
    # Een lege database komt ook door integrity_check, dus tel eerst de tabellen.
    tables="$(sqlite3 "$dst" "SELECT count(*) FROM sqlite_master WHERE type='table'")"
    [ "${tables:-0}" -gt 0 ] || die "de kopie van $src bevat geen enkele tabel"
    sqlite3 "$dst" 'PRAGMA integrity_check' | grep -qx 'ok' ||
        die "de kopie van $src komt niet door integrity_check"
    log "  $(basename "$src") -> $tables tabellen, $(du -h "$dst" | cut -f1)"
}
