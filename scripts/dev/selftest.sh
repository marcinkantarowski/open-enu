#!/usr/bin/env bash
# =============================================================================
#  Phase 0 guardrails - the harness checking itself.
# =============================================================================
#  .ai/platform/PLAN.md's thesis is that every rule which matters is also a check that fails.
#  `make init` and `envgen` are rules: init must rename the app and never the
#  kernel; envgen must never rotate a live secret. Both are one careless edit
#  away from silently doing the opposite, and neither has a test suite yet
#  because there is no application yet. So they get this.
#
#  Runs against a throwaway copy in a temp dir - never touches the checkout.
# =============================================================================
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
. "$HERE/../lib/log.sh"; . "$HERE/../lib/os.sh"
export -f sed_inplace   # the fixtures below run under bash -c

PASS=0; FAIL=0
ok()   { PASS=$((PASS+1)); printf '%s  ✓%s %s\n' "$C_GRN" "$C_RESET" "$1"; }
bad()  { FAIL=$((FAIL+1)); printf '%s  ✗ %s%s\n' "$C_RED$C_BOLD" "$1" "$C_RESET" >&2
         [ $# -gt 1 ] && printf '      expected: %s\n      actual:   %s\n' "$2" "${3:-<empty>}" >&2; return 0; }

# assert_eq <label> <expected> <actual>
assert_eq() { [ "$2" = "$3" ] && ok "$1" || bad "$1" "$2" "$3"; }
assert_contains() { grep -qF "$3" <<<"$2" && ok "$1" || bad "$1" "contains '$3'" "$2"; }

command -v python3 >/dev/null 2>&1 || die "python3 is needed to read the JSON files this script checks"

WORK="$(mktemp -d)"; trap 'rm -rf "$WORK"' EXIT
# For every tar below: on macOS a "deny delete" on a directory of the checkout would
# come along, and the copy could not be removed. Other systems do not know the variable.
export COPYFILE_DISABLE=1
tar --exclude=.git --exclude=vendor --exclude=node_modules --exclude=.idea \
    --exclude='.out' -C "$ROOT" -cf - . | tar -C "$WORK" -xf -
cd "$WORK" || die "cannot enter the throwaway copy"

# Every name the framework defines outside its own source tree: the bundle in
# bundles.php, the route loader type, service tags, container parameters,
# cookies. init once rewrote three of them, because they contained the slug,
# and the renamed application no longer booted - while every assertion below
# about .project.json still passed.
FRAMEWORK_IDS='open_enu[._][a-z]|openEnu\.[a-z]|OpenEnuKernel|OpenEnu\\+Kernel|open-enu/(kernel|ui-kit)'
framework_ids() {
  grep -rhoE --exclude-dir=node_modules --exclude-dir=vendor "$FRAMEWORK_IDS" . 2>/dev/null | sort | uniq -c
}
FRAMEWORK_IDS_BEFORE="$(framework_ids)"

# The platform's own records. init once rewrote them - an ADR came out saying the
# framework "is now AcmeCrm" - and renamed a spec that scripts link to by name.
platform_docs_sum() { find .ai/platform -type f -print0 2>/dev/null | sort -z | xargs -0 cksum | cksum; }
PLATFORM_DOCS_BEFORE="$(platform_docs_sum)"

# j <file> <key>... - a value of a JSON file, empty when it is not there; of an
# object, its keys. With
# python3, as the other scripts here: PHP lives in the containers, and a host
# without it read every value as empty - fifteen checks failed about nothing.
j() { python3 -c '
import json, sys
v = json.load(open(sys.argv[1], encoding="utf-8"))
for k in sys.argv[2:]:
    v = v.get(k, "") if isinstance(v, dict) else ""
print(str(v).lower() if isinstance(v, bool) else " ".join(v) if isinstance(v, dict) else v, end="")' "$@"; }

# ═══════════════════════════════════════════════════════════════════════════
log_step "make init - renames the application"
# ═══════════════════════════════════════════════════════════════════════════
make init NAME=acme-crm DOMAIN=acme.example.com >/dev/null 2>&1 || bad "init exited non-zero"

assert_eq "project slug rewritten"    "acme-crm"         "$(j .project.json slug)"
assert_eq "project name studly-cased" "AcmeCrm"          "$(j .project.json name)"
assert_eq "domain rewritten"          "acme.example.com" "$(j .project.json domain)"
assert_eq "initialized flag flipped"  "true"             "$(j .project.json initialized)"
assert_eq "env PROJECT_SLUG"          "acme-crm"         "$(sed -n 's/^PROJECT_SLUG=//p' .env.example)"
assert_eq "env DOMAIN"                "acme.example.com" "$(sed -n 's/^DOMAIN=//p' .env.example)"
assert_eq "root npm package renamed"  "acme-crm"         "$(j package.json name)"

# ═══════════════════════════════════════════════════════════════════════════
log_step "make init - must NOT rename the kernel (the upgrade path)"
# ═══════════════════════════════════════════════════════════════════════════
# If any of these fail, every project built from this checkout has silently lost
# the ability to pull kernel updates. This is the single most important check
# in Phase 0. See .ai/platform/adr/0016-kernel-packaging.md.
assert_eq "kernel composer package"   "open-enu/kernel"  "$(j backend/kernel/composer.json name)"
assert_eq "app requires the kernel"   "@dev"             "$(j backend/composer.json require open-enu/kernel)"
assert_eq "ui-kit npm package"        "@open-enu/ui-kit" "$(j ui-kit/package.json name)"
assert_contains "kernel PSR-4 prefix"  "$(j backend/kernel/composer.json autoload psr-4)" 'OpenEnu\Kernel\'
assert_eq "Kernel.php namespace"      "namespace OpenEnu\\Kernel;" "$(grep '^namespace' backend/kernel/src/Kernel.php)"
assert_eq "Kernel::NAME constant"     "open-enu/kernel"  "$(sed -n "s/.*NAME = '\([^']*\)'.*/\1/p" backend/kernel/src/Kernel.php | head -1)"
assert_eq "kernel source untouched"   "0" "$(grep -rlF 'acme' backend/kernel/ 2>/dev/null | wc -l | tr -d ' ')"
assert_contains "bundles.php names the kernel bundle" "$(cat backend/config/bundles.php)" 'OpenEnu\Kernel\OpenEnuKernelBundle::class'
assert_contains "routes.yaml uses the kernel's loader" "$(cat backend/config/routes.yaml)" 'type: open_enu_modules'

if [ "$(framework_ids)" = "$FRAMEWORK_IDS_BEFORE" ]; then
  ok "every framework identifier outside the kernel survived"
else
  bad "init rewrote a framework identifier outside the kernel" \
    "identical counts" "$(diff <(echo "$FRAMEWORK_IDS_BEFORE") <(framework_ids) | grep '^[<>]' | head -5 | tr '\n' ' ')"
fi

assert_eq "platform records (.ai/platform) untouched" "$PLATFORM_DOCS_BEFORE" "$(platform_docs_sum)"

# A link into .ai/platform from outside it must still resolve: the target was
# not renamed, so the link text must not be either.
broken=""
while IFS= read -r ref; do
  [ -e "$ref" ] || broken="$broken $ref"
done < <(grep -rhoE --exclude-dir=node_modules --exclude-dir=vendor --exclude-dir=platform \
           '\.ai/platform/[A-Za-z0-9_./-]+\.md' . 2>/dev/null | sort -u)
assert_eq "links into .ai/platform still resolve" "" "$broken"

# ═══════════════════════════════════════════════════════════════════════════
log_step "make init - database identifiers stay SQL-safe"
# ═══════════════════════════════════════════════════════════════════════════
# A dashed slug is legal in a URL and illegal in an unquoted SQL identifier;
# the dash surfaces later in psql one-liners and backup filenames nobody quotes.
assert_eq "DB_NAME underscored" "acme_crm" "$(sed -n 's/^DB_NAME=//p' .env.example)"
assert_eq "DB_USER underscored" "acme_crm" "$(sed -n 's/^DB_USER=//p' .env.example)"
assert_eq "manifest db field"   "acme_crm" "$(j .project.json db)"

# ═══════════════════════════════════════════════════════════════════════════
log_step "make init - idempotent, and the sentinel survives its own rename"
# ═══════════════════════════════════════════════════════════════════════════
out="$(make init NAME=acme-crm DOMAIN=acme.example.com 2>&1)"
assert_contains "second run is a no-op" "$out" "nothing to do"

# The bug this guards: a sentinel built from the string "open-enu" is rewritten
# by the very rename it is meant to detect, inverting its meaning.
out="$(make info 2>&1)"
if grep -q "not initialized yet" <<<"$out"; then
  bad "make info still calls a renamed project uninitialized" "no warning" "warning present"
else
  ok "make info knows the project is initialized"
fi

out="$(make help 2>&1)"
if grep -q "Rename the boilerplate" <<<"$out"; then
  bad "make help still advertises init after renaming" "init hidden" "init listed"
else
  ok "make help hides init after renaming"
fi

# ═══════════════════════════════════════════════════════════════════════════
log_step "envgen - never rotates a live secret"
# ═══════════════════════════════════════════════════════════════════════════
# This is what makes `make buildprod` safe to re-run against a live server:
# regenerating APP_SECRET would invalidate every session, and regenerating
# APP_ENCRYPTION_KEY would make every encrypted column unreadable, permanently.
./scripts/lib/envgen.sh generate >/dev/null 2>&1
before_secret="$(sed -n 's/^APP_SECRET=//p' .env)"
before_enc="$(sed -n 's/^APP_ENCRYPTION_KEY=//p' .env)"
./scripts/lib/envgen.sh generate >/dev/null 2>&1
assert_eq "APP_SECRET preserved"         "$before_secret" "$(sed -n 's/^APP_SECRET=//p' .env)"
assert_eq "APP_ENCRYPTION_KEY preserved" "$before_enc"    "$(sed -n 's/^APP_ENCRYPTION_KEY=//p' .env)"

if [ -n "$before_secret" ] && [ "$before_secret" != "__GENERATE__" ]; then
  ok "secrets were actually generated"
else
  bad "secrets not generated" "random value" "$before_secret"
fi

# ═══════════════════════════════════════════════════════════════════════════
log_step "envgen - surfaces an upstream variable instead of crashing later"
# ═══════════════════════════════════════════════════════════════════════════
echo 'NEW_UPSTREAM_KEY=default' >> .env.example
out="$(./scripts/lib/envgen.sh generate 2>&1)"
assert_contains "new variable reported" "$out" "NEW_UPSTREAM_KEY"
assert_eq "new variable added to .env" "default" "$(sed -n 's/^NEW_UPSTREAM_KEY=//p' .env)"

sed_inplace '/^NEW_UPSTREAM_KEY/d' .env
out="$(./scripts/lib/envgen.sh check 2>&1 || true)"
assert_contains "env-check detects the gap" "$out" "NEW_UPSTREAM_KEY"

# The same variable twice is what a merge leaves behind when two sides add it
# with different values: no conflict, no error, and the last one silently wins.
printf 'APP_STAGE=production\n' >> .env.example
out="$(./scripts/lib/envgen.sh check 2>&1 || true)"
assert_contains "env-check catches a variable declared twice" "$out" "more than once"
assert_contains "env-check names the variable declared twice" "$out" "APP_STAGE"
sed_inplace '$d' .env.example
out="$(./scripts/lib/envgen.sh check 2>&1 || true)"
case "$out" in
  *"more than once"*) bad "env-check is quiet about a file with no duplicates" "no complaint" "$out" ;;
  *) ok "env-check is quiet about a file with no duplicates" ;;
esac

# A project's own variable - the credential of something only IT talks to -
# reaches the backend without the generator being edited, and literally: a `$`
# in a token must arrive as a `$`, not as the expansion of whatever follows it.
sed_inplace '/^NEW_UPSTREAM_KEY/d' .env.example
grep -qxF '# == Project variables ==' .env.example || printf '\n# == Project variables ==\n' >> .env.example
printf '# a third party the product talks to\nSELFTEST_PARTNER_TOKEN=\n' >> .env.example
./scripts/lib/envgen.sh generate >/dev/null 2>&1
sed_inplace 's|^SELFTEST_PARTNER_TOKEN=.*|SELFTEST_PARTNER_TOKEN=abc$HOME#1|' .env
./scripts/lib/envgen.sh generate >/dev/null 2>&1
# shellcheck disable=SC2016 # the dollar sign is the point: it must arrive unexpanded
assert_contains "a project variable reaches the backend literally" \
  "$(cat backend/.env.local)" 'SELFTEST_PARTNER_TOKEN='"'"'abc$HOME#1'"'"
assert_eq "a platform variable above the marker is not passed a second time" "1" \
  "$(grep -c '^APP_SECRET=' backend/.env.local)"
sed_inplace '/SELFTEST_PARTNER_TOKEN/d; /a third party the product talks to/d' .env.example .env

# ═══════════════════════════════════════════════════════════════════════════
log_step "envgen - derived files agree with each other"
# ═══════════════════════════════════════════════════════════════════════════
sed_inplace '/^NEW_UPSTREAM_KEY/d' .env.example
./scripts/lib/envgen.sh generate >/dev/null 2>&1
# APP_URL and MANAGER_URL *are* the CORS allowlist - nelmio_cors names them
# directly, so the origins a browser may call from cannot drift from the URLs
# the apps are served at.
assert_contains "backend CORS names the app origin"     "$(cat backend/.env.local)" "APP_URL=https://app.acme.example.com"
assert_contains "backend CORS names the manager origin" "$(cat backend/.env.local)" "MANAGER_URL=https://manager.acme.example.com"
assert_contains "frontend API base is the API host"  "$(cat frontend/.env)"      "https://api.acme.example.com"
assert_contains "manager shares the API host"        "$(cat manager/.env)"       "https://api.acme.example.com"
assert_contains "backend DSN uses the SQL-safe name" "$(cat backend/.env.local)" "/acme_crm?"
assert_contains "derived files are marked generated" "$(head -1 frontend/.env)"  "GENERATED"

# ═══════════════════════════════════════════════════════════════════════════
log_step "Remote targets - a server's address never comes from this machine's DOMAIN"
# ═══════════════════════════════════════════════════════════════════════════
# .env's DOMAIN is the local stack's. A deploy that fell back to it would
# report - and one day act on - acme.example.com while shipping to staging.
printf 'STAGING_HOST=deploy@stg.test\nSTAGING_DOMAIN=stg.acme.test\n' >> .env
assert_contains "deploystaging goes to STAGING_HOST, with its own domain" \
  "$(make -n deploystaging 2>&1)" '"deploy@stg.test" "stg.acme.test" staging'
assert_contains "a HOST named on the command line does not borrow the stage's domain" \
  "$(make -n deploystaging HOST=deploy@other.test 2>&1)" '"deploy@other.test" "" staging'
sed_inplace '/^STAGING_HOST=deploy@stg.test$/d; /^STAGING_DOMAIN=stg.acme.test$/d' .env

# ═══════════════════════════════════════════════════════════════════════════
log_step "Guardrails actually fail when the rule is broken"
# ═══════════════════════════════════════════════════════════════════════════
# The whole premise of this repository is that every rule which matters is also
# a check that fails. A check that has never been SEEN to fail is not evidence
# of anything - Phase 1 shipped a smoke test that reported a dead API as healthy
# for exactly that reason. So each guardrail is broken on purpose here, and must
# report it.
#
# The PHPStan architecture rules are proved separately and more precisely, by
# RuleTestCase in kernel/tests/PHPStan/ - run by `make test-kernel`.

# Everything a fixture below is allowed to vandalise. Snapshotted before each
# check and restored after, so one broken fixture cannot leak into the next
# check and fail it for the wrong reason - which is exactly what happened the
# first time a compose-file fixture was added here.
RESTORABLE=(backend/src/Module manager/app/modules backend/composer.json backend/composer.lock backend/phpunit.dist.xml AGENTS.md docker/compose.dev.yml docker/compose.prod.yml docker/compose.staging.yml docker/compose.staging-images.yml docker/compose.replication.yml docker/project docker/node scripts/dev scripts/lib ui-kit/app .ai .project.json landing/content)

# fails_when <label> <check-script> <break-command>
fails_when() {
  local label="$1" check="$2" breakage="$3"
  local snapshot; snapshot="$(mktemp -d)"

  local path
  for path in "${RESTORABLE[@]}"; do
    mkdir -p "$snapshot/$(dirname "$path")"
    cp -R "$WORK/$path" "$snapshot/$path" 2>/dev/null || true
  done

  bash -c "$breakage" >/dev/null 2>&1

  # A fixture that changed nothing proves nothing, and the verdict below would
  # blame the guardrail for it: a `sed` naming redis:7.4-alpine stopped matching
  # the day Dependabot moved the tag, and a working check was reported broken.
  local changed=0
  for path in "${RESTORABLE[@]}"; do
    [ -e "$snapshot/$path" ] || [ -e "$WORK/$path" ] || continue
    diff -rq "$snapshot/$path" "$WORK/$path" >/dev/null 2>&1 || { changed=1; break; }
  done

  if [ "$changed" -eq 0 ]; then
    bad "$label" "the fixture to break something" "it changed nothing - the fixture is stale, not the guardrail"
  elif "$check" >/dev/null 2>&1; then
    bad "$label" "the check to FAIL" "it passed - the guardrail does not work"
  else
    ok "$label"
  fi

  for path in "${RESTORABLE[@]}"; do
    rm -rf "${WORK:?}/$path"
    cp -R "$snapshot/$path" "$WORK/$path" 2>/dev/null || true
  done
  rm -rf "$snapshot"
}

# A module needs something to break, and the copy under test may have none.
# A module needs something to break, and this deliberately uses a THROWAWAY
# one rather than Example: the fixtures below corrupt it on purpose, and a
# half-broken copy of the reference module is the last thing a reader should
# stumble into if a run is interrupted.
NAME=Scratch "$WORK/scripts/dev/module.sh" >/dev/null 2>&1

fails_when "module-check catches a missing MODULE.md" \
  "$WORK/scripts/dev/check-modules.sh" \
  "rm -f '$WORK/backend/src/Module/Scratch/MODULE.md'"

fails_when "module-check catches a name/directory mismatch" \
  "$WORK/scripts/dev/check-modules.sh" \
  "sed_inplace 's/^name: Scratch/name: Renamed/' '$WORK/backend/src/Module/Scratch/module.yaml'"

fails_when "module-check catches an invented directory" \
  "$WORK/scripts/dev/check-modules.sh" \
  "mkdir -p '$WORK/backend/src/Module/Scratch/Helpers'"

fails_when "module-check catches a module missing from the Task Router" \
  "$WORK/scripts/dev/check-modules.sh" \
  "sed_inplace '/backend\/src\/Module\/Scratch\/MODULE.md/d' '$WORK/AGENTS.md'"

fails_when "i18n-check catches a key present in one locale only" \
  "$WORK/scripts/dev/check-i18n.sh" \
  "printf '{\"scratch.title\":\"Scratch\",\"scratch.only_en\":\"x\"}' > '$WORK/backend/src/Module/Scratch/i18n/messages.en.json'"

fails_when "i18n-check catches a declared permission with no label for the roles screen" \
  "$WORK/scripts/dev/check-i18n.sh" \
  "sed_inplace \"s/^return \\[/return ['scratch.export',/\" '$WORK/backend/src/Module/Scratch/Acl/permissions.php'"

fails_when "module-check catches a clock task the scheduler would silently never run" \
  "$WORK/scripts/dev/check-modules.sh" \
  "printf 'hourly app:scratch:run\n' > '$WORK/backend/src/Module/Scratch/clock'"

# An operator layer is the third place a module keeps strings, and the newest:
# a check that covered backend/ and frontend/ and forgot manager/ would let an
# operator's screen ship half-translated.
if NAME=Scratch "$WORK/scripts/dev/manager-module.sh" >/dev/null 2>&1 \
   && [ -f "$WORK/manager/app/modules/scratch/nuxt.config.ts" ] \
   && [ -f "$WORK/manager/app/modules/scratch/navigation.ts" ]; then
  ok "make manager-module gives an existing module an operator layer"
else
  bad "make manager-module gives an existing module an operator layer" "a layer under manager/app/modules/scratch" "none"
fi

if NAME=Nowhere "$WORK/scripts/dev/manager-module.sh" >/dev/null 2>&1; then
  bad "make manager-module refuses a module that does not exist" "a refusal" "it created one"
else
  ok "make manager-module refuses a module that does not exist"
fi

fails_when "i18n-check catches a key present in one locale only, in an operator layer" \
  "$WORK/scripts/dev/check-i18n.sh" \
  "printf '{\"scratch.title\":\"Scratch\",\"scratch.only_en\":\"x\"}' > '$WORK/manager/app/modules/scratch/i18n/locales/en.json'"

# check-i18n deliberately skips a directory whose base catalogue is absent, so a
# WRONGLY-NAMED file is invisible to it. That gap is covered by check-modules,
# which requires the Symfony name - assert the division of labour holds, or a
# renamed catalogue would pass both checks while translating nothing.
fails_when "module-check catches a mis-named catalogue that i18n-check cannot see" \
  "$WORK/scripts/dev/check-modules.sh" \
  "mv '$WORK/backend/src/Module/Scratch/i18n/messages.en.json' '$WORK/backend/src/Module/Scratch/i18n/en.json'"

fails_when "docs-check catches a link to a file that does not exist" \
  "$WORK/scripts/dev/check-docs.sh" \
  "printf '\n[gone](./does-not-exist.md)\n' >> '$WORK/backend/src/Module/Scratch/MODULE.md'"

fails_when "docs-check catches an undocumented public contract" \
  "$WORK/scripts/dev/check-docs.sh" \
  "printf '<?php\nnamespace App\\\\Module\\\\Scratch\\\\Contract;\ninterface SecretReaderInterface {}\n' > '$WORK/backend/src/Module/Scratch/Contract/SecretReaderInterface.php'"

# ADR-0023: .ai/platform/ is the platform's, everything else under .ai/ is the
# project's. The copy under test has been through `init`, so it is a project.
scratch_specs="$(find "$WORK/.ai/specs" "$WORK/.ai/platform/specs" -name '*-scratch.md' 2>/dev/null)"
case "$scratch_specs" in
  "$WORK/.ai/specs/"*) ok "make module writes a project's spec to .ai/specs/" ;;
  *) bad "make module writes a project's spec to .ai/specs/" "a *-scratch.md stub there" "$scratch_specs" ;;
esac

fails_when "docs-check catches a project record missing from its index" \
  "$WORK/scripts/dev/check-docs.sh" \
  "printf '# Stray\n' > '$WORK/.ai/lessons/stray.md'"

fails_when "docs-check catches a project record in the platform's repository" \
  "$WORK/scripts/dev/check-docs.sh" \
  "sed_inplace 's/\"initialized\": true/\"initialized\": false/' '$WORK/.project.json'"

fails_when "seo-check catches a page with no usable description" \
  "$WORK/scripts/dev/check-landing-seo.sh" \
  "sed_inplace 's/^description: .*/description: Too short./' '$WORK/landing/content/en/contact.md'"

fails_when "seo-check catches a second h1 in a page body" \
  "$WORK/scripts/dev/check-landing-seo.sh" \
  "printf '\\n# Another title\\n' >> '$WORK/landing/content/pl/privacy.md'"

# "First match only" is awk here, not sed's 0,/re/ address: that address is a GNU
# extension, and BSD sed on macOS rejects it - the fixture then changes nothing.
fails_when "symfony-check catches a component on the next major" \
  "$WORK/scripts/dev/check-symfony-line.sh" \
  "awk '/\"name\": \"symfony\/var-exporter\"/ && !f {f=1; print; next} f && !d {sub(/v7\.4\.[0-9]*/, \"v8.0.16\"); d=1} {print}' '$WORK/backend/composer.lock' > '$WORK/lock.tmp' && mv '$WORK/lock.tmp' '$WORK/backend/composer.lock'"

fails_when "symfony-check catches a component with no conflict fence" \
  "$WORK/scripts/dev/check-symfony-line.sh" \
  "sed_inplace '/\"symfony\/var-exporter\": \">=8.0\",/d' '$WORK/backend/composer.json'"

fails_when "test-order-check catches a test order that puts the last failures first" \
  "$WORK/scripts/dev/check-test-order.sh" \
  "sed_inplace 's/executionOrder=\"depends\"/executionOrder=\"depends,defects\"/' '$WORK/backend/phpunit.dist.xml'"

fails_when "net-check catches a preflight that calls an empty server firewalled" \
  "$WORK/scripts/dev/check-net.sh" \
  "sed_inplace 's/echo refused/echo filtered/' '$WORK/scripts/lib/net.sh'"

fails_when "net-check catches a zone lookup that stops at the staging name" \
  "$WORK/scripts/dev/check-net.sh" \
  "sed_inplace 's/name=\"\${name#\*.}\"/return 1/' '$WORK/scripts/lib/net.sh'"

# Both resolvers are broken at once: Linux takes the getent branch and macOS
# the dscacheutil one, and a mutation only one host executes proves nothing on
# the other.
fails_when "net-check catches a server address that is not IPv4" \
  "$WORK/scripts/dev/check-net.sh" \
  "sed_inplace 's/getent ahostsv4/getent hosts/; s|/^ip_address:/|/address:/|' '$WORK/scripts/lib/net.sh'"

fails_when "net-check catches a host key read from the keyscan banner" \
  "$WORK/scripts/dev/check-net.sh" \
  "sed_inplace \"s/grep -m1 -E '\\^\\[\\^ #\\]+ (ssh-|ecdsa-)'/head -1/\" '$WORK/scripts/lib/net.sh'"

fails_when "tokens-check catches a raw palette colour" \
  "$WORK/scripts/dev/check-tokens.sh" \
  "sed_inplace 's/bg-surface shadow-card/bg-slate-50 shadow-card/' '$WORK/ui-kit/app/components/ui/Card.vue'"

fails_when "tokens-check catches a token the platform removed" \
  "$WORK/scripts/dev/check-tokens.sh" \
  "sed_inplace 's/bg-surface shadow-card/bg-surface-muted shadow-card/' '$WORK/ui-kit/app/components/ui/Card.vue'"

fails_when "tokens-check catches a link styled with active-class" \
  "$WORK/scripts/dev/check-tokens.sh" \
  "printf '<template><NuxtLink to=\"/\" active-class=\"text-accent-700\">x</NuxtLink></template>\\n' > '$WORK/ui-kit/app/components/SelftestLink.vue'"

# The character is built from bytes here too, or this file would fail the check
# it is proving.
fails_when "i18n-check catches a gendered Polish string" \
  "$WORK/scripts/dev/check-i18n.sh" \
  "sed_inplace 's|nie pochodzi od Ciebie|nie Ty prosiłeś|' '$WORK/backend/src/Module/Identity/i18n/messages.pl.json'"

fails_when "system-dialogs-check catches the browser's confirm()" \
  "$WORK/scripts/dev/check-system-dialogs.sh" \
  "printf '<script setup lang=\"ts\">\\nif (!confirm(\"Sure?\")) throw new Error()\\n</script>\\n' > '$WORK/ui-kit/app/components/SelftestConfirm.vue'"

fails_when "typography-check catches a long dash" \
  "$WORK/scripts/dev/check-typography.sh" \
  "printf 'one \\342\\200\\224 two\\n' >> '$WORK/AGENTS.md'"

fails_when "prod-check catches a published database port" \
  "$WORK/scripts/dev/check-prod-compose.sh" \
  "sed_inplace 's|^  postgres:|  postgres:\\n    ports: [\"5432:5432\"]|' '$WORK/docker/compose.prod.yml'"

fails_when "prod-check catches a landing that cannot write its content database" \
  "$WORK/scripts/dev/check-prod-compose.sh" \
  "sed_inplace '/chown node:node/d' '$WORK/docker/node/Dockerfile'"

fails_when "prod-check catches a replica port bound past the loopback" \
  "$WORK/scripts/dev/check-prod-compose.sh" \
  "sed_inplace 's|127.0.0.1:5432:5432|5432:5432|' '$WORK/docker/compose.replication.yml'"

fails_when "prod-check catches a production cache kept on a volume" \
  "$WORK/scripts/dev/check-prod-compose.sh" \
  "sed_inplace 's|      - storage:/app/var/storage|      - cache:/app/var|' '$WORK/docker/compose.prod.yml' && printf '  cache:\\n' >> '$WORK/docker/compose.prod.yml'"

fails_when "prod-check catches a Postgres tag that does not name its Debian" \
  "$WORK/scripts/dev/check-prod-compose.sh" \
  "sed_inplace -E 's|(image: pgvector/pgvector:pg[0-9]+)-[a-z]+|\\1|' '$WORK/docker/compose.prod.yml' '$WORK/docker/compose.dev.yml'"

fails_when "prod-check catches Redis on another version in dev than in production" \
  "$WORK/scripts/dev/check-prod-compose.sh" \
  "sed_inplace -E 's|image: redis:[^[:space:]]+|image: redis:8.0-alpine|' '$WORK/docker/compose.dev.yml'"

# Whatever tag is pinned today: Dependabot moves it, and a fixture that names
# the version stops matching on the next bump.
fails_when "prod-check catches an unpinned image" \
  "$WORK/scripts/dev/check-prod-compose.sh" \
  "sed_inplace -E 's|image: redis:[^[:space:]]+|image: redis:latest|' '$WORK/docker/compose.prod.yml'"

fails_when "prod-check catches a router with no certificate resolver" \
  "$WORK/scripts/dev/check-prod-compose.sh" \
  "awk '!d && /tls.certresolver=letsencrypt/ {d=1; next} {print}' '$WORK/docker/compose.prod.yml' > '$WORK/prod.tmp' && mv '$WORK/prod.tmp' '$WORK/docker/compose.prod.yml'"

fails_when "prod-check catches a production router outside the rate limit" \
  "$WORK/scripts/dev/check-prod-compose.sh" \
  "sed_inplace '/-api.middlewares=rate-limit@file/d' '$WORK/docker/compose.prod.yml'"

fails_when "prod-check catches a staging stack that publishes the database port" \
  "$WORK/scripts/dev/check-prod-compose.sh" \
  "sed_inplace '/ports: !reset \\[\\]/d' '$WORK/docker/compose.staging.yml'"

fails_when "prod-check catches a staging router outside the allowlist" \
  "$WORK/scripts/dev/check-prod-compose.sh" \
  "sed_inplace '/routers.\\\${STACK}-api.middlewares/d' '$WORK/docker/compose.staging.yml'"

fails_when "prod-check catches an image-staging router outside the allowlist" \
  "$WORK/scripts/dev/check-prod-compose.sh" \
  "sed_inplace '/routers.\\\${STACK}-api.middlewares/d' '$WORK/docker/compose.staging-images.yml'"

fails_when "prod-check catches an image staging that would send real mail" \
  "$WORK/scripts/dev/check-prod-compose.sh" \
  "awk '/^  mailpit:/ {skip=1; next} skip && /^  [a-z]/ {skip=0} !skip' '$WORK/docker/compose.staging-images.yml' > '$WORK/si.tmp' && mv '$WORK/si.tmp' '$WORK/docker/compose.staging-images.yml'"

# A project's own files (docker/project/) ride along with the platform's, so
# their routers answer to the same rules - or a project route is the one that
# reaches production with the wrong certificate, or staging without a guard.
fails_when "prod-check holds a project's production router to a certificate resolver" \
  "$WORK/scripts/dev/check-prod-compose.sh" \
  "mkdir -p '$WORK/docker/project' && printf 'services:\\n  api:\\n    labels:\\n      - traefik.http.routers.selftest-extra.rule=Host(\\x60extra.test\\x60)\\n' > '$WORK/docker/project/compose.prod.yml'"

# The edge's redirect to HTTPS sits below every router, so a router that names
# no entrypoint answers over plain HTTP; one on `web` with TLS is a mix-up.
fails_when "prod-check catches a router that names no entrypoint" \
  "$WORK/scripts/dev/check-prod-compose.sh" \
  "sed_inplace '/-api.entrypoints=websecure/d' '$WORK/docker/compose.prod.yml'"

fails_when "prod-check catches a plain-HTTP router with TLS settings" \
  "$WORK/scripts/dev/check-prod-compose.sh" \
  "sed_inplace 's/-api.entrypoints=websecure/-api.entrypoints=web/' '$WORK/docker/compose.prod.yml'"

fails_when "prod-check holds a project's staging router to the allowlist" \
  "$WORK/scripts/dev/check-prod-compose.sh" \
  "mkdir -p '$WORK/docker/project' && printf 'services:\\n  api:\\n    labels:\\n      - traefik.http.routers.selftest-extra.rule=Host(\\x60extra.test\\x60)\\n' > '$WORK/docker/project/compose.dev.yml'"

fails_when "prod-check catches a script that drops the staging override" \
  "$WORK/scripts/dev/check-prod-compose.sh" \
  "printf '#!/usr/bin/env bash\\ndocker compose -f docker/compose.dev.yml up -d\\n' > '$WORK/scripts/dev/rogue-fixture.sh'"

fails_when "prod-check catches a development worker that will not see code changes" \
  "$WORK/scripts/dev/check-prod-compose.sh" \
  "sed_inplace 's|command: sh /worker-dev.sh jobs|command: php bin/console messenger:consume jobs|' '$WORK/docker/compose.dev.yml'"

fails_when "shell-check catches a broken script" \
  "$WORK/scripts/dev/check-shell.sh" \
  "printf '#!/usr/bin/env bash\\ncd \$1\\n' > '$WORK/scripts/dev/broken-fixture.sh'"

# The flag is glued to the newline escape on purpose: this file is scanned by
# the very check it is proving, and "nsed" is not "sed".
fails_when "shell-check catches a bare in-place sed" \
  "$WORK/scripts/dev/check-shell.sh" \
  "printf '#!/usr/bin/env bash\\nsed -i s/a/b/ \"\$1\"\\n' > '$WORK/scripts/dev/sed-fixture.sh'"

fails_when "shell-check catches a bare timeout" \
  "$WORK/scripts/dev/check-shell.sh" \
  "printf '#!/usr/bin/env bash\\ntimeout 1 true\\n' > '$WORK/scripts/dev/timeout-fixture.sh'"

fails_when "shell-check catches a non-atomic write the edge watches" \
  "$WORK/scripts/dev/check-shell.sh" \
  "printf 'install -m 644 x \"\$EDGE_HOME/dynamic/x.yml\"\\n' >> '$WORK/scripts/dev/edge.sh'"


fails_when "agents-budget catches an oversized MODULE.md" \
  "$WORK/scripts/dev/agents-budget.sh" \
  "head -c 9000 /dev/zero | tr '\\0' 'x' >> '$WORK/backend/src/Module/Scratch/MODULE.md'"

# And the clean tree must still pass - a check that fails on everything is no
# more useful than one that fails on nothing.
for c in check-modules check-docs check-i18n check-typography check-system-dialogs check-landing-seo check-symfony-line check-test-order agents-budget check-prod-compose; do
  if "$WORK/scripts/dev/$c.sh" >/dev/null 2>&1; then
    ok "$c passes on a clean tree"
  else
    bad "$c fails on a clean tree" "pass" "fail"
    "$WORK/scripts/dev/$c.sh" 2>&1 | sed 's/^/      /' >&2
  fi
done

# ═══════════════════════════════════════════════════════════════════════════
log_step "make platform-update - a project follows the platform it was made from"
# ═══════════════════════════════════════════════════════════════════════════
# Two real repositories, built from this checkout: a platform, and a project
# cloned from it and renamed. The platform then moves on, and the project has to
# follow - with the project's spelling, without touching the kernel's, and
# without overwriting what the project changed itself.
UPD="$(mktemp -d)"
# No automatic gc in these throwaway repositories, for this script and every git
# it starts (make platform-update included): a commit of a few thousand loose
# objects starts `gc --auto` in the background, which packs and deletes them
# while the next `git clone` is still copying - "unable to read tree".
export GIT_CONFIG_COUNT=2 GIT_CONFIG_KEY_0=gc.auto GIT_CONFIG_VALUE_0=0 GIT_CONFIG_KEY_1=maintenance.auto GIT_CONFIG_VALUE_1=false
GT=(git -c user.name=selftest -c user.email=selftest@localhost -c commit.gpgsign=false -c init.defaultBranch=main)
PLAT_DOMAIN="$(sed -n 's/.*"domain"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$ROOT/.project.json" | head -1)"

mkdir "$UPD/platform"
tar --exclude=.git --exclude=vendor --exclude=node_modules --exclude=.idea --exclude='.out' --exclude=.env \
    -C "$ROOT" -cf - . | tar -C "$UPD/platform" -xf -
# The platform side is, by definition, not a project yet.
sed_inplace 's/"initialized"[[:space:]]*:[[:space:]]*true/"initialized": false/' "$UPD/platform/.project.json"
sed_inplace '/"platform_ref"/d; /"platform_source"/d' "$UPD/platform/.project.json"
sed_inplace 's/"db": \("[^"]*"\),$/"db": \1/' "$UPD/platform/.project.json"
"${GT[@]}" -C "$UPD/platform" init -q
"${GT[@]}" -C "$UPD/platform" add -A -f . >/dev/null
"${GT[@]}" -C "$UPD/platform" commit -q -m "platform, as cloned"
upd_base="$("${GT[@]}" -C "$UPD/platform" rev-parse HEAD)"

"${GT[@]}" clone -q "$UPD/platform" "$UPD/project"
( cd "$UPD/project" && make init NAME=upd-shop DOMAIN=shop.example.com >/dev/null 2>&1 )
assert_eq "init records the platform commit it started from" "$upd_base" "$(j "$UPD/project/.project.json" platform_ref)"
assert_eq "init records where the platform is"                "$UPD/platform" "$(j "$UPD/project/.project.json" platform_source)"
echo 'the project owns this line' >> "$UPD/project/README.md"
"${GT[@]}" -C "$UPD/project" add -A -f . >/dev/null
"${GT[@]}" -C "$UPD/project" commit -q -m "the project, renamed"

# The platform moves on: a new file that names its own domain, a platform doc,
# and the kernel.
printf '# served at app.%s\n' "$PLAT_DOMAIN" > "$UPD/platform/scripts/dev/update-probe.sh"
echo 'A line the platform added.' >> "$UPD/platform/.ai/platform/docs/README.md"
printf '\n// update probe\n' >> "$UPD/platform/backend/kernel/src/Kernel.php"
"${GT[@]}" -C "$UPD/platform" add -A -f . >/dev/null
"${GT[@]}" -C "$UPD/platform" commit -q -m "the platform moves on"
upd_next="$("${GT[@]}" -C "$UPD/platform" rev-parse HEAD)"

if out="$(cd "$UPD/project" && make platform-update 2>&1)"; then ok "the update applies cleanly"; else bad "the update applies cleanly" "exit 0" "$out"; fi
assert_eq "a new platform file arrives in the project's spelling" "# served at app.shop.example.com" "$(cat "$UPD/project/scripts/dev/update-probe.sh" 2>/dev/null)"
assert_contains "a platform doc is updated" "$(tail -1 "$UPD/project/.ai/platform/docs/README.md")" "A line the platform added."
assert_contains "the kernel is updated" "$(tail -1 "$UPD/project/backend/kernel/src/Kernel.php")" "update probe"
assert_eq "the kernel keeps its own name"    "open-enu/kernel" "$(j "$UPD/project/backend/kernel/composer.json" name)"
assert_eq "the project keeps its own change" "the project owns this line" "$(tail -1 "$UPD/project/README.md")"
assert_eq "the new platform commit is recorded" "$upd_next" "$(j "$UPD/project/.project.json" platform_ref)"
assert_eq "nothing is committed for the user" "the project, renamed" "$("${GT[@]}" -C "$UPD/project" log -1 --format=%s)"
"${GT[@]}" -C "$UPD/project" commit -q -m "platform update"

# Both sides change the same line: the update must stop and say where, not pick.
sed_inplace '1s/.*/# changed by the platform/' "$UPD/platform/README.md"
"${GT[@]}" -C "$UPD/platform" commit -q -am "the platform edits a line"
sed_inplace '1s/.*/# changed by the project/' "$UPD/project/README.md"
"${GT[@]}" -C "$UPD/project" commit -q -am "the project edits the same line"
if out="$(cd "$UPD/project" && make platform-update 2>&1)"; then
  bad "a change on both sides is reported as a conflict" "non-zero exit" "exit 0"
else
  assert_contains "a change on both sides is reported as a conflict" "$out" "README.md"
fi
assert_contains "the conflict is marked in the file" "$(cat "$UPD/project/README.md")" "<<<<<<<"

# A dirty tree is refused: the update has to be the only thing in the diff.
"${GT[@]}" -C "$UPD/project" reset -q --hard
echo dirty >> "$UPD/project/README.md"
if out="$(cd "$UPD/project" && make platform-update 2>&1)"; then
  bad "an update over uncommitted work is refused" "non-zero exit" "exit 0"
else
  assert_contains "an update over uncommitted work is refused" "$out" "uncommitted"
fi

# The base's own init cannot run on this host - a platform from before a
# portability fix, rendered on the host that needed it. The target's init
# renames it instead, and the run says so.
"${GT[@]}" -C "$UPD/project" reset -q --hard
printf '#!/usr/bin/env bash\nexit 7\n' > "$UPD/platform/scripts/dev/init.sh"
"${GT[@]}" -C "$UPD/platform" commit -q -am "the platform breaks its init"
upd_broken="$("${GT[@]}" -C "$UPD/platform" rev-parse HEAD)"
"${GT[@]}" -C "$UPD/platform" checkout -q "$upd_next" -- scripts/dev/init.sh
"${GT[@]}" -C "$UPD/platform" commit -q -am "the platform repairs its init"
upd_repaired="$("${GT[@]}" -C "$UPD/platform" rev-parse HEAD)"
if out="$(cd "$UPD/project" && make platform-update BASE="$upd_broken" 2>&1)"; then
  ok "a base whose own init cannot run is rendered with the target's"
  assert_contains "the fallback is reported"      "$out" "target's init"
  assert_eq "the repaired commit is recorded" "$upd_repaired" "$(j "$UPD/project/.project.json" platform_ref)"
else
  bad "a base whose own init cannot run is rendered with the target's" "exit 0" "$out"
fi
rm -rf "$UPD"

# ═══════════════════════════════════════════════════════════════════════════
echo
if [ "$FAIL" -eq 0 ]; then
  log_ok "$PASS checks passed"
  exit 0
fi
log_fail "$FAIL of $((PASS+FAIL)) checks failed"
exit 1
