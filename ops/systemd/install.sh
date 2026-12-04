#!/usr/bin/env bash
#
# install.sh — idempotent installer/uninstaller for the any-sync staging
# systemd unit (see ops/systemd/README.md).
#
# Default mode (run as root, e.g. `sudo bash ops/systemd/install.sh`):
#   renders anytype-staging.service from the committed template, installs
#   it to /etc/systemd/system/, enables it (survives reboot) and starts it
#   now. `docker compose up -d` on an already-running stack is a no-op, so
#   re-running the installer is always safe.
#
# --user mode (no sudo needed): installs a user-level unit to
#   ~/.config/systemd/user/. The unit survives reboots only if the user
#   has lingering enabled (`sudo loginctl enable-linger <user>`), which the
#   script prints as a reminder.

set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" >/dev/null 2>&1 && pwd)"
TEMPLATE="${SCRIPT_DIR}/anytype-staging.service"

# Defaults match host fddatateam; override with flags where needed.
STACK_DIR="/home/watson/anytype-staging"
NAME="anytype-staging"
UNINSTALL=false
DRY_RUN=false
USER_MODE=false
STOP=false

usage() {
  cat <<'USAGE'
Usage: install.sh [options]

Options:
  --stack-dir DIR   Path to the any-sync compose project (default:
                    /home/watson/anytype-staging). Must contain
                    docker-compose.yml, compose.yml or compose.yaml.
  --name NAME       Unit name without .service suffix (default:
                    anytype-staging).
  --uninstall       Disable the unit, remove the unit file and reload
                    systemd. Non-disruptive: the running containers are
                    left as they are.
  --stop            With --uninstall: also stop the stack first
                    (`systemctl stop NAME`, i.e. `docker compose stop`).
  --dry-run         Print the rendered unit and the commands that would
                    run; change nothing.
  --user            Install as a *user* unit (~/.config/systemd/user/)
                    instead of a system unit. Fallback when sudo is not
                    available. Requires the user to have access to the
                    Docker daemon.
  -h, --help        Show this help.

Examples:
  sudo bash ops/systemd/install.sh
  sudo bash ops/systemd/install.sh --stack-dir /opt/any-sync --name any-sync
  bash ops/systemd/install.sh --user --dry-run
  sudo bash ops/systemd/install.sh --uninstall
  sudo bash ops/systemd/install.sh --uninstall --stop
USAGE
}

log()  { printf '==> %s\n' "$*"; }
note() { printf '    %s\n' "$*"; }
die()  { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

while [[ $# -gt 0 ]]; do
  case "$1" in
    --stack-dir) STACK_DIR="${2:?--stack-dir requires a value}"; shift 2 ;;
    --name)      NAME="${2:?--name requires a value}"; shift 2 ;;
    --uninstall) UNINSTALL=true; shift ;;
    --stop)      STOP=true; shift ;;
    --dry-run)   DRY_RUN=true; shift ;;
    --user)      USER_MODE=true; shift ;;
    -h|--help)   usage; exit 0 ;;
    *)           usage >&2; die "unknown option: $1" ;;
  esac
done

[[ -f "$TEMPLATE" ]] || die "unit template not found: $TEMPLATE"
case "$NAME" in
  *[!A-Za-z0-9._-]*|'') die "unit name '$NAME' may only contain [A-Za-z0-9._-]" ;;
esac
[[ "$STACK_DIR" == /* ]] || die "--stack-dir must be an absolute path (got: $STACK_DIR)"

# sed is used to rewrite the template; keep values free of sed metachars.
for v in "$STACK_DIR" "$NAME"; do
  # sed replacement metachars with our '|' delimiter: | & \
  if printf '%s' "$v" | grep -q '[\\&|]'; then
    die "value '$v' contains a character that is not safe for sed substitution"
  fi
done

# Pick the right systemctl (system vs. user) and the unit file location.
if $USER_MODE; then
  SYSTEMCTL=(systemctl --user)
  UNIT_FILE="${HOME:?\$HOME is not set; run from a user shell}/.config/systemd/user/${NAME}.service"
  WANTS_DIR="${HOME}/.config/systemd/user/default.target.wants"
  WANTED_BY="default.target"
else
  SYSTEMCTL=(systemctl)
  UNIT_FILE="/etc/systemd/system/${NAME}.service"
  WANTS_DIR="/etc/systemd/system/multi-user.target.wants"
  WANTED_BY="multi-user.target"
fi

# run CMD... — execute (or just print, in --dry-run) a command.
run() {
  if $DRY_RUN; then
    printf '[dry-run] %s\n' "$*"
  else
    "$@"
  fi
}

prechecks() {
  log "Pre-checks"
  if ! $USER_MODE && ! $DRY_RUN && [[ "$(id -u)" -ne 0 ]]; then
    die "must be run as root (try: sudo bash $0), or pass --user to install a user-level unit"
  fi
  if $USER_MODE && ! command -v systemctl >/dev/null 2>&1; then
    die "systemctl not found on PATH"
  fi
  [[ -d "$STACK_DIR" ]] || die "stack dir does not exist: $STACK_DIR"
  local compose_file=""
  for f in docker-compose.yml compose.yml compose.yaml; do
    if [[ -f "${STACK_DIR}/${f}" ]]; then compose_file="$f"; break; fi
  done
  [[ -n "$compose_file" ]] || die "no compose file (docker-compose.yml|compose.yml|compose.yaml) in $STACK_DIR"
  note "stack dir: $STACK_DIR (compose file: $compose_file)"

  # Compose v2 plugin is preferred; fall back to legacy docker-compose v1.
  if docker compose version >/dev/null 2>&1; then
    DOCKER_BIN="$(command -v docker)"
    COMPOSE_CMD="${DOCKER_BIN} compose"
    note "compose cmd: ${COMPOSE_CMD} ($(docker compose version --short))"
  elif LC_BIN="$(command -v docker-compose 2>/dev/null || true)" && [[ -n "$LC_BIN" ]]; then
    COMPOSE_CMD="$LC_BIN"
    note "WARNING: 'docker compose' (v2) not found — using legacy docker-compose: $LC_BIN"
  else
    printf 'ERROR: neither %s nor %s is available; install Docker with the Compose plugin (v2) or docker-compose (v1)\n' \
      "'docker compose'" "'docker-compose'" >&2
    exit 2
  fi
  # Guard sed substitution.
  if printf '%s' "$COMPOSE_CMD" | grep -q '[\\&|]'; then
    die "compose command '$COMPOSE_CMD' contains a character that is not safe for sed substitution"
  fi

  if $USER_MODE; then
    if docker ps -q >/dev/null 2>&1; then
      note "docker daemon is reachable for user '$(id -un)'"
    else
      note "WARNING: 'docker ps' failed for user '$(id -un)' — the unit will fail at boot unless"
      note "         this user has access to the Docker daemon (e.g. is in the docker group)."
    fi
  fi
}

# render_unit — print the unit file with the host-specific values rewritten.
render_unit() {
  local -a sed_exprs=(
    -e "s|^WorkingDirectory=.*|WorkingDirectory=${STACK_DIR}|"
    -e "s|^EnvironmentFile=.*|EnvironmentFile=-${STACK_DIR}/.env|"
    -e "s|^ExecStartPre=.*|ExecStartPre=${COMPOSE_CMD} config -q|"
    -e "s|^ExecStart=.*|ExecStart=${COMPOSE_CMD} up -d|"
    -e "s|^ExecStop=.*|ExecStop=${COMPOSE_CMD} stop|"
    -e "s|^ExecReload=.*|ExecReload=${COMPOSE_CMD} up -d|"
    -e "s|^WantedBy=.*|WantedBy=${WANTED_BY}|"
  )
  if $USER_MODE; then
    # User units cannot (usefully) pull in system mount units or the system
    # docker unit as hard requirements; keep only the ordering hints.
    sed_exprs+=(-e '/^RequiresMountsFor=/d' -e '/^Requires=docker\.service$/d')
  else
    sed_exprs+=(-e "s|^RequiresMountsFor=.*|RequiresMountsFor=${STACK_DIR}|")
  fi
  sed "${sed_exprs[@]}" "$TEMPLATE"
}

install_unit() {
  prechecks

  local mode; if $USER_MODE; then mode="user"; else mode="system"; fi
  log "Installing unit '${NAME}' (mode: ${mode})"
  if $DRY_RUN; then
    note "unit file: ${UNIT_FILE} (0644)"
    render_unit | sed 's/^/    | /'
    note "would run: ${SYSTEMCTL[*]} daemon-reload"
    note "would run: ${SYSTEMCTL[*]} enable ${NAME}"
    note "would run: ${SYSTEMCTL[*]} start ${NAME}"
    note "dry run complete — nothing was changed"
    return 0
  fi

  mkdir -p "$(dirname "$UNIT_FILE")"
  local rendered
  rendered="$(render_unit)"
  if [[ -f "$UNIT_FILE" ]] && [[ "$rendered" == "$(cat "$UNIT_FILE")" ]]; then
    note "unit file already up to date: ${UNIT_FILE}"
  else
    printf '%s\n' "$rendered" > "$UNIT_FILE"
    chmod 0644 "$UNIT_FILE"
    note "wrote ${UNIT_FILE} (0644)"
  fi

  run "${SYSTEMCTL[@]}" daemon-reload
  run "${SYSTEMCTL[@]}" enable "$NAME"
  # Start unconditionally: `systemctl start` on an already-active oneshot
  # unit returns immediately, and `docker compose up -d` on an already
  # running stack is a no-op. This also covers the "containers survived a
  # reboot but the unit was never started" case.
  run "${SYSTEMCTL[@]}" start "$NAME"

  local enabled active
  enabled="$("${SYSTEMCTL[@]}" is-enabled "$NAME")"
  active="$("${SYSTEMCTL[@]}" is-active "$NAME")"
  note "is-enabled: ${enabled}"
  note "is-active:  ${active}"
  [[ "$enabled" == "enabled" ]] || die "unit is not enabled (systemctl is-enabled reported: '${enabled}')"

  if $USER_MODE; then
    note "reminder: a user unit only starts at boot if lingering is enabled:"
    note "    sudo loginctl enable-linger $(id -un)"
  fi
  log "Done. Verify with: ${SYSTEMCTL[*]} status ${NAME}"
  log "Rollback: $(basename "$0") --uninstall (containers keep running)"
}

uninstall_unit() {
  if ! $USER_MODE && ! $DRY_RUN && [[ "$(id -u)" -ne 0 ]]; then
    die "must be run as root (try: sudo bash $0), or pass --user to remove a user-level unit"
  fi
  [[ -f "$TEMPLATE" ]] || die "unit template not found: $TEMPLATE"

  local mode; if $USER_MODE; then mode="user"; else mode="system"; fi
  log "Uninstalling unit '${NAME}' (mode: ${mode})"
  if $DRY_RUN; then
    note "unit file: ${UNIT_FILE}"
    note "would run: ${SYSTEMCTL[*]} stop ${NAME}"          # only when --stop and active
    note "would run: ${SYSTEMCTL[*]} disable ${NAME}"       # only when currently enabled
    note "would remove: ${UNIT_FILE}"
    note "would remove: ${WANTS_DIR}/${NAME}.service"
    note "would run: ${SYSTEMCTL[*]} daemon-reload"
    note "would run: ${SYSTEMCTL[*]} reset-failed ${NAME}"
    note "dry run complete — nothing was changed"
    return 0
  fi

  local active enabled
  active="$("${SYSTEMCTL[@]}" is-active "$NAME" 2>/dev/null || true)"
  enabled="$("${SYSTEMCTL[@]}" is-enabled "$NAME" 2>/dev/null || true)"

  if $STOP && [[ "$active" == "active" ]]; then
    note "stopping the stack (systemctl stop ${NAME} → docker compose stop)..."
    run "${SYSTEMCTL[@]}" stop "$NAME"
  fi
  if [[ "$enabled" == "enabled" ]]; then
    # Deliberately NOT `disable --now`: that would stop the containers.
    # The unit is disabled, the stack is left running.
    run "${SYSTEMCTL[@]}" disable "$NAME"
  fi
  rm -f "$UNIT_FILE"
  rm -f "${WANTS_DIR}/${NAME}.service"   # dangling enablement symlink, if any
  run "${SYSTEMCTL[@]}" daemon-reload
  "${SYSTEMCTL[@]}" reset-failed "$NAME" 2>/dev/null || true
  note "removed ${UNIT_FILE} (and enablement symlink if present)"
  log "Done. The containers are still running; systemd just no longer manages them."
  log "To stop the stack manually: cd $STACK_DIR && docker compose stop"
}

if $STOP && ! $UNINSTALL; then
  usage >&2
  die "--stop only makes sense together with --uninstall"
fi

if $UNINSTALL; then
  uninstall_unit
else
  install_unit
fi
