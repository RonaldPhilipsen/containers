#!/usr/bin/env bash
# Writes the sha256 of the Linux x64 zip of UPSTREAM_VERSION into
# docker-bake.hcl. Renovate runs it after an update of UPSTREAM_VERSION
# (.renovaterc.json5). After a change by hand, run it yourself.
set -euo pipefail
cd "$(dirname "$0")"

VERSION=$(sed -n '/^variable "UPSTREAM_VERSION"/,/^}/s/^ *default = "\([0-9]*\)"$/\1/p' docker-bake.hcl)
[ -n "$VERSION" ] || { echo "no UPSTREAM_VERSION in docker-bake.hcl" >&2; exit 1; }
URL="https://updater.grayjay.app/Apps/Grayjay.Desktop/${VERSION}/Grayjay.Desktop-linux-x64-v${VERSION}.zip"
SHA256=$(curl -fsSL --retry 3 "$URL" | sha256sum | cut -d ' ' -f 1)
sed -i "/^variable \"UPSTREAM_SHA256\"/,/^}/s/default = \"[0-9a-f]*\"/default = \"${SHA256}\"/" docker-bake.hcl
grep -q "\"${SHA256}\"" docker-bake.hcl || { echo "docker-bake.hcl did not change" >&2; exit 1; }
echo "Grayjay Desktop ${VERSION}: ${SHA256}"
