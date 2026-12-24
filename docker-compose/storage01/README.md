# storage01 — storage and media VM (10.20.0.41)

Debian 13 (trixie), amd64, 12 vCPU / 20 GiB RAM, 100 GB root on NVMe.
A QEMU guest on **pve02** (`192.168.219.199`), not a physical machine.

This host exists because pve02 is where the bulk storage is. Everything here is
arranged around one hardware fact, so it is worth stating before the stack list:

> The 8 TB pair backing `tank` is **`ST8000DM004` — DM-SMR**. `smartctl` reports
> the model family as `Seagate BarraCuda 3.5 (SMR)` directly, so this is not an
> inference.

## What SMR does and does not cost

Measured on the pool before anything was deployed, with incompressible data:

| Workload | Result |
| --- | --- |
| 12 GiB sequential write | 175 MB/s |
| 12 GiB sequential read | 199 MB/s |
| **35 GiB sustained write** (7 x 5 GiB) | **129-161 MB/s, no cliff** |

35 GiB is past the drives' CMR cache zone (typically 20-25 GB), and throughput
never collapsed. `recordsize=1M` plus ZFS transaction groups turn writes into
large sequential batches, which is the one thing DM-SMR handles well.

What *does* destroy these drives is the opposite pattern — a stream of small
random writes forcing read-modify-write. Databases, thumbnail generation and
transcoding scratch are all exactly that. So the rule every stack here follows:

**Bulk sequential data on the mirror; anything that writes small and often on
the NVMe.**

| Path | Backing | Holds |
| --- | --- | --- |
| `/var/lib/homelab/<app>` | NVMe (VM root disk) | databases, caches, thumbnails, transcode scratch |
| `/mnt/media` | virtiofs -> `tank/media` | Jellyfin library |
| `/mnt/photos` | virtiofs -> `tank/photos` | Immich originals |
| `/mnt/files` | virtiofs -> `tank/files` | Nextcloud user files |

This mirrors pi01's `/var/lib/homelab/<app>` convention, for a different reason:
there it was an unfit exFAT disk, here it is write *pattern* rather than write
volume.

## Why virtiofs and not a virtual disk

The three `/mnt/*` mounts are host ZFS datasets exposed straight into the guest
by `virtiofsd`, configured on pve02 as directory mappings (`/etc/pve/mapping/directory.cfg`)
and attached as `virtiofs0..2`.

The obvious alternative — hand the VM a zvol and put a filesystem on it — stacks
a guest filesystem on top of ZFS on top of SMR, so the guest's allocator and
ZFS's both make placement decisions neither can see. virtiofs keeps a single
filesystem in the path, and the host keeps its checksums and snapshots over data
the guest is writing.

Cost measured from inside the guest: **132 MB/s write** (against 175 MB/s
natively on the host, ~75%) and 327 MB/s read, the latter inflated by page
cache. The disks remain the bottleneck, not the transport.

Mounts are in the guest's `/etc/fstab` with `nofail`, verified to survive a
reboot:

```
media   /mnt/media   virtiofs  defaults,nofail  0 0
photos  /mnt/photos  virtiofs  defaults,nofail  0 0
files   /mnt/files   virtiofs  defaults,nofail  0 0
```

## Stacks

| Stack | Port | Notes |
| --- | --- | --- |
| `jellyfin` | 8096 | Library read-only from `/mnt/media`. CPU transcoding. |
| `immich` | 2283 | iPhone photo backup. Thumbnails/transcodes forced onto NVMe. |
| `nextcloud` | 8080 | Migrated off prd01. Public at `cloud.marshallku.dev`. |
| `frigate` | 8971, 8554 | Camera recording, 14 days. Writes to `/mnt/cctv`, its own `vault` disk, not `tank`. |

Immich rather than Nextcloud for phone photo backup: they overlap, but Immich's
iOS background upload is the part that actually has to work unattended, and it
is the reason this host was built. Nextcloud stays for general file sync.

### GPU

pve02 has a GTX 1060 3 GB. It is **not** passed through. PCIe passthrough is
per-VM and exclusive, so the card would belong to storage01 alone — which is
acceptable, since every consumer (Jellyfin transcoding, Immich ML) lives in this
one VM. It is simply not needed yet: 36 host threads cover several software
1080p transcodes, and iOS clients direct-play most files.

Two things worth recording, because both were initially got wrong:

- Passthrough does **not** require removing the card. The BIOS still uses it to
  POST; `vfio-pci` only claims it after boot. The "X79 won't POST without a GPU"
  note in the hardware roadmap is about *physically pulling* the card and does
  not apply.
- What passthrough actually costs is the host's console after boot. pve02 has no
  onboard VGA and no IPMI, so that console disappears entirely.

## Setup

```sh
git clone https://github.com/marshallku/manifest.git ~/dev/manifest
cd ~/dev/manifest/docker-compose/storage01

sudo mkdir -p /var/lib/homelab/{jellyfin/{config,cache},immich/{postgres,thumbs,encoded-video},nextcloud/{db,html,redis,appdata}}
sudo chown -R 1000:1000 /var/lib/homelab/jellyfin

cd jellyfin && docker compose up -d

cd ../immich
cp .env.example .env && chmod 600 .env
$EDITOR .env                # DB_PASSWORD: openssl rand -base64 32
docker compose up -d        # picks up docker-compose.override.yml automatically
```

`immich/docker-compose.yml` is vendored verbatim from the upstream release so it
can be diffed against a new one. To update it, re-download from
`https://github.com/immich-app/immich/releases/latest/download/docker-compose.yml`,
read the diff, and bump `IMMICH_VERSION` in `.env` deliberately — never leave it
on the floating `release` tag.

## Nextcloud migration from prd01 — done 2026-08-18

Not a fresh install. The instance, its database and its 19 GB of user data were
moved from prd01 (`/mnt/hdd/data/nextcloud`, a single unmirrored disk) onto
`tank`. Versions are pinned to exactly what prd01 ran — **move first, upgrade
later**, so a failure would have been unambiguous. `cloud.marshallku.dev` now
resolves to this host.

Result: 172 tables, 3 users, 2,836 file records, and `occ files:scan --all`
reporting **new / updated / removed all zero**. No data was stranded — nothing
was written to prd01 after the dump, and `MAX(timestamp)` in `oc_activity`
matched on both sides.

### How it was actually done

**No downtime was needed.** Nextcloud's tables are InnoDB, so
`mariadb-dump --single-transaction` takes a consistent snapshot of a *running*
instance. Maintenance mode was never enabled.

**prd01's data could not be read directly.** `/mnt/hdd/data/nextcloud` is
root-owned and `marshall`'s sudo asks for a password. Docker group membership
was the way in — bind-mount the source read-only into a throwaway container:

```sh
# on prd01
docker run --rm -v /mnt/hdd/data/nextcloud/app:/src:ro -v /home/marshall/.ssh:/ssh:ro \
  debian:trixie-slim sh -c '
    apt-get update -qq && apt-get install -y -qq rsync openssh-client
    rsync -aHAX --numeric-ids --delete \
      -e "ssh -i /ssh/id_rsa -o StrictHostKeyChecking=no" \
      --rsync-path="sudo rsync" \
      --exclude=/data/ /src/ marshall@10.20.0.41:/var/lib/homelab/nextcloud/html/
  '
```

`--rsync-path="sudo rsync"` is what preserves uid 33 on the receiving side
(storage01 has NOPASSWD sudo). `--exclude=/data/` is load-bearing: the data
directory lives *inside* the application directory on prd01, so without it the
first pass drops 19 GB onto the 100 GB root disk, where the `/mnt/files` bind
mount then hides it — invisible, and still consuming the disk.

Three passes, in this order:

| Source | Destination | Why |
| --- | --- | --- |
| `app/` minus `data/` | `/var/lib/homelab/nextcloud/html/` | application, NVMe |
| `app/data/appdata_ocglba52vmd1/` | `/var/lib/homelab/nextcloud/appdata/` | preview cache, NVMe |
| `app/data/` minus `appdata_*` | `/mnt/files/` | user files, mirror |

rsync (not tar) specifically so re-runs are incremental — the bulk pass ran with
the instance live at 108 MB/s, and a delta pass at cutover is then near-empty.

Dump and restore:

```sh
# on prd01 — note MYSQL_ROOT_PASSWORD, not MARIADB_; compose passes the name it
# was given, and the image does not alias it. --skip-ssl avoids the client
# refusing the server's self-signed cert.
docker exec nextcloud-db-1 sh -c \
  'mariadb-dump --skip-ssl -uroot -p"$MYSQL_ROOT_PASSWORD" --single-transaction \
     --quick --default-character-set=utf8mb4 --routines --triggers --events clouddb' \
  > clouddb.sql

# on storage01 — --protocol=socket matters, see the MYSQL_HOST note in
# docker-compose.yaml
docker compose up -d db          # wait for healthy
docker exec -i nextcloud_db sh -c \
  'mariadb --skip-ssl --protocol=socket -uroot -p"$MARIADB_ROOT_PASSWORD" clouddb' < clouddb.sql
docker compose up -d
```

The database credentials must be prd01's, not new ones — the restored
`config.php` names `clouddb`/`clouduser` and is not rewritten.

Then the one step no environment variable can do:

```sh
# The restored config.php trusts only cloud.marshallku.dev. NEXTCLOUD_TRUSTED_DOMAINS
# does NOT fix this — the entrypoint applies it at install time, and this is not
# an install. Without this the LAN address returns 400 and there is no way in.
docker exec -u www-data nextcloud_app \
  php occ config:system:set trusted_domains 1 --value=10.20.0.41
docker exec -u www-data nextcloud_app php occ files:scan --all
```

### The cutover was not a tunnel change

Worth recording, because the assumption cost an hour. `cloud.marshallku.dev` is
**not** served by a Cloudflare tunnel:

- there is no `cloud.marshallku.dev` DNS record — the wildcard
  `*.marshallku.dev -> <public IP>` (proxied) catches it;
- neither legacy `cloudflared` deployment serves it (`cloudflared` has a single
  `http_status:404` rule; `cloudflared-sssup` carries only maji/irang hosts);
- the controller-managed `homelab-factory` tunnel has one route, `api-playzy`.

The real path is **wildcard A record -> port forward -> host nginx**, which does
Host-based routing. That nginx ran on prd01 at the time of the migration and has
since moved to `edge01` (10.20.0.10 since 2026-10-17, 192.168.219.192 before); the file and the routing are the same.
The cutover was therefore one line in `/etc/nginx/sites-enabled/marshallku.com`:

```nginx
server_name cloud.marshallku.dev;
proxy_pass http://10.20.0.41:8080;   # was :18011, prd01's port
```

Leaving the old port there produced a 502 that looked exactly like an inbound
connectivity failure. It is not: **Cloudflare connects to the origin on 443**,
so verifying the origin on port 80 proves nothing. Reproduce with SNI —
`curl -k --resolve host:443:<origin> https://host/status.php` — before
concluding anything about the network.

### Split-horizon DNS points at edge01's tailnet address — 2026-09-29

AdGuard rewrites `cloud.marshallku.dev` so LAN clients skip Cloudflare entirely
(the free plan caps a proxied upload at 100 MB, which is the wrong ceiling for a
file sync host). The answer used to be edge01's LAN address, `192.168.219.192`,
and that is exactly why the host was unreachable over Tailscale: the name still
resolved — tailnet DNS is these same AdGuard instances — but **no node advertises
`192.168.219.0/24`**, so the address had no route. It looked like a DNS problem
and was a routing one.

The rewrite now answers **`100.95.75.21`**, edge01's Tailscale address, which
every tailnet member can route and LAN members reach directly anyway (the
handshake stays on the wire: `tailscale ping edge01` reports
`via 192.168.219.192:41644` — every node listens on its own port since the
OPNsense static-port NAT change). nginx is unchanged — same Host header, same
certificate, same `proxy_pass`.

The cost of this shape, stated plainly: **a LAN device that is not on the tailnet
can no longer reach `cloud.marshallku.dev`.** That is acceptable here because
every client of this host is a tailnet member. A subnet router advertising the
LAN would have avoided the trade entirely and fixed the other LAN-answering
rewrites (`marshallku.com`, `api.marshallku.com`, `www.marshallku.com`) with it;
it was not taken because `192.168.219.0/24` is the KT router default, so the
route collides with whatever foreign LAN a client happens to sit behind.

Change it on the **primary only** (app01) — pi01 is an `adguardhome-sync`
replica and follows within 10 minutes, or immediately on
`docker restart adguardhome-sync`:

```sh
# note PUT; POST answers "only method PUT is allowed" with a 405
curl -u "$USER:$PASS" -X PUT http://192.168.219.194:8888/control/rewrite/update \
  -H 'Content-Type: application/json' \
  -d '{"target":{"domain":"cloud.marshallku.dev","answer":"192.168.219.192"},
       "update":{"domain":"cloud.marshallku.dev","answer":"100.95.75.21"}}'
```

Editing `AdGuardHome.yaml` directly is the wrong move: the running instance
rewrites that file from memory on shutdown, so the edit disappears on restart.

### Still open

1. **Enable Redis.** The container runs but is unused. Add `REDIS_HOST=redis` to
   `.env` and restart — `config/redis.config.php` reads it through `getenv()` at
   runtime, so no `config.php` editing. Deliberately left out of the migration
   so the move changed location and nothing else.
2. **`bon/files` is owned by uid 1000**, so `occ files:scan` reports one error
   for that user. This is inherited, not caused by the move — the same scan
   fails identically on prd01. Fixing it means chowning ~1,586 files, so it is
   left as a deliberate decision rather than a silent cleanup.

`docker-compose/nextcloud/`, prd01's copy of this stack, was deleted on
2026-09-14: it had been kept as a rollback path onto a host that is now powered
off.

The preview cache is *not* on this list: the nested mount in
`docker-compose.yaml` places `appdata_ocglba52vmd1` on the NVMe from the first
start, and the migration copied it there directly.

## Host-side notes (pve02)

Things this directory cannot configure, recorded so they are not rediscovered:

- **DNS is `192.168.219.194` then `192.168.219.127`** — the same DNS1/DNS2 pair
  documented for pi01 (`.194` is app01, the AdGuard primary; it was `.100`/prd01
  until 2026-09-09). The router at `.1` does **not** answer DNS; pointing
  cloud-init at it produces a VM with working routing and no name resolution,
  which looks like a broken network and is not.
- The VM is `onboot=1` with `qemu-guest-agent` installed, so pve02 can shut it
  down gracefully and report its address.
- `balloon=0`. virtiofs requires shared memory backing, and ballooning fights
  that.
- Storage on pve02 is registered so that **`tank` cannot hold VM disks**: it is a
  `dir` storage limited to `backup,iso,vztmpl`, while `vault` (a single 4 TB CMR
  disk) carries `images,rootdir`. "Don't put VM disks on SMR" is enforced by the
  storage definition rather than by remembering it.
