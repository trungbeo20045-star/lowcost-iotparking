-- Hikari Parking: reliable ESP32 HTTP polling command queue
create table if not exists public.esp_commands (
  id uuid primary key default gen_random_uuid(),
  command_type text not null check (command_type in ('sign','cancel')),
  payload jsonb not null,
  status text not null default 'pending'
    check (status in ('pending','processing','delivered','failed')),
  attempts integer not null default 0 check (attempts >= 0),
  created_at timestamptz not null default now(),
  locked_until timestamptz,
  ack_at timestamptz,
  ack_message text
);

create index if not exists esp_commands_pending_idx
  on public.esp_commands (status, created_at);

alter table public.esp_commands enable row level security;
revoke all on public.esp_commands from anon, authenticated;
grant all on public.esp_commands to service_role;

-- Atomically leases one command. Expired processing leases can be reclaimed
-- if the ESP32 lost power before ACKing.
create or replace function public.claim_esp_command(p_lease_seconds integer default 45)
returns setof public.esp_commands
language plpgsql
security definer
set search_path = public
as $$
declare
  v_id uuid;
begin
  select c.id into v_id
  from public.esp_commands c
  where c.status = 'pending'
     or (c.status = 'processing' and c.locked_until < now())
  order by c.created_at asc
  for update skip locked
  limit 1;

  if v_id is null then
    return;
  end if;

  return query
  update public.esp_commands c
  set status = 'processing',
      attempts = c.attempts + 1,
      locked_until = now() + make_interval(secs => greatest(10, least(p_lease_seconds, 300)))
  where c.id = v_id
  returning c.*;
end;
$$;

revoke all on function public.claim_esp_command(integer) from public, anon, authenticated;
grant execute on function public.claim_esp_command(integer) to service_role;
