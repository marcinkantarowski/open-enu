#!/usr/bin/env bash
# =============================================================================
#  Back to the release before this one. Runs ON the server, in the stack's
#  checkout; `make rollback HOST=…` calls it over ssh.
# =============================================================================
#  release.sh writes one line to .ops/releases.log for every release that
#  passed its health check. The target is the newest line whose commit differs
#  from the one running now - so a rollback is always to something that was
#  live and healthy, never to a guess. TO=<commit> overrides it.
#
#  Code only. Migrations are not reversed: a release that added one leaves the
#  schema where it is, and the older code runs against it. The platform's
#  migrations add rather than rename for this reason. When the newer schema is
#  what broke, the way back is the pre-deploy dump (make restore) - this script
#  names the migrations it is stepping over so that choice is made knowingly.
#
#  The whole script is one function, called on the last line: bash has parsed
#  all of it before the checkout below replaces this very file.
#
#  Usage: rollback.sh [--dry-run]     TO=<commit> to choose the target
# =============================================================================
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
. "$HERE/../lib/log.sh"

main() {
  cd "$ROOT" || die "cannot enter $ROOT"
  local log="$ROOT/.ops/releases.log" now target dry="${1:-}"
  now="$(git rev-parse HEAD)" || die "$ROOT is not a git checkout"

  if [ -n "${TO:-}" ]; then
    target="$(git rev-parse --verify --quiet "${TO}^{commit}")" || die "$TO is not a commit here" "git fetch first, or name one from: tail $log"
  else
    [ -s "$log" ] || die "no release has been recorded on this server yet" \
      "releases are recorded from the first one after this script arrived; name a commit: TO=<commit>"
    target="$(awk -v now="$now" '$2 != now { t = $2 } END { print t }' "$log")"
    [ -n "$target" ] || die "every recorded release is the commit running now ($(git rev-parse --short HEAD))" \
      "name an older one: TO=<commit>"
  fi
  [ "$target" != "$now" ] || die "$(git rev-parse --short "$target") is already running"

  log_step "Rollback $(git rev-parse --short HEAD) → $(git rev-parse --short "$target") ($(git log -1 --format='%cs %s' "$target" | cut -c1-60))"

  local stepped
  stepped="$(git diff --name-only --diff-filter=A "$target" "$now" -- '*/Migrations/*.php' 2>/dev/null)"
  if [ -n "$stepped" ]; then
    log_warn "$(wc -l <<<"$stepped" | tr -d ' ') migration(s) stay applied - the schema does not go back with the code:"
    sed 's/^/      /' <<<"$stepped" >&2
    log_info "if the schema itself is the problem: make restore HOST=… FILE=<the pre-deploy dump in $ROOT/backups>"
  fi

  # Each PostgreSQL major has a volume of its own (scripts/dev/pg-upgrade.sh).
  # Going back over the move goes back to the old volume, with the old rows.
  if git grep -q 'pgdata18:/' "$now" -- docker/compose.prod.yml && ! git grep -q 'pgdata18:/' "$target" -- docker/compose.prod.yml; then
    log_warn "$(git rev-parse --short "$target") runs the older PostgreSQL: the database goes back to the day it was moved"
    log_info "everything written since then stays in the new volume and is NOT visible after this rollback"
  fi

  if [ -n "$(git status --porcelain --untracked-files=no)" ]; then
    die "the checkout has uncommitted changes - refusing to roll back over them"
  fi
  [ "$dry" = --dry-run ] && { log_ok "dry run - nothing changed"; exit 0; }

  git -c advice.detachedHead=false checkout --quiet --detach "$target" || die "could not check out $target"
  log_info "back to the branch later: make deploystaging / make promote (they move it forward again)"
  exec bash "$ROOT/scripts/remote/release.sh" "$now"
}

main "$@"
