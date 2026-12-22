#!/bin/bash
# Throwaway check of the backend findings. Never touches the live project.
# Usage: run_sql.sh <repo root>   (needs Postgres 16; run as a non-root user)
set -euo pipefail
repo=$(cd "$1" && pwd); here=$(cd "$(dirname "$0")" && pwd)
bin=${PG_BIN:-/usr/lib/postgresql/16/bin}; port=${PG_PORT:-5599}
dir=$(mktemp -d); trap '"$bin/pg_ctl" -D "$dir/data" stop -m immediate >/dev/null 2>&1 || true; rm -rf "$dir"' EXIT
"$bin/initdb" -D "$dir/data" -U postgres -A trust >/dev/null
"$bin/pg_ctl" -D "$dir/data" -o "-k $dir -p $port -c listen_addresses=127.0.0.1 -c fsync=off" -l "$dir/log" -w start >/dev/null
p() { "$bin/psql" -h 127.0.0.1 -p "$port" -U postgres -q "$@"; }
p -c 'create database cc'
p -d cc -v ON_ERROR_STOP=1 -f "$here/stub.sql" >/dev/null
for f in "$repo"/supabase/migrations/*.sql; do p -d cc -v ON_ERROR_STOP=1 -f "$f" >/dev/null 2>"$dir/err" || { echo "FAILED $f"; cat "$dir/err"; exit 1; }; done
p -d cc -f "$here/backend_invariants.sql"
