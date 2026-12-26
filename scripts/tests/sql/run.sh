#!/usr/bin/env bash
# Applies every migration to a throwaway Postgres and checks what the app, the
# web editor and installed builds rely on. Never contacts a Supabase project.
# Needs the Postgres server binaries (16 or later); PG_BIN overrides the path.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/../../.." && pwd)

# Postgres refuses to run as root, which is what containers usually are.
if [[ $(id -u) -eq 0 ]]; then
  user=${PG_TEST_USER:-postgres}
  id "$user" >/dev/null 2>&1 || { echo "✗ run as a non-root user, or set PG_TEST_USER" >&2; exit 1; }
  copy=$(mktemp -d "${TMPDIR:-/tmp}/castcircle-sql.XXXXXX")
  trap 'rm -rf "$copy"' EXIT
  mkdir -p "$copy/scripts/tests" "$copy/supabase"
  cp -R "$here" "$copy/scripts/tests/sql"
  cp -R "$repo/supabase/migrations" "$copy/supabase/migrations"
  chown -R "$user" "$copy"
  status=0
  (cd "$copy" && su "$user" -s /bin/bash -c \
    "TMPDIR=$(printf %q "$copy") PG_BIN=$(printf %q "${PG_BIN:-}") bash scripts/tests/sql/run.sh") || status=$?
  exit "$status"
fi

bin=${PG_BIN:-}
if [[ -z "$bin" ]]; then
  for candidate in /usr/lib/postgresql/*/bin /opt/homebrew/opt/postgresql@*/bin /usr/local/opt/postgresql@*/bin; do
    [[ -x "$candidate/initdb" ]] && bin=$candidate
  done
fi
[[ -x "$bin/initdb" ]] || { echo "✗ Postgres 16+ is needed (macOS: brew install postgresql@16)" >&2; exit 1; }

dir=$(mktemp -d "${TMPDIR:-/tmp}/castcircle-pg.XXXXXX")
stop() { "$bin/pg_ctl" -D "$dir/data" stop -m immediate >/dev/null 2>&1 || true; rm -rf "$dir"; }
trap stop EXIT
"$bin/initdb" -D "$dir/data" -U root_admin -A trust -E UTF8 --no-locale >/dev/null
# Only a Unix socket, so nothing else can reach it and no port can clash.
"$bin/pg_ctl" -D "$dir/data" -o "-k $dir -c listen_addresses='' -c fsync=off -c wal_level=logical" -l "$dir/log" -w start >/dev/null
export PGHOST=$dir PGUSER=root_admin PGOPTIONS="-c client_min_messages=warning"
sql() { "$bin/psql" -X -q -v ON_ERROR_STOP=1 "$@"; }
# Migrations run as postgres, like `supabase db push`.
migrate() { PGUSER=postgres sql -d "$1" -f "$2" >/dev/null; }

# The first migration after build 168. "before" is the schema until then.
first_new="$repo/supabase/migrations/20261222120000_script_sync_and_accounts.sql"
sql -d postgres -c 'create database cc'
sql -d cc -f "$here/supabase_stub.sql"
for file in "$repo"/supabase/migrations/*.sql; do
  [[ "$file" == "$first_new" ]] && sql -d postgres -c 'create database before template cc'
  migrate cc "$file" || { echo "✗ migration failed: $file" >&2; exit 1; }
done
sql -d cc -f "$here/helpers.sql" >/dev/null
sql -d cc -f "$here/fixture.sql" >/dev/null
echo "✓ migrations apply"

for file in "$here"/cases/*.sql; do
  name=$(basename "$file" .sql)
  sql -d postgres -c "create database \"$name\" template cc"
  sql -d "$name" -f "$file" >/dev/null || { echo "✗ $name" >&2; exit 1; }
  echo "✓ $name"
done

# Upgrade: data written under the previous schema, then each migration, twice.
sql -d before -f "$here/helpers.sql" >/dev/null
sql -d before -f "$here/upgrade_before.sql" >/dev/null
for file in "$repo"/supabase/migrations/*.sql; do
  [[ "$file" < "$first_new" ]] && continue
  migrate before "$file"
  migrate before "$file"
done
sql -d before -f "$here/upgrade_after.sql" >/dev/null || { echo "✗ upgrade" >&2; exit 1; }
echo "✓ upgrade with existing data, applied twice"

# shellcheck source=concurrency.sh
source "$here/concurrency.sh"
echo "✓ all SQL checks passed"
