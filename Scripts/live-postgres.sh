#!/bin/bash
# Start, stop or inspect the scratch Postgres the live tests run against, locally, through podman.
#
#   Scripts/live-postgres.sh up        start it and print the env to export
#   Scripts/live-postgres.sh down      remove it
#   Scripts/live-postgres.sh env       print the env only (the container must already be up)
#
# Why this exists: BACKENDKIT_LIVE_TESTS=1 with no server does not fail, it SKIPS, so a run that proves nothing
# about Postgres looks the same as one that proves everything. BackendKit 0.3.0 shipped with four such skips.
# CI declares a service container for the same purpose; this is the same database for a kagami run on a Mac.
#
# The container is scratch: a tmpfs data directory, no volume, removed by `down`. Nothing it holds survives, which
# is what the tests assume — each one creates its own uniquely named table and drops it.
set -u

container=backendkit-live-postgres
image=docker.io/library/postgres:17-alpine
port=${BACKENDKIT_LIVE_PGPORT:-55432}
password=backendkit
database=backendkit_test

print_env() {
    cat <<ENV
export BACKENDKIT_LIVE_TESTS=1
export PGHOST=127.0.0.1
export PGPORT=$port
export PGUSER=postgres
export PGPASSWORD=$password
export PGDATABASE=$database
ENV
}

case "${1:-}" in
up)
    if podman container exists "$container" 2>/dev/null; then
        echo "live-postgres: $container already exists; reusing it" >&2
    else
        podman run -d --name "$container" \
            -p "$port:5432" \
            --tmpfs /var/lib/postgresql/data:rw,size=512m \
            -e POSTGRES_PASSWORD="$password" \
            -e POSTGRES_DB="$database" \
            "$image" >/dev/null || exit 1
    fi
    PGHOST=127.0.0.1 PGPORT=$port bash "$(dirname "$0")/wait-for-postgres.sh" || exit 1
    print_env
    ;;
down)
    podman rm -f "$container" >/dev/null 2>&1
    echo "live-postgres: $container removed"
    ;;
env)
    print_env
    ;;
*)
    echo "usage: Scripts/live-postgres.sh up|down|env" >&2
    exit 2
    ;;
esac
