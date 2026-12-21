# Deployment

One command takes a bare VPS to every subdomain live. This is what it does, what it refuses
to do, and what to reach for when something is wrong.

## Two stages, one server or two

| | staging | production |
|---|---|---|
| What runs | `STAGING_MODE=dev`: the **dev** stack - hot reload, Mailpit, profiler. `STAGING_MODE=images`: production's images plus Mailpit | immutable images |
| Checkout | `/opt/<slug>-staging` | `/opt/<slug>-prod` |
| Compose project, containers, DB volume | `<slug>-staging-*` | `<slug>-prod-*` |
| Who can reach it | `STAGING_ALLOW_FROM` only (IP allowlist) | everyone |
| Git deploy key | **read-write** (`github-staging`) - commits made there are pushed | read-only |
| Backups | none - staging data is disposable | nightly, off-box, required |

Both can live on one server or on one each. On one server they share exactly one thing: the
**edge** (`enu-edge`, `docker/edge/`), a single Traefik that owns ports 80/443 and Let's
Encrypt for every stack on the box, with `enu-edge-socket-proxy` beside it - the only
container that mounts the Docker socket, answering Traefik's read-only container listing
and refusing the rest of the API. Nothing else is shared - not a directory, a network, a
database or a systemd unit.

## The first time

```bash
make preflight   HOST=deploy@203.0.113.42 DOMAIN=example.com REPO=acme/open-enu

make deploy-key  HOST=deploy@203.0.113.42 REPO=acme/open-enu                 # production, read-only
make deploy-key  HOST=deploy@203.0.113.42 REPO=acme/open-enu STAGE=staging   # staging, read-write

make buildstaging HOST=deploy@203.0.113.42 DOMAIN=stg.example.com REPO=acme/open-enu EMAIL=ops@example.com
make buildprod    HOST=deploy@203.0.113.42 DOMAIN=example.com     REPO=acme/open-enu EMAIL=ops@example.com
```

Point `HOST` at the same server for both, or at two. `buildstaging` allows the address you
run it from (`ALLOW=ip,cidr` to choose); change it later in the staging `.env` and run
`make edge` on the server - no restart. **One server running both needs 4 GB of RAM** with a dev
staging: the dev stack alone runs three Nuxt dev servers.

## Which staging: dev or images

`STAGING_MODE` in the staging checkout's `.env` decides what staging is
([spec](../specs/2026-11-23-staging-from-images.md)):

| | `dev` (default) | `images` |
|---|---|---|
| For a team that | codes **on** the staging server (an agent edits there) | codes locally and pushes |
| Runs | `compose.dev.yml` + `compose.staging.yml`, `APP_ENV=dev` | `compose.prod.yml` + `compose.staging-images.yml`, `APP_ENV=prod` |
| A change shows | on save (hot reload) | after `make deploystaging` rebuilds the images |
| Rehearses production | no - a production-build failure passes it | yes - the same images and configuration |
| Memory | three Nuxt dev servers, ~2 GB and growing | about what production uses |
| `make promote` gate | runs on staging | runs on your machine, at the commit staging runs |

Choose it once: `STAGING_MODE=images make buildstaging HOST=… DOMAIN=… REPO=…`. To switch an
existing staging, change `STAGING_MODE` in its `.env` and `make deploystaging`: `release.sh`
derives `COMPOSE_FILE`, `APP_ENV` and `APP_DEBUG` from it. The database volume carries over;
uploaded files do not (dev keeps them in `apivar`, production in `storage`).

`preflight` is read-only and takes about ten seconds; every `build*` runs it again as step 0.
Both stages use Let's Encrypt's **production** CA - a staging-CA certificate is untrusted by
browsers, and staging is used in one. While debugging DNS, set `LE_CA_SERVER` to the staging
directory: five failed authorisations an hour lock a hostname out for a week.

## The loop: vibe code, look, promote

**Code anywhere; production only ever gets what staging ran.**

```bash
# on the staging server - the stack hot-reloads as files change
ssh deploy@…  &&  cd /opt/<slug>-staging  &&  claude
git commit -am "…"

# or on your machine, with the local dev stack (make builddev)
git push                       # then pull it into staging:
make deploystaging             # STAGING_HOST/STAGING_DOMAIN from .env, or HOST=… DOMAIN=…

# when staging looks right
make promote                                    # on the staging server, prod on the same box
make promote PROD=deploy@prod-ip                # on the staging server, prod elsewhere
make promote                                    # from your machine, with STAGING_HOST [PROD_HOST] in .env
make promote STAGING=deploy@stg [PROD=deploy@…] # from your machine, naming them
```

On your machine, say once where the stages are - in `.env`, which is never committed:
`STAGING_HOST`, `STAGING_DOMAIN`, `PROD_HOST`, `PROD_DOMAIN`. `deploystaging`, `deployprod` and
`promote` use them when nothing is named on the command line; a `HOST=` given there wins, and
then only a `DOMAIN=` given with it counts - never `.env`'s `DOMAIN`, which is your machine's.
On a server these stay empty, so `make promote` there still means "this box".

`promote` refuses a dirty staging checkout (a release is commits, not a working tree), refuses
when origin has commits staging has not run, pushes staging's own commits, runs
`make promote-gate` (arch, tests, typecheck) **on staging** (on an image staging, which has no
test tooling, on your machine - refusing unless your checkout is clean and at staging's commit),
then moves production to that
exact SHA and releases it: build → back up → migrate → restart → health. It tags
`prod-<timestamp>`, so "what was live when" is a `git tag` away. Code only - staging's
database never goes near production.

`deploystaging` fast-forwards staging and never overwrites uncommitted or unpushed work there.
Running `promote` from the staging server with production on **another** server means that
server holds an SSH key to production - a real widening of what a compromised staging box
reaches. Promoting from your machine avoids it.

## Staging follows a branch

`STAGING_FOLLOW=main` in the **staging** `.env`, then `make units STAGE=staging` once: a timer
on the server fetches every two minutes and, when `origin/main` moved, fast-forwards and
releases - merged is deployed. It polls rather than being pushed to, so GitHub holds no key
to the server. It moves only a checkout that is plainly following (on the branch, clean, not
diverged); anything else is someone at work, and it waits until `make deploystaging` puts the
checkout back. No CI gate: a red commit reaches staging, which is what staging is for;
production's gate is `make promote`. A release that fails health is sent to
`ALERT_WEBHOOK_URL`. `scripts/remote/follow.sh`.

## Rolling back

```bash
make rollback                      # production, to the release before this one
make rollback STAGE=staging DRY=1  # say what it would do
make rollback TO=<commit>          # somewhere specific
```

Every release that passed its health check is a line in `.ops/releases.log` on the server;
the target is the newest one whose commit differs from what runs now - something that was
live and healthy, never a guess. Code only: migrations stay applied, and the script names
the ones it steps over. When the schema is what broke, the way back is the pre-deploy dump
(`make restore`). A rollback leaves HEAD detached on purpose, which also pauses a following
staging; `make deploystaging` / `make promote` move it forward again.
`scripts/remote/rollback.sh`.

## A new PostgreSQL major

A major cannot read the previous one's files, so each has a volume of its own
(`<stack>_pgdata` for 16, `<stack>_pgdata18` for 18). `make up` and every release run
`scripts/dev/pg-upgrade.sh` first. On a stack still on the old volume it stops what uses the
database, starts the new server beside the old one, copies the application's database with a
dump and restore, compares every table's row count, the sequences and the indexes, and only
then switches. Otherwise it does nothing.

- **Plan for downtime**: under a minute for a database of 30 MB, longer for a large one.
- **If it fails** before the switch, the copy is removed and the stack goes on as it was.
- **The old volume is kept.** Remove it by hand once you are sure.
- **`make rollback` to a release from before the move** returns to the old volume, so what
  was written since is not visible; the script says so.
- **A streaming replica** cannot follow across majors: run `make replica` again afterwards.

The image tag names its Debian (`pg18-trixie`), and `prod-check` holds that: another glibc
sorts text differently, which breaks the text indexes already on the volume.

## Alerts

`ALERT_WEBHOOK_URL` in a server's `.env` (a Slack incoming webhook, or anything that takes
`{"text": …}`), then `make units` and `make alert-test`. `scripts/remote/watch.sh` runs every
five minutes:

| Where | Checks |
|---|---|
| production | `/health/deep` through the edge · disk · the last **complete off-box** backup (26 h) · certificates of the four hosts (14 days) · `pg_wal` size · the replica's slot and lag |
| replica | disk · streaming · replay · production's `/health` **from outside** - the check left when the production server is what died · the last promotion drill (35 days) |
| staging | disk |

A check alerts on its second failure in a row (a release's restart is not a page), reminds
every six hours, and says when it recovered. Thresholds are `WATCH_*` in `.env`, documented
in the script. A server with no webhook logs the alert and fails its unit instead.

## A streaming replica

```bash
make replica PRIMARY=deploy@prod-host REPLICA=user@replica-host   # idempotent
make replica-drill                                                # rehearse a failover
make replica-promote                                              # the real one; asks first
```

Production's postgres publishes 5432 on its **loopback** only
(`docker/compose.replication.yml`, held there by `prod-check`). The replica holds an SSH key
that production's `authorized_keys` lets forward to `127.0.0.1:5432` and do nothing else; a
systemd unit on the replica keeps that tunnel up and a hot standby streams through it. No
database port on any network, nothing new in a firewall. On production it adds a
`replicator` role, a slot capped at 8 GB of held WAL, and `REPLICA_HOST` in `.env`, which
keeps the port through every release.

The **drill** copies the live standby into a throwaway container, promotes it, writes to it
and compares its schema with the replica's - the live replica is never touched. A timer runs
it monthly and `watch.sh` alerts when the last one is older than 35 days. **Promotion** is
for when production's database is gone: the replica stops following and takes writes; serve
from it by `buildprod` on a fresh server and a `pg_dump` from the promoted replica, then
`make replica` against the new primary. `scripts/remote/replica.sh`.

## Subsequent releases without staging

```bash
make deployprod HOST=deploy@203.0.113.42 DOMAIN=example.com REF=v1.4.0
```

Runs `make ci` locally first and refuses if it is red, then releases that ref with the same
`scripts/remote/release.sh` promote uses. `SKIP_CI=1` exists and is a footgun.

**Not zero-downtime.** `docker compose up -d` recreates changed containers and a
single-replica service is unavailable for the seconds that takes. Two replicas behind
Traefik with health-gated rotation is the documented path to changing that, and is
deliberately not in v1.

## What each command refuses to do

| It will not | Because |
|---|---|
| Change a DNS record | A `buildprod` that quietly rewrites a live zone is not a tool anyone should trust near production. `dns-check` writes the fixes; `make dns-apply` applies them, with a token you supplied |
| Register a deploy key as a side effect of a build | Same principle. `make deploy-key` is a separate, deliberate act |
| Harden sshd before proving you can still log in | The order is: create the user → install the key → **open a second connection and verify** → only then touch `sshd_config`. If the verification fails, the file is never edited |
| Overwrite a secret | `.env` is created once and read forever after. Regenerating `APP_SECRET` invalidates every session; regenerating `APP_ENCRYPTION_KEY` makes every encrypted column unreadable, permanently |
| Expose staging to everyone | A dev staging serves the profiler (environment variables) and Vite (source files); an image staging is unfinished work. `edge.sh` refuses to register either with an empty `STAGING_ALLOW_FROM`, and `prod-check` fails if a router of either lacks the allowlist, either stack publishes a port, or an image staging loses Mailpit |
| Overwrite work on staging | `deploystaging`, `promote` and a re-run `buildstaging` all refuse to touch uncommitted or unpushed changes in the staging checkout |
| Call `buildprod` finished without an off-box backup | The stack comes up, then the command exits non-zero naming what is missing. With `BACKUP_REMOTE` and `BACKUP_AGE_PUBKEY` set it takes a real backup and looks for it on the remote - set is not the same as working. A `pg_dump` on the same disk as the database is a hope, not a backup |
| Migrate without dumping first | Backup, then migrate, in that order, every time |

## Preflight, check by check

Ten checks (.ai/platform/PLAN.md §10.2). The one that matters is **10: can the *server* read the repo.**
Checks 8 and 9 pass on your laptop because your laptop holds your GitHub credentials - the
server does not, and that is exactly where the first `git clone` fails.

When DNS is wrong, `dns-check` writes `.out/dns/${DOMAIN}/`:

- **`zone.txt`** - the complete desired record set as a BIND file. Import it with "overwrite
  existing" and the zone converges in one action. Cloudflare: DNS → Records → Import and
  Export → Import.
- **`cloudflare.sh`** - only the deltas, created or patched by id, safe to re-run. Needs
  `CF_API_TOKEN` with `Zone:DNS:Edit` on that one zone.
- **`records.json`** - the same desired state for Terraform, Route 53 or your own tooling.

**A staging name is not a zone.** `stg.example.com` lives in the zone `example.com`, so
preflight finds the nameservers, the CAA record and the Cloudflare zone by walking up from
the name (`dns_zone_of` in `scripts/lib/net.sh`). Add the staging records inside the apex
zone; there is nothing to delegate.

**Port 80 refused is a pass; port 80 silent is a failure.** On a fresh server nothing
listens yet, so the kernel answers with a reset: the firewall let the packet through, which
is all HTTP-01 needs. Only no answer at all - a firewall or a cloud security group dropping
the packet - stops preflight. `make net-check` proves both distinctions offline.

**Leave Cloudflare's proxy off.** It breaks Mercure SSE and hides the origin from HTTP-01
validation. Preflight warns when `api.` (which serves Mercure) resolves into a Cloudflare range.

## No git remote yet?

```bash
SYNC=rsync make buildstaging HOST=deploy@… DOMAIN=stg.example.com
```

Pushes your working tree instead of cloning - including anything uncommitted, which is why
it is not the default. `deploy*` refuses to run against a server provisioned this way,
because there is no ref to move to.

## Backups

Nightly at 03:17 (plus up to fifteen minutes of jitter, so the whole internet does not hit
the same bucket at 03:00): `pg_dump -Fc` → `age --encrypt` → `rclone copy` to
`BACKUP_REMOTE`. The `.env` and the JWT keys go up as a second encrypted bundle, because a
database alone does not bring a dead server back - without those, every session breaks and
every encrypted column is lost.

**The private half of the age key is deliberately not on the server.** A backup that an
attacker holding the server can decrypt protects against disk failure and nothing else.

**Setting it up.** `buildprod` installs `age` and `rclone` on the server; the rest is three
things only you can provide:

1. A key pair, made on your machine: `age-keygen -o ~/.config/age/<project>.txt`. The
   public half goes in `.env` on the server as `BACKUP_AGE_PUBKEY`. With age 1.3 or newer
   it is **post-quantum** (`age1pq1...`, about 2000 characters) - keep it so: the dump and
   the secrets bundle (with `STORAGE_KEK`, which opens every stored file) are the only
   public-key ciphertext in the backups, and a copy taken today can wait for a quantum
   computer. The distribution's age is too old to encrypt to it, so `buildprod` installs
   the release pinned and checksummed in `scripts/lib/age.sh`; a classic `age1...` key works
   too. The private half goes to a password manager, never to the server.
2. An rclone remote for the **deploy user** (the nightly unit runs as it):
   `ssh deploy@… rclone config`. Give it the narrowest access the storage offers - the token
   sits on the server, and whoever takes the server takes the token.
3. `BACKUP_REMOTE=<remote>:<path>` in `.env`, then `buildprod` again. It takes a backup
   and fails unless the encrypted dump is listed on the remote.

A backup run that cannot reach the remote, or would send a dump in the clear, exits 1: the
nightly unit shows failed instead of logging a warning nobody reads. A run is three files
named alike - `<db>-<stamp>-<label>.dump`, `.secrets.tar` (`.env`, JWT keys, the edge's
`acme.json`) and `.files.tar` (the `storage` volume: contracts, documents, attachments) -
each `.age`-encrypted. A run that cannot read the files exits 1 as well. The timer's run is
`nightly`, on a Sunday `weekly`, on the 1st `monthly`; the remote keeps 7 days, 28 days and
92 days of them (ADR-0019). Pre-deploy and pre-restore runs skip the files; they and manual
runs are not pruned.

```bash
make backup-verify HOST=deploy@…    # pulls the latest REMOTE dump, restores it into a
                                    # scratch container, checks the schema and row counts
make restore HOST=deploy@…          # destructive; asks for the database name, and takes a
                                    # safety dump of the current state first
make restore HOST=deploy@… FILES=1  # also the storage volume from the same run - a new
                                    # server, or a lost volume; files added since stay
```

`backup-verify` reads the remote object, not a local copy - the remote one is what exists
after the disk dies.

**A backup bucket from `.env`.** Instead of an rclone remote, set `BACKUP_S3_ENDPOINT`,
`_REGION`, `_BUCKET`, `_ACCESS_KEY` and `_SECRET_KEY`: the scripts build the remote from them
(`scripts/lib/rclone.sh`, `scripts/remote/rclone.sh` for a command by hand) and
`BACKUP_REMOTE` defaults to `backup:<bucket>/<db>`. Give that user write and read but **not
delete**, and let the bucket's lifecycle rule expire old copies: a server taken together with
its key cannot then destroy the backups. The 7/4/3 pruning is refused and ignored.

**Files in a bucket** (`STORAGE_DSN=s3://…`) are not tarred: each run copies what is new to
`<remote>/files/`, object for object. They are ciphertext already - each tenant's key, sealed
by `STORAGE_KEK`, which travels in the age-encrypted secrets bundle - so age would only add a
full re-upload. With a lifecycle rule that expires copies, an expired file is copied again the
next run, and a file deleted in the application leaves the backup with the rule.
`restore FILES=1` copies `<remote>/files/` back into the bucket.

**Between the nightly runs.** `<slug>-backup-intraday.timer` runs `backup.sh intraday` every
hour but the nightly one: the new files, and on even hours a dump of the database to
`<remote>/intraday/` (no secrets bundle, no tar). Give that prefix a short lifecycle rule
(three days); `watch.sh` alerts when it has not run for three hours.

## A project's own services and routes

`docker/project/` is the project's, and no update touches it. Next to every compose file the
stage uses goes the project's file of the same name, when there is one -
`docker/project/compose.prod.yml` after `compose.prod.yml`, `docker/project/compose.dev.yml`
after `compose.dev.yml` - through `scripts/lib/compose.sh` and the `Makefile`. Write a router
there as the platform's file next to it does: `tls.certresolver=letsencrypt` in production,
`tls=true` in dev, and on staging its `${STACK}-allow@file,noindex@file` middlewares in
`docker/project/compose.staging.yml`. `prod-check` holds them to the same rules as the
platform's routers. A bare `docker compose` does not read these files; `make` does.

**Plain HTTP, on purpose.** Every request on port 80 is redirected to HTTPS - except one a
router takes itself: the edge's redirect sits below every router (`priority: 1`), so a router
with `entrypoints=web` answers over plain HTTP. That is for clients that cannot follow a
redirect - a machine POSTing to an address it was given years ago - and for nothing else.
Give such a route two routers, the usual one on `websecure` and a twin on `web` with no `tls`
labels; `prod-check` fails a router that names no entrypoint (it would answer on both) or one
on `web` with TLS settings, and lists the plain-HTTP routers it found.

## When it goes wrong

| Symptom | Look at |
|---|---|
| Provision stops at DNS | `.out/dns/${DOMAIN}/` - the fixes are already written |
| `$HOST cannot read $REPO` | `make deploy-key HOST=… REPO=…` (add `STAGE=staging` for the staging checkout) |
| Staging answers 403 | Your address is not in `STAGING_ALLOW_FROM` - edit the staging `.env`, then `make edge` on the server |
| `promote` says staging is behind origin | `make deploystaging` first: production only gets what staging has run |
| `promote` cannot push | Staging's deploy key is read-only - `make deploy-key … STAGE=staging` and tick write access |
| Certificates never issue | Port 80 reachable? CAA record naming another CA? Cloudflare proxy on? All three are preflight checks |
| Health gate red, and `/health/deep` names a check in `failed` | that dependency is down or unreachable from the API; the reason is in the API's log: `ssh $HOST 'cd /opt/<slug>-prod && docker compose logs --tail=80 api \| grep "Health check"'` |
| Stack up, health gate red | `ssh $HOST 'cd /opt/<slug>-prod && docker compose logs --tail=80 api; docker logs --tail=80 enu-edge'` |
| Deploy failed mid-migration | The application containers were not restarted; the old ones are still serving (a database or Redis whose image changed was recreated). The pre-deploy dump is in `/opt/<slug>-prod/backups`; the rollback command is printed |
| Need the database locally | `make tunnel HOST=… [STAGE=staging]` → `postgres://…@127.0.0.1:15432/…` for one session |
| Need staging's data in the local stack | `make copystgdata` - replaces the local database and the local `APP_ENCRYPTION_KEY` with staging's (asks first); stored files are not copied |
| An alert, and you want the detail | `ssh $HOST 'cd /opt/<slug>-prod && bash scripts/remote/watch.sh'` - every check with its reason |
| The last release broke production | `make rollback` - code back to the previous healthy release; the schema stays |
| Gone after a reboot | `systemctl status <slug>-prod.service` / `<slug>-staging.service` - the reason a kernel update at 4am is not an outage |

## What is checked, and what is not

`make arch` runs `prod-check`, which asserts the production stack's invariants against the
**rendered** compose config: no application source bind-mounted (it would make
`opcache.validate_timestamps=0` serve stale code), no published database or cache port, every
third-party image pinned, every public router resolving a certificate, no development
services - and the **staging** stack's: no published port, every router behind the allowlist,
and no script that names `compose.dev.yml` itself (which would drop the staging override on
the server). The project's files in `docker/project/` are rendered in, so its routers answer
to the same rules. `make selftest` proves each of those fails when broken.

`shell-check` runs ShellCheck over every script at `-S warning`, because the shell here is
what runs against real servers with root.

The edge in both modes was run live on spare ports: two local stacks side by side, and a server-mode
edge rendering its ACME config, answering 403 outside the allowlist and 200 with noindex and
HSTS inside it.

**Not covered by any automated test in this repository:** the scripts have never been run
end to end against a real VPS - `provision`, `release`, `deploy` and `promote` included. Their logic is linted and their refusals are tested; the
provisioning path itself is verified the first time you point it at a server.

## The access log

The edge writes every request to `/opt/enu-edge/logs/access.log` on the server (JSON, without query
strings - they carry tokens). `make edge`, which every release runs, installs the daily rotation in
the deploy user's crontab: `docker/edge/rotate-logs.sh`, archives kept for 90 days (`KEEP_DAYS`).
The log holds visitors' IP addresses, so the privacy policy has to name that period. Read an archive
with `zcat /opt/enu-edge/logs/access-<date>*.log.gz`. Traefik's own errors stay in `docker logs enu-edge`.
