#!/usr/bin/env bash
# Browser tests: drives every Mezza page against the real schema through a tiny
# local stand-in for Supabase's REST + Auth endpoints (server.mjs).
# Usage: tests/e2e/run.sh   (needs Postgres, Node 18+, Playwright; run `npm install` first)
set -euo pipefail
source "$(dirname "$0")/../lib.sh"
start_db
"${psql[@]}" -c "
  insert into auth.users (id, email) values
    ('00000000-0000-0000-0000-0000000000a1', 'admin@mezza.test'),
    ('00000000-0000-0000-0000-0000000000c1', 'owner@tera.test'),
    ('00000000-0000-0000-0000-0000000000d1', 'owner@javas.test'),
    ('00000000-0000-0000-0000-0000000000d2', 'host@javas.test');
  insert into platform_admins values ('00000000-0000-0000-0000-0000000000a1');
  insert into restaurant_staff select id, '00000000-0000-0000-0000-0000000000c1', 'owner' from restaurants;
  update restaurants set cuisine = 'Fried chicken, Fast food', price_level = 1,
         description = 'Crispy fried chicken, burgers and pizza in Namugongo.' where slug = 'tera-crispy-chicken';"
port=$((30000 + RANDOM % 10000))
node "$here/e2e/server.mjs" "$port" & server_pid=$!
for _ in $(seq 50); do curl -sf "http://127.0.0.1:$port/" >/dev/null && break; sleep 0.1; done
BASE="http://127.0.0.1:$port" node "$here/e2e/e2e.mjs"
