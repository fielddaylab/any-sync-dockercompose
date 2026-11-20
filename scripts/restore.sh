#!/usr/bin/env bash
# shellcheck shell=bash
# =============================================================================
# restore.sh — restore an anytype-backup archive.
#
# Usage:
#   ./scripts/restore.sh <archive> [--target DIR] [--force] [--skip-start] [--no-verify]
#
#   <archive>        path to anytype-backup-*.tar.{zst,gz}
#   --target DIR     restore into DIR (scratch restore). Default: PROJECT_DIR
#                    (in-place restore over the live stack's files).
#   --force          allow restore over a non-empty target. Existing
#                    storage / config / .env are MOVED to
#                    *.pre-restore-<timestamp> — never deleted.
#   --skip-start     do not (re)start the stack after an in-place restore
#   --no-verify      skip the .sha256 check (DANGEROUS — only for a known-good
#                    archive whose checksum file was lost)
#
# In-place restore stops the stateful services first and starts the full stack
# afterwards (unless --skip-start). A scratch restore ( --target ) extracts
# files only; start it with `docker compose up -d` in the target directory
# (watch for host port clashes with a stack that is already running).
#
# Exit codes: 0 ok, 1 usage/verification/refusal, 2 lock held.
# =============================================================================

set -euo pipefail

usage() { sed -n '3,25p' "$0" | sed 's/^# \{0,1\}//'; }

ARCHIVE=""
TARGET=""
FORCE=0
SKIP_START=0
NO_VERIFY=0

while [[ $# -gt 0 ]]; do
    case "$1" in
        --target)     shift; TARGET="${1:?--target needs a directory}"; shift ;;
        --force)      FORCE=1; shift ;;
        --skip-start) SKIP_START=1; shift ;;
        --no-verify)  NO_VERIFY=1; shift ;;
        -h|--help)    usage; exit 0 ;;
        -*)           echo "unknown argument: $1 (try --help)" >&2; exit 1 ;;
        *)            if [[ -n "$ARCHIVE" ]]; then
                          echo "unexpected extra argument: $1" >&2; exit 1
                      fi
                      ARCHIVE="$1"; shift ;;
    esac
done
[[ -n "$ARCHIVE" ]] || { usage; exit 1; }

# shellcheck source=scripts/lib/backup-common.sh
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" >/dev/null 2>&1 && pwd)/lib/backup-common.sh"

acquire_lock

# --- validate the archive ------------------------------------------------------------

ARCHIVE="$(realpath -- "$ARCHIVE")"
[[ -f "$ARCHIVE" ]] || die 1 "archive not found: $ARCHIVE"

if [[ "$NO_VERIFY" != 1 ]]; then
    SUMFILE="$ARCHIVE.sha256"
    if [[ ! -f "$SUMFILE" ]]; then
        die 1 "no checksum file $SUMFILE — restore refused (use --no-verify only for a known-good archive)"
    fi
    log "verifying checksum..."
    if ! (cd -- "$(dirname -- "$ARCHIVE")" && sha256sum -c --status -- "$(basename -- "$SUMFILE")"); then
        die 1 "checksum MISMATCH for $ARCHIVE — archive is corrupt or was modified; refusing to restore"
    fi
    log "checksum ok"
else
    warn "--no-verify: restoring WITHOUT checksum verification"
fi

case "$ARCHIVE" in
    *.tar.zst) TAR_FLAGS=(--zstd) ;;
    *.tar.gz)  TAR_FLAGS=(--gzip) ;;
    *)         die 1 "unsupported archive — expected *.tar.zst or *.tar.gz: $ARCHIVE" ;;
esac

log "checking archive contents (MANIFEST.txt)..."
if ! tar "${TAR_FLAGS[@]}" -tf "$ARCHIVE" 2>/dev/null | grep -qx 'MANIFEST.txt'; then
    die 1 "$ARCHIVE does not look like an anytype-backup archive (no MANIFEST.txt inside)"
fi

# --- resolve target ---------------------------------------------------------------------

if [[ -n "$TARGET" ]]; then
    mkdir -p -- "$TARGET"
    TARGET="$(realpath -- "$TARGET")"
    IN_PLACE=0
else
    TARGET="$PROJECT_DIR"
    IN_PLACE=1
fi

# Where the storage lands inside the target (same member name the backup used).
STORAGE_MEMBER="$(archive_member_name "$STORAGE_DIR")"
archive_has_member() { list_archive_tops | grep -qx -- "$1"; }
list_archive_tops() { tar "${TAR_FLAGS[@]}" -tf "$ARCHIVE" 2>/dev/null | awk -F/ 'NF > 1 { print $1 }' | sort -u; }
if ! archive_has_member "$STORAGE_MEMBER"; then
    # The backup may have been made with a different (e.g. absolute, external)
    # STORAGE_DIR: it was then archived under its basename.
    alt="$(basename -- "$STORAGE_DIR")"
    if [[ "$alt" != "$STORAGE_MEMBER" ]] && archive_has_member "$alt"; then
        warn "archive stores data under '$alt' (backup was made with a different STORAGE_DIR)"
        STORAGE_MEMBER="$alt"
    else
        die 1 "archive contains no storage directory matching STORAGE_DIR=$STORAGE_DIR (looked for '$STORAGE_MEMBER')"
    fi
fi
TARGET_STORAGE="$TARGET/$STORAGE_MEMBER"

# --- refuse to clobber a non-empty storage without --force ------------------------------

if [[ -d "$TARGET_STORAGE" ]] && [[ -n "$(find "$TARGET_STORAGE" -mindepth 1 -maxdepth 1 -print -quit 2>/dev/null)" ]]; then
    if [[ "$FORCE" != 1 ]]; then
        die 1 "target storage is not empty: $TARGET_STORAGE
  pass --force to proceed (existing data is preserved as $STORAGE_MEMBER.pre-restore-<timestamp>, nothing is deleted)"
    fi
fi

TS="$(date -u '+%Y%m%dT%H%M%SZ')"

# --- in-place: stop stateful services first (restart trap as a safety net) --------------

STOPPED=0
on_exit() {
    if [[ "$IN_PLACE" == 1 && "$STOPPED" == 1 && "$SKIP_START" != 1 && "${STACK_STARTED:-0}" != 1 ]]; then
        log "restore finished without starting the stack — restarting stateful services..."
        if compose start "${STATEFUL_SERVICES[@]}" > /dev/null 2>&1; then
            log "stateful services restarted"
        else
            warn "FAILED to restart stateful services — run: (cd $PROJECT_DIR && $COMPOSE start ${STATEFUL_SERVICES[*]})"
        fi
    fi
}
trap on_exit EXIT

if [[ "$IN_PLACE" == 1 ]]; then
    log "in-place restore into $TARGET"
    log "stopping stateful services: ${STATEFUL_SERVICES[*]}"
    if ! compose stop "${STATEFUL_SERVICES[@]}" > /dev/null 2>&1; then
        die 1 "docker compose stop failed for: ${STATEFUL_SERVICES[*]}"
    fi
    STOPPED=1
else
    log "scratch restore into $TARGET (services are NOT touched)"
fi

# --- preserve whatever we are about to overwrite (never delete) --------------------------

preserve() { # preserve <path>  -> <path>.pre-restore-<TS>
    local p="$1"
    if [[ -e "$p" ]]; then
        log "preserving $p -> $p.pre-restore-$TS"
        mv -- "$p" "$p.pre-restore-$TS"
    fi
}

# Preserve whatever we are about to overwrite. preserve() is a no-op when the
# path does not exist (e.g. a scratch restore into an empty dir), and a
# non-empty storage without --force was already refused above.
preserve "$TARGET_STORAGE"
preserve "$TARGET/etc"
preserve "$TARGET/.env"

# --- extract ------------------------------------------------------------------------------

log "extracting $ARCHIVE -> $TARGET"
if ! tar "${TAR_FLAGS[@]}" -xf "$ARCHIVE" -C "$TARGET" 2> /dev/null; then
    die 1 "extraction of $ARCHIVE failed (in-place restore: stateful services are restarted by the exit trap)"
fi
log "extraction complete"

if [[ -f "$TARGET/MANIFEST.txt" ]]; then
    log "restored MANIFEST:"
    sed 's/^/    /' "$TARGET/MANIFEST.txt" >&2
fi

# --- start the stack (in-place only, unless --skip-start) ----------------------------------

STACK_STARTED=0
if [[ "$IN_PLACE" == 1 && "$SKIP_START" != 1 ]]; then
    log "starting full stack (docker compose up -d)..."
    if compose up --detach --remove-orphans > /dev/null 2>&1; then
        log "stack started"
        STACK_STARTED=1
    else
        warn "FAILED to start the stack — run: (cd $PROJECT_DIR && $COMPOSE up -d)"
    fi
fi

if [[ "$IN_PLACE" == 1 ]]; then
    log "restore complete (in-place). Verify with: (cd $PROJECT_DIR && $COMPOSE ps)"
else
    log "restore complete (scratch)."
    log "to run it:  cd $TARGET && docker compose up -d"
    log "note: the restored .env may map host ports already used by a running stack —"
    log "      bump the *_PORT / MONGO_1_PORT / REDIS_PORT values before starting."
fi
printf 'restored to %s\n' "$TARGET"
