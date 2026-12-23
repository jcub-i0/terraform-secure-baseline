#!/bin/sh
set -eu

: "${PGHOST:?PGHOST is required}"
: "${PGPORT:?PGPORT is required}"
: "${PGDATABASE:?PGDATABASE is required}"
: "${PGUSER:?PGUSER is required}"
: "${PGPASSWORD:?PGPASSWORD is required}"

if [ "${PGSSLMODE:-}" != "verify-full" ] || [ ! -r "${PGSSLROOTCERT:-}" ]; then
    echo "synthetic: invalid PostgreSQL TLS configuration" >&2
    exit 1
fi

export PGCONNECT_TIMEOUT=10
export PGOPTIONS='-c statement_timeout=10000'

# Return one row only when this connection is using TLS.
if ! result=$(psql -X -w -qAt -v ON_ERROR_STOP=1 -c '
    SELECT 1
    FROM pg_catalog.pg_stat_ssl
    WHERE pid = pg_catalog.pg_backend_pid() AND ssl;
' 2>/dev/null); then
    echo "synthetic: PostgreSQL connection or query failed" >&2
    exit 1
fi

if [ "$result" != "1" ]; then
    echo "synthetic: PostgreSQL did not confirm TLS" >&2
    exit 1
fi

echo "synthetic: PostgreSQL query succeeded over verified TLS"