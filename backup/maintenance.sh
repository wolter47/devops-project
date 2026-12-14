#!/usr/bin/env bash
#
# Wekelijks onderhoud: controleert de repository en zet daarna het laatste
# archief echt terug om te zien of het bruikbaar is.
#
set -euo pipefail

. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib.sh"

load_env
need borg

cleanup() {
    local rc=$?
    [ "$rc" -ne 0 ] && { log "onderhoud is MISLUKT (exit $rc)"; ping_health /fail; }
    exit "$rc"
}
trap cleanup EXIT

take_lock
assert_repo

log "=== borg check ==="
borg check --show-rc

log "=== restore-test ==="
"$BACKUP_DIR/restore-test.sh"

log "=== onderhoud klaar ==="
ping_health
