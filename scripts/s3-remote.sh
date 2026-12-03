# shellcheck shell=bash
# =============================================================================
# s3-remote.sh — Shared by the backup scripts, after they load .env.
#
# configure_offsite_remote defines the rclone remote "offsite" from the S3_*
# values, so no rclone config file is needed. restic reaches the bucket through
# the same remote.
# =============================================================================

configure_offsite_remote() {
  export RCLONE_CONFIG_OFFSITE_TYPE=s3
  if [[ -n "${S3_ENDPOINT_URL:-}" ]]; then
    export RCLONE_CONFIG_OFFSITE_PROVIDER=Other RCLONE_CONFIG_OFFSITE_ENDPOINT="${S3_ENDPOINT_URL}"
  else
    export RCLONE_CONFIG_OFFSITE_PROVIDER=AWS
  fi
  export RCLONE_CONFIG_OFFSITE_REGION="${S3_REGION}"
  export RCLONE_CONFIG_OFFSITE_ACCESS_KEY_ID="${S3_ACCESS_KEY_ID}"
  export RCLONE_CONFIG_OFFSITE_SECRET_ACCESS_KEY="${S3_SECRET_ACCESS_KEY}"
  # The bucket already exists, and a key limited to it may not be allowed to check.
  export RCLONE_CONFIG_OFFSITE_NO_CHECK_BUCKET=true
}

# The Nextcloud copy is a mirror that deletes whatever else is under S3_PREFIX,
# so the two backups must never share a prefix or sit one inside the other.
check_backup_prefixes() {
  local nextcloud="${S3_PREFIX:-}" media="${MEDIA_BACKUP_PREFIX:-}"
  nextcloud="${nextcloud#/}"; nextcloud="${nextcloud%/}"
  media="${media#/}"; media="${media%/}"
  [[ -n "${nextcloud}" && -n "${media}" ]] || return 0
  if [[ "${nextcloud}/" == "${media}/"* || "${media}/" == "${nextcloud}/"* ]]; then
    echo "ERROR: S3_PREFIX (${S3_PREFIX}) and MEDIA_BACKUP_PREFIX (${MEDIA_BACKUP_PREFIX}) overlap. The Nextcloud copy deletes anything else under its prefix, so give them separate prefixes in .env." >&2
    return 1
  fi
}
