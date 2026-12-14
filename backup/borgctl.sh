#!/usr/bin/env bash
#
# Handmatige borg-commando's met de juiste omgeving, zodat je BORG_REPO en de
# wachtwoordzin nooit zelf hoeft mee te geven.
#
#   sudo ./backup/borgctl.sh list                     alle archieven
#   sudo ./backup/borgctl.sh info --last 5            grootte en duur
#   sudo ./backup/borgctl.sh list ::<archief>         inhoud van een archief
#   sudo ./backup/borgctl.sh extract ::<archief> <pad>
#   sudo ./backup/borgctl.sh mount ::<archief> /mnt/herstel   bladeren
#   sudo ./backup/borgctl.sh umount /mnt/herstel
#   sudo ./backup/borgctl.sh break-lock               na een afgebroken run
#
set -euo pipefail

. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib.sh"

[ $# -gt 0 ] || { sed -n '2,13p' "$0" | sed 's/^# \?//'; exit 1; }

load_env
need borg
[ "$1" = "umount" ] || assert_repo

exec borg "$@"
