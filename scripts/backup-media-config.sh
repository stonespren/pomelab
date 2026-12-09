#!/usr/bin/env bash
# =============================================================================
# backup-media-config.sh — Back up the media apps' settings and databases
# (MEDIA_CONFIG_DIR) to S3-compatible storage with restic.
#
# Media files aren't backed up: they can be downloaded again, and these settings
# hold the lists of what to download, watch history, listening progress, users
# and indexer settings. Caches, logs, artwork and the apps' own backup zips are
# left out.
#
# The apps keep live SQLite and PostgreSQL databases in this folder, so they are
# stopped while restic reads it and started again straight after. Snapshots are
# encrypted with MEDIA_BACKUP_PASSWORD, deduplicated, and kept for 7 days,
# 4 weeks and 6 months at s3://S3_BUCKET/MEDIA_BACKUP_PREFIX/.
#
# Scheduled daily by the media-config-backup systemd timer (see setup.sh).
# Run by hand:  sudo systemctl start media-config-backup
# Logs:         journalctl -u media-config-backup
# List:         sudo ./scripts/backup-media-config.sh snapshots
# Restore:      sudo ./scripts/backup-media-config.sh restore [snapshot ID]
# =============================================================================
set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ENV_FILE="${REPO_DIR}/.env"

fail() { echo "ERROR: $*" >&2; exit 1; }

[[ "${EUID}" -eq 0 ]] || fail "Please run as root: sudo ./scripts/backup-media-config.sh ${1:-}"
[[ -f "${ENV_FILE}" ]] || fail "${ENV_FILE} not found"
set -a; source "${ENV_FILE}"; set +a

for var in S3_BUCKET S3_ACCESS_KEY_ID S3_SECRET_ACCESS_KEY S3_REGION \
           MEDIA_BACKUP_PREFIX MEDIA_BACKUP_PASSWORD MEDIA_CONFIG_DIR; do
  [[ -n "${!var:-}" ]] || fail "${var} is not set in .env. Run setup.sh first."
done
command -v restic >/dev/null || fail "restic isn't installed. Run setup.sh first."

# shellcheck source=s3-remote.sh
source "${REPO_DIR}/scripts/s3-remote.sh"
check_backup_prefixes || exit 1
configure_offsite_remote

export RESTIC_REPOSITORY="rclone:offsite:${S3_BUCKET}/${MEDIA_BACKUP_PREFIX}"
export RESTIC_PASSWORD="${MEDIA_BACKUP_PASSWORD}"
# systemd doesn't give root services a home directory for restic's default cache.
export RESTIC_CACHE_DIR=/var/cache/restic

CONFIG_DIR="${MEDIA_CONFIG_DIR%/}"
COMPOSE=(docker compose --project-directory "${REPO_DIR}")
TAG=media-config

# Every service with files in MEDIA_CONFIG_DIR, plus Decluttarr, which would
# only log errors while the apps it watches are stopped.
SERVICES=(prowlarr qbittorrent sabnzbd sonarr radarr seerr readmeabook jellyfin audiobookshelf decluttarr)

# Left out of snapshots. Patterns without a leading / match at any depth.
EXCLUDES=(
  # Rebuilt by the apps: thumbnails, artwork and metadata from the internet
  jellyfin/cache jellyfin/data/metadata jellyfin/data/transcodes
  sonarr/MediaCover radarr/MediaCover
  seerr/cache readmeabook/cache audiobookshelf/metadata/cache
  # Logs
  logs jellyfin/log 'logs.db*'
  # The apps' own scheduled backups, which these snapshots already cover
  sonarr/Backups radarr/Backups prowlarr/Backups audiobookshelf/metadata/backups
  # What a restore moved aside
  '.pre-restore-*'
)

# --- Stopping and starting the apps -----------------------------------------
STOPPED=()

stop_apps() {
  local running service
  running="$("${COMPOSE[@]}" ps --services --status running)"
  for service in "${SERVICES[@]}"; do
    if grep -qx "${service}" <<<"${running}"; then STOPPED+=("${service}"); fi
  done
  [[ ${#STOPPED[@]} -gt 0 ]] || return 0
  echo "Stopping ${STOPPED[*]}"
  "${COMPOSE[@]}" stop "${STOPPED[@]}"
}

# Also runs on exit, so a failed backup or restore never leaves the apps down.
start_apps() {
  [[ ${#STOPPED[@]} -gt 0 ]] || return 0
  echo "Starting ${STOPPED[*]}"
  "${COMPOSE[@]}" start "${STOPPED[@]}" \
    || echo "ERROR: not every app started again. Check: sudo docker compose ps" >&2
  STOPPED=()
}
trap start_apps EXIT

# An Audible sync writes to Libation's database, which runs outside SERVICES.
libation_running() {
  [[ -n "$(docker ps -q --filter label=com.docker.compose.project=pomelab \
                        --filter label=com.docker.compose.service=libation)" ]]
}

# --- Commands ------------------------------------------------------------------
backup() {
  [[ -d "${CONFIG_DIR}" ]] || fail "${CONFIG_DIR} doesn't exist. Run setup.sh first."

  for _ in {1..48}; do
    libation_running || break
    echo "An Audible sync is running; waiting 5 minutes..."
    sleep 300
  done
  libation_running && fail "An Audible sync was still running after 4 hours; skipping."

  # Checked before the apps stop, so a wrong password or bucket costs no downtime.
  if ! restic cat config >/dev/null 2>&1; then
    echo "Creating the restic repository at ${RESTIC_REPOSITORY}"
    restic init || fail "Could not create the repository. If it already exists, MEDIA_BACKUP_PASSWORD doesn't match it. Otherwise the error above says why."
  fi

  local exclude_args=() pattern
  for pattern in "${EXCLUDES[@]}"; do exclude_args+=(--exclude "${pattern}"); done

  stop_apps
  # Backed up from inside the folder, so snapshots hold its contents at their
  # root and restore into any MEDIA_CONFIG_DIR.
  (cd "${CONFIG_DIR}" && restic backup . --tag "${TAG}" --exclude-caches "${exclude_args[@]}")
  start_apps

  restic forget --tag "${TAG}" --keep-daily 7 --keep-weekly 4 --keep-monthly 6 --prune

  # setup.sh checks this to know the backup works; it outlives journal rotation.
  mkdir -p /var/lib/media-config-backup
  date -Is > /var/lib/media-config-backup/last-success
  echo "Backup complete."
}

restore() {
  local snapshot="${1:-latest}" aside entry service found=""
  restic snapshots --tag "${TAG}" "${snapshot}" \
    || fail "Couldn't read snapshot ${snapshot}. Check the S3 values and MEDIA_BACKUP_PASSWORD in .env, and the list from: sudo ./scripts/backup-media-config.sh snapshots"
  mkdir -p "${CONFIG_DIR}"

  # Move the current files aside rather than mixing them with the snapshot's:
  # a stray database journal next to a restored database can corrupt it. Moved
  # within the folder, so this works when it is a mount point.
  aside="$(mktemp -d "${CONFIG_DIR}/.pre-restore-$(date +%Y%m%d-%H%M%S)-XXXX")" \
    || fail "Couldn't create a folder in ${CONFIG_DIR} for the current files."
  stop_apps

  # From here on a failure leaves the apps stopped: started on a half-restored
  # folder, they would create fresh settings over it.
  abort_restore() {
    STOPPED=()
    fail "$1 The apps are stopped. Your previous files are in ${aside}: move them back, then run: sudo docker compose up -d"
  }

  shopt -s dotglob nullglob
  for entry in "${CONFIG_DIR}"/*; do
    [[ "$(basename "${entry}")" == .pre-restore-* ]] && continue
    mv "${entry}" "${aside}/" || abort_restore "Couldn't move ${entry} aside."
  done
  shopt -u dotglob nullglob

  echo "Restoring snapshot ${snapshot} into ${CONFIG_DIR}"
  restic restore "${snapshot}" --tag "${TAG}" --target "${CONFIG_DIR}" \
    || abort_restore "restic couldn't restore the snapshot."

  for service in "${SERVICES[@]}"; do
    [[ -d "${CONFIG_DIR}/${service}" ]] && found=yes
  done
  [[ -n "${found}" ]] || abort_restore "The snapshot didn't contain any app folders."

  start_apps
  echo "Restore complete. The files it replaced are in ${aside}. Delete that folder once the apps look right."
}

case "${1:-backup}" in
  backup)    backup ;;
  restore)   restore "${2:-latest}" ;;
  snapshots) restic snapshots --tag "${TAG}" ;;
  *)         fail "Usage: $0 [backup | snapshots | restore [snapshot ID]]" ;;
esac
