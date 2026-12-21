#!/usr/bin/env bash
# =============================================================================
#  rclone with the remotes this stage's .env defines (scripts/lib/rclone.sh).
#  Runs ON the server, from any directory; the remote scripts call it over ssh.
#
#    rclone.sh lsf backup:bucket/db/        any rclone command
#    rclone.sh --backup-remote              BACKUP_REMOTE, as resolved
#    rclone.sh --storage-remote             storage:<bucket>, or nothing when
#                                           the files are on the local volume
# =============================================================================
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
set -a
# shellcheck source=/dev/null
. "$ROOT/.env"
set +a
. "$HERE/../lib/rclone.sh"
rclone_env

case "${1:-}" in
  --backup-remote)  printf '%s\n' "${BACKUP_REMOTE:-}"; exit 0 ;;
  --storage-remote) printf '%s\n' "$STORAGE_REMOTE"; exit 0 ;;
esac
exec rclone "$@"
