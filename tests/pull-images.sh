#!/usr/bin/env bash
#
# tests/pull-images.sh - CI helper: pull the images of a Compose stack, retrying failed
# pulls, before the stack is installed. A registry that times out for a moment
# (Docker Hub, docker.redpanda.com) would otherwise fail the job in setup.sh, which pulls
# each image once. Images that are already present (for example built locally) are skipped.
#
# HULY_VERSION is read from .template.huly.conf in DIR, so pin the version under test
# before running this.
#
# Usage: tests/pull-images.sh DIR [COMPOSE_FILE...]    (default: compose.yml)

set -euo pipefail

dir=${1:?usage: $0 DIR [COMPOSE_FILE...]}
shift
cd "$dir"

args=()
for f in "$@"; do
    [ -n "$f" ] && args+=(-f "$f")
done
[ ${#args[@]} -eq 0 ] && args=(-f compose.yml)

version=$(sed -n 's/^HULY_VERSION=//p' .template.huly.conf | tail -1)
[ -n "$version" ] || { echo "no HULY_VERSION in $dir/.template.huly.conf" >&2; exit 1; }

# Only the image names matter here: other variables may be unset (Compose warns about them).
images=$(HULY_VERSION="$version" DOCKER_NAME=pull-images docker compose "${args[@]}" config --images 2>/dev/null | sort -u)
[ -n "$images" ] || { echo "no images found in ${args[*]}" >&2; exit 1; }

pull_one() {
    local img=$1 attempt
    docker image inspect "$img" > /dev/null 2>&1 && { echo "present: $img"; return 0; }
    for attempt in 1 2 3 4; do
        if docker pull -q "$img" > /dev/null 2> "/tmp/pull-error.$$.$BASHPID"; then
            echo "pulled:  $img"
            return 0
        fi
        echo "pull of $img failed (attempt $attempt): $(tail -c 300 "/tmp/pull-error.$$.$BASHPID")"
        [ "$attempt" = 4 ] || sleep $((attempt * 15))
    done
    echo "::error title=pull-images.sh::could not pull $img after 4 attempts"
    return 1
}
export -f pull_one

# a few in parallel, like docker compose pull
echo "$images" | xargs -P 4 -I{} bash -c 'pull_one "$1"' _ {}
