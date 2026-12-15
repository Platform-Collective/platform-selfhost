#!/bin/bash

if [ -f ".env" ]; then
    source ".env"
fi

# Check for --recreate flag
RECREATE=false
if [ "$1" == "--recreate" ]; then
    RECREATE=true
fi

# Handle nginx.conf recreation or updating
if [ "$RECREATE" == true ]; then
    cp .template.nginx.conf nginx.conf
    echo "nginx.conf has been recreated from the template."
else
    if [ ! -f "nginx.conf" ]; then
        echo "nginx.conf not found, creating from template."
        cp .template.nginx.conf nginx.conf
    else
        echo "nginx.conf already exists. Only updating server_name, listen, and proxy_pass."
        echo "Run with --recreate to fully overwrite nginx.conf."
    fi
fi

# Update server_name and proxy_pass using sed
# server_name takes a host name only: a localhost/IP install has HOST_ADDRESS=host:port
sed -i.bak "s|server_name .*;|server_name ${HOST_ADDRESS%%:*};|" ./nginx.conf
sed -i.bak "s|proxy_pass .*;|proxy_pass http://${HTTP_BIND:-127.0.0.1}:${HTTP_PORT};|" ./nginx.conf

# Update listen directive to either port 80 or 443, while preserving IP address
if [[ -n "$SECURE" ]]; then
    # Secure (use port 443 and add 'ssl')
    sed -i.bak -E 's|(listen )(.*:)?([0-9]+)?;|\1443 ssl;|' ./nginx.conf
    echo "Serving over SSL. Make sure to add your SSL certificates."
else
    # Non-secure (use port 80 and remove 'ssl')
    sed -i.bak -E "s|(listen )(.*:)?[0-9]+ ssl;|\1\280;|" ./nginx.conf
    sed -i.bak -E "s|(listen )(.*:)?([0-9]+)?;|\1\280;|" ./nginx.conf
fi

# Extract IP address for redirect configuration
# (portable: works with both GNU and BSD/macOS sed; grep -P is not available on macOS)
IP_ADDRESS=$(sed -nE 's/.*listen ([^:;[:space:]]+):[0-9]+ ssl;.*/\1/p' nginx.conf | head -n 1)

# Remove HTTP to HTTPS redirect server block if SSL is enabled
if [[ -z "$SECURE" ]]; then
    echo "SSL disabled; removing HTTP to HTTPS redirect block (if present)..."
    # Remove the entire server block for port 80
    if grep -q 'return 301 https://\$host\$request_uri;' nginx.conf; then
        sed -i.bak '/# !/,/!/d' nginx.conf
    fi
else
    # Check if the HTTP to HTTPS redirect block already exists
    if grep -q 'return 301 https://\$host\$request_uri;' nginx.conf; then
        sed -i.bak '/# !/,/!/d' nginx.conf
    fi

    echo "Creating HTTP to HTTPS redirect..."
    echo -e "# ! DO NOT REMOVE COMMENT
# DO NOT MODIFY, CHANGES WILL BE OVERWRITTEN
server {
    listen ${IP_ADDRESS:+${IP_ADDRESS}:}80;
    server_name ${HOST_ADDRESS%%:*};
    return 301 https://\$host\$request_uri;
}
# DO NOT REMOVE COMMENT !" >> ./nginx.conf
fi

rm -f ./nginx.conf.bak

# nginx.conf is only needed when a host-level nginx fronts the stack (server installs).
# For local setups the bundled nginx container already serves the platform on HTTP_PORT.
if ! command -v nginx >/dev/null 2>&1; then
    echo "Host nginx not found; skipping reload. This is fine for local setups:"
    echo "the platform is served by the bundled nginx container on port ${HTTP_PORT}."
    echo "On a server, install nginx, link nginx.conf into its sites-enabled and run 'nginx -s reload'."
    exit 0
fi

if [ -n "${NGINX_NO_RELOAD:-}" ]; then
    echo "Not reloading host nginx (setup.sh --no-start)."
    exit 0
fi

read -p "Do you want to run 'nginx -s reload' now to load your updated platform config? (Y/n): " RUN_NGINX
case "${RUN_NGINX:-Y}" in  
    [Yy]* )
        echo -e "\033[1;32mRunning 'nginx -s reload' now...\033[0m"
        if [ "$(id -u)" -eq 0 ]; then
            nginx -s reload
        elif command -v sudo >/dev/null 2>&1; then
            sudo nginx -s reload
        else
            echo "Not running as root and 'sudo' is not available; run 'nginx -s reload' yourself as root."
        fi
        ;;
    [Nn]* )
        echo "You can run 'nginx -s reload' later to load your updated platform config."
        ;;
esac