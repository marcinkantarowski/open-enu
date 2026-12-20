#!/usr/bin/env bash
# =============================================================================
#  Move this stack's database from an older PostgreSQL major to the one the
#  compose file names. Called by `make up` and by release.sh; does nothing on a
#  stack that is already there, or has no database yet.
# =============================================================================
#  A new major cannot read the old one's files, and a compose file that simply
#  names a new image and a new volume starts an EMPTY database that passes its
#  health check. So the copy happens here, before anything starts on the new
#  volume:
#
#    stop what writes → new server beside the old one → pg_dump | pg_restore
#      → the same rows in every table, the same indexes → switch → start again
#
#  The old volume (<stack>_pgdata) is only ever read, and is kept: it is the way
#  back. Until the switch a failure removes the half-made copy and starts the
#  containers it stopped. After it, the older release still finds its own volume,
#  as it was at this moment - what was written since is in the new one only.
#
#  A dump and restore, not pg_upgrade: it rebuilds every index, which a new
#  Debian (another glibc, another sort order) needs anyway.
#
#  Usage: pg-upgrade.sh
# =============================================================================
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
. "$HERE/../lib/log.sh"; . "$HERE/../lib/compose.sh"
cd "$ROOT" || die "cannot enter $ROOT"
[ -f .env ] || exit 0
env_value() { sed -n "s/^$1=//p" .env | head -1; }
compose_init "$ROOT"

PROJECT="$("${COMPOSE[@]}" config 2>/dev/null | sed -n 's/^name: //p' | head -1)"
[ -n "$PROJECT" ] || die "compose cannot read its files" \
  "$("${COMPOSE[@]}" config 2>&1 >/dev/null | grep -v 'level=warning' | tail -2)"
OLD_VOLUME="${PROJECT}_pgdata"; NEW_VOLUME="${PROJECT}_pgdata18"
LIVE="$PROJECT-postgres"; NEW="$PROJECT-pg-new"; OLD=""
DB_USER="$(env_value DB_USER)"; DB_NAME="$(env_value DB_NAME)"

has_volume() { docker volume inspect "$1" >/dev/null 2>&1; }
has_volume "$OLD_VOLUME" || exit 0
# The volume the stack's own container is on, running or stopped.
live_volume=" $(docker inspect -f '{{range .Mounts}}{{if eq .Type "volume"}}{{.Name}} {{end}}{{end}}' "$LIVE" 2>/dev/null)"
[[ "$live_volume" == *" $NEW_VOLUME "* ]] && exit 0

# The image first, while everything still runs: a registry that refuses (Docker
# Hub limits anonymous pulls) must stop this here, with its own words.
image="$("${COMPOSE[@]}" config --images postgres 2>/dev/null | head -1)"
[ -n "$image" ] || die "compose names no image for postgres"
if ! docker image inspect "$image" >/dev/null 2>&1; then
  pulled="$(docker pull -q "$image" 2>&1)" || die "could not pull $image" "$(tail -1 <<<"$pulled")"
fi

# This container exists only between the first copied row and the switch, so one
# left here is a run that was cut off (a reboot, a lost power): its copy is not
# complete, and nothing has ever been served from it.
if docker inspect "$NEW" >/dev/null 2>&1; then
  log_warn "an earlier move was cut off - removing its unfinished copy"
  docker rm -f "$NEW" >/dev/null && docker volume rm "$NEW_VOLUME" >/dev/null || die "could not remove $NEW and $NEW_VOLUME"
fi

# What counts is a database in the volume, not the volume: any `compose run`
# creates all of them, empty - the backup before a release does. And "could not
# look" is not "empty": that would start the stack on a new database.
holds_database() {
  local found
  has_volume "$1" || return 1
  found="$(docker run --rm --network none --entrypoint sh -v "$1:/d:ro" "$image" \
    -c 'find /d -maxdepth 3 -name PG_VERSION | head -1; echo looked')" || die "could not look into $1"
  [[ "$found" == *looked ]] || die "could not look into $1"
  [ "$found" != looked ]
}
if holds_database "$NEW_VOLUME"; then
  [[ "$live_volume" == *" $OLD_VOLUME "* ]] || exit 0
  die "$LIVE runs on the old volume, but $NEW_VOLUME holds a database too" \
    "a rollback after the move leaves this: the newer rows can be in either one" \
    "to keep what $LIVE has now: docker volume rm $NEW_VOLUME, then run this again" \
    "to keep what $NEW_VOLUME has: docker rm -f $LIVE, then run this again"
fi
holds_database "$OLD_VOLUME" || { log_skip "$OLD_VOLUME holds no database - nothing to move"; exit 0; }
[ -n "$DB_USER" ] && [ -n "$DB_NAME" ] || die "DB_USER or DB_NAME is missing in $ROOT/.env"

STOPPED=(); SWITCHED=0; DONE=0; TEMP_OLD="$PROJECT-pg-old"
cleanup() {
  docker rm -f "$TEMP_OLD" >/dev/null 2>&1
  [ "$DONE" -eq 1 ] && return
  if [ "$SWITCHED" -eq 0 ]; then
    docker rm -f "$NEW" >/dev/null 2>&1
    docker volume rm "$NEW_VOLUME" >/dev/null 2>&1
    [ "${#STOPPED[@]}" -eq 0 ] || docker start "${STOPPED[@]}" >/dev/null 2>&1
    log_info "nothing was switched: the stack is on its old database, as before" >&2
  else
    log_info "the copy is complete in $NEW_VOLUME; the old database is untouched in $OLD_VOLUME" >&2
  fi
}
trap cleanup EXIT
trap 'exit 130' INT TERM

# -h 127.0.0.1: while the image initialises a new volume its server answers on
# the socket only, and then restarts.
ready() {
  for _ in $(seq 1 90); do
    docker exec "$1" pg_isready -q -h 127.0.0.1 -U "$DB_USER" 2>/dev/null && return 0
    [ "$(docker inspect -f '{{.State.Running}}' "$1" 2>/dev/null)" = true ] || return 1
    sleep 1
  done
  return 1
}
q() { docker exec "$1" psql -X -q -v ON_ERROR_STOP=1 -U "$DB_USER" -d "$2" -tAc "$3"; }

# ── 1. the old server, running ──────────────────────────────────────────────
if [ "$(docker inspect -f '{{.State.Running}}' "$LIVE" 2>/dev/null)" = true ]; then
  case "$live_volume" in
    *" $OLD_VOLUME "*) OLD="$LIVE" ;;
    *) die "$LIVE is running, but not on $OLD_VOLUME" "docker inspect $LIVE" ;;
  esac
else
  major="$(docker run --rm --network none --entrypoint cat -v "$OLD_VOLUME:/d:ro" "$image" /d/PG_VERSION)" \
    || die "could not read the version in $OLD_VOLUME"
  docker rm -f "$TEMP_OLD" >/dev/null 2>&1
  # The image it ran on until now is usually still here; pull only without it.
  old_image="pgvector/pgvector:pg$major"
  docker image inspect "$old_image" >/dev/null 2>&1 || old_image="$old_image-bookworm"
  docker run -d --name "$TEMP_OLD" --network none -v "$OLD_VOLUME:/var/lib/postgresql/data" "$old_image" >/dev/null || die "could not start PostgreSQL $major on $OLD_VOLUME"
  OLD="$TEMP_OLD"
fi
ready "$OLD" || die "the old database does not answer" "docker logs $OLD"
from="$(q "$OLD" postgres 'SHOW server_version')" || die "cannot read the old database"
log_step "Moving $DB_NAME from PostgreSQL ${from%% *} to the new major"

# Only the application's role and database are carried. Another one means
# somebody added it by hand, and it must not disappear without a word.
extra="$(q "$OLD" postgres "SELECT 'role ' || rolname FROM pg_roles WHERE rolname !~ '^pg_' AND rolname NOT IN ('$DB_USER', 'replicator')
  UNION ALL SELECT 'database ' || datname FROM pg_database WHERE NOT datistemplate AND datname NOT IN ('postgres', '$DB_USER', '$DB_NAME', '${DB_NAME}_test')")" \
  || die "cannot list the old server's roles and databases"
[ -z "$extra" ] || die "the old server has more than this application's role and database:" "$extra" \
  "this script would leave them behind - move or drop them first"

# ── 2. the new server, beside it ────────────────────────────────────────────
# `compose run`, so the volume, the password and the init scripts are exactly
# the ones the stack will start with.
docker rm -f "$NEW" >/dev/null 2>&1
"${COMPOSE[@]}" run -d --no-deps --name "$NEW" postgres >/dev/null 2>&1 || die "the new PostgreSQL did not start" \
  "${COMPOSE[*]} run --rm --no-deps postgres"
ready "$NEW" || die "the new PostgreSQL did not become ready" "$(docker logs --tail 5 "$NEW" 2>&1)"
size="$(q "$OLD" "$DB_NAME" "SELECT pg_database_size(current_database()) / 1048576")"
free="$(docker exec "$NEW" df -Pm /var/lib/postgresql | awk 'NR==2 {print $4}')"
[ "${free:-0}" -gt $(( ${size:-0} * 2 + 512 )) ] || die "not enough disk: the database is ${size} MB and ${free} MB is free"

# ── 3. nothing writes from here on ──────────────────────────────────────────
# Every service the compose files start after postgres: the API, the workers and
# whatever the project added. From the files, not from the containers' labels:
# one recreated with `up --no-deps` carries no depends_on label.
while IFS= read -r service; do
  while IFS= read -r c; do
    [ -n "$c" ] && STOPPED+=("$c")
  done < <(docker ps --filter "label=com.docker.compose.project=$PROJECT" \
    --filter "label=com.docker.compose.service=$service" --format '{{.Names}}')
done < <("${COMPOSE[@]}" config 2>/dev/null | awk '
  /^[^ ]/          { in_services = ($1 == "services:") }
  in_services && /^  [^ ]/   { service = $1; sub(/:$/, "", service); depends = 0 }
  in_services && /^    [^ ]/ { depends = ($1 == "depends_on:") }
  in_services && depends && /^      postgres:/ { print service }')
if [ "${#STOPPED[@]}" -gt 0 ]; then
  docker stop -t 30 "${STOPPED[@]}" >/dev/null || die "could not stop: ${STOPPED[*]}"
  log_ok "stopped ${STOPPED[*]}"
fi
# Whoever is still connected over the network could write during the copy, and
# that row would be in the old database only.
connected="SELECT DISTINCT usename || ' from ' || host(client_addr) || coalesce(' (' || nullif(application_name, '') || ')', '')
  FROM pg_stat_activity WHERE backend_type = 'client backend' AND client_addr IS NOT NULL"
for _ in 1 2 3 4 5; do
  others="$(q "$OLD" postgres "$connected")" || die "cannot list the connections to the old database"
  [ -z "$others" ] && break
  sleep 1
done
[ -z "$others" ] || die "something is still connected to the old database:" "$others" "close it (a GUI client, a tunnel, a container) and run this again"

# ── 4. copy ─────────────────────────────────────────────────────────────────
q "$NEW" postgres "DROP DATABASE IF EXISTS \"$DB_NAME\"" && q "$NEW" postgres "CREATE DATABASE \"$DB_NAME\"" \
  || die "could not prepare $DB_NAME on the new server"
docker exec "$OLD" pg_dump -Fc -U "$DB_USER" "$DB_NAME" \
  | docker exec -i "$NEW" pg_restore --exit-on-error --no-owner --no-privileges -U "$DB_USER" -d "$DB_NAME" \
  || die "the copy failed"

# ── 5. is it the same database ──────────────────────────────────────────────
counts="SELECT format('%s.%s', schemaname, tablename), (xpath('/row/c/text()', query_to_xml(format('SELECT count(*) AS c FROM %I.%I', schemaname, tablename), false, true, '')))[1]::text
  FROM pg_tables WHERE schemaname NOT IN ('pg_catalog', 'information_schema')
  UNION ALL SELECT format('sequence %s.%s', schemaname, sequencename), coalesce(last_value::text, '-') FROM pg_sequences
  UNION ALL SELECT format('index %s.%s', schemaname, indexname), 'present' FROM pg_indexes WHERE schemaname NOT IN ('pg_catalog', 'information_schema')"
before="$(q "$OLD" "$DB_NAME" "$counts")" && after="$(q "$NEW" "$DB_NAME" "$counts")" || die "could not compare the two databases"
before="$(LC_ALL=C sort <<<"$before")"; after="$(LC_ALL=C sort <<<"$after")"
[ -n "$before" ] || die "the old database has no tables - is DB_NAME=$DB_NAME right?"
[ "$before" = "$after" ] || die "the copy differs from the original (< old, > new):" "$(diff <(echo "$before") <(echo "$after") | grep '^[<>]' | head -10)"
q "$NEW" "$DB_NAME" ANALYZE || die "could not ANALYZE the copy"
to="$(q "$NEW" postgres 'SHOW server_version')"
log_ok "copied ${size} MB: $(grep -vcE '^(index|sequence) ' <<<"$before") tables with the same row counts, $(grep -c '^index ' <<<"$before") indexes"

# ── 6. switch ───────────────────────────────────────────────────────────────
docker stop -t 60 "$NEW" >/dev/null && docker rm "$NEW" >/dev/null || die "could not stop the new server cleanly"
SWITCHED=1
"${COMPOSE[@]}" up -d --no-deps --wait postgres >/dev/null 2>&1 || die "$LIVE did not start on $NEW_VOLUME" "docker logs $LIVE"
if [ "${#STOPPED[@]}" -gt 0 ]; then docker start "${STOPPED[@]}" >/dev/null || die "could not start: ${STOPPED[*]}"; fi
DONE=1
log_ok "$DB_NAME is on PostgreSQL ${to%% *}; the old one is kept in the volume $OLD_VOLUME"
log_info "when you are sure: docker volume rm $OLD_VOLUME"
if [ -n "$(env_value REPLICA_HOST)" ]; then
  log_warn "the replica on $(env_value REPLICA_HOST) still follows the old database - run make replica again"
fi
