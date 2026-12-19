#!/usr/bin/env bash
# Smoke test for the vchord extension image. Usage: test.sh <image>
# Copies the image and CloudNativePG's pgvector image into a CloudNativePG
# PostgreSQL container at the paths that the operator mounts (/extensions/<name>), then
# creates the extension, builds a vchordrq index, and runs an ANN query.
set -euo pipefail
IMAGE="$1"

# The tag is <vchord>.<build>-<PostgreSQL major>-<Debian release>, for example
# 1.5.0.1-18-trixie. It selects the matching PostgreSQL and pgvector images.
# The extension reports <vchord> without the build number.
TAG=$(docker image inspect "$IMAGE" --format '{{ index .Config.Labels "org.opencontainers.image.version" }}')
IFS=- read -r VCHORD_BUILD PG_MAJOR DEBIAN <<<"$TAG"
[[ -n "$VCHORD_BUILD" && -n "$PG_MAJOR" && -n "$DEBIAN" ]] || { echo "cannot parse version label '$TAG'" >&2; exit 1; }
VCHORD="${VCHORD_BUILD%.*}"
PGVECTOR_VERSION="0.8.7"
POSTGRES="ghcr.io/cloudnative-pg/postgresql:${PG_MAJOR}-minimal-${DEBIAN}"
PGVECTOR="ghcr.io/cloudnative-pg/pgvector:${PGVECTOR_VERSION}-${PG_MAJOR}-${DEBIAN}"

NAME="vchord-test-$$"
WORK=$(mktemp -d)
cleanup() {
    docker rm -f "$NAME" "$NAME-x" "$NAME-v" >/dev/null 2>&1 || true
    chmod -R u+w "$WORK" 2>/dev/null || true
    rm -rf "$WORK"
}
trap cleanup EXIT

# The image is FROM scratch: copy its files out through a created container.
docker create --name "$NAME-x" "$IMAGE" /none >/dev/null
mkdir "$WORK/extensions"
docker cp "$NAME-x:/" "$WORK/extensions/vchord"
docker pull -q "$PGVECTOR" >/dev/null
docker create --name "$NAME-v" "$PGVECTOR" /none >/dev/null
docker cp "$NAME-v:/" "$WORK/extensions/pgvector"
test -f "$WORK/extensions/vchord/lib/vchord.so"
test -f "$WORK/extensions/vchord/share/extension/vchord.control"
test -f "$WORK/extensions/vchord/licenses/postgresql-${PG_MAJOR}-vchord/copyright"
chmod -R a+rX "$WORK"

# Copy the files into the container. A bind mount fails in CI: the Docker
# daemon runs in another container and does not see this directory.
docker create --name "$NAME" \
    --entrypoint sh "$POSTGRES" -c '
        set -e
        initdb -D /tmp/data -U postgres --auth=trust >/dev/null
        exec postgres -D /tmp/data -c listen_addresses= \
            -c unix_socket_directories=/tmp \
            -c shared_preload_libraries=vchord \
            -c "dynamic_library_path=\$libdir:/extensions/vchord/lib:/extensions/pgvector/lib" \
            -c "extension_control_path=\$system:/extensions/vchord/share:/extensions/pgvector/share"
    ' >/dev/null
docker cp "$WORK/extensions" "$NAME:/"
docker start "$NAME" >/dev/null

psql() { docker exec -i "$NAME" psql -h /tmp -U postgres -v ON_ERROR_STOP=1 -qAt "$@"; }
for _ in $(seq 1 30); do
    psql -c 'select 1' >/dev/null 2>&1 && break
    sleep 1
done
if ! psql -c 'select 1' >/dev/null 2>&1; then
    docker logs "$NAME" >&2
    exit 1
fi

psql -c 'CREATE EXTENSION vchord CASCADE'
INSTALLED=$(psql -c "select extversion from pg_extension where extname = 'vchord'")
[[ "$INSTALLED" == "$VCHORD" ]] || { echo "vchord is $INSTALLED, expected $VCHORD" >&2; exit 1; }

# An index and a nearest-neighbour query exercise the library, not only SQL.
NEAREST=$(psql <<'SQL'
CREATE TABLE items (id int PRIMARY KEY, embedding vector(3));
INSERT INTO items SELECT i, ARRAY[i, i * 2, i * 3]::vector FROM generate_series(1, 1000) AS i;
CREATE INDEX ON items USING vchordrq (embedding vector_l2_ops);
SET enable_seqscan = off;
SELECT id FROM items ORDER BY embedding <-> '[10, 20, 30]' LIMIT 1;
SQL
)
[[ "$NEAREST" == "10" ]] || { echo "nearest neighbour is '$NEAREST', expected 10" >&2; exit 1; }
psql -c "EXPLAIN SELECT id FROM items ORDER BY embedding <-> '[1,2,3]' LIMIT 1" | grep -q 'items_embedding_idx'

echo "vchord ${TAG} smoke test passed"
