#!/usr/bin/env bash
# =============================================================================
#  Staging follows a branch: what is merged is what staging runs, within two
#  minutes. Runs ON the staging server from <stack>-follow.timer.
# =============================================================================
#  STAGING_FOLLOW=<branch> in the staging .env turns it on; empty, it does
#  nothing. It polls instead of being pushed to: GitHub never holds a key to
#  the server, and the server needs nothing it does not already have - its
#  deploy key can fetch.
#
#  It moves only a checkout that is plainly following: on that branch, clean,
#  and behind origin by commits it does not contradict. Anything else is a
#  person at work - work vibe coded on the server, a rollback (which detaches
#  HEAD on purpose) - and it waits, saying why, until `make deploystaging`
#  puts the checkout back on the branch.
#
#  No CI gate here: a red commit reaches staging, which is what staging is for.
#  Production has its gate in `make promote`. A release that fails its health
#  check is reported to ALERT_WEBHOOK_URL.
#
#  Usage: follow.sh
# =============================================================================
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
. "$HERE/../lib/log.sh"; . "$HERE/../lib/alert.sh"
cd "$ROOT" || die "cannot enter $ROOT"

env_value() { sed -n "s/^$1=//p" .env 2>/dev/null | head -1; }
BRANCH="$(env_value STAGING_FOLLOW)"
[ -n "$BRANCH" ] || exit 0
[ "$(env_value APP_STAGE)" = staging ] || die "follow.sh runs on staging only - production moves by make promote"
STACK="$(env_value STACK)"; ALERT_WEBHOOK_URL="$(env_value ALERT_WEBHOOK_URL)"
export STACK ALERT_WEBHOOK_URL

wait_because() { log_skip "not following $BRANCH: $1"; exit 0; }

[ "$(git symbolic-ref --quiet --short HEAD 2>/dev/null)" = "$BRANCH" ] \
  || wait_because "HEAD is not on $BRANCH (a rollback, or work in progress) - make deploystaging resumes it"
[ -z "$(git status --porcelain --untracked-files=no)" ] || wait_because "uncommitted changes"

git fetch --quiet origin "$BRANCH" || die "cannot fetch origin/$BRANCH" "check the deploy key: make deploy-key … STAGE=staging"
BEFORE="$(git rev-parse HEAD)"
TARGET="$(git rev-parse "origin/$BRANCH")"
[ "$BEFORE" != "$TARGET" ] || exit 0
git merge-base --is-ancestor HEAD "$TARGET" || wait_because "staging has commits origin/$BRANCH lacks - push them (make promote) or reset"

log_step "Following $BRANCH: $(git rev-parse --short HEAD) → $(git rev-parse --short "$TARGET")"
git merge --quiet --ff-only "$TARGET" || die "fast-forward failed"
if bash "$ROOT/scripts/remote/release.sh" "$BEFORE"; then
  exit 0
fi
alert "staging did not come up on $(git rev-parse --short HEAD) ($(git log -1 --format=%s | cut -c1-80)) - journalctl -u $STACK-follow; roll back: make rollback HOST=…" || true
exit 1
