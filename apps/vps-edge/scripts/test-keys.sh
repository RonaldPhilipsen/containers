#!/usr/bin/env bash
# Test of keys.sh. Usage: test-keys.sh [image]
#
# The server is a container of the vps-edge image, so tar, sudo, the users and
# the file modes are real. Only systemctl is a stub there. On the workstation,
# ssh and op are stubs: ssh runs the remote command in the container as admin,
# and op keeps its items in a temporary folder. All keys are fake.
set -euo pipefail

IMAGE="${1:-localhost/vps-edge:45.0}"
KEYS=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/keys.sh

QUADLET=$(docker run --rm "$IMAGE" cat /usr/share/containers/systemd/towonel.container)
HUB_IMAGE=$(sed -n 's/^Image=//p' <<<"$QUADLET")

T=$(mktemp -d)
C="keys-test-$$"
export T C
watcher=
cleanup() {
    [ -z "$watcher" ] || kill "$watcher" 2>/dev/null || true
    # The hub uses the network of its server, so it goes first.
    docker rm -f "keys-test-$$-hub" "keys-test-$$-real" "keys-test-$$" >/dev/null 2>&1 || true
    docker volume rm -f "keys-test-$$-a" "keys-test-$$-b" >/dev/null 2>&1 || true
    rm -rf "$T"
}
trap cleanup EXIT

fail() {
    echo "FAIL: $1" >&2
    [ ! -f "$T/output" ] || sed 's/^/  output: /' "$T/output" >&2
    exit 1
}
ok() { echo "ok: $1"; }

# The stubs of the workstation. Each one records its arguments and its
# environment, so that the test can search them for secrets.
mkdir "$T/bin" "$T/vaults" "$T/vaults/Personal" "$T/vaults/Kubernetes" "$T/seen"

cat >"$T/bin/ssh" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
echo "$*" | tee -a "$T/seen/ssh.args" >>"$T/ssh.last"
env >>"$T/seen/env"
[ "$1 $2 $3 $4" = '-T -l admin --' ] || { echo "ssh stub: unexpected: $*" >&2; exit 99; }
[ "$5" = vps.test ] || { echo "ssh stub: unknown host $5" >&2; exit 99; }
shift 5
# With this file, the remote program cannot write its messages, as after a lost
# connection.
[ ! -e "$T/no-output" ] || set -- "$* >/dev/full"
exec docker exec -i "$C" runuser -u admin -- bash -c "$*"
STUB

cat >"$T/bin/op" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
echo "$*" >>"$T/seen/op.args"
env >>"$T/seen/env"
[ ! -e "$T/op-signed-out" ] || { echo "[ERROR] you are not signed in" >&2; exit 1; }
case "$*" in
    'item list --vault '*' --format json')
        find "$T/vaults/$4" -type f -printf '%f\n' | jq -R '{title: .}' | jq -s . ;;
    'document get vps-edge-keys --vault Personal')
        cat "$T/vaults/Personal/vps-edge-keys" ;;
    'document create - --title vps-edge-keys --vault Personal --file-name vps-edge-keys.tar')
        [ ! -e "$T/vaults/Personal/vps-edge-keys" ]
        cat >"$T/vaults/Personal/vps-edge-keys"
        echo '{"uuid": "fake"}' ;;
    'document edit vps-edge-keys - --vault Personal --file-name vps-edge-keys.tar')
        # 1Password keeps the old version of an edited item.
        cp "$T/vaults/Personal/vps-edge-keys" "$T/history"
        cat >"$T/vaults/Personal/vps-edge-keys" ;;
    'read op://Kubernetes/otlp-external-vps/password')
        [ ! -e "$T/op-read-fails" ] || { echo "[ERROR] no such field" >&2; exit 1; }
        cat "$T/vaults/Kubernetes/otlp-external-vps"
        echo ;;
    *) echo "op stub: unexpected: $*" >&2; exit 99 ;;
esac
STUB
chmod +x "$T/bin/ssh" "$T/bin/op"

# The server. The systemctl stub records each call, and at a start the files
# that are in place. A small listener takes the place of the hub on 9091, unless
# /tmp/hub-dead exists. With /tmp/real-hub, the stub asks the test to stop and
# start a container with the real program. With /tmp/break-at-stop, the copy
# fails after the stop.
server() { docker exec -i "$C" bash -euo pipefail -s; }
start_server() {
    docker run -d --name "$C" --network none "$@" "$IMAGE" sleep infinity >/dev/null
    server <<'SCRIPT'
cat >/usr/bin/systemctl <<'STUB'
#!/bin/bash
echo "$*" >>/tmp/systemctl.calls
case "$*" in
    'start towonel.service')
        sha256sum /var/lib/towonel/node.key >/tmp/node-at-start 2>&1 || true ;;
    'stop towonel.service')
        if [ -e /tmp/break-at-stop ]; then
            rm -f /var/lib/towonel/node.key
            mkdir -p /var/lib/towonel/node.key/x
        fi ;;
    *) exit 0 ;;
esac
if [ -e /tmp/real-hub ]; then
    echo "$1" >/tmp/request
    while [ -e /tmp/request ]; do sleep 0.1; done
    exit 0
fi
[ ! -e /tmp/listener.pid ] || kill "$(cat /tmp/listener.pid)" 2>/dev/null || true
rm -f /tmp/listener.pid
if [ "$1" = start ] && [ ! -e /tmp/hub-dead ]; then
    setsid python3 -c 'import socket, time
s = socket.socket()
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("127.0.0.1", 9091))
s.listen(50)
time.sleep(3600)' </dev/null >/dev/null 2>&1 &
    echo $! >/tmp/listener.pid
fi
STUB
chmod 0755 /usr/bin/systemctl
: >/tmp/systemctl.calls
chmod 0666 /tmp/systemctl.calls
SCRIPT
}
start_server

# empty_server: the folders as tmpfiles.d makes them, without any file.
empty_server() {
    server <<'SCRIPT'
rm -rf /var/lib/towonel /etc/vps-edge/otlp-token
rm -f /tmp/hub-dead /tmp/break-at-stop
# It warns about /etc of a container, which does not matter here.
systemd-tmpfiles --create --prefix=/var/lib --prefix=/etc/vps-edge --prefix=/var/home 2>/dev/null
: >/tmp/systemctl.calls
rm -f /tmp/node-at-start
SCRIPT
}

# A marker that only the fake secrets of this run have.
marker=$(od -An -N8 -tx1 /dev/urandom | tr -d ' \n')

# server_keys <text>: write new fake keys, as uid 10001 does. Each file has
# the marker and some binary bytes.
server_keys() {
    server <<SCRIPT
cd /var/lib/towonel
umask 077
for f in node.key hub_kek.key invite_hash.key operator.key; do
    { echo "FAKE-$marker-$1-\$f"; head -c 32 /dev/urandom; } >"\$f"
done
chown 10001:10001 ./*.key
SCRIPT
}

# server_accounts: the ACME accounts of two CAs, and files that are not part
# of the set.
server_accounts() {
    server <<SCRIPT
setpriv --reuid=10001 --regid=10001 --clear-groups bash -euo pipefail -c '
umask 077
cd /var/lib/towonel
for ca in acme-v02.api.letsencrypt.org-directory acme.zerossl.com-v2-dv90; do
    mkdir -p caddy/acme/\$ca/users/default
    echo "FAKE-$marker-account \$ca" >caddy/acme/\$ca/users/default/default.json
    echo "FAKE-$marker-accountkey \$ca" >caddy/acme/\$ca/users/default/default.key
done
mkdir -p caddy/certificates/ca/name
echo certificate >caddy/certificates/ca/name/name.crt
echo database >hub.db
'
SCRIPT
}

# The sums of the files of the set.
server_sums() {
    server <<'SCRIPT'
cd /var/lib/towonel
find . -type f \( -name '*.key' -o -path './caddy/acme/*/users/*' \) -print0 \
    | sort -z | xargs -0r sha256sum
SCRIPT
}
server_calls() { docker exec "$C" cat /tmp/systemctl.calls; }

# server_db: a database of the hub, with the files that SQLite adds.
server_db() {
    server <<'SCRIPT'
cd /var/lib/towonel
for s in '' -wal -shm; do echo "database$s" >"hub.db$s"; done
chown 10001:10001 hub.db*
SCRIPT
}
# db_files: the names and contents of the database files and their backups.
db_files() { server <<<'cd /var/lib/towonel; grep -H . hub.db* | LC_ALL=C sort'; }
# no_staging: push leaves no folder of its own behind.
no_staging() {
    [ -z "$(server <<<'find /var/lib/towonel -name ".restore*"')" ] \
        || fail "the staging folder stays"
}

# keys <arguments>: run the script with the stubs. The output goes to
# $T/output and to $T/seen/output.
keys() {
    local status=0
    : >"$T/ssh.last"
    PATH="$T/bin:$PATH" "$KEYS" "$@" >"$T/output" 2>&1 </dev/null || status=$?
    cat "$T/output" >>"$T/seen/output"
    return "$status"
}
expect_ok() { keys "$@" || fail "keys.sh $* stopped with an error"; }
expect_error() { ! keys "$@" || fail "keys.sh $* did not stop with an error"; }
says() { grep -qF -e "$1" "$T/output" || fail "the output does not say: $1"; }

item="$T/vaults/Personal/vps-edge-keys"
members() { tar -tf "$item" | sed 's|/$||' | sort; }

empty_server

# Wrong use.
expect_error
expect_error pull
expect_error copy vps.test
expect_error pull vps.test --fore
expect_error pull -oProxyCommand=true
says 'must not start with'
[ ! -s "$T/ssh.last" ] || fail "a host that starts with - reaches ssh"
ok "wrong use is refused"

# pull
server_keys first
server <<<'rm /var/lib/towonel/operator.key'
expect_error pull vps.test
says '/var/lib/towonel/operator.key is missing'
[ ! -e "$item" ] || fail "pull saves a set with a missing key"
ok "pull refuses a set with a missing key"

server_keys first
touch "$T/op-signed-out"
expect_error pull vps.test
rm "$T/op-signed-out"
[ ! -e "$item" ] || fail "pull creates an item although op does not work"
ok "pull stops if op does not work"

expect_ok pull vps.test
says 'no ACME account'
diff <(members) <(printf '%s\n' hub_kek.key invite_hash.key node.key operator.key) \
    || fail "the item does not have exactly the four keys"
ok "pull saves the four keys without an ACME account"

cp "$item" "$T/first"
sleep 1
server <<<'touch /var/lib/towonel/*.key'
expect_ok pull vps.test
says 'Nothing changed'
cmp -s "$item" "$T/first" || fail "pull changes an item with the same content"
[ ! -e "$T/history" ] || fail "pull edits an item with the same content"
ok "pull changes nothing if the content is the same"

server_keys second
server_accounts
expect_error pull vps.test
says '--force'
cmp -s "$item" "$T/first" || fail "pull replaces the item without --force"
ok "pull refuses to replace different keys without --force"

expect_ok pull vps.test --force
cmp -s "$T/history" "$T/first" || fail "pull --force does not edit the item"
ok "pull --force edits the item"

ca1=caddy/acme/acme-v02.api.letsencrypt.org-directory/users
ca2=caddy/acme/acme.zerossl.com-v2-dv90/users
diff <(members) <(printf '%s\n' \
    "$ca1" "$ca1/default" "$ca1/default/default.json" "$ca1/default/default.key" \
    "$ca2" "$ca2/default" "$ca2/default/default.json" "$ca2/default/default.key" \
    hub_kek.key invite_hash.key node.key operator.key | sort) \
    || fail "the item does not have exactly the keys and the accounts"
[ -z "$(server_calls)" ] || fail "pull calls systemctl"
ok "pull saves the accounts of all CAs and nothing else, and stops no unit"

saved=$(server_sums)
cp "$item" "$T/good"

# grep must not stop early in a pipe. That needs a long list of names.
many() {
    server <<SCRIPT
setpriv --reuid=10001 --regid=10001 --clear-groups bash -euc '
cd /var/lib/towonel/$ca1/default
for i in {1000..4999}; do : >file-with-a-long-name-to-fill-the-pipe-\$i; done
'
SCRIPT
}
many
expect_ok pull vps.test --force
! grep -q 'no ACME account' "$T/output" || fail "pull does not see the accounts in a long list"
expect_ok push vps.test --force
ok "pull and push work with a long list of account files"
cp "$T/good" "$item"

# push
token="FAKE-$marker-token"
printf '%s' "$token" >"$T/vaults/Kubernetes/otlp-external-vps"
token_is() {
    [ "$(docker exec "$C" stat -c '%U %G %a' /etc/vps-edge/otlp-token)" = 'root otelcol 640' ] \
        || fail "the token file has the wrong owner or mode"
    [ "$(docker exec "$C" cat /etc/vps-edge/otlp-token)" = "$1" ] \
        || fail "the token file has the wrong content"
    [ "$(docker exec "$C" ls -A /etc/vps-edge)" = $'otlp-token\ntowonel.env' ] \
        || fail "a temporary file stays in /etc/vps-edge"
}

empty_server
expect_ok push vps.test
[ "$(server_sums)" = "$saved" ] || fail "pull and push do not give identical files"
diff <(server <<<"cd /var/lib/towonel; find . -printf '%U:%G %y %m %p\n' | sort") \
    <({
        printf '10001:10001 d 700 %s\n' . ./caddy ./caddy/acme "./${ca1%/users}" "./${ca2%/users}" \
            "./$ca1" "./$ca1/default" "./$ca2" "./$ca2/default"
        printf '10001:10001 f 600 ./%s\n' "$ca1"/default/default.{json,key} \
            "$ca2"/default/default.{json,key} hub_kek.key invite_hash.key node.key operator.key
    } | sort) || fail "the restored files have the wrong owner or mode"
ok "push restores identical files with owner 10001, files 0600 and folders 0700"

diff <(server_calls) <(printf '%s\n' 'stop towonel.service' 'start towonel.service' \
    'start otelcol.service') || fail "push calls systemctl in the wrong way"
docker exec "$C" sh -c 'sha256sum /var/lib/towonel/node.key | cmp - /tmp/node-at-start' \
    || fail "node.key is not in place when towonel.service starts"
ok "push stops towonel.service, writes, and starts it again"

token_is "$token"
ok "push writes the token and keeps owner root, group otelcol and mode 0640"

# A fresh server has keys of its own, and Caddy can add an account.
server_keys fresh
fresh=$(server_sums)
server <<<': >/tmp/systemctl.calls'
expect_error push vps.test
says '--force'
says 'node.key exists'
[ "$(server_sums)" = "$fresh" ] || fail "push without --force changes files"
[ -z "$(server_calls)" ] || fail "a refused push calls systemctl"
ok "push refuses to overwrite node.key without --force"

server_db
expect_ok push vps.test --force
[ "$(server_sums)" = "$saved" ] || fail "push --force does not restore the files"
ok "push --force overwrites the keys"

backup=$(server <<<'cd /var/lib/towonel; compgen -G "hub.db.backup-*" | grep -v -- "-[wsj][a-z]*$"') \
    || fail "push --force with other keys does not move hub.db"
diff <(db_files) <(printf '%s\n' "$backup:database" "$backup-shm:database-shm" \
    "$backup-wal:database-wal" | LC_ALL=C sort) || fail "the backup of the database is not complete"
says "$backup"
says 'The keys on the server changed'
says 'not active'
no_staging
ok "push --force with other keys moves the database to a backup"

server_keys fresh
server <<<'rm /var/lib/towonel/hub.db*'
server_db
touch "$T/no-output"
expect_error push vps.test --force
rm "$T/no-output"
[ "$(server_sums)" = "$saved" ] || fail "a lost connection after the move of hub.db stops the restore"
[ "$(server_calls | tail -n 1)" = 'start towonel.service' ] \
    || fail "towonel.service does not start after a lost connection"
no_staging
ok "a connection that is lost after the move of the database does not stop the restore"

server <<<'rm /var/lib/towonel/hub.db*'
server_db
before=$(db_files)
expect_ok push vps.test --force
[ "$(db_files)" = "$before" ] || fail "push --force with the same keys moves hub.db"
server <<<'echo other >/var/lib/towonel/node.key; echo other >/var/lib/towonel/operator.key'
expect_ok push vps.test --force
[ "$(db_files)" = "$before" ] || fail "other node and operator keys move hub.db"
! grep -q 'backup' "$T/output" || fail "push speaks of a backup that it did not make"
ok "push --force keeps hub.db if hub_kek.key and invite_hash.key are the same"

# A file in the place of the caddy folder stops the copy of the accounts,
# which come after the keys.
empty_server
server_keys old
server_db
server <<<'echo x >/var/lib/towonel/caddy'
old=$(server_sums) before=$(db_files)
expect_error push vps.test --force
[ "$(server_sums)" = "$old" ] || fail "a failed copy leaves a mix of old and new keys"
[ "$(db_files)" = "$before" ] || fail "a failed copy moves hub.db"
[ -z "$(server_calls)" ] || fail "a failed preparation stops the unit"
no_staging
ok "a failure before the stop leaves the old keys complete"

empty_server
server <<<'touch /tmp/break-at-stop'
expect_error push vps.test --force
diff <(server_calls) <(printf '%s\n' 'stop towonel.service' 'start towonel.service') \
    || fail "towonel.service does not start again after a failed copy"
no_staging
ok "towonel.service starts again after a failed copy"

empty_server
server <<<'touch /tmp/hub-dead'
expect_error push vps.test
says 'does not answer on 127.0.0.1:9091'
says 'hub.db does not fit the keys'
no_staging
ok "push fails if the hub does not come up"

empty_server
mv "$T/vaults/Kubernetes/otlp-external-vps" "$T/token"
expect_ok push vps.test
says 'WARNING'
says 'otlp-external-vps'
[ "$(server_sums)" = "$saved" ] || fail "push without a token item does not copy the keys"
[ "$(docker exec "$C" stat -c %s /etc/vps-edge/otlp-token)" = 0 ] || fail "the token file changed"
! grep -q otelcol <<<"$(server_calls)" || fail "push starts otelcol without a token"
mv "$T/token" "$T/vaults/Kubernetes/otlp-external-vps"
ok "push warns and copies the keys if the token item does not exist"

empty_server
server <<<'echo old >/etc/vps-edge/otlp-token'
touch "$T/op-read-fails"
expect_error push vps.test
rm "$T/op-read-fails"
[ "$(server_sums)" = "$saved" ] || fail "a failed token read stops the keys"
token_is old
ok "push keeps the old token if the token cannot be read"

# Archives that push must refuse before it contacts the server.
mkdir -p "$T/bad/src"
tar -xf "$T/good" -C "$T/bad/src"
refused() {
    local why="$1" reason="$2"
    cp "$T/bad/tar" "$item"
    expect_error push vps.test --force
    says "$reason"
    [ ! -s "$T/ssh.last" ] || fail "push contacts the server with $why"
    ok "push refuses $why"
}
bad() { tar -cf "$T/bad/tar" -C "$T/bad/src" "$@"; }
all=(node.key hub_kek.key invite_hash.key operator.key "$ca1" "$ca2")
# The archives below differ from this good one only in the part that is wrong.
bad "${all[@]}"
cp "$T/bad/tar" "$item"
empty_server
expect_ok push vps.test
[ "$(server_sums)" = "$saved" ] || fail "the rebuilt archive is not the good one"
ok "push accepts the rebuilt archive"
echo x >"$T/bad/src/extra"
bad "${all[@]}" extra
refused "an unexpected name" "unexpected name"
bad -P --transform='s|^extra$|../extra|' "${all[@]}" extra
refused "a name with .." "unexpected name"
bad -P --transform="s|^extra\$|$ca1/../../../../extra|" "${all[@]}" extra
refused "a name with .. inside an account folder" "unexpected name"
bad -P --transform='s|^node.key$|/var/lib/towonel/node.key|' "${all[@]}"
refused "an absolute name" "unexpected name"
ln -s /etc "$T/bad/src/$ca1/link"
bad "${all[@]}"
refused "a symbolic link" "link or a special file"
rm "$T/bad/src/$ca1/link"
ln "$T/bad/src/node.key" "$T/bad/src/$ca1/hard"
bad "${all[@]}"
refused "a hard link" "link or a special file"
rm "$T/bad/src/$ca1/hard"
mkfifo "$T/bad/src/$ca1/fifo"
bad "${all[@]}"
refused "a named pipe" "link or a special file"
rm "$T/bad/src/$ca1/fifo"
# A long list after the bad entry.
for i in {1000..4999}; do : >"$T/bad/src/$ca1/default/file-with-a-long-name-to-fill-the-pipe-$i"; done
mkdir -p "$T/bad/src/caddy/acme/first/users"
ln -s /etc "$T/bad/src/caddy/acme/first/users/link"
bad caddy/acme/first/users "${all[@]}"
refused "a link before a long list" "link or a special file"
bad extra "${all[@]}"
refused "an unexpected name before a long list" "unexpected name"
rm -r "$T/bad/src/caddy/acme/first" "$T/bad/src/$ca1"/default/file-with-*
bad node.key hub_kek.key invite_hash.key "$ca1" "$ca2"
refused "a set with a missing key" "has no operator.key"
bad "${all[@]}" node.key --hard-dereference
refused "a name two times" "a name two times"
head -c 700 "$T/good" >"$T/bad/tar"
refused "a damaged archive" "damaged"
cp "$T/good" "$item"

# pull uses the same check.
empty_server
server_keys third
server_accounts
server <<<"ln -s /etc/hostname /var/lib/towonel/$ca1/default/link"
expect_error pull vps.test --force
says 'link or a special file'
cmp -s "$item" "$T/good" || fail "pull saves a link"
ok "pull refuses to save a link"

# The real Towonel: server B has keys and a database of its own, and gets the
# keys of server A. The server container and the hub share /var/lib/towonel
# and the network. The test stops and starts the hub for the systemctl stub.
real_hub() {
    local side hub="keys-test-$$-hub" options=() line
    while IFS= read -r line; do
        options+=(--env "$line")
    done < <(sed -n 's/^Environment=//p' <<<"$QUADLET")
    hub_is_up() { docker exec "$C" bash -c 'exec 3<>/dev/tcp/127.0.0.1/9091' 2>/dev/null; }
    wait_for_hub() {
        for _ in $(seq 60); do
            ! hub_is_up || return 0
            sleep 1
        done
        docker logs "$hub" 2>&1 | grep -v migration | tail -n 20 >&2
        fail "the real hub does not start"
    }

    C="keys-test-$$-real"
    start_server -v "keys-test-$$-b:/var/lib/towonel:z"
    server <<<'chown 10001:10001 /var/lib/towonel; chmod 700 /var/lib/towonel
        systemd-tmpfiles --create --prefix=/etc/vps-edge 2>/dev/null'
    # Server A runs one time and makes its keys.
    for side in a b; do
        docker run -d --name "$hub" --network "container:$C" "${options[@]}" \
            -v "keys-test-$$-$side:/data:z" "$HUB_IMAGE" >/dev/null
        wait_for_hub
        [ "$side" = b ] || docker rm -f "$hub" >/dev/null
    done
    docker run --rm --network none -v "keys-test-$$-a:/data:z" "$IMAGE" \
        tar -cf - -C /data node.key hub_kek.key invite_hash.key operator.key >"$item"

    server <<<'touch /tmp/real-hub'
    while sleep 0.2; do
        case "$(docker exec "$C" cat /tmp/request 2>/dev/null)" in
            stop) docker stop "$hub" >/dev/null ;;
            start) docker start "$hub" >/dev/null ;;
            *) continue ;;
        esac
        docker exec "$C" rm /tmp/request
    done &
    watcher=$!

    expect_ok push vps.test --force
    sleep 3
    hub_is_up || fail "the real hub does not answer after the push"
    [ "$(docker inspect -f '{{.State.Running}}' "$hub")" = true ] || fail "the real hub stopped"
    server <<<'compgen -G "/var/lib/towonel/hub.db.backup-*" >/dev/null' \
        || fail "the database of server B has no backup"
    diff <(server <<<'cd /var/lib/towonel; sha256sum *.key') \
        <(mkdir "$T/a" && tar -xf "$item" -C "$T/a" && cd "$T/a" && sha256sum ./*.key | sed 's|\./||') \
        || fail "server B does not have the keys of server A"
    kill "$watcher"
    watcher=
    ok "the real hub of server B answers with the keys of server A"
}
real_hub

# No secret in the output, in the arguments or in the environment.
! grep -aqF "$marker" "$T/seen/output" || fail "a secret is in the output"
! grep -aqF "$marker" "$T/seen/ssh.args" "$T/seen/op.args" || fail "a secret is in the arguments"
! grep -aqF "$marker" "$T/seen/env" || fail "a secret is in the environment"
# base64 of a tar file has long runs of A, from the zero bytes.
! grep -aqE 'A{60}' "$T/seen/output" "$T/seen/ssh.args" "$T/seen/op.args" "$T/seen/env" \
    || fail "an encoded archive is visible"
ok "no key and no token in the output, the arguments or the environment"

echo "All tests passed."
