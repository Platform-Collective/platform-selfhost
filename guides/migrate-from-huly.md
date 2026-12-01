# Migrating from upstream Huly

`migrate-from-huly.sh` moves a Docker Compose install of upstream Huly
([`hcengineering/huly-selfhost`](https://github.com/hcengineering/huly-selfhost), v0.7.x) to
this repository **in place**. Your data stays where it is. The script reuses the Docker
project (`DOCKER_NAME`) and its volumes, and switches the images from `hardcoreeng/*` to
`platformcollective/*`. On first start, the platform's own migrations bring the workspaces up
to this version.

For a v0.6 (MongoDB) install, follow the
[v0.7.204 section of MIGRATION.md](../MIGRATION.md#v07204) instead. The script detects such
an install and refuses to run.

Only Docker Compose installs are migrated. For upstream's Helm chart (`helm/huly`) or the
plain Kubernetes manifests (`kube/`), there is no in-place migration: install this
repository's chart or manifests and move the data over with a backup and restore. An
install set up with upstream's Traefik variant (`traefik/`) is migrated without its
Traefik part: the plan lists `traefik/docker-compose.yaml` and `letsencrypt` under
**Not migrated**; set Traefik up again from [traefik/README.md](../traefik/README.md) here.

### Before you start

- **Disk space.** The backup is a full copy of the database, the file store, the search
  index and the event log, written to `backups/` in this folder; it needs up to the size of
  those volumes. The script checks that it fits before anything is stopped.
- **Downtime.** Huly is stopped from the backup until the new stack is up and the
  workspaces are upgraded: plan for a maintenance window.

## Steps

```bash
git clone https://github.com/Platform-Collective/platform-selfhost.git
cd platform-selfhost

# 1. See what will happen (nothing is changed)
./migrate-from-huly.sh /path/to/huly-selfhost --dry-run

# 2. Migrate: back up, stop Huly, start from this folder
./migrate-from-huly.sh /path/to/huly-selfhost
```

Run it in a fresh checkout. The Huly folder is never modified.

## How it runs

Huly keeps running until everything that can fail early has been checked:

1. **Plan.** Works out what to carry over and prints it. `--dry-run` stops here. Anything the
   script cannot verify is listed under **Check before migrating**: a source version other
   than v0.7.426, volume sources built from variables, build contexts and env files.
2. **Prepare.** Writes the config here and validates it (`docker compose config`, then
   `nginx -t` on the merged `.huly.nginx`). Pulls every image, checks that the backup will
   fit (the uncompressed size of the data volumes against the free space in `backups/`)
   and writes `migration-report.md` with the recovery steps. Huly is still untouched.
3. **Switch.** Stops Huly and takes a **full** backup: database, file store, search index and
   event log. Both the database and file store archives are required and read back. Then it
   removes the Huly containers; the volumes stay. If anything fails before the containers
   are removed, Huly is started again, including after Ctrl-C.
4. **Start.** Starts the stack from this folder.
5. **Verify.** Checks two things and reports them separately:
   - **services**: `healthcheck.sh` passes;
   - **workspaces**: every workspace is upgraded to the model version of the new workspace
     service and is active.

   The script exits 0 only when both pass.

Progress is kept in `.migration-state`, tied to the Huly folder and the Docker project.
A rerun with a different folder or project is refused.

- **Stopped during preparation** (for example, a failed image pull): Huly is untouched.
  Run the same command again and the preparation is redone. Files the first attempt wrote
  here are replaced, and the files they replaced (`.huly.nginx`) are kept in
  `.migration-orig/`, so the retry merges against the originals.
- **Stopped after the switch:** run the same command again and it continues from where it
  stopped, or roll back as below. `--dry-run` is refused in this state: there is nothing
  left to plan, and nothing is changed.

### Which Docker project

The data lives in the volumes of the Docker Compose project the Huly stack runs as. The
script takes the project name from the containers started from the Huly folder. If no
containers are found, it uses `DOCKER_NAME` from the Huly config. It stops instead of
guessing if the containers and the config disagree, or if neither gives a name. Then
pass `--project=NAME`. The project and its volumes are shown before you confirm.

## What is carried over

Your changes are worked out against the pristine upstream files (`migration/huly-v0.7.426`).
Anything you changed is carried over on top of this repository's versions.

Upstream changed some files after releasing v0.7.426 without a new version: installs from
before 29 September 2026 run `minio/minio`, later ones `pgsty/silo`. Values from such
earlier upstream revisions (`migration/huly-v0.7.426/earlier-values.json`) are not treated
as your changes: this repository's value is used, and the plan says so under **Services**.

MinIO withdrew `minio/minio` from Docker Hub in September 2026, so it cannot be pulled
again. If your Huly runs it, the copy on your host is the only one: the rollback starts
Huly from it. Do not remove it (`docker image prune -a`, `docker system prune -a`) until you
are sure you will not roll back; `migration-report.md` reminds you of this.

| In the Huly folder | Here |
|---|---|
| `huly_v7.conf`: host, SSL, ports, title, language, volume paths, `DOCKER_NAME` | `huly_v7.conf` (regenerated by `setup.sh`). Relative volume paths become absolute |
| Secrets (`.huly.secret`, `.cr.secret`, `.rp.secret`, or the values in the config) | the same files |
| Variables that this repository's template does not have (e.g. SMTP credentials) | `custom.conf`, which `setup.sh` appends to the config on every run. Values are single-quoted, so they are literal for both bash and Compose; a value that relied on Compose substituting `$VARS` is flagged |
| Your changes to `compose.yml`: added services (mail, love, github, ...), changed environment, ports, limits, removed services | `compose.override.yml`, with images switched to `platformcollective/*:${HULY_VERSION}` |
| Files that added services bind-mount (`./livekit.yaml`) | copied here. Directories (data) are referenced at their old path |
| Your changes to `.huly.nginx`: uncommented locations, your own locations, changed directives | merged into this repository's `.huly.nginx`. Your original is kept as `.huly.nginx.huly-orig` |
| `nginx.conf` (host nginx) | copied as is. Re-point your `sites-enabled` link at the new path |

Keep your own changes in `compose.override.yml` and `custom.conf` from now on. Then
`git pull` never conflicts with them.

### Conflicts

If you and this repository changed the same setting, for example `FRONT_URL` of `transactor`,
the script stops and lists the conflicts. Rerun it with one of these options:

- `--on-conflict=ours` keeps this repository's value.
- `--on-conflict=theirs` keeps your value.

## Rolling back

The database schema is upgraded on first start, so rolling back needs the backup. The
backup is taken while the stack is stopped, right before the switch. It holds the
database, the file store, the search index (Elasticsearch) and the event log (Redpanda)
from the same moment. Restoring it returns all four together, and the index matches the
data without a rebuild. It is restored from the Huly folder, with the Huly images and
config. `migration-report.md` has the exact commands:

```bash
cd platform-selfhost && docker compose down
cp restore.sh /path/to/huly-selfhost/ && cd /path/to/huly-selfhost && ./restore.sh <backup> --yes
rm /path/to/platform-selfhost/.migration-state
```

## Options

| Option | |
|---|---|
| `--dry-run` | Only print the plan and stage the files in `.migration/stage` |
| `--yes` | Do not ask for confirmation |
| `--project=NAME` | Docker project of the Huly stack, when it cannot be determined (see above) |
| `--skip-backup` | Do not back up first (then you have no rollback) |
| `--wait=MINUTES` | How long to wait for services and workspaces (default 20) |
| `--on-conflict=stop\|ours\|theirs` | See [Conflicts](#conflicts) |

## Testing

CI (`.github/workflows/migrate-from-huly.yaml`) runs three kinds of checks:

- the planner tests in `tests/migration`;
- a check that every upstream image has a published counterpart;
- an end-to-end run, from both the v0.7.426 release commit and the latest upstream commit.
  Upstream Huly is installed with typical changes and data is created.
  The run checks that a migration interrupted before the switch leaves Huly running, and
  that one interrupted mid-switch can be continued. It then opens the existing workspace
  in a browser, checks the carried-over changes, and rolls back to Huly from the backup.
