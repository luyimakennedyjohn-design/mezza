-- Tera Crispy Chicken — first restaurant on the platform.
-- Adjust tables, hours and deposit rules to match the real floor before going live.
insert into public.restaurants (slug, name, area, address, phone, momo_number,
                                deposit_min_party, deposit_ugx, hold_minutes,
                                min_lead_minutes, max_days_ahead, max_party)
values ('tera-crispy-chicken', 'Tera Crispy Chicken', 'Namugongo', 'Jjanda, Namugongo, Kampala',
        '0393 003 461', '0393 003 461',
        8, 20000, 60,      -- groups of 8+ pay a UGX 20,000 deposit, held for 60 minutes
        30, 30, 20)
on conflict (slug) do nothing;

with r as (select id from public.restaurants where slug = 'tera-crispy-chicken')
insert into public.dining_tables (restaurant_id, label, min_seats, max_seats)
select r.id, t.label, t.min_seats, t.max_seats
  from r, (values ('T1', 1, 2), ('T2', 1, 2), ('T3', 1, 2),
                  ('T4', 2, 4), ('T5', 2, 4), ('T6', 2, 4), ('T7', 2, 4),
                  ('T8', 4, 6), ('T9', 4, 6),
                  ('Family', 6, 12), ('Garden', 8, 20)) as t(label, min_seats, max_seats)
on conflict (restaurant_id, label) do nothing;

-- Mon–Sat 8:00am–9:00pm (last seating 7:30pm), Sun 12:00pm–6:00pm (last seating 4:30pm).
with r as (select id from public.restaurants where slug = 'tera-crispy-chicken')
insert into public.shifts (restaurant_id, name, day_of_week, first_seating, last_seating,
                           slot_minutes, duration_minutes)
select r.id, x.name, x.dow, x.first_seating::time, x.last_seating::time, 30, 90
  from r, (select 'All day' as name, d as dow, '08:00' as first_seating, '19:30' as last_seating
             from generate_series(1, 6) d
           union all
           select 'Sunday', 0, '12:00', '16:30') x
 where not exists (select 1 from public.shifts s where s.restaurant_id = r.id);
