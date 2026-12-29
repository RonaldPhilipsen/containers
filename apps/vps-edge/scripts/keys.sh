#!/usr/bin/env bash
# Copy the keys of Towonel between the VPS and 1Password.
#
#   keys.sh pull <host> [--force]   save the keys of the server in 1Password
#   keys.sh push <host> [--force]   restore the saved keys on the server
#
# The set is node.key, hub_kek.key, invite_hash.key, operator.key and the ACME
# account folders of Caddy. It is one tar file in the document item
# vps-edge-keys in the vault Personal. push also writes the OTLP token of the
# server, from the item otlp-external-vps in the vault Kubernetes.
#
# If push changes hub_kek.key or invite_hash.key, the database hub.db does not
# fit any more. push then moves it to a backup next to it.
#
# ssh logs in as admin and uses your SSH configuration. No key is written to a
# file on this computer, or put in an argument or an environment variable. The
# script holds the archive in shell variables, which stay in memory.
set +x # A trace would print the keys.
set -euo pipefail

ITEM=vps-edge-keys
VAULT=Personal
TOKEN_ITEM=otlp-external-vps
TOKEN_VAULT=Kubernetes
KEY_FILES=(node.key hub_kek.key invite_hash.key operator.key)

# Towonel and Caddy run as this user. The remote tar runs as this user too, so
# the files get the right owner, and a link in the folder cannot make root
# read or write another file.
AS_TOWONEL=(setpriv --reuid=10001 --regid=10001 --clear-groups)

# The remote programs. They hold no secret, because a secret comes on stdin.
# shellcheck disable=SC2016
PULL_SCRIPT='
set -euo pipefail
cd /var/lib/towonel
for f in "$@"; do
    [ -f "$f" ] || { echo "keys.sh: /var/lib/towonel/$f is missing on the server" >&2; exit 3; }
done
shopt -s nullglob
tar -cf - --sort=name -- "$@" caddy/acme/*/users
'

# The next two programs run as the user of Towonel, in the staging folder.
#
# Make the folders that the files need, and stop if a folder is in the place of
# a file. After this, the renames have nothing left that can stop them.
# shellcheck disable=SC2016
PREPARE_SCRIPT='
set -euo pipefail
live=/var/lib/towonel
find . -mindepth 1 -type d -print0 | (cd "$live" && xargs -0r mkdir -p --)
find . -type f -print0 | while IFS= read -r -d "" file; do
    if [ -d "$live/$file" ]; then
        echo "keys.sh: $live/${file#./} is a folder, so nothing changed." >&2
        exit 1
    fi
done
'

# Towonel stops at each start if hub_kek.key or invite_hash.key does not fit
# hub.db. So if one of them changes, move the database away first. It then
# makes a new one. Other keys can change with the same database.
# shellcheck disable=SC2016
SWAP_SCRIPT='
set -euo pipefail
live=/var/lib/towonel
changed=no moved=no
for key in hub_kek.key invite_hash.key; do
    if [ -e "$live/$key" ] && ! cmp -s "$key" "$live/$key"; then changed=yes; fi
done
if [ "$changed" = yes ]; then
    backup=$live/hub.db.backup-$(date -u +%Y%m%dT%H%M%SZ)
    while [ -e "$backup" ]; do backup=$backup.1; done
    for suffix in "" -wal -shm -journal; do
        if [ -e "$live/hub.db$suffix" ]; then
            mv -T "$live/hub.db$suffix" "$backup$suffix"
            moved=yes
        fi
    done
fi
find . -type f -print0 | while IFS= read -r -d "" file; do
    mv -fT "$file" "$live/$file"
done
# Print this last. If the connection is lost, echo stops this program.
if [ "$moved" = yes ]; then
    echo "The keys on the server changed, so its database moved to the backup"
    echo "$backup"
    echo "The invites and tenants in that database are not active now."
fi
'

# The whole archive arrives before anything changes, so a broken connection
# changes nothing. The files go to a staging folder first, and then take the
# place of the old ones with renames. The service starts again also if this
# fails. A start can succeed although the hub stops a moment later, so wait
# for its port.
# shellcheck disable=SC2016
PUSH_SCRIPT='
set -euo pipefail
force=$1 as_towonel=$2 prepare=$3 swap=$4 wait=$5
archive=$(base64 -w0)
printf %s "$archive" | base64 -d | tar -tf - >/dev/null
if [ "$force" != yes ] && [ -e /var/lib/towonel/node.key ]; then
    echo "keys.sh: node.key exists on the server, so nothing changed." >&2
    echo "keys.sh: A new server makes its own keys at the first boot." >&2
    echo "keys.sh: --force replaces the keys of the server with the saved keys." >&2
    echo "keys.sh: The keys that the server has now are then lost." >&2
    exit 4
fi
umask 077
staging=$($as_towonel mktemp -d /var/lib/towonel/.restore.XXXXXX)
stopped=no
finish() {
    cd /
    $as_towonel rm -rf -- "$staging" || echo "keys.sh: remove $staging by hand" >&2
    if [ "$stopped" = yes ]; then systemctl start towonel.service; fi
}
trap finish EXIT
cd "$staging"
printf %s "$archive" | base64 -d | $as_towonel tar -xf - --no-same-permissions
$as_towonel bash -c "$prepare"
stopped=yes
systemctl stop towonel.service
$as_towonel bash -c "$swap"
systemctl start towonel.service
stopped=no
for ((second = 0; second < wait; second++)); do
    if (exec 3<>/dev/tcp/127.0.0.1/9091) 2>/dev/null; then exit 0; fi
    sleep 1
done
echo "keys.sh: the keys are in place and towonel.service started, but the hub" >&2
echo "keys.sh: does not answer on 127.0.0.1:9091 after $wait seconds." >&2
echo "keys.sh: Possibly /var/lib/towonel/hub.db does not fit the keys, for" >&2
echo "keys.sh: example if hub_kek.key was missing on the server before." >&2
echo "keys.sh: See journalctl -u towonel.service on the server." >&2
exit 5
'

# How long push waits for the hub, in seconds.
HUB_WAIT=60

# A rename in the same folder, so the collector never reads half a token.
# shellcheck disable=SC2016
TOKEN_SCRIPT='
set -euo pipefail
umask 077
new=$(mktemp /etc/vps-edge/.otlp-token.XXXXXX)
trap "rm -f \"$new\"" EXIT
cat >"$new"
grep -q . "$new"
chown root:otelcol "$new"
chmod 0640 "$new"
mv -f "$new" /etc/vps-edge/otlp-token
systemctl start otelcol.service
'

die() {
    echo "keys.sh: $1" >&2
    exit 1
}

usage() {
    echo "usage: keys.sh pull|push <host> [--force]" >&2
    exit 2
}

# remote <command...>: run a command with sudo on the server. ssh gives one
# string to the remote shell, so quote each word for it.
remote() {
    ssh -T -l admin -- "$HOST" "sudo$(printf ' %q' "$@")"
}

# The functions below get an archive as base64 text, because a shell variable
# cannot hold the zero bytes of a tar file.
unpack() { printf '%s' "$1" | base64 -d; }

# check_archive <archive>: stop if it has anything else than the four keys and
# files in the account folders.
check_archive() {
    local listing names name
    listing=$(unpack "$1" | tar -tvPf - --quoting-style=escape) \
        || die "the archive is damaged"
    names=$(unpack "$1" | tar -tPf - --quoting-style=escape) \
        || die "the archive is damaged"
    # The first letter is the type: a file or a folder. No links, no devices.
    # grep reads here-strings, not pipes. With pipefail, a grep that stops at
    # the first match makes the pipe fail, and the match looks like no match.
    if grep -q '^[^-d]' <<<"$listing"; then
        die "the archive has a link or a special file"
    fi
    # A backslash is how tar shows a newline or another strange character.
    if grep -Evxq '(node|hub_kek|invite_hash|operator)\.key|caddy/acme/[^/\]+/users/[^\]*' <<<"$names" \
        || grep -Eq '(^|/)\.\.?(/|$)' <<<"$names"; then
        die "the archive has an unexpected name"
    fi
    [ -z "$(printf '%s\n' "$names" | sort | uniq -d)" ] \
        || die "the archive has a name two times"
    for name in "${KEY_FILES[@]}"; do
        grep -Fxq "$name" <<<"$names" || die "the archive has no $name"
    done
}

# content <archive>: one line with the name and the checksum of each file.
# Times and the order of the files do not count.
content() {
    # tar gives this command to a shell, with the name in TAR_FILENAME.
    # shellcheck disable=SC2016
    unpack "$1" \
        | tar -xf - --to-command='printf "%s " "$TAR_FILENAME"; sha256sum' \
        | LC_ALL=C sort
}

# item_count <vault> <title>: how many items have this title. It fails if op
# cannot list the vault, so that an error never looks like a missing item.
item_count() {
    op item list --vault "$1" --format json </dev/null \
        | jq --arg title "$2" '[.[] | select(.title == $title)] | length'
}

saved_archive() {
    op document get "$ITEM" --vault "$VAULT" </dev/null | base64 -w0
}

pull() {
    local archive names count saved new_content saved_content
    archive=$(remote "${AS_TOWONEL[@]}" bash -c "$PULL_SCRIPT" keys.sh "${KEY_FILES[@]}" \
        </dev/null | base64 -w0) || die "cannot read the keys of the server"
    check_archive "$archive"
    names=$(unpack "$archive" | tar -tf -)
    if ! grep -q '^caddy/acme/' <<<"$names"; then
        echo "The server has no ACME account of Caddy yet, so only the keys are in the set."
    fi

    count=$(item_count "$VAULT" "$ITEM") || die "cannot list the vault $VAULT"
    case "$count" in
        0)
            unpack "$archive" | op document create - --title "$ITEM" --vault "$VAULT" \
                --file-name "$ITEM.tar" >/dev/null
            echo "Saved the keys in the new item $ITEM."
            ;;
        1)
            saved=$(saved_archive) || die "cannot read the item $ITEM"
            new_content=$(content "$archive")
            saved_content=$(content "$saved") || die "the item $ITEM is not a tar file"
            if [ "$new_content" = "$saved_content" ]; then
                echo "Nothing changed: the item $ITEM has the same keys."
                return
            fi
            [ "$FORCE" = yes ] || die "the item $ITEM has other keys or accounts than the server.
--force replaces them. 1Password keeps the old version in the item history."
            unpack "$archive" | op document edit "$ITEM" - --vault "$VAULT" \
                --file-name "$ITEM.tar" >/dev/null
            echo "Updated the item $ITEM."
            ;;
        *) die "the vault $VAULT has $count items with the title $ITEM" ;;
    esac
}

push_token() {
    local count token
    count=$(item_count "$TOKEN_VAULT" "$TOKEN_ITEM") \
        || die "the keys are on the server, but the vault $TOKEN_VAULT cannot be listed"
    if [ "$count" = 0 ]; then
        echo "WARNING: the vault $TOKEN_VAULT has no item $TOKEN_ITEM." >&2
        echo "WARNING: The server sends no logs, metrics or traces without its token." >&2
        echo "WARNING: Make the item, then run push again with --force." >&2
        return
    fi
    token=$(op read "op://$TOKEN_VAULT/$TOKEN_ITEM/password" </dev/null) \
        || die "the keys are on the server, but the token cannot be read"
    printf '%s\n' "$token" | remote bash -c "$TOKEN_SCRIPT" \
        || die "the keys are on the server, but the token or otelcol.service failed"
    echo "Wrote the OTLP token and started otelcol.service."
}

push() {
    local archive
    [ "$(item_count "$VAULT" "$ITEM")" = 1 ] \
        || die "cannot find exactly one item $ITEM in the vault $VAULT"
    archive=$(saved_archive) || die "cannot read the item $ITEM"
    check_archive "$archive"
    printf '%s' "$archive" | base64 -d \
        | remote bash -c "$PUSH_SCRIPT" keys.sh "$FORCE" "${AS_TOWONEL[*]}" \
            "$PREPARE_SCRIPT" "$SWAP_SCRIPT" "$HUB_WAIT" \
        || die "push did not complete"
    echo "Restored the keys, and the hub answers."
    push_token
}

[ $# -ge 2 ] && [ $# -le 3 ] || usage
COMMAND=$1 HOST=$2 FORCE=no
if [ $# = 3 ]; then
    [ "$3" = --force ] || usage
    FORCE=yes
fi
# ssh would read such a value as an option.
[[ $HOST != -* ]] || die "the host must not start with -"

case "$COMMAND" in
    pull) pull ;;
    push) push ;;
    *) usage ;;
esac
