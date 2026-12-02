#!/usr/bin/env bash
# =============================================================================
#  Staging's database into the LOCAL dev stack - to look at a problem in the
#  data it happened on (`make copystgdata`).
# =============================================================================
#  Read-only on the server: pg_dump inside staging's Postgres container, piped
#  over SSH straight to a temporary file here. Nothing is written there.
#
#  Here it is destructive, so it asks: the local database is dropped and
#  replaced, and the local APP_ENCRYPTION_KEY becomes staging's. Without that
#  key the copy is useless - every per-tenant key is derived from it, so every
#  encrypted column (e-mails, names, identifiers) would be unreadable and no
#  one could sign in. Nothing local is lost by the swap: the data the old key
#  opened is the database being replaced.
#
#  Not copied: stored files (attachments, avatars) - they stay in staging's
#  storage, and the copy reads them as missing. Staging's people sign in with
#  staging's passwords; mail goes to the local Mailpit, as it always does here.
#
#  Usage: copy-staging-data.sh HOST        (make copystgdata [HOST=deploy@ip])
# =============================================================================
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
. "$HERE/../lib/log.sh"
. "$HERE/../lib/os.sh"
. "$HERE/../lib/stage.sh"
. "$HERE/../lib/compose.sh"

HOST="${1:-}"
[ -n "$HOST" ] || die "no staging host - set STAGING_HOST in .env, or: make copystgdata HOST=deploy@ip"
[ -f "$ROOT/.env" ] || die "no .env here - this runs from a development checkout"

# A server checkout runs compose.staging.yml or compose.prod.yml on top; this
# script replaces the database of whatever stack it runs in, so only a laptop's.
case "$(sed -n 's/^COMPOSE_FILE=//p' "$ROOT/.env" | head -1)" in
  *staging*|*prod*) die "this checkout is a server's - copystgdata replaces the LOCAL database, run it on a development machine" ;;
esac

env_value() { sed -n "s/^$1=//p" "$ROOT/.env" | head -1; }
DB_NAME="$(env_value DB_NAME)"; DB_USER="$(env_value DB_USER)"
[ -n "$DB_NAME" ] && [ -n "$DB_USER" ] || die "DB_NAME or DB_USER missing from .env"

SLUG="$(project_slug "$ROOT")"
APP_DIR="$(stage_dir "$SLUG" staging)"
PG="$(stage_stack "$SLUG" staging)-postgres"
compose_init "$ROOT"

log_step "Copying staging ($HOST) into the local database"
log_warn "This REPLACES the local database '$DB_NAME' with staging's,"
log_info "and the local APP_ENCRYPTION_KEY with staging's (the copy cannot be read without it)."
log_info "Stored files are not copied. Staging's data stays on this machine until 'make db-reset'."
printf '  Type the project slug (%s) to confirm: ' "$SLUG"
read -r answer || answer=""
[ "$answer" = "$SLUG" ] || { log_info "aborted - nothing was changed"; exit 1; }

"${COMPOSE[@]}" exec -T postgres pg_isready -q -U "$DB_USER" \
  || die "the local postgres is not running - 'make up' (or 'make builddev') first"

TMP="$(mktemp -d)"
# The dump holds real people's data: it never outlives the run.
trap 'rm -rf "$TMP"' EXIT
DUMP="$TMP/staging.dump"

# ── 1. read staging: its key, then its database ─────────────────────────────
log_step "Reading staging"
KEY="$(ssh_to "$HOST" "sed -n 's/^APP_ENCRYPTION_KEY=//p' $APP_DIR/.env | head -1")" \
  || die "cannot reach $HOST over SSH, or there is no $APP_DIR/.env"
[ -n "$KEY" ] || die "no APP_ENCRYPTION_KEY in $HOST:$APP_DIR/.env"
# It goes into .env through sed: anything outside a generated key's alphabet
# would be read as sed syntax, so it is refused rather than escaped.
printf '%s' "$KEY" | grep -Eq '^[A-Za-z0-9+/=_.-]+$' \
  || die "staging's APP_ENCRYPTION_KEY has characters this script will not write - copy it by hand"

# The credentials are read inside the container, so they never cross the wire
# and survive a rotation on the server.
ssh_to "$HOST" \
  "docker exec $PG sh -c 'pg_dump -Fc -U \"\$POSTGRES_USER\" \"\$POSTGRES_DB\"'" > "$DUMP" \
  || die "pg_dump on $HOST failed (is $PG running?) - the local database is untouched"
[ -s "$DUMP" ] || die "the dump is empty - the local database is untouched"
# Proved readable before anything local is dropped.
"${COMPOSE[@]}" exec -T postgres pg_restore -l < "$DUMP" > /dev/null \
  || die "the dump does not read as a pg_dump archive - the local database is untouched"
log_ok "dumped $(du -h "$DUMP" | cut -f1)"

# ── 2. replace the local database ───────────────────────────────────────────
log_step "Replacing the local database"
# Workers and the clock would run jobs against a database being swapped under
# them; the API's connections are cut by WITH (FORCE).
"${COMPOSE[@]}" stop worker-events worker-jobs scheduler > /dev/null 2>&1
"${COMPOSE[@]}" exec -T postgres psql -v ON_ERROR_STOP=1 -q -U "$DB_USER" -d postgres \
  -c "DROP DATABASE IF EXISTS \"$DB_NAME\" WITH (FORCE);" \
  -c "CREATE DATABASE \"$DB_NAME\" OWNER \"$DB_USER\";" \
  || die "could not recreate '$DB_NAME'"
"${COMPOSE[@]}" exec -T postgres pg_restore -U "$DB_USER" -d "$DB_NAME" \
  --no-owner --no-privileges --single-transaction --exit-on-error < "$DUMP" \
  || die "the restore failed - '$DB_NAME' is empty now; 'make db-reset' or run this again"
log_ok "restored into '$DB_NAME'"

# ── 3. staging's key, and the files derived from .env ───────────────────────
if [ "$(env_value APP_ENCRYPTION_KEY)" = "$KEY" ]; then
  log_skip "APP_ENCRYPTION_KEY is already staging's"
else
  sed_inplace "s|^APP_ENCRYPTION_KEY=.*|APP_ENCRYPTION_KEY=$KEY|" "$ROOT/.env"
  "$ROOT/scripts/lib/envgen.sh" generate > /dev/null || die "envgen failed - run 'make env'"
  log_ok "APP_ENCRYPTION_KEY is staging's now"
fi

# Cached entries and queued jobs belong to the database that is gone.
"${COMPOSE[@]}" exec -T -e REDISCLI_AUTH="$(env_value REDIS_PASSWORD)" redis redis-cli FLUSHALL > /dev/null 2>&1 \
  && log_ok "cache and job queue emptied" \
  || log_warn "could not empty Redis - stale cache entries may show until they expire"

# ── 4. this checkout's schema, then the workers back ────────────────────────
# Local code may be ahead of staging; without --quiet, so a failure says why.
log_step "Migrating to this checkout's schema"
"${COMPOSE[@]}" exec -u www-data -T api php bin/console doctrine:migrations:migrate --no-interaction --allow-no-migration \
  || die "a migration failed - the data is restored, the schema is not; fix it and 'make migrate'"
"${COMPOSE[@]}" up -d worker-events worker-jobs scheduler > /dev/null 2>&1 \
  || log_warn "the workers did not start - 'make up'"

log_ok "done - sign in as a staging user, with their staging password"
log_info "Mail goes to the local Mailpit. Files read as missing: they stay in staging's storage."
log_info "Your previous local session is gone with the old database - sign in again."
