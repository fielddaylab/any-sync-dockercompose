# systemd unit for the any-sync staging stack

The staging stack (`/home/watson/anytype-staging`) was historically started
manually with `docker compose up -d`. The compose `restart: unless-stopped`
policy only covers Docker daemon restarts — after a **host reboot** nothing
brings the stack back. This directory adds a systemd unit so the stack comes
up at boot.

| File | Purpose |
|---|---|
| [`anytype-staging.service`](./anytype-staging.service) | Unit template (committed defaults for host `fddatateam`) |
| [`install.sh`](./install.sh) | Idempotent installer / uninstaller; rewrites host-specific paths at install time |
| `README.md` | These operator notes |

## Install (system unit, default)

```bash
# from a clone of this repo on the host:
sudo bash ops/systemd/install.sh
```

What it does (all idempotent — safe to re-run):

1. Pre-checks: root, stack dir exists with a compose file, Docker Compose v2
   plugin present (falls back to legacy `docker-compose` v1 if that is all
   that is installed).
2. Renders the template with the real stack dir / docker binary paths into
   `/etc/systemd/system/anytype-staging.service` (mode 0644).
3. `systemctl daemon-reload`, `systemctl enable anytype-staging`,
   `systemctl start anytype-staging` (`docker compose up -d` on an already
   running stack is a no-op, so this never disturbs a live stack).
4. Prints `systemctl is-enabled` / `is-active` and exits non-zero unless the
   unit is `enabled`.

Useful overrides:

```bash
sudo bash ops/systemd/install.sh --stack-dir /opt/any-sync --name any-sync
bash ops/systemd/install.sh --dry-run        # print unit + commands, change nothing
```

## Verify

```bash
systemctl is-enabled anytype-staging   # → enabled  (survives reboot)
systemctl is-active anytype-staging    # → active
systemctl status anytype-staging
journalctl -u anytype-staging --since "10 min ago"
```

The acceptance check is `systemctl is-enabled anytype-staging` returning
`enabled`. To prove reboot survival: `sudo reboot`, then re-check
`is-active` and `docker compose ps` in the stack dir.

## Behavior / design notes

- `Type=oneshot` + `RemainAfterExit=yes`: the unit brings the compose stack
  up, then reports `active` while the containers keep running on their own.
- `ExecStop` runs `docker compose stop` — **never** `docker compose down`.
  Stopping the unit can therefore never remove containers, networks or
  volumes.
- No `--pull`, no `--remove-orphans`: a boot start must not pull images or
  touch services outside the current compose file.
- `RequiresMountsFor=<stack dir>`: if the stack dir is a real mount point,
  the unit waits for it (the "project dir unmounted" case); for a plain path
  the directive is a harmless no-op.
- `StartLimitIntervalSec=300` / `StartLimitBurst=5`: repeated failures
  (e.g. missing mount) stop retrying after 5 tries in 5 minutes; check
  `journalctl -u anytype-staging` for the reason.
- `EnvironmentFile=-<stack dir>/.env` is optional (leading `-`); compose
  reads `.env` itself via its working directory.

## Rollback / uninstall

```bash
sudo bash ops/systemd/install.sh --uninstall
```

Non-disruptive by design: it disables the unit, removes the unit file and
enablement symlink, then `daemon-reload` + `reset-failed` — the running
containers keep running, systemd just stops managing them. Add `--stop` to
also `docker compose stop` the stack before uninstalling.

Rolling back the *repo* is equally safe: deleting this directory changes
nothing on a host that already has the unit installed.

## User-unit fallback (no sudo)

If the operator cannot use sudo:

```bash
bash ops/systemd/install.sh --user
```

This installs `~/.config/systemd/user/anytype-staging.service`
(`WantedBy=default.target`, without the system `Requires` /
`RequiresMountsFor` lines). The user must have Docker daemon access (e.g. be
in the `docker` group). A user unit only starts at boot when **lingering** is
enabled — the installer reminds you to run
`sudo loginctl enable-linger <user>` (which itself needs sudo once; without
it the unit starts at the user's next login instead).

Remove with `bash ops/systemd/install.sh --user --uninstall`.

## Troubleshooting

| Symptom | Check |
|---|---|
| `is-active` = `failed` after boot | `journalctl -u anytype-staging` — usually a missing mount, missing `.env`, or Docker not up in time |
| Unit never starts | `systemctl is-enabled anytype-staging` — must be `enabled` |
| Fails with `exec format`/`not found` | Docker binary moved; re-run the installer (it re-resolves `command -v docker`) |
| Start loop stopped by systemd | `StartLimitBurst` hit — fix the root cause, then `systemctl reset-failed anytype-staging` |
