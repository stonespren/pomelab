#!/usr/bin/env bash
# =============================================================================
# backup-inventory.sh — Back up Home Inventory (its database and photos) to
# S3-compatible storage with restic.
#
# The database is copied with pg_dump, which reads a consistent snapshot while
# the app keeps running, so a backup causes no downtime. The dump is written to
# INVENTORY_DATA_DIR/dump/ and backed up together with the photos. Electric's
# folder is only a cache and is left out. Snapshots are encrypted with
# INVENTORY_BACKUP_PASSWORD, deduplicated, and kept for 7 days, 4 weeks and
# 6 months at s3://S3_BUCKET/INVENTORY_BACKUP_PREFIX/.
#
# Scheduled daily by the inventory-backup systemd timer (see setup.sh).
# Run by hand:  sudo systemctl start inventory-backup
# Logs:         journalctl -u inventory-backup
# List:         sudo ./scripts/backup-inventory.sh snapshots
# Restore:      sudo ./scripts/backup-inventory.sh restore [snapshot ID]
# =============================================================================
set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ENV_FILE="${REPO_DIR}/.env"

fail() { echo "ERROR: $*" >&2; exit 1; }

[[ "${EUID}" -eq 0 ]] || fail "Please run as root: sudo ./scripts/backup-inventory.sh ${1:-}"
[[ -f "${ENV_FILE}" ]] || fail "${ENV_FILE} not found"
set -a; source "${ENV_FILE}"; set +a

for var in S3_BUCKET S3_ACCESS_KEY_ID S3_SECRET_ACCESS_KEY S3_REGION \
           INVENTORY_BACKUP_PREFIX INVENTORY_BACKUP_PASSWORD INVENTORY_DATA_DIR; do
  [[ -n "${!var:-}" ]] || fail "${var} is not set in .env. Run setup.sh first."
done
command -v restic >/dev/null || fail "restic isn't installed. Run setup.sh first."

# shellcheck source=s3-remote.sh
source "${REPO_DIR}/scripts/s3-remote.sh"
check_backup_prefixes || exit 1
configure_offsite_remote

export RESTIC_REPOSITORY="rclone:offsite:${S3_BUCKET}/${INVENTORY_BACKUP_PREFIX}"
export RESTIC_PASSWORD="${INVENTORY_BACKUP_PASSWORD}"
# systemd doesn't give root services a home directory for restic's default cache.
export RESTIC_CACHE_DIR=/var/cache/restic

DATA_DIR="${INVENTORY_DATA_DIR%/}"
COMPOSE=(docker compose --project-directory "${REPO_DIR}")
TAG=inventory
SERVICES=(inventory inventory-electric inventory-postgres)
# Runs a command inside the database container.
DB_EXEC=("${COMPOSE[@]}" exec -T inventory-postgres)

# --- Commands ------------------------------------------------------------------
backup() {
  [[ -d "${DATA_DIR}" ]] || fail "${DATA_DIR} doesn't exist. Run setup.sh first."
  [[ -n "$("${COMPOSE[@]}" ps -q --status running inventory-postgres)" ]] \
    || fail "inventory-postgres isn't running, so there is nothing to dump. Start it with: sudo docker compose up -d"

  if ! restic cat config >/dev/null 2>&1; then
    echo "Creating the restic repository at ${RESTIC_REPOSITORY}"
    restic init || fail "Could not create the repository. If it already exists, INVENTORY_BACKUP_PASSWORD doesn't match it. Otherwise the error above says why."
  fi

  # Written next to the old dump and renamed, so a failed dump never replaces a good one.
  # Electric creates its own publication when it starts, so that is left out.
  mkdir -p "${DATA_DIR}/dump"
  chmod 700 "${DATA_DIR}/dump"
  echo "Dumping the database"
  "${DB_EXEC[@]}" pg_dump -U inventory -d inventory --no-publications --no-subscriptions \
    > "${DATA_DIR}/dump/inventory.sql.tmp" || fail "pg_dump failed; the error is above."
  mv "${DATA_DIR}/dump/inventory.sql.tmp" "${DATA_DIR}/dump/inventory.sql"

  # Backed up from inside the folder, so snapshots hold dump/ and photos/ at
  # their root and restore into any INVENTORY_DATA_DIR.
  (cd "${DATA_DIR}" && restic backup dump photos --tag "${TAG}")

  restic forget --tag "${TAG}" --keep-daily 7 --keep-weekly 4 --keep-monthly 6 --prune

  # setup.sh checks this to know the backup works; it outlives journal rotation.
  mkdir -p /var/lib/inventory-backup
  date -Is > /var/lib/inventory-backup/last-success
  echo "Backup complete."
}

# Replaces the database and photos with a snapshot's. Postgres starts again from
# an empty data folder and loads the dump, and Electric starts with an empty
# cache, so nothing from the replaced install is mixed in.
restore() {
  local snapshot="${1:-latest}" aside entry
  restic snapshots --tag "${TAG}" "${snapshot}" \
    || fail "Couldn't read snapshot ${snapshot}. Check the S3 values and INVENTORY_BACKUP_PASSWORD in .env, and the list from: sudo ./scripts/backup-inventory.sh snapshots"
  mkdir -p "${DATA_DIR}"

  # Moved within the folder, so this works when it is a mount point.
  aside="$(mktemp -d "${DATA_DIR}/.pre-restore-$(date +%Y%m%d-%H%M%S)-XXXX")" \
    || fail "Couldn't create a folder in ${DATA_DIR} for the current files."
  chmod 700 "${aside}"

  echo "Stopping ${SERVICES[*]}"
  "${COMPOSE[@]}" stop "${SERVICES[@]}"

  # From here on a failure leaves Home Inventory stopped: started on a half-restored
  # folder, the app would create an empty database over it.
  abort_restore() {
    fail "$1 Home Inventory is stopped. Your previous files are in ${aside}: stop it with \`sudo docker compose stop ${SERVICES[*]}\`, move them back, then run: sudo docker compose up -d"
  }

  shopt -s dotglob nullglob
  for entry in "${DATA_DIR}"/*; do
    [[ "$(basename "${entry}")" == .pre-restore-* ]] && continue
    mv "${entry}" "${aside}/" || abort_restore "Couldn't move ${entry} aside."
  done
  shopt -u dotglob nullglob

  echo "Restoring snapshot ${snapshot} into ${DATA_DIR}"
  restic restore "${snapshot}" --tag "${TAG}" --target "${DATA_DIR}" \
    || abort_restore "restic couldn't restore the snapshot."
  [[ -s "${DATA_DIR}/dump/inventory.sql" ]] || abort_restore "The snapshot didn't contain a database dump."

  mkdir -p "${DATA_DIR}"/{photos,postgres,electric}
  # The app runs as UID 1000.
  chown -R 1000:1000 "${DATA_DIR}/photos"

  echo "Starting an empty database and loading the dump"
  "${COMPOSE[@]}" up -d --wait inventory-postgres \
    || abort_restore "inventory-postgres didn't start. Check: sudo docker compose logs inventory-postgres"
  "${DB_EXEC[@]}" psql -q -v ON_ERROR_STOP=1 -U inventory -d inventory \
    < "${DATA_DIR}/dump/inventory.sql" \
    || abort_restore "Loading the dump failed; the error is above."

  echo "Starting Electric and the app"
  "${COMPOSE[@]}" up -d inventory-electric inventory \
    || echo "ERROR: not everything started again. Check: sudo docker compose ps" >&2
  echo "Restore complete. The files it replaced are in ${aside}. Delete that folder once the inventory looks right."
}

case "${1:-backup}" in
  backup)    backup ;;
  restore)   restore "${2:-latest}" ;;
  snapshots) restic snapshots --tag "${TAG}" ;;
  *)         fail "Usage: $0 [backup | snapshots | restore [snapshot ID]]" ;;
esac
