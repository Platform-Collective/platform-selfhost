#!/usr/bin/env bash
#
# migrate-from-huly.sh - move a Docker Compose install of upstream Huly
# (hcengineering/huly-selfhost, v0.7.x) to this repository, in place.
#
# The data stays where it is: the Docker project and its volumes are reused, only the
# images change to Platform Collective's. On first start the platform's own migrations
# bring the workspaces to this version.
#
# What is carried over from the Huly folder:
#   - config values (host, SSL, ports, title, volume paths, ...) and the secrets
#   - variables that are not in this repository's template -> custom.conf
#   - your changes to upstream compose.yml (added services such as mail, love, github,
#     changed environment, ports, ...) -> compose.override.yml, images switched to
#     platformcollective/*
#   - your changes to .huly.nginx (uncommented locations, extra directives), merged into
#     this repository's version
#   - nginx.conf (host nginx), as is
# Changes are worked out against the pristine upstream files in migration/huly-v0.7.426.
#
# Order of work - the Huly stack keeps running until everything that can fail early has
# been checked:
#   1. plan       work out what to carry over (--dry-run stops here)
#   2. prepare    write the config here, validate compose and nginx, pull the images,
#                 write migration-report.md (with recovery steps)
#   3. switch     stop Huly, full backup (verified), remove the Huly containers
#   4. start      start from this folder
#   5. verify     service health, then workspace readiness, reported separately
# Progress is kept in .migration-state. If the script stops after step 3, run it again
# to continue, or roll back as migration-report.md describes. The Huly folder itself is
# never modified.
#
# Usage: ./migrate-from-huly.sh HULY_DIR [OPTIONS]
#   --dry-run              Only show what would be done (nothing is changed)
#   --yes                  Do not ask for confirmation
#   --project=NAME         Docker Compose project of the Huly stack, when it cannot be
#                          determined from the running containers and the config
#   --skip-backup          Do not back up before switching (then there is no rollback)
#   --on-conflict=MODE     When you and this repository changed the same setting:
#                          stop (default), ours (keep this repository's), theirs (keep yours)
#   --wait=MINUTES         How long to wait for services and workspaces (default 20)
#   --help

set -euo pipefail

cd "$(dirname "$0")"
REPO=$(pwd)
WORK="$REPO/.migration"            # scratch: plan, staged files (recreated by each plan)
STAGE="$WORK/stage"
PLAN="$WORK/plan.md"
STATE_FILE="$REPO/.migration-state"
REPORT="$REPO/migration-report.md"
BASE="$REPO/migration/huly-v0.7.426"

HULY_DIR=""
DRY_RUN=false
ASSUME_YES=false
SKIP_BACKUP=false
ON_CONFLICT=stop
PROJECT_ARG=""
WAIT_MINUTES=20

usage() { sed -n '2,42p' "$0" | sed 's/^# \{0,1\}//'; }

for arg in "$@"; do
    case $arg in
        --dry-run)       DRY_RUN=true ;;
        --yes)           ASSUME_YES=true ;;
        --skip-backup)   SKIP_BACKUP=true ;;
        --on-conflict=*) ON_CONFLICT="${arg#*=}" ;;
        --project=*)     PROJECT_ARG="${arg#*=}" ;;
        --wait=*)        WAIT_MINUTES="${arg#*=}" ;;
        --help|-h)       usage; exit 0 ;;
        -*)              echo "Unknown option: $arg (see --help)" >&2; exit 1 ;;
        *)
            if [ -n "$HULY_DIR" ]; then echo "Unexpected argument: $arg" >&2; exit 1; fi
            HULY_DIR="$arg"
            ;;
    esac
done

red()    { echo -e "\033[1;31m$*\033[0m"; }
green()  { echo -e "\033[1;32m$*\033[0m"; }
yellow() { echo -e "\033[33m$*\033[0m"; }
blue()   { echo -e "\033[1;34m$*\033[0m"; }
die()    { red "$*" >&2; exit 1; }

case "$ON_CONFLICT" in stop|ours|theirs) ;; *) die "--on-conflict must be stop, ours or theirs" ;; esac
[[ "$WAIT_MINUTES" =~ ^[0-9]+$ ]] || die "--wait takes a number of minutes"
[ -n "$HULY_DIR" ] || { usage; exit 1; }
[ -d "$HULY_DIR" ] || die "Not a directory: $HULY_DIR"
HULY_DIR=$(cd "$HULY_DIR" && pwd -P)
[ "$HULY_DIR" != "$(pwd -P)" ] || die "HULY_DIR must be the upstream Huly folder, not this one."

# --------------------------------------------------------------------------- state
# .migration-state: KEY=VALUE lines. HULY_DIR and PROJECT bind the state to one source:
# a later run must name the same Huly folder and resolve the same project. PHASE is one of
#   preparing config being written here (set before the first file is copied); Huly
#             untouched and running - a rerun redoes the preparation
#   prepared  config written and validated here; Huly untouched and running
#   stopped   Huly stopped and backed up, its containers removed; nothing runs
#   started   started from this folder; waiting for it to become ready
#   done      finished
state_get() { [ -f "$STATE_FILE" ] && sed -n "s/^$1=//p" "$STATE_FILE" | tail -1 || true; }
state_set() {
    local key=$1 value=$2
    touch "$STATE_FILE"
    grep -v "^$key=" "$STATE_FILE" > "$STATE_FILE.tmp" || true
    echo "$key=$value" >> "$STATE_FILE.tmp"
    mv "$STATE_FILE.tmp" "$STATE_FILE"
}
# test hook for CI: stop right after reaching a phase, as if the run was interrupted
test_interrupt() {
    if [ "${MIGRATE_TEST_INTERRUPT_AFTER:-}" = "$1" ]; then
        die "MIGRATE_TEST_INTERRUPT_AFTER=$1: stopping here (test)."
    fi
}

PHASE=$(state_get PHASE)
if [ -n "$PHASE" ] && [ "$(state_get HULY_DIR)" != "$HULY_DIR" ]; then
    die "A migration from $(state_get HULY_DIR) is in progress here ($STATE_FILE). Finish or roll it back first."
fi
# After the switch there is nothing left to plan: a dry run would only re-plan against a
# Huly folder whose stack is gone, and the resume path below starts containers. Refuse it
# before any Compose command runs.
if [ "$DRY_RUN" = true ] && { [ "$PHASE" = stopped ] || [ "$PHASE" = started ]; }; then
    die "A migration from $HULY_DIR is past the switch (phase: $PHASE, see $REPORT): Huly is stopped and backed up. There is nothing to dry-run; run without --dry-run to continue, or roll back as the report describes. Nothing was changed."
fi
if [ "$PHASE" = "done" ]; then
    green "Already migrated from $HULY_DIR (see $REPORT)."
    exit 0
fi

docker compose version >/dev/null 2>&1 || die "docker compose (v2) is required."
compose_version=$(docker compose version --short 2>/dev/null | sed 's/^v//')
if [ "$(printf '%s\n' 2.24.4 "$compose_version" | sort -V | head -1)" != "2.24.4" ]; then
    die "Docker Compose $compose_version is too old: compose.override.yml uses !override/!reset (needs 2.24.4+)."
fi

HULY_CONF=""
for c in huly_v7.conf .env; do
    if [ -f "$HULY_DIR/$c" ]; then HULY_CONF="$HULY_DIR/$c"; break; fi
done
conf_get() { [ -n "$HULY_CONF" ] && sed -n "s/^$1=//p" "$HULY_CONF" | tail -1 | sed -e "s/^['\"]//" -e "s/['\"]$//" || true; }

# --------------------------------------------------------------------------- report
write_report() {
    # $1 = status line
    local backup project
    backup=$(state_get BACKUP_DIR)
    project=$(state_get PROJECT)
    {
        echo "# Migration from Huly"
        echo ""
        echo "**Status:** $1"
        echo ""
        echo "- From: \`$HULY_DIR\` ($(conf_get HULY_VERSION))"
        echo "- To: \`$REPO\` ($(sed -n 's/^HULY_VERSION=//p' "$REPO/huly_v7.conf" 2>/dev/null | tail -1))"
        echo "- Docker project: \`$project\`"
        echo "- Backup: \`${backup:-not taken yet}\`"
        echo ""
        echo "## If the migration stopped"
        echo ""
        echo "- **Before Huly was stopped** (phases \`preparing\`/\`prepared\`): Huly is still running and unchanged."
        echo "  Fix the problem and run the same command again, or just leave it."
        echo "- **After Huly was stopped** (phases \`stopped\`/\`started\`): run the same command again to"
        echo "  continue - it picks up from \`.migration-state\` - or roll back as below."
        echo ""
        echo "## Rolling back to Huly"
        echo ""
        echo "The database schema is upgraded on first start, so going back needs the backup. It holds"
        echo "the database, the file store, the search index and the event log, taken together while"
        echo "the stack was stopped, so all of them return to the same moment. It is restored from the"
        echo "Huly folder, with the Huly images and config:"
        echo ""
        local q_repo q_huly q_backup
        q_repo=$(printf '%q' "$REPO"); q_huly=$(printf '%q' "$HULY_DIR"); q_backup=$(printf '%q' "$backup")
        echo '```bash'
        echo "cd $q_repo && docker compose down"
        if [ -n "$backup" ]; then
            echo "cp $q_repo/restore.sh $q_huly/ && cd $q_huly && ./restore.sh $q_backup --yes"
        elif [ "$SKIP_BACKUP" = true ]; then
            echo "# no backup was taken (--skip-backup): restore your own backup of the volumes, then"
            echo "cd $q_huly && docker compose up -d"
        else
            echo "# the backup is taken when Huly is stopped; until then Huly is untouched:"
            echo "cd $q_huly && docker compose up -d"
        fi
        echo "rm $(printf '%q' "$STATE_FILE")"
        echo '```'
        echo ""
        local minio_image
        minio_image=$( (cd "$HULY_DIR" && docker compose -p "$project" config --images 2>/dev/null) \
            | grep -E '^(docker\.io/)?minio/minio(:|$)' | head -1 || true)
        if [ -n "$minio_image" ]; then
            echo "**Keep the \`$minio_image\` image.** Huly runs it, and MinIO withdrew it from Docker Hub in"
            echo "September 2026: it cannot be pulled again. The rollback starts Huly from the copy on this"
            echo "host, so do not remove it (\`docker image rm\`, \`docker image prune -a\`, \`docker system prune -a\`)"
            echo "until you are sure you will not roll back."
            echo ""
        fi
        echo "If you will not retry, remove what the migration wrote here and put back the files it"
        echo "replaced (\`backups/\` stays):"
        echo ""
        echo '```bash'
        echo "cd $q_repo"
        # shellcheck disable=SC2016  # printed for the user to run
        echo 'while IFS= read -r f; do rm -f -- "$f"; done < .migration-files'
        echo '[ -d .migration-orig ] && cp -a .migration-orig/. . '
        echo 'rm -rf .migration-files .migration-orig .migration .migration-state'
        echo '```'
        echo ""
        if [ -f "$WORK/verify.md" ]; then cat "$WORK/verify.md"; echo ""; fi
        tail -n +2 "$PLAN" 2>/dev/null || true
    } > "$REPORT"
}

# --------------------------------------------------------------------------- resume
if [ "$PHASE" = stopped ] || [ "$PHASE" = started ]; then
    PROJECT=$(state_get PROJECT)
    blue "Continuing the migration from $HULY_DIR (phase: $PHASE, project: $PROJECT)"
    yellow "Huly is already stopped and backed up; this run only starts and verifies the new stack."
    # shellcheck disable=SC2034  # read by the start/verify steps below
    RESUMED=true
else
    RESUMED=false
fi

if [ "$RESUMED" = false ]; then
# --------------------------------------------------------------------------- preflight
blue "Checking the Huly install in $HULY_DIR"

[ -f "$HULY_DIR/compose.yml" ] || [ -f "$HULY_DIR/docker-compose.yml" ] || [ -f "$HULY_DIR/docker-compose.yaml" ] \
    || die "No compose file in $HULY_DIR - is this a huly-selfhost checkout?"
if [ -z "$HULY_CONF" ]; then
    if [ -f "$HULY_DIR/huly.conf" ]; then
        die "Only huly.conf found: this is a v0.6 (MongoDB) install. Follow the v0.7.204 section of MIGRATION.md instead."
    fi
    die "No huly_v7.conf or .env in $HULY_DIR - run its setup.sh first, or point at the right folder."
fi
echo "  config:  $HULY_CONF"
echo "  version: $(conf_get HULY_VERSION)"

if [ -f "$REPO/huly_v7.conf" ] && [ -z "$PHASE" ]; then
    die "This folder already has an install (huly_v7.conf). Migrate into a fresh checkout of this repository."
fi

# Which Docker project is the Huly stack? The containers know for sure; the config may be
# missing the name or disagree with what is actually running.
CONF_PROJECT=$(conf_get DOCKER_NAME)
RUNNING_PROJECTS=$( { docker ps -a --filter "label=com.docker.compose.project.working_dir=$HULY_DIR" \
                        --format '{{.Label "com.docker.compose.project"}}' 2>/dev/null || true; } | sort -u | grep . || true)
if [ -n "$PROJECT_ARG" ]; then
    PROJECT=$PROJECT_ARG
elif [ "$(echo "$RUNNING_PROJECTS" | grep -c .)" -gt 1 ]; then
    die "Containers of several projects were started from $HULY_DIR ($(echo "$RUNNING_PROJECTS" | tr '\n' ' ')). Pass --project=NAME."
elif [ -n "$RUNNING_PROJECTS" ]; then
    PROJECT=$RUNNING_PROJECTS
    if [ -n "$CONF_PROJECT" ] && [ "$CONF_PROJECT" != "$PROJECT" ]; then
        die "The Huly containers run as project '$PROJECT', but its config says DOCKER_NAME=$CONF_PROJECT. Pass --project=NAME to say which one holds your data."
    fi
elif [ -n "$CONF_PROJECT" ]; then
    PROJECT=$CONF_PROJECT
    yellow "  No containers started from $HULY_DIR were found; using DOCKER_NAME=$PROJECT from the config."
else
    die "Cannot tell the Docker project: no containers started from $HULY_DIR and no DOCKER_NAME in its config. Pass --project=NAME."
fi
echo "  project: $PROJECT"
if [ -n "$PHASE" ] && [ "$(state_get PROJECT)" != "$PROJECT" ]; then
    die "The interrupted migration here was for project '$(state_get PROJECT)', but this run resolves '$PROJECT'. Pass --project=$(state_get PROJECT) to retry it, or roll it back first (see $REPORT)."
fi
VOLUMES=$(docker volume ls -q --filter "label=com.docker.compose.project=$PROJECT" 2>/dev/null | tr '\n' ' ' || true)
echo "  volumes: ${VOLUMES:-none found}"

if docker ps -a --filter "label=com.docker.compose.project=$PROJECT" --format '{{.Image}}' 2>/dev/null | grep -q '^mongo'; then
    die "The Huly stack runs MongoDB: this is a v0.6 install. Follow the v0.7.204 section of MIGRATION.md instead."
fi

run_planner() {
    if command -v python3 >/dev/null 2>&1 && python3 -c 'import sys; sys.exit(sys.version_info < (3, 8))'; then
        python3 "$REPO/migration/huly_migrate.py" "$@"
    else
        docker run --rm -u "$(id -u):$(id -g)" -v "$REPO:$REPO" -v "$HULY_DIR:$HULY_DIR:ro" -w "$REPO" \
            python:3.12-alpine python3 "$REPO/migration/huly_migrate.py" "$@"
    fi
}

# --------------------------------------------------------------------------- 1. plan
blue "Working out what to carry over"
rm -rf "$WORK"
mkdir -p "$STAGE"

compose_json() {
    # $1 = project directory, rest = extra args. --no-interpolate keeps ${VARS} as written,
    # --no-path-resolution keeps relative paths, so the output can be written back as is.
    local dir=$1; shift
    docker compose --project-directory "$dir" -p "$PROJECT" "$@" \
        config --format json --no-interpolate --no-path-resolution
}
compose_json "$HULY_DIR" > "$WORK/user.json" \
    || die "docker compose could not read the Huly compose files (see above)."
compose_json "$BASE" -f "$BASE/compose.yml" > "$WORK/base.json"
compose_json "$REPO" -f "$REPO/compose.yml" > "$WORK/ours.json"

# An earlier, interrupted attempt may have replaced files here: plan against the originals
# (kept in .migration-orig) and stage again what that attempt wrote (.migration-files).
OURS_NGINX="$REPO/.huly.nginx"
[ -f "$REPO/.migration-orig/.huly.nginx" ] && OURS_NGINX="$REPO/.migration-orig/.huly.nginx"
written_before() { [ -f "$REPO/.migration-files" ] && grep -qxF -- "$1" "$REPO/.migration-files"; }

set +e
run_planner \
    --repo "$REPO" --huly-dir "$HULY_DIR" --huly-conf "$HULY_CONF" --stage "$STAGE" \
    --project "$PROJECT" --base-compose "$WORK/base.json" \
    --user-compose "$WORK/user.json" --ours-compose "$WORK/ours.json" \
    --base-nginx "$BASE/.huly.nginx" --base-earlier "$BASE/earlier-values.json" --image-map "$REPO/migration/image-map.txt" \
    --on-conflict "$ON_CONFLICT" --report "$PLAN" \
    --ours-nginx "$OURS_NGINX" --previous-files "$REPO/.migration-files"
rc=$?
set -e

if [ -f "$HULY_DIR/nginx.conf" ] && { [ ! -f "$REPO/nginx.conf" ] || written_before nginx.conf; }; then
    cp -p "$HULY_DIR/nginx.conf" "$STAGE/nginx.conf"
    {
        echo ""
        echo "## Host nginx"
        echo ""
        echo "- \`nginx.conf\` copied as is. If your host nginx includes it by path (sites-enabled),"
        echo "  point that link at \`$REPO/nginx.conf\`."
    } >> "$PLAN"
fi
not_migrated_header=false
for extra in traefik/docker-compose.yaml letsencrypt; do
    if [ -e "$HULY_DIR/$extra" ]; then
        if [ "$not_migrated_header" = false ]; then
            printf '\n## Not migrated\n\n' >> "$PLAN"
            not_migrated_header=true
        fi
        echo "- \`$extra\` exists in the Huly folder and is not migrated automatically: see traefik/README.md here." >> "$PLAN"
    fi
done

echo ""
cat "$PLAN"
echo ""
[ -f "$STAGE/compose.override.yml" ] && { blue "compose.override.yml:"; cat "$STAGE/compose.override.yml"; echo ""; }
[ -f "$STAGE/custom.conf" ] && { blue "custom.conf:"; grep -vE '^#' "$STAGE/custom.conf" | sed -E 's/=.*/=***/'; echo ""; }

case $rc in
    0) ;;
    2) die "Cannot migrate, see 'Cannot migrate' above." ;;
    3) die "Resolve the conflicts above first (or rerun with --on-conflict=ours|theirs)." ;;
    *) die "The planner failed (exit $rc)." ;;
esac

if [ "$DRY_RUN" = true ]; then
    green "Dry run: nothing was changed. Staged files are in $STAGE"
    exit 0
fi

if [ "$ASSUME_YES" = false ]; then
    echo -e "\033[1;33mProject '$PROJECT' (volumes: ${VOLUMES:-none found}) will be stopped, backed up and started"
    echo -e "again from this folder with Platform Collective images.\033[0m"
    if grep -q '^## Check before migrating' "$PLAN"; then
        echo -e "\033[1;33mReview 'Check before migrating' above first.\033[0m"
    fi
    read -r -p "Continue? (y/N): " answer
    case "$answer" in [Yy]*) ;; *) echo "Aborted, nothing was changed."; exit 1 ;; esac
fi

# --------------------------------------------------------------------------- 2. prepare
blue "Writing config into $REPO (Huly keeps running)"
# Recorded before the first file lands here, so a failure anywhere in preparation (a pull
# error, an nginx rejection) leaves a state a rerun recognises instead of an "existing
# install" it must refuse.
state_set HULY_DIR "$HULY_DIR"
state_set PROJECT "$PROJECT"
state_set PHASE preparing
# Files a previous, interrupted attempt wrote here are replaced, not merged with (they
# were staged again above). Files of this repository that get replaced (.huly.nginx) are
# kept once in .migration-orig, for the next attempt's plan and for a clean-up.
staged=$(cd "$STAGE" && find . -type f | sed 's|^\./||')
while IFS= read -r f; do
    [ -n "$f" ] || continue
    if [ -f "$REPO/$f" ] && ! written_before "$f" && [ ! -e "$REPO/.migration-orig/$f" ]; then
        mkdir -p "$(dirname "$REPO/.migration-orig/$f")"
        cp -p "$REPO/$f" "$REPO/.migration-orig/$f"
    fi
done <<< "$staged"
if [ -f "$REPO/.migration-files" ]; then
    while IFS= read -r f; do [ -n "$f" ] && rm -f -- "$REPO/$f"; done < "$REPO/.migration-files"
fi
{ echo "$staged"; echo "huly_v7.conf"; } | grep . | sort -u > "$REPO/.migration-files"
[ -f "$REPO/nginx.conf" ] || NGINX_CONF_GENERATED=true
cp -a "$STAGE"/. "$REPO"/
ln -sfn huly_v7.conf "$REPO/.env"
./setup.sh --no-start < /dev/null > "$WORK/setup.log" 2>&1 || { cat "$WORK/setup.log"; die "setup.sh failed (above). Huly is untouched."; }
if [ "${NGINX_CONF_GENERATED:-false}" = true ] && [ -f "$REPO/nginx.conf" ]; then
    echo "nginx.conf" >> "$REPO/.migration-files"   # generated by setup.sh, so ours to clean up
fi

blue "Validating the generated config"
docker compose config -q || die "The generated Compose config is invalid (above). Huly is untouched."
echo "  compose: ok"
blue "Pulling images (before anything is stopped)"
# MIGRATE_TEST_FAIL_PULL / MIGRATE_TEST_SKIP_PULL: test hooks (a registry outage; no registry)
if [ -n "${MIGRATE_TEST_FAIL_PULL:-}" ]; then
    die "MIGRATE_TEST_FAIL_PULL: simulated pull failure (test). Huly is untouched; rerun when the registry is reachable."
fi
[ -n "${MIGRATE_TEST_SKIP_PULL:-}" ] || docker compose pull --ignore-buildable || die "Could not pull all images (above). Huly is untouched; rerun when the registry is reachable."

# The backup is taken while Huly is stopped: check now, while it still runs, that it fits.
# The estimate is the uncompressed size of the volumes backup.sh archives (an upper bound;
# the file store and search index barely compress). backup.sh archives with alpine, so it is
# pulled here too rather than during the downtime.
if [ "$SKIP_BACKUP" = false ]; then
    blue "Checking free space for the backup"
    docker pull -q alpine > /dev/null || die "Could not pull alpine, which the backup uses (above). Huly is untouched."
    need_kb=0
    seen=" "
    for cid in $(docker ps -aq --filter "label=com.docker.compose.project=$PROJECT" || true); do
        dests="/cockroach/cockroach-data /var/lib/postgresql /usr/share/elasticsearch/data /var/lib/redpanda/data"
        # /data is the file store only on minio (other services may mount something there)
        [ "$(docker inspect "$cid" --format '{{index .Config.Labels "com.docker.compose.service"}}' 2>/dev/null)" = minio ] \
            && dests="$dests /data"
        for dest in $dests; do
            src=$(docker inspect "$cid" --format \
                "{{range .Mounts}}{{if eq .Destination \"$dest\"}}{{if .Name}}{{.Name}}{{else}}{{.Source}}{{end}}{{end}}{{end}}" 2>/dev/null || true)
            [ -n "$src" ] || continue
            case "$seen" in *" $src "*) continue ;; esac
            seen="$seen$src "
            kb=$(docker run --rm -v "$src":/d:ro alpine du -sk /d 2>/dev/null | awk '{print $1}')
            need_kb=$((need_kb + ${kb:-0}))
        done
    done
    mkdir -p "$REPO/backups"
    free_kb=$(df -Pk "$REPO/backups" | awk 'NR == 2 {print $4}')
    echo "  backup: up to $((need_kb / 1024)) MB, free: $((free_kb / 1024)) MB in $REPO/backups"
    if [ "${MIGRATE_TEST_FREE_KB:-$free_kb}" -lt "$need_kb" ]; then   # MIGRATE_TEST_FREE_KB: test hook
        die "Not enough free space for the backup in $REPO/backups. Free up space (or move this folder to a bigger disk) and rerun - Huly is untouched."
    fi
fi

# nginx -t needs the upstream host names to resolve; a one-off container on the project
# network sees the running Huly services under the same names.
if docker compose config --services | grep -qx nginx; then
    if ! docker compose run --rm --no-deps -T --entrypoint nginx nginx -t > "$WORK/nginx-test.log" 2>&1; then
        cat "$WORK/nginx-test.log"
        die "nginx rejects the merged .huly.nginx (above). Fix it here and rerun - Huly is untouched. (The check resolves service names on the running Huly stack: if 'host not found' and Huly is stopped, start it first.)"
    fi
    echo "  nginx:   ok"
fi

state_set PHASE prepared
write_report "prepared - nothing switched yet, Huly is still running"
green "Recovery steps are in $REPORT"
test_interrupt prepared

# --------------------------------------------------------------------------- 3. switch
# shellcheck disable=SC2329  # called from the EXIT trap
restart_huly() {
    red "Starting Huly again; nothing was switched."
    (cd "$HULY_DIR" && docker compose -p "$PROJECT" start) || true
}
# Until the Huly containers are removed, any failure or interruption (Ctrl-C included)
# puts Huly back, so a failed switch never leaves the service down.
# shellcheck disable=SC2329
on_switch_exit() { [ "$(state_get PHASE)" = prepared ] && restart_huly; }
trap on_switch_exit EXIT

blue "Stopping Huly"
(cd "$HULY_DIR" && docker compose -p "$PROJECT" stop)

if [ "$SKIP_BACKUP" = false ]; then
    blue "Backing up (full: database, files, search index, event log)"
    # The containers belong to project $PROJECT; backup.sh finds their volumes through it.
    required="db,files"
    services=$(cd "$HULY_DIR" && docker compose -p "$PROJECT" config --services 2>/dev/null || true)
    echo "$services" | grep -qx elastic && required="$required,elastic"
    echo "$services" | grep -qx redpanda && required="$required,redpanda"
    rm -f "$WORK/backup-dir"
    if ! COMPOSE_PROJECT_NAME="$PROJECT" "$REPO/backup.sh" --full --no-restart \
            --require="$required" --dest-file="$WORK/backup-dir"; then
        die "The backup failed (above)."
    fi
    BACKUP_DIR=$(cat "$WORK/backup-dir")
    # The backup is a Huly backup, restored from the Huly folder: its config/ must be Huly's.
    rm -rf "$BACKUP_DIR/config"
    mkdir -p "$BACKUP_DIR/config"
    for f in huly_v7.conf custom.conf compose.override.yml .huly.nginx nginx.conf .huly.secret .cr.secret .rp.secret; do
        if [ -f "$HULY_DIR/$f" ] && [ ! -L "$HULY_DIR/$f" ]; then cp -p "$HULY_DIR/$f" "$BACKUP_DIR/config/"; fi
    done
    sed -i "s|^HULY_VERSION=.*|HULY_VERSION=$(conf_get HULY_VERSION)|" "$BACKUP_DIR/manifest.txt" 2>/dev/null || true
    echo "migrated-from: $HULY_DIR (restore from that folder to roll back)" >> "$BACKUP_DIR/manifest.txt"
    state_set BACKUP_DIR "$BACKUP_DIR"
    green "Backup: $BACKUP_DIR"
fi

blue "Removing the Huly containers (data volumes are kept)"
(cd "$HULY_DIR" && docker compose -p "$PROJECT" down --remove-orphans)
state_set PHASE stopped
trap - EXIT
write_report "stopped - Huly is stopped and backed up; the new stack is not started yet"
test_interrupt stopped
fi  # not resumed

# --------------------------------------------------------------------------- 4. start
blue "Starting from this folder"
docker compose up -d --remove-orphans || die "'docker compose up -d' failed (above). Fix it and run this script again to continue, or roll back: see $REPORT"
state_set PHASE started
write_report "started - waiting for services and workspaces"

# --------------------------------------------------------------------------- 5. verify
deadline=$(( $(date +%s) + WAIT_MINUTES * 60 ))

blue "Waiting for services to become healthy (up to $WAIT_MINUTES min)"
HEALTH=failed
while :; do   # always checked at least once (--wait=0: a single check)
    if ./healthcheck.sh >/dev/null 2>&1; then HEALTH=ok; break; fi
    [ "$(date +%s)" -ge "$deadline" ] && break
    sleep 10
done
./healthcheck.sh || true

# Workspace readiness: every workspace upgraded to the model version of the workspace
# service and active. A healthy stack is not enough: a workspace whose version does not
# match the model is refused by the transactor ("Preparing workspace for new version").
model_version() {
    docker compose logs workspace 2>/dev/null | sed -n 's/.*for version: *\([0-9][0-9.]*\).*/\1/p' | tail -1
}
cr_sql() {
    local user pass db
    user=$(sed -n 's/^CR_USERNAME=//p' huly_v7.conf | tail -1)
    pass=$(tr -d '\n' < .cr.secret)
    db=$(sed -n 's/^CR_DATABASE=//p' huly_v7.conf | tail -1)
    docker compose exec -T cockroach /cockroach/cockroach sql --format=tsv \
        --url "postgresql://${user}:${pass}@localhost:26257/${db:-defaultdb}?sslmode=disable" -e "$1" 2>/dev/null
}
workspaces_status() {
    # prints: total<TAB>not_ready, for the model version given as $1 (x.y.z)
    local major minor patch
    IFS=. read -r major minor patch <<< "$1"
    cr_sql "SELECT count(*), count(*) FILTER (WHERE NOT ((s.mode IS NULL OR s.mode = 'active')
              AND s.version_major = $major AND s.version_minor = $minor AND s.version_patch = $patch))
            FROM global_account.workspace_status s
            WHERE (s.is_disabled IS NULL OR s.is_disabled = FALSE)
              AND (s.mode IS NULL OR s.mode NOT IN ('deleted', 'archived', 'manual-creation'))" | tail -1
}
workspaces_status_fallback() {
    local major minor patch
    IFS=. read -r major minor patch <<< "$1"
    cr_sql "SELECT count(*), count(*) FILTER (WHERE NOT ((s.mode IS NULL OR s.mode = 'active')
              AND NOT (s.version_major = $major AND s.version_minor = $minor AND s.version_patch = $patch)))
            FROM global_account.workspace_status s
            WHERE (s.is_disabled IS NULL OR s.is_disabled = FALSE)
              AND (s.mode IS NULL OR s.mode NOT IN ('deleted', 'archived', 'manual-creation'))" | tail -1
}
workspaces_not_ready() {
    local major minor patch
    IFS=. read -r major minor patch <<< "$1"
    cr_sql "SELECT w.url, coalesce(s.mode, 'active'), s.version_major || '.' || s.version_minor || '.' || s.version_patch
            FROM global_account.workspace_status s JOIN global_account.workspace w ON w.uuid = s.workspace_uuid
            WHERE (s.is_disabled IS NULL OR s.is_disabled = FALSE)
              AND (s.mode IS NULL OR s.mode NOT IN ('deleted', 'archived', 'manual-creation'))
              AND NOT ((s.mode IS NULL OR s.mode = 'active')
                       AND s.version_major = $major AND s.version_minor = $minor AND s.version_patch = $patch)" | tail -n +2
}

blue "Waiting for workspaces to be upgraded"
READY=unknown
MODEL=""
TOTAL=""
NOT_READY=""
SOURCE_VERSION=$(conf_get HULY_VERSION | sed 's/^[^0-9]*//')
while :; do
    # The workspace service logs its model version when it starts; it is kept in the state
    # file as soon as it is seen, so log rotation or a later rerun does not lose it.
    MODEL=$(model_version)
    if [ -n "$MODEL" ]; then state_set MODEL_VERSION "$MODEL"; else MODEL=$(state_get MODEL_VERSION); fi
    if [ -z "$MODEL" ] && [ -n "$SOURCE_VERSION" ]; then
        # Without the target model version readiness cannot be decided: a workspace that is
        # merely different from the Huly version may still be behind the target. This count
        # is a diagnostic only; the migration stays in `started` until the version is known.
        if status=$(workspaces_status_fallback "$SOURCE_VERSION") && [ -n "$status" ]; then
            TOTAL=$(echo "$status" | cut -f1)
            NOT_READY=$(echo "$status" | cut -f2)
            echo "  (target model version unavailable) $((TOTAL - NOT_READY)) of $TOTAL workspaces active and different from $SOURCE_VERSION"
        fi
        READY=unknown_model
    fi
    if [ -n "$MODEL" ]; then
        if status=$(workspaces_status "$MODEL") && [ -n "$status" ]; then
            TOTAL=$(echo "$status" | cut -f1)
            NOT_READY=$(echo "$status" | cut -f2)
            echo "  model $MODEL: $((TOTAL - NOT_READY)) of $TOTAL workspaces ready"
            if [ "$NOT_READY" = 0 ]; then READY=ok; break; fi
            READY=waiting
        fi
    fi
    [ "$(date +%s)" -ge "$deadline" ] && break
    sleep 15
done

{
    echo "## Result"
    echo ""
    if [ "$HEALTH" = ok ]; then echo "- Services: healthy"; else echo "- Services: **not healthy** (see \`./healthcheck.sh\`, \`docker compose ps\`)"; fi
    case "$READY" in
        ok)      echo "- Workspaces: all $TOTAL upgraded to $MODEL and active" ;;
        waiting) echo "- Workspaces: **$NOT_READY of $TOTAL not ready** for model $MODEL after $WAIT_MINUTES min:"
                 workspaces_not_ready "$MODEL" | while IFS=$'\t' read -r url mode ver; do
                     echo "  - \`$url\`: $mode, version $ver"
                 done
                 echo "  A version newer than $MODEL means this release is older than the Huly data: use a newer release."
                 echo "  Otherwise watch \`docker compose logs -f workspace\` and rerun this script to check again." ;;
        unknown_model)
                 echo "- Workspaces: **not confirmed** - the target model version is unknown (the workspace service"
                 echo "  logs it when it starts, and that line was not found)."
                 if [ -n "$TOTAL" ]; then
                     echo "  For reference only: $((TOTAL - NOT_READY)) of $TOTAL workspaces are active and no longer at $SOURCE_VERSION."
                 fi
                 echo "  Run \`docker compose restart workspace\`, then this script again to check." ;;
        *)       echo "- Workspaces: **could not be checked** (model version or account database not readable yet)" ;;
    esac
} > "$WORK/verify.md"
echo ""
cat "$WORK/verify.md"

if [ "$HEALTH" = ok ] && [ "$READY" = ok ]; then
    state_set PHASE "done"
    write_report "done"
    green "Migration finished. Report: $REPORT"
    exit 0
fi
write_report "started - not ready yet (see Result)"
red "The new stack runs, but the migration is not finished (see Result above)."
echo "Run this script again to re-check, or roll back: see $REPORT"
exit 1
