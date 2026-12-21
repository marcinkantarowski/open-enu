# shellcheck shell=bash
# =============================================================================
#  rclone remotes defined from .env, so a server needs no `rclone config`.
# =============================================================================
#  rclone reads a remote from RCLONE_CONFIG_<NAME>_* variables as readily as
#  from its config file. Building them from .env keeps the keys in one place -
#  the file the backup already carries, encrypted - and a key changed there is
#  the key used tonight, with nothing else to remember.
#
#    backup:   BACKUP_S3_*                   BACKUP_REMOTE defaults to
#                                            backup:<bucket>/<DB_NAME>
#    storage:  STORAGE_S3_* + STORAGE_DSN    STORAGE_REMOTE is storage:<bucket>
#              (only when STORAGE_DSN is s3://)
#
#  Call rclone_env after .env has been sourced with `set -a`.
# =============================================================================

rclone_env() {
  if [ -n "${BACKUP_S3_ENDPOINT:-}" ]; then
    export RCLONE_CONFIG_BACKUP_TYPE=s3 RCLONE_CONFIG_BACKUP_PROVIDER=Other \
      RCLONE_CONFIG_BACKUP_ENDPOINT="$BACKUP_S3_ENDPOINT" \
      RCLONE_CONFIG_BACKUP_REGION="${BACKUP_S3_REGION:-}" \
      RCLONE_CONFIG_BACKUP_ACCESS_KEY_ID="${BACKUP_S3_ACCESS_KEY:-}" \
      RCLONE_CONFIG_BACKUP_SECRET_ACCESS_KEY="${BACKUP_S3_SECRET_KEY:-}" \
      RCLONE_CONFIG_BACKUP_NO_CHECK_BUCKET=true
    # The backup user may write and read, never delete: no bucket creation
    # either (no_check_bucket), and retention is the bucket's lifecycle rule.
    if [ -z "${BACKUP_REMOTE:-}" ] && [ -n "${BACKUP_S3_BUCKET:-}" ]; then
      export BACKUP_REMOTE="backup:${BACKUP_S3_BUCKET}/${DB_NAME:-backup}"
    fi
  fi

  STORAGE_REMOTE=""
  case "${STORAGE_DSN:-}" in
    s3://*)
      export RCLONE_CONFIG_STORAGE_TYPE=s3 RCLONE_CONFIG_STORAGE_PROVIDER=Other \
        RCLONE_CONFIG_STORAGE_ENDPOINT="${STORAGE_S3_ENDPOINT:-}" \
        RCLONE_CONFIG_STORAGE_REGION="${STORAGE_S3_REGION:-}" \
        RCLONE_CONFIG_STORAGE_ACCESS_KEY_ID="${STORAGE_S3_ACCESS_KEY:-}" \
        RCLONE_CONFIG_STORAGE_SECRET_ACCESS_KEY="${STORAGE_S3_SECRET_KEY:-}" \
        RCLONE_CONFIG_STORAGE_NO_CHECK_BUCKET=true
      STORAGE_REMOTE="storage:${STORAGE_DSN#s3://}"
      ;;
  esac
  export STORAGE_REMOTE
}
