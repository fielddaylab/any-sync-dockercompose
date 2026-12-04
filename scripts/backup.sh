#!/usr/bin/env bash
# shellcheck shell=bash
# =============================================================================
# backup.sh — create one consistent cold snapshot of the any-sync stack.
#
# Usage:
#   ./scripts/backup.sh [--dry-run] [--no-stop] [--keep-days N]
#
#   --dry-run       print what would be done (no stop, no archive) and exit
#   --no-stop       hot copy: do NOT stop the stateful services first.
#                   LOUD WARNING: the snapshot may be internally inconsistent
#                   (mongo/redis/garage flush in-flight). Not the trusted
#                   backup unit — see docs/backup-restore.md.
#   --keep-days N   prune archives older than N days after this run
#                   (overrides BACKUP_RETENTION_DAYS)
#
# Exit codes:
#   0  success
#   1  unexpected error (bad state, compose failure, ...)
#   2  lock held by another backup/restore
#   3  not enough free space
#   4  archive creation or verification failed
#
# The archive path is printed on stdout as the LAST line (all other output
# goes to stderr), so:  ARCHIVE=$(./scripts/backup.sh)
# =============================================================================

set -euo pipefail

# --- flags ---------------------------------------------------------------------
DRY_RUN=0
NO_STOP=0
KEEP_DAYS=""

while [[ $# -gt 0 ]]; do
    case "$1" in
        --dry-run)    DRY_RUN=1; shift ;;
        --no-stop)    NO_STOP=1; shift ;;
        --keep-days)  shift; KEEP_DAYS="${1:?--keep-days needs a number}"; shift ;;
        -h|--help)    sed -n '3,26p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *)            echo "unknown argument: $1 (try --help)" >&2; exit 1 ;;
    esac
done

# shellcheck source=scripts/lib/backup-common.sh
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" >/dev/null 2>&1 && pwd)/lib/backup-common.sh"

[[ -n "$KEEP_DAYS" ]] || KEEP_DAYS="$BACKUP_RETENTION_DAYS"
[[ "$KEEP_DAYS" =~ ^[0-9]+$ ]] || die 1 "retention must be a non-negative number (got: $KEEP_DAYS)"

# --- preflight -------------------------------------------------------------------

acquire_lock

if [[ ! -d "$STORAGE_DIR" ]]; then
    die 1 "STORAGE_DIR does not exist: $STORAGE_DIR (is the stack set up?)"
fi

# Free-space preflight: the archive (even compressed) plus slack must fit on
# the filesystem that holds BACKUP_DIR. Require avail > 1.2 x apparent size.
# du exits non-zero when it cannot read part of the tree (e.g. 0600 service
# files such as mongo's); that means the tar below would fail too, so fail
# early with a clear hint.
DU_ERR="$(mktemp)"
if ! SIZE_BYTES="$(du -sb -- "$STORAGE_DIR" 2> "$DU_ERR" | awk 'END { print $1 }')"; then
    die 1 "could not measure $STORAGE_DIR — the user running the backup must be able to read the ENTIRE storage tree (this host's mongo data is root-only, so run as root):
$(sed 's/^/    /' "$DU_ERR" | head -n 5)"
fi
rm -f -- "$DU_ERR"
AVAIL_BYTES="$(df -Pk -- "$BACKUP_DIR" | awk 'NR==2 {print $4 * 1024}')"
REQUIRED_BYTES=$(( SIZE_BYTES + SIZE_BYTES / 5 ))
log "storage size: $SIZE_BYTES bytes; required: $REQUIRED_BYTES bytes; available: $AVAIL_BYTES bytes"
if [[ "$AVAIL_BYTES" -lt "$REQUIRED_BYTES" ]]; then
    die 3 "not enough free space in $BACKUP_DIR (need ~$REQUIRED_BYTES, have $AVAIL_BYTES)"
fi

TS="$(date -u '+%Y%m%dTH%M%SZ')"
ARCHIVE_NAME="anytype-backup-$TS.tar.$BACKUP_EXT"
ARCHIVE="$BACKUP_DIR/$ARCHIVE_NAME"

if [[ "$DRY_RUN" == 1 ]]; then
    log "dry run — nothing will be done"
    log "  storage          : $STORAGE_DIR"
    log "  config dir       : $CONFIG_DIR"
    log "  env/compose      : $PROJECT_DIR/.env, $COMPOSE_FILE (+ override if present)"
    log "  services stopped : ${STATEFUL_SERVICES[*]}"
    log "  mongodump        : via $MONGO_SERVICE (skipped if not running)"
    log "  archive          : $ARCHIVE"
    log "  retention        : prune older than $KEEP_DAYS days"
    log "  off-host copy    : ${BACKUP_REMOTE:-<disabled>}"
    exit 0
fi

TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/anytype-backup.XXXXXX")"
cleanup_tmp() { rm -rf -- "$TMP_DIR"; }
trap cleanup_tmp EXIT

# --- logical mongo dump (while the stack is still running) --------------------------

# True when $MONGO_SERVICE currently has a running container.
mongo_running() {
    local out
    if out="$(compose ps --status running --quiet "$MONGO_SERVICE" 2>/dev/null)"; then
        [[ -n "$out" ]]
    elif out="$(compose ps --filter status=running --quiet "$MONGO_SERVICE" 2>/dev/null)"; then
        [[ -n "$out" ]]   # older compose without the --status flag
    else
        return 1
    fi
}

MONGODUMP_FILE=""
if [[ "$NO_STOP" != 1 ]]; then
    if mongo_running; then
        log "running logical mongo dump (mongodump --archive --gzip)..."
        if (cd -- "$PROJECT_DIR" && "$COMPOSE" exec -T "$MONGO_SERVICE" mongodump --archive --gzip) \
                > "$TMP_DIR/mongo.archive.gz" 2> "$TMP_DIR/mongo.dump.log"; then
            MONGODUMP_FILE="mongo.archive.gz"
            log "mongo dump ok: $(du -h -- "$TMP_DIR/mongo.archive.gz" | awk '{print $1}')"
        else
            warn "mongodump FAILED — continuing WITHOUT the logical copy."
            warn "the cold file snapshot is still taken, but the archive has no cross-version mongo restore path."
            sed 's/^/    mongodump: /' "$TMP_DIR/mongo.dump.log" >&2 || true
            MONGODUMP_FILE=""
        fi
    else
        warn "$MONGO_SERVICE is not running — skipping the logical mongo dump (cold file snapshot only)"
    fi
fi

# --- stop stateful services (register the restart trap BEFORE stopping) ----------------

STOPPED=0
on_exit() {
    if [[ "$STOPPED" == 1 && "$NO_STOP" != 1 ]]; then
        log "restarting stateful services..."
        if compose start "${STATEFUL_SERVICES[@]}" > /dev/null 2>&1; then
            log "stateful services restarted"
        else
            warn "FAILED to restart one or more stateful services — run: (cd $PROJECT_DIR && $COMPOSE start ${STATEFUL_SERVICES[*]})"
        fi
    fi
    rm -rf -- "$TMP_DIR"
}
trap on_exit EXIT

if [[ "$NO_STOP" == 1 ]]; then
    warn "==============================================================================="
    warn "--no-stop: taking a HOT copy. Services are NOT stopped."
    warn "mongo/redis/garage may be flushing in-flight state; the snapshot is NOT"
    warn "guaranteed internally consistent. Do not treat this archive as the trusted"
    warn "backup unit (see docs/backup-restore.md, Decision Log)."
    warn "==============================================================================="
else
    log "stopping stateful services: ${STATEFUL_SERVICES[*]}"
    if ! compose stop "${STATEFUL_SERVICES[@]}" > /dev/null 2>&1; then
        die 1 "docker compose stop failed for: ${STATEFUL_SERVICES[*]}"
    fi
    STOPPED=1
fi

# --- MANIFEST ---------------------------------------------------------------------

{
    echo "anytype-backup MANIFEST"
    echo "created_utc:       $(date -u '+%Y-%m-%dT%H:%M:%SZ')"
    echo "hostname:          $(hostname 2>/dev/null || echo n/a)"
    echo "project_dir:       $PROJECT_DIR"
    echo "git_rev:           $(git -C "$PROJECT_DIR" rev-parse --short HEAD 2>/dev/null || echo n/a)"
    if [[ "$NO_STOP" == 1 ]]; then
        echo "snapshot_mode:     HOT copy (--no-stop) — not the trusted backup unit"
    else
        echo "snapshot_mode:     cold (stateful services stopped during the copy)"
    fi
    echo "storage_dir:       $STORAGE_DIR"
    echo "config_dir:        $CONFIG_DIR"
    echo "backup_dir:        $BACKUP_DIR"
    echo "retention_days:    $KEEP_DAYS"
    echo "remote_copy:       ${BACKUP_REMOTE:-<disabled>}"
    echo "mongo_service:     $MONGO_SERVICE"
    if [[ -n "$MONGODUMP_FILE" ]]; then
        echo "mongodump:         included ($MONGODUMP_FILE)"
    else
        echo "mongodump:         not included (service not running or dump failed)"
    fi
    echo "stateful_services: ${STATEFUL_SERVICES[*]}"
    echo
    echo "archive members:"
    for p in "$STORAGE_DIR" "$CONFIG_DIR" "$PROJECT_DIR/.env" "$PROJECT_DIR/docker-compose.yml" "$PROJECT_DIR/docker-compose.override.yml"; do
        [[ -e "$p" ]] || continue
        suffix=""
        [[ -d "$p" ]] && suffix="/"
        echo "  $(archive_member_name "$p")$suffix"
    done
    [[ -n "$MONGODUMP_FILE" ]] && echo "  $MONGODUMP_FILE"
    echo "  MANIFEST.txt"
    echo
    echo "images (docker compose images):"
    (compose images 2>/dev/null || echo "  n/a (docker unavailable)") | sed 's/^/  /'
} > "$TMP_DIR/MANIFEST.txt"

# --- tar ---------------------------------------------------------------------------
#
# Each included path is archived under a name relative to PROJECT_DIR when
# possible ("storage", "etc", ".env", ...); a path outside the project is
# archived under its basename. tar supports several -C <dir> <name> groups.

MEMBERS=()
add_member() {
    local p="$1" name base
    if [[ ! -e "$p" ]]; then
        warn "skipping (not present): $p"
        return 0
    fi
    name="$(archive_member_name "$p")"
    if [[ "$name" == .. || "$name" == ../* ]]; then
        # path outside the project: member = basename, base = its parent dir
        name="$(basename -- "$p")"
        base="$(dirname -- "$p")"
    else
        base="$PROJECT_DIR"
    fi
    MEMBERS+=(-C "$base" "$name")
}
add_member "$STORAGE_DIR"
add_member "$CONFIG_DIR"
add_member "$PROJECT_DIR/.env"
add_member "$PROJECT_DIR/docker-compose.yml"
add_member "$PROJECT_DIR/docker-compose.override.yml"
if [[ -n "$MONGODUMP_FILE" ]]; then
    MEMBERS+=(-C "$TMP_DIR" "$MONGODUMP_FILE")
fi
MEMBERS+=(-C "$TMP_DIR" "MANIFEST.txt")

log "creating archive: $ARCHIVE"
if ! tar "${TAR_COMPRESS[@]}" -cf "$ARCHIVE" "${MEMBERS[@]}" 2> "$TMP_DIR/tar.log"; then
    cat "$TMP_DIR/tar.log" >&2
    die 4 "tar failed while creating $ARCHIVE"
fi
log "archive size: $(du -h -- "$ARCHIVE" | awk '{print $1}')"

# --- checksum ------------------------------------------------------------------------

( cd -- "$BACKUP_DIR" && sha256sum -- "$ARCHIVE_NAME" > "$ARCHIVE_NAME.sha256" )
log "wrote $BACKUP_DIR/$ARCHIVE_NAME.sha256"

# --- verify archive integrity -----------------------------------------------------------

log "verifying archive (tar -t)..."
if ! tar "${TAR_COMPRESS[@]}" -tf "$ARCHIVE" > /dev/null 2> "$TMP_DIR/tarverify.log"; then
    cat "$TMP_DIR/tarverify.log" >&2
    die 4 "archive verification FAILED for $ARCHIVE (services are restarted by the exit trap)"
fi

# --- prune old archives ------------------------------------------------------------------

PRUNED="$(find "$BACKUP_DIR" -maxdepth 1 -type f -name 'anytype-backup-*.tar.*' -mtime +"$KEEP_DAYS" -print -delete | wc -l)"
if [[ "$PRUNED" -gt 0 ]]; then
    log "pruned $PRUNED file(s) older than $KEEP_DAYS days"
fi

# --- optional off-host copy ------------------------------------------------------------------

if [[ -n "$BACKUP_REMOTE" ]]; then
    if command -v rclone >/dev/null 2>&1; then
        log "copying archive to remote: $BACKUP_REMOTE"
        rclone copy -- "$ARCHIVE" "$BACKUP_REMOTE" || die 1 "rclone copy of $ARCHIVE to $BACKUP_REMOTE failed"
        rclone copy -- "$BACKUP_DIR/$ARCHIVE_NAME.sha256" "$BACKUP_REMOTE" || warn "rclone copy of .sha256 failed"
        log "remote copy done"
    else
        warn "BACKUP_REMOTE is set but rclone is not installed — skipping off-host copy"
    fi
else
    warn "no off-host copy: set BACKUP_REMOTE (rclone destination) in .env to also keep a copy off this host"
fi

log "backup complete"
printf '%s\n' "$ARCHIVE"
