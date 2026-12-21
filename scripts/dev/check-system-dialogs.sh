#!/usr/bin/env bash
# =============================================================================
#  System dialogs - no confirm(), alert() or prompt() of the browser.
# =============================================================================
#  The browser's own box speaks the browser's language, ignores the theme,
#  cannot say what an action does beyond one line, and blocks every script on
#  the page - a browser test or an automating agent included, which then waits
#  for nobody. Ask in a <UiDialog> with "Cancel" and the action, as the
#  webhooks screen does when deactivating an endpoint.
# =============================================================================
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
. "$HERE/../lib/log.sh"

log_step "System dialogs - <UiDialog>, never the browser's confirm()"

if [ ! -f "$ROOT/ui-kit/app/components/ui/Dialog.vue" ]; then
  log_fail "ui-kit/app/components/ui/Dialog.vue is gone - the check has nothing to point to"
  exit 1
fi
dirs=()
for d in frontend/app manager/app ui-kit/app landing/app; do
  [ -d "$ROOT/$d" ] && dirs+=("$d")
done

# A call - not a method (`.confirm(`), a function of one's own
# (`function confirm(`) nor a comment.
hits="$(cd "$ROOT" && grep -rnE "(^|[^.A-Za-z0-9_\$])(window\.)?(confirm|alert|prompt)\(" \
    --include='*.vue' --include='*.ts' --exclude-dir=node_modules --exclude-dir=.nuxt --exclude-dir=.output "${dirs[@]}")"
status=$?

# grep: 0 = found, 1 = clean, anything else = it could not look.
if [ "$status" -gt 1 ]; then
  log_fail "could not search the apps (grep exited $status)"
  exit 1
fi
hits="$(grep -vE "function (confirm|alert|prompt)\(" <<<"$hits" | grep -vE "^[^:]+:[0-9]+:[[:space:]]*(//|\*|/\*)" || true)"
if [ -n "$hits" ]; then
  while IFS= read -r h; do
    log_fail "${h%%:*}:$(cut -d: -f2 <<<"$h"): the browser's own dialog" \
      "ask in a <UiDialog> - frontend/app/modules/webhook/pages/settings/webhooks.vue, deactivating"
  done <<<"$hits"
  exit 1
fi
log_ok "no confirm(), alert() or prompt() in the apps"
