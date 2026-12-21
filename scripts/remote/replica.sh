#!/usr/bin/env bash
# =============================================================================
#  A streaming replica of production's database on a second server.
#  Runs on YOUR machine; reaches both servers over ssh.
# =============================================================================
#    setup   PRIMARY REPLICA   idempotent - run it again to repair or update
#    drill   REPLICA           promote a throwaway copy and check it; also
#                              monthly from <stack>-drill.timer on the replica
#    promote REPLICA           FAILOVER: the replica stops following and takes
#                              writes. Asks first. There is no way back but a
#                              fresh `setup` against a new primary.
#
#  How the bytes travel. Production's postgres publishes 5432 on its LOOPBACK
#  only (docker/compose.replication.yml - `make prod-check` holds it there).
#  The replica holds an SSH key that production's authorized_keys allows to
#  forward to 127.0.0.1:5432 and to do nothing else, and a systemd unit keeps
#  that tunnel up. Postgres streams through it into a standby on the replica,
#  which listens on its own loopback. No database port on any network, no VPN
#  dependency, nothing new open in a firewall.
#
#  On production it creates the `replicator` role (REPLICATION_PASSWORD in
#  .env, generated once and never again), a physical slot `replica` with
#  max_slot_wal_keep_size=8GB - a replica gone for days costs at most 8 GB of
#  disk, not the server - and REPLICA_HOST in .env, which makes every release
#  keep the loopback port. watch.sh then alerts on the slot and the lag; on the
#  replica it alerts on streaming, replay, production's public health, and a
#  drill older than 35 days.
#
#  PRIMARY and REPLICA are user@host as the REPLICA can resolve them - the
#  tunnel runs there, and your ~/.ssh/config aliases do not.
#
#  Usage: replica.sh setup user@prod user@replica | drill user@replica | promote user@replica
# =============================================================================
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
. "$HERE/../lib/log.sh"; . "$HERE/../lib/stage.sh"

SLUG="$(project_slug "$ROOT")"
PDIR="$(stage_dir "$SLUG" production)"
PSTACK="$(stage_stack "$SLUG" production)"
RSTACK="$SLUG-replica"
RDIR="/opt/$RSTACK"

usage() { die "usage: replica.sh setup user@prod user@replica | drill user@replica | promote user@replica"; }

setup() {
  local primary="$1" replica="$2"
  [ -n "$primary" ] && [ -n "$replica" ] || usage
  P() { ssh_to "$primary" "cd $PDIR && $*"; }
  R() { ssh_to "$replica" "$@"; }
  pv() { P "sed -n 's/^$1=//p' .env | head -1"; }

  log_step "Replica of $PSTACK ($primary) on $replica"

  # ── 0. both ends are what they should be ──────────────────────────────────
  [ "$(pv APP_STAGE)" = production ] || die "$PDIR on $primary is not a production checkout"
  P "test -f docker/compose.replication.yml" \
    || die "production runs a platform without docker/compose.replication.yml" "make platform-update, then make promote"
  [ "$(P "docker inspect -f '{{.State.Running}}' $PSTACK-postgres" 2>/dev/null)" = true ] \
    || die "$PSTACK-postgres is not running on $primary"
  R "command -v docker >/dev/null && sudo -n true" || die "$replica needs docker and passwordless sudo"
  local image db_user db_name domain webhook
  image="$(P "docker inspect -f '{{.Config.Image}}' $PSTACK-postgres")"
  db_user="$(pv DB_USER)"; db_name="$(pv DB_NAME)"; domain="$(pv DOMAIN)"; webhook="$(pv ALERT_WEBHOOK_URL)"
  log_ok "production $domain, postgres $image"

  # ── 1. production: role, slot, hba, loopback port ─────────────────────────
  P "grep -q '^REPLICATION_PASSWORD=.' .env || { sed -i '/^REPLICATION_PASSWORD=/d' .env; echo REPLICATION_PASSWORD=\$(openssl rand -hex 24) >> .env; }
     grep -q '^REPLICA_HOST=' .env && sed -i 's|^REPLICA_HOST=.*|REPLICA_HOST=$replica|' .env || echo 'REPLICA_HOST=$replica' >> .env" \
    || die "could not write REPLICATION_PASSWORD / REPLICA_HOST in $PDIR/.env"
  P "pw=\$(sed -n 's/^REPLICATION_PASSWORD=//p' .env | head -1)
     { docker exec -i $PSTACK-postgres sh -c 'psql -X -q -v ON_ERROR_STOP=1 -U \"\$POSTGRES_USER\" -d \"\$POSTGRES_DB\" -v pw=\"\$0\"' \"\$pw\" <<'SQL'
SELECT format('CREATE ROLE replicator WITH REPLICATION LOGIN PASSWORD %L', :'pw')
 WHERE NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'replicator') \\gexec
SELECT format('ALTER ROLE replicator WITH REPLICATION LOGIN PASSWORD %L', :'pw') \\gexec
ALTER SYSTEM SET max_slot_wal_keep_size = '8GB';
SELECT pg_create_physical_replication_slot('replica')
 WHERE NOT EXISTS (SELECT 1 FROM pg_replication_slots WHERE slot_name = 'replica');
SQL
     } >/dev/null
     docker exec $PSTACK-postgres sh -c 'grep -q \"^host replication replicator\" \"\$PGDATA/pg_hba.conf\" \
       || echo \"host replication replicator all scram-sha-256\" >> \"\$PGDATA/pg_hba.conf\"'
     docker exec $PSTACK-postgres sh -c 'psql -X -q -U \"\$POSTGRES_USER\" -d \"\$POSTGRES_DB\" -c \"SELECT pg_reload_conf()\"' >/dev/null" \
    || die "could not prepare postgres on $primary for replication"
  log_ok "replicator role, slot 'replica' (WAL held at most 8 GB), pg_hba"

  if ! grep -q '^127.0.0.1:5432$' <<<"$(P "docker port $PSTACK-postgres 5432" 2>/dev/null)"; then
    log_info "publishing postgres on production's loopback - the database restarts (a few seconds)"
    P "sed -i 's|^COMPOSE_FILE=.*|COMPOSE_FILE=$(stage_compose_files production "" "$replica")|' .env
       . scripts/lib/compose.sh && compose_init . && \"\${COMPOSE[@]}\" up -d --no-deps --wait postgres >/dev/null 2>&1" \
      || die "could not publish postgres on the loopback"
  fi
  log_ok "postgres on 127.0.0.1:5432 of $primary, nowhere else"

  # ── 2. the tunnel key: may forward to that one address, nothing more ──────
  R "test -f ~/.ssh/$RSTACK-tunnel || ssh-keygen -q -t ed25519 -N '' -C '$RSTACK-tunnel' -f ~/.ssh/$RSTACK-tunnel" \
    || die "could not make the tunnel key on $replica"
  local pub body
  pub="$(R "cat ~/.ssh/$RSTACK-tunnel.pub")"; body="$(awk '{print $2}' <<<"$pub")"
  [ -n "$body" ] || die "could not read the tunnel key"
  ssh_to "$primary" "grep -qF '$body' ~/.ssh/authorized_keys || cat >> ~/.ssh/authorized_keys" \
    <<<"restrict,port-forwarding,permitopen=\"127.0.0.1:5432\",command=\"/bin/false\" $pub" \
    || die "could not authorise the tunnel key on $primary"
  log_ok "tunnel key authorised on $primary for 127.0.0.1:5432 only"

  # ── 3. the replica's directory: .env, compose, the scripts it runs ────────
  R "sudo -n mkdir -p $RDIR/.ops && sudo -n chown -R \$(id -un): $RDIR" || die "could not create $RDIR"
  tar -C "$ROOT" -cf - scripts/lib/log.sh scripts/lib/alert.sh scripts/remote/watch.sh scripts/remote/replica-drill.sh \
    | R "tar -xf - -C $RDIR" || die "could not copy the scripts to $replica"
  P "sed -n 's/^REPLICATION_PASSWORD=//p' .env | head -1" | R "pw=\$(cat); umask 077; cat > $RDIR/.env <<ENV
# Written by replica.sh setup - run it again rather than editing this.
STACK=$RSTACK
REPLICA_OF=$domain
PRIMARY=$primary
PG_IMAGE=$image
DB_USER=$db_user
DB_NAME=$db_name
REPLICATION_PASSWORD=\$pw
ALERT_WEBHOOK_URL=$webhook
ENV" || die "could not write $RDIR/.env"
  R "cat > $RDIR/compose.yml" <<YAML || die "could not write $RDIR/compose.yml"
# Written by replica.sh setup. A hot standby of $PSTACK, on this server's loopback.
name: $RSTACK
services:
  postgres:
    image: $image
    container_name: $RSTACK-postgres
    restart: unless-stopped
    network_mode: host
    environment: { POSTGRES_USER: $db_user, POSTGRES_DB: $db_name }
    command: ["postgres", "-c", "listen_addresses=127.0.0.1", "-c", "port=5432", "-c", "hot_standby=on"]
    volumes: ["pgdata:/var/lib/postgresql"]
    stop_grace_period: 1m
    logging: { driver: json-file, options: { max-size: 10m, max-file: "3" } }
volumes:
  pgdata: { name: $RSTACK-pgdata18, external: true }
YAML
  log_ok "$RDIR on $replica"

  # ── 4. the tunnel, kept up by systemd ─────────────────────────────────────
  R "sudo -n tee /etc/systemd/system/$RSTACK-tunnel.service >/dev/null <<UNIT
[Unit]
Description=$RSTACK: tunnel to production's postgres
After=network-online.target
Wants=network-online.target

[Service]
User=\$(id -un)
ExecStart=/usr/bin/ssh -N -i %h/.ssh/$RSTACK-tunnel -o BatchMode=yes -o ExitOnForwardFailure=yes -o ServerAliveInterval=15 -o ServerAliveCountMax=3 -o StrictHostKeyChecking=accept-new -L 127.0.0.1:15432:127.0.0.1:5432 $primary
Restart=always
RestartSec=10

[Install]
WantedBy=multi-user.target
UNIT
     sudo -n systemctl daemon-reload && sudo -n systemctl enable --now $RSTACK-tunnel.service >/dev/null 2>&1 \
       && sudo -n systemctl restart $RSTACK-tunnel.service" || die "could not start the tunnel unit"
  R "timeout 90 bash -c 'until docker run --rm --network host $image pg_isready -q -h 127.0.0.1 -p 15432; do sleep 3; done'" \
    || die "production's postgres does not answer through the tunnel" "on $replica: journalctl -u $RSTACK-tunnel -n 30"
  log_ok "tunnel up - $replica:15432 is production's postgres"

  # ── 5. the first copy, once ───────────────────────────────────────────────
  R "docker volume inspect $RSTACK-pgdata18 >/dev/null 2>&1 || docker volume create $RSTACK-pgdata18 >/dev/null"
  if R "docker run --rm -v $RSTACK-pgdata18:/var/lib/postgresql $image sh -c 'test -f \"\$PGDATA/PG_VERSION\"'"; then
    log_skip "the replica already has a data directory - not copying again"
  else
    log_info "base backup from production (the whole database, through the tunnel)"
    R "cd $RDIR && docker run --rm -v $RSTACK-pgdata18:/d $image sh -c 'chown postgres:postgres /d && chmod 700 /d' \
       && export PGPASSWORD=\$(sed -n 's/^REPLICATION_PASSWORD=//p' .env) \
       && docker run --rm --network host --user postgres -e PGPASSWORD \
            -v $RSTACK-pgdata18:/var/lib/postgresql $image \
            sh -c 'pg_basebackup -h 127.0.0.1 -p 15432 -U replicator -D \"\$PGDATA\" -R -S replica -X stream -c fast'" \
      || die "the base backup failed" "an empty or half-written volume: docker volume rm $RSTACK-pgdata18 on $replica, then setup again"
    log_ok "base backup taken"
  fi
  R "cd $RDIR && docker compose up -d >/dev/null 2>&1" || die "the standby did not start" "on $replica: docker logs $RSTACK-postgres"
  R "timeout 120 bash -c 'until docker exec $RSTACK-postgres psql -X -U $db_user -d $db_name -tAc \"SELECT status FROM pg_stat_wal_receiver\" 2>/dev/null | grep -q streaming; do sleep 3; done'" \
    || die "the standby is not streaming" "on $replica: docker logs --tail 40 $RSTACK-postgres"
  log_ok "streaming"

  # ── 6. watch every 5 min, drill monthly ───────────────────────────────────
  R "for u in watch:watch.sh:'*:0/5' drill:replica-drill.sh:'*-*-01 04:30:00'; do
       n=\${u%%:*}; rest=\${u#*:}; s=\${rest%%:*}; when=\${rest#*:}
       sudo -n tee /etc/systemd/system/$RSTACK-\$n.service >/dev/null <<UNIT
[Unit]
Description=$RSTACK \$n
After=docker.service

[Service]
Type=oneshot
User=\$(id -un)
WorkingDirectory=$RDIR
ExecStart=/bin/bash $RDIR/scripts/remote/\$s
UNIT
       sudo -n tee /etc/systemd/system/$RSTACK-\$n.timer >/dev/null <<UNIT
[Unit]
Description=$RSTACK \$n

[Timer]
OnCalendar=\$when
RandomizedDelaySec=60
Persistent=true

[Install]
WantedBy=timers.target
UNIT
     done
     sudo -n systemctl daemon-reload
     sudo -n systemctl enable --now $RSTACK-watch.timer $RSTACK-drill.timer >/dev/null 2>&1" \
    || die "could not install the replica's timers"
  log_ok "$RSTACK-watch.timer (5 min) and $RSTACK-drill.timer (monthly) enabled"

  local lag
  lag="$(P "docker exec $PSTACK-postgres sh -c 'psql -X -U \"\$POSTGRES_USER\" -d \"\$POSTGRES_DB\" -tAc \"SELECT coalesce(extract(epoch FROM replay_lag)::numeric(8,1), 0) FROM pg_stat_replication\"'")"
  log_ok "replica of $domain on $replica - replay lag ${lag:-?}s"
  log_info "next: make replica-drill (proves promotion), and keep REPLICA_HOST in production's .env"
}

drill() {
  local replica="$1"; [ -n "$replica" ] || usage
  ssh_to "$replica" "cd $RDIR && bash scripts/remote/replica-drill.sh"
}

promote() {
  local replica="$1" answer; [ -n "$replica" ] || usage
  log_warn "FAILOVER: $RSTACK-postgres on $replica stops following production and starts taking writes."
  log_info "Anything production writes after this is NOT on the replica. Do it when production's database is gone."
  printf '    type %s to promote: ' "$RSTACK"; read -r answer
  [ "$answer" = "$RSTACK" ] || die "not promoted"
  ssh_to "$replica" "cd $RDIR && sudo -n systemctl disable --now $RSTACK-tunnel.service $RSTACK-drill.timer >/dev/null 2>&1
     docker exec $RSTACK-postgres sh -c 'psql -X -U \"\$POSTGRES_USER\" -d \"\$POSTGRES_DB\" -tAc \"SELECT pg_promote(true, 60)\"' | grep -q t \
       && echo PROMOTED_AT=\$(date -u +%Y-%m-%dT%H:%M:%SZ) >> .env" \
    || die "promotion failed" "on $replica: docker logs --tail 40 $RSTACK-postgres"
  log_ok "promoted - $replica:127.0.0.1:5432 is now the primary"
  log_info "to serve from it: make buildprod on a fresh server, then pg_dump from here - forward 127.0.0.1:5432 of $replica over an ssh tunnel - and pg_restore there"
  log_info "afterwards: make replica PRIMARY=<new prod> REPLICA=<a server> - this volume is no longer a replica of anything"
}

case "${1:-}" in
  setup) setup "${2:-}" "${3:-}" ;;
  drill) drill "${2:-}" ;;
  promote) promote "${2:-}" ;;
  *) usage ;;
esac
