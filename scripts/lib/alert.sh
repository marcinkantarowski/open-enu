#!/usr/bin/env bash
# =============================================================================
#  alert "text" - one message to the operators, from a server.
# =============================================================================
#  ALERT_WEBHOOK_URL (in the stack's .env) takes a Slack-compatible incoming
#  webhook: a POST of {"text": "..."}. Slack, Mattermost, Rocket.Chat and
#  Discord's /slack endpoint all accept it. Each line is prefixed with the
#  stack, so one channel can serve several servers.
#
#  Returns non-zero when there is no webhook or the post failed: the caller
#  decides whether that fails its unit. A server that cannot alert is itself
#  something to alert about, and systemd's "failed" is the last place left.
#
#  Needs ALERT_WEBHOOK_URL and STACK in the environment.
# =============================================================================

# json_string <text> → the text as a JSON string literal
json_string() {
  local s="$1"
  s="${s//\\/\\\\}"; s="${s//\"/\\\"}"; s="${s//$'\t'/\\t}"; s="${s//$'\r'/}"; s="${s//$'\n'/\\n}"
  printf '"%s"' "$s"
}

alert() {
  local text="[${STACK:-server}] $1"
  if [ -z "${ALERT_WEBHOOK_URL:-}" ]; then
    printf 'ALERT (no ALERT_WEBHOOK_URL - not sent): %s\n' "$text" >&2
    return 1
  fi
  curl -fsS --max-time 10 -H 'Content-Type: application/json' \
       --data "{\"text\": $(json_string "$text")}" "$ALERT_WEBHOOK_URL" >/dev/null 2>&1 \
    || { printf 'ALERT (webhook refused it): %s\n' "$text" >&2; return 1; }
}
