#!/usr/bin/env bash
# Test the signature of a released image in the way that the server does it.
# Usage: test-signature.sh <local image> <image>@<digest>
#
# The local image is the one that CI just built. Its skopeo, policy.json,
# registries.d and public key do the test, and it has no registry login.
# "skopeo inspect" does not check the policy. "skopeo copy" does, but it also
# downloads all layers. The image proxy of skopeo, which bootc uses, checks
# the policy when it opens an image, and reads only the manifests.
set -euo pipefail

local_image="$1"
image="${2%@*}"
digest="$2"
digest="${digest##*@}"

fail() {
    echo "::error::$1" >&2
    exit 1
}

[[ "$digest" =~ ^sha256:[0-9a-f]{64}$ ]] || fail "'$digest' is not a digest"

open_image=$(cat <<'PYTHON'
import json, socket, subprocess, sys

ours, theirs = socket.socketpair(socket.AF_UNIX, socket.SOCK_SEQPACKET)
ours.settimeout(120)
subprocess.Popen(["skopeo", "experimental-image-proxy", "--sockfd", str(theirs.fileno())],
                 pass_fds=[theirs.fileno()])
theirs.close()
for method, args in (("Initialize", []), ("OpenImage", [sys.argv[1]])):
    ours.send(json.dumps({"method": method, "args": args}).encode())
    data = ours.recv(65536)
    if not data:
        sys.exit("skopeo stopped without an answer")
    answer = json.loads(data)
    if answer.get("success") is not True:
        sys.exit(answer.get("error") or "skopeo gave an unknown answer")
print("accepted: " + sys.argv[1])
PYTHON
)

# accepted <digest>: try more than once, for a short fault of the registry.
accepted() {
    local attempt
    for attempt in 1 2 3; do
        [[ "$attempt" == 1 ]] || sleep 10
        if docker run --rm -i "$local_image" python3 - "docker://$image@$1" <<<"$open_image"; then
            return 0
        fi
    done
    return 1
}

# bootc accepts an index if the index or the image for its platform has a
# signature. "skopeo copy" and Podman need the one of the platform. So test
# the index and each image in it. The attestations have the platform "unknown".
index=$(docker buildx imagetools inspect --raw "$image@$digest")
platforms=$(jq --raw-output --exit-status \
    '.manifests[] | select(.platform.os != "unknown") | .digest' <<<"$index") \
    || fail "$image@$digest is not an index with images"
for item in "$digest" $platforms; do
    accepted "$item" \
        || fail "The server would refuse $image@$item. If the package is private, make it public."
done
