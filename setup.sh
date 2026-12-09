#!/usr/bin/env bash
# =============================================================================
# setup.sh — Set up or update the server: Nextcloud AIO, the media stack, Home
# Inventory, the Cloudflare Tunnel that publishes them, and offsite backups.
# Debian 12.
#
# Fill in the "Required" section of .env first (copy .env.example), then:
#   sudo ./setup.sh
#
# Safe to run any number of times: it brings everything in line with .env, pulls
# newer images and leaves what is already right alone. Whatever still needs a
# person is written to NEXT_STEPS.md, which is rebuilt on every run.
# =============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENV_FILE="${SCRIPT_DIR}/.env"

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
CYAN='\033[0;36m'; BOLD='\033[1m'; NC='\033[0m'

log()    { echo -e "${GREEN}[setup]${NC} $*"; }
warn()   { echo -e "${YELLOW}[setup]${NC} WARN: $*"; }
fail()   { echo -e "${RED}[setup]${NC} ERROR: $*" >&2; exit 1; }
header() { echo -e "\n${BOLD}${CYAN}=== $* ===${NC}"; }

# Manual steps collected along the way and written to NEXT_STEPS.md at the end
NEXT_STEPS=()
note() { NEXT_STEPS+=("$1"); }

[[ "${EUID}" -eq 0 ]] || fail "Please run as root: sudo ./setup.sh"

# =============================================================================
# 1. Configuration
# =============================================================================
header "Configuration"

set_env_var() {
  local var_name="$1" value="$2" escaped
  export "${var_name}=${value}"
  if grep -q "^${var_name}=" "${ENV_FILE}"; then
    escaped="$(printf '%s' "${value}" | sed 's/[\\&|]/\\&/g')"
    sed -i "s|^${var_name}=.*|${var_name}=${escaped}|" "${ENV_FILE}"
  else
    # A file without a final newline would otherwise join this to its last line
    [[ -s "${ENV_FILE}" && -n "$(tail -c 1 "${ENV_FILE}")" ]] && echo "" >> "${ENV_FILE}"
    echo "${var_name}=${value}" >> "${ENV_FILE}"
  fi
}

# Write a value that needs no decision to .env, keeping any already there. This
# checks the file rather than the environment: sudo passes some variables, such
# as TZ, through, and they must still end up in .env for later `docker compose`.
# A value from the environment is kept in preference to the default.
default_var() {
  grep -q "^$1=." "${ENV_FILE}" || set_env_var "$1" "${!1:-$2}"
}

# random_hex [BYTES]: BYTES random bytes (16 by default) as hex
random_hex() { od -An -N"${1:-16}" -tx1 /dev/urandom | tr -d ' \n'; }

detect_timezone() {
  local tz
  tz="$(timedatectl show -p Timezone --value 2>/dev/null || true)"
  [[ -z "${tz}" && -r /etc/timezone ]] && tz="$(cat /etc/timezone)"
  echo "${tz:-UTC}"
}

if [[ ! -f "${ENV_FILE}" ]]; then
  cp "${SCRIPT_DIR}/.env.example" "${ENV_FILE}"
  chmod 600 "${ENV_FILE}"
  fail "Created .env from .env.example. Fill in its \"Required\" section, then run setup.sh again."
fi
chmod 600 "${ENV_FILE}"
set -a; source "${ENV_FILE}"; set +a

missing=()
for var in DOMAIN CLOUDFLARE_API_TOKEN ACCESS_EMAIL \
           S3_BUCKET S3_ACCESS_KEY_ID S3_SECRET_ACCESS_KEY S3_REGION; do
  [[ -n "${!var:-}" ]] || missing+=("${var}")
done
[[ ${#missing[@]} -eq 0 ]] || fail "Set these in ${ENV_FILE}, then run setup.sh again: ${missing[*]}"

default_var NEXTCLOUD_DATADIR        /opt/nextcloud/data
default_var BORG_BACKUP_DIR          /opt/nextcloud/borg-backup
default_var S3_PREFIX                nextcloud-borg
default_var MEDIA_DATA_DIR           /opt/media/data
default_var MEDIA_CONFIG_DIR         /opt/media/config
default_var NEXTCLOUD_UPLOAD_LIMIT   16G
default_var NEXTCLOUD_MAX_TIME       3600
default_var NEXTCLOUD_MEMORY_LIMIT   512M
default_var MEDIA_BIND_IP            127.0.0.1
default_var DECLUTTARR_TEST_RUN      true
default_var QBITTORRENT_TORRENT_PORT 6881
default_var TUNNEL_NAME              "$(uname -n | cut -d. -f1)"
default_var PUID                     "${SUDO_UID:-1000}"
default_var PGID                     "${SUDO_GID:-1000}"
default_var TZ                       "$(detect_timezone)"
default_var MEDIA_ADMIN_USER         admin
default_var MEDIA_ADMIN_PASSWORD     "$(random_hex)"
default_var SONARR_API_KEY           "$(random_hex)"
default_var RADARR_API_KEY           "$(random_hex)"
default_var PROWLARR_API_KEY         "$(random_hex)"
default_var MEDIA_BACKUP_PREFIX      media-config
default_var MEDIA_BACKUP_PASSWORD    "$(random_hex)"
default_var INVENTORY_DATA_DIR          /opt/inventory
default_var INVENTORY_BACKUP_PREFIX     inventory
default_var INVENTORY_POSTGRES_PASSWORD "$(random_hex 32)"
default_var INVENTORY_AUTH_SECRET       "$(random_hex 32)"
default_var INVENTORY_ELECTRIC_SECRET   "$(random_hex 32)"
default_var INVENTORY_BACKUP_PASSWORD   "$(random_hex)"

# shellcheck source=scripts/s3-remote.sh
source "${SCRIPT_DIR}/scripts/s3-remote.sh"
check_backup_prefixes || fail "Change one of the overlapping prefixes in ${ENV_FILE}, then run setup.sh again."

# qBittorrent and SABnzbd only run under this profile, so they can't start without a VPN
set_env_var COMPOSE_PROFILES "$([[ -n "${VPN_SERVICE_PROVIDER:-}" ]] && echo vpn || true)"

# The apps' host ports. These must match compose.yaml.
PROWLARR_PORT=9696
QBITTORRENT_PORT=8090
SABNZBD_PORT=8085
SONARR_PORT=8989
RADARR_PORT=7878
SEERR_PORT=5055
JELLYFIN_PORT=8096
AUDIOBOOKSHELF_PORT=13378
READMEABOOK_PORT=3030
INVENTORY_PORT=3000

# Where this server, and cloudflared on its host network, reach the app ports
MEDIA_HOST="${MEDIA_BIND_IP}"
[[ "${MEDIA_HOST}" == "0.0.0.0" ]] && MEDIA_HOST="127.0.0.1"

log ".env is complete."

# =============================================================================
# 2. System packages
# =============================================================================
header "System Packages"

# Never stop to ask a package's configuration questions
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
PKGS_NEEDED=()
for pkg in curl ca-certificates jq rclone restic unattended-upgrades openssh-server; do
  dpkg -s "${pkg}" &>/dev/null || PKGS_NEEDED+=("${pkg}")
done
if [[ ${#PKGS_NEEDED[@]} -gt 0 ]]; then
  log "Installing: ${PKGS_NEEDED[*]}"
  apt-get install -y -qq "${PKGS_NEEDED[@]}"
fi

# Daily security updates
cat > /etc/apt/apt.conf.d/20auto-upgrades <<'EOF'
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
EOF
log "Packages ready; automatic security updates on."

# Where cloudflared reaches sshd for ssh.DOMAIN, from sshd's effective config so
# a custom Port or ListenAddress still works. The first IPv4 address wins over
# IPv6 whatever order sshd lists them in, so the route doesn't change between
# runs, and so it isn't [::1] on hosts with IPv6 off, where sshd -T still lists
# [::]:22 although sshd can't listen there.
SSH_ADDRESS="$(sshd -T 2>/dev/null | awk '
  $1 == "listenaddress" {
    a = $2; sub(/^0\.0\.0\.0:/, "127.0.0.1:", a); sub(/^\[::\]:/, "[::1]:", a)
    if (a ~ /^\[/) { if (v6 == "") v6 = a } else if (v4 == "") v4 = a
  }
  END { print (v4 != "" ? v4 : v6) }' || true)"
SSH_ADDRESS="${SSH_ADDRESS:-127.0.0.1:22}"

# Key-only SSH, but never before the admin user has a key, so a fresh server
# can't lock its owner out. Debian's sshd_config reads sshd_config.d/ first and
# the first value wins, so the low number puts this ahead of files such as
# cloud-init's 50-cloud-init.conf. Once written, the file is left in place.
SSH_ADMIN="${SUDO_USER:-root}"
SSH_ADMIN_HOME="$(getent passwd "${SSH_ADMIN}" | cut -d: -f6)"
SSH_HARDENING=/etc/ssh/sshd_config.d/10-pomelab.conf
if [[ ! -f "${SSH_HARDENING}" ]]; then
  if grep -Eqs '^[[:space:]]*[^#[:space:]]' "${SSH_ADMIN_HOME}"/.ssh/authorized_keys{,2}; then
    cat > "${SSH_HARDENING}" <<'EOF'
# Managed by setup.sh. Delete this file and reload ssh to allow passwords again.
PasswordAuthentication no
KbdInteractiveAuthentication no
EOF
    if sshd -t; then
      systemctl reload ssh || systemctl restart ssh
      log "SSH password login turned off; keys only."
    else
      rm -f "${SSH_HARDENING}"
      warn "sshd rejected the key-only setting, so password login was left on."
    fi
  else
    note "Add your SSH public key to \`${SSH_ADMIN_HOME}/.ssh/authorized_keys\` (for example with \`ssh-copy-id ${SSH_ADMIN}@<server>\`), check you can log in with it, then re-run setup.sh to turn off SSH password login."
  fi
fi
if [[ "$(sshd -T 2>/dev/null | awk '$1 == "passwordauthentication" {print $2}')" == yes ]]; then
  warn "SSH still accepts passwords."
  [[ -f "${SSH_HARDENING}" ]] && note "SSH still accepts passwords although \`${SSH_HARDENING}\` turns them off. Check that \`/etc/ssh/sshd_config\` starts with \`Include /etc/ssh/sshd_config.d/*.conf\` and doesn't set \`PasswordAuthentication yes\` above it."
fi

# =============================================================================
# 3. Docker
# =============================================================================
header "Docker"

if ! command -v docker &>/dev/null; then
  log "Installing Docker CE..."
  install -m 0755 -d /etc/apt/keyrings
  curl -fsSL https://download.docker.com/linux/debian/gpg -o /etc/apt/keyrings/docker.asc
  chmod a+r /etc/apt/keyrings/docker.asc
  echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] \
https://download.docker.com/linux/debian $(. /etc/os-release && echo "${VERSION_CODENAME}") stable" \
    > /etc/apt/sources.list.d/docker.list
  apt-get update -qq
  apt-get install -y -qq docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
fi
systemctl enable --now docker >/dev/null
# The plugin only exists in Docker's repository, not Debian's docker.io packages
docker compose version &>/dev/null || apt-get install -y -qq docker-compose-plugin \
  || fail "Docker Compose v2 is missing. Remove Debian's docker.io package and re-run setup.sh, which then installs Docker from Docker's repository."
log "$(docker --version), Compose $(docker compose version --short)"

# =============================================================================
# 4. Directories
# =============================================================================
header "Directories"

# AIO takes over the data directory's owner and mode, so only set them on creation.
if [[ ! -d "${NEXTCLOUD_DATADIR}" ]]; then
  mkdir -p "${NEXTCLOUD_DATADIR}"
  chmod 750 "${NEXTCLOUD_DATADIR}"
fi
mkdir -p "${BORG_BACKUP_DIR}"

# Only these directories are chowned, never their contents: the apps manage their
# own files, and a recursive chown of a media library can take hours.
# readmeabook's directories are created and owned by its own entrypoint.
for dir in \
  "${MEDIA_CONFIG_DIR}" \
  "${MEDIA_CONFIG_DIR}"/{prowlarr,qbittorrent,sabnzbd,sonarr,radarr,jellyfin,audiobookshelf,libation} \
  "${MEDIA_CONFIG_DIR}"/audiobookshelf/{config,metadata} \
  "${MEDIA_DATA_DIR}" \
  "${MEDIA_DATA_DIR}"/{torrents,usenet,media} \
  "${MEDIA_DATA_DIR}"/{torrents,usenet}/{incomplete,complete} \
  "${MEDIA_DATA_DIR}"/media/{movies,tv,audiobooks,books}; do
  mkdir -p "${dir}"
  chown "${PUID}:${PGID}" "${dir}"
done

# The Seerr image always runs as UID 1000
mkdir -p "${MEDIA_CONFIG_DIR}/seerr"
chown 1000:1000 "${MEDIA_CONFIG_DIR}/seerr"

# Home Inventory holds the database dump, so only root can list it. The postgres
# image owns its folder itself, Electric runs as root, and the app as UID 1000.
mkdir -p "${INVENTORY_DATA_DIR}"/{postgres,electric,photos}
chmod 700 "${INVENTORY_DATA_DIR}"
chown 1000:1000 "${INVENTORY_DATA_DIR}/photos"
log "Ready: ${NEXTCLOUD_DATADIR}, ${BORG_BACKUP_DIR}, ${MEDIA_CONFIG_DIR}, ${MEDIA_DATA_DIR}, ${INVENTORY_DATA_DIR}"

# =============================================================================
# 5. Cloudflare Tunnel, routes, DNS and Access
# =============================================================================
header "Cloudflare"

source "${SCRIPT_DIR}/scripts/configure-cloudflare.sh"
configure_cloudflare

# =============================================================================
# 6. Start everything
# =============================================================================
header "Containers"

COMPOSE=(docker compose --project-directory "${SCRIPT_DIR}")
log "Pulling images..."
# Libation's profile is never active, since it only runs on demand, so name it
# here to keep its image up to date too.
"${COMPOSE[@]}" --profile libation pull --quiet
# Everything but cloudflared, which is updated at the very end: SSH through
# ssh.DOMAIN runs over it, so replacing its container drops the session running
# this script.
mapfile -t services < <("${COMPOSE[@]}" config --services | grep -vx cloudflared)
# gluetun stays unhealthy with bad VPN settings, which fails this command. That
# keeps qBittorrent and SABnzbd stopped but shouldn't stop the rest of setup.
if "${COMPOSE[@]}" up -d --remove-orphans "${services[@]}"; then
  log "All containers started."
else
  warn "Not every container started."
  note "Some containers did not start. Check \`sudo docker compose ps\`. If gluetun is unhealthy, check \`sudo docker logs gluetun\` and the VPN settings in \`.env\`."
fi

# =============================================================================
# 7. Daily offsite backups
# =============================================================================
header "Offsite Backups"

# backup_timer UNIT SCRIPT TIME DESCRIPTION: run SCRIPT daily at TIME
backup_timer() {
  local unit="$1" script="${SCRIPT_DIR}/scripts/$2" time="$3" description="$4"
  chmod +x "${script}"
  cat > "/etc/systemd/system/${unit}.service" <<EOF
# Managed by setup.sh
[Unit]
Description=${description}
Wants=network-online.target
After=network-online.target docker.service

[Service]
Type=oneshot
ExecStart=${script}
EOF
  cat > "/etc/systemd/system/${unit}.timer" <<EOF
# Managed by setup.sh
[Unit]
Description=Daily: ${description}

[Timer]
OnCalendar=*-*-* ${time}
Persistent=true

[Install]
WantedBy=timers.target
EOF
}

BACKUP_UNIT=nextcloud-offsite-backup
MEDIA_BACKUP_UNIT=media-config-backup
INVENTORY_BACKUP_UNIT=inventory-backup
# After AIO's daily backup, which NEXT_STEPS.md suggests scheduling for 03:00
backup_timer "${BACKUP_UNIT}" backup-to-s3.sh 04:00:00 "Copy Nextcloud AIO backups to S3"
backup_timer "${MEDIA_BACKUP_UNIT}" backup-media-config.sh 04:30:00 "Back up the media apps' settings to S3"
backup_timer "${INVENTORY_BACKUP_UNIT}" backup-inventory.sh 05:00:00 "Back up Home Inventory to S3"
systemctl daemon-reload
systemctl enable --now "${BACKUP_UNIT}.timer" "${MEDIA_BACKUP_UNIT}.timer" "${INVENTORY_BACKUP_UNIT}.timer" >/dev/null
log "Daily copy to s3://${S3_BUCKET}/${S3_PREFIX}/ scheduled for 04:00."
log "Daily media settings backup to s3://${S3_BUCKET}/${MEDIA_BACKUP_PREFIX}/ scheduled for 04:30."
log "Daily Home Inventory backup to s3://${S3_BUCKET}/${INVENTORY_BACKUP_PREFIX}/ scheduled for 05:00."

if [[ ! -f /var/lib/media-config-backup/last-success ]]; then
  note "Save a copy of \`.env\` in a password manager: \`MEDIA_BACKUP_PASSWORD\` is the only key to the media settings backups, and the S3 keys are needed to reach them. Then make the first backup: \`sudo systemctl start ${MEDIA_BACKUP_UNIT}\` (the media apps stop while it reads their files), and check \`journalctl -u ${MEDIA_BACKUP_UNIT}\` ends with \"Backup complete\"."
fi
if [[ ! -f /var/lib/inventory-backup/last-success ]]; then
  note "Make sure your saved copy of \`.env\` includes \`INVENTORY_BACKUP_PASSWORD\`, the only key to the Home Inventory backups. Then make the first one: \`sudo systemctl start ${INVENTORY_BACKUP_UNIT}\`, and check \`journalctl -u ${INVENTORY_BACKUP_UNIT}\` ends with \"Backup complete\"."
fi

# =============================================================================
# 8. Configure the media apps
# =============================================================================
header "Media Apps"

source "${SCRIPT_DIR}/scripts/configure-media.sh"
configure_media

# =============================================================================
# 9. Home Inventory
# =============================================================================
header "Home Inventory"

# The first account to sign up becomes the admin, and the address is public, so
# claim it straight away. The app creates the table when it first starts, so a
# failed query also means there is no account yet.
inventory_users="$("${COMPOSE[@]}" exec -T inventory-postgres \
  psql -U inventory -d inventory -tAc 'SELECT count(*) FROM "user"' 2>/dev/null || true)"
if [[ "${inventory_users}" =~ ^[1-9] ]]; then
  log "Home Inventory has ${inventory_users} account(s)."
else
  log "Home Inventory has no admin account yet."
  note "Open https://inventory.${DOMAIN} now and create your account: the first one to sign up becomes the admin, and anyone who can reach the address could take it. Add the rest of the household from its settings. If the page doesn't load, check \`sudo docker compose logs inventory\`."
fi

# =============================================================================
# 10. What is left for a person to do
# =============================================================================
ssh_target="${SUDO_USER:-your-user}@$(hostname -I | awk '{print $1}')"

NEXTCLOUD_STEPS=()
if [[ -z "$(docker ps -q --filter 'name=^nextcloud-aio-apache$')" ]]; then
  NEXTCLOUD_STEPS+=("Open the AIO interface and enter \`cloud.${DOMAIN}\` as the domain. AIO then starts Nextcloud. It is only reachable over SSH: run \`ssh -L 8080:127.0.0.1:8080 ${ssh_target}\`, browse to https://localhost:8080 and accept the certificate warning.")
fi
if [[ -z "$(find "${BORG_BACKUP_DIR}" -maxdepth 2 -type f -name config -print -quit 2>/dev/null)" ]]; then
  NEXTCLOUD_STEPS+=("In the AIO interface, set the backup directory to \`${BORG_BACKUP_DIR}\`, store the backup password in a password manager, schedule daily backups for 03:00 and create the first backup.")
fi
if [[ ! -f /var/lib/nextcloud-offsite-backup/last-success ]]; then
  NEXTCLOUD_STEPS+=("After the first AIO backup, test the offsite copy: \`sudo systemctl start ${BACKUP_UNIT}\`, then check \`journalctl -u ${BACKUP_UNIT}\` ends with \"Sync complete\".")
fi

write_list() { local item; for item in "$@"; do echo "- [ ] ${item}"; done; }

{
  echo "# Next steps"
  echo ""
  echo "Generated by setup.sh on $(date '+%Y-%m-%d %H:%M'). Re-run setup.sh to refresh this list."
  echo ""
  echo "## Addresses"
  echo ""
  echo "Media apps sign in with \`MEDIA_ADMIN_USER\` and \`MEDIA_ADMIN_PASSWORD\` from \`.env\`. The admin apps also ask for a Cloudflare Access code sent to \`${ACCESS_EMAIL}\`."
  echo ""
  echo "| App | Address |"
  echo "|---|---|"
  echo "| Nextcloud | https://cloud.${DOMAIN} |"
  for app in Jellyfin Seerr Audiobookshelf ReadMeABook Sonarr Radarr Prowlarr qBittorrent SABnzbd; do
    echo "| ${app} | https://${app,,}.${DOMAIN} |"
  done
  echo "| Home Inventory | https://inventory.${DOMAIN} (its own accounts) |"
  echo "| SSH | \`ssh ${SUDO_USER:-your-user}@ssh.${DOMAIN}\`, with cloudflared on your computer (see README.md) |"
  echo "| AIO interface | https://localhost:8080 over \`ssh -L 8080:127.0.0.1:8080 ${ssh_target}\` |"
  if [[ ${#NEXTCLOUD_STEPS[@]} -gt 0 ]]; then
    echo ""
    echo "## Nextcloud"
    echo ""
    write_list "${NEXTCLOUD_STEPS[@]}"
  fi
  if [[ ${#NEXT_STEPS[@]} -gt 0 ]]; then
    echo ""
    echo "## Server, media and Cloudflare"
    echo ""
    write_list "${NEXT_STEPS[@]}"
  fi
} > "${SCRIPT_DIR}/NEXT_STEPS.md"
chmod 600 "${SCRIPT_DIR}/NEXT_STEPS.md"

# =============================================================================
# 11. Summary
# =============================================================================
header "Done"

"${COMPOSE[@]}" ps
echo ""
cat "${SCRIPT_DIR}/NEXT_STEPS.md"
echo ""
echo -e "${YELLOW}Saved to ${SCRIPT_DIR}/NEXT_STEPS.md. See README.md for details.${NC}"

# =============================================================================
# 12. Cloudflare Tunnel
# =============================================================================
# Last, because a newer cloudflared image replaces the container, and with it
# every SSH session through ssh.DOMAIN, this one included. It runs as its own
# systemd unit so a dropped session can't stop Compose halfway, with the old
# container stopped and the new one not yet started.
header "Cloudflare Tunnel"
log "Starting cloudflared. If its image changed and you're connected through ssh.${DOMAIN}, the connection drops for a few seconds. Setup is already complete."
if systemd-run --quiet --wait --collect --unit=pomelab-cloudflared \
  "$(command -v docker)" compose --project-directory "${SCRIPT_DIR}" up -d --no-deps cloudflared; then
  log "cloudflared is up to date."
else
  warn "cloudflared did not start. Check \`journalctl -u pomelab-cloudflared\` and \`sudo docker logs cloudflared\`."
fi
