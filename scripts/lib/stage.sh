#!/usr/bin/env bash
# =============================================================================
#  Where a stage lives, derived - never configured per call.
# =============================================================================
#  Staging and production may share one server or have one each. Either way
#  they must never share anything else: not a directory, not a compose project,
#  not a database volume, not a systemd unit. Every name below carries the
#  stage for that reason - on one box, a name without it is a name two stacks
#  fight over, and the loser is whichever was provisioned first.
#
#      stage        stack               checkout                 compose files
#      staging      <slug>-staging      /opt/<slug>-staging      dev + staging override
#                                                                (STAGING_MODE=images:
#                                                                prod + staging-images)
#      production   <slug>-prod         /opt/<slug>-prod         prod
#
#  Also here: `on HOST cmd`, which runs a command on a host over ssh - or right
#  here when HOST is `local`, which is what lets `make promote` work from the
#  staging server itself when production is on the same box - and `ssh_to`,
#  the one way a script reaches a server.
# =============================================================================

# Batch mode (never a password prompt), a connect timeout, and a keepalive.
#
# The keepalive is the point. A release prints nothing for minutes while images
# build; when the laptop changes network or a VPN drops in that time, the TCP
# connection dies without a FIN. The server notices and ends the session; the
# client, with no keepalive, waits for output forever - a deploy that had
# finished on the server looked hung on the laptop for 40 minutes. Now the
# client asks every 15s and gives up after four unanswered asks: about a
# minute, then a non-zero exit. They are protocol messages, so a long silent
# build on a live connection is never cut.
#
# Make targets carry the same options in $(SSH). `make shell-check` refuses a
# bare ssh in scripts/ and in the Makefile.
SSH_OPTS=(-o BatchMode=yes -o ConnectTimeout=15 -o ServerAliveInterval=15 -o ServerAliveCountMax=4)
ssh_to() { ssh "${SSH_OPTS[@]}" "$@"; }

stage_normalize() {
  case "${1:-}" in
    staging|stg) echo staging ;;
    production|prod) echo production ;;
    *) return 1 ;;
  esac
}

stage_short() { [ "$1" = production ] && echo prod || echo staging; }

project_slug() {
  local root="$1" slug
  slug="$(sed -n 's/.*"slug"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$root/.project.json" | head -1)"
  echo "${slug:-open-enu}"
}

stage_stack() { echo "$1-$(stage_short "$2")"; }            # <slug> <stage>
stage_dir()   { echo "/opt/$(stage_stack "$1" "$2")"; }      # <slug> <stage>

# stage_compose_files <stage> [staging mode] [replica host]
stage_compose_files() {
  if [ "$1" = production ]; then
    echo "docker/compose.prod.yml${3:+:docker/compose.replication.yml}"
  elif [ "${2:-dev}" = images ]; then
    echo "docker/compose.prod.yml:docker/compose.staging-images.yml"
  else
    echo "docker/compose.dev.yml:docker/compose.staging.yml"
  fi
}

# staging_mode_valid <mode> → succeeds for a mode this platform knows
staging_mode_valid() { case "${1:-}" in dev|images) return 0 ;; *) return 1 ;; esac; }

# The SSH host name git uses for GitHub. Staging has its own alias because its
# deploy key can WRITE - it is where vibe-coded commits are pushed from - and
# production's must stay read-only. One ~/.ssh/config, two identities.
stage_git_host() { [ "$1" = production ] && echo github.com || echo github-staging; }

# on <host|local> <command>
on() {
  local host="$1"; shift
  if [ "$host" = local ]; then
    bash -c "$*"
  else
    ssh_to "$host" "$@"
  fi
}
