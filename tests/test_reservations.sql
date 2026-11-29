\set ON_ERROR_STOP on
set client_min_messages = warning;
\o /dev/null

create or replace function pg_temp.expect_error(q text, expected text) returns void
language plpgsql as $$
begin
  execute q;
  raise exception 'expected error "%" but query succeeded: %', expected, q;
exception when others then
  if sqlerrm not like '%' || expected || '%' then
    raise exception 'expected error "%" but got "%" for: %', expected, sqlerrm, q;
  end if;
end $$;

create or replace function pg_temp.check(cond boolean, msg text) returns void
language plpgsql as $$ begin if not coalesce(cond, false) then raise exception 'FAILED: %', msg; end if; end $$;

-- A Monday-to-Saturday date at least two days out, and a Sunday.
create temp table d as
select (select x from (select current_date + 2 + i as x from generate_series(0, 7) i) s
         where extract(dow from x) between 1 and 6 limit 1)::date as wk,
       (select x from (select current_date + 2 + i as x from generate_series(0, 7) i) s
         where extract(dow from x) = 0 limit 1)::date as sun;
grant select on d to anon, authenticated;

-- 1. Phone normalisation -------------------------------------------------
select pg_temp.check(normalize_phone('0772 123 456') = '+256772123456', 'phone 07…');
select pg_temp.check(normalize_phone('+256 772-123-456') = '+256772123456', 'phone +256…');
select pg_temp.check(normalize_phone('256772123456') = '+256772123456', 'phone 256…');
select pg_temp.check(normalize_phone('772123456') = '+256772123456', 'phone 7…');
select pg_temp.check(normalize_phone('0393003461') = '+256393003461', 'phone landline');
select pg_temp.check(normalize_phone('+44 7911 123456') = '+447911123456', 'phone intl');
select pg_temp.expect_error($$select normalize_phone('12345')$$, 'invalid_phone');
select pg_temp.expect_error($$select normalize_phone('')$$, 'invalid_phone');

-- 2. Availability --------------------------------------------------------
select pg_temp.check((select count(*) from get_availability('tera-crispy-chicken', (select wk from d), 2)) = 24,
                     'weekday has 24 slots (8:00am–7:30pm every 30 min)');
select pg_temp.check((select time_label from get_availability('tera-crispy-chicken', (select wk from d), 2) limit 1) = '8:00 am',
                     'first weekday slot is 8:00 am Kampala time');
select pg_temp.check((select time_label from get_availability('tera-crispy-chicken', (select sun from d), 2) limit 1) = '12:00 pm',
                     'first Sunday slot is 12:00 pm');
select pg_temp.check((select bool_and(available) from get_availability('tera-crispy-chicken', (select wk from d), 2)),
                     'empty day is fully available');
select pg_temp.check((select starts_at from get_availability('tera-crispy-chicken', (select wk from d), 2) limit 1)
                     = ((select wk from d) + time '05:00') at time zone 'UTC', '8am EAT is 05:00 UTC');
select pg_temp.expect_error($$select * from get_availability('tera-crispy-chicken', current_date - 1, 2)$$, 'date_out_of_range');
select pg_temp.expect_error($$select * from get_availability('tera-crispy-chicken', current_date + 60, 2)$$, 'date_out_of_range');
select pg_temp.expect_error($$select * from get_availability('tera-crispy-chicken', (select wk from d), 0)$$, 'party_size_out_of_range');
select pg_temp.expect_error($$select * from get_availability('tera-crispy-chicken', (select wk from d), 21)$$, 'party_size_out_of_range');
select pg_temp.expect_error($$select * from get_availability('nope', (select wk from d), 2)$$, 'restaurant_not_found');

-- 3. Booking -------------------------------------------------------------
create temp table slot as select ((select wk from d) + time '19:00') at time zone 'Africa/Kampala' as t;
grant select on slot to anon, authenticated;

create temp table b1 as
select create_reservation('tera-crispy-chicken', (select t from slot), 2, 'Aisha N', '0772000001', 'Window please')::jsonb as j;
select pg_temp.check((select j->>'status' from b1) = 'confirmed', 'small party is confirmed instantly');
select pg_temp.check((select j->>'time_label' from b1) = '7:00 pm', 'time label');
select pg_temp.check((select length(j->>'code') from b1) = 6, '6-char code');
select pg_temp.check((select t.label from reservations r join dining_tables t on t.id = r.table_id
                       where r.code = (select j->>'code' from b1)) = 'T1', 'best-fit picks smallest table');
select pg_temp.check((select guest_phone from reservations where code = (select j->>'code' from b1)) = '+256772000001',
                     'phone stored normalised');

select pg_temp.expect_error($$select create_reservation('tera-crispy-chicken', (select t from slot) + interval '10 minutes', 2, 'Bob', '0772000009')$$,
                            'slot_unavailable');   -- not on the 30-minute grid
select pg_temp.expect_error($$select create_reservation('tera-crispy-chicken', ((select wk from d) + time '20:30') at time zone 'Africa/Kampala', 2, 'Bob', '0772000009')$$,
                            'slot_unavailable');   -- after last seating
select pg_temp.expect_error($$select create_reservation('tera-crispy-chicken', (select t from slot), 2, 'B', '0772000009')$$, 'invalid_name');
select pg_temp.expect_error($$select create_reservation('tera-crispy-chicken', (select t from slot), 2, 'Bob', 'abc')$$, 'invalid_phone');

-- 4. Filling a slot: 7 tables can seat 2 (T1–T7) -------------------------
select create_reservation('tera-crispy-chicken', (select t from slot), 2, 'Guest ' || i, '07720001' || lpad(i::text, 2, '0'))
  from generate_series(2, 7) i;
select pg_temp.expect_error($$select create_reservation('tera-crispy-chicken', (select t from slot), 2, 'Late', '0772000199')$$,
                            'slot_unavailable');
select pg_temp.check(not (select available from get_availability('tera-crispy-chicken', (select wk from d), 2)
                           where starts_at = (select t from slot)), '7:00 pm full for 2');
select pg_temp.check(not (select available from get_availability('tera-crispy-chicken', (select wk from d), 2)
                           where starts_at = (select t from slot) - interval '1 hour'), '6:00 pm overlaps (90 min) -> full');
select pg_temp.check((select available from get_availability('tera-crispy-chicken', (select wk from d), 2)
                       where starts_at = (select t from slot) - interval '90 minutes'), '5:30 pm ends as 7:00 starts -> free');
select pg_temp.check((select available from get_availability('tera-crispy-chicken', (select wk from d), 5)
                       where starts_at = (select t from slot)), 'a party of 5 still fits at 7:00 pm (T8/T9)');

-- 5. The database itself refuses overlaps --------------------------------
select pg_temp.expect_error($$
  insert into reservations (code, restaurant_id, table_id, party_size, starts_at, ends_at, guest_name)
  select 'ZZZZZZ', r.restaurant_id, r.table_id, 2, r.starts_at + interval '30 minutes', r.ends_at + interval '1 hour', 'Sneaky'
    from reservations r where r.code = (select j->>'code' from b1)$$, 'reservations_no_overlap');

-- 6. Per-phone limit -----------------------------------------------------
select create_reservation('tera-crispy-chicken', (select t from slot) - interval '3 hours', 2, 'Aisha N', '0772000001');
select create_reservation('tera-crispy-chicken', (select t from slot) - interval '6 hours', 2, 'Aisha N', '+256772000001');
select pg_temp.expect_error($$select create_reservation('tera-crispy-chicken', (select t from slot) - interval '9 hours', 2, 'Aisha N', '0772000001')$$,
                            'too_many_bookings');

-- 7. Deposits and holds --------------------------------------------------
create temp table big as
select create_reservation('tera-crispy-chicken', (select t from slot), 15, 'Office party', '0701000001')::jsonb as j;
select pg_temp.check((select j->>'status' from big) = 'pending', 'large group is pending deposit');
select pg_temp.check((select (j->>'deposit_ugx')::int from big) = 20000, 'deposit amount');
select pg_temp.check((select j->'restaurant'->>'momo_number' from big) = '0393 003 461', 'momo number returned');
select pg_temp.check(not (select available from get_availability('tera-crispy-chicken', (select wk from d), 15)
                           where starts_at = (select t from slot)), 'held table is not available');
-- Let the hold lapse: the Garden table frees up and the next group gets it.
update reservations set hold_expires_at = now() - interval '1 minute' where code = (select j->>'code' from big);
select pg_temp.check((select available from get_availability('tera-crispy-chicken', (select wk from d), 15)
                       where starts_at = (select t from slot)), 'lapsed hold frees the table');
select create_reservation('tera-crispy-chicken', (select t from slot), 15, 'Wedding meeting', '0701000002');
select pg_temp.check((select status from reservations where code = (select j->>'code' from big)) = 'expired',
                     'lapsed hold marked expired');

-- 8. Guest lookup and cancel ---------------------------------------------
select pg_temp.check((get_reservation(lower((select j->>'code' from b1)), '0772000001')::jsonb->>'guest_name') = 'Aisha N',
                     'lookup by code + phone (case-insensitive code)');
select pg_temp.expect_error($$select get_reservation((select j->>'code' from b1), '0772999999')$$, 'not_found');
select pg_temp.expect_error($$select cancel_reservation((select j->>'code' from b1), '0772999999')$$, 'cannot_cancel');
select pg_temp.check((cancel_reservation((select j->>'code' from b1), '0772000001')::jsonb->>'status') = 'cancelled', 'cancel');
select pg_temp.expect_error($$select cancel_reservation((select j->>'code' from b1), '0772000001')$$, 'cannot_cancel');
select pg_temp.check((select available from get_availability('tera-crispy-chicken', (select wk from d), 2)
                       where starts_at = (select t from slot)), 'cancelling frees the slot');

-- 9. Closures ------------------------------------------------------------
insert into closures select id, (select wk from d) + 1, 'Public holiday' from restaurants;
select pg_temp.check((select count(*) from get_availability('tera-crispy-chicken', (select wk from d) + 1, 2)) = 0,
                     'closed day has no slots');

-- 10. Staff functions ----------------------------------------------------
insert into auth.users (id, email) values ('00000000-0000-0000-0000-00000000000a', 'host@example.com'),
                                          ('00000000-0000-0000-0000-00000000000b', 'stranger@example.com');
insert into restaurant_staff select id, '00000000-0000-0000-0000-00000000000a', 'host' from restaurants;

set role authenticated;
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000b', false);
select pg_temp.expect_error($$select staff_seat_walk_in((select id from restaurants), 2)$$, 'forbidden');
select pg_temp.check((select count(*) from reservations) = 0, 'non-staff sees no reservations (RLS)');

select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000a', false);
select pg_temp.check((select count(*) from reservations) > 0, 'staff sees reservations');
create temp table w as select * from staff_seat_walk_in((select id from restaurants), 3, 'Walk-in Musa');
select pg_temp.check((select status from w) = 'seated', 'walk-in seated');
select pg_temp.check((select status from staff_set_status((select id from w), 'completed')) = 'completed', 'walk-in completed');
select pg_temp.expect_error($$select staff_set_status((select id from w), 'seated')$$, 'invalid_transition');

-- confirmed -> seated -> completed for a web booking
create temp table g as select id from reservations where guest_name = 'Guest 2';
select pg_temp.check((select status from staff_set_status((select id from g), 'seated')) = 'seated', 'seat');
select pg_temp.check((select status from staff_set_status((select id from g), 'completed')) = 'completed', 'complete');

-- deposit paid on a pending booking confirms it
create temp table p as
select id from reservations where guest_name = 'Wedding meeting';
select pg_temp.check((select status from staff_mark_deposit_paid((select id from p), 'MP2411.1234')) = 'confirmed',
                     'deposit paid -> confirmed');
select pg_temp.check((select deposit_status from reservations where id = (select id from p)) = 'paid', 'deposit_status paid');

-- late payment on an expired hold whose table was re-let is refused
select pg_temp.expect_error($$select staff_mark_deposit_paid((select id from reservations where guest_name = 'Office party'))$$,
                            'slot_unavailable');

-- phone booking at an off-grid time
select pg_temp.check((select source from staff_create_reservation((select id from restaurants),
                       ((select wk from d) + time '13:15') at time zone 'Africa/Kampala', 4, 'Phone Grace', '0752000000')) = 'phone',
                     'staff phone booking');

-- direct writes are blocked; everything goes through functions
select pg_temp.expect_error($$update reservations set status = 'cancelled'$$, 'permission denied');
reset role;

-- 11. Anonymous role ------------------------------------------------------
set role anon;
select set_config('request.jwt.claim.sub', '', false);
select pg_temp.check((select count(*) from get_availability('tera-crispy-chicken', (select wk from d), 2)) = 24, 'anon can read availability');
select pg_temp.check((get_restaurant('tera-crispy-chicken')::jsonb->>'name') = 'Tera Crispy Chicken', 'anon get_restaurant');
select pg_temp.expect_error($$select * from reservations$$, 'permission denied');
select pg_temp.expect_error($$select staff_seat_walk_in((select id from restaurants), 2)$$, 'permission denied');
reset role;

\o
\pset tuples_only on
select 'ALL RESERVATION TESTS PASSED';
