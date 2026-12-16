#!/usr/bin/env bash
# Smoke test for the forgejo-job image. Usage: test.sh <image>
# shellcheck disable=SC2016 # the commands expand in the container
set -euo pipefail
IMAGE="$1"

# Same limits as the job pods in home-ops: not root, no capabilities
run() { docker run --rm --cap-drop ALL --security-opt no-new-privileges --entrypoint bash "$IMAGE" -euo pipefail -c "$1"; }

[[ "$(run 'echo "$(id -u):$(id -g)"')" == "1000:1000" ]] || { echo "the image must run as user 1000:1000" >&2; exit 1; }
[[ "$(run 'echo "$HOME"; touch "$HOME/x"')" == "/home/ubuntu" ]] || { echo "HOME must be /home/ubuntu and writable" >&2; exit 1; }
# The call that sigstore/cosign-installer makes
[[ "$(run 'envsubst <<<"\$HOME/.cosign"')" == "/home/ubuntu/.cosign" ]] || { echo "envsubst does not work" >&2; exit 1; }
run 'for c in clang cmake curl docker file g++ gcc gh git git-lfs gpg jo jq ld.lld make mold ninja node npm npx pkg-config python3 rsync shellcheck sponge ssh unzip wget xz yq zip zstd; do command -v "$c" >/dev/null || { echo "$c is missing" >&2; exit 1; }; done'
run 'node -e "process.exit(0)"; npm --version; yq --version; gh --version; git lfs version'
run 'docker --version; docker buildx version; docker compose version'
run 'python3 -m venv /tmp/v && /tmp/v/bin/pip --version'
# Compile and link with both linkers, and against OpenSSL
run 'cd /tmp; echo "int main(){return 0;}" > a.c; for l in mold lld; do clang -fuse-ld=$l a.c -o a && ./a; gcc -fuse-ld=$l a.c -o a && ./a; done; pkg-config --exists openssl'

echo "forgejo-job smoke test passed"
