-- =====================================================================
-- Mezza platform layer (additive; safe to run on the existing database).
-- Adds: restaurant profiles for the directory, platform admins,
-- "list your restaurant" applications, and self-service settings for
-- restaurant owners/managers (details, tables, hours, closures, staff).
-- =====================================================================

-- ---------------------------------------------------------------------
-- Restaurant profile fields shown in the directory
-- ---------------------------------------------------------------------
alter table public.restaurants
  add column if not exists cuisine     text,
  add column if not exists price_level smallint check (price_level between 1 and 4),
  add column if not exists description text,
  add column if not exists image_url   text,
  add column if not exists whatsapp    text,
  add column if not exists is_featured boolean not null default false;

-- ---------------------------------------------------------------------
-- Platform admins (you). Admins can manage every restaurant.
-- ---------------------------------------------------------------------
create table if not exists public.platform_admins (
  user_id uuid primary key references auth.users(id) on delete cascade
);
alter table public.platform_admins enable row level security;

create or replace function public.is_platform_admin() returns boolean
language sql stable security definer set search_path = public as $$
  select auth.uid() is not null
     and exists (select 1 from public.platform_admins where user_id = auth.uid())
$$;

-- Admins count as staff everywhere (RLS policies and staff_* functions use this).
create or replace function public.is_staff(p_restaurant uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select public.is_platform_admin()
      or exists (select 1 from public.restaurant_staff
                  where restaurant_id = p_restaurant and user_id = auth.uid())
$$;

-- Owners/managers (or admins) may change settings; hosts only run the floor.
create or replace function public._require_manager(p_restaurant uuid) returns void
language plpgsql stable security definer set search_path = public as $$
begin
  if public.is_platform_admin() then return; end if;
  if auth.uid() is null or not exists (
       select 1 from public.restaurant_staff
        where restaurant_id = p_restaurant and user_id = auth.uid() and role in ('owner', 'manager')) then
    raise exception 'forbidden' using errcode = '42501';
  end if;
end $$;

create or replace function public._require_admin() returns void
language plpgsql stable security definer set search_path = public as $$
begin
  if not public.is_platform_admin() then
    raise exception 'forbidden' using errcode = '42501';
  end if;
end $$;

-- Admins see unpublished restaurants too.
drop policy if exists restaurants_public_read on public.restaurants;
create policy restaurants_public_read on public.restaurants
  for select using (is_published or public.is_staff(id));

-- Staff screens need to list their own restaurant memberships; admins see all.
drop policy if exists staff_self_read on public.restaurant_staff;
create policy staff_self_read on public.restaurant_staff
  for select to authenticated using (user_id = auth.uid() or public.is_platform_admin());

-- ---------------------------------------------------------------------
-- "List your restaurant" applications
-- ---------------------------------------------------------------------
create table if not exists public.restaurant_applications (
  id              uuid primary key default gen_random_uuid(),
  restaurant_name text not null,
  area            text,
  contact_name    text not null,
  contact_phone   text not null,
  contact_email   text,
  message         text,
  status          text not null default 'new' check (status in ('new', 'contacted', 'approved', 'rejected')),
  created_at      timestamptz not null default now()
);
alter table public.restaurant_applications enable row level security;
drop policy if exists applications_admin_read on public.restaurant_applications;
create policy applications_admin_read on public.restaurant_applications
  for select to authenticated using (public.is_platform_admin());
revoke all on public.restaurant_applications, public.platform_admins from anon, authenticated;
grant select on public.restaurant_applications to authenticated;

create or replace function public.submit_application(
  p_restaurant_name text, p_area text, p_contact_name text, p_phone text,
  p_email text default null, p_message text default null)
returns json
language plpgsql volatile security definer set search_path = public as $$
declare
  v_phone text := public.normalize_phone(p_phone);
  v_email text := nullif(btrim(coalesce(p_email, '')), '');
begin
  if length(btrim(coalesce(p_restaurant_name, ''))) not between 2 and 100 then
    raise exception 'invalid_name' using errcode = 'P0001';
  end if;
  if length(btrim(coalesce(p_contact_name, ''))) not between 2 and 80 then
    raise exception 'invalid_contact' using errcode = 'P0001';
  end if;
  if v_email is not null and v_email !~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' then
    raise exception 'invalid_email' using errcode = 'P0001';
  end if;
  if length(coalesce(p_message, '')) > 1000 or length(coalesce(p_area, '')) > 80 then
    raise exception 'too_long' using errcode = 'P0001';
  end if;
  if (select count(*) from public.restaurant_applications
       where contact_phone = v_phone and created_at > now() - interval '1 day') >= 3 then
    raise exception 'too_many_requests' using errcode = 'P0001';
  end if;
  insert into public.restaurant_applications (restaurant_name, area, contact_name, contact_phone, contact_email, message)
  values (btrim(p_restaurant_name), nullif(btrim(coalesce(p_area, '')), ''), btrim(p_contact_name), v_phone, v_email,
          nullif(btrim(coalesce(p_message, '')), ''));
  return json_build_object('ok', true);
end $$;

-- ---------------------------------------------------------------------
-- Directory
-- ---------------------------------------------------------------------
create or replace function public.list_restaurants(p_query text default null, p_area text default null,
                                                   p_cuisine text default null)
returns table (slug text, name text, area text, cuisine text, price_level smallint,
               description text, image_url text, is_featured boolean)
language sql stable security definer set search_path = public as $$
  select r.slug, r.name, r.area, r.cuisine, r.price_level, r.description, r.image_url, r.is_featured
    from public.restaurants r
   where r.is_published
     and exists (select 1 from public.dining_tables t where t.restaurant_id = r.id and t.is_active)
     and exists (select 1 from public.shifts s where s.restaurant_id = r.id)
     and (p_area is null or r.area ilike p_area)
     and (p_cuisine is null or r.cuisine ilike '%' || p_cuisine || '%')
     and (p_query is null or btrim(p_query) = ''
          or r.name ilike '%' || btrim(p_query) || '%'
          or r.cuisine ilike '%' || btrim(p_query) || '%'
          or r.area ilike '%' || btrim(p_query) || '%'
          or r.description ilike '%' || btrim(p_query) || '%')
   order by r.is_featured desc, r.name
   limit 200
$$;

-- Richer restaurant info for the booking page.
create or replace function public.get_restaurant(p_slug text) returns json
language plpgsql stable security definer set search_path = public as $$
declare r public.restaurants := public._restaurant_by_slug(p_slug);
begin
  return json_build_object(
    'slug', r.slug, 'name', r.name, 'area', r.area, 'address', r.address, 'phone', r.phone,
    'whatsapp', r.whatsapp, 'cuisine', r.cuisine, 'price_level', r.price_level,
    'description', r.description, 'image_url', r.image_url,
    'timezone', r.timezone, 'today', public._local_today(r.timezone),
    'max_party', r.max_party, 'max_days_ahead', r.max_days_ahead,
    'deposit_min_party', r.deposit_min_party, 'deposit_ugx', r.deposit_ugx,
    'momo_number', r.momo_number, 'hold_minutes', r.hold_minutes);
end $$;

-- Bookings now show which restaurant they belong to (manage links work without ?r=).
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
    'restaurant',      json_build_object('slug', r.slug, 'name', r.name, 'phone', r.phone,
                                         'momo_number', r.momo_number, 'address', r.address,
                                         'timezone', r.timezone))
  from public.restaurants r where r.id = res.restaurant_id
$$;

-- ---------------------------------------------------------------------
-- Restaurant settings (owners/managers)
-- ---------------------------------------------------------------------
create or replace function public.staff_update_restaurant(p_restaurant uuid, p jsonb)
returns public.restaurants
language plpgsql volatile security definer set search_path = public as $$
declare r public.restaurants;
begin
  perform public._require_manager(p_restaurant);
  if (p ? 'slug' or p ? 'is_featured') and not public.is_platform_admin() then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  if p ? 'name' and length(btrim(coalesce(p->>'name', ''))) not between 2 and 100 then
    raise exception 'invalid_name' using errcode = 'P0001';
  end if;
  if p ? 'image_url' and coalesce(p->>'image_url', '') <> '' and p->>'image_url' !~ '^https://' then
    raise exception 'invalid_image_url' using errcode = 'P0001';
  end if;

  update public.restaurants set
    slug              = case when p ? 'slug' then p->>'slug' else slug end,
    is_featured       = case when p ? 'is_featured' then (p->>'is_featured')::boolean else is_featured end,
    name              = case when p ? 'name' then btrim(p->>'name') else name end,
    area              = case when p ? 'area' then nullif(btrim(p->>'area'), '') else area end,
    address           = case when p ? 'address' then nullif(btrim(p->>'address'), '') else address end,
    phone             = case when p ? 'phone' then nullif(btrim(p->>'phone'), '') else phone end,
    whatsapp          = case when p ? 'whatsapp' then nullif(btrim(p->>'whatsapp'), '') else whatsapp end,
    momo_number       = case when p ? 'momo_number' then nullif(btrim(p->>'momo_number'), '') else momo_number end,
    cuisine           = case when p ? 'cuisine' then nullif(btrim(p->>'cuisine'), '') else cuisine end,
    price_level       = case when p ? 'price_level' then nullif(p->>'price_level', '')::smallint else price_level end,
    description       = case when p ? 'description' then nullif(btrim(p->>'description'), '') else description end,
    image_url         = case when p ? 'image_url' then nullif(btrim(p->>'image_url'), '') else image_url end,
    deposit_min_party = case when p ? 'deposit_min_party' then nullif(p->>'deposit_min_party', '')::int else deposit_min_party end,
    deposit_ugx       = case when p ? 'deposit_ugx' then coalesce(nullif(p->>'deposit_ugx', '')::int, 0) else deposit_ugx end,
    hold_minutes      = case when p ? 'hold_minutes' then (p->>'hold_minutes')::int else hold_minutes end,
    min_lead_minutes  = case when p ? 'min_lead_minutes' then (p->>'min_lead_minutes')::int else min_lead_minutes end,
    max_days_ahead    = case when p ? 'max_days_ahead' then (p->>'max_days_ahead')::int else max_days_ahead end,
    max_party         = case when p ? 'max_party' then (p->>'max_party')::int else max_party end,
    is_published      = case when p ? 'is_published' then (p->>'is_published')::boolean else is_published end
  where id = p_restaurant
  returning * into r;
  return r;
end $$;

-- Create (p_table null) or edit a table. Tables are deactivated, never deleted,
-- so past bookings keep their table.
create or replace function public.staff_save_table(
  p_restaurant uuid, p_table uuid, p_label text, p_min int, p_max int, p_active boolean default true)
returns public.dining_tables
language plpgsql volatile security definer set search_path = public as $$
declare t public.dining_tables;
begin
  perform public._require_manager(p_restaurant);
  if length(btrim(coalesce(p_label, ''))) not between 1 and 30 then
    raise exception 'invalid_label' using errcode = 'P0001';
  end if;
  if p_min is null or p_max is null or p_min < 1 or p_max < p_min or p_max > 100 then
    raise exception 'invalid_seats' using errcode = 'P0001';
  end if;
  begin
    if p_table is null then
      insert into public.dining_tables (restaurant_id, label, min_seats, max_seats, is_active)
      values (p_restaurant, btrim(p_label), p_min, p_max, coalesce(p_active, true))
      returning * into t;
    else
      update public.dining_tables
         set label = btrim(p_label), min_seats = p_min, max_seats = p_max, is_active = coalesce(p_active, true)
       where id = p_table and restaurant_id = p_restaurant
      returning * into t;
      if not found then
        raise exception 'not_found' using errcode = 'P0001';
      end if;
    end if;
  exception when unique_violation then
    raise exception 'duplicate_label' using errcode = 'P0001';
  end;
  return t;
end $$;

-- Replace the weekly hours. p_shifts: [{day_of_week, first_seating, last_seating,
-- slot_minutes?, duration_minutes?, name?}, ...]
create or replace function public.staff_set_shifts(p_restaurant uuid, p_shifts jsonb)
returns setof public.shifts
language plpgsql volatile security definer set search_path = public as $$
declare s jsonb;
begin
  perform public._require_manager(p_restaurant);
  if jsonb_typeof(p_shifts) <> 'array' or jsonb_array_length(p_shifts) > 50 then
    raise exception 'invalid_shifts' using errcode = 'P0001';
  end if;
  delete from public.shifts where restaurant_id = p_restaurant;
  for s in select * from jsonb_array_elements(p_shifts) loop
    begin
      insert into public.shifts (restaurant_id, name, day_of_week, first_seating, last_seating,
                                 slot_minutes, duration_minutes)
      values (p_restaurant, coalesce(nullif(s->>'name', ''), 'Service'), (s->>'day_of_week')::smallint,
              (s->>'first_seating')::time, (s->>'last_seating')::time,
              coalesce((s->>'slot_minutes')::int, 30), coalesce((s->>'duration_minutes')::int, 90));
    exception when check_violation or invalid_text_representation or invalid_datetime_format
                   or datetime_field_overflow or not_null_violation then
      raise exception 'invalid_shifts' using errcode = 'P0001';
    end;
  end loop;
  return query select * from public.shifts where restaurant_id = p_restaurant
                order by day_of_week, first_seating;
end $$;

create or replace function public.staff_add_closure(p_restaurant uuid, p_date date, p_reason text default null)
returns void
language plpgsql volatile security definer set search_path = public as $$
begin
  perform public._require_manager(p_restaurant);
  insert into public.closures (restaurant_id, closed_on, reason)
  values (p_restaurant, p_date, nullif(btrim(coalesce(p_reason, '')), ''))
  on conflict (restaurant_id, closed_on) do update set reason = excluded.reason;
end $$;

create or replace function public.staff_remove_closure(p_restaurant uuid, p_date date)
returns void
language plpgsql volatile security definer set search_path = public as $$
begin
  perform public._require_manager(p_restaurant);
  delete from public.closures where restaurant_id = p_restaurant and closed_on = p_date;
end $$;

-- Team. Staff logins are created in Supabase (Authentication -> Add user);
-- owners then link them here by email.
create or replace function public.staff_list_members(p_restaurant uuid)
returns table (user_id uuid, email text, role text)
language plpgsql stable security definer set search_path = public as $$
begin
  perform public._require_manager(p_restaurant);
  return query select s.user_id, u.email::text, s.role
                 from public.restaurant_staff s join auth.users u on u.id = s.user_id
                where s.restaurant_id = p_restaurant
                order by s.role, u.email;
end $$;

create or replace function public.staff_add_member(p_restaurant uuid, p_email text, p_role text default 'host')
returns void
language plpgsql volatile security definer set search_path = public as $$
declare v_user uuid;
begin
  perform public._require_manager(p_restaurant);
  if p_role not in ('owner', 'manager', 'host') then
    raise exception 'invalid_role' using errcode = 'P0001';
  end if;
  -- Only owners (or admins) may create other owners.
  if p_role = 'owner' and not public.is_platform_admin() and not exists (
       select 1 from public.restaurant_staff where restaurant_id = p_restaurant
          and user_id = auth.uid() and role = 'owner') then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  select id into v_user from auth.users where lower(email) = lower(btrim(p_email));
  if v_user is null then
    raise exception 'user_not_found' using errcode = 'P0001';
  end if;
  insert into public.restaurant_staff (restaurant_id, user_id, role) values (p_restaurant, v_user, p_role)
  on conflict (restaurant_id, user_id) do update set role = excluded.role;
end $$;

create or replace function public.staff_remove_member(p_restaurant uuid, p_user uuid)
returns void
language plpgsql volatile security definer set search_path = public as $$
begin
  perform public._require_manager(p_restaurant);
  if p_user = auth.uid() then
    raise exception 'cannot_remove_self' using errcode = 'P0001';
  end if;
  delete from public.restaurant_staff where restaurant_id = p_restaurant and user_id = p_user;
end $$;

-- Restaurants the signed-in user can manage (admins: all of them).
create or replace function public.my_restaurants()
returns table (id uuid, slug text, name text, timezone text, phone text, role text, is_published boolean)
language sql stable security definer set search_path = public as $$
  select r.id, r.slug, r.name, r.timezone, r.phone, s.role, r.is_published
    from public.restaurants r
    join public.restaurant_staff s on s.restaurant_id = r.id and s.user_id = auth.uid()
  union all
  select r.id, r.slug, r.name, r.timezone, r.phone, 'admin', r.is_published
    from public.restaurants r
   where public.is_platform_admin()
     and not exists (select 1 from public.restaurant_staff s where s.restaurant_id = r.id and s.user_id = auth.uid())
  order by 3
$$;

-- ---------------------------------------------------------------------
-- Admin
-- ---------------------------------------------------------------------
-- New restaurants start unpublished with default hours (daily 12:00–20:00
-- seatings) and no tables, so they cannot take bookings until set up.
create or replace function public.admin_create_restaurant(
  p_slug text, p_name text, p_area text default null, p_owner_email text default null)
returns public.restaurants
language plpgsql volatile security definer set search_path = public as $$
declare
  r public.restaurants;
  v_owner uuid;
begin
  perform public._require_admin();
  if p_owner_email is not null and btrim(p_owner_email) <> '' then
    select id into v_owner from auth.users where lower(email) = lower(btrim(p_owner_email));
    if v_owner is null then
      raise exception 'user_not_found' using errcode = 'P0001';
    end if;
  end if;
  begin
    insert into public.restaurants (slug, name, area, is_published)
    values (lower(btrim(p_slug)), btrim(p_name), nullif(btrim(coalesce(p_area, '')), ''), false)
    returning * into r;
  exception
    when unique_violation then raise exception 'slug_taken' using errcode = 'P0001';
    when check_violation then raise exception 'invalid_slug' using errcode = 'P0001';
  end;
  insert into public.shifts (restaurant_id, name, day_of_week, first_seating, last_seating)
  select r.id, 'Service', d, '12:00', '20:00' from generate_series(0, 6) d;
  if v_owner is not null then
    insert into public.restaurant_staff (restaurant_id, user_id, role) values (r.id, v_owner, 'owner');
  end if;
  return r;
end $$;

create or replace function public.admin_set_application_status(p_application uuid, p_status text)
returns void
language plpgsql volatile security definer set search_path = public as $$
begin
  perform public._require_admin();
  update public.restaurant_applications set status = p_status where id = p_application;
  if not found then
    raise exception 'not_found' using errcode = 'P0001';
  end if;
end $$;

-- ---------------------------------------------------------------------
-- Grants
-- ---------------------------------------------------------------------
revoke execute on function public.is_platform_admin(), public._require_manager(uuid), public._require_admin(),
  public.submit_application(text, text, text, text, text, text),
  public.list_restaurants(text, text, text),
  public.staff_update_restaurant(uuid, jsonb), public.staff_save_table(uuid, uuid, text, int, int, boolean),
  public.staff_set_shifts(uuid, jsonb), public.staff_add_closure(uuid, date, text),
  public.staff_remove_closure(uuid, date), public.staff_list_members(uuid),
  public.staff_add_member(uuid, text, text), public.staff_remove_member(uuid, uuid),
  public.admin_create_restaurant(text, text, text, text), public.admin_set_application_status(uuid, text),
  public.my_restaurants()
  from public, anon, authenticated;

grant execute on function public.is_platform_admin(), public.is_staff(uuid) to anon, authenticated;
grant execute on function public.submit_application(text, text, text, text, text, text),
                          public.list_restaurants(text, text, text),
                          public.get_restaurant(text)
  to anon, authenticated;
grant execute on function
  public.staff_update_restaurant(uuid, jsonb), public.staff_save_table(uuid, uuid, text, int, int, boolean),
  public.staff_set_shifts(uuid, jsonb), public.staff_add_closure(uuid, date, text),
  public.staff_remove_closure(uuid, date), public.staff_list_members(uuid),
  public.staff_add_member(uuid, text, text), public.staff_remove_member(uuid, uuid),
  public.admin_create_restaurant(text, text, text, text), public.admin_set_application_status(uuid, text),
  public.my_restaurants()
  to authenticated;
