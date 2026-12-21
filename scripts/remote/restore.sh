#!/usr/bin/env bash
# =============================================================================
#  Put a backup back (.ai/platform/PLAN.md §9.3).
# =============================================================================
#  Destructive by definition, so it asks. The confirmation is the database name
#  rather than "yes": typing the name means having read which database is about
#  to be replaced.
#
#  Usage: restore.sh HOST [BACKUP_FILE] [--files]
#         BACKUP_FILE defaults to the latest object at BACKUP_REMOTE.
#         --files also puts back the storage volume from the same run: files the
#         backup has are written over, files added since stay. For a new server,
#         or a volume that was lost; a database mistake does not need it.
# =============================================================================
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
. "$HERE/../lib/log.sh"

HOST=""; WHICH=""; WITH_FILES=0
for arg in "$@"; do
  case "$arg" in
    --files) WITH_FILES=1 ;;
    *) if [ -z "$HOST" ]; then HOST="$arg"; elif [ -z "$WHICH" ]; then WHICH="$arg"; fi ;;
  esac
done
[ -n "$HOST" ] || die "usage: restore.sh HOST [BACKUP_FILE] [--files]"

. "$HERE/../lib/stage.sh"
SLUG="$(project_slug "$ROOT")"
# Production's. Staging has no backups: its data is disposable by design.
APP_DIR="$(stage_dir "$SLUG" production)"

REMOTE() { ssh_to "$HOST" "$@"; }
CO="docker compose --env-file $APP_DIR/.env -f docker/compose.prod.yml"
RC="bash $APP_DIR/scripts/remote/rclone.sh"

DB_NAME="$(REMOTE "grep '^DB_NAME=' $APP_DIR/.env | cut -d= -f2-")"
[ -n "$DB_NAME" ] || die "could not read DB_NAME from $HOST:$APP_DIR/.env"

if [ -z "$WHICH" ]; then
  BACKUP_REMOTE="$(REMOTE "$RC --backup-remote" || true)"
  [ -n "$BACKUP_REMOTE" ] || die "no BACKUP_REMOTE set and no file given"
  WHICH="$(REMOTE "$RC lsf '$BACKUP_REMOTE/' --include '*.dump*' | sort | tail -1")"
  [ -n "$WHICH" ] || die "no backups found at $BACKUP_REMOTE"
fi

log_warn "About to REPLACE the contents of $DB_NAME on $HOST with:"
log_info "  $WHICH"
log_info "Everything written since that dump will be gone."
[ "$WITH_FILES" -eq 0 ] || log_info "The storage volume gets the files of the same run back."
echo
printf '  Type the database name (%s) to confirm: ' "$DB_NAME"
read -r answer </dev/tty
[ "$answer" = "$DB_NAME" ] || { log_info "aborted - nothing was changed"; exit 1; }

# A dump of the current state first, always. The most common restore mistake is
# restoring the wrong backup, and without this there is no way back from it.
log_step "Dumping the current state first"
if REMOTE "cd $APP_DIR && bash scripts/remote/backup.sh pre-restore" >/dev/null 2>&1; then
  log_ok "safety dump taken"
elif REMOTE "ls $APP_DIR/backups/*-pre-restore.dump* >/dev/null 2>&1"; then
  log_warn "safety dump is on the server only - the copy off the box failed"
else
  log_warn "could not take a safety dump - continuing, but there is no way back from this"
fi

log_step "Stopping the application (leaving the database up)"
REMOTE "cd $APP_DIR && $CO stop api worker-events worker-jobs scheduler" >/dev/null 2>&1

log_step "Restoring"
REMOTE "set -e
  cd $APP_DIR
  BACKUP_REMOTE=\$($RC --backup-remote)
  STORAGE_REMOTE=\$($RC --storage-remote)
  KEY=\$(grep '^BACKUP_AGE_KEY_FILE=' .env | cut -d= -f2-)
  mkdir -p /tmp/restore-\$\$ && cd /tmp/restore-\$\$
  if [ -f '$APP_DIR/backups/$WHICH' ]; then cp '$APP_DIR/backups/$WHICH' .; else $RC copy \"\$BACKUP_REMOTE/$WHICH\" . --quiet; fi
  FILE='$WHICH'
  case \"\$FILE\" in
    *.age)
      [ -n \"\$KEY\" ] || { echo 'encrypted backup and no BACKUP_AGE_KEY_FILE on this server' >&2; exit 1; }
      age --decrypt -i \"\$KEY\" -o restored.dump \"\$FILE\" ;;
    *) cp \"\$FILE\" restored.dump ;;
  esac
  cd $APP_DIR
  $CO exec -T postgres psql -U \$(grep '^DB_USER=' .env | cut -d= -f2-) -d postgres \
    -c 'DROP DATABASE IF EXISTS $DB_NAME WITH (FORCE);' -c 'CREATE DATABASE $DB_NAME;'
  $CO exec -T postgres pg_restore -U \$(grep '^DB_USER=' .env | cut -d= -f2-) -d $DB_NAME --no-owner --no-privileges < /tmp/restore-\$\$/restored.dump
  if [ $WITH_FILES -eq 1 ] && [ -n \"\$STORAGE_REMOTE\" ]; then
    # Files in a bucket: put back what the backup holds; files added since stay.
    $RC copy \"\$BACKUP_REMOTE/files\" \"\$STORAGE_REMOTE\" --quiet
  elif [ $WITH_FILES -eq 1 ]; then
    BASE='${WHICH%%.dump*}'
    FILES=\$($RC lsf \"\$BACKUP_REMOTE/\" --include \"\$BASE.files.tar*\" | head -1)
    [ -n \"\$FILES\" ] || { echo \"no files bundle \$BASE.files.tar* at \$BACKUP_REMOTE\" >&2; exit 1; }
    cd /tmp/restore-\$\$ && $RC copy \"\$BACKUP_REMOTE/\$FILES\" . --quiet
    case \"\$FILES\" in
      *.age) age --decrypt -i \"\$KEY\" -o files.tar \"\$FILES\" ;;
      *) mv \"\$FILES\" files.tar ;;
    esac
    cd $APP_DIR
    $CO run --rm --no-deps -T --user 0 --entrypoint tar api -xf - -C /app/var < /tmp/restore-\$\$/files.tar
  fi
  rm -rf /tmp/restore-\$\$
" || die "the restore failed - the application is still stopped; the safety dump is in $APP_DIR/backups"

log_step "Starting the application"
REMOTE "cd $APP_DIR && $CO up -d" >/dev/null 2>&1

log_ok "restored $WHICH into $DB_NAME"
log_info "check: curl -fsS https://api.\$DOMAIN/health/deep"
