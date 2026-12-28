#!/usr/bin/env bash
# Print the version and the channel of an app, as lines for GITHUB_OUTPUT.
# Usage: release-options.sh <app folder> <VERSION of docker-bake.hcl> <run number>
#
# An app can have a file release.env with these lines:
#   AUTO_VERSION=true  The version is <first part of VERSION>.<run number>. The
#                      first part must be VERSION_ID in /etc/os-release.
#   CHANNEL=stable     A release moves this tag to the new image.
# Without the file, the version is VERSION, and there is no channel. The file
# is data and never runs as a script. Any other line is an error.
set -euo pipefail

file="$1/release.env"
version="$2"
run_number="$3"
auto_version=false
channel=""

fail() {
    echo "::error::$1" >&2
    exit 1
}

if [[ -e "$file" || -L "$file" ]]; then
    [[ -f "$file" && ! -L "$file" ]] || fail "$file is not a normal file"
    number=0
    seen=" "
    while IFS= read -r line || [[ -n "$line" ]]; do
        number=$((number + 1))
        case "$line" in
            '' | '#'*) continue ;;
            AUTO_VERSION=true) auto_version=true ;;
            CHANNEL=stable) channel=stable ;;
            # Do not print the line, because the runner reads commands from the output.
            *) fail "$file: line $number is not a known option with a known value" ;;
        esac
        [[ "$seen" != *" ${line%%=*} "* ]] || fail "$file: line $number sets an option again"
        seen+="${line%%=*} "
    done <"$file"
    # Without a number that goes up, CI cannot see which image is newer.
    [[ -z "$channel" || "$auto_version" == true ]] || fail "$file: CHANNEL needs AUTO_VERSION=true"
fi

if [[ "$auto_version" == true ]]; then
    [[ "$version" =~ ^([1-9][0-9]*)\.[0-9]+$ ]] \
        || fail "AUTO_VERSION needs a VERSION such as 45.0 in docker-bake.hcl"
    version="${BASH_REMATCH[1]}"
    [[ "$run_number" =~ ^[1-9][0-9]*$ ]] || fail "the run number is not a number"
    version+=".$run_number"
fi

echo "version=$version"
echo "auto-version=$auto_version"
echo "channel=$channel"
