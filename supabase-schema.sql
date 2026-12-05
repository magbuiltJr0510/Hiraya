-- =====================================================================
-- Bahay Niyog Private Resort - database setup for Supabase (PostgreSQL)
--
-- HOW TO USE
--   Supabase Dashboard -> SQL Editor -> New query -> paste ALL of this -> Run.
--   Safe to run more than once (it will not erase your bookings).
--
-- WHAT THIS GIVES YOU
--   * resorts        - one row per resort (holds the 30-minute hold setting)
--   * bookings       - online bookings (PENDING_PAYMENT / CONFIRMED / CANCELLED / EXPIRED)
--   * blocked_dates  - dates the owner blocks (Facebook / Walk-In / Whole day closed)
--   * The database itself refuses double-booking. Even if two guests press
--     "Confirm" in the same second, only one can win.
-- =====================================================================


-- ---------------------------------------------------------------------
-- OPTIONAL CLEAN START (only if you tested an older version before).
-- WARNING: this DELETES every booking. To use it, remove the "--" from
-- the line below and run it BEFORE the rest.
-- ---------------------------------------------------------------------
-- drop table if exists public.blocked_dates, public.bookings, public.resorts, public.admin_login_attempts cascade;


-- ---------------------------------------------------------------------
-- 1. Extension needed for the "no overlap" lock
-- ---------------------------------------------------------------------
create schema if not exists extensions;
create extension if not exists btree_gist with schema extensions;


-- ---------------------------------------------------------------------
-- 2. Shift rules in ONE place
--    Think of each date as two halves: [day] [night].
--      Day Tour          = day half only
--      Night Swimming    = night half only
--      22-Hour Overnight = BOTH halves   -> clashes with Day Tour and Night Swimming
--      Whole Day Closed  = BOTH halves   -> clashes with everything
--    Two shifts clash when their halves overlap. Day Tour + Night Swimming
--    do NOT clash with each other, so both can be booked on the same date.
-- ---------------------------------------------------------------------
create or replace function public.shift_slot(p_shift text)
returns int4range
language sql
immutable
parallel safe
set search_path = public
as $$
  select case p_shift
    when 'day'       then int4range(0, 1)
    when 'night'     then int4range(1, 2)
    when 'overnight' then int4range(0, 2)
    when 'closed'    then int4range(0, 2)
  end
$$;


-- ---------------------------------------------------------------------
-- 3. Tables
-- ---------------------------------------------------------------------
create table if not exists public.resorts (
  id            integer generated always as identity primary key,
  slug          text    not null unique,
  name          text    not null,
  timezone      text    not null default 'Asia/Manila',
  hold_minutes  integer not null default 30 check (hold_minutes between 1 and 1440),
  is_active     boolean not null default true,
  created_at    timestamptz not null default now()
);

insert into public.resorts (slug, name)
values ('bahay-niyog', 'Bahay Niyog Private Resort')
on conflict (slug) do nothing;


create table if not exists public.bookings (
  id               integer generated always as identity primary key,
  reference        text    not null unique,
  resort_id        integer not null references public.resorts (id),
  booking_date     date    not null,
  shift            text    not null check (shift in ('day', 'night', 'overnight')),
  slot             int4range generated always as (public.shift_slot(shift)) stored,
  status           text    not null default 'PENDING_PAYMENT'
                   check (status in ('PENDING_PAYMENT', 'CONFIRMED', 'CANCELLED', 'EXPIRED')),
  guest_name       text    not null check (char_length(btrim(guest_name)) >= 2),
  phone            text    check (phone ~ '^09[0-9]{9}$'),
  messenger_name   text,
  pax              integer not null check (pax between 1 and 50),
  total_price      integer not null check (total_price >= 0),
  down_payment     integer not null check (down_payment >= 0),
  balance          integer not null check (balance >= 0),
  down_payment_paid boolean not null default false,
  hold_expires_at  timestamptz,
  confirmed_at     timestamptz,
  cancelled_at     timestamptz,
  expired_at       timestamptz,
  notes            text,
  created_at       timestamptz not null default now(),

  -- THE DOUBLE-BOOKING LOCK: the same resort + date can never have two
  -- live bookings whose shifts overlap. PENDING_PAYMENT and CONFIRMED are "live".
  constraint bookings_no_overlap
    exclude using gist (resort_id with =, booking_date with =, slot with &&)
    where (status in ('PENDING_PAYMENT', 'CONFIRMED'))
);

create index if not exists bookings_pending_hold_idx
  on public.bookings (hold_expires_at) where status = 'PENDING_PAYMENT';


create table if not exists public.blocked_dates (
  id               integer generated always as identity primary key,
  resort_id        integer not null references public.resorts (id),
  block_date       date    not null,
  shift            text    not null check (shift in ('day', 'night', 'overnight', 'closed')),
  slot             int4range generated always as (public.shift_slot(shift)) stored,
  source           text    not null check (source in ('facebook', 'walk-in')),
  guest_name       text    not null,
  phone            text    check (phone ~ '^09[0-9]{9}$'),
  pax              integer not null default 0 check (pax between 0 and 50),
  total_price      integer not null default 0 check (total_price >= 0),
  down_payment     integer not null default 0 check (down_payment >= 0),
  balance          integer not null default 0 check (balance >= 0),
  down_payment_paid boolean not null default false,
  notes            text,
  released_at      timestamptz,            -- set when the owner removes the block
  created_at       timestamptz not null default now(),

  constraint blocked_dates_no_overlap
    exclude using gist (resort_id with =, block_date with =, slot with &&)
    where (released_at is null)
);

-- Used by the admin login screen (too many wrong PINs = wait 15 minutes)
create table if not exists public.admin_login_attempts (
  id            integer generated always as identity primary key,
  ip            text not null,
  attempted_at  timestamptz not null default now()
);


-- ---------------------------------------------------------------------
-- 4. Privacy: nobody on the internet can read guest phone numbers.
--    Only the Next.js server (using your database password) can touch data.
-- ---------------------------------------------------------------------
alter table public.resorts              enable row level security;
alter table public.bookings             enable row level security;
alter table public.blocked_dates        enable row level security;
alter table public.admin_login_attempts enable row level security;

revoke all on public.resorts, public.bookings, public.blocked_dates, public.admin_login_attempts
  from anon, authenticated;


-- ---------------------------------------------------------------------
-- 5. The overlap guard (runs on every insert / update, inside the same
--    transaction, so it cannot be skipped or raced)
--
--    a) Takes a lock for that resort + date. Two guests picking the same
--       date wait for each other, one at a time.
--    b) Frees any unpaid hold that is older than its 30 minutes.
--    c) Checks the OTHER table too (a booking vs. a blocked date).
--    d) The EXCLUDE constraints above are the final safety net.
-- ---------------------------------------------------------------------
create or replace function public.enforce_slot_rules()
returns trigger
language plpgsql
set search_path = public
as $$
declare
  v_date      date;
  v_is_live   boolean;
  v_self_id   integer := -1;
  v_conflict  boolean;
begin
  if tg_table_name = 'bookings' then
    v_date    := new.booking_date;
    v_is_live := new.status in ('PENDING_PAYMENT', 'CONFIRMED');
    v_self_id := new.id;
  else
    v_date    := new.block_date;
    v_is_live := new.released_at is null;
  end if;

  if not v_is_live then
    return new;
  end if;

  perform pg_advisory_xact_lock(hashtextextended('resort-slot:' || new.resort_id || ':' || v_date, 0));

  -- (b) auto-release unpaid holds whose 30 minutes are over
  update public.bookings
     set status = 'EXPIRED', expired_at = now()
   where resort_id = new.resort_id
     and booking_date = v_date
     and status = 'PENDING_PAYMENT'
     and hold_expires_at <= now()
     and id <> v_self_id;

  -- (c) cross-table check
  if tg_table_name = 'bookings' then
    select exists (
      select 1 from public.blocked_dates b
       where b.resort_id = new.resort_id and b.block_date = v_date
         and b.released_at is null
         and b.slot && public.shift_slot(new.shift)
    ) into v_conflict;
  else
    select exists (
      select 1 from public.bookings k
       where k.resort_id = new.resort_id and k.booking_date = v_date
         and k.status in ('PENDING_PAYMENT', 'CONFIRMED')
         and k.slot && public.shift_slot(new.shift)
    ) into v_conflict;
  end if;

  if v_conflict then
    raise exception 'That date and shift is already taken.' using errcode = '23P01';
  end if;

  return new;
end
$$;

drop trigger if exists bookings_slot_rules on public.bookings;
create trigger bookings_slot_rules
  before insert or update of status, booking_date, shift, resort_id
  on public.bookings
  for each row execute function public.enforce_slot_rules();

drop trigger if exists blocked_dates_slot_rules on public.blocked_dates;
create trigger blocked_dates_slot_rules
  before insert or update of released_at, block_date, shift, resort_id
  on public.blocked_dates
  for each row execute function public.enforce_slot_rules();


-- ---------------------------------------------------------------------
-- 6. Functions the website calls (each one is a single all-or-nothing
--    database transaction)
-- ---------------------------------------------------------------------

-- Booking code like BN-7K2M9X (no 0/O/1/I so it is easy to read aloud)
create or replace function public.generate_booking_reference()
returns text
language plpgsql
volatile
set search_path = public
as $$
declare
  chars constant text := 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789';
  code  text := '';
begin
  for i in 1..6 loop
    code := code || substr(chars, 1 + floor(random() * length(chars))::int, 1);
  end loop;
  return 'BN-' || code;
end
$$;


-- Guest Booking Form -> creates a PENDING_PAYMENT booking with a 30-minute hold
create or replace function public.create_online_booking(
  p_resort_slug    text,
  p_date           date,
  p_shift          text,
  p_guest_name     text,
  p_phone          text,
  p_messenger_name text,
  p_pax            integer,
  p_total          integer,
  p_down_payment   integer,
  p_balance        integer
)
returns jsonb
language plpgsql
set search_path = public
as $$
declare
  v_resort   public.resorts%rowtype;
  v_row      public.bookings%rowtype;
  v_attempt  integer := 0;
  v_holds    integer;
begin
  select * into v_resort from public.resorts where slug = p_resort_slug and is_active;
  if not found then
    return jsonb_build_object('ok', false, 'reason', 'resort_not_found');
  end if;

  if p_date < (now() at time zone v_resort.timezone)::date then
    return jsonb_build_object('ok', false, 'reason', 'date_in_past');
  end if;

  -- Stop one person from holding many slots without paying
  select count(*) into v_holds
    from public.bookings
   where resort_id = v_resort.id and phone = p_phone
     and status = 'PENDING_PAYMENT' and hold_expires_at > now();
  if v_holds >= 3 then
    return jsonb_build_object('ok', false, 'reason', 'too_many_holds');
  end if;

  loop
    v_attempt := v_attempt + 1;
    begin
      insert into public.bookings (
        reference, resort_id, booking_date, shift, status,
        guest_name, phone, messenger_name, pax,
        total_price, down_payment, balance, hold_expires_at
      ) values (
        public.generate_booking_reference(), v_resort.id, p_date, p_shift, 'PENDING_PAYMENT',
        btrim(p_guest_name), p_phone, btrim(p_messenger_name), p_pax,
        p_total, p_down_payment, p_balance,
        now() + make_interval(mins => v_resort.hold_minutes)
      )
      returning * into v_row;
      exit;
    exception
      when exclusion_violation then
        return jsonb_build_object('ok', false, 'reason', 'slot_taken');
      when unique_violation then
        -- the random booking code happened to exist already: try a new one
        if v_attempt >= 5 then raise; end if;
    end;
  end loop;

  return jsonb_build_object(
    'ok', true,
    'id', v_row.id,
    'reference', v_row.reference,
    'holdExpiresAt', v_row.hold_expires_at,
    'holdMinutes', v_resort.hold_minutes
  );
end
$$;


-- Admin "Block Date (Facebook / Walk-In)" button
create or replace function public.admin_block_date(
  p_resort_slug  text,
  p_date         date,
  p_shift        text,
  p_source       text,
  p_guest_name   text,
  p_phone        text,
  p_pax          integer,
  p_total        integer,
  p_down_payment integer,
  p_balance      integer,
  p_down_paid    boolean
)
returns jsonb
language plpgsql
set search_path = public
as $$
declare
  v_resort_id integer;
  v_id        integer;
begin
  select id into v_resort_id from public.resorts where slug = p_resort_slug and is_active;
  if v_resort_id is null then
    return jsonb_build_object('ok', false, 'reason', 'resort_not_found');
  end if;

  insert into public.blocked_dates (
    resort_id, block_date, shift, source, guest_name, phone, pax,
    total_price, down_payment, balance, down_payment_paid
  ) values (
    v_resort_id, p_date, p_shift, p_source, p_guest_name, p_phone, p_pax,
    p_total, p_down_payment, p_balance, p_down_paid
  )
  returning id into v_id;

  return jsonb_build_object('ok', true, 'id', v_id);
exception
  when exclusion_violation then
    return jsonb_build_object('ok', false, 'reason', 'slot_taken');
end
$$;


-- Owner presses "Down payment received" on an online booking
-- (also rescues a hold that ran out a few minutes before the guest paid,
--  as long as nobody else has taken the slot in the meantime)
create or replace function public.confirm_booking_payment(p_booking_id integer)
returns jsonb
language plpgsql
set search_path = public
as $$
declare
  v_row public.bookings%rowtype;
begin
  select * into v_row from public.bookings where id = p_booking_id;
  if not found then
    return jsonb_build_object('ok', false, 'reason', 'not_found');
  end if;
  if v_row.status = 'CONFIRMED' then
    return jsonb_build_object('ok', true);
  end if;
  if v_row.status = 'CANCELLED' then
    return jsonb_build_object('ok', false, 'reason', 'cancelled');
  end if;

  -- take the date lock first so we never wait on a row lock while holding it
  perform pg_advisory_xact_lock(hashtextextended('resort-slot:' || v_row.resort_id || ':' || v_row.booking_date, 0));

  update public.bookings
     set status = 'CONFIRMED', down_payment_paid = true, confirmed_at = now()
   where id = p_booking_id and status in ('PENDING_PAYMENT', 'EXPIRED');

  return jsonb_build_object('ok', true);
exception
  when exclusion_violation then
    return jsonb_build_object('ok', false, 'reason', 'slot_taken');
end
$$;


-- Optional tidy-up: marks every finished hold as EXPIRED.
-- (The website does not depend on this: expired holds already stop blocking
--  the moment their 30 minutes are over. This just keeps the data tidy.)
create or replace function public.release_expired_holds()
returns integer
language plpgsql
set search_path = public
as $$
declare
  n integer;
begin
  update public.bookings
     set status = 'EXPIRED', expired_at = now()
   where id in (
     select id from public.bookings
      where status = 'PENDING_PAYMENT' and hold_expires_at <= now()
      order by id
      for update skip locked
   );
  get diagnostics n = row_count;
  return n;
end
$$;


-- What the public calendar needs: which shifts are taken on which dates
create or replace function public.taken_slots(p_resort_slug text, p_from date, p_to date)
returns jsonb
language sql
stable
set search_path = public
as $$
  select coalesce(jsonb_agg(jsonb_build_object('date', t.d, 'shift', t.s)), '[]'::jsonb)
  from (
    select b.booking_date::text as d, b.shift as s
      from public.bookings b
      join public.resorts r on r.id = b.resort_id
     where r.slug = p_resort_slug
       and b.booking_date between p_from and p_to
       and (b.status = 'CONFIRMED'
            or (b.status = 'PENDING_PAYMENT' and b.hold_expires_at > now()))
    union all
    select k.block_date::text, k.shift
      from public.blocked_dates k
      join public.resorts r on r.id = k.resort_id
     where r.slug = p_resort_slug
       and k.block_date between p_from and p_to
       and k.released_at is null
  ) t
$$;


-- What the /admin page lists: bookings + blocked dates, soonest first.
-- Holds that ran out in the last 3 days are included (status EXPIRED) so the
-- owner can still confirm a guest who paid a little late.
create or replace function public.admin_schedule(p_resort_slug text, p_from date)
returns jsonb
language sql
stable
set search_path = public
as $$
  select coalesce(jsonb_agg(x.item order by x.d, x.created_at, x.id), '[]'::jsonb)
  from (
    select b.booking_date as d, b.created_at, b.id,
      jsonb_build_object(
        'kind', 'booking', 'id', b.id, 'reference', b.reference,
        'bookingDate', b.booking_date::text, 'shift', b.shift,
        'guestName', b.guest_name, 'phone', b.phone, 'messengerName', b.messenger_name,
        'pax', b.pax, 'totalPrice', b.total_price, 'downPayment', b.down_payment,
        'balance', b.balance, 'downPaymentPaid', b.down_payment_paid,
        'source', 'online',
        'status', case when b.status = 'PENDING_PAYMENT' and b.hold_expires_at <= now()
                       then 'EXPIRED' else b.status end,
        'holdExpiresAt', b.hold_expires_at, 'notes', b.notes
      ) as item
      from public.bookings b
      join public.resorts r on r.id = b.resort_id
     where r.slug = p_resort_slug
       and b.booking_date >= p_from
       and b.status in ('PENDING_PAYMENT', 'CONFIRMED', 'EXPIRED')
       and (b.status = 'CONFIRMED' or b.hold_expires_at > now() - interval '3 days')
    union all
    select k.block_date, k.created_at, k.id,
      jsonb_build_object(
        'kind', 'block', 'id', k.id, 'reference', null,
        'bookingDate', k.block_date::text, 'shift', k.shift,
        'guestName', k.guest_name, 'phone', k.phone, 'messengerName', null,
        'pax', k.pax, 'totalPrice', k.total_price, 'downPayment', k.down_payment,
        'balance', k.balance, 'downPaymentPaid', k.down_payment_paid,
        'source', k.source, 'status', 'BLOCKED',
        'holdExpiresAt', null, 'notes', k.notes
      )
      from public.blocked_dates k
      join public.resorts r on r.id = k.resort_id
     where r.slug = p_resort_slug
       and k.block_date >= p_from
       and k.released_at is null
  ) x
$$;


-- ---------------------------------------------------------------------
-- 7. Lock the functions away from the public internet too
-- ---------------------------------------------------------------------
do $$
declare
  r record;
begin
  for r in
    select p.oid::regprocedure as sig
      from pg_proc p
      join pg_namespace n on n.oid = p.pronamespace
     where n.nspname = 'public'
       and p.proname in (
         'enforce_slot_rules', 'generate_booking_reference', 'create_online_booking',
         'admin_block_date', 'confirm_booking_payment', 'release_expired_holds',
         'taken_slots', 'admin_schedule'
       )
  loop
    execute format('revoke all on function %s from public, anon, authenticated', r.sig);
  end loop;
end
$$;


-- ---------------------------------------------------------------------
-- 8. OPTIONAL: tidy expired holds every minute with Supabase pg_cron.
--    First turn on: Database -> Extensions -> pg_cron. Then remove the "--".
-- ---------------------------------------------------------------------
-- select cron.schedule('release-expired-holds', '* * * * *',
--                      $$ select public.release_expired_holds(); $$);
