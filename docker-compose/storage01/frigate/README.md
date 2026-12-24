# frigate — camera recording (storage01)

Records the Tapo cameras around the clock, with sound, and keeps 14 days. Object
detection is off: Home Assistant already gets person detection from the camera itself.

```
camera --stream1 (HD)--> go2rtc --> recording (video copied, sound to AAC) --> /mnt/cctv
       --stream2 (SD)--> go2rtc --> motion marks on the timeline
                           |
                           +--> web UI (8971), Home Assistant (8554)
```

go2rtc opens each camera stream once and everything else reads from go2rtc, so
point other viewers at Frigate, not at the camera.

| Path | Backing | Holds |
| --- | --- | --- |
| `/mnt/cctv/frigate` | `vault` HDD, 1000 GiB virtual disk | recordings, exports |
| `/var/lib/homelab/frigate` | NVMe | SQLite DB, users, JWT secret |

| Port | Why it is open |
| --- | --- |
| 8971 | Web UI and API, login required. Plain HTTP, because Home Assistant rejects Frigate's self-signed certificate. |
| 8554 | RTSP restream for Home Assistant's live view, login from `.env`. |

Port 5000 is the same API **without a login**. Do not publish it.

## Disk estimate

Assumes 2 Mbps of video per HD stream, which is a guess until step 5 measures it, plus
at most 48 kbps of sound. Usage scales linearly with the real bitrate.

| Cameras | Per day | 14 days |
| --- | --- | --- |
| 1 | 22 GB | 0.31 TB |
| 4 | 88 GB | 1.24 TB |

The disk holds about 1 TB after ext4 overhead: three cameras for the full 14 days,
or four for about 11. When less than an hour of space is left Frigate deletes the
oldest recordings, so running short means fewer days, not a stopped recorder.

There is no second copy of the recordings. Export a clip and move it elsewhere to
keep it.

## Setup

### 1. Disk

From the `infra` repo:

```sh
cd tofu && tofu plan        # expect one in-place change: scsi1 added to storage01
tofu apply

cd .. && scp bootstrap/data-disk.sh marshall@10.20.0.41:/tmp/
ssh marshall@10.20.0.41
lsblk                       # expect a new, empty 1000G disk
sudo bash /tmp/data-disk.sh cctv /mnt/cctv \
  defaults,noatime,nofail,x-systemd.before=docker.service,x-systemd.device-timeout=30s
```

If the disk does not show up in `lsblk`, reboot the VM. That stops Jellyfin, Immich
and Nextcloud too.

```sh
findmnt /mnt/cctv           # must print the new disk before you go on
sudo mkdir -p /mnt/cctv/frigate /var/lib/homelab/frigate
```

`/mnt/cctv/frigate` must exist only on that disk. It is the guard: when the disk is
not mounted the directory is missing and the container refuses to start.

### 2. Camera account

In the Tapo app, open the camera, then Settings → Advanced Settings → Camera
Account. Create an account with letters and digits only. This is not the TP-Link
login.

TP-Link says that using every storage method at once (SD card, Tapo Care and RTSP)
disables the camera account. If the stream refuses the login later, check that first.

### 3. `.env`

```sh
cd ~/dev/manifest && git pull
cd docker-compose/storage01/frigate
cp .env.example .env && chmod 600 .env
$EDITOR .env
```

### 4. Start

```sh
docker compose up -d
docker compose logs frigate | grep -A1 "User: admin"    # first start only
```

Log in at `http://10.20.0.41:8971` with that password and change it under Settings →
Users.

### 5. Verify

```sh
docker compose ps                                        # healthy
docker compose exec frigate df -h /media/frigate         # the 1000G disk, not the root disk
sudo find /mnt/cctv/frigate/recordings -name '*.mp4' | tail -3     # new file every 10 s
```

After a day, `sudo du -sh /mnt/cctv/frigate/recordings` gives the real daily figure
for the table above.

### 6. Home Assistant

The integration needs MQTT, so turn that on first:

1. Add a Mosquitto login for Frigate and put it in `.env` as `FRIGATE_MQTT_USER`
   and `FRIGATE_MQTT_PASSWORD`.
2. Set `mqtt.enabled: true` in `config.yml`, commit, pull on storage01, then
   `docker compose up -d --force-recreate`.
3. In Frigate, Settings → Users, add a user for Home Assistant.
4. In Home Assistant, install **Frigate** from HACS, restart, and add the
   integration with URL `http://10.20.0.41:8971` and that user.
5. In the integration's options (advanced mode), set the RTSP URL template. Without
   it live view fails, because the default URL carries no login:

   ```
   rtsp://<FRIGATE_RESTREAM_USER>:<FRIGATE_RESTREAM_PASSWORD>@10.20.0.41:8554/{{ name }}
   ```

Home Assistant's network must be allowed to reach storage01 on 8971 and 8554.

## Adding camera 2

1. Give the camera a fixed address, and create the **same** camera account on it as
   on the first one. `.env` then stays as it is.
2. In `config.yml`, copy the `living_room` and `living_room_sub` entries under
   `go2rtc.streams`, and the `living_room` block under `cameras`. Rename all of them
   and change the IP.
3. Check, commit, pull on storage01, and recreate:

   ```sh
   docker compose run --rm --no-deps --entrypoint python3 -w /opt/frigate frigate \
     -u -m frigate --validate-config
   docker compose up -d --force-recreate
   ```

   Read the validation output, not the exit code: an invalid config prints its errors
   and still exits 0.

The shared memory setting covers eight cameras. The disk covers three at 14 days.

## Changing things

- **Settings are edited in `config.yml`, not in the web UI.** The file is mounted
  read-only, so saving there fails. Frigate logs `Config file is read-only, unable to
  migrate` at every start for the same reason; it is harmless while `version` in
  `config.yml` matches the image. When upgrading, read the release notes and update
  the file by hand.
- **Sound** is recorded, but Frigate does not analyse it (audio detection is off). It
  adds at most 0.5 GB per camera per day and about 1% of a CPU core for the AAC
  conversion. A camera that sends no sound still records normally. To stop recording
  sound, set the `record` preset in `config.yml` to `preset-record-generic`, then
  commit, pull and recreate as in step 3 of "Adding camera 2". Recordings already made
  keep their sound until they expire.
- **Object detection**: set `detect.enabled: true`. The default detector runs on the
  CPU, which is fine for a trial; choose a real one before relying on it. The GTX 1060
  is already shared by Jellyfin and Immich in 3 GB.
