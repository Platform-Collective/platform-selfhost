#!/usr/bin/env bash
#
# tests/setup-test.sh - checks setup.sh and nginx.sh without starting anything.
#
# Runs setup.sh --no-start in a scratch copy of the repository, with the answers to its
# prompts on stdin, and checks the config it writes: a fresh install, re-running on an
# existing install, --quick on an existing install, --secret, and missing prerequisites.
#
# Usage: tests/setup-test.sh

set -euo pipefail
REPO=$(cd "$(dirname "$0")/.." && pwd)
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

failed=0
case_name=""
start() {
    case_name=$1
    rm -rf "$WORK/repo"
    mkdir "$WORK/repo"
    # tracked files only: never the config or secrets of an install in this checkout
    git -C "$REPO" ls-files -z -- ':!tests' ':!helm' ':!kube' | (cd "$REPO" && xargs -0 cp -P --parents -t "$WORK/repo")
    cd "$WORK/repo"
}
ok()   { echo -e "  \033[32mok\033[0m   $case_name: $*"; }
fail() { echo -e "  \033[31mFAIL\033[0m $case_name: $*"; failed=1; }
conf() { sed -n "s/^$1=//p" huly_v7.conf | tail -1; }
expect() { # expect <variable> <value>
    local got
    got=$(conf "$1")
    if [ "$got" = "$2" ]; then ok "$1=$2"; else fail "$1 is '$got', expected '$2'"; fi
}
# setup <answers> [options]: one answer per prompt, separated by '|'
setup() {
    local answers=$1; shift
    printf '%s\n' "${answers//|/$'\n'}" | ./setup.sh --no-start "$@" > "$WORK/out.log" 2>&1
}

# ---------------------------------------------------------------------------
start "fresh localhost install"
setup 'localhost|8087|||||' --db cockroach || fail "setup.sh failed: $(tail -3 "$WORK/out.log")"
expect HOST_ADDRESS localhost:8087
expect HTTP_PORT 8087
expect SECURE ""
expect DB_TYPE cockroach
grep -q 'server_name localhost;' nginx.conf && ok "nginx.conf server_name has no port" || fail "nginx.conf: $(grep server_name nginx.conf)"
grep -q 'Will you serve' "$WORK/out.log" && fail "asked about SSL for localhost" || ok "no SSL question for localhost"

# ---------------------------------------------------------------------------
case_name="re-run with another port"
cp huly_v7.conf "$WORK/before.conf"
setup '|9000|||||' || fail "setup.sh failed: $(tail -3 "$WORK/out.log")"
expect HOST_ADDRESS localhost:9000
expect HTTP_PORT 9000
expect SECURE ""
grep -q 'Will you serve' "$WORK/out.log" && fail "asked about SSL for localhost" || ok "no SSL question for localhost"

case_name="re-run with no changes"
cp huly_v7.conf "$WORK/before.conf"
setup '||||||' || fail "setup.sh failed: $(tail -3 "$WORK/out.log")"
cmp -s huly_v7.conf "$WORK/before.conf" && ok "config unchanged" || fail "config changed: $(diff "$WORK/before.conf" huly_v7.conf | head -5)"

# ---------------------------------------------------------------------------
start "IP install"
setup '192.168.1.5|8087|||||' --db postgres || fail "setup.sh failed: $(tail -3 "$WORK/out.log")"
expect HOST_ADDRESS 192.168.1.5:8087
expect DB_TYPE postgres
setup '|8088|||||' || fail "setup.sh failed: $(tail -3 "$WORK/out.log")"
expect HOST_ADDRESS 192.168.1.5:8088
expect DB_TYPE postgres

# ---------------------------------------------------------------------------
start "domain install with SSL"
setup 'huly.example.com|8087|y|||||' --db cockroach || fail "setup.sh failed: $(tail -3 "$WORK/out.log")"
expect HOST_ADDRESS huly.example.com
expect SECURE true
grep -q 'server_name huly.example.com;' nginx.conf && grep -q 'listen 443 ssl;' nginx.conf \
    && ok "nginx.conf serves the domain over SSL" || fail "nginx.conf: $(grep -E 'server_name|listen' nginx.conf | tr '\n' ' ')"
cp huly_v7.conf "$WORK/before.conf"
setup '|||||||' || fail "setup.sh failed: $(tail -3 "$WORK/out.log")"
cmp -s huly_v7.conf "$WORK/before.conf" && ok "re-run keeps the config" || fail "config changed: $(diff "$WORK/before.conf" huly_v7.conf | head -5)"

# ---------------------------------------------------------------------------
case_name="--quick on an existing install"
sed -i.bak -e "s/^TITLE=.*/TITLE='My Company'/" -e 's/^HTTP_BIND=.*/HTTP_BIND=127.0.0.1/' \
    -e 's/^DOCKER_NAME=.*/DOCKER_NAME=myhuly/' -e 's|^VOLUME_FILES_PATH=.*|VOLUME_FILES_PATH=/srv/files|' huly_v7.conf
rm -f huly_v7.conf.bak
cp huly_v7.conf "$WORK/before.conf"
./setup.sh --quick --no-start > "$WORK/out.log" 2>&1 || fail "setup.sh failed: $(tail -3 "$WORK/out.log")"
cmp -s huly_v7.conf "$WORK/before.conf" && ok "settings kept" || fail "config changed: $(diff "$WORK/before.conf" huly_v7.conf | head -8)"
if ./setup.sh --quick --no-start --db postgres > "$WORK/out.log" 2>&1; then
    fail "switched the database of an existing install"
else
    ok "refuses to switch the database"
fi

start "--quick on a new install"
./setup.sh --quick --no-start > "$WORK/out.log" 2>&1 || fail "setup.sh failed: $(tail -3 "$WORK/out.log")"
expect HOST_ADDRESS localhost:8087
expect HTTP_PORT 8087
expect DOCKER_NAME huly_v7
expect DB_TYPE cockroach

# ---------------------------------------------------------------------------
case_name="--secret"
old_secret=$(cat .huly.secret)
./setup.sh --quick --no-start > /dev/null 2>&1
[ "$(cat .huly.secret)" = "$old_secret" ] && ok "secret kept without --secret" || fail "secret changed without --secret"
setup '||||||' --secret || fail "setup.sh failed: $(tail -3 "$WORK/out.log")"
[ "$(cat .huly.secret)" != "$old_secret" ] && [ "$(conf SECRET)" = "$(cat .huly.secret)" ] \
    && ok "--secret generates a new secret on an existing install" || fail "--secret did not replace the secret"

# ---------------------------------------------------------------------------
case_name="config permissions"
mode() { ls -l "$1" | cut -c1-10; }
chmod 600 huly_v7.conf
setup '||||||' || fail "setup.sh failed: $(tail -3 "$WORK/out.log")"
[ "$(mode huly_v7.conf)" = "-rw-------" ] && ok "re-run keeps a restricted mode" || fail "mode after re-run: $(mode huly_v7.conf)"
./setup.sh --quick --no-start > "$WORK/out.log" 2>&1 || fail "setup.sh failed: $(tail -3 "$WORK/out.log")"
[ "$(mode huly_v7.conf)" = "-rw-------" ] && ok "--quick keeps a restricted mode" || fail "mode after --quick: $(mode huly_v7.conf)"

# ---------------------------------------------------------------------------
case_name="--reset-volumes"
sed -i.bak 's|^VOLUME_FILES_PATH=.*|VOLUME_FILES_PATH=/srv/files|' huly_v7.conf && rm -f huly_v7.conf.bak
./setup.sh --reset-volumes > "$WORK/out.log" 2>&1 || fail "setup.sh failed: $(tail -3 "$WORK/out.log")"
expect VOLUME_FILES_PATH ""
[ ! -e huly_v7.conf.bak ] && ok "no backup file left behind" || fail "huly_v7.conf.bak left behind"

# ---------------------------------------------------------------------------
case_name="missing envsubst"
# a PATH with everything except envsubst
mkdir "$WORK/bin"
IFS=: read -r -a path_dirs <<< "$PATH"
for d in "${path_dirs[@]}"; do
    for f in "$d"/*; do
        [ -x "$f" ] && [ ! -d "$f" ] || continue
        b=$(basename "$f")
        [ "$b" = envsubst ] || [ -e "$WORK/bin/$b" ] || ln -s "$f" "$WORK/bin/$b"
    done
done
cp huly_v7.conf "$WORK/before.conf"
if PATH="$WORK/bin" ./setup.sh --quick --no-start > "$WORK/out.log" 2>&1; then
    fail "setup.sh succeeded without envsubst"
else
    ok "setup.sh fails"
fi
grep -q 'envsubst' "$WORK/out.log" && ok "the error names envsubst" || fail "error does not mention envsubst: $(tail -3 "$WORK/out.log")"
cmp -s huly_v7.conf "$WORK/before.conf" && ok "existing config untouched" || fail "config was modified"

case_name="failing envsubst"
printf '#!/bin/sh\nexit 1\n' > "$WORK/bin/envsubst" && chmod +x "$WORK/bin/envsubst"
if PATH="$WORK/bin" ./setup.sh --quick --no-start > "$WORK/out.log" 2>&1; then
    fail "setup.sh succeeded although the config could not be generated"
else
    ok "setup.sh fails"
fi
cmp -s huly_v7.conf "$WORK/before.conf" && ok "existing config untouched" || fail "config was modified"
[ ! -e huly_v7.conf.new ] && ok "no partial config left behind" || fail "huly_v7.conf.new left behind"

echo ""
if [ "$failed" = 0 ]; then
    echo -e "\033[1;32mAll setup.sh checks passed.\033[0m"
else
    echo -e "\033[1;31mSome setup.sh checks failed.\033[0m"
    exit 1
fi
