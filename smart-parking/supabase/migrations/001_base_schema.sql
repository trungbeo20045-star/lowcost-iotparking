
-- Hikari parking app: Supabase schema
create extension if not exists pgcrypto;

create table if not exists public.profiles (
  id uuid primary key references auth.users(id) on delete cascade,
  email text not null,
  display_name text,
  created_at timestamptz not null default now()
);

create or replace function public.handle_new_user()
returns trigger language plpgsql security definer set search_path = public
as $$
begin
  insert into public.profiles (id, email, display_name)
  values (new.id, new.email, coalesce(new.raw_user_meta_data->>'display_name', split_part(new.email, '@', 1)))
  on conflict (id) do update set email = excluded.email,
    display_name = coalesce(excluded.display_name, profiles.display_name);
  return new;
end;
$$;

drop trigger if exists on_auth_user_created on auth.users;
create trigger on_auth_user_created after insert or update of email on auth.users
for each row execute procedure public.handle_new_user();

insert into public.profiles (id, email, display_name)
select id, email, coalesce(raw_user_meta_data->>'display_name', split_part(email, '@', 1))
from auth.users
where email is not null
on conflict (id) do update set email = excluded.email;

create table if not exists public.parking_spots (
  spot_number smallint primary key check (spot_number between 1 and 6),
  hardware_status text not null default 'available'
    check (hardware_status in ('available','occupied','unknown')),
  updated_at timestamptz not null default now()
);

insert into public.parking_spots (spot_number)
select n from generate_series(1,6) n
on conflict (spot_number) do nothing;

create table if not exists public.reservations (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references auth.users(id) on delete restrict,
  spot_number smallint not null references public.parking_spots(spot_number),
  pin_code char(4) not null check (pin_code ~ '^[0-9]{4}$'),
  status text not null default 'reserved'
    check (status in ('reserved','cancelled','overtime','completed','failed')),
  reserved_at timestamptz not null default now(),
  expected_pickup_at timestamptz not null,
  cancelled_at timestamptz,
  completed_at timestamptz,
  overtime_at timestamptz,
  last_overtime_email_at timestamptz,
  created_at timestamptz not null default now()
);

-- One active reservation per physical spot and one active reservation per user.
create unique index if not exists reservations_one_active_spot
on public.reservations (spot_number) where status in ('reserved','overtime');
create unique index if not exists reservations_one_active_user
on public.reservations (user_id) where status in ('reserved','overtime');
create index if not exists reservations_user_history
on public.reservations (user_id, reserved_at desc);
create index if not exists reservations_overdue_scan
on public.reservations (expected_pickup_at) where status = 'reserved';

create table if not exists public.esp_events (
  id bigint generated always as identity primary key,
  user_id uuid,
  event_type text not null,
  spot_number smallint,
  received_payload text not null,
  received_at timestamptz not null default now(),
  result text
);

alter table public.profiles enable row level security;
alter table public.parking_spots enable row level security;
alter table public.reservations enable row level security;
alter table public.esp_events enable row level security;

drop policy if exists "profile read own" on public.profiles;
create policy "profile read own" on public.profiles for select to authenticated using (id = auth.uid());
drop policy if exists "profile update own" on public.profiles;
create policy "profile update own" on public.profiles for update to authenticated using (id = auth.uid()) with check (id = auth.uid());

drop policy if exists "spots readable by signed in users" on public.parking_spots;
create policy "spots readable by signed in users" on public.parking_spots for select to authenticated using (true);

drop policy if exists "reservations read own" on public.reservations;
create policy "reservations read own" on public.reservations for select to authenticated using (user_id = auth.uid());

-- App MUST create/cancel through Edge Function, not direct table writes.
-- No insert/update/delete policies are intentionally granted to anon/authenticated.
grant select on public.profiles, public.parking_spots, public.reservations to authenticated;
grant usage, select on sequence public.esp_events_id_seq to service_role;
