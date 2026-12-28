#!/usr/bin/env bash
# Make an image index like the one that BuildKit makes in the CI: the image
# <tag>-amd64 and an attestation. Its tag is <tag>. Print its digest. run.sh
# starts this in the container with the registry.
set -euo pipefail
tag=$1
url=http://127.0.0.1:5055/v2/vps-edge
manifest=application/vnd.oci.image.manifest.v1+json
index=application/vnd.oci.image.index.v1+json

digest_of() { echo "sha256:$(sha256sum "$1" | cut -d' ' -f1)"; }

# upload <media type> <tag>: send the manifest from stdin and describe it
upload() {
    cat >/tmp/manifest
    curl -fsS -X PUT -H "Content-Type: $1" --data-binary @/tmp/manifest "$url/manifests/$2" >&2
    jq -nc --arg type "$1" --arg digest "$(digest_of /tmp/manifest)" --argjson size "$(stat -c %s /tmp/manifest)" \
        '{mediaType: $type, digest: $digest, size: $size}'
}

# The content of the attestation is only {}
printf '{}' >/tmp/empty
empty=$(digest_of /tmp/empty)
location=$(curl -fsS -D - -o /dev/null -X POST "$url/blobs/uploads/" | tr -d '\r' | sed -n 's/^[Ll]ocation: //p')
curl -fsS -X PUT -H 'Content-Type: application/octet-stream' --data-binary @/tmp/empty "$location&digest=$empty" >&2

image=$(skopeo inspect --raw --tls-verify=false "docker://127.0.0.1:5055/vps-edge:$tag-amd64" | upload "$manifest" "$tag-amd64")
attestation=$(jq -nc --arg type "$manifest" --arg empty "$empty" '{schemaVersion: 2, mediaType: $type,
    config: {mediaType: "application/vnd.oci.image.config.v1+json", digest: $empty, size: 2},
    layers: [{mediaType: "application/vnd.in-toto+json", digest: $empty, size: 2}]}' | upload "$manifest" "$tag-attestation")
jq -nc --arg type "$index" --argjson image "$image" --argjson attestation "$attestation" '{
    schemaVersion: 2, mediaType: $type, manifests: [
        ($image + {platform: {architecture: "amd64", os: "linux"}}),
        ($attestation + {platform: {architecture: "unknown", os: "unknown"},
            annotations: {"vnd.docker.reference.type": "attestation-manifest",
                "vnd.docker.reference.digest": $image.digest}})]}' \
    | upload "$index" "$tag" | jq -r .digest
