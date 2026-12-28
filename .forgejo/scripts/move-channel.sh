#!/usr/bin/env bash
# Move a channel tag, for example stable, to a released image.
# Usage: move-channel.sh <local image> <image> <version> <digest> <channel>
#
# Run this only after all tests, because the server installs what the channel
# points to. The local image is the one that CI just built, and it has skopeo.
set -euo pipefail

local_image="$1"
image="$2"
version="$3"
digest="$4"
channel="$5"

fail() {
    echo "::error::$1" >&2
    exit 1
}

[[ "$version" =~ ^[0-9]+\.[0-9]+$ ]] || fail "'$version' is not an automatic version"
[[ "$digest" =~ ^sha256:[0-9a-f]{64}$ ]] || fail "'$digest' is not a digest"
[[ "$channel" == stable ]] || fail "'$channel' is not a known channel"

# Print the tags that are automatic versions, with the highest run number first.
versions() {
    docker run --rm "$local_image" skopeo list-tags "docker://$image" \
        | jq --raw-output '[.Tags[] | select(test("^[0-9]+\\.[0-9]+$"))]
            | sort_by(split(".")[1] | tonumber) | reverse | .[]'
}

# The releases wait for each other (release.yaml), but a person can run an old
# one again. A release pushes its version a long time before it moves the channel.
# So if a newer version exists, that release moves the channel, not this one.
# Compare the run numbers only: they also go up if the Fedora release goes back.
for attempt in 1 2 3; do
    [[ "$attempt" == 1 ]] || sleep 10
    list=$(versions) || list=""
    # A list without this version is old or not complete.
    ! grep --quiet --fixed-strings --line-regexp -e "$version" <<<"$list" || break
    list=""
done
[[ -n "$list" ]] || fail "The list of tags of $image does not have $version; $channel did not move"
newest=$(head --lines=1 <<<"$list")
[[ "$newest" == "$version" ]] \
    || fail "$newest is newer than $version; $channel did not move. To release again, start a new run."

# The signature belongs to this digest. Docker can put an image into a new
# index, and that would have another digest without a signature.
result=$(docker buildx imagetools create --dry-run --tag "$image:$channel" "$image@$digest")
[[ "sha256:$(printf '%s' "$result" | sha256sum | cut -d' ' -f1)" == "$digest" ]] \
    || fail "$channel would get another digest than $digest; it did not move"

# From here, the tag can have moved also after an error, for example if the
# answer of the registry got lost. So read the tag in all cases.
docker buildx imagetools create --tag "$image:$channel" "$image@$digest" \
    || echo "The move gave an error. Reading $channel to see if it moved." >&2
for attempt in 1 2 3; do
    [[ "$attempt" == 1 ]] || sleep 10
    now=$(docker buildx imagetools inspect "$image:$channel" --format '{{ json . }}' \
        | jq --raw-output '.manifest.digest') || now=""
    if [[ "$now" == "$digest" ]]; then
        echo "$image:$channel is now $version, $digest"
        exit 0
    fi
done
fail "$channel possibly moved to $version, $digest, but the registry shows '${now:-no answer}'. Look at the tag by hand, because the server installs what it points to."
