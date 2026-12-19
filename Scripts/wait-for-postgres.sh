#!/bin/bash
# Block until the Postgres this run is pointed at accepts TCP connections, or fail the job.
#
#   Scripts/wait-for-postgres.sh [SECONDS]        SECONDS defaults to $WAIT_FOR_POSTGRES_SECONDS, then 90
#
# Reads PGHOST and PGPORT (libpq's own names, the ones PostgresConnectionConfig resolves), defaulting to
# localhost:5432. It opens a socket rather than running a client, because the swift image ships no psql and
# installing one would cost an apt round trip on every pipeline.
#
# A service container is accepted the moment it listens, which is why this is a wait and not a sleep: Postgres
# binds its port before it finishes initialising the data directory on a first boot, so the first connection can
# still be refused. Each attempt is a fresh socket, so a refusal is retried rather than cached.
set -u

host=${PGHOST:-localhost}
port=${PGPORT:-5432}
deadline=${1:-${WAIT_FOR_POSTGRES_SECONDS:-90}}

for attempt in $(seq 1 "$deadline"); do
    if (exec 3<>"/dev/tcp/$host/$port") 2>/dev/null; then
        echo "wait-for-postgres: $host:$port accepted a connection after ${attempt}s"
        exit 0
    fi
    sleep 1
done

echo "wait-for-postgres: $host:$port never accepted a connection within ${deadline}s" >&2
echo "wait-for-postgres: the live tests need a server; start one with Scripts/live-postgres.sh (local) or declare the service (CI)" >&2
exit 1
