#!/usr/bin/env bash
# shellcheck shell=bash
# shellcheck disable=SC2034  # vars are consumed by the scripts that source this file
# =============================================================================
# backup-common.sh — shared helpers for scripts/backup.sh and scripts/restore.sh
#
# Sourced by both scripts AFTER they have run `set -euo pipefail`.
#
# Layout: this file lives in <project>/scripts/lib/, so the project root
# (the directory containing docker-compose.yml) is two levels up. Tests may
# pre-set PROJECT_DIR to point at a different checkout.
# =============================================================================

# --- logging -----------------------------------------------------------------

log() { printf '%s %s\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" "$*" >&2; }
warn() { log "WARN: $*"; }
die() { # die <exit-code> <message...>
    local code="$1"; shift
    log "ERROR: $*"
    exit "$code"
}

# --- project root --------------------------------------------------------------

if [[ -z "${PROJECT_DIR:-}" ]]; then
    PROJECT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." >/dev/null 2>&1 && pwd)" \
        || die 1 "cannot determine project directory from script location"
fi
COMPOSE_FILE="$PROJECT_DIR/docker-compose.yml"
[[ -f "$COMPOSE_FILE" ]] || die 1 "docker-compose.yml not found (looked in $COMPOSE_FILE)"

# Compose command. Overridable so tests can inject a fake (COMPOSE_CMD="...").
COMPOSE="${COMPOSE_CMD:-docker compose}"

# Run a compose command from the project directory (so .env is picked up).
compose() { (cd -- "$PROJECT_DIR" && "$COMPOSE" "$@"); }

# --- .env ---------------------------------------------------------------------

if [[ -f "$PROJECT_DIR/.env" ]]; then
    # Same pattern as docker-generateconfig/init.sh: .env is a KEY=VALUE file
    # with shell-compatible quoting.
    set -a
    # shellcheck disable=SC1091  # path depends on PROJECT_DIR at runtime
    . "$PROJECT_DIR/.env"
    set +a
else
    warn "no .env in $PROJECT_DIR — using built-in defaults"
fi

# --- paths and settings ----------------------------------------------------------

# Resolve a possibly-relative path against PROJECT_DIR.
resolve_path() {
    case "$1" in
        /*) printf '%s' "$1" ;;
        *)  printf '%s/%s' "$PROJECT_DIR" "$1" ;;
    esac
}

# Where all service data volumes live (garage, mongo, redis, any-sync nodes).
STORAGE_DIR="$(resolve_path "${STORAGE_DIR:-./storage}")"
# Generated any-sync configs + network keys (dir mounted into the
# coordinator/consensus/filenode/sync nodes; see docker-compose.yml volumes).
CONFIG_DIR="$(resolve_path "${CONFIG_DIR:-./etc}")"
# Local backup target.
BACKUP_DIR="$(resolve_path "${BACKUP_DIR:-./backups}")"
BACKUP_RETENTION_DAYS="${BACKUP_RETENTION_DAYS:-14}"
# Optional off-host copy destination for rclone (e.g. "s3:bucket/path").
BACKUP_REMOTE="${BACKUP_REMOTE:-}"

# --- stateful services -----------------------------------------------------------
#
# Every long-running service in docker-compose.yml that persists state under
# STORAGE_DIR (derived from the volume list in docker-compose.yml):
#
#   mongo-1               ${STORAGE_DIR}/mongo-1
#   redis                 ${STORAGE_DIR}/redis
#   garage                ${STORAGE_DIR}/garage
#   any-sync-coordinator  ${STORAGE_DIR}/networkStore/any-sync-coordinator
#   any-sync-filenode     ${STORAGE_DIR}/networkStore/any-sync-filenode
#   any-sync-node-1/2/3   ${STORAGE_DIR}/any-sync-node-N,
#                         ${STORAGE_DIR}/anyStorage/any-sync-node-N,
#                         ${STORAGE_DIR}/networkStore/any-sync-node-N
#   any-sync-consensusnode ${STORAGE_DIR}/networkStore/any-sync-consensusnode
#
# Excluded on purpose:
#   - netcheck: only reads ${STORAGE_DIR}/docker-generateconfig (monitor loop,
#     holds no state of its own);
#   - s3-guard / any-sync-init / any-sync-coordinator_bootstrap: one-shot
#     "restart: no" generators, not running daemons.
STATEFUL_SERVICES=(
    mongo-1
    redis
    garage
    any-sync-coordinator
    any-sync-filenode
    any-sync-node-1
    any-sync-node-2
    any-sync-node-3
    any-sync-consensusnode
)

# The mongo service name (used for the logical dump).
MONGO_SERVICE="mongo-1"

# --- single-instance lock ---------------------------------------------------------
#
# An exclusive flock on $BACKUP_DIR/.lock. Used by BOTH backup and restore so a
# restore can never race a backup over the same storage.
# Exit code 2 means "lock already held by another instance".
LOCK_FILE=""
acquire_lock() {
    mkdir -p -- "$BACKUP_DIR"
    LOCK_FILE="$BACKUP_DIR/.lock"
    exec 200>>"$LOCK_FILE"
    if ! flock -n 200; then
        die 2 "another backup/restore is already running (lock: $LOCK_FILE)"
    fi
    printf 'pid=%s time=%s\n' "$$" "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" > "$LOCK_FILE"
}

# --- tar member names ---------------------------------------------------------------
#
# Print the name under which $1 will appear in the archive: relative to
# PROJECT_DIR when possible (e.g. "storage", "etc"), otherwise the basename
# (for paths outside the project, e.g. /mnt/data/anytype -> "anytype").
archive_member_name() {
    local p="$1" rel
    rel="$(realpath --relative-to="$PROJECT_DIR" -- "$p" 2>/dev/null || true)"
    if [[ -n "$rel" && "$rel" != .. && "$rel" != ../* ]]; then
        printf '%s' "$rel"
    else
        printf '%s' "$(basename -- "$p")"
    fi
}

# --- compression selection -----------------------------------------------------------

if command -v zstd >/dev/null 2>&1; then
    TAR_COMPRESS=(--zstd)
    BACKUP_EXT="zst"
else
    TAR_COMPRESS=(--gzip)
    BACKUP_EXT="gz"
    warn "zstd not found — falling back to gzip"
fi
