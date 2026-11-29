# Shared helper: start a throwaway Postgres with the schema + seed loaded.
# After sourcing and calling start_db: $PGHOST/$PGPORT are exported and psql=(…) is set.
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
supa="$here/../supabase"
bin="$(dirname "$(command -v initdb 2>/dev/null || ls -d /usr/lib/postgresql/*/bin/initdb | tail -1)")"

start_db() {
  tmp="$(mktemp -d)"
  export PGHOST="$tmp" PGPORT=$((20000 + RANDOM % 10000)) PGUSER=postgres PGDATABASE=postgres
  trap 'stop_db' EXIT
  if [ "$(id -u)" = 0 ]; then run() { chown -R postgres "$tmp"; su postgres -c "$*"; }; else run() { bash -c "$*"; }; fi
  run "'$bin/initdb' -D '$tmp/data' -U postgres -A trust >/dev/null"
  run "'$bin/pg_ctl' -D '$tmp/data' -o '-p $PGPORT -k $tmp -c timezone=UTC' -l '$tmp/log' -w start >/dev/null"
  psql=(psql -X -q -v ON_ERROR_STOP=1)
  "${psql[@]}" -f "$here/supabase_shim.sql"
  for f in "$supa"/migrations/*.sql; do "${psql[@]}" -f "$f"; done
  "${psql[@]}" -f "$supa/seed.sql"
}

stop_db() {
  [ -n "${server_pid:-}" ] && kill "$server_pid" 2>/dev/null || true
  "$bin/pg_ctl" -D "$tmp/data" -m immediate stop >/dev/null 2>&1 || true
  rm -rf "$tmp"
}
