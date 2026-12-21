#!/usr/bin/env bash
# =============================================================================
#  Is anything wrong on this server? Runs ON it, every five minutes, from
#  <stack>-watch.timer (install-units.sh, replica.sh). Tells ALERT_WEBHOOK_URL.
# =============================================================================
#  Two roles, read from the .env beside it:
#
#    production (APP_STAGE)   /health/deep through the edge · disk · the last
#                             complete off-box backup · certificates · the size
#                             of pg_wal · the replica's slot and its lag
#    replica (REPLICA_OF)     disk · this standby streams · replay keeps up ·
#                             production answers from OUTSIDE - the one check
#                             that still runs when the production server is the
#                             thing that died · the last promotion drill
#
#  A check alerts on its SECOND failure in a row, so a release's restart is not
#  a page; then every WATCH_REMIND_HOURS while it stays failed; and once more
#  when it recovers. State lives in .ops/watch/ (never in git).
#
#  Thresholds, all optional in .env: WATCH_DISK_PCT=85 WATCH_BACKUP_HOURS=26
#  WATCH_CERT_DAYS=14 WATCH_WAL_MB=2048 WATCH_LAG_SECONDS=300
#  WATCH_REPLAY_MB=1024 WATCH_DRILL_DAYS=35 WATCH_REMIND_HOURS=6
#
#  Exit 1 when anything failed, so `systemctl status` shows it too.
#
#  Usage: watch.sh            run every check
#         watch.sh --test     send one test alert - proves the webhook works
# =============================================================================
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
. "$HERE/../lib/log.sh"; . "$HERE/../lib/alert.sh"
cd "$ROOT" || die "cannot enter $ROOT"
[ -f .env ] || die "$ROOT/.env is missing"

env_value() { sed -n "s/^$1=//p" .env | head -1; }
STACK="$(env_value STACK)"
ALERT_WEBHOOK_URL="$(env_value ALERT_WEBHOOK_URL)"
export STACK ALERT_WEBHOOK_URL
num() { local v; v="$(env_value "$1")"; echo "${v:-$2}"; }

if [ "${1:-}" = --test ]; then
  alert "test alert from $(hostname) - this channel receives what watch.sh finds" \
    && { log_ok "sent - look in the channel"; exit 0; }
  die "not sent" "set ALERT_WEBHOOK_URL in $ROOT/.env (a Slack incoming webhook)"
fi

STATE="$ROOT/.ops/watch"
mkdir -p "$STATE"
NOW="$(date -u +%s)"
REMIND=$(( $(num WATCH_REMIND_HOURS 6) * 3600 ))
FAILED=0

# check <name> <function>: the function prints why it failed and returns 1
check() {
  local name="$1" why last=0
  if why="$("$2" 2>&1)"; then
    log_ok "$name"
    if [ -f "$STATE/$name" ]; then alert "OK again: $name" && rm -f "$STATE/$name"; fi
    rm -f "$STATE/$name.pending"
    return 0
  fi
  FAILED=$((FAILED + 1))
  log_fail "$name: $why" || true
  if [ ! -f "$STATE/$name.pending" ] && [ ! -f "$STATE/$name" ]; then
    : > "$STATE/$name.pending"      # first sighting: wait one round
    return 0
  fi
  [ -f "$STATE/$name" ] && last="$(cat "$STATE/$name")"
  if [ $((NOW - last)) -ge "$REMIND" ]; then
    alert "FAILING: $name - $why" && echo "$NOW" > "$STATE/$name"
  fi
  return 0
}

psql_in() { docker exec "$STACK-postgres" sh -c 'psql -X -U "$POSTGRES_USER" -d "$POSTGRES_DB" -tAc "$0"' "$1" 2>&1; }

# ── checks ──────────────────────────────────────────────────────────────────
disk() {
  local over
  over="$(df -P / /var/lib/docker 2>/dev/null | awk -v max="$(num WATCH_DISK_PCT 85)" \
    'NR > 1 && !seen[$1]++ { p = $5; sub(/%/, "", p); if (p + 0 >= max) printf "%s %s%% used; ", $6, p }')"
  [ -z "$over" ] || { echo "${over%; }"; return 1; }
}

health_primary() {
  local domain out; domain="$(env_value DOMAIN)"
  out="$(curl -sS --max-time 10 --resolve "api.$domain:443:127.0.0.1" "https://api.$domain/health/deep" 2>&1)"
  grep -q '"status":"ok"' <<<"$out" || { echo "api.$domain/health/deep: ${out:0:200}"; return 1; }
}

backup() {
  [ -n "$(env_value BACKUP_REMOTE)$(env_value BACKUP_S3_BUCKET)" ] || { echo "BACKUP_REMOTE and BACKUP_S3_BUCKET are empty - nothing leaves this server"; return 1; }
  [ -s .ops/backup.ok ] || { echo "no complete off-box backup recorded yet"; return 1; }
  local age=$(( (NOW - $(cat .ops/backup.ok)) / 3600 ))
  [ "$age" -lt "$(num WATCH_BACKUP_HOURS 26)" ] || { echo "the last complete backup is ${age}h old"; return 1; }
  # The hourly one, once it has run at all: two missed hours in a row.
  [ -s .ops/backup-intraday.ok ] || return 0
  age=$(( (NOW - $(cat .ops/backup-intraday.ok)) / 3600 ))
  [ "$age" -lt 3 ] || { echo "the last intraday backup is ${age}h old"; return 1; }
}

certificates() {
  local domain h end days bad=""; domain="$(env_value DOMAIN)"
  for h in "$domain" "app.$domain" "api.$domain" "manager.$domain" $(env_value WATCH_CERT_HOSTS | tr ',' ' '); do
    end="$(timeout 10 openssl s_client -connect 127.0.0.1:443 -servername "$h" </dev/null 2>/dev/null \
           | openssl x509 -noout -enddate 2>/dev/null | cut -d= -f2)"
    if [ -z "$end" ]; then bad+="$h: no certificate; "; continue; fi
    days=$(( ($(date -u -d "$end" +%s) - NOW) / 86400 ))
    [ "$days" -ge "$(num WATCH_CERT_DAYS 14)" ] || bad+="$h: expires in ${days} days; "
  done
  [ -z "$bad" ] || { echo "${bad%; } (Let's Encrypt renews at 30 days - see docker logs enu-edge)"; return 1; }
}

wal() {
  local mb; mb="$(docker exec "$STACK-postgres" sh -c 'du -sm "$PGDATA/pg_wal" | cut -f1' 2>&1)"
  [[ "$mb" =~ ^[0-9]+$ ]] || { echo "cannot read pg_wal: $mb"; return 1; }
  [ "$mb" -lt "$(num WATCH_WAL_MB 2048)" ] || { echo "pg_wal holds ${mb} MB (a replica that stopped reading keeps its slot's WAL)"; return 1; }
}

replica_slot() {
  local row lag
  row="$(psql_in "SELECT active, pg_wal_lsn_diff(pg_current_wal_lsn(), restart_lsn)::bigint / 1048576 FROM pg_replication_slots WHERE slot_name = 'replica'")"
  [ -n "$row" ] || { echo "no replication slot 'replica' - run make replica"; return 1; }
  [ "${row%%|*}" = t ] || { echo "the replica is not connected; its slot holds ${row##*|} MB of WAL"; return 1; }
  lag="$(psql_in "SELECT coalesce(max(extract(epoch FROM replay_lag))::int, 0) FROM pg_stat_replication")"
  [ "${lag:-0}" -lt "$(num WATCH_LAG_SECONDS 300)" ] || { echo "the replica replays ${lag}s behind"; return 1; }
}

standby() {
  local row
  [ "$(docker inspect -f '{{.State.Running}}' "$STACK-postgres" 2>/dev/null)" = true ] || { echo "$STACK-postgres is not running"; return 1; }
  row="$(psql_in "SELECT pg_is_in_recovery(), coalesce((SELECT status FROM pg_stat_wal_receiver), 'no receiver')")"
  [ "$row" = "t|streaming" ] || { echo "not a streaming standby: $row (systemctl status $STACK-tunnel)"; return 1; }
}

replay() {
  local mb
  mb="$(psql_in "SELECT coalesce(pg_wal_lsn_diff(pg_last_wal_receive_lsn(), pg_last_wal_replay_lsn())::bigint / 1048576, 0)")"
  [[ "$mb" =~ ^[0-9]+$ ]] || { echo "cannot read replay position: $mb"; return 1; }
  [ "$mb" -lt "$(num WATCH_REPLAY_MB 1024)" ] || { echo "replay is ${mb} MB behind what was received"; return 1; }
}

primary_from_outside() {
  local domain out; domain="$(env_value REPLICA_OF)"
  out="$(curl -sS --max-time 15 "https://api.$domain/health" 2>&1)"
  grep -q '"status":"ok"' <<<"$out" || { echo "https://api.$domain/health from the replica: ${out:0:200}"; return 1; }
}

drill() {
  [ -s .ops/drill.ok ] || { echo "no promotion drill has run here - make replica-drill"; return 1; }
  local days=$(( (NOW - $(cat .ops/drill.ok)) / 86400 ))
  [ "$days" -lt "$(num WATCH_DRILL_DAYS 35)" ] || { echo "the last promotion drill was ${days} days ago"; return 1; }
}

# ── run ─────────────────────────────────────────────────────────────────────
if [ -n "$(env_value REPLICA_OF)" ]; then
  log_step "Watch $STACK (replica of $(env_value REPLICA_OF))"
  check disk disk
  check standby standby
  check replay replay
  check production-from-outside primary_from_outside
  check promotion-drill drill
elif [ "$(env_value APP_STAGE)" = production ]; then
  log_step "Watch $STACK"
  check health health_primary
  check disk disk
  check backup backup
  check certificates certificates
  check wal wal
  [ -n "$(env_value REPLICA_HOST)" ] && check replica replica_slot
else
  log_step "Watch $STACK ($(env_value APP_STAGE))"
  check disk disk
fi

[ "$FAILED" -eq 0 ] || exit 1
