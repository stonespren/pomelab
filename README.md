# Home Server: Nextcloud, Media Stack and Home Inventory

Nextcloud All-in-One, a media stack and [Home Inventory](https://github.com/stonespren/home-inventory) on Debian, published through a Cloudflare Tunnel, with daily offsite backups of Nextcloud, the media apps' settings and the inventory to S3-compatible storage.

You fill in a few values in `.env` and run `sudo ./setup.sh`. It installs everything, creates the Cloudflare tunnel, DNS records and Access apps, starts the containers, configures the media apps through their APIs and schedules backups. Anything that needs a person is written to `NEXT_STEPS.md`.

`setup.sh` is safe to re-run at any time. Each run brings the server and Cloudflare back in line with `.env`, pulls newer images, and rebuilds `NEXT_STEPS.md` so it only lists what is still outstanding.

## What you get

```
Internet ──HTTPS──▶ Cloudflare edge (TLS, Access)
                        │
              cloudflared (host network, outbound-only: no open ports)
                        │
        ┌───────────────┴──────────────────────────────┐
        ▼                                              ▼
localhost:11000                                localhost:<app port>
Nextcloud AIO                                  media apps and Home Inventory
(AIO's mastercontainer runs Apache,            (one Compose project
 PHP, PostgreSQL, Redis, cron, backups)         with Nextcloud)

systemd timer (04:00) ── backup-to-s3.sh ─────────▶ S3 (copy of AIO's Borg backups)
systemd timer (04:30) ── backup-media-config.sh ──▶ S3 (restic snapshots of MEDIA_CONFIG_DIR)
systemd timer (05:00) ── backup-inventory.sh ─────▶ S3 (restic snapshots of the inventory)
```

| App | Address | Purpose |
|---|---|---|
| Nextcloud | `cloud.DOMAIN` | Files, calendar, contacts |
| Jellyfin | `jellyfin.DOMAIN` | Movies and TV |
| Seerr | `seerr.DOMAIN` | Movie and TV requests |
| Audiobookshelf | `audiobookshelf.DOMAIN` | Audiobooks and ebooks |
| ReadMeABook | `readmeabook.DOMAIN` | Audiobook requests |
| Home Inventory | `inventory.DOMAIN` | What's in the house and where. See [Home Inventory](#home-inventory). |
| Sonarr | `sonarr.DOMAIN` (behind Access) | TV automation |
| Radarr | `radarr.DOMAIN` (behind Access) | Movie automation |
| Prowlarr | `prowlarr.DOMAIN` (behind Access) | Indexers |
| qBittorrent | `qbittorrent.DOMAIN` (behind Access) | Torrent downloads, only through the VPN |
| SABnzbd | `sabnzbd.DOMAIN` (behind Access) | Usenet downloads, only through the VPN |
| SSH | `ssh.DOMAIN` (behind Access) | Shell access from anywhere. See [SSH](#ssh). |
| AIO interface | `https://localhost:8080` over SSH only | Nextcloud admin, updates, backups |

FlareSolverr (Cloudflare challenge proxy for Prowlarr), Gluetun (the VPN), Decluttarr (removes failed and stalled downloads) and Libation (downloads your Audible library) run without addresses of their own.

### What setup.sh does for you

| | Automatic | Left for you |
|---|---|---|
| Cloudflare | Tunnel, routes, DNS records, an Access app per admin app | |
| Nextcloud | Container, data and backup directories, daily offsite copy | Entering the domain and turning on backups in the AIO interface |
| Gluetun | VPN container, a public IP check on every run | Choosing a VPN provider |
| qBittorrent | Login, download paths | |
| SABnzbd | Login, download paths, `tv` and `movies` categories | Adding your Usenet provider |
| Sonarr, Radarr | Login, root folder, qBittorrent and SABnzbd clients | |
| Prowlarr | Login, Sonarr and Radarr sync, FlareSolverr proxy | Choosing indexers |
| Jellyfin | Admin account, Movies and Shows libraries | |
| Audiobookshelf | Admin account, Audiobooks and Ebooks libraries | |
| Seerr | Jellyfin login and libraries, Sonarr and Radarr | Adjusting the default quality profile if you want to |
| ReadMeABook | Container and shared paths | Its setup wizard, which needs your indexer choices |
| Decluttarr | API keys and qBittorrent login, in test mode | Turning off test mode after reviewing its logs |
| Home Inventory | Containers, secrets, data folder, daily backups | Creating the admin account on your first visit |
| Libation | Image and download folder | Running `scripts/audible-sync.sh` when you want to sync. See [Audible](#audible). |
| Debian | Docker, OpenSSH server, key-only SSH, automatic security updates | Adding your SSH key, if the server doesn't have one yet |
| Media backups | Daily encrypted snapshots of the apps' settings to S3 | Saving `.env` in a password manager |

Each media app is configured once and then left alone, so changes you make in its UI are kept. To reconfigure one, delete its marker in `MEDIA_CONFIG_DIR/.setup-state/` and re-run `setup.sh`. If a step fails, setup carries on and adds the manual instructions to `NEXT_STEPS.md`.

---

## Before you start

You need:

| | Notes |
|---|---|
| A Debian 12 server with root access | Other Debian-based distros should work |
| A domain on Cloudflare | The free plan is fine |
| A Cloudflare Zero Trust organization | Free for up to 50 users. Open [one.cloudflare.com](https://one.cloudflare.com/) once and pick a team name. Access apps can't be created until this exists. |
| An S3-compatible bucket | AWS S3, Cloudflare R2, Backblaze B2 and so on |
| Disk space for media | `MEDIA_DATA_DIR` must be one filesystem, so imports can use hardlinks |
| A VPN subscription (optional) | Needed before qBittorrent and SABnzbd will run. See [VPN](#vpn). |
| A Usenet provider (optional) | For SABnzbd. Usenet indexers go in Prowlarr. |

### Cloudflare API token

In the Cloudflare dashboard go to **My Profile → API Tokens → Create Token → Custom token**, and give it:

| Scope | Permission |
|---|---|
| Account | Cloudflare Tunnel: Edit |
| Account | Access: Apps and Policies: Edit |
| Zone | Zone: Read |
| Zone | DNS: Edit |

Limit it to your account and your domain's zone. It stays in `.env` because every run of `setup.sh` checks the tunnel, DNS and Access against it.

### S3 bucket

The access key needs to read, write, delete and list objects in the bucket. Turn on versioning (or object lock) if your provider has it, so a bad sync can be undone.

**AWS S3:** create the bucket, then an IAM user with this policy, and use its access key. Leave `S3_ENDPOINT_URL` blank.

```json
{
  "Version": "2012-10-17",
  "Statement": [{
    "Effect": "Allow",
    "Action": ["s3:PutObject", "s3:GetObject", "s3:DeleteObject", "s3:ListBucket"],
    "Resource": ["arn:aws:s3:::BUCKET", "arn:aws:s3:::BUCKET/*"]
  }]
}
```

**Cloudflare R2:** create an R2 API token with Object Read & Write on the bucket. `S3_REGION=auto`, `S3_ENDPOINT_URL=https://<account-id>.r2.cloudflarestorage.com`.

**Backblaze B2:** create an application key for the bucket. `S3_REGION` is the region in the bucket's endpoint, `S3_ENDPOINT_URL=https://s3.<region>.backblazeb2.com`.

---

## Installation

```bash
sudo git clone https://github.com/<you>/<this-repo>.git /opt/pomelab
cd /opt/pomelab
sudo cp .env.example .env
sudo nano .env          # fill in the "Required" section, and the VPN if you have one
sudo ./setup.sh
```

Then work through `NEXT_STEPS.md` and re-run `sudo ./setup.sh` to see what is left. The Nextcloud part is:

1. **Enter the domain.** The AIO interface only listens on the server. From your computer, run `ssh -L 8080:127.0.0.1:8080 you@server`, browse to `https://localhost:8080` and accept the certificate warning. Never open it through the domain: HSTS would lock you out of port 8080 later. Enter `cloud.DOMAIN`. AIO skips its domain check (the tunnel blocks it) and starts Nextcloud.
2. **Turn on backups.** In the same interface, set the backup directory to `BORG_BACKUP_DIR` (`/opt/nextcloud/borg-backup` by default), save the backup password in a password manager, schedule daily backups for 03:00 and create the first one.
3. **Test the offsite copy:** `sudo systemctl start nextcloud-offsite-backup`, then `journalctl -u nextcloud-offsite-backup` should end with `Sync complete`.

---

## Cloudflare

`setup.sh` creates a tunnel named `TUNNEL_NAME` (the server's hostname by default) and on every run makes sure that:

- the tunnel's token is in `.env` for the `cloudflared` container;
- each app's route is in the tunnel's config, followed by a catch-all 404. Routes for other hostnames, such as ones you add in the dashboard, are kept;
- Sonarr, Radarr, Prowlarr, qBittorrent, SABnzbd and SSH each have a Cloudflare Access app allowing only `ACCESS_EMAIL`, created before their hostname is published. An existing app is left as it is, so changes you make to it in the dashboard are kept;
- each hostname has a proxied CNAME to the tunnel. A hostname that already has a different DNS record is never overwritten: it is skipped and listed in `NEXT_STEPS.md`.

Nextcloud is not behind Access because its desktop and mobile clients can't sign in through it. Jellyfin, Seerr, Audiobookshelf, ReadMeABook and Home Inventory use their own logins so their apps keep working too. For Home Inventory that also lets a phone open a scanned QR label straight away.

The `cf` CLI runs in a temporary `node` container, so the server doesn't need Node installed.

### SSH

`ssh.DOMAIN` reaches the server's SSH daemon through the tunnel, at the port and address `sshd` is configured with. `setup.sh` installs `openssh-server` if it is missing. Cloudflare Access sits in front, so you sign in to Access in a browser before SSH asks for your key, and the server needs no open port.

On your computer, install [cloudflared](https://developers.cloudflare.com/cloudflare-one/connections/connect-networks/downloads/) and add this to `~/.ssh/config`:

```
Host ssh.DOMAIN
  ProxyCommand cloudflared access ssh --hostname %h
```

Then `ssh you@ssh.DOMAIN` opens a browser for the Access code the first time, and works like normal SSH after that, including `-L` port forwarding for the AIO interface. Once it works you can close port 22 to the internet.

Once the user who ran `sudo ./setup.sh` has a key in `~/.ssh/authorized_keys`, `setup.sh` turns off password login with `/etc/ssh/sshd_config.d/10-pomelab.conf`. Until then it leaves passwords on and lists adding a key in `NEXT_STEPS.md`. This applies to every account on the server, so give other users keys first. To allow passwords again, delete that file and run `sudo systemctl reload ssh`.

Check [Cloudflare's terms](https://www.cloudflare.com/service-specific-terms-application-services/) before streaming a lot of video through the tunnel. To keep Jellyfin traffic at home off Cloudflare, see [LAN access](#lan-access).

---

## Media stack

### Paths

Every app sees the media tree at the same `/data` path, so there are no remote path mappings to maintain:

```
MEDIA_DATA_DIR/
├── torrents/{incomplete,complete}/
├── usenet/{incomplete,complete}/
└── media/{movies,tv,audiobooks,books}/
```

### VPN

All qBittorrent and SABnzbd traffic goes through the `gluetun` container, whose firewall blocks anything outside the VPN, including when the VPN drops. Set `VPN_SERVICE_PROVIDER` and its credentials in `.env`, following the [guide for your provider](https://github.com/qdm12/gluetun-wiki/tree/main/setup/providers), then re-run `setup.sh`.

- **No VPN configured:** qBittorrent, SABnzbd and Decluttarr don't start. Everything else runs normally.
- **On every run:** `setup.sh` compares qBittorrent's public IP with the server's and stops qBittorrent and SABnzbd if they match. They share gluetun's network, so they always have the same IP.
- **Port forwarding:** without a forwarded port, downloads still work but you reach fewer peers and seed less. Router port forwarding has no effect, because peers connect through the VPN. Use `VPN_PORT_FORWARDING=on` with a provider that supports it.

Only qBittorrent and SABnzbd use the VPN. Nextcloud, the tunnel and the other apps use your normal connection. In SABnzbd, still use your Usenet provider's SSL port.

### Audible

Libation downloads the audiobooks you own on Audible into `/data/media/audiobooks`, where Audiobookshelf picks them up. It has no web interface and only runs when you start it. Set `AUDIBLE_EMAIL` and `AUDIBLE_LOCALE` in `.env`, then sync whenever you want:

```bash
sudo ./scripts/audible-sync.sh
```

It downloads anything new, shows its progress and exits. The first run signs you in: Amazon won't accept a password from a script, so it prints a link instead. Open it, sign in, and paste the address your browser ends up on back into the terminal. Later runs reuse that sign-in.

To reuse an account from the Libation desktop app instead, copy its `AccountsSettings.json` (and `libation-master.key`, if it has one) into `MEDIA_CONFIG_DIR/libation/`.

Libation keeps its state in `MEDIA_CONFIG_DIR/libation/`: the Audible sign-in in `AccountsSettings.json`, and a database of your library and what it has already downloaded. To sign in again, delete only the sign-in:

```bash
sudo rm /opt/media/config/libation/AccountsSettings.json   # your MEDIA_CONFIG_DIR
sudo ./scripts/audible-sync.sh
```

Do this when:

- a sync fails because the sign-in has expired or Audible rejects it (the script points here when a sync fails);
- you change `AUDIBLE_EMAIL` or `AUDIBLE_LOCALE`. A new email signs in on its own, but the old account stays and keeps syncing until its file is deleted;
- you deregistered this device in your Amazon account.

Delete the whole `libation/` directory only to stop using Libation or to start over. That also deletes the database, so the next sync scans your whole library again and may download books that are already in Audiobookshelf a second time. Books already downloaded to `MEDIA_DATA_DIR` are kept either way.

### LAN access

The app ports listen on `127.0.0.1` by default. To reach them directly from home, for example so a TV streams from Jellyfin without going through Cloudflare, set `MEDIA_BIND_IP` to the server's LAN address and re-run `setup.sh`. Docker's published ports bypass `ufw`, so this exposes every app port to anything that can reach that address.

| App | Port |
|---|---|
| Jellyfin | 8096 |
| Seerr | 5055 |
| Audiobookshelf | 13378 |
| ReadMeABook | 3030 |
| Sonarr | 8989 |
| Radarr | 7878 |
| Prowlarr | 9696 |
| qBittorrent | 8090 |
| SABnzbd | 8085 |
| Home Inventory | 3000 |

Home Inventory only accepts sign-ins at `inventory.DOMAIN`, so keep using that address at home.

---

## Home Inventory

[Home Inventory](https://github.com/stonespren/home-inventory) keeps track of what is in the house and where, with QR labels for boxes, shelves and items. It runs as three containers: the app, Electric (which streams database changes to every open browser) and Postgres. Only the app has a port. The other two are only reachable on their own `inventory` Docker network.

- **First visit:** open `https://inventory.DOMAIN` and create your account. The first account becomes the admin, and admins add the rest of the household. There is no public sign-up.
- **Labels:** every printed QR label links to `https://inventory.DOMAIN/...`, so keep that hostname and `DOMAIN` for as long as the labels are in use.
- **Settings:** `INVENTORY_APP_NAME` and `INVENTORY_CURRENCY` in `.env`. Set the currency before entering any prices. Re-run `setup.sh` after changing them.
- **Data:** the database, photos and Electric's cache are in `INVENTORY_DATA_DIR` (`/opt/inventory` by default), and backed up daily. See [Backup and restore](#backup-and-restore).
- **HTTPS:** Cloudflare provides it, which the in-app barcode scanner needs, along with HTTP/2 for live sync.

---

## Updating

- **Media apps and cloudflared:** re-run `sudo ./setup.sh`. It pulls the latest images and recreates containers that changed.
- **A server set up before the media stack** (Nextcloud and cloudflared only, AWS CLI cron backup): pull, fill in the "Required" section of `.env` (your old values stay), then run `sudo ./scripts/prepare-existing-server.sh` and straight after it `sudo ./setup.sh`. The script renames the old S3 settings, sets `TUNNEL_NAME` so the existing tunnel is reused, removes the old cron job and removes the old Compose project's two containers so the new project can recreate them. Data, volumes and AIO's own containers are left alone, but Nextcloud is offline until `setup.sh` finishes.
- **Home Inventory:** pinned to one version, together with the Electric version it needs. To update, copy the `electricsql/electric` tag from the app's own `docker-compose.yml` at the release you want into `compose.yaml`, change the app's tag to match, and re-run `sudo ./setup.sh`. It applies database migrations when it starts. Take a backup first (`sudo systemctl start inventory-backup`).
- **Nextcloud:** in the AIO interface, click **Check for updates**. AIO backs up, updates and restarts its containers.
- **Debian:** security updates install automatically.

---

## Backup and restore

```
AIO, daily at the time you choose (03:00 suggested)
  └── BorgBackup → BORG_BACKUP_DIR  (local, encrypted, deduplicated)

systemd timer nextcloud-offsite-backup, daily at 04:00
  └── backup-to-s3.sh → s3://S3_BUCKET/S3_PREFIX/  (rclone mirror)

systemd timer media-config-backup, daily at 04:30
  └── backup-media-config.sh → restic → s3://S3_BUCKET/MEDIA_BACKUP_PREFIX/
        (MEDIA_CONFIG_DIR: encrypted, deduplicated, 7 daily, 4 weekly, 6 monthly)

systemd timer inventory-backup, daily at 05:00
  └── backup-inventory.sh → restic → s3://S3_BUCKET/INVENTORY_BACKUP_PREFIX/
        (database dump and photos: encrypted, deduplicated, 7 daily, 4 weekly, 6 monthly)
```

`backup-to-s3.sh` waits for a running AIO backup to finish, and refuses to mirror a directory that doesn't hold a Borg repository, so a wrong path can't wipe the offsite copy. Logs are in `journalctl -u nextcloud-offsite-backup`.

`backup-media-config.sh` backs up the media apps' settings and databases: Sonarr's and Radarr's lists of shows and movies, Jellyfin's users and watch history, Audiobookshelf's listening progress, Seerr's requests, indexer and Usenet settings, and Libation's Audible sign-in. Caches, logs, downloaded artwork and the apps' own backup zips are left out. The apps keep live databases there, so they are stopped while restic reads the folder, usually for a minute or two, and started again straight after. The first run uploads everything and keeps them stopped longer. It waits for a running Audible sync to finish. Logs are in `journalctl -u media-config-backup`.

`backup-inventory.sh` dumps the Home Inventory database with `pg_dump`, which reads a consistent copy while the app keeps running, and backs up the dump together with the photos. Electric's folder is only a cache and is rebuilt from the database. Logs are in `journalctl -u inventory-backup`.

Media files (`MEDIA_DATA_DIR`) are not backed up. They can be downloaded again from the lists in the settings backup.

Two things are needed to restore, and neither is in the backups: the Borg password (from the AIO interface) and `.env`, which holds the S3 keys, `MEDIA_BACKUP_PASSWORD` and `INVENTORY_BACKUP_PASSWORD`. Keep both in a password manager.

```bash
sudo ./scripts/backup-media-config.sh snapshots   # list the media settings snapshots
sudo systemctl start media-config-backup          # back up now
sudo ./scripts/backup-inventory.sh snapshots      # list the Home Inventory snapshots
sudo systemctl start inventory-backup             # back up now
```

### Restore on a new server

1. Clone this repo, copy your old `.env` (it must keep `MEDIA_BACKUP_PASSWORD` and `INVENTORY_BACKUP_PASSWORD`, the old API keys and `PUID`/`PGID` so the restored settings match, and `INVENTORY_AUTH_SECRET`), and run `sudo ./setup.sh`. Don't create a Home Inventory account yet: the restore replaces it.
2. `sudo ./scripts/backup-to-s3.sh restore` copies the archives from S3 into `BORG_BACKUP_DIR`.
3. Open the AIO interface over SSH, choose **Restore former AIO instance from backup**, and enter the backup directory and the Borg password.
4. `sudo ./scripts/backup-media-config.sh restore` stops the media apps, moves the settings `setup.sh` just created into `MEDIA_CONFIG_DIR/.pre-restore-<date>/`, restores the latest snapshot and starts the apps again. Add a snapshot ID from the `snapshots` list to restore an older one. Delete the `.pre-restore-*` folder once the apps look right.
5. `sudo ./scripts/backup-inventory.sh restore` stops Home Inventory, moves the data `setup.sh` just created into `INVENTORY_DATA_DIR/.pre-restore-<date>/`, loads the latest dump into a new database, restores the photos and starts it again. It takes a snapshot ID too. Delete the `.pre-restore-*` folder once the inventory looks right.
6. Re-download the media: in Sonarr and Radarr, run a search for all missing episodes and movies.

---

## Useful commands

Run these from the repo directory.

```bash
sudo docker compose ps                     # this repo's containers
sudo docker ps                             # including AIO's own containers
sudo docker compose logs -f sonarr         # one app's logs
sudo docker logs nextcloud-aio-nextcloud   # an AIO container's logs
sudo docker exec --user www-data nextcloud-aio-nextcloud php occ <command>
sudo docker compose restart jellyfin
systemctl list-timers nextcloud-offsite-backup media-config-backup inventory-backup
```

AIO starts its own containers (`nextcloud-aio-*`), which `docker compose` doesn't list or stop. Stop those from the AIO interface.

---

## Files

```
/opt/pomelab/                ← this repo
├── compose.yaml             ← every container
├── setup.sh                 ← installs and reconciles everything
├── scripts/
│   ├── audible-sync.sh          ← downloads new Audible purchases, when you run it
│   ├── configure-cloudflare.sh  ← tunnel, routes, DNS and Access (used by setup.sh)
│   ├── configure-media.sh       ← runs the media app steps in order (used by setup.sh)
│   ├── media/                   ← one script per app, plus shared helpers in common.sh
│   ├── backup-to-s3.sh          ← offsite copy and restore of Nextcloud's backups
│   ├── backup-media-config.sh   ← backup and restore of the media apps' settings
│   ├── backup-inventory.sh      ← backup and restore of Home Inventory
│   ├── s3-remote.sh             ← S3 connection shared by the backup scripts
│   └── prepare-existing-server.sh ← one-off prep for servers set up by the old version
├── .env                     ← your settings and secrets (chmod 600, not in git)
├── .env.example             ← template
└── NEXT_STEPS.md            ← what is left to do (generated, not in git)

/opt/nextcloud/{data,borg-backup}/   ← NEXTCLOUD_DATADIR, BORG_BACKUP_DIR
/opt/media/{config,data}/            ← MEDIA_CONFIG_DIR, MEDIA_DATA_DIR
/opt/inventory/{postgres,photos,electric,dump}/ ← INVENTORY_DATA_DIR
```

---

## Security notes

- **No inbound ports.** The tunnel connects outward, so the firewall needs no rules for any app. SSH also goes through the tunnel, so port 22 can be closed to the internet once `ssh.DOMAIN` works for you.
- **Admin apps and SSH are behind Cloudflare Access** as well as their own logins. SSH only accepts keys once you have added one. FlareSolverr has no login, so it is never published outside the Docker network.
- **The AIO interface is SSH-only.** It is bound to `127.0.0.1` and has no route through the tunnel.
- **qBittorrent and SABnzbd only run through the VPN.** A VPN hides your IP but doesn't change what you're allowed to download.
- **`.env` holds every secret** (Cloudflare and S3 keys, the media admin password, Home Inventory's database password and secrets, the backup passwords) and is `chmod 600`. Never commit it. The Cloudflare token can change your tunnel, DNS and Access apps, so keep it limited to this account and zone.
- **Home Inventory's first account becomes its admin**, and there is no other sign-up. Create yours as soon as `setup.sh` has published `inventory.DOMAIN`; `NEXT_STEPS.md` reminds you until an account exists. Its database and Electric are only reachable on their own Docker network.
- **The Borg password, `MEDIA_BACKUP_PASSWORD` and `INVENTORY_BACKUP_PASSWORD` are the only keys to your backups.** Keep them, and a copy of `.env`, in a password manager, not on the server alone.

---

## Troubleshooting

**Nextcloud's login page is blank or broken.** Turn off Rocket Loader: Cloudflare dashboard → your domain → Speed → Optimization → Content Optimization → Rocket Loader. It is off by default on new zones.

**Large uploads to Nextcloud fail.** Cloudflare limits a single request to 100 MB on the free plan. The Nextcloud desktop and web clients upload in chunks below that. Other clients may not.

**The AIO interface doesn't load.** Check your SSH tunnel (`ssh -L 8080:127.0.0.1:8080 you@server`) and that you are browsing to `https://localhost:8080`, not the domain.

**An app's address shows a Cloudflare error.** Check `sudo docker compose logs cloudflared` and that the tunnel is Healthy under Zero Trust → Networks → Tunnels. Then re-run `sudo ./setup.sh`, which repairs routes and DNS and lists anything it couldn't fix.

**A media app wasn't configured automatically.** Re-run `sudo ./setup.sh`. Completed steps are skipped and failed ones retried. The reason is in the output as a `WARN` line, and the manual alternative is in `NEXT_STEPS.md`.

**The Home Inventory backup fails.** `journalctl -u inventory-backup` shows the error. "inventory-postgres isn't running" means the database container is stopped: run `sudo docker compose up -d`. Restic's "wrong password or no key found" means `INVENTORY_BACKUP_PASSWORD` isn't the one the backups were made with.

**The offsite copy fails.** `journalctl -u nextcloud-offsite-backup` shows rclone's error. "Access Denied" usually means the key can't list the bucket.

**The media settings backup fails.** `journalctl -u media-config-backup` shows restic's error. "wrong password or no key found" means `MEDIA_BACKUP_PASSWORD` in `.env` isn't the one the backups were made with. A failed backup still starts the apps again. If one is down anyway, run `sudo docker compose up -d`.
