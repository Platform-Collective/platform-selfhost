#!/usr/bin/env bash
CONFIG_FILE="huly_v7.conf"

# Parse command line arguments
RESET_VOLUMES=false
NEW_SECRET=false
QUICK=false
NO_START=false
DB_ARG=""

while [ $# -gt 0 ]; do
    case $1 in
        --secret)
            NEW_SECRET=true
            ;;
        --reset-volumes)
            RESET_VOLUMES=true
            ;;
        --quick)
            QUICK=true
            ;;
        --no-start)
            NO_START=true
            ;;
        --db=*)
            DB_ARG="${1#--db=}"
            ;;
        --db)
            DB_ARG="$2"
            shift
            ;;
        --help)
            echo "Usage: $0 [OPTIONS]"
            echo "Options:"
            echo "  --secret         Generate a new secret key"
            echo "  --reset-volumes  Reset all volume paths to default Docker named volumes"
            echo "  --quick          Quick setup with defaults (localhost:8087, no SSL, auto-start)"
            echo "  --no-start       Only write the config: do not start the stack or reload host nginx"
            echo "  --db TYPE        Database for a new install: 'cockroach' (default) or 'postgres'."
            echo "                   An existing install keeps its database; switching does not migrate data."
            echo "  --help           Show this help message"
            exit 0
            ;;
        *)
            echo "Unknown option: $1"
            echo "Use --help for usage information"
            exit 1
            ;;
    esac
    shift
done

case "$DB_ARG" in
    ""|cockroach|postgres) ;;
    *)
        echo "Unknown database type: '$DB_ARG' (expected 'cockroach' or 'postgres')"
        exit 1
        ;;
esac

if [ "$RESET_VOLUMES" == true ]; then
    if [ ! -f "$CONFIG_FILE" ]; then
        echo "$CONFIG_FILE not found: nothing to reset. Run ./setup.sh first."
        exit 1
    fi
    echo -e "\033[33m--reset-volumes flag detected: Resetting all volume paths to default Docker named volumes.\033[0m"
    # -i.bak: the form of in-place editing that both GNU and BSD/macOS sed accept
    sed -i.bak \
        -e '/^VOLUME_ELASTIC_PATH=/s|=.*|=|' \
        -e '/^VOLUME_FILES_PATH=/s|=.*|=|' \
        -e '/^VOLUME_CR_DATA_PATH=/s|=.*|=|' \
        -e '/^VOLUME_CR_CERTS_PATH=/s|=.*|=|' \
        -e '/^VOLUME_PG_DATA_PATH=/s|=.*|=|' \
        -e '/^VOLUME_REDPANDA_PATH=/s|=.*|=|' \
        "$CONFIG_FILE" || exit 1
    rm -f "$CONFIG_FILE.bak"
    exit 0
fi

# Fail before asking anything or touching the config, not halfway through.
missing_tools=()
command -v envsubst >/dev/null 2>&1 || missing_tools+=("envsubst (package 'gettext-base' on Debian/Ubuntu, 'gettext' elsewhere)")
command -v openssl >/dev/null 2>&1 || missing_tools+=("openssl")
if [ "$NO_START" != true ] && ! docker compose version >/dev/null 2>&1; then
    missing_tools+=("docker with the Compose plugin (https://docs.docker.com/engine/install/), or pass --no-start to only write the config")
fi
if [ ${#missing_tools[@]} -gt 0 ]; then
    echo -e "\033[1;31msetup.sh cannot run, missing:\033[0m"
    printf '  - %s\n' "${missing_tools[@]}"
    exit 1
fi

# Database type. An existing install keeps the database it was created with: a config
# written before DB_TYPE existed is a CockroachDB install. Switching would start the
# platform on an empty database, so it is refused rather than silently done.
EXISTING_DB_TYPE=""
if [ -f "$CONFIG_FILE" ]; then
    EXISTING_DB_TYPE=$(sed -n 's/^DB_TYPE=//p' "$CONFIG_FILE" | tail -1)
    EXISTING_DB_TYPE="${EXISTING_DB_TYPE:-cockroach}"
fi
if [[ -n "$DB_ARG" && -n "$EXISTING_DB_TYPE" && "$DB_ARG" != "$EXISTING_DB_TYPE" ]]; then
    echo -e "\033[1;31mThis install uses '$EXISTING_DB_TYPE' (see DB_TYPE in $CONFIG_FILE); --db $DB_ARG was requested.\033[0m"
    echo "Changing the database type does not migrate data: the platform would start on an empty database."
    echo "To set up a fresh install with '$DB_ARG' instead, back up and remove $CONFIG_FILE and the old data volumes first."
    exit 1
fi
DB_TYPE="${DB_ARG:-$EXISTING_DB_TYPE}"

# A localhost/IP install is stored with its port (localhost:8087), a domain without one.
LOCAL_HOST_RE='^(localhost|([0-9]{1,3}\.){3}[0-9]{1,3})(:[0-9]*)?$'

# Quick mode: no prompts. A new install gets the defaults; an existing one keeps its
# settings (address, port, volumes, DOCKER_NAME, title, ...): resetting them would, for
# example, start the platform under another project name with empty volumes.
if [ "$QUICK" == true ] && [ -f "$CONFIG_FILE" ]; then
    source "$CONFIG_FILE"
    DB_TYPE="${DB_TYPE:-cockroach}"
    echo -e "\033[1;34m🚀 Quick setup mode - $CONFIG_FILE exists, keeping its settings\033[0m"
    _HTTP_PORT="${HTTP_PORT:-8087}"
    _HOST_ADDRESS="${HOST_ADDRESS:-localhost:${_HTTP_PORT}}"
    _SECURE="${SECURE:+true}"
    _VOLUME_ELASTIC_PATH="$VOLUME_ELASTIC_PATH"
    _VOLUME_FILES_PATH="$VOLUME_FILES_PATH"
    _VOLUME_CR_DATA_PATH="$VOLUME_CR_DATA_PATH"
    _VOLUME_CR_CERTS_PATH="$VOLUME_CR_CERTS_PATH"
    _VOLUME_PG_DATA_PATH="$VOLUME_PG_DATA_PATH"
    _VOLUME_REDPANDA_PATH="$VOLUME_REDPANDA_PATH"
elif [ "$QUICK" == true ]; then
    DB_TYPE="${DB_TYPE:-cockroach}"
    echo -e "\033[1;34m🚀 Quick setup mode - using defaults for fast verification\033[0m"
    _HOST_ADDRESS="localhost:8087"
    _HTTP_PORT="8087"
    _SECURE=""
    _VOLUME_ELASTIC_PATH=""
    _VOLUME_FILES_PATH=""
    _VOLUME_CR_DATA_PATH=""
    _VOLUME_CR_CERTS_PATH=""
    _VOLUME_PG_DATA_PATH=""
    _VOLUME_REDPANDA_PATH=""
else

if [ -f "$CONFIG_FILE" ]; then
    source "$CONFIG_FILE"
fi

# Offer the bare host: the port is asked for next and added again below.
if [[ "$HOST_ADDRESS" =~ $LOCAL_HOST_RE ]]; then
    HOST_ADDRESS="${HOST_ADDRESS%%:*}"
fi

while true; do
    if [[ -n "$HOST_ADDRESS" ]]; then
        prompt_type="current"
        prompt_value="${HOST_ADDRESS}"
    else
        prompt_type="default"
        prompt_value="localhost"
    fi
    read -p "Enter the host address (domain name or IP) [${prompt_type}: ${prompt_value}]: " input
    _HOST_ADDRESS="${input:-${HOST_ADDRESS:-localhost}}"
    break
done

while true; do
    if [[ -n "$HTTP_PORT" ]]; then
        prompt_type="current"
        prompt_value="${HTTP_PORT}"
    else
        prompt_type="default"
        prompt_value="80"
    fi
    read -p "Enter the port for HTTP [${prompt_type}: ${prompt_value}]: " input
    _HTTP_PORT="${input:-${HTTP_PORT:-80}}"
    if [[ "$_HTTP_PORT" =~ ^[0-9]+$ && "$_HTTP_PORT" -ge 1 && "$_HTTP_PORT" -le 65535 ]]; then
        break
    else
        echo "Invalid port. Please enter a number between 1 and 65535."
    fi
done

if [[ "$_HOST_ADDRESS" =~ $LOCAL_HOST_RE ]]; then
    # localhost or an IP: served by the bundled nginx on HTTP_PORT, without SSL
    _HOST_ADDRESS="${_HOST_ADDRESS%%:*}:${_HTTP_PORT}"
    _SECURE=""
else
    while true; do
        if [[ -n "$SECURE" ]]; then
            prompt_type="current"
            prompt_value="Yes"
        else
            prompt_type="default"
            prompt_value="No"
        fi
        read -p "Will you serve the platform over SSL? (y/n) [${prompt_type}: ${prompt_value}]: " input
        case "${input}" in
            [Yy]* )
                _SECURE="true"; break;;
            [Nn]* )
                _SECURE=""; break;;
            "" )
                _SECURE="${SECURE:+true}"; break;;
            * )
                echo "Invalid input. Please enter Y or N.";;
        esac
    done
fi

# Database selection (new installs only; an existing install keeps its database)
if [[ -z "$DB_TYPE" ]]; then
    while true; do
        read -p "Which database should the platform use? (cockroach/postgres) [default: cockroach]: " input
        case "${input}" in
            ""|[Cc]ockroach|[Cc]r ) DB_TYPE="cockroach"; break;;
            [Pp]ostgres|[Pp]ostgresql|[Pp]g ) DB_TYPE="postgres"; break;;
            * ) echo "Invalid input. Please enter 'cockroach' or 'postgres'.";;
        esac
    done
else
    echo -e "Database: \033[1;32m${DB_TYPE}\033[0m"
fi

# Volume path configuration
echo -e "\n\033[1;34mDocker Volume Configuration:\033[0m"

    echo "You can specify custom paths for persistent data storage, or leave empty to use default Docker named volumes."
    echo -e "\033[33mTip: To revert from custom paths to default volumes, enter 'default' or just press Enter when prompted.\033[0m"

    # Elasticsearch volume configuration
    if [[ -n "$VOLUME_ELASTIC_PATH" ]]; then
        current_elastic="custom: $VOLUME_ELASTIC_PATH"
    else
        current_elastic="default Docker volume"
    fi
    read -p "Enter custom path for Elasticsearch volume [current: ${current_elastic}]: " input
    if [[ "$input" == "default" ]]; then
        _VOLUME_ELASTIC_PATH=""
    else
        _VOLUME_ELASTIC_PATH="${input:-${VOLUME_ELASTIC_PATH}}"
    fi

    # Files volume configuration
    if [[ -n "$VOLUME_FILES_PATH" ]]; then
        current_files="custom: $VOLUME_FILES_PATH"
    else
        current_files="default Docker volume"
    fi
    read -p "Enter custom path for files volume [current: ${current_files}]: " input
    if [[ "$input" == "default" ]]; then
        _VOLUME_FILES_PATH=""
    else
        _VOLUME_FILES_PATH="${input:-${VOLUME_FILES_PATH}}"
    fi

    if [[ "$DB_TYPE" == "cockroach" ]]; then
        # Cockroach data volume configuration
        if [[ -n "$VOLUME_CR_DATA_PATH" ]]; then
            current_cr_data="custom: $VOLUME_CR_DATA_PATH"
        else
            current_cr_data="default Docker volume"
        fi
        read -p "Enter custom path for CR data volume [current: ${current_cr_data}]: " input
        if [[ "$input" == "default" ]]; then
            _VOLUME_CR_DATA_PATH=""
        else
            _VOLUME_CR_DATA_PATH="${input:-${VOLUME_CR_DATA_PATH}}"
        fi

        # Cockroach certs volume configuration
        if [[ -n "$VOLUME_CR_CERTS_PATH" ]]; then
            current_cr_certs="custom: $VOLUME_CR_CERTS_PATH"
        else
            current_cr_certs="default Docker volume"
        fi
        read -p "Enter custom path for CR certs volume [current: ${current_cr_certs}]: " input
        if [[ "$input" == "default" ]]; then
            _VOLUME_CR_CERTS_PATH=""
        else
            _VOLUME_CR_CERTS_PATH="${input:-${VOLUME_CR_CERTS_PATH}}"
        fi
    else
        # PostgreSQL data volume configuration
        if [[ -n "$VOLUME_PG_DATA_PATH" ]]; then
            current_pg_data="custom: $VOLUME_PG_DATA_PATH"
        else
            current_pg_data="default Docker volume"
        fi
        read -p "Enter custom path for PostgreSQL data volume [current: ${current_pg_data}]: " input
        if [[ "$input" == "default" ]]; then
            _VOLUME_PG_DATA_PATH=""
        else
            _VOLUME_PG_DATA_PATH="${input:-${VOLUME_PG_DATA_PATH}}"
        fi
    fi

    # Redpanda volume configuration
    if [[ -n "$VOLUME_REDPANDA_PATH" ]]; then
        current_redpanda="custom: $VOLUME_REDPANDA_PATH"
    else
        current_redpanda="default Docker volume"
    fi
    read -p "Enter custom path for Redpanda volume [current: ${current_redpanda}]: " input
    if [[ "$input" == "default" ]]; then
        _VOLUME_REDPANDA_PATH=""
    else
        _VOLUME_REDPANDA_PATH="${input:-${VOLUME_REDPANDA_PATH}}"
    fi

fi # End of non-quick mode

# The signing secret and the config that carries it (SECRET=) are replaced together.
# A new secret (--secret, or a first run) is only staged here, in .huly.secret.new; it
# takes the place of .huly.secret further down, once the new config is complete. While
# the two are switched, the previous secret is kept in .huly.secret.old.
SECRET_FILE=".huly.secret"
SECRET_BACKUP="$SECRET_FILE.old"
STAGED_SECRET=""

# .huly.secret.old is only there if an earlier run was interrupted while switching. If the
# config does not carry the secret in .huly.secret, that run did not finish: undo it.
if [ -f "$SECRET_BACKUP" ]; then
    if [ -f "$SECRET_FILE" ] && [ -f "$CONFIG_FILE" ] \
       && grep -qxF "SECRET=$(cat "$SECRET_FILE")" "$CONFIG_FILE"; then
        rm -f "$SECRET_BACKUP"
    else
        mv -f "$SECRET_BACKUP" "$SECRET_FILE" || exit 1
        echo -e "\033[33mAn earlier run was interrupted while replacing the secret: the previous secret is back in $SECRET_FILE.\033[0m"
    fi
fi

if [ ! -f "$SECRET_FILE" ] || [ "$NEW_SECRET" == true ]; then
  STAGED_SECRET="$SECRET_FILE.new"
  rm -f "$STAGED_SECRET"
  # as for the config below: a new secret keeps the permissions of the one it replaces
  if [ -f "$SECRET_FILE" ]; then
      cp -p "$SECRET_FILE" "$STAGED_SECRET" || exit 1
  fi
  if ! openssl rand -hex 32 > "$STAGED_SECRET" || [ ! -s "$STAGED_SECRET" ]; then
      rm -f "$STAGED_SECRET"
      echo -e "\033[1;31mCould not generate a new secret; nothing was changed.\033[0m"
      exit 1
  fi
else
  echo -e "\033[33m.huly.secret already exists, not overwriting."
  echo -e "Run this script with --secret to generate a new secret.\033[0m"
fi

if [ "$DB_TYPE" == "cockroach" ] && [ ! -f .cr.secret ]; then
  openssl rand -hex 32 > .cr.secret
  echo "Secret generated and stored in .cr.secret"
fi

if [ "$DB_TYPE" == "postgres" ] && [ ! -f .pg.secret ]; then
  openssl rand -hex 32 > .pg.secret
  echo "Secret generated and stored in .pg.secret"
fi

if [ ! -f .rp.secret ]; then
  openssl rand -hex 32 > .rp.secret
  echo "Secret generated and stored in .rp.secret"
fi

export HOST_ADDRESS=$_HOST_ADDRESS
export SECURE=$_SECURE
export HTTP_PORT=$_HTTP_PORT
export HTTP_BIND=$HTTP_BIND
export TITLE=${TITLE:-Platform}
# The template writes TITLE='...': literal for both bash (source) and Compose (.env), so a
# '$' or '"' in the title is kept as is. A single quote cannot be escaped in either.
TITLE=${TITLE//\'/’}
export DEFAULT_LANGUAGE=${DEFAULT_LANGUAGE:-en}
export LAST_NAME_FIRST=${LAST_NAME_FIRST:-true}
export DB_TYPE=$DB_TYPE
export CR_DATABASE=${CR_DATABASE:-defaultdb}
export CR_USERNAME=${CR_USERNAME:-selfhost}
export PG_DATABASE=${PG_DATABASE:-huly}
export PG_USERNAME=${PG_USERNAME:-selfhost}
export REDPANDA_ADMIN_USER=${REDPANDA_ADMIN_USER:-superadmin}
# The Docker project name: containers and named volumes are prefixed with it, so an
# existing install must keep its value (installs migrated from Huly may use another one).
export DOCKER_NAME=${DOCKER_NAME:-huly_v7}
export VOLUME_ELASTIC_PATH=$_VOLUME_ELASTIC_PATH
export VOLUME_FILES_PATH=$_VOLUME_FILES_PATH
export VOLUME_CR_DATA_PATH=$_VOLUME_CR_DATA_PATH
export VOLUME_CR_CERTS_PATH=$_VOLUME_CR_CERTS_PATH
export VOLUME_PG_DATA_PATH=$_VOLUME_PG_DATA_PATH
export VOLUME_REDPANDA_PATH=$_VOLUME_REDPANDA_PATH
export HULY_SECRET=$(cat "${STAGED_SECRET:-$SECRET_FILE}")
[ "$DB_TYPE" == "cockroach" ] && export COCKROACH_SECRET=$(cat .cr.secret)
[ "$DB_TYPE" == "postgres" ] && export PG_SECRET=$(cat .pg.secret)
export REDPANDA_SECRET=$(cat .rp.secret)

# Build the new config next to the old one and switch only when it is complete, so a
# failure here never leaves an empty or half-written config behind.
NEW_CONFIG="$CONFIG_FILE.new"
rm -f "$NEW_CONFIG"
# The config holds SECRET and the database password: the new file takes over the
# permissions of the old one (cp -p; the redirection below keeps the mode of an existing
# file), so a config that was restricted with chmod stays restricted.
if [ -f "$CONFIG_FILE" ]; then
    cp -p "$CONFIG_FILE" "$NEW_CONFIG" || exit 1
fi
if ! { envsubst < .template.huly.conf && envsubst < ".template.db-${DB_TYPE}.conf"; } > "$NEW_CONFIG" \
   || ! grep -q '^HOST_ADDRESS=' "$NEW_CONFIG" || ! grep -q '^DB_TYPE=' "$NEW_CONFIG" \
   || [ -z "$HULY_SECRET" ] || ! grep -qxF "SECRET=$HULY_SECRET" "$NEW_CONFIG"; then
    rm -f "$NEW_CONFIG" ${STAGED_SECRET:+"$STAGED_SECRET"}
    echo -e "\033[1;31mCould not generate $CONFIG_FILE from the templates; nothing was changed.\033[0m"
    exit 1
fi

# custom.conf holds your own variables (for services you added in compose.override.yml,
# for example). The config above is regenerated on every run, so they live there instead.
if [ -f custom.conf ]; then
    {
        echo ""
        echo "# --- from custom.conf (edit that file, not this section) ---"
        grep -vE '^[[:space:]]*(#|$)' custom.conf
    } >> "$NEW_CONFIG"
fi

# Put the new secret (if one was staged) and the new config in place. If either step
# fails, the previous secret comes back and the previous config is still there, so the
# install is left as it was and a later run does not pick up half of the change.
publish_failed() {
    if [ -n "$STAGED_SECRET" ]; then
        if [ -f "$SECRET_BACKUP" ]; then
            mv -f "$SECRET_BACKUP" "$SECRET_FILE" \
                || echo -e "\033[1;31mCould not put the previous secret back: it is in $SECRET_BACKUP, copy it to $SECRET_FILE.\033[0m"
        else
            rm -f "$SECRET_FILE"   # there was no secret before this run
        fi
    fi
    rm -f "$NEW_CONFIG" ${STAGED_SECRET:+"$STAGED_SECRET"}
    echo -e "\033[1;31mCould not write $1; the previous secret and config were kept.\033[0m"
    exit 1
}
if [ -n "$STAGED_SECRET" ]; then
    if [ -f "$SECRET_FILE" ] && ! cp -p "$SECRET_FILE" "$SECRET_BACKUP"; then
        rm -f "$NEW_CONFIG" "$STAGED_SECRET" "$SECRET_BACKUP"
        echo -e "\033[1;31mCould not back up $SECRET_FILE; nothing was changed.\033[0m"
        exit 1
    fi
    mv "$STAGED_SECRET" "$SECRET_FILE" || publish_failed "$SECRET_FILE"
fi
mv "$NEW_CONFIG" "$CONFIG_FILE" || publish_failed "$CONFIG_FILE"
rm -f "$SECRET_BACKUP"
[ -n "$STAGED_SECRET" ] && echo "Secret generated and stored in $SECRET_FILE"

source "$CONFIG_FILE"

echo -e "\n\033[1;34mConfiguration Summary:\033[0m"
echo -e "Host Address: \033[1;32m$_HOST_ADDRESS\033[0m"
echo -e "HTTP Port: \033[1;32m$_HTTP_PORT\033[0m"
if [[ -n "$SECURE" ]]; then
    echo -e "SSL Enabled: \033[1;32mYes\033[0m"
else
    echo -e "SSL Enabled: \033[1;31mNo\033[0m"
fi
echo -e "Elasticsearch Volume: \033[1;32m${_VOLUME_ELASTIC_PATH:-Docker named volume}\033[0m"
echo -e "Files Volume: \033[1;32m${_VOLUME_FILES_PATH:-Docker named volume}\033[0m"
echo -e "Database: \033[1;32m$DB_TYPE\033[0m"
if [[ "$DB_TYPE" == "cockroach" ]]; then
    echo -e "CockroachDB Volume: \033[1;32m${_VOLUME_CR_DATA_PATH:-Docker named volume}\033[0m"
    echo -e "CockroachDB Certs Volume: \033[1;32m${_VOLUME_CR_CERTS_PATH:-Docker named volume}\033[0m"
else
    echo -e "PostgreSQL Volume: \033[1;32m${_VOLUME_PG_DATA_PATH:-Docker named volume}\033[0m"
fi
echo -e "Redpanda Volume: \033[1;32m${_VOLUME_REDPANDA_PATH:-Docker named volume}\033[0m"

# compose.postgres.yml uses the !override tag, added in Docker Compose v2.24.4.
if [[ "$DB_TYPE" == "postgres" ]]; then
    compose_version=$(docker compose version --short 2>/dev/null | sed 's/^v//')
    if [[ -n "$compose_version" ]] && \
       [[ "$(printf '%s\n' 2.24.4 "$compose_version" | sort -V | head -1)" != "2.24.4" ]]; then
        echo -e "\033[1;31mDocker Compose $compose_version is too old for the PostgreSQL setup (needs 2.24.4+).\033[0m"
        echo "Update Docker (https://docs.docker.com/engine/install/) and run this script again."
        exit 1
    fi
fi

compose_failed() {
    echo -e "\033[1;31m'docker compose up -d' failed.\033[0m"
    echo "If the error mentions 'gzip: invalid header' or another download error, an image layer"
    echo "was corrupted in transit. Run 'docker compose pull' again, then 'docker compose up -d'."
    exit 1
}

if [ "$NO_START" == true ]; then
    echo "Not starting (--no-start). Run 'docker compose up -d' to start the platform."
elif [ "$QUICK" == true ]; then
    echo -e "\033[1;32mRunning 'docker compose up -d' now...\033[0m"
    docker compose up -d || compose_failed
else
    read -p "Do you want to run 'docker compose up -d' now to start the platform? (Y/n): " RUN_DOCKER
    case "${RUN_DOCKER:-Y}" in
        [Yy]* )
             echo -e "\033[1;32mRunning 'docker compose up -d' now...\033[0m"
             docker compose up -d || compose_failed
             ;;
        [Nn]* )
            echo "You can run 'docker compose up -d' later to start the platform."
            ;;
    esac
fi

echo -e "\033[1;32mSetup is complete!\n Generating nginx.conf...\033[0m"
if [ "$NO_START" == true ]; then
    NGINX_NO_RELOAD=1 ./nginx.sh
else
    ./nginx.sh
fi

if [ "$QUICK" == true ]; then
    echo ""
    echo -e "\033[1;34m━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━\033[0m"
    echo -e "\033[1;32m✅ Quick setup complete!\033[0m"
    echo -e "\033[1;34m━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━\033[0m"
    echo ""
    echo -e "🌐 Access the platform at: \033[1;36mhttp${SECURE:+s}://${HOST_ADDRESS}\033[0m"
    echo ""
    echo -e "⏳ Wait ~60 seconds for all services to initialize..."
    echo -e "📊 Check status with: \033[1;33mdocker compose ps\033[0m"
    echo -e "📋 View logs with:   \033[1;33mdocker compose logs -f\033[0m"
    echo ""
fi
