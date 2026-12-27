#!/usr/bin/env bash
# Tests schema.sql on a throwaway local PostgreSQL. Usage: backend/database/tests/run.sh
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
bin="$(pg_config --bindir)"
tmp="$(mktemp -d)"
as=()
if [ "$(id -u)" = 0 ]; then chown postgres "$tmp"; as=(runuser -u postgres --); fi  # postgres refuses root
cleanup() { "${as[@]}" "$bin/pg_ctl" -D "$tmp/data" -m immediate stop >/dev/null 2>&1 || true; rm -rf "$tmp"; }
trap cleanup EXIT
cd "$tmp"
"${as[@]}" "$bin/initdb" -D "$tmp/data" -U postgres -A trust -E UTF8 --locale=C >/dev/null
"${as[@]}" "$bin/pg_ctl" -D "$tmp/data" -w -l "$tmp/log" -o "-k $tmp -c listen_addresses=''" start >/dev/null
for f in "$here/supabase_stub.sql" "$here/../schema.sql" "$here/schema_test.sql"; do
    PGOPTIONS='-c client_min_messages=warning' psql -X -q -v ON_ERROR_STOP=1 -h "$tmp" -U postgres -d postgres -o /dev/null -f "$f"
done
