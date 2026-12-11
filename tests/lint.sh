#!/usr/bin/env bash
#
# tests/lint.sh - static checks for the shell scripts: syntax (bash -n) and shellcheck.
#
# Usage:
#   tests/lint.sh              check every tracked *.sh file
#   tests/lint.sh FILE...      check only these files
#
# Fails on shellcheck warnings and errors (not on style notes). Runs nothing: safe on a
# server with a live install.

set -euo pipefail
cd "$(dirname "$0")/.."

if [ $# -gt 0 ]; then
  files=("$@")
else
  files=()
  while IFS= read -r f; do files+=("$f"); done < <(git ls-files '*.sh')
fi

if ! command -v shellcheck >/dev/null 2>&1; then
  echo "shellcheck is not installed (https://www.shellcheck.net); only syntax is checked" >&2
fi

rc=0
for f in "${files[@]}"; do
  [ -f "$f" ] || { echo "$f: no such file" >&2; rc=1; continue; }
  bash -n "$f" || rc=1
  command -v shellcheck >/dev/null 2>&1 || continue
  exclude=()
  case "$f" in
    # Known findings, to be fixed in a separate change:
    # SC1090 (source of the generated config), SC2155 (export VAR=$(...)).
    setup.sh|./setup.sh) exclude=(-e "SC1090,SC2155") ;;
  esac
  shellcheck -S warning ${exclude[@]+"${exclude[@]}"} "$f" || rc=1
done

exit $rc
