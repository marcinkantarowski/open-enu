#!/usr/bin/env bash
# =============================================================================
#  The promotion drill. Runs ON the replica server, in /opt/<slug>-replica;
#  monthly from <stack>-drill.timer, or now with `make replica-drill`.
# =============================================================================
#  A failover nobody has rehearsed is a hope. This rehearses it without
#  touching the live replica:
#
#    1. a base backup of the live standby (a cascading copy, through its own
#       replication port) into a throwaway volume - started as a standby, the
#       state the real one is in
#    2. a container on no network starts it; it must come up in recovery
#    3. pg_promote() - timed; it must leave recovery and accept a write
#    4. the copy must hold the schema the live replica holds: the same tables,
#       the same executed migrations
#    5. container and volume are removed, whatever happened
#
#  Success writes .ops/drill.ok, which watch.sh expects to be under 35 days
#  old. Failure is alerted and exits 1.
#
#  Usage: replica-drill.sh
# =============================================================================
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
. "$HERE/../lib/log.sh"; . "$HERE/../lib/alert.sh"
cd "$ROOT" || die "cannot enter $ROOT"
env_value() { sed -n "s/^$1=//p" .env | head -1; }
STACK="$(env_value STACK)"; ALERT_WEBHOOK_URL="$(env_value ALERT_WEBHOOK_URL)"
export STACK ALERT_WEBHOOK_URL
IMAGE="$(env_value PG_IMAGE)"; DB_USER="$(env_value DB_USER)"; DB_NAME="$(env_value DB_NAME)"
[ -n "$IMAGE" ] && [ -n "$DB_USER" ] || die "$ROOT/.env is not a replica's - run make replica"
[ -z "$(env_value PROMOTED_AT)" ] || { log_skip "this replica was promoted at $(env_value PROMOTED_AT) - nothing to drill"; exit 0; }

NAME="$STACK-drill"; VOL="$STACK-drill"
cleanup() { docker rm -f "$NAME" >/dev/null 2>&1; docker volume rm "$VOL" >/dev/null 2>&1; }
trap cleanup EXIT
fail() { log_fail "$1" || true; alert "promotion drill FAILED: $1" || true; exit 1; }
q()    { docker exec "$1" psql -X -q -U "$DB_USER" -d "$DB_NAME" -tAc "$2" 2>&1; }   # -q: no command tags, only rows

log_step "Promotion drill on $STACK"
cleanup
T0="$(date +%s)"

# ── 1. a copy of the live standby ───────────────────────────────────────────
docker volume create "$VOL" >/dev/null || fail "cannot create a volume"
docker run --rm -v "$VOL:/d" "$IMAGE" sh -c 'chown postgres:postgres /d && chmod 700 /d' || fail "cannot prepare the volume"
PGPASSWORD="$(env_value REPLICATION_PASSWORD)"; export PGPASSWORD
docker run --rm --network host --user postgres -e PGPASSWORD -v "$VOL:/var/lib/postgresql/data" "$IMAGE" \
  pg_basebackup -h 127.0.0.1 -p 5432 -U replicator -D /var/lib/postgresql/data -R -X stream -c fast >/dev/null 2>&1 \
  || fail "base backup of the live standby failed"
unset PGPASSWORD
log_ok "copied the standby ($(( $(date +%s) - T0 ))s)"

# ── 2. it starts as a standby ───────────────────────────────────────────────
docker run -d --name "$NAME" --network none -v "$VOL:/var/lib/postgresql/data" "$IMAGE" \
  postgres -c listen_addresses='' >/dev/null || fail "the copy did not start"
timeout 120 bash -c "until docker exec '$NAME' pg_isready -q -U '$DB_USER'; do sleep 2; done" || fail "the copy did not accept connections in 120s"
[ "$(q "$NAME" 'SELECT pg_is_in_recovery()')" = t ] || fail "the copy did not start in recovery"
log_ok "the copy is a standby"

# ── 3. promote, write ───────────────────────────────────────────────────────
P0="$(date +%s)"
[ "$(q "$NAME" 'SELECT pg_promote(true, 60)')" = t ] || fail "pg_promote() did not finish in 60s"
PROMOTE_S=$(( $(date +%s) - P0 ))
[ "$(q "$NAME" 'SELECT pg_is_in_recovery()')" = f ] || fail "still in recovery after pg_promote()"
[ "$(q "$NAME" 'CREATE TABLE drill_probe (at timestamptz); INSERT INTO drill_probe VALUES (now()); SELECT count(*) FROM drill_probe')" = 1 ] \
  || fail "the promoted copy does not take a write"
log_ok "promoted in ${PROMOTE_S}s and took a write"

# ── 4. the schema the live replica has ──────────────────────────────────────
tables="SELECT count(*) FROM information_schema.tables WHERE table_schema = 'public' AND table_name <> 'drill_probe'"
migrations="SELECT count(*) FROM doctrine_migration_versions"
live="$(q "$STACK-postgres" "$tables")/$(q "$STACK-postgres" "$migrations")"
copy="$(q "$NAME" "$tables")/$(q "$NAME" "$migrations")"
[ "$live" = "$copy" ] || fail "the copy differs from the replica (tables/migrations): $copy vs $live"
log_ok "the same $live tables/migrations as the live replica"

date -u +%s > .ops/drill.ok
log_ok "drill passed in $(( $(date +%s) - T0 ))s - promotion works (the live replica was not touched)"
