# Backup & restore

Backup and restore procedures for the any-sync docker-compose stack (garage
S3 blobs, MongoDB metadata, Redis, and the any-sync network keys).

Losing the stack's data makes the network unjoinable: MongoDB holds the
coordinator's account/space registry, `etc/` holds the network signing keys,
and garage holds the file blobs. This document defines the backup unit, the
target, and how to restore.

---

## Decision Log

**2026-11-12 — Backup unit and target (card A4).**

- **Backup unit = one consistent cold snapshot of the whole persistence set,
  taken by briefly stopping the stateful services.** Rationale: staging
  tolerates ~1–2 min of downtime; a cold copy is the only way to get garage
  meta+data, MongoDB, Redis and the any-sync network keys *mutually
  consistent* without per-component tooling; restores are a plain `tar -xf`.
- **Primary target = local directory `BACKUP_DIR`** (default
  `${PROJECT_DIR}/backups`, e.g. `/home/watson/anytype-staging/backups`),
  retention `BACKUP_RETENTION_DAYS=14`.
- **Off-host copy is supported but opt-in:** if `BACKUP_REMOTE` is non-empty
  and `rclone` is installed, each finished archive + `.sha256` is
  `rclone copy`ed there; otherwise a WARN line is logged. No credentials
  exist in this repository, so a real offsite target is a documented
  follow-up.
- **A logical `mongodump --archive --gzip` is also captured inside each
  snapshot** (via `docker compose exec -T mongo-1 mongodump --archive
  --gzip`), so MongoDB can be restored across image versions if ever needed.
  If mongo is not running (or the dump fails), the cold file snapshot is
  still taken and the MANIFEST records that the dump is missing.

## What is in a backup

One archive: `anytype-backup-YYYYmmddTHHMMSSZ.tar.zst` (gzip if `zstd` is
not installed) plus a `<name>.sha256` checksum file.

| # | Member | What it is |
|---|--------|-----------|
| 1 | `storage/` (name = `STORAGE_DIR` relative to the project) | garage data+meta, `mongo-1/`, `redis/`, `networkStore/` (node + coordinator + consensus state), `any-sync-node-N/`, `anyStorage/`, and `docker-generateconfig/` (network id, account keys, nodes.yml) |
| 2 | `etc/` (`CONFIG_DIR`) | generated any-sync configs **and the network signing keys** (the directory mounted into coordinator/consensus/filenode/sync nodes by `docker-compose.yml`). Losing this also makes clients unjoinable — which is why it is backed up alongside mongo. |
| 3 | `.env`, `docker-compose.yml`, `docker-compose.override.yml` | stack configuration (override is included when present) |
| 4 | `mongo.archive.gz` | logical `mongodump --archive --gzip` of `mongo-1` (skipped with a warning when mongo is not running) |
| 5 | `MANIFEST.txt` | timestamp, hostname, project dir, git rev (if available), snapshot mode (cold/hot), included paths, and `docker compose images` digests |

Paths are archived under names relative to the project directory (so a
restore is a plain `tar -xf` into a project layout). A `STORAGE_DIR` outside
the project is archived under its basename.

## Backup target

- `BACKUP_DIR` — where archives are written. Default: `./backups` relative to
  the project (i.e. `${PROJECT_DIR}/backups`). Set it in `.env` to put
  archives on a different mount.
- `BACKUP_RETENTION_DAYS` — archives older than this are pruned after each
  run. Default: `14`. Override per run with `--keep-days N`.
- `BACKUP_REMOTE` — optional rclone destination (e.g. `s3:bucket/anytype`).
  When set and `rclone` is available, every finished archive and its
  `.sha256` are copied there. **No offsite credentials live in this repo**;
  configuring a real destination is a follow-up.

## Running a backup

```bash
./scripts/backup.sh                 # cold snapshot (stops stateful services ~1-2 min)
./scripts/backup.sh --dry-run       # show what would happen, touch nothing
./scripts/backup.sh --keep-days 30  # prune with a custom retention for this run
./scripts/backup.sh --no-stop       # HOT copy — NOT the trusted backup unit (loud warning)
```

Behaviour:

1. Acquires an exclusive `flock` on `${BACKUP_DIR}/.lock` (restore uses the
   same lock) — a second concurrent run exits with code 2.
2. Preflight free-space check on the filesystem holding `BACKUP_DIR`:
   requires `avail > 1.2 × du -sb STORAGE_DIR`, else exit code 3.
3. Runs the logical `mongodump --archive --gzip` while the stack is still up
   (skipped with a warning if mongo is not running).
4. **Registers a restart trap, then** stops the stateful services:
   `mongo-1 redis garage any-sync-coordinator any-sync-filenode
   any-sync-node-1 any-sync-node-2 any-sync-node-3 any-sync-consensusnode`.
   The trap restarts them on *any* exit path, including failure.
5. Tars the members above (zstd if available, else gzip) into
   `${BACKUP_DIR}/anytype-backup-YYYYmmddTHHMMSSZ.tar.{zst,gz}`, writes the
   `.sha256`, and verifies the archive with `tar -t`.
6. Restarts the stateful services (trap).
7. Prunes archives older than the retention window (only files matching
   `anytype-backup-*.tar.*`, including `.sha256` sidecars).
8. Optionally copies archive + checksum to `BACKUP_REMOTE` via rclone.

The archive path is printed on **stdout as the last line** (all other output
goes to stderr), so: `ARCHIVE=$(./scripts/backup.sh)`.

**Exit codes:** `0` ok · `1` unexpected error · `2` lock held ·
`3` insufficient space · `4` archive/verify failure.

Suggested schedule (daily cold backup):

```cron
# m h dom mon dow
15 3 * * * cd /home/watson/anytype-staging && ./scripts/backup.sh >> /var/log/anytype-backup.log 2>&1
```

## Restoring

```bash
# In-place restore (default target = project dir): stops stateful services,
# preserves existing data as *.pre-restore-<ts> (never deleted), extracts the
# archive, then starts the full stack.
./scripts/restore.sh /path/to/anytype-backup-<ts>.tar.zst --force

# Scratch restore into an empty directory (services of the live stack are
# NOT touched):
./scripts/restore.sh /path/to/anytype-backup-<ts>.tar.zst --target /tmp/scratch

# Other flags:
#   --skip-start   in-place: do not (re)start the stack afterwards
#   --no-verify    skip the .sha256 check (only for a known-good archive whose
#                  checksum file was lost)
```

Behaviour:

1. Verifies `<archive>.sha256` (refuses to continue if missing or mismatched,
   unless `--no-verify`).
2. Confirms the archive contains `MANIFEST.txt`.
3. Refuses to write over a non-empty target `storage/` without `--force`.
   With `--force`, existing `storage/`, `etc/` and `.env` are **moved** to
   `*.pre-restore-<timestamp>` — never deleted.
4. In-place: stops the stateful services first (a trap restarts them if the
   script fails before the new stack is up), extracts, then
   `docker compose up -d` starts the full stack (unless `--skip-start`).
   Scratch: extracts files only; nothing is started.
5. Prints the restored `MANIFEST` for the record.

### Scratch restore — starting the restored stack

A scratch restore extracts **data, configs and .env only** — the archive
does not contain the repository code (`Dockerfile-any-sync-init`,
`docker-generateconfig/`, `garage/garage.toml`). Start it like this:

```bash
SCRATCH=/tmp/anytype-restore-verify
rm -rf "$SCRATCH" && mkdir -p "$SCRATCH"
# 1) code files from a fresh checkout / the live project:
cp -r docker-compose.yml Dockerfile-any-sync-init docker-generateconfig garage "$SCRATCH"/
# 2) restore the data on top:
./scripts/restore.sh "$ARCHIVE" --target "$SCRATCH"
# 3) if a stack is already running on this host, bump the published ports in
#    $SCRATCH/.env (see below), then:
cd "$SCRATCH" && docker compose up -d
# 4) confirm:
docker compose ps                     # mongo-1/garage/redis healthy, coordinator up
docker compose exec -T mongo-1 mongosh --quiet \
    --eval 'db.getSiblingDB("anysync").getCollectionNames()'   # registry restored
```

Port clash with a running stack: bump every `*_PORT`, `*_QUIC_PORT`,
`MONGO_1_PORT`, `REDIS_PORT` and the `127.0.0.1:80xx` metric/API addresses in
the restored `.env` (e.g. +1000). Note: `storage/docker-generateconfig/
nodes.yml` keeps the *original* advertised addresses, so `netcheck` (and
clients using the old `client.yml`) will report failures against a
port-remapped scratch stack until the address files are regenerated —
services themselves start and run normally. On a real new host with the same
port mapping, nothing needs bumping and netcheck goes green as usual.

### Cross-version MongoDB restore (using the embedded dump)

If the file snapshot is unusable (e.g. mongo image major version changed):

```bash
docker compose exec -T mongo-1 mongorestore --archive --gzip < mongo.archive.gz
```

(take `mongo.archive.gz` out of the archive first; `--archive` restores all
databases, including `anysync`.)

## Verification & acceptance exercise

Acceptance for card A4: *documented backup target + restore procedure,
exercised once — restore into a scratch dir and confirm the coordinator
starts.*

Exercise performed on **2026-11-12** on the staging host
(`PROJECT_DIR=/home/watson/anytype-staging`), real stack, real data:

1. `PROJECT_DIR=/home/watson/anytype-staging scripts/backup.sh --dry-run` —
   plan printed, nothing touched.
2. `PROJECT_DIR=/home/watson/anytype-staging scripts/backup.sh` — cold
   snapshot; stateful services stopped for the copy and restarted by the
   trap; staging healthy again afterwards.
3. Archive verified: `sha256sum -c`, `tar -t` listing, `MANIFEST.txt`
   inspected (members, git rev, image digests, cold mode, mongodump present).
4. Scratch restore into an empty scratch dir (code files copied, data
   restored, published ports bumped +1000 to coexist with the live stack),
   `docker compose up -d` in the scratch dir:
   - `mongo-1`, `garage`, `redis` healthy; `any-sync-coordinator` (and the
     other daemons) up and stable — **coordinator starts from the restored
     data**.
   - Restored MongoDB registry confirmed: `anysync` account/space
     collections present with the pre-backup data.
   - Scratch stack then torn down (`docker compose down`); live staging left
     untouched and healthy.

<!-- EXERCISE-LOG: append concrete commands/output summary here when re-run -->

## Troubleshooting

| Symptom | Meaning / action |
|---|---|
| `exit 2` on backup or restore | Another backup/restore holds `${BACKUP_DIR}/.lock`. Wait for it (or inspect the pid in the lock file). |
| `exit 3` | Not enough free space for `1.2 × storage size` on the `BACKUP_DIR` filesystem. Free space or point `BACKUP_DIR` elsewhere. |
| `exit 4` | `tar` or verification failed; the trap has already restarted the services. Investigate the logged tar output and re-run. |
| `WARN ... mongodump FAILED` in the log | The cold file snapshot is fine, but the archive lacks the logical mongo copy. Check `docker compose logs mongo-1`. |
| Services not running after a failed backup | The trap logs the exact command: `docker compose start <stateful services>`. |
| Restore refused: "target storage is not empty" | Pass `--force` — existing data is preserved as `*.pre-restore-<ts>`, never deleted. |
| `no checksum file … --no-verify` | The `.sha256` sidecar is missing. Re-copy the checksum, or use `--no-verify` only if the archive is otherwise known good. |
| Scratch stack: netcheck red / clients can't join | Port-remapped scratch keeps the original advertised addresses in `storage/docker-generateconfig/nodes.yml`; regenerate the network files or restore on the original port mapping. |

## Security notes

- Archives contain **network signing keys, S3/garage credentials (`.env`,
  `etc/.aws`)** — treat them as secrets: keep `BACKUP_DIR` owner-only
  (`chmod 700`) and never commit them.
- The off-host copy (`BACKUP_REMOTE`) must be a destination you trust and
  control; rclone credentials are configured on the host, not in this repo.
