# Splunk Multi Level Forwarder (Splunk MLF)

**Splunk Multi Level Forwarder (Splunk MLF)** scales Splunk Heavy Forwarders on a single **Red Hat Enterprise Linux (RHEL 7/8/9)** host by running isolated, multi-tenant Splunk instances managed under `/opt/SplunkMLF` — without containers, images, or PVCs.

## Why Splunk MLF?

- **Bypass per-instance bottlenecks**: Scale past the single-`splunkd` ingestion pipeline ceiling (`parallelIngestionPipelines`) on hosts with plenty of CPU and RAM.
- **Keep a single host IP**: Every tenant instance shares the same RHEL server IP, avoiding firewall/ACL re-whitelisting when upstream/downstream systems only recognize one HF IP.
- **Clean multi-tenant isolation**: Each tenant gets its own directory (`/opt/SplunkMLF/instances/splunk_app1`), unique GUID, ports, `var/` state (fishbucket/KV Store), and dedicated `systemd` service (`splunk_app1.service`) with optional cgroup CPU/RAM caps.
- **Vulnerability & patch management (`update-all`)**: Every provisioned tenant is remembered in `/opt/SplunkMLF/conf/instances.db`. When you upgrade/patch main `/opt/splunk` for security fixes (CVEs), run `sudo splunkmlf update-all` to automatically stop each tenant, back up its GUID/secrets/configs, replace all Splunk binaries/libraries/defaults, restore its GUID/configs, and restart it.

---

## Directory Layout (RHEL)

```text
/opt/SplunkMLF/
├── bin/
│   └── splunkmlf                    # CLI (symlinked to /usr/local/bin/splunkmlf)
├── conf/
│   ├── mlf.conf                     # Global defaults (source dir, base ports, limits)
│   └── instances.db                 # Persistent registry of provisioned tenants
├── scripts/
│   └── configure_splunk_compression.sh  # Indexer zstd/TSIDX helper
├── compiled/
│   └── main-YYYYMMDD-HHMMSS/        # Compiled active inputs.conf & outputs.conf
├── instances/
│   ├── splunk_app1/                 # Tenant 1 Splunk instance -> splunk_app1.service
│   └── splunk_app2/                 # Tenant 2 Splunk instance -> splunk_app2.service
└── backups/
    └── splunk_app1-YYYYMMDD-HHMMSS/ # Automatic pre-update & pre-deprovision backups
```

---

## Installation (RHEL 7/8/9)

Prerequisites: `rsync` (`sudo dnf install -y rsync` or `sudo yum install -y rsync`) and an existing base Splunk installation (e.g., `/opt/splunk` or `/mnt/opt/splunk`).

### Option 1: Download Release Package (No `git` required)

```bash
curl -LO https://github.com/Zen1988/SplunkMLF/releases/latest/download/splunkmlf-v1.6.0.tar.gz
tar -xzf splunkmlf-v1.6.0.tar.gz
cd splunkmlf-v1.6.0
sudo ./install.sh
```

### Option 2: Clone from GitHub

```bash
git clone https://github.com/Zen1988/SplunkMLF.git
cd SplunkMLF
sudo ./install.sh
```

During installation, `install.sh` **automatically detects** your existing main Splunk path (checking running `splunkd` processes, existing `systemd` units, `/etc/init.d/splunk`, `$SPLUNK_HOME`, and common mount paths like `/mnt/opt/splunk`) and prompts you to confirm:
1. **Main Splunk directory (`SRC_DIR`)** — e.g., `/mnt/opt/splunk`
2. **Tenant instances directory (`INSTANCES_DIR`)** — automatically suggests the same mount/volume as your main Splunk (e.g., `/mnt/opt/SplunkMLF/instances`) so you don't fill up a small root `/opt` partition
3. **Backup directory (`BACKUP_BASE`)** — e.g., `/mnt/opt/SplunkMLF/backups`

You can also run non-interactively with flags or update saved paths anytime later:

```bash
# Non-interactive install pointing to /mnt/opt/splunk:
sudo ./install.sh -s /mnt/opt/splunk -y

# View or change saved default paths later:
sudo splunkmlf config
sudo splunkmlf config --source /mnt/opt/splunk --instances-dir /mnt/opt/SplunkMLF/instances
```

---

## Usage

### 1. Compile Messy Active Configs (`inputs.conf` & `outputs.conf`)

On legacy Heavy Forwarders with many untracked apps, compile every **active** `inputs.conf` and `outputs.conf` stanza (filtering out disabled stanzas and resolving app `default/` → `local/` → `system/local/` precedence) into two clean drop-in files with `# Found in: <file>:<line>` provenance comments above every stanza:

```bash
# Compile active inputs.conf & outputs.conf from main Splunk (auto-detected or mlf.conf)
sudo splunkmlf compile

# Or specify a custom source directory and output folder
sudo splunkmlf compile --source /mnt/opt/splunk --output-dir /tmp/compiled_hf

# Include disabled stanzas (commented out) for full audit visibility
sudo splunkmlf compile --include-disabled
```

Example compiled `inputs.conf` output:

```ini
# ------------------------------------------------------------------------------
# Found in:
#   - /mnt/opt/splunk/etc/apps/TA-firewall/default/inputs.conf:14
#   - /mnt/opt/splunk/etc/apps/TA-firewall/local/inputs.conf:3 (override)
# ------------------------------------------------------------------------------
[udp://514]
connection_host = ip
sourcetype = cisco:asa
disabled = 0
```

---

### 2. Provision a Clean New Tenant Instance

By default (since `v1.5.0`), `provision` creates a **clean, isolated** tenant instance at `<INSTANCES_DIR>/<name>`:
- **Strips legacy third-party/custom apps (`Splunk_TA_*`, `TA-*`, customer apps, and built-in app `local/` overrides)** so old `$SPLUNK_HOME` scripts, overlapping inputs, and untracked configs do not pollute the new tenant (pass `--copy-app <NAME>` to selectively include a specific app, or `--copy-all-apps` for legacy full-clone behavior).
- **Disables `deploymentclient.conf` (`[deployment-client] disabled = true`)** in `etc/system/local/deploymentclient.conf` so a Splunk Deployment Server cannot push default serverclass apps and overwrite/revert your tenant's configs (override with `--keep-deployment-client` only if the tenant has its own dedicated serverclass).
- **Auto-compiles active `outputs.conf`** from main into the tenant's `etc/system/local/outputs.conf` (so Indexer forwarding works immediately even if main's outputs lived in a custom app) and creates a clean starter `etc/system/local/inputs.conf`.
- **Rewrites hardcoded literal main Splunk paths** (e.g., `/mnt/opt/splunk` → tenant path) and dereferences external symlinks pointing back to main, while keeping `$SPLUNK_HOME` / `$SPLUNK_DB` dynamic inside `.conf` files (resolved cleanly at runtime via `systemd` `Environment=SPLUNK_HOME=...` and `etc/splunk-launch.conf`; pass `--expand-splunk-home-vars` only if you want them expanded), assigns collision-free ports, removes the source GUID, registers the tenant in `/opt/SplunkMLF/conf/instances.db`, sets ownership & SELinux `bin_t` contexts, creates `/etc/systemd/system/<name>.service`, and runs an automatic cross-instance conflict & isolation scan:

```bash
# Clean provision (uses saved SRC_DIR from mlf.conf or auto-detected main Splunk)
sudo splunkmlf provision splunk_app1

# Provision from a custom source directory (e.g., /mnt/opt/splunk)
sudo splunkmlf provision splunk_app1 --source /mnt/opt/splunk

# Selectively include one or more specific apps from main
sudo splunkmlf provision splunk_app1 --copy-app Splunk_TA_cisco

# Provision another tenant with systemd CPU & memory limits
sudo splunkmlf provision splunk_app2 --cpu-quota 400% --memory-max 8G

# Provision with custom source, custom target directory, and custom ports
sudo splunkmlf provision splunk_app3 \
  --source /mnt/opt/splunk \
  --target /mnt/opt/splunk_app3 \
  --mgmt-port 18095 --kvstore-port 18195 --disable-kvstore

# Preview without making changes
sudo splunkmlf provision splunk_app1 --dry-run
```

> **Already provisioned a tenant with an earlier version (v1.4.x)?** Clean it in-place without losing its GUID or systemd unit:
> ```bash
> # Preview which legacy Splunk_TA_* / custom apps will be backed up and removed
> sudo splunkmlf clean-apps splunk_app1 --dry-run
>
> # Back up everything first, remove legacy apps, compile outputs.conf, and disable deploymentclient
> sudo splunkmlf clean-apps splunk_app1 --yes
>
> # Optionally keep a specific app or reset inputs.conf to a clean template
> sudo splunkmlf clean-apps splunk_app1 --keep-app my_custom_app --reset-inputs --yes
> ```

> **Running Splunk CLI safely on a tenant**: If your shell profile exports `SPLUNK_HOME=/mnt/opt/splunk`, always run tenant CLI commands via `splunkmlf exec` so `SPLUNK_HOME` and `SPLUNK_DB` stay strictly isolated to that tenant:
> ```bash
> sudo splunkmlf exec splunk_app1 status
> sudo splunkmlf exec splunk_app1 btool inputs list --debug
> ```

---

### 3. Check Config Conflicts Across Main + All Tenants

Before starting a new tenant (or after editing configs), run `check-conflicts` to scan **main Splunk (`[main]`) + every MLF tenant instance** for:
- **Port conflicts** (`mgmtHostPort`, `httpport`, `appServerPorts`, `kvstore`, `splunktcp`, `splunktcp-ssl`, `tcp`, `tcp-ssl`, `udp`, and active HEC `[http]`)
- **Duplicate active data inputs** (`monitor://`, `batch://`, `script://`, HEC tokens, modular inputs)
- **Duplicate identities** (`guid` in `instance.cfg`, `serverName` in `server.conf`)
- **Path & Isolation leaks (`[PATH LEAK]`)** — verifies each tenant's `etc/splunk-launch.conf` and `/etc/systemd/system/<tenant>.service` pin `SPLUNK_HOME` and `SPLUNK_DB` to the tenant's own directory, and flags any hardcoded literal main Splunk path (e.g., `/mnt/opt/splunk`) or symlink pointing back to `[main]` (normal `$SPLUNK_HOME` variables inside `.conf` files are allowed)
- **Active Deployment Client (`[DEPLOYMENT CLIENT]`)** — warns if a tenant has an active `deploymentclient.conf` `targetUri` that could let a Deployment Server overwrite or revert tenant configs

```bash
sudo splunkmlf check-conflicts
# Or specify a custom main Splunk source directory:
sudo splunkmlf check-conflicts --source /mnt/opt/splunk
```

Example output when conflicts are found (exits with code `2` until resolved, `0` when clean):

```text
[PORT CONFLICT] TCP:9997 (2 conflicting definitions across 2 instance(s))
  - [main          ] [splunktcp://9997]                 -> /mnt/opt/splunk/etc/apps/org_inputs/local/inputs.conf:12
  - [splunk_app1   ] [splunktcp://9997]                 -> /mnt/opt/SplunkMLF/instances/splunk_app1/etc/apps/org_inputs/local/inputs.conf:12

[DUPLICATE INPUT] monitor:///var/log/firewall.log (2 instances ingesting the same active input)
  - [main          ] [monitor:///var/log/firewall.log]  -> /mnt/opt/splunk/etc/apps/TA-fw/local/inputs.conf:4
  - [splunk_app1   ] [monitor:///var/log/firewall.log]  -> /mnt/opt/SplunkMLF/instances/splunk_app1/etc/apps/TA-fw/local/inputs.conf:4
```

Once `sudo splunkmlf check-conflicts` passes with 0 conflicts, enable and start the service:

```bash
sudo systemctl enable --now splunk_app1.service
```

> **Aliases**: `create` / `deploy` / `clone` (for `provision`), `clean` (for `clean-apps`), `compile-config` / `merge-config` (for `compile`), `conflicts` / `check` (for `check-conflicts`).

---

### 4. Check Status & Patch Drift

Inspect all registered tenants, their Splunk versions, whether any tenant is **`OUTDATED`** compared to main `/opt/splunk`, GUIDs, assigned ports, and systemd states:

```bash
sudo splunkmlf status
# Or specify a custom main Splunk source directory:
sudo splunkmlf status --source /mnt/opt/splunk
```

Example output after upgrading main `/mnt/opt/splunk` from `9.2.1` to `9.3.2`:

```text
INSTANCE         VERSION    PATCH      GUID                                 MGMT   WEB    KV      STATE      PATH
--------         -------    -----      ----                                 ----   ---    --      -----      ----
[main]           9.3.2      SOURCE     11111111-...                         8089*  8000*  8191*   running    /mnt/opt/splunk
splunk_app1      9.2.1      OUTDATED   22222222-...                         18089  18000  18191   active     /mnt/opt/SplunkMLF/instances/splunk_app1
splunk_app2      9.2.1      OUTDATED   33333333-...                         18090  18001  18192   active     /mnt/opt/SplunkMLF/instances/splunk_app2
```

---

### 5. Update / Patch Instances After Upgrading Main Splunk

Whenever you upgrade or apply security patches to your main Splunk directory (`/opt/splunk` or `/mnt/opt/splunk`):

```bash
# Update ALL remembered/registered HF tenants in one command:
sudo splunkmlf update-all

# Or explicitly specify a custom source directory:
sudo splunkmlf update-all --source /mnt/opt/splunk

# Or update a single tenant:
sudo splunkmlf update splunk_app1 --source /mnt/opt/splunk
```

**What happens automatically during every update:**
1. Stops the tenant's systemd service cleanly and verifies no `splunkd`/`mongod` processes remain.
2. Creates a timestamped backup under `/opt/SplunkMLF/backups/<tenant>-<timestamp>/` containing:
   - `etc/instance.cfg` (unique tenant GUID)
   - `etc/splunk-launch.conf`
   - `etc/passwd`
   - `etc/auth/` (`splunk.secret`, `server.pem`, and any custom certificates)
   - `etc/system/local/` (`server.conf`, `web.conf`, `inputs.conf`, `outputs.conf`, `deploymentclient.conf`, etc.)
   - `etc/users/`, `etc/licenses/`, `etc/disabled-apps/`
   - `etc/apps/*/local/` and `etc/apps/*/metadata/local.meta`
   - Any tenant-only apps in `etc/apps/` that do not exist in main `/opt/splunk`
3. Replaces Splunk binaries, libraries, OpenSSL/Python runtimes, and built-in app defaults from main `/opt/splunk` (`rsync --delete` removes obsolete/vulnerable old-version files), while leaving the tenant's `var/` (`fishbucket`, `kvstore`, `modinputs`) intact, blocking main's `local/` configs from leaking into tenants, and **never re-introducing main's legacy `Splunk_TA_*` / custom apps** that are not installed on the tenant.
4. Restores the tenant's GUID, `splunk.secret`, `server.pem`, custom certs (while keeping upgraded Splunk default CA bundles), and all tenant configs.
5. Restores ownership (`chown`) and RHEL SELinux `bin_t` contexts (when SELinux is enabled), then restarts the service if it was running before the update.

> **Aliases**: `sync` / `upgrade` (for `update`) and `sync-all` / `upgrade-all` (for `update-all`).

---

### 6. Deprovision (Delete) a Tenant Instance

Cleanly stops the tenant service, backs up its GUID and configs to `/opt/SplunkMLF/backups/<tenant>-deprovisioned-<timestamp>/`, disables and removes `/etc/systemd/system/<tenant>.service`, deletes the instance directory, and unregisters it from `/opt/SplunkMLF/conf/instances.db`:

```bash
# Preview deprovision first
sudo splunkmlf deprovision splunk_app2 --dry-run

# Deprovision (backs up configs before deleting)
sudo splunkmlf deprovision splunk_app2 --yes

# Deprovision without keeping a backup
sudo splunkmlf deprovision splunk_app2 --yes --no-backup
```

> **Aliases**: `delete` and `remove` work identically to `deprovision`.

---

## Configuration

Edit `/opt/SplunkMLF/conf/mlf.conf` to customize global defaults:

- `SRC_DIR` — Main Splunk installation path (default: `/opt/splunk`)
- `BASE_MGMT_PORT`, `BASE_WEB_PORT`, `BASE_APPSERVER_PORT`, `BASE_KVSTORE_PORT` — Starting ports for automatic port allocation
- `DEFAULT_ENABLE_WEB`, `DEFAULT_DISABLE_KVSTORE` — Defaults for newly provisioned Heavy Forwarders
- `SYSTEMD_LIMIT_NOFILE`, `SYSTEMD_LIMIT_NPROC`, `SYSTEMD_CPU_QUOTA`, `SYSTEMD_MEMORY_MAX` — Default RHEL `systemd` limits per tenant

---

## Indexer Storage Compression & TSIDX Reduction Helper

Included at `/opt/SplunkMLF/scripts/configure_splunk_compression.sh` (run on **Indexers** or **Cluster Manager**, not Heavy Forwarders):

```bash
# Audit existing gzip vs zstd buckets and reclaimable .tsidx space (>90 days)
sudo /opt/SplunkMLF/scripts/configure_splunk_compression.sh audit --reduce-after-days 90

# Preview enabling zstd + tsidxWritingLevel=4 + 90-day TSIDX reduction
sudo /opt/SplunkMLF/scripts/configure_splunk_compression.sh apply --all --reduce-after-days 90 --dry-run

# Apply to standalone indexer (or use --cluster-app <app_name> on Cluster Manager)
sudo /opt/SplunkMLF/scripts/configure_splunk_compression.sh apply --all --reduce-after-days 90

# Safely convert an offline legacy gzip bucket to zstd via exporttool + importtool
sudo /opt/SplunkMLF/scripts/configure_splunk_compression.sh migrate \
  --bucket /path/to/colddb/db_<latest>_<earliest>_<id> \
  --index-name main --staging-dir /tmp/splunk_migrate
```

