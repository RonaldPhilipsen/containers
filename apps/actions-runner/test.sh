#!/usr/bin/env bash
# Smoke test for the actions-runner image. Usage: test.sh <image>
# shellcheck disable=SC2016 # the commands expand in the container
set -euo pipefail
IMAGE="$1"

# Same limits as the runner pods in home-ops: not root, no capabilities
run() { docker run --rm --cap-drop ALL --security-opt no-new-privileges --entrypoint bash "$IMAGE" -euo pipefail -c "$1"; }

[[ "$(run 'id -u')" == "1001" ]] || { echo "the image must run as user 1001" >&2; exit 1; }
# The call that sigstore/cosign-installer makes
[[ "$(run 'envsubst <<<"\$HOME/.cosign"')" == "/home/runner/.cosign" ]] || { echo "envsubst does not work" >&2; exit 1; }
run 'test -x /home/runner/run.sh'
run 'for c in curl gh git jo jq sponge wget yq zstd; do command -v "$c" >/dev/null || { echo "$c is missing" >&2; exit 1; }; done'

echo "actions-runner smoke test passed"
