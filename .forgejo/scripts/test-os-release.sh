#!/usr/bin/env bash
# Test that an automatic version has the number of the operating system in the
# image: 45.120 needs VERSION_ID=45 in /etc/os-release. A person changes the
# base image and VERSION in two files, and can forget one of them.
# Usage: test-os-release.sh <local image> <version>
set -euo pipefail

release=$(docker run --rm "$1" sh -c '. /etc/os-release && echo "$VERSION_ID"')
if [[ -z "$release" || "${2%%.*}" != "$release" ]]; then
    echo "::error::The version is $2, but the image has the release '$release'. Change VERSION in docker-bake.hcl." >&2
    exit 1
fi
echo "The version $2 fits the release $release in the image"
