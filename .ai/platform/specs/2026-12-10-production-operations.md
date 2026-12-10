# Production operations: alerts, a replica, rollback, staging that follows

**Status:** built, unrun against a real server · **Date:** 2026-12-10

A product with one production server and a nightly backup still has four holes: nobody
hears about a failure, a dead database disk costs up to a day of data, a bad release has no
one-command way back, and staging lags behind what was merged. This closes them with shell,
systemd and Postgres's own replication - no new service to run.

## What

- **Alerts** - `scripts/remote/watch.sh` on a five-minute timer, posting to
  `ALERT_WEBHOOK_URL` (Slack-compatible). Production: deep health, disk, last complete
  off-box backup (`backup.sh` writes `.ops/backup.ok`), certificates, `pg_wal`, replica slot
  and lag. Replica: streaming, replay, production's health from outside, drill age. Alerts
  on the second consecutive failure, reminds every 6 h, reports recovery.
- **Replica** - `scripts/remote/replica.sh setup|drill|promote`. Postgres published on
  production's loopback only (`docker/compose.replication.yml`, enforced by `prod-check`),
  reached through an SSH tunnel whose key is restricted to `permitopen="127.0.0.1:5432"`.
  Physical slot capped by `max_slot_wal_keep_size=8GB`. `REPLICA_HOST` in production's
  `.env` makes `release.sh` keep the port.
- **Drill** - `replica-drill.sh`: cascading base backup of the standby into a throwaway
  container, promote, write, compare tables and executed migrations. Monthly timer.
- **Rollback** - `release.sh` logs each healthy release to `.ops/releases.log`;
  `rollback.sh` returns to the previous distinct commit, code only, naming the migrations it
  steps over.
- **Staging follows** - `STAGING_FOLLOW=<branch>`, `follow.sh` every 2 min, fast-forward
  only, pauses on a detached, dirty or diverged checkout.
- **Mail sender** - `MAILER_FROM` / `MAILER_REPLY_TO` empty in `.env.example`; envgen
  derives `noreply@` / `support@${DOMAIN}`. A server no longer sends as the dev domain.

## Decisions

- **SSH tunnel, not a VPN or a published port.** A database port bound past the loopback is
  on the internet (Docker bypasses ufw). A tunnel needs nothing the servers do not already
  have, and the key can open one address only.
- **Poll, not push, for staging.** A push needs GitHub to hold a key to the server.
- **No CI gate on staging.** Staging is where a red commit is found; production keeps its
  gate in `promote`.
- **Rollback is code only.** Reversing migrations automatically is how data is lost; the
  pre-deploy dump is the deliberate way back for the schema.

## Checks

`prod-check` fails a replication port bound past 127.0.0.1 (`make selftest` proves it).
`shell-check` covers the new scripts.
