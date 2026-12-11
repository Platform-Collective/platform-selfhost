#!/usr/bin/env bash
#
# tests/check-versions.sh - the platform version is pinned in several places; check that
# they all agree with HULY_VERSION in .template.huly.conf (the one Docker Compose uses).
#
#   .template.huly.conf       HULY_VERSION, DESKTOP_CHANNEL (same number, no leading letter)
#   kube/**/*.yaml            every platformcollective/* image tag
#   helm/huly/values.yaml     hulyVersion
#   helm/huly/Chart.yaml      appVersion
#
# Usage: tests/check-versions.sh        exits 1 and lists the places that differ

set -euo pipefail
cd "$(dirname "$0")/.."

version=$(sed -n 's/^HULY_VERSION=//p' .template.huly.conf | tail -1)
if [ -z "$version" ]; then
  echo "HULY_VERSION is not set in .template.huly.conf" >&2
  exit 1
fi

rc=0
mismatch() {
  echo "  $1: $2 (expected $3)" >&2
  rc=1
}

# s0.7.441 / v0.7.441 -> 0.7.441
number=${version#[a-z]}
channel=$(sed -n 's/^DESKTOP_CHANNEL=//p' .template.huly.conf | tail -1)
[ "$channel" = "$number" ] || mismatch ".template.huly.conf" "DESKTOP_CHANNEL=$channel" "$number"

while IFS= read -r line; do
  # file:lineno:  image: platformcollective/name:tag
  file=${line%%:*}
  image=$(printf '%s\n' "$line" | sed -E 's/.*image:[[:space:]]*"?([^"[:space:]]+)"?.*/\1/')
  tag=${image##*:}
  [ "$tag" = "$version" ] || mismatch "$file" "$image" "$version"
done < <(grep -rnE '^[[:space:]]*-?[[:space:]]*image:[[:space:]]*"?platformcollective/' kube || true)

helm_version=$(sed -n 's/^hulyVersion:[[:space:]]*//p' helm/huly/values.yaml | tr -d "\"'" | tail -1)
[ "$helm_version" = "$version" ] || mismatch "helm/huly/values.yaml" "hulyVersion: $helm_version" "$version"

app_version=$(sed -n 's/^appVersion:[[:space:]]*//p' helm/huly/Chart.yaml | tr -d "\"'" | tail -1)
[ "$app_version" = "$version" ] || mismatch "helm/huly/Chart.yaml" "appVersion: $app_version" "$version"

if [ $rc -ne 0 ]; then
  echo "Platform version pins disagree with HULY_VERSION=$version in .template.huly.conf (see above)." >&2
  echo "Bump them together." >&2
  exit 1
fi
echo "All platform version pins agree: $version"
