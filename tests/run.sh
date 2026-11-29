#!/usr/bin/env bash
# Database tests: schema rules, availability, deposits, staff permissions, and a
# concurrency race. Usage: booking/tests/run.sh  (needs Postgres 15+ server binaries)
set -euo pipefail
source "$(dirname "$0")/lib.sh"
start_db
"${psql[@]}" -f "$supa/seed.sql"   # seed must be idempotent
"${psql[@]}" -f "$supa/migrations/20261129000000_platform.sql"   # platform migration must be re-runnable
"${psql[@]}" -f "$here/test_reservations.sql"
"${psql[@]}" -f "$here/test_platform.sql"

# 25 simultaneous requests for a party of 6 at one slot. Only 3 tables seat 6
# (T8, T9, Family), so exactly 3 must succeed and none may double-book.
slot="(select (x + time '12:00') at time zone 'Africa/Kampala' from (select current_date + 2 + i as x from generate_series(0, 7) i) s where extract(dow from x) between 1 and 6 limit 1)"
for i in $(seq 10 34); do
  "${psql[@]}" -c "select create_reservation('tera-crispy-chicken', $slot, 6, 'Race $i', '07790000$i')" >/dev/null 2>&1 &
done
wait
n=$("${psql[@]}" -tA -c "select count(*) from reservations where guest_name like 'Race %' and status = 'confirmed'")
[ "$n" = 3 ] || { echo "FAILED: concurrency test expected 3 bookings, got $n"; exit 1; }
echo "CONCURRENCY TEST PASSED (25 racing requests -> 3 bookings, no double-booking)"
