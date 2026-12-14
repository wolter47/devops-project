#!/usr/bin/env bash
#
# Eenmalige installatie op de server. Idempotent: opnieuw draaien is veilig.
#
#   sudo ./backup/install.sh
#
set -euo pipefail

BACKUP_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
. "$BACKUP_DIR/lib.sh"

[ "$(id -u)" -eq 0 ] || die "draai dit met sudo"
load_env

PASS_FILE="/etc/borg/passphrase"

# ------------------------------------------------------------- pakketten
if ! command -v borg >/dev/null 2>&1 || ! command -v sqlite3 >/dev/null 2>&1; then
    log "pakketten installeren"
    if command -v apt-get >/dev/null 2>&1; then
        apt-get update -qq && apt-get install -y borgbackup sqlite3
    elif command -v dnf >/dev/null 2>&1; then
        dnf install -y borgbackup sqlite
    else
        die "onbekende packagemanager: installeer borgbackup en sqlite3 zelf"
    fi
fi
log "borg $(borg --version)"

# --------------------------------------------------------- wachtwoordzin
if [ ! -s "$PASS_FILE" ]; then
    log "wachtwoordzin aanmaken in $PASS_FILE"
    install -d -m 0700 /etc/borg
    openssl rand -base64 48 | tr -d '\n' > "$PASS_FILE"
    chmod 0600 "$PASS_FILE"
    printf '\n  >>> SCHRIJF DEZE WACHTWOORDZIN OVER EN BEWAAR HEM BUITEN DEZE MACHINE <<<\n\n'
    cat "$PASS_FILE"; printf '\n\n'
else
    log "$PASS_FILE bestaat al, ongemoeid gelaten"
fi

# --------------------------------------------------------------- lockfile
install -d -m 0755 "$(dirname "$LOCK_FILE")"
[ -e "$LOCK_FILE" ] || : > "$LOCK_FILE"
# De deploy-runner draait als niet-root maar neemt dezelfde lock.
if getent group docker >/dev/null 2>&1; then
    chgrp docker "$LOCK_FILE" && chmod 0664 "$LOCK_FILE"
fi

# ------------------------------------------------------------ repository
if borg list >/dev/null 2>&1; then
    log "repository $BORG_REPO bestaat al"
else
    log "repository initialiseren op $BORG_REPO"
    case "$BORG_REPO" in ssh://*) ;; *) install -d -m 0700 "$BORG_REPO" ;; esac
    borg init --encryption=repokey-blake2
    borg key export :: /etc/borg/key-export.txt
    chmod 0600 /etc/borg/key-export.txt
    printf '\n  >>> BEWAAR /etc/borg/key-export.txt SAMEN MET DE WACHTWOORDZIN BUITEN DEZE MACHINE <<<\n\n'
fi

# --------------------------------------------------------------- systemd
log "systemd-units installeren"
for u in "$BACKUP_DIR"/systemd/*; do
    sed "s|@BACKUP_DIR@|$BACKUP_DIR|g" "$u" > "/etc/systemd/system/$(basename "$u")"
done
systemctl daemon-reload
systemctl enable --now borg-backup.timer borg-maintenance.timer

log "klaar."
systemctl list-timers 'borg-*' --no-pager || true
cat <<'TXT'

Volgende stappen:
  1. Zet de wachtwoordzin en /etc/borg/key-export.txt buiten deze machine.
  2. Eerste backup:   sudo systemctl start borg-backup.service
  3. Volgen:          journalctl -u borg-backup -f
  4. Restore testen:  sudo ./backup/restore-test.sh
TXT
