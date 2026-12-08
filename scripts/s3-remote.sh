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
# so no two backups may share a prefix or sit one inside another.
check_backup_prefixes() {
  local names=(S3_PREFIX MEDIA_BACKUP_PREFIX INVENTORY_BACKUP_PREFIX) prefixes=() p i j
  for i in "${!names[@]}"; do
    p="${!names[i]:-}"; p="${p#/}"; prefixes[i]="${p%/}"
  done
  for i in "${!names[@]}"; do
    for ((j = i + 1; j < ${#names[@]}; j++)); do
      [[ -n "${prefixes[i]}" && -n "${prefixes[j]}" ]] || continue
      if [[ "${prefixes[i]}/" == "${prefixes[j]}/"* || "${prefixes[j]}/" == "${prefixes[i]}/"* ]]; then
        echo "ERROR: ${names[i]} (${prefixes[i]}) and ${names[j]} (${prefixes[j]}) overlap. The Nextcloud copy deletes anything else under its prefix, so give each backup its own prefix in .env." >&2
        return 1
      fi
    done
  done
}
