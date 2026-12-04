# Client Onboarding — joining this self-hosted any-sync network with an Anytype client

**Audience:** operators and end users who need to point an Anytype client (desktop
macOS / Windows / Linux, iOS, Android) at **our** self-hosted any-sync network instead
of the default Anytype public network.

**TL;DR** — copy `client.yml` from `fddatateam` to your machine → in the Anytype app,
on the onboarding/login screen, open the gear icon → **Network** → **Self-hosted** →
upload the file → **Save** → create a brand-new identity → confirm the **Network**
field still says *Self-hosted* (not *Anytype*). Full steps below.

---

## 1. Overview — why there is no web UI

any-sync is a **network of sync daemons, not a web service**. It has **no browser
onboarding, no signup page, no web client of its own**. There is nothing to "visit".
Instead, a client joins a network by **loading a custom-network configuration file
(`client.yml`)** that describes the network's `networkId` and the peer
addresses of its nodes. Anytype's desktop and mobile apps provide an in-app
"Self-hosted" network mode for exactly this purpose.

Our network:

| | Value |
|---|---|
| **Our networkId** | `N6x2JWnCWsd4KBUdkwbXtqv67qnVyu6MuLin6gCZwfnrTFVr` |
| Staged config file | `/home/watson/anytype-client.yml` on host `fddatateam` |
| Node host | `fddatateam` (external IP/hostname — see the real `client.yml`) |

The **Anytype public (production) network has a DIFFERENT networkId** — if a
client ever shows this value, it is on the public network, not ours:

| | Value |
|---|---|
| **Anytype public networkId** | `N83gJpVd9MuNRZAuJLZ7LiMntTThhPc6DtzWWVjb1M3PouVU` |

Source for the public networkId: the default node config bundled with the official
Anytype client core, [`core/anytype/config/nodes/production.yml` in
anyproto/anytype-heart](https://github.com/anyproto/anytype-heart/blob/main/core/anytype/config/nodes/production.yml)
(last updated 2026-11-10, commit `c489445`). **Checked 2026-11-20.** If the two
values ever change, re-verify before onboarding anyone.

Why the distinction matters: an identity (your 12-word key) syncs to **one network
at a time**. A vault you create on our network is *not* the same vault as a vault
with the same key on the public network — they hold completely different data.
This is what lets you visually confirm you are on the right network (see
[§6](#6-confirming-you-are-on-our-network-not-the-anytype-public-network)).

## 2. Prerequisites

1. **Anytype client version ≥ v0.37.0** (desktop and mobile).
   Self-hosted network mode ("Self-hosted" option + `*.yml` config upload) was
   introduced in the client in late 2023 (merged into the client codebase
   2023-12-07, [anytype-ts PR #394](https://github.com/anyproto/anytype-ts/pull/394));
   **v0.37.0 (2023-12-22) is the first stable release that ships it** — v0.36.0
   (2023-11-21) predates it (verified against the GitHub release history on
   2026-11-16). The current stable line is much newer; just use a recent build from
   the [official download page](https://download.anytype.io/).
2. **Network reachability from the client device to the node host.** The client
   must be able to reach `fddatateam` on the node ports. This stack exposes one
   TCP port and one QUIC (UDP) port per node; defaults (see
   [`.env.example`](../.env.example)):
   - TCP ports **1001–1006** (sync nodes 1–3, coordinator, filenode, consensus)
   - QUIC (UDP) ports **1011–1016** (same nodes)

   The authoritative values are the ones in the real `client.yml` (what the
   client actually dials) and in the node host's `.env`
   (`ANY_SYNC_*_PORT` / `ANY_SYNC_*_QUIC_PORT`) — check there if your port
   assignment differs from the defaults.

   Quick reachability check **from the device that will run the client** (the
   official self-host docs loop; run it on the node host next to `.env`, or
   from the client device after substituting the values from `client.yml`):

   ```bash
   set -a; . ./.env; set +a; for p in $ANY_SYNC_NODE_1_PORT $ANY_SYNC_NODE_2_PORT $ANY_SYNC_NODE_3_PORT $ANY_SYNC_COORDINATOR_PORT $ANY_SYNC_FILENODE_PORT $ANY_SYNC_CONSENSUSNODE_PORT; do nc -vz -w 3 "$EXTERNAL_LISTEN_HOSTS" "$p"; done
   ```

   Every port must report **succeeded**.

   > [!WARNING]
   > **Off-host testing is GATED ON card D1 (firewall).** Until the D1 firewall
   > change lands, devices **outside the host / outside the VPN** will not be able
   > to reach these ports. Until D1 is done, only **on-host or VPN-local** tests
   > are valid — do not conclude the client or the config is broken based on an
   > off-host connection failure.
3. **The `client.yml` file itself** — obtain it as described in
   [§3](#3-obtaining-clientyml). Do not try to connect before you have the file and
   have run its verification checklist.
4. **A device per platform with a recent Anytype build** (see install docs:
   [Anytype docs — Install](https://doc.anytype.io/anytype/getting-started/install)).

## 3. Obtaining client.yml

The **canonical source** is `/home/watson/anytype-client.yml` on host `fddatateam`.
The real file embeds **live node peerIds and addresses** — it is distributed
out-of-band over the team's secure channel. **Never paste the real file into chat,
tickets, or this repository.** A sanitized structural skeleton (real `networkId`,
placeholder peerIds/addresses) is committed at
[`docs/examples/anytype-client.example.yml`](examples/anytype-client.example.yml)
for reference.

### 3.1 Copy it

From the machine that will host the client (or any machine with SSH access to
`fddatateam`):

```bash
scp fddatateam:/home/watson/anytype-client.yml ./client.yml
```

### 3.2 Verify integrity (sha256 on both ends)

```bash
# on fddatateam (or via ssh):
ssh fddatateam 'sha256sum /home/watson/anytype-client.yml'

# on the client machine:
sha256sum ./client.yml
```

The two digests must match exactly. If they don't, re-copy.

### 3.3 Verify before use (checklist)

Run/confirm all of the following **before** uploading the file into any client:

- [ ] **File parses as YAML**:
      ```bash
      python3 -c "import yaml; yaml.safe_load(open('client.yml'))" && echo OK
      ```
- [ ] **`networkId` is ours** (exact match, case-sensitive):
      ```bash
      grep -x 'networkId: N6x2JWnCWsd4KBUdkwbXtqv67qnVyu6MuLin6gCZwfnrTFVr' client.yml
      ```
      If this grep finds nothing, **stop** — that file is not for our network.
- [ ] **Node list is complete**: `nodes:` contains entries with `types:` covering
      `tree` (the sync nodes — 3 of them), `coordinator`, `file` (filenode), and
      `consensus` (one each).
- [ ] **Addresses are client-reachable**: each node's `addresses` include the
      **external hostname/IP** of the node host (not only docker-internal names such
      as `any-sync-node-1`). The staged file contains both docker-internal entries
      (only useful from inside the Docker network) and external entries (what
      remote clients use) — the external ones must be present.
- [ ] **Ports reachable** from the client device (see §2, and mind the D1 gate).

## 4. Desktop (macOS / Windows / Linux)

UI labels below are **as of Anytype v0.57.7** (latest stable, released 2026-11-03)
and were verified against the official
[Self-host](https://doc.anytype.io/anytype/data/sync-and-backup/self-host)
documentation on **2026-11-16**. If your build's wording differs slightly, trust
your build's labels but keep the same flow.

**When:** these steps happen **before** creating or logging into any vault — on the
**onboarding / login screen**. If you are already logged in, log out first
(profile icon → Log out).

**Steps (identical on macOS, Windows and Linux):**

1. On the onboarding screen, click the **gear icon** in the top right corner.
2. In the **"Network"** field, choose the **"Self-hosted"** option.
3. Upload your self-hosted network configuration (**`client.yml`**, a `*.yml` file)
   into the corresponding field.
4. Click **"Save"**.
5. **Create a new identity** (recommended — a brand-new account means no data
   straddles the two networks) or log in with an existing 12-word key.

> [!TIP]
> Prefer a **brand-new identity** for our network. Logging in with a key you already
> use on the public network works, but that key then addresses *different data on
> different networks* — a fresh key keeps the two worlds cleanly separate.

**Where Anytype stores its local state on desktop** (needed for the
[reset section](#7-resetting-switching-back-and-full-reset)). Official docs
([FAQ — "Where is Anytype installed?"](https://doc.anytype.io/anytype/resources/faq),
checked 2026-11-16):

| OS | App data directory (local state / DB) |
|---|---|
| macOS | `~/Library/Application Support/anytype` |
| Windows | `%APPDATA%\anytype` (i.e. `C:\Users\<username>\AppData\Roaming\anytype`) |
| Linux | `~/.config/anytype` |

> [!NOTE]
> On Windows the **installed program files** live under
> `C:\Users\<username>\Appdata\Local\Programs\anytype` — that is the *app
> binary*, not your data. Only the `%APPDATA%\anytype` directory above holds the
> local state.

The in-app location of your **Vault data** (objects, encrypted blocks, files,
indexes) can be inspected or changed at any time under
**Settings → Vault → Data Management → Data Location**
([official docs](https://doc.anytype.io/anytype/data/storage)); the paths above are
the standard app data directories, with the Vault data inside them (unless you
moved the Data Location).

**Troubleshooting (from the official Self-host docs):** if you see a red symbol,
"Error", or a grey "offline" indicator after connecting:

1. From the node host: `docker compose logs netcheck` — there should be no errors.
2. From the **client device**, verify every node port reports "succeeded"
   (the loop from §2). Remember the **D1 gate**: off-host failures before D1 is
   landed are expected and are not client bugs.

## 5. Mobile (iOS / Android)

Same UI facts as §4: labels **as of Anytype v0.57.7**, verified against the official
[Self-host](https://doc.anytype.io/anytype/data/sync-and-backup/self-host)
documentation on **2026-11-16**.

**Get `client.yml` onto the device first** (the app needs the file locally to upload
it):

- **iOS:** AirDrop the file to the phone, or put it in the **Files** app (e.g. via
  iCloud Drive / Files → Browse). You will pick it from Files during the steps below.
- **Android:** download it to the device (e.g. via a file manager, USB transfer, or a
  private file link), so the system file picker can find it.

**Steps:**

1. Log out from your current identity (or stay on the onboarding screen if the app
   has no identity yet).
2. On the onboarding screen, click the **gear icon** in the top right corner.
3. Click **"Self-hosted"** in the **"Networks"** sub-menu.
4. Click **"Tap to provide your network configuration"** and pick
   **`client.yml`** from the file picker (Files on iOS; the system picker on Android).
5. **Create a new identity** (recommended — see the tip in §4) or log in with an
   existing key.

**Where the data lives on mobile** (official FAQ, checked 2026-11-16): the app
directory is in the **protected app-data folder, not accessible by the user** —
on Android the package is `io.anytype.app` (cache under `/data/app/...`), on iOS it
is the standard OS-managed sandbox install path. In practice this means: **there is
no user-visible directory to edit on mobile**; the "reset" options are the in-app
network switch (§7.1) or deleting/reinstalling the app (§7.2).

## 6. Confirming you are on OUR network (not the Anytype public network)

Use these checks in order; the first three are enough for normal onboarding, the
last two are for proof.

1. **UI check (fastest).** On the onboarding/login screen the **"Network"** field
   must show **"Self-hosted"** (with `client.yml` selected). A client on the public
   network shows **"Anytype"** there instead. After you log in, the same setting
   stays in effect for the session.
2. **networkId check (before upload).** The file you uploaded must contain exactly
   our networkId — the grep from §3.3:
   - Ours: `N6x2JWnCWsd4KBUdkwbXtqv67qnVyu6MuLin6gCZwfnrTFVr`
   - Public: `N83gJpVd9MuNRZAuJLZ7LiMntTThhPc6DtzWWVjb1M3PouVU`
   If the file carries the public one (or anything else), you are not on our network.
3. **Connection health.** After creating the identity, the sync indicator should
   turn **green/connected** within a minute or two. A red "Error" or grey
   "offline" means the client cannot reach our nodes — see the troubleshooting in
   §4/§5 and the D1 gate note in §2.
4. **Data-straddle proof (definitive, user-side).** Create a throwaway note with a
   unique marker (e.g. `NET-CHECK-<date>`) in a space on **our** network. Log out,
   switch the Network back to **"Anytype"** (public), log in with the **same** key,
   and search: the marker **must not appear**. Data is per-network; a client bound
   to the wrong network simply cannot see what was written on ours.
5. **Operator-side proof (fddatateam).** While the onboarding device is connecting,
   watch the node logs for the new peer/space activity:
   ```bash
   docker compose logs --tail=200 any-sync-coordinator
   docker compose logs --tail=200 any-sync-node-1
   ```
   A freshly created space/vault from the onboarding client shows up as new
   activity in these logs. (The optional `anytype-cli` service, when enabled, can
   also be used to query the network state programmatically.)

## 7. Resetting, switching back, and full reset

### 7.1 Switch back to the Anytype public network (non-destructive)

This only re-points the client; nothing is deleted.

- **Desktop** (official steps, checked 2026-11-16):
  1. Log out from your current identity.
  2. On the onboarding screen, click the **gear icon** in the top right corner.
  3. In the **"Network"** field, choose the **"Anytype"** option.
  4. Click **"Save"**.
  5. Create a new identity or log in with an existing one.
- **Mobile:**
  1. Log out from your current identity.
  2. On the onboarding screen, click the **gear icon** in the top right corner.
  3. Click **"Anytype"** in the **"Networks"** sub-menu.
  4. Create a new identity or log in to an existing one.

Remember: switching networks does **not** move data between networks. A vault that
was created on our network stays on our network; the same 12-word key addresses
different data on each network.

### 7.2 Full client reset (wipe local state)

Use this to start the client completely clean (e.g. a corrupted local index, or
getting rid of all local copies).

> [!WARNING]
> This deletes the client's **local** vault data on that device. Any vault that only
> existed on **our** self-hosted network can only be recovered while that network is
> running (and only with the right key). Export/backup anything you need *before*
> wiping. Vaults on the public network recover normally from the public network.

**Desktop** — quit the app, then remove its data directory (paths from §4;
verified against the official FAQ, 2026-11-16):

```bash
# macOS
rm -rf "$HOME/Library/Application Support/anytype"
# Linux
rm -rf "$HOME/.config/anytype"
```

On Windows: close the app, then delete
`%APPDATA%\anytype` (i.e. `C:\Users\<username>\AppData\Roaming\anytype`) — or
move it aside first if you want a safety copy. Then relaunch Anytype — you land
back on the onboarding screen and choose the network again. (If you ever moved
the Vault Data Location in-app, check **Settings → Vault → Data Management → Data
Location** *before* wiping, so you delete the right folder.)

**Mobile** — delete the app (its sandbox data is removed with it):

- **iOS:** Settings → General → iPhone Storage → Anytype → **Delete App**
  (or long-press the app icon → Delete App).
- **Android:** Settings → Apps → Anytype (package `io.anytype.app`) → **Clear data**
  (softer) or **Uninstall**.

Then reinstall/reopen and go through §4/§5 again.

### 7.3 Resetting the entire self-hosted network (operators only)

If the goal is to reset **our network itself** (fresh `client.yml`, all nodes, all
spaces) on `fddatateam`, use the stack's Makefile targets — see the README:

```bash
make upgrade   # ⚠️ full reset: removes containers and volumes, then starts fresh
```

This destroys **all** data on the network (every client's spaces) and regenerates
`etc/client.yml` with new node peerIds — every connected client must then re-upload
the new file. Treat this as a last resort and announce it before running it.

## 8. Security notes

- The real `client.yml` embeds **live peerIds and addresses** of our infrastructure.
  Share it **only** over the team's secure channel; never in chat, tickets, or this
  repository (this repo carries only the sanitized
  [`docs/examples/anytype-client.example.yml`](examples/anytype-client.example.yml)).
- The 12-word key of an identity is the only credential that grants access to that
  identity's data — keep the key and the `client.yml` with the same trust level.
- Do **not** put the client's data directory inside a cloud-synced folder
  (Dropbox/OneDrive/iCloud sync of the live directory can corrupt the local
  databases — see the official [Sync & Backup](https://doc.anytype.io/anytype/data/sync-and-backup)
  docs).

## 9. References

- Official Anytype docs — [Self-host](https://doc.anytype.io/anytype/data/sync-and-backup/self-host)
  (switching to/from a self-hosted network; troubleshooting)
- Official Anytype docs — [Sync & Backup](https://doc.anytype.io/anytype/data/sync-and-backup)
- Official Anytype docs — [Storage](https://doc.anytype.io/anytype/data/storage) (Vault data location)
- Official Anytype docs — [FAQ](https://doc.anytype.io/anytype/resources/faq) (per-OS install/data paths)
- Official Anytype docs — [Install](https://doc.anytype.io/anytype/getting-started/install)
- Anytype client downloads: <https://download.anytype.io/>
- Public network default config (source of the public networkId, checked 2026-11-16):
  [`anyproto/anytype-heart` — `core/anytype/config/nodes/production.yml`](https://github.com/anyproto/anytype-heart/blob/main/core/anytype/config/nodes/production.yml)
- This repository — [README](../README.md) (stack operation, `make` targets),
  [`.env.example`](../.env.example) (node ports)
- Card D1 (firewall) — gates any off-host connectivity test (see §2)
