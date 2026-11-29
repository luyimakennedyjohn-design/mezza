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

insert into auth.users (id, email) values
  ('00000000-0000-0000-0000-0000000000a1', 'admin@mezza.test'),
  ('00000000-0000-0000-0000-0000000000b1', 'owner@javas.test'),
  ('00000000-0000-0000-0000-0000000000b2', 'host@javas.test'),
  ('00000000-0000-0000-0000-0000000000c1', 'owner@tera.test');
insert into platform_admins values ('00000000-0000-0000-0000-0000000000a1');
insert into restaurant_staff select id, '00000000-0000-0000-0000-0000000000c1', 'owner' from restaurants where slug = 'tera-crispy-chicken';
create temp table ids as select '00000000-0000-0000-0000-0000000000a1'::uuid as admin,
  '00000000-0000-0000-0000-0000000000b1'::uuid as owner, '00000000-0000-0000-0000-0000000000b2'::uuid as host,
  '00000000-0000-0000-0000-0000000000c1'::uuid as tera_owner;
grant select on ids to anon, authenticated;

-- 1. Directory (anon) ----------------------------------------------------
set role anon;
select pg_temp.check((select count(*) from list_restaurants()) = 1, 'Tera listed');
select pg_temp.check((select count(*) from list_restaurants('crispy')) = 1, 'search by name');
select pg_temp.check((select count(*) from list_restaurants('pizza place')) = 0, 'no match');
select pg_temp.check((select count(*) from list_restaurants(null, 'namugongo')) = 1, 'area filter case-insensitive');
select pg_temp.check((submit_application('Cafe Javas Kololo', 'Kololo', 'Grace A', '0772 444 555', 'grace@javas.test', 'We have 30 tables')::jsonb->>'ok') = 'true', 'application accepted');
select pg_temp.expect_error($$select submit_application('X', null, 'Grace', '0772444555')$$, 'invalid_name');
select pg_temp.expect_error($$select submit_application('Cafe', null, 'Grace', '0772444555', 'not-an-email')$$, 'invalid_email');
select submit_application('Cafe Two', null, 'Grace', '0772444555');
select submit_application('Cafe Three', null, 'Grace', '0772444555');
select pg_temp.expect_error($$select submit_application('Cafe Four', null, 'Grace', '0772444555')$$, 'too_many_requests');
select pg_temp.expect_error($$select * from restaurant_applications$$, 'permission denied');
select pg_temp.expect_error($$select admin_create_restaurant('x', 'X')$$, 'permission denied');
reset role;

-- 2. Admin creates a restaurant -------------------------------------------
set role authenticated;
select set_config('request.jwt.claim.sub', (select owner::text from ids), false);
select pg_temp.expect_error($$select admin_create_restaurant('cafe-javas', 'Cafe Javas')$$, 'forbidden');
select pg_temp.check((select count(*) from restaurant_applications) = 0, 'non-admin cannot read applications');

select set_config('request.jwt.claim.sub', (select admin::text from ids), false);
select pg_temp.check(is_platform_admin(), 'admin recognised');
select pg_temp.check((select count(*) from restaurant_applications) = 3, 'admin reads applications');
select admin_set_application_status((select id from restaurant_applications where restaurant_name = 'Cafe Javas Kololo'), 'approved');
select pg_temp.expect_error($$select admin_create_restaurant('cafe-javas', 'Cafe Javas', 'Kololo', 'nobody@x.test')$$, 'user_not_found');
create temp table cj as select * from admin_create_restaurant('cafe-javas', 'Cafe Javas', 'Kololo', 'owner@javas.test');
grant select on cj to anon, authenticated;
select pg_temp.expect_error($$select admin_create_restaurant('cafe-javas', 'Again')$$, 'slug_taken');
select pg_temp.expect_error($$select admin_create_restaurant('Bad Slug!', 'Bad')$$, 'invalid_slug');
select pg_temp.check((select count(*) from shifts where restaurant_id = (select id from cj)) = 7, 'default hours created');
select pg_temp.check(not (select is_published from cj), 'new restaurant starts unpublished');
select pg_temp.check((select count(*) from reservations) >= 0, 'admin can read reservations');
reset role;

set role anon;
select pg_temp.check((select count(*) from list_restaurants()) = 1, 'unpublished restaurant hidden');
select pg_temp.expect_error($$select get_restaurant('cafe-javas')$$, 'restaurant_not_found');
reset role;

-- 3. Owner sets up their restaurant ---------------------------------------
set role authenticated;
select set_config('request.jwt.claim.sub', (select owner::text from ids), false);
select pg_temp.expect_error($$select staff_update_restaurant((select id from restaurants where slug = 'tera-crispy-chicken'), '{"name":"Hijack"}')$$, 'forbidden');
select pg_temp.expect_error($$select staff_update_restaurant((select id from cj), '{"is_featured":true}')$$, 'forbidden');
select pg_temp.expect_error($$select staff_update_restaurant((select id from cj), '{"image_url":"http://x"}')$$, 'invalid_image_url');
select staff_update_restaurant((select id from cj),
  '{"cuisine":"Cafe, Continental","price_level":"2","description":"Coffee and brunch","phone":"0772 444 555",
    "deposit_min_party":"10","deposit_ugx":"50000","max_party":"30"}'::jsonb);
select staff_save_table((select id from cj), null, 'A1', 1, 2);
select staff_save_table((select id from cj), null, 'A2', 2, 4);
select pg_temp.expect_error($$select staff_save_table((select id from cj), null, 'A2', 2, 4)$$, 'duplicate_label');
select pg_temp.expect_error($$select staff_save_table((select id from cj), null, 'A3', 4, 2)$$, 'invalid_seats');
select pg_temp.check((select count(*) from staff_set_shifts((select id from cj),
  '[{"day_of_week":1,"first_seating":"08:00","last_seating":"21:00"},
    {"day_of_week":6,"first_seating":"09:00","last_seating":"22:00","slot_minutes":15,"duration_minutes":120}]')) = 2, 'hours replaced');
select pg_temp.expect_error($$select staff_set_shifts((select id from cj), '[{"day_of_week":9,"first_seating":"08:00","last_seating":"21:00"}]')$$, 'invalid_shifts');
select pg_temp.expect_error($$select staff_set_shifts((select id from cj), '[{"day_of_week":1,"first_seating":"22:00","last_seating":"08:00"}]')$$, 'invalid_shifts');
select pg_temp.check((select count(*) from shifts where restaurant_id = (select id from cj)) = 2, 'failed save leaves hours untouched');
select staff_add_closure((select id from cj), current_date + 3, 'Staff party');
select staff_add_closure((select id from cj), current_date + 3, 'Renovation');
select pg_temp.check((select reason from closures where restaurant_id = (select id from cj)) = 'Renovation', 'closure upsert');
select staff_remove_closure((select id from cj), current_date + 3);
select staff_add_member((select id from cj), 'HOST@javas.test', 'host');
select pg_temp.expect_error($$select staff_add_member((select id from cj), 'ghost@x.test')$$, 'user_not_found');
select pg_temp.check((select count(*) from staff_list_members((select id from cj))) = 2, 'two members');
select pg_temp.expect_error($$select staff_remove_member((select id from cj), (select owner from ids))$$, 'cannot_remove_self');
select staff_update_restaurant((select id from cj), '{"is_published":true}');
reset role;

select pg_temp.check((select string_agg(slug || ':' || role, ',') from my_restaurants()) = 'cafe-javas:owner', 'owner sees own restaurant');
reset role;
set role authenticated;
select set_config('request.jwt.claim.sub', (select admin::text from ids), false);
select pg_temp.check((select count(*) from my_restaurants() where role = 'admin') = 2, 'admin sees all restaurants');
reset role;

-- 4. Hosts can run the floor but not change settings ------------------------
set role authenticated;
select set_config('request.jwt.claim.sub', (select host::text from ids), false);
select pg_temp.expect_error($$select staff_update_restaurant((select id from cj), '{"name":"Hosted"}')$$, 'forbidden');
select pg_temp.expect_error($$select staff_save_table((select id from cj), null, 'H1', 1, 2)$$, 'forbidden');
select pg_temp.check((select count(*) from staff_seat_walk_in((select id from cj), 2)) = 1, 'host seats walk-in');
select pg_temp.check((select count(*) from restaurant_staff) = 1, 'host sees only own membership');
reset role;

-- 5. Published restaurant appears and is bookable ---------------------------
set role anon;
select set_config('request.jwt.claim.sub', '', false);
select pg_temp.check((select count(*) from list_restaurants()) = 2, 'now two restaurants');
select pg_temp.check((select slug from list_restaurants('brunch')) = 'cafe-javas', 'search by description');
select pg_temp.check((select count(*) from list_restaurants(null, null, 'continental')) = 1, 'cuisine filter');
select pg_temp.check((get_restaurant('cafe-javas')::jsonb->>'cuisine') = 'Cafe, Continental', 'profile in get_restaurant');
create temp table day as
select x as d from (select current_date + 2 + i as x from generate_series(0, 7) i) s where extract(dow from x) = 6 limit 1;
grant select on day to anon;
select pg_temp.check((select count(*) from get_availability('cafe-javas', (select d from day), 2)) = 53, 'Saturday 9:00–22:00 every 15 min');
create temp table b as select create_reservation('cafe-javas', ((select d from day) + time '10:00') at time zone 'Africa/Kampala',
                                                 2, 'Amos', '0772000777')::jsonb as j;
grant select on b to anon;
select pg_temp.check((select j->'restaurant'->>'slug' from b) = 'cafe-javas', 'booking carries restaurant slug');
select pg_temp.check((select j->>'time_label' from b) = '10:00 am', 'booked');
select pg_temp.expect_error($$select create_reservation('cafe-javas', ((select d from day) + time '10:00') at time zone 'Africa/Kampala', 12, 'Big', '0772000778')$$,
                            'slot_unavailable');  -- no table seats 12
reset role;

-- 6. Isolation: Tera's owner cannot see Cafe Javas bookings -------------------
set role authenticated;
select set_config('request.jwt.claim.sub', (select tera_owner::text from ids), false);
select pg_temp.check((select count(*) from reservations where restaurant_id = (select id from cj)) = 0, 'cross-restaurant isolation');
select pg_temp.expect_error($$select staff_seat_walk_in((select id from cj), 2)$$, 'forbidden');
select pg_temp.expect_error($$select staff_list_members((select id from cj))$$, 'forbidden');
reset role;

\o
\pset tuples_only on
select 'ALL PLATFORM TESTS PASSED';
