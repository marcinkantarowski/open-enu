#!/usr/bin/env bash
# =============================================================================
#  The nightly backup. Runs ON the server (.ai/platform/PLAN.md §9.3).
# =============================================================================
#  A pg_dump on the same disk as the database is a hope, not a backup. The disk
#  is what fails, and the dump fails with it.
#
#    pg_dump -Fc + storage + secrets  →  age --encrypt  →  rclone copy off the box
#
#  Encrypted before it leaves, so the bucket holds nothing readable. The private
#  half of the age key is deliberately NOT on this server - a backup an attacker
#  with the server can decrypt is a backup that protects against disk failure
#  and nothing else.
#
#  Usage: backup.sh [--pre-migrate | intraday | manual]
#
#  intraday (hourly, between the nightly runs): the files new since the last
#  run, and on even hours a dump of the database to <remote>/intraday/.
# =============================================================================
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
. "$HERE/../lib/log.sh"

cd "$ROOT" || die "cannot enter $ROOT"
set -a; . ./.env; set +a
. "$HERE/../lib/rclone.sh"
. "$HERE/../lib/age.sh"
rclone_env

COMPOSE=(docker compose --env-file "$ROOT/.env" -f "$ROOT/docker/compose.prod.yml")
STAMP="$(date -u +%Y%m%dT%H%M%SZ)"
LOCAL_DIR="$ROOT/backups"
LABEL="${1:-nightly}"
[ "$LABEL" = "--pre-migrate" ] && LABEL="pre-migrate"
# ADR-0019 keeps 7 daily, 4 weekly and 3 monthly. The timer's run on the 1st is
# the month's and on a Sunday the week's; the retention below keeps those longer.
if [ "$LABEL" = nightly ]; then
  if [ "$(date -u +%d)" = 01 ]; then LABEL=monthly
  elif [ "$(date -u +%u)" = 7 ]; then LABEL=weekly
  fi
fi

mkdir -p "$LOCAL_DIR"

# ── intraday ────────────────────────────────────────────────────────────────
# Between two nightly runs a day of work is otherwise only on the server and the
# replica - and a replica copies a mistaken DELETE as faithfully as anything.
# Files: an incremental copy, only what is new. Database: a full dump every
# second hour (pg_dump has no increments; it reads a snapshot and blocks no
# writer), into intraday/, which the bucket's own lifecycle rule keeps for a
# few days. No secrets bundle and no tar: the nightly run carries those.
if [ "$LABEL" = intraday ]; then
  [ -n "${BACKUP_REMOTE:-}" ] || die "an intraday backup needs BACKUP_REMOTE (or BACKUP_S3_*)"
  if [ -n "$STORAGE_REMOTE" ]; then
    rclone copy "$STORAGE_REMOTE" "$BACKUP_REMOTE/files" --quiet \
      || die "rclone could not copy the files from $STORAGE_REMOTE"
    log_ok "new files copied to $BACKUP_REMOTE/files"
  else
    log_skip "files are on the local volume - the nightly run carries them"
  fi
  if [ $((10#$(date -u +%H) % 2)) -eq 0 ]; then
    [ -n "${BACKUP_AGE_PUBKEY:-}" ] || die "refusing to send a dump unencrypted: BACKUP_AGE_PUBKEY is not set"
    ! age_key_is_pq "$BACKUP_AGE_PUBKEY" || age_pq_capable "$(age --version 2>/dev/null)" \
      || die "BACKUP_AGE_PUBKEY is post-quantum and this server's age is too old for it" "make buildprod installs age $AGE_VERSION"
    DUMP="$LOCAL_DIR/${DB_NAME}-${STAMP}-intraday.dump"
    "${COMPOSE[@]}" exec -T postgres pg_dump -Fc -U "$DB_USER" "$DB_NAME" > "$DUMP" 2>/dev/null && [ -s "$DUMP" ] \
      || { rm -f "$DUMP"; die "pg_dump failed"; }
    age --encrypt -r "$BACKUP_AGE_PUBKEY" -o "$DUMP.age" "$DUMP" && rm -f "$DUMP" || die "age failed"
    rclone copy "$DUMP.age" "$BACKUP_REMOTE/intraday/" --quiet || die "rclone could not copy the dump to $BACKUP_REMOTE/intraday"
    rm -f "$DUMP.age"
    rclone delete "$BACKUP_REMOTE/intraday/" --min-age 3d --quiet 2>/dev/null || true
    log_ok "dump copied to $BACKUP_REMOTE/intraday/"
  fi
  mkdir -p "$ROOT/.ops" && date -u +%s > "$ROOT/.ops/backup-intraday.ok"
  exit 0
fi

# ── 1. dump ─────────────────────────────────────────────────────────────────
DUMP="$LOCAL_DIR/${DB_NAME}-${STAMP}-${LABEL}.dump"

if ! "${COMPOSE[@]}" exec -T postgres pg_isready -U "$DB_USER" -d "$DB_NAME" >/dev/null 2>&1; then
  log_skip "postgres is not up - nothing to dump"
  exit 0
fi

# -Fc: the custom format. Compressed, and pg_restore can select individual
# tables from it - which is what you want at 3am, not an all-or-nothing SQL file.
"${COMPOSE[@]}" exec -T postgres pg_dump -Fc -U "$DB_USER" "$DB_NAME" > "$DUMP" 2>/dev/null \
  || die "pg_dump failed"

SIZE="$(du -h "$DUMP" | cut -f1)"
log_ok "dumped $SIZE → $(basename "$DUMP")"

# A dump of nothing is not a backup, and an empty file uploaded nightly looks
# exactly like a working backup until the day it is needed.
[ -s "$DUMP" ] || die "the dump is empty - refusing to treat that as a backup"

# Everything of one run shares this name: <db>-<stamp>-<label>.{dump,secrets.tar,files.tar}.
BASE="$LOCAL_DIR/${DB_NAME}-${STAMP}-${LABEL}"
PARTIAL=0
# The api image mounts the storage volume and has tar; `run` works with the api
# stopped. Root inside it, because Traefik's acme.json is root's and 0600.
READER=("${COMPOSE[@]}" run --rm --no-deps -T --user 0 --entrypoint tar)

# ── 2. the rest of what a restore needs ─────────────────────────────────────
# A database alone does not bring a dead server back: without the JWT keys every
# session breaks, and without APP_ENCRYPTION_KEY every encrypted column is lost.
# The edge's certificates too: a new server otherwise asks Let's Encrypt for all
# of them at once, and a few attempts in a week hit its duplicate limit.
BUNDLE="$BASE.secrets.tar"
tar -cf "$BUNDLE" -C "$ROOT" .env backend/config/jwt 2>/dev/null || true
ACME_DIR="${EDGE_HOME:-/opt/enu-edge}/acme"
if [ -d "$ACME_DIR" ]; then
  if "${READER[@]}" -v "$ACME_DIR:/acme:ro" api -cf - -C / acme > "$LOCAL_DIR/acme.tar" 2>/dev/null; then
    tar -rf "$BUNDLE" -C "$LOCAL_DIR" acme.tar 2>/dev/null || true
  else
    log_warn "could not read $ACME_DIR - the certificates are not in this backup"
  fi
  rm -f "$LOCAL_DIR/acme.tar"
fi

# ── 2b. the files ───────────────────────────────────────────────────────────
# Contracts, documents and attachments live in the storage volume, not in the
# database: a dump alone restores rows that point at files that are gone. Not
# before a deploy or a restore - neither touches the files, and a deploy should
# not wait on copying all of them.
FILES=""
case "$LABEL" in
  pre-*) ;;
  *)
    if [ -n "$STORAGE_REMOTE" ]; then
      # Files in a bucket (STORAGE_DSN=s3://) are not tarred: step 4 copies
      # them bucket to bucket, already encrypted with their tenant's key.
      log_info "files are in $STORAGE_REMOTE - copied off the box in step 4"
    else
      FILES="$BASE.files.tar"
      if "${READER[@]}" api -cf - -C /app/var storage > "$FILES" 2>/dev/null && [ -s "$FILES" ]; then
        log_ok "files $(du -h "$FILES" | cut -f1) → $(basename "$FILES")"
      else
        log_fail "could not read the storage volume - this backup has no files" || true
        rm -f "$FILES"; FILES=""; PARTIAL=1
      fi
    fi
    ;;
esac

# ── 3. encrypt ──────────────────────────────────────────────────────────────
# A dump that is not encrypted never leaves: everything below refuses to copy it.
ENCRYPTED=0
if [ -z "${BACKUP_AGE_PUBKEY:-}" ]; then
  log_warn "BACKUP_AGE_PUBKEY is not set - keeping the dump in the clear, on this disk only"
elif ! command -v age >/dev/null 2>&1; then
  log_warn "age is not installed - keeping the dump in the clear, on this disk only"
elif age_key_is_pq "$BACKUP_AGE_PUBKEY" && ! age_pq_capable "$(age --version 2>/dev/null)"; then
  # Not a warning: an encryption that cannot happen must fail the run, and the
  # dump stays here, unencrypted, rather than leaving that way.
  log_fail "BACKUP_AGE_PUBKEY is post-quantum (age1pq1...) and this server's age $(age --version 2>/dev/null) cannot encrypt to it" \
    "make buildprod installs age $AGE_VERSION (scripts/lib/age.sh)" || true
else
  ENCRYPTED=1
  for f in "$DUMP" "$BUNDLE" "$FILES"; do
    [ -f "$f" ] || continue
    # A failed encryption used to leave no .age file, and the copy below skips
    # a file that is not there - so the run "succeeded" with nothing off the box.
    if age --encrypt -r "$BACKUP_AGE_PUBKEY" -o "$f.age" "$f"; then
      rm -f "$f"
    else
      log_fail "age could not encrypt $(basename "$f")" || true
      rm -f "$f.age"; ENCRYPTED=0
    fi
  done
  if [ "$ENCRYPTED" -eq 1 ]; then
    DUMP="$DUMP.age"; BUNDLE="$BUNDLE.age"; [ -z "$FILES" ] || FILES="$FILES.age"
    log_ok "encrypted to the backup public key"
  fi
fi

# ── 4. off the box ──────────────────────────────────────────────────────────
# A remote that is set and not reached fails the run - exit 1, so the nightly
# unit shows failed and `buildprod` stops. A warning in a log is not an alarm.
OFFBOX=ok
if [ -z "${BACKUP_REMOTE:-}" ]; then
  # Warned every night, deliberately. A silent local-only backup is the failure
  # mode this whole script exists to avoid.
  log_warn "BACKUP_REMOTE is not set - this backup is on the SAME DISK as the database"
  log_info "set BACKUP_REMOTE in .env (e.g. s3:my-bucket/${DB_NAME}) and re-run"
elif [ "$ENCRYPTED" -ne 1 ]; then
  log_fail "refusing to copy an unencrypted dump to $BACKUP_REMOTE" "set BACKUP_AGE_PUBKEY and install age" || true
  OFFBOX=failed
elif ! command -v rclone >/dev/null 2>&1; then
  log_fail "rclone is not installed - cannot copy off the box" || true
  OFFBOX=failed
else
  for f in "$DUMP" "$BUNDLE" "$FILES"; do
    [ -f "$f" ] || continue
    rclone copy "$f" "$BACKUP_REMOTE/" --quiet \
      || { log_fail "rclone could not copy $(basename "$f") to $BACKUP_REMOTE" || true; OFFBOX=failed; }
  done
  [ "$OFFBOX" = ok ] && log_ok "copied to $BACKUP_REMOTE"

  # Files in a bucket go to <remote>/files/, object for object and only what is
  # new: they are ciphertext already (each tenant's key, sealed by STORAGE_KEK,
  # which is in the age-encrypted secrets bundle), so age would add nothing but
  # a full re-upload every night. Nothing is deleted there - a file removed in
  # the application stays until the backup bucket's lifecycle expires it.
  if [ -n "$STORAGE_REMOTE" ] && [ "$OFFBOX" = ok ]; then
    case "$LABEL" in
      pre-*) ;;
      *)
        if rclone copy "$STORAGE_REMOTE" "$BACKUP_REMOTE/files" --quiet; then
          log_ok "files copied from $STORAGE_REMOTE to $BACKUP_REMOTE/files"
        else
          log_fail "rclone could not copy the files from $STORAGE_REMOTE" || true
          PARTIAL=1
        fi
        ;;
    esac
  fi
  # The files are the large part; off the box is where they are kept.
  [ "$OFFBOX" = ok ] && [ -n "$FILES" ] && rm -f "$FILES"

  # ── 5. retention, enforced remotely ───────────────────────────────────────
  # 7 daily, 4 weekly, 3 monthly (ADR-0019) - every part of a run together.
  # Applied where the backups live: pruning locally while the bucket grows
  # forever is the usual way this goes wrong. Pre-deploy and manual runs stay.
  # `*-secrets.tar*` is the bundle's name before it carried the run's label.
  # A backup user without delete rights (BACKUP_S3_*) is refused here, quietly:
  # the bucket's lifecycle rule is the retention then.
  rclone delete "$BACKUP_REMOTE/" --min-age 7d --include "*-nightly.*" --include "*-secrets.tar*" --quiet 2>/dev/null || true
  rclone delete "$BACKUP_REMOTE/" --min-age 28d --include "*-weekly.*" --quiet 2>/dev/null || true
  rclone delete "$BACKUP_REMOTE/" --min-age 92d --include "*-monthly.*" --quiet 2>/dev/null || true
fi

# Local copies are a convenience, not the backup. Two days is enough to restore
# a mistake without the disk filling.
find "$LOCAL_DIR" -type f -mtime +2 -delete 2>/dev/null || true

[ "$OFFBOX" = ok ] || die "backup incomplete ($LABEL): the dump is on this disk only"
[ "$PARTIAL" -eq 0 ] || die "backup incomplete ($LABEL): the database is backed up, the files are not"
log_ok "backup complete ($LABEL)"
# What watch.sh reads: the time of the last run that reached the remote whole.
mkdir -p "$ROOT/.ops" && date -u +%s > "$ROOT/.ops/backup.ok"
