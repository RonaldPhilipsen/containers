#!/usr/bin/env bash
# Smoke test for the tf-runner image. Usage: test.sh <image>
# shellcheck disable=SC2016 # the commands expand in the container
set -euo pipefail
IMAGE="$1"

# Same limits as the runner pods: not root, no capabilities, read-only root
run() {
    docker run --rm --cap-drop ALL --security-opt no-new-privileges --read-only --tmpfs /tmp \
        --entrypoint bash "$IMAGE" -euo pipefail -c "$1"
}

[[ "$(run 'id -u')" == "65532" ]] || { echo "the image must run as user 65532" >&2; exit 1; }
run 'for c in crane git jq ssh tar tf-runner tini tofu; do command -v "$c" >/dev/null || { echo "$c is missing" >&2; exit 1; }; done'
run 'crane version; jq --version; ssh -V'

# OpenTofu can run a bash script from a provisioner, as the deploy scripts do
run '
    cd "$(mktemp -d)"
    cat > main.tf <<"TF"
resource "terraform_data" "test" {
  provisioner "local-exec" {
    interpreter = ["bash", "-c"]
    command     = "[[ $(jq -nr .ok) == null ]] && echo provisioner works"
  }
}
TF
    tofu init -no-color >/dev/null
    tofu apply -no-color -auto-approve | grep "provisioner works"
'

echo "tf-runner smoke test passed"
