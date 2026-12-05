# docker-volume-backup

Scheduled [restic](https://restic.net) backups of a mounted folder, for any restic backend
(including Google Drive and others via rclone). It can stop containers during the backup for a
consistent copy and always starts them again, even if the backup fails.

## Features

- Real cron scheduling (busybox `crond`): `BACKUP_CRON`, `PRUNE_CRON`, `CHECK_CRON` with full 5-field
  syntax (`*/15`, `1-5`, `0,30`, …), in the container's `TZ`.
- Jobs never overlap (file lock); stale restic locks are cleared before each job.
- Repository is created automatically (`restic init`) on first start.
- Checks the repository is reachable **before** stopping containers.
- Stops `DOCKER_STOP_CONTAINERS` during the backup and always starts them again.
- `PRE_BACKUP_CMD` / `POST_BACKUP_CMD` hooks (e.g. a database dump instead of stopping a container).
- Failure alerts to a webhook (`NOTIFY_URL`), optionally success too.
- Correct exit codes; manual commands for backup, prune, check, snapshots, restore and any restic command.
- Pinned Alpine base image, multi-arch (amd64/arm64).

## Environment variables

| Variable | Required | Description |
| --- | --- | --- |
| `RESTIC_REPOSITORY` | yes | e.g. `rclone:gdrive:/myapp`, `s3:…`, `/repo` |
| `RESTIC_PASSWORD` | yes | Repository password. Put it in `.env`, not in the compose file. |
| `BACKUP_CRON` | | Backup schedule, e.g. `0 21 * * *` |
| `PRUNE_CRON` | | Schedule for `restic forget $RESTIC_FORGET_ARGS` |
| `CHECK_CRON` | | Schedule for `restic check $RESTIC_CHECK_ARGS` |
| `RESTIC_FORGET_ARGS` | | e.g. `--prune --keep-daily 7 --keep-weekly 4 --keep-monthly 6` |
| `RESTIC_CHECK_ARGS` | | e.g. `--read-data-subset=10%` (or `--read-data` for small repos) |
| `RESTIC_JOB_ARGS` | | Extra `restic backup` args, e.g. `--exclude '*.log' --tag app` |
| `RESTIC_INIT_ARGS` | | Extra `restic init` args |
| `BACKUP_PATHS` | | Space-separated paths to back up. Default `/data/backup` |
| `DOCKER_STOP_CONTAINERS` | | Comma-separated container names to stop during the backup (needs `docker.sock`) |
| `STOP_WAIT_SECONDS` | | Wait after stopping containers. Default `10` |
| `PRE_BACKUP_CMD` | | Shell command before the backup; if it fails the backup is skipped |
| `POST_BACKUP_CMD` | | Shell command after the backup (always runs; `BACKUP_STATUS` = exit code) |
| `NOTIFY_URL` | | Webhook URL; gets `POST {"text": "..."}` on failure (Slack/Mattermost/Google Chat compatible) |
| `NOTIFY_ON_SUCCESS` | | `true` to also notify on success |
| `HOSTNAME_TAG` | | restic `--host`. Default: container hostname. **Set it** (or `hostname:` in compose) so restic finds the previous snapshot after the container is recreated. |
| `RUN_ON_STARTUP` | | `true` = run backup, prune and check once at start (only those with a schedule) |
| `TZ` | | Timezone, e.g. `Asia/Karachi` |

## Docker Compose example

```yaml
services:
  backup:
    image: zeeemughal/docker-volume-backup:2   # pin a version (or a digest)
    restart: unless-stopped
    depends_on: [mysql]
    environment:
      - TZ=Asia/Karachi
      - HOSTNAME_TAG=myserver-mysql
      - RESTIC_REPOSITORY=rclone:gdrive:/mysql
      - RESTIC_PASSWORD=${RESTIC_PASSWORD}          # from .env (chmod 600)
      - BACKUP_CRON=0 2 * * *
      - PRUNE_CRON=30 2 * * *
      - RESTIC_FORGET_ARGS=--prune --keep-daily 7 --keep-weekly 4 --keep-monthly 6
      - CHECK_CRON=0 4 * * 0
      - RESTIC_CHECK_ARGS=--read-data-subset=10%
      - DOCKER_STOP_CONTAINERS=mysql-container
      # - NOTIFY_URL=https://hooks.example.com/...
    volumes:
      - mysql_data:/data/backup:ro
      - /var/run/docker.sock:/var/run/docker.sock   # only needed for DOCKER_STOP_CONTAINERS
      - ~/.config/rclone:/root/.config/rclone        # only needed for rclone: repositories

  mysql:
    image: mysql:8.0
    container_name: mysql-container
    volumes:
      - mysql_data:/var/lib/mysql

volumes:
  mysql_data:
```

## Manual commands

```bash
docker compose exec backup /backup.sh backup        # back up now
docker compose exec backup /backup.sh snapshots     # list snapshots
docker compose exec backup /backup.sh prune         # apply RESTIC_FORGET_ARGS now
docker compose exec backup /backup.sh check         # check the repository now
docker compose exec backup /backup.sh restic stats  # any restic command
```

## Restore

The backup service mounts the data read-only, so restore with a one-off container that mounts it
read-write. Stop the app first; restic recreates the full path (`/data/backup/...`), so restore to `/`:

```bash
docker compose stop mysql
docker run --rm --env-file .env \
  -e RESTIC_REPOSITORY=rclone:gdrive:/mysql \
  -v <project>_mysql_data:/data/backup \
  -v ~/.config/rclone:/root/.config/rclone \
  zeeemughal/docker-volume-backup:2 restore latest /     # or a snapshot ID instead of "latest"
docker compose start mysql
```

To inspect a backup without touching the app, restore into a temporary folder instead
(`-v "$PWD/restore:/restore" … restore latest /restore`); files land in `./restore/data/backup/`.

## Security notes

- Mounting `docker.sock` gives the container root-equivalent access to the host. Only mount it when
  you use `DOCKER_STOP_CONTAINERS`, and pin the image version or digest.
- The rclone config holds a token for your storage. Use a narrow scope (e.g. Google Drive `drive.file`)
  and one token per host.
- Keep a copy of `RESTIC_PASSWORD` outside the system being backed up — without it the backup cannot be restored.

## Upgrading from v1

All v1 variables keep working. Differences: prune and check now actually run on their schedules
(v1 only ran them at startup), cron supports full syntax, failures return non-zero exit codes, and
the app is not stopped when the repository is unreachable. Set `HOSTNAME_TAG` to keep incremental
backups fast across container recreations.
