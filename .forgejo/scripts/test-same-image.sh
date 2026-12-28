#!/usr/bin/env bash
# Test that the pushed image has the same layers as the image that CI tested.
# Usage: test-same-image.sh <local image> <image>@<digest>
#
# The push is a second build. It normally takes all layers from the cache. If
# the cache is lost, it installs packages again, and they can be other ones.
set -euo pipefail

fail() {
    echo "::error::$1" >&2
    exit 1
}

# CI tests one platform, so an image for another one is not tested. The
# attestations in the index have the platform "unknown".
count=$(docker buildx imagetools inspect --raw "$2" \
    | jq '[.manifests[]? | select(.platform.os != "unknown")] | length')
[[ "$count" == 1 ]] || fail "$2 has $count platforms, and CI can test only one"

# With one platform, buildx prints its config. Stop if there is no list.
layers='if type == "array" and length > 0 then . else error("no layers") end'
pushed=$(docker buildx imagetools inspect "$2" --format '{{ json .Image }}' \
    | jq --compact-output ".rootfs.diff_ids | $layers")
tested=$(docker image inspect --format '{{ json .RootFS.Layers }}' "$1" \
    | jq --compact-output "$layers")
if [[ "$pushed" != "$tested" ]]; then
    diff --label pushed --label tested --unified=0 <(jq --raw-output '.[]' <<<"$pushed") <(jq --raw-output '.[]' <<<"$tested") >&2 || true
    fail "$2 is not the image that CI tested. Start a new run to release."
fi
echo "$2 has the layers of the tested image"
