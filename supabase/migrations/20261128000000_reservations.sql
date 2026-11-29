-- =====================================================================
-- Table reservations (multi-restaurant from day one).
-- Target: Supabase (Postgres 15+). Times are stored as timestamptz (UTC)
-- and interpreted in each restaurant's time zone (default Africa/Kampala).
-- =====================================================================

create extension if not exists btree_gist;

-- ---------------------------------------------------------------------
-- Tables
-- ---------------------------------------------------------------------

create table public.restaurants (
  id                uuid primary key default gen_random_uuid(),
  slug              text not null unique check (slug ~ '^[a-z0-9-]+$'),
  name              text not null,
  area              text,
  address           text,
  phone             text,
  timezone          text not null default 'Africa/Kampala',
  momo_number       text,
  -- Deposit is required when party_size >= deposit_min_party (null = never).
  deposit_min_party int check (deposit_min_party is null or deposit_min_party > 0),
  deposit_ugx       int not null default 0 check (deposit_ugx >= 0),
  -- How long a booking awaiting a deposit is held before it is released.
  hold_minutes      int not null default 60 check (hold_minutes > 0),
  min_lead_minutes  int not null default 30 check (min_lead_minutes >= 0),
  max_days_ahead    int not null default 30 check (max_days_ahead >= 0),
  max_party         int not null default 12 check (max_party > 0),
  -- Max upcoming active web bookings per phone number (anti-abuse).
  max_active_per_phone int not null default 3 check (max_active_per_phone > 0),
  is_published      boolean not null default true,
  created_at        timestamptz not null default now()
);

create table public.dining_tables (
  id            uuid primary key default gen_random_uuid(),
  restaurant_id uuid not null references public.restaurants(id) on delete cascade,
  label         text not null,
  min_seats     int not null default 1,
  max_seats     int not null,
  is_active     boolean not null default true,
  unique (restaurant_id, label),
  unique (id, restaurant_id),
  check (min_seats >= 1 and max_seats >= min_seats)
);

-- Bookable windows. day_of_week follows Postgres: 0 = Sunday … 6 = Saturday.
create table public.shifts (
  id               uuid primary key default gen_random_uuid(),
  restaurant_id    uuid not null references public.restaurants(id) on delete cascade,
  name             text not null default 'Service',
  day_of_week      smallint not null check (day_of_week between 0 and 6),
  first_seating    time not null,
  last_seating     time not null,
  slot_minutes     int not null default 30 check (slot_minutes > 0),
  duration_minutes int not null default 90 check (duration_minutes > 0),
  check (last_seating >= first_seating)
);

create table public.closures (
  restaurant_id uuid not null references public.restaurants(id) on delete cascade,
  closed_on     date not null,
  reason        text,
  primary key (restaurant_id, closed_on)
);

create table public.restaurant_staff (
  restaurant_id uuid not null references public.restaurants(id) on delete cascade,
  user_id       uuid not null references auth.users(id) on delete cascade,
  role          text not null default 'host' check (role in ('owner', 'manager', 'host')),
  primary key (restaurant_id, user_id)
);

create type public.reservation_status as enum
  ('pending', 'confirmed', 'seated', 'completed', 'no_show', 'cancelled', 'expired');

create table public.reservations (
  id               uuid primary key default gen_random_uuid(),
  code             text not null unique,
  restaurant_id    uuid not null references public.restaurants(id) on delete cascade,
  table_id         uuid not null,
  party_size       int not null check (party_size > 0),
  starts_at        timestamptz not null,
  ends_at          timestamptz not null,
  guest_name       text not null,
  guest_phone      text,
  notes            text,
  status           public.reservation_status not null default 'confirmed',
  source           text not null default 'web' check (source in ('web', 'walk_in', 'phone', 'whatsapp')),
  deposit_ugx      int not null default 0 check (deposit_ugx >= 0),
  deposit_status   text not null default 'none'
                   check (deposit_status in ('none', 'due', 'paid', 'refunded', 'forfeited')),
  deposit_ref      text,
  hold_expires_at  timestamptz,
  reminder_sent_at timestamptz,
  created_at       timestamptz not null default now(),
  updated_at       timestamptz not null default now(),
  check (ends_at > starts_at),
  foreign key (table_id, restaurant_id) references public.dining_tables (id, restaurant_id),
  -- THE guarantee: a table can never hold two overlapping active bookings.
  constraint reservations_no_overlap exclude using gist (
    table_id with =,
    tstzrange(starts_at, ends_at) with &&
  ) where (status in ('pending', 'confirmed', 'seated'))
);

create index reservations_restaurant_time_idx on public.reservations (restaurant_id, starts_at);
create index reservations_phone_idx on public.reservations (guest_phone);

create or replace function public._touch_updated_at() returns trigger
language plpgsql as $$
begin
  new.updated_at := now();
  return new;
end $$;

create trigger reservations_touch before update on public.reservations
  for each row execute function public._touch_updated_at();

-- ---------------------------------------------------------------------
-- Helpers
-- ---------------------------------------------------------------------

-- Normalises Ugandan numbers to E.164 (+2567XXXXXXXX). Accepts 07…, 7…, 256…,
-- +256…; also accepts other international numbers written with a leading +.
create or replace function public.normalize_phone(p text) returns text
language plpgsql immutable as $$
declare
  raw    text := coalesce(btrim(p), '');
  digits text := regexp_replace(raw, '\D', '', 'g');
begin
  if digits ~ '^0[0-9]{9}$' then
    return '+256' || substr(digits, 2);
  elsif digits ~ '^256[0-9]{9}$' then
    return '+' || digits;
  elsif digits ~ '^[37][0-9]{8}$' then
    return '+256' || digits;
  elsif raw ~ '^\+' and digits ~ '^[1-9][0-9]{7,14}$' and digits !~ '^256' then
    return '+' || digits;
  end if;
  raise exception 'invalid_phone' using errcode = 'P0001';
end $$;

-- Short, unambiguous booking codes (no 0/O/1/I/L).
create or replace function public._gen_code() returns text
language sql volatile as $$
  select string_agg(substr('ABCDEFGHJKMNPQRSTUVWXYZ23456789', 1 + floor(random() * 31)::int, 1), '')
  from generate_series(1, 6)
$$;

-- Statuses that occupy a table right now (pending holds count until they lapse).
create or replace function public._is_blocking(s public.reservation_status, hold timestamptz)
returns boolean language sql stable as $$
  select s in ('confirmed', 'seated') or (s = 'pending' and (hold is null or hold > now()))
$$;

create or replace function public._expire_holds(p_restaurant uuid) returns void
language sql as $$
  update public.reservations
     set status = 'expired'
   where restaurant_id = p_restaurant
     and status = 'pending'
     and hold_expires_at is not null
     and hold_expires_at <= now()
$$;

-- All bookable slot starts for a restaurant on a local calendar date.
create or replace function public._slots(p_restaurant uuid, p_date date)
returns table (slot_start timestamptz, slot_end timestamptz)
language sql stable as $$
  select gs, gs + make_interval(mins => s.duration_minutes)
    from public.restaurants r
    join public.shifts s on s.restaurant_id = r.id
   cross join lateral generate_series(
           (p_date + s.first_seating) at time zone r.timezone,
           (p_date + s.last_seating)  at time zone r.timezone,
           make_interval(mins => s.slot_minutes)) gs
   where r.id = p_restaurant
     and s.day_of_week = extract(dow from p_date)
     and not exists (select 1 from public.closures c
                      where c.restaurant_id = r.id and c.closed_on = p_date)
$$;

-- Free tables for a window, best fit first (smallest table that seats the party).
create or replace function public._free_tables(
  p_restaurant uuid, p_start timestamptz, p_end timestamptz, p_party int, p_strict_min boolean default true)
returns setof public.dining_tables
language sql stable as $$
  select t.*
    from public.dining_tables t
   where t.restaurant_id = p_restaurant
     and t.is_active
     and t.max_seats >= p_party
     and (not p_strict_min or t.min_seats <= p_party)
     and not exists (
           select 1 from public.reservations r
            where r.table_id = t.id
              and public._is_blocking(r.status, r.hold_expires_at)
              and tstzrange(r.starts_at, r.ends_at) && tstzrange(p_start, p_end))
   order by t.max_seats, t.label
$$;

-- Inserts a reservation on the first free candidate table. The exclusion
-- constraint is the final arbiter: if two requests race for the same table,
-- one gets exclusion_violation and simply tries the next table.
create or replace function public._insert_booking(
  p_restaurant uuid, p_start timestamptz, p_end timestamptz, p_party int,
  p_name text, p_phone text, p_notes text, p_status public.reservation_status,
  p_source text, p_deposit int, p_deposit_status text, p_hold timestamptz,
  p_table uuid default null, p_strict_min boolean default true)
returns public.reservations
language plpgsql as $$
declare
  t   record;
  res public.reservations;
begin
  perform public._expire_holds(p_restaurant);
  for t in
    select * from public._free_tables(p_restaurant, p_start, p_end, p_party, p_strict_min) f
     where p_table is null or f.id = p_table
  loop
    for attempt in 1..5 loop
      begin
        insert into public.reservations (code, restaurant_id, table_id, party_size, starts_at, ends_at,
                                         guest_name, guest_phone, notes, status, source,
                                         deposit_ugx, deposit_status, hold_expires_at)
        values (public._gen_code(), p_restaurant, t.id, p_party, p_start, p_end,
                p_name, p_phone, p_notes, p_status, p_source,
                p_deposit, p_deposit_status, p_hold)
        returning * into res;
        return res;
      exception
        when unique_violation then continue;         -- code collision: new code
        when exclusion_violation then exit;          -- table just taken: next table
      end;
    end loop;
  end loop;
  raise exception 'slot_unavailable' using errcode = 'P0001';
end $$;

create or replace function public._reservation_json(res public.reservations)
returns json language sql stable as $$
  select json_build_object(
    'code',            res.code,
    'status',          res.status,
    'party_size',      res.party_size,
    'starts_at',       res.starts_at,
    'date_label',      to_char(res.starts_at at time zone r.timezone, 'FMDay FMDD FMMonth YYYY'),
    'time_label',      lower(to_char(res.starts_at at time zone r.timezone, 'FMHH12:MI AM')),
    'guest_name',      res.guest_name,
    'notes',           res.notes,
    'deposit_ugx',     res.deposit_ugx,
    'deposit_status',  res.deposit_status,
    'hold_expires_at', res.hold_expires_at,
    'restaurant',      json_build_object('name', r.name, 'phone', r.phone, 'momo_number', r.momo_number,
                                         'address', r.address))
  from public.restaurants r where r.id = res.restaurant_id
$$;

create or replace function public._restaurant_by_slug(p_slug text) returns public.restaurants
language plpgsql stable as $$
declare r public.restaurants;
begin
  select * into r from public.restaurants where slug = p_slug and is_published;
  if not found then
    raise exception 'restaurant_not_found' using errcode = 'P0001';
  end if;
  return r;
end $$;

create or replace function public._local_today(tz text) returns date
language sql stable as $$ select (now() at time zone tz)::date $$;

-- ---------------------------------------------------------------------
-- Public (guest) API — exposed as Supabase RPCs to the anon role
-- ---------------------------------------------------------------------

create or replace function public.get_restaurant(p_slug text) returns json
language plpgsql stable security definer set search_path = public as $$
declare r public.restaurants := public._restaurant_by_slug(p_slug);
begin
  return json_build_object(
    'slug', r.slug, 'name', r.name, 'area', r.area, 'address', r.address, 'phone', r.phone,
    'timezone', r.timezone, 'today', public._local_today(r.timezone),
    'max_party', r.max_party, 'max_days_ahead', r.max_days_ahead,
    'deposit_min_party', r.deposit_min_party, 'deposit_ugx', r.deposit_ugx,
    'momo_number', r.momo_number, 'hold_minutes', r.hold_minutes);
end $$;

create or replace function public.get_availability(p_slug text, p_date date, p_party int)
returns table (starts_at timestamptz, time_label text, available boolean)
language plpgsql stable security definer set search_path = public as $$
declare
  r     public.restaurants := public._restaurant_by_slug(p_slug);
  today date := public._local_today(r.timezone);
begin
  if p_party is null or p_party < 1 or p_party > r.max_party then
    raise exception 'party_size_out_of_range' using errcode = 'P0001';
  end if;
  if p_date is null or p_date < today or p_date > today + r.max_days_ahead then
    raise exception 'date_out_of_range' using errcode = 'P0001';
  end if;

  return query
    select s.slot_start,
           lower(to_char(s.slot_start at time zone r.timezone, 'FMHH12:MI AM')),
           exists (select 1 from public._free_tables(r.id, s.slot_start, s.slot_end, p_party))
      from public._slots(r.id, p_date) s
     where s.slot_start >= now() + make_interval(mins => r.min_lead_minutes)
     order by s.slot_start;
end $$;

create or replace function public.create_reservation(
  p_slug text, p_starts_at timestamptz, p_party int, p_name text, p_phone text, p_notes text default null)
returns json
language plpgsql volatile security definer set search_path = public as $$
declare
  r       public.restaurants := public._restaurant_by_slug(p_slug);
  today   date := public._local_today(r.timezone);
  v_date  date := (p_starts_at at time zone r.timezone)::date;
  v_name  text := btrim(coalesce(p_name, ''));
  v_phone text := public.normalize_phone(p_phone);
  v_notes text := nullif(btrim(coalesce(p_notes, '')), '');
  v_end   timestamptz;
  needs_deposit boolean;
  res     public.reservations;
begin
  if length(v_name) < 2 or length(v_name) > 80 then
    raise exception 'invalid_name' using errcode = 'P0001';
  end if;
  if length(v_notes) > 500 then
    raise exception 'notes_too_long' using errcode = 'P0001';
  end if;
  if p_party is null or p_party < 1 or p_party > r.max_party then
    raise exception 'party_size_out_of_range' using errcode = 'P0001';
  end if;
  if v_date < today or v_date > today + r.max_days_ahead then
    raise exception 'date_out_of_range' using errcode = 'P0001';
  end if;

  -- Must be a real slot, far enough in the future.
  select s.slot_end into v_end
    from public._slots(r.id, v_date) s
   where s.slot_start = p_starts_at
     and s.slot_start >= now() + make_interval(mins => r.min_lead_minutes);
  if not found then
    raise exception 'slot_unavailable' using errcode = 'P0001';
  end if;

  perform public._expire_holds(r.id);
  if (select count(*) from public.reservations x
       where x.restaurant_id = r.id and x.guest_phone = v_phone
         and x.ends_at > now() and public._is_blocking(x.status, x.hold_expires_at))
     >= r.max_active_per_phone then
    raise exception 'too_many_bookings' using errcode = 'P0001';
  end if;

  needs_deposit := r.deposit_min_party is not null and r.deposit_ugx > 0 and p_party >= r.deposit_min_party;

  res := public._insert_booking(
    r.id, p_starts_at, v_end, p_party, v_name, v_phone, v_notes,
    case when needs_deposit then 'pending' else 'confirmed' end::public.reservation_status,
    'web',
    case when needs_deposit then r.deposit_ugx else 0 end,
    case when needs_deposit then 'due' else 'none' end,
    case when needs_deposit then now() + make_interval(mins => r.hold_minutes) end);

  return public._reservation_json(res);
end $$;

create or replace function public.get_reservation(p_code text, p_phone text) returns json
language plpgsql stable security definer set search_path = public as $$
declare res public.reservations;
begin
  select * into res from public.reservations
   where code = upper(btrim(p_code)) and guest_phone = public.normalize_phone(p_phone);
  if not found then
    raise exception 'not_found' using errcode = 'P0001';
  end if;
  return public._reservation_json(res);
end $$;

create or replace function public.cancel_reservation(p_code text, p_phone text) returns json
language plpgsql volatile security definer set search_path = public as $$
declare res public.reservations;
begin
  update public.reservations
     set status = 'cancelled'
   where code = upper(btrim(p_code))
     and guest_phone = public.normalize_phone(p_phone)
     and status in ('pending', 'confirmed')
     and starts_at > now()
  returning * into res;
  if not found then
    raise exception 'cannot_cancel' using errcode = 'P0001';
  end if;
  return public._reservation_json(res);
end $$;

-- ---------------------------------------------------------------------
-- Staff API — requires a logged-in user listed in restaurant_staff
-- ---------------------------------------------------------------------

create or replace function public.is_staff(p_restaurant uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.restaurant_staff
                  where restaurant_id = p_restaurant and user_id = auth.uid())
$$;

create or replace function public._require_staff(p_restaurant uuid) returns void
language plpgsql stable security definer set search_path = public as $$
begin
  if auth.uid() is null or not public.is_staff(p_restaurant) then
    raise exception 'forbidden' using errcode = '42501';
  end if;
end $$;

create or replace function public.staff_set_status(p_reservation uuid, p_status public.reservation_status)
returns public.reservations
language plpgsql volatile security definer set search_path = public as $$
declare
  res public.reservations;
  ok  boolean;
begin
  select * into res from public.reservations where id = p_reservation for update;
  if not found then
    raise exception 'not_found' using errcode = 'P0001';
  end if;
  perform public._require_staff(res.restaurant_id);

  ok := case res.status
          when 'pending'   then p_status in ('confirmed', 'cancelled')
          when 'confirmed' then p_status in ('seated', 'no_show', 'cancelled')
          when 'seated'    then p_status in ('completed')
          when 'no_show'   then p_status in ('seated')        -- guest turned up late
          else false
        end;
  if not ok then
    raise exception 'invalid_transition' using errcode = 'P0001';
  end if;

  update public.reservations
     set status          = p_status,
         hold_expires_at = case when p_status = 'confirmed' then null else hold_expires_at end,
         -- finishing early frees the table for the rest of the evening
         ends_at         = case when p_status = 'completed' and now() > starts_at
                                then least(ends_at, now()) else ends_at end
   where id = p_reservation
  returning * into res;
  return res;
end $$;

create or replace function public.staff_mark_deposit_paid(p_reservation uuid, p_ref text default null)
returns public.reservations
language plpgsql volatile security definer set search_path = public as $$
declare res public.reservations;
begin
  select * into res from public.reservations where id = p_reservation for update;
  if not found then
    raise exception 'not_found' using errcode = 'P0001';
  end if;
  perform public._require_staff(res.restaurant_id);
  if res.deposit_status <> 'due' then
    raise exception 'invalid_transition' using errcode = 'P0001';
  end if;

  if res.status = 'expired' then
    -- Payment arrived after the hold lapsed: revive it only if the table is still free.
    begin
      update public.reservations
         set status = 'confirmed', deposit_status = 'paid', deposit_ref = nullif(btrim(p_ref), ''),
             hold_expires_at = null
       where id = p_reservation
      returning * into res;
    exception when exclusion_violation then
      raise exception 'slot_unavailable' using errcode = 'P0001';
    end;
  else
    update public.reservations
       set status = case when status = 'pending' then 'confirmed' else status end,
           deposit_status = 'paid', deposit_ref = nullif(btrim(p_ref), ''), hold_expires_at = null
     where id = p_reservation
    returning * into res;
  end if;
  return res;
end $$;

-- Phone / WhatsApp bookings taken by staff: any start time, no deposit, no lead time.
create or replace function public.staff_create_reservation(
  p_restaurant uuid, p_starts_at timestamptz, p_party int, p_name text,
  p_phone text default null, p_notes text default null, p_source text default 'phone',
  p_duration_minutes int default 90, p_table uuid default null)
returns public.reservations
language plpgsql volatile security definer set search_path = public as $$
declare v_phone text;
begin
  perform public._require_staff(p_restaurant);
  if p_party is null or p_party < 1 then
    raise exception 'party_size_out_of_range' using errcode = 'P0001';
  end if;
  if length(btrim(coalesce(p_name, ''))) < 1 then
    raise exception 'invalid_name' using errcode = 'P0001';
  end if;
  if nullif(btrim(coalesce(p_phone, '')), '') is not null then
    v_phone := public.normalize_phone(p_phone);
  end if;
  return public._insert_booking(
    p_restaurant, p_starts_at, p_starts_at + make_interval(mins => p_duration_minutes), p_party,
    btrim(p_name), v_phone, nullif(btrim(coalesce(p_notes, '')), ''), 'confirmed', p_source,
    0, 'none', null, p_table, false);
end $$;

-- Walk-ins are seated immediately.
create or replace function public.staff_seat_walk_in(
  p_restaurant uuid, p_party int, p_name text default 'Walk-in',
  p_duration_minutes int default 90, p_table uuid default null)
returns public.reservations
language plpgsql volatile security definer set search_path = public as $$
begin
  perform public._require_staff(p_restaurant);
  if p_party is null or p_party < 1 then
    raise exception 'party_size_out_of_range' using errcode = 'P0001';
  end if;
  return public._insert_booking(
    p_restaurant, now(), now() + make_interval(mins => p_duration_minutes), p_party,
    coalesce(nullif(btrim(p_name), ''), 'Walk-in'), null, null, 'seated', 'walk_in',
    0, 'none', null, p_table, false);
end $$;

-- ---------------------------------------------------------------------
-- Row-level security & grants
-- ---------------------------------------------------------------------

alter table public.restaurants      enable row level security;
alter table public.dining_tables    enable row level security;
alter table public.shifts           enable row level security;
alter table public.closures         enable row level security;
alter table public.restaurant_staff enable row level security;
alter table public.reservations     enable row level security;

create policy restaurants_public_read on public.restaurants
  for select using (is_published or public.is_staff(id));
create policy tables_staff_read on public.dining_tables
  for select to authenticated using (public.is_staff(restaurant_id));
create policy shifts_public_read on public.shifts for select using (true);
create policy closures_public_read on public.closures for select using (true);
create policy staff_self_read on public.restaurant_staff
  for select to authenticated using (user_id = auth.uid());
create policy reservations_staff_read on public.reservations
  for select to authenticated using (public.is_staff(restaurant_id));

-- Clients only read through RLS; every write goes through the functions above.
revoke all on public.restaurants, public.dining_tables, public.shifts, public.closures,
              public.restaurant_staff, public.reservations from anon, authenticated;
grant select on public.restaurants, public.shifts, public.closures to anon, authenticated;
grant select on public.dining_tables, public.restaurant_staff, public.reservations to authenticated;

revoke execute on all functions in schema public from public, anon, authenticated;
grant execute on function public.get_restaurant(text),
                          public.get_availability(text, date, int),
                          public.create_reservation(text, timestamptz, int, text, text, text),
                          public.get_reservation(text, text),
                          public.cancel_reservation(text, text)
  to anon, authenticated;
grant execute on function public.is_staff(uuid) to anon, authenticated;  -- used by RLS policies
grant execute on function public.staff_set_status(uuid, public.reservation_status),
                          public.staff_mark_deposit_paid(uuid, text),
                          public.staff_create_reservation(uuid, timestamptz, int, text, text, text, text, int, uuid),
                          public.staff_seat_walk_in(uuid, int, text, int, uuid)
  to authenticated;

-- Live updates for the host screen.
do $$
begin
  if exists (select 1 from pg_publication where pubname = 'supabase_realtime') then
    alter publication supabase_realtime add table public.reservations;
  end if;
end $$;
