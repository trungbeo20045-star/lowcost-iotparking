-- Hikari Parking v2 migration. Non-destructive: keeps profiles, reservations, esp_events and esp_commands.
create extension if not exists pgcrypto;

alter table public.profiles
  add column if not exists phone text,
  add column if not exists license_plate text,
  add column if not exists role text not null default 'customer';
alter table public.profiles drop constraint if exists profiles_role_check;
alter table public.profiles add constraint profiles_role_check check (role in ('customer','manager','admin'));
revoke update(role) on public.profiles from anon,authenticated;

alter table public.reservations
  add column if not exists expires_at timestamptz,
  add column if not exists checked_in_at timestamptz,
  add column if not exists expected_arrival_at timestamptz;
alter table public.reservations drop constraint if exists reservations_status_check;
alter table public.reservations add constraint reservations_status_check
  check (status in ('reserved','cancelled','overtime','completed','failed','expired'));
alter table public.reservations alter column pin_code drop not null;
update public.reservations set pin_code=null where pin_code is not null;
update public.reservations
set expires_at = coalesce(expires_at, expected_pickup_at + interval '15 minutes')
where expires_at is null;

alter table public.parking_spots
  add column if not exists physical_status text not null default 'SENSOR_UNKNOWN',
  add column if not exists logical_status text not null default 'FREE',
  add column if not exists qr_code text,
  add column if not exists occupied_since timestamptz,
  add column if not exists physical_status_since timestamptz,
  add column if not exists empty_since timestamptz,
  add column if not exists last_sensor_at timestamptz,
  add column if not exists candidate_status text,
  add column if not exists candidate_count integer not null default 0,
  add column if not exists conflict_checked_at timestamptz;
update public.parking_spots set
  physical_status = 'SENSOR_UNKNOWN',
  hardware_status = 'unknown',
  logical_status = case when exists(select 1 from public.reservations r where r.spot_number=parking_spots.spot_number and r.status in ('reserved','overtime')) then 'RESERVED' else 'FREE' end,
  qr_code = coalesce(qr_code, 'HIKARI-' || case spot_number when 1 then 'A1' when 2 then 'A2' when 3 then 'A3' when 4 then 'B1' when 5 then 'B2' else 'B3' end)
where qr_code is null;
alter table public.parking_spots drop constraint if exists parking_spots_physical_status_check;
alter table public.parking_spots add constraint parking_spots_physical_status_check check (physical_status in ('EMPTY','OCCUPIED','SENSOR_UNKNOWN'));
alter table public.parking_spots drop constraint if exists parking_spots_logical_status_check;
alter table public.parking_spots add constraint parking_spots_logical_status_check check (logical_status in ('FREE','RESERVED','IN_USE'));
create unique index if not exists parking_spots_qr_code_uq on public.parking_spots(qr_code);
alter table public.parking_spots alter column qr_code set not null;

create table if not exists public.parking_pin_credentials (
  user_id uuid primary key references auth.users(id) on delete cascade,
  pin_hash text not null,
  failed_attempts integer not null default 0,
  locked_until timestamptz,
  updated_at timestamptz not null default now()
);

create table if not exists public.parking_sessions (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references auth.users(id) on delete restrict,
  reservation_id uuid references public.reservations(id) on delete set null,
  spot_number smallint references public.parking_spots(spot_number),
  status text not null check (status in ('CHECKED_IN','LOCATION_CONFIRMED','ENTRY_NOT_CONFIRMED','COMPLETED')),
  checkin_at timestamptz not null default now(),
  location_confirmed_at timestamptz,
  checkout_at timestamptz,
  checkout_note text,
  created_at timestamptz not null default now()
);
create unique index if not exists parking_one_active_session_per_user
  on public.parking_sessions(user_id) where status in ('CHECKED_IN','LOCATION_CONFIRMED','ENTRY_NOT_CONFIRMED');
create unique index if not exists parking_one_active_session_per_spot
  on public.parking_sessions(spot_number) where spot_number is not null and status in ('CHECKED_IN','LOCATION_CONFIRMED','ENTRY_NOT_CONFIRMED');
create index if not exists parking_sessions_status_checkin on public.parking_sessions(status, checkin_at);

create table if not exists public.parking_gate_requests (
  request_id uuid primary key,
  user_id uuid not null references auth.users(id) on delete restrict,
  action text not null check (action in ('CHECK_IN','CHECK_OUT')),
  result jsonb not null,
  created_at timestamptz not null default now()
);
alter table public.parking_gate_requests enable row level security;
revoke all on public.parking_gate_requests from anon,authenticated;

create table if not exists public.parking_conflicts (
  id uuid primary key default gen_random_uuid(),
  spot_number smallint references public.parking_spots(spot_number),
  conflict_type text not null check (conflict_type in ('RESERVED_SPOT_OCCUPIED','UNKNOWN_VEHICLE','VEHICLE_AFTER_CHECKOUT','OCCUPANCY_MISMATCH')),
  status text not null default 'OPEN' check (status in ('OPEN','ACKNOWLEDGED','RESOLVED')),
  detected_at timestamptz not null default now(),
  related_session_ids uuid[] not null default '{}',
  details jsonb not null default '{}'::jsonb,
  vehicle_info jsonb not null default '{}'::jsonb,
  handled_by uuid references auth.users(id),
  resolution text,
  resolution_reason text,
  acknowledged_at timestamptz,
  resolved_at timestamptz
);
alter table public.parking_conflicts add column if not exists vehicle_info jsonb not null default '{}'::jsonb;
create index if not exists parking_conflicts_open_idx on public.parking_conflicts(status, detected_at desc);

create table if not exists public.parking_notifications (
  id uuid primary key default gen_random_uuid(),
  user_id uuid references auth.users(id) on delete cascade,
  notification_type text not null,
  title text not null,
  body text not null,
  data jsonb not null default '{}'::jsonb,
  created_at timestamptz not null default now(),
  read_at timestamptz,
  email_to text,
  email_sent_at timestamptz,
  email_error text
);
create index if not exists parking_notifications_user_idx on public.parking_notifications(user_id,created_at desc);
create index if not exists parking_notifications_email_idx on public.parking_notifications(created_at) where email_to is not null and email_sent_at is null;
create unique index if not exists parking_conflict_open_once on public.parking_conflicts(spot_number, conflict_type) where status in ('OPEN','ACKNOWLEDGED');
create unique index if not exists parking_conflict_open_once_nullsafe on public.parking_conflicts((coalesce(spot_number,0)),conflict_type) where status in ('OPEN','ACKNOWLEDGED');

create table if not exists public.parking_audit_logs (
  id bigint generated always as identity primary key,
  actor_user_id uuid references auth.users(id),
  action text not null,
  entity_type text not null,
  entity_id text,
  details jsonb not null default '{}'::jsonb,
  created_at timestamptz not null default now()
);

-- Extend the existing ESP queue while preserving the existing claim/ACK mechanism.
alter table public.esp_commands drop constraint if exists esp_commands_command_type_check;
alter table public.esp_commands add constraint esp_commands_command_type_check
  check (command_type in ('sign','cancel','OPEN_GATE','CLOSE_GATE','SET_INDICATOR','PING'));
alter table public.esp_commands add column if not exists device_id text not null default 'gate-1';
alter table public.esp_commands add column if not exists idempotency_key text;
create unique index if not exists esp_commands_idempotency_uq on public.esp_commands(idempotency_key) where idempotency_key is not null;

-- RPC: atomically claim one queued ESP command. Replaces function with bounded lease.
create or replace function public.claim_esp_command(p_lease_seconds integer default 45)
returns setof public.esp_commands language plpgsql security definer set search_path=public as $$
declare v_id uuid;
begin
  update public.esp_commands set status='failed',ack_at=now(),ack_message='LEASE_EXPIRED_MAX_ATTEMPTS',locked_until=null
    where status='processing' and locked_until<now() and attempts>=5;
  select id into v_id from public.esp_commands
  where status='pending' or (status='processing' and locked_until < now() and attempts<5)
  order by created_at for update skip locked limit 1;
  if v_id is null then return; end if;
  return query update public.esp_commands set status='processing', attempts=attempts+1,
    locked_until=now()+make_interval(secs=>greatest(10,least(p_lease_seconds,300)))
    where id=v_id returning *;
end; $$;
revoke all on function public.claim_esp_command(integer) from public, anon, authenticated;
grant execute on function public.claim_esp_command(integer) to service_role;

-- Sensor filtering: 3 consecutive equal readings; timeout to SENSOR_UNKNOWN is handled by maintenance.
create or replace function public.ingest_parking_sensor(p_spot_number smallint, p_occupied boolean, p_measured_at timestamptz)
returns jsonb language plpgsql security definer set search_path=public as $$
declare s public.parking_spots%rowtype; v_candidate text; v_stable text; v_count integer;
begin
  select * into s from public.parking_spots where spot_number=p_spot_number for update;
  if not found then raise exception 'SPOT_NOT_FOUND'; end if;
  if p_measured_at > now()+interval '30 seconds' or p_measured_at < now()-interval '5 minutes' then raise exception 'INVALID_SENSOR_TIMESTAMP'; end if;
  if s.last_sensor_at is not null and p_measured_at<=s.last_sensor_at then raise exception 'STALE_SENSOR_READING'; end if;
  v_candidate := case when p_occupied then 'OCCUPIED' else 'EMPTY' end;
  if s.candidate_status=v_candidate then v_count:=s.candidate_count+1; else v_count:=1; end if;
  v_stable:=s.physical_status;
  update public.parking_spots set candidate_status=v_candidate,candidate_count=v_count,last_sensor_at=p_measured_at,updated_at=now()
    where spot_number=p_spot_number;
  if v_count>=3 and s.physical_status<>v_candidate then
    if v_candidate='EMPTY' then
      update public.parking_spots set physical_status='EMPTY',physical_status_since=p_measured_at,empty_since=p_measured_at,occupied_since=null,
        hardware_status='available',candidate_count=v_count where spot_number=p_spot_number;
    else
      -- Only establish occupied_since after a verified 15-second EMPTY interval.
      if s.physical_status='EMPTY' and s.empty_since is not null and p_measured_at>=s.empty_since+interval '15 seconds' then
        update public.parking_spots set physical_status='OCCUPIED',physical_status_since=p_measured_at,occupied_since=p_measured_at,empty_since=null,
          hardware_status='occupied',candidate_count=v_count where spot_number=p_spot_number;
      else
        update public.parking_spots set physical_status='OCCUPIED',physical_status_since=p_measured_at,occupied_since=null,empty_since=null,
          hardware_status='occupied',candidate_count=v_count where spot_number=p_spot_number;
      end if;
    end if;
    v_stable:=v_candidate;
    if v_candidate='OCCUPIED' and s.logical_status='RESERVED'
       and (select coalesce(occupied_since,physical_status_since) from public.parking_spots where spot_number=p_spot_number) is not null
       and not exists(
         select 1 from public.parking_sessions ps
         join public.reservations rr on rr.id=ps.reservation_id
         where rr.spot_number=p_spot_number and ps.status='CHECKED_IN'
           and ps.checkin_at<=(select coalesce(occupied_since,physical_status_since) from public.parking_spots where spot_number=p_spot_number)
           and (select coalesce(occupied_since,physical_status_since) from public.parking_spots where spot_number=p_spot_number)<=ps.checkin_at+interval '10 minutes'
       ) then
      insert into public.parking_conflicts(spot_number,conflict_type,details)
        values(p_spot_number,'RESERVED_SPOT_OCCUPIED',jsonb_build_object('occupied_since',
          (select occupied_since from public.parking_spots where spot_number=p_spot_number),
          'prior_checkins',(select coalesce(jsonb_agg(jsonb_build_object('session_id',ps.id,'user_id',ps.user_id,'checkin_at',ps.checkin_at,'license_plate',p.license_plate)),'[]'::jsonb)
            from public.parking_sessions ps left join public.profiles p on p.id=ps.user_id
            where ps.status in ('CHECKED_IN','ENTRY_NOT_CONFIRMED') and ps.spot_number is null
              and ps.checkin_at<=(select coalesce(occupied_since,physical_status_since) from public.parking_spots where spot_number=p_spot_number)
              and ps.checkin_at>=(select coalesce(occupied_since,physical_status_since) from public.parking_spots where spot_number=p_spot_number)-interval '10 minutes')))
        on conflict do nothing;
      if found then
        insert into public.parking_notifications(user_id,notification_type,title,body,data,email_to)
          select r.user_id,'RESERVED_SPOT_OCCUPIED','Ô đỗ đã đặt đang bị chiếm',
            'Vị trí bạn đã đặt đang có xe. Vui lòng đến quầy quản lý để được hỗ trợ.',
            jsonb_build_object('spot_number',p_spot_number,'occupied_since',(select occupied_since from public.parking_spots where spot_number=p_spot_number),'occupied_detected_since',(select physical_status_since from public.parking_spots where spot_number=p_spot_number)),u.email
          from public.reservations r join auth.users u on u.id=r.user_id
          where r.spot_number=p_spot_number and r.status in ('reserved','overtime') order by r.reserved_at desc limit 1;
        insert into public.parking_notifications(user_id,notification_type,title,body,data,email_to)
          select p.id,'MANAGER_CONFLICT','Cảnh báo ô đã đặt bị chiếm',
            'Một vị trí đang được đặt đã chuyển sang OCCUPIED. Cần kiểm tra và hỗ trợ khách.',
            jsonb_build_object('spot_number',p_spot_number,'occupied_since',(select occupied_since from public.parking_spots where spot_number=p_spot_number),'occupied_detected_since',(select physical_status_since from public.parking_spots where spot_number=p_spot_number)),u.email
          from public.profiles p join auth.users u on u.id=p.id where p.role in ('manager','admin')
            and not exists(select 1 from public.parking_notifications n where n.user_id=p.id and n.notification_type='MANAGER_CONFLICT' and n.data->>'spot_number'=p_spot_number::text and n.created_at>now()-interval '10 minutes');
      end if;
    end if;
  end if;
  return jsonb_build_object('spot_number',p_spot_number,'physical_status',v_stable,'candidate_count',v_count,'occupied_since',
    (select occupied_since from public.parking_spots where spot_number=p_spot_number));
end; $$;
revoke all on function public.ingest_parking_sensor(smallint,boolean,timestamptz) from public,anon,authenticated;
grant execute on function public.ingest_parking_sensor(smallint,boolean,timestamptz) to service_role;

-- Called periodically by backend/simulator. Safe to call repeatedly.
create or replace function public.run_parking_maintenance()
returns jsonb language plpgsql security definer set search_path=public as $$
declare r record; n_expired integer:=0; n_unknown integer:=0; n_conflicts integer:=0;
begin
  perform pg_advisory_xact_lock(hashtextextended('parking-maintenance',0));
  for r in update public.reservations set status='expired'
    where status in ('reserved','overtime') and checked_in_at is null and coalesce(expires_at,expected_pickup_at+interval '15 minutes')<=now()
    returning *
  loop
    n_expired:=n_expired+1;
    insert into public.parking_notifications(user_id,notification_type,title,body,data,email_to)
      select r.user_id,'RESERVATION_EXPIRED','Đặt chỗ đã hết hạn','Thời gian giữ chỗ đã kết thúc vì bạn chưa CHECK-IN.',
        jsonb_build_object('reservation_id',r.id,'spot_number',r.spot_number),u.email
      from auth.users u where u.id=r.user_id;
  end loop;
  update public.parking_spots set logical_status='FREE'
    where logical_status='RESERVED' and not exists(select 1 from public.reservations r where r.spot_number=parking_spots.spot_number and r.status in ('reserved','overtime'));
  for r in update public.parking_spots set physical_status='SENSOR_UNKNOWN',physical_status_since=null,hardware_status='unknown',candidate_status=null,candidate_count=0
    where last_sensor_at is not null and last_sensor_at<now()-interval '30 seconds' and physical_status<>'SENSOR_UNKNOWN'
    returning *
  loop
    n_unknown:=n_unknown+1;
    insert into public.parking_notifications(user_id,notification_type,title,body,data,email_to)
      select p.id,'SENSOR_UNKNOWN','Mất kết nối cảm biến vị trí',
        'Cảm biến của một vị trí không gửi dữ liệu quá 30 giây. Vị trí được chuyển SENSOR_UNKNOWN và không tự giải phóng.',
        jsonb_build_object('spot_number',r.spot_number,'last_sensor_at',r.last_sensor_at),u.email
      from public.profiles p join auth.users u on u.id=p.id where p.role in ('manager','admin');
  end loop;
  for r in update public.parking_sessions set status='ENTRY_NOT_CONFIRMED'
    where status='CHECKED_IN' and checkin_at<=now()-interval '10 minutes'
    returning *
  loop
    insert into public.parking_notifications(user_id,notification_type,title,body,data,email_to)
      select p.id,'ENTRY_NOT_CONFIRMED','Lượt vào bãi chưa xác nhận vị trí',
        'Một phiên CHECK-IN đã quá 10 phút nhưng chưa xác nhận vị trí. Vui lòng kiểm tra và hỗ trợ; đây không phải kết luận vi phạm.',
        jsonb_build_object('session_id',r.id,'checkin_at',r.checkin_at,'user_id',r.user_id),u.email
      from public.profiles p join auth.users u on u.id=p.id where p.role in ('manager','admin');
    insert into public.parking_audit_logs(actor_user_id,action,entity_type,entity_id,details)
      values(r.user_id,'ENTRY_NOT_CONFIRMED','parking_session',r.id::text,jsonb_build_object('note','Manager review required; not a violation finding'));
  end loop;
  -- Open conflicts for unassigned occupied spots after 30 seconds.
  for r in select s.* from public.parking_spots s
    where s.physical_status='OCCUPIED' and coalesce(s.occupied_since,s.physical_status_since) is not null
      and coalesce(s.occupied_since,s.physical_status_since)<=now()-interval '30 seconds'
      and not exists(select 1 from public.parking_sessions ps where ps.spot_number=s.spot_number and ps.status='LOCATION_CONFIRMED')
      and not exists(select 1 from public.parking_sessions ps where ps.status='CHECKED_IN' and ps.checkin_at<=coalesce(s.occupied_since,s.physical_status_since) and ps.checkin_at>=coalesce(s.occupied_since,s.physical_status_since)-interval '10 minutes' and now()<=ps.checkin_at+interval '10 minutes')
  loop
    insert into public.parking_conflicts(spot_number,conflict_type,details,related_session_ids)
    values(r.spot_number,
      case when exists(select 1 from public.parking_sessions ps where ps.spot_number=r.spot_number and ps.status='COMPLETED' and ps.checkout_at>=coalesce(r.occupied_since,r.physical_status_since)) then 'VEHICLE_AFTER_CHECKOUT'
           when exists(select 1 from public.reservations x where x.spot_number=r.spot_number and x.status in ('reserved','overtime')) then 'RESERVED_SPOT_OCCUPIED'
           else 'UNKNOWN_VEHICLE' end,
      jsonb_build_object('occupied_since',r.occupied_since,'occupied_detected_since',r.physical_status_since,
        'completed_sessions',(select coalesce(jsonb_agg(jsonb_build_object('session_id',ps.id,'checkout_at',ps.checkout_at)),'[]'::jsonb) from public.parking_sessions ps where ps.spot_number=r.spot_number and ps.status='COMPLETED'),
        'related_checkins',(select coalesce(jsonb_agg(jsonb_build_object('session_id',ps.id,'user_id',ps.user_id,'checkin_at',ps.checkin_at,'license_plate',p.license_plate)),'[]'::jsonb)
          from public.parking_sessions ps left join public.profiles p on p.id=ps.user_id
          where ps.status in ('CHECKED_IN','ENTRY_NOT_CONFIRMED') and ps.spot_number is null
            and ps.checkin_at<=coalesce(r.occupied_since,r.physical_status_since) and ps.checkin_at>=coalesce(r.occupied_since,r.physical_status_since)-interval '10 minutes')),
      coalesce((select array_agg(ps.id) from public.parking_sessions ps where ps.status in ('CHECKED_IN','ENTRY_NOT_CONFIRMED') and ps.spot_number is null
        and ps.checkin_at<=coalesce(r.occupied_since,r.physical_status_since) and ps.checkin_at>=coalesce(r.occupied_since,r.physical_status_since)-interval '10 minutes'),'{}'::uuid[]))
      on conflict do nothing;
    if found then
      n_conflicts:=n_conflicts+1;
      insert into public.parking_notifications(user_id,notification_type,title,body,data,email_to)
        select p.id,'PARKING_CONFLICT','Phát hiện xung đột tại bãi xe',
          'Hệ thống phát hiện ô có xe nhưng chưa có phiên gửi xe xác nhận. Vui lòng kiểm tra và ghi nhận hướng xử lý.',
          jsonb_build_object('spot_number',r.spot_number,'occupied_since',r.occupied_since),u.email
        from public.profiles p join auth.users u on u.id=p.id where p.role in ('manager','admin');
    end if;
  end loop;
  if (select count(*) from public.parking_spots where physical_status='OCCUPIED') >
     (select count(*) from public.parking_sessions where status in ('CHECKED_IN','LOCATION_CONFIRMED','ENTRY_NOT_CONFIRMED'))
     and not exists(select 1 from public.parking_conflicts where conflict_type='OCCUPANCY_MISMATCH' and status in ('OPEN','ACKNOWLEDGED')) then
    insert into public.parking_conflicts(spot_number,conflict_type,details,related_session_ids)
      values(null,'OCCUPANCY_MISMATCH',jsonb_build_object(
        'occupied_spots',(select count(*) from public.parking_spots where physical_status='OCCUPIED'),
        'active_sessions',(select count(*) from public.parking_sessions where status in ('CHECKED_IN','LOCATION_CONFIRMED','ENTRY_NOT_CONFIRMED'))),
        coalesce((select array_agg(id) from public.parking_sessions where status in ('CHECKED_IN','LOCATION_CONFIRMED','ENTRY_NOT_CONFIRMED')),'{}'::uuid[])) on conflict do nothing;
    insert into public.parking_notifications(user_id,notification_type,title,body,data,email_to)
      select p.id,'OCCUPANCY_MISMATCH','Chênh lệch số xe và phiên gửi xe',
        'Số ô OCCUPIED lớn hơn số phiên đang hoạt động. Cần kiểm tra khả năng xe đi theo đuôi.',
        jsonb_build_object('occupied_spots',(select count(*) from public.parking_spots where physical_status='OCCUPIED'),
          'active_sessions',(select count(*) from public.parking_sessions where status in ('CHECKED_IN','LOCATION_CONFIRMED','ENTRY_NOT_CONFIRMED'))),u.email
      from public.profiles p join auth.users u on u.id=p.id where p.role in ('manager','admin');
  end if;
  -- A completed session's bay is released only after EMPTY has been stable for 15 seconds.
  update public.parking_spots s set logical_status=case when exists(select 1 from public.reservations r where r.spot_number=s.spot_number and r.status in ('reserved','overtime')) then 'RESERVED' else 'FREE' end
  where s.logical_status='IN_USE' and s.physical_status='EMPTY' and s.empty_since<=now()-interval '15 seconds'
    and not exists(select 1 from public.parking_sessions ps where ps.spot_number=s.spot_number and ps.status in ('CHECKED_IN','LOCATION_CONFIRMED','ENTRY_NOT_CONFIRMED'));
  return jsonb_build_object('expired_reservations',n_expired,'sensor_unknown',n_unknown,'new_conflicts',n_conflicts);
end; $$;
revoke all on function public.run_parking_maintenance() from public,anon,authenticated;
grant execute on function public.run_parking_maintenance() to service_role;

-- RLS: app can read only its own sessions; privileged writes stay in trusted backend.
alter table public.parking_pin_credentials enable row level security;
alter table public.parking_sessions enable row level security;
alter table public.parking_conflicts enable row level security;
alter table public.parking_audit_logs enable row level security;
alter table public.parking_notifications enable row level security;
revoke all on public.parking_pin_credentials,public.parking_sessions,public.parking_conflicts,public.parking_audit_logs,public.parking_notifications from anon,authenticated;
grant select on public.parking_notifications to authenticated;
drop policy if exists parking_notifications_read_own on public.parking_notifications;
create policy parking_notifications_read_own on public.parking_notifications for select to authenticated using(user_id=auth.uid());
grant select on public.parking_sessions to authenticated;
drop policy if exists parking_sessions_read_own on public.parking_sessions;
create policy parking_sessions_read_own on public.parking_sessions for select to authenticated using(user_id=auth.uid());
grant select on public.parking_conflicts to authenticated;
drop policy if exists parking_conflicts_manager_read on public.parking_conflicts;
create policy parking_conflicts_manager_read on public.parking_conflicts for select to authenticated
using (exists(select 1 from public.profiles p where p.id=auth.uid() and p.role in ('manager','admin')));

create or replace function public.parking_gate_action(p_user_id uuid, p_action text, p_request_id uuid)
returns jsonb language plpgsql security definer set search_path=public as $$
declare v_session public.parking_sessions%rowtype; v_res public.reservations%rowtype; v_spot public.parking_spots%rowtype;
  v_free integer; v_pending integer; v_cmd uuid; v_now timestamptz:=now(); v_result jsonb; v_existing jsonb; v_existing_user uuid;
begin
  if p_action not in ('CHECK_IN','CHECK_OUT') then raise exception 'INVALID_ACTION'; end if;
  if p_request_id is null then raise exception 'REQUEST_ID_REQUIRED'; end if;
  perform pg_advisory_xact_lock(hashtextextended('gate-request:'||p_request_id::text,0));
  select result,user_id into v_existing,v_existing_user from public.parking_gate_requests where request_id=p_request_id;
  if found then
    if v_existing_user<>p_user_id then raise exception 'REQUEST_ID_REUSED'; end if;
    return v_existing;
  end if;
  perform pg_advisory_xact_lock(hashtextextended('parking-user:'||p_user_id::text,0));
  if p_action='CHECK_IN' then
    if exists(select 1 from public.parking_sessions where user_id=p_user_id and status in ('CHECKED_IN','LOCATION_CONFIRMED','ENTRY_NOT_CONFIRMED')) then raise exception 'ACTIVE_SESSION_EXISTS'; end if;
    select * into v_res from public.reservations where user_id=p_user_id and status in ('reserved','overtime') and coalesce(expires_at,expected_pickup_at+interval '15 minutes')>v_now order by reserved_at desc limit 1 for update;
    if not found then
      perform pg_advisory_xact_lock(hashtextextended('parking-capacity',0));
      select count(*) into v_free from public.parking_spots where logical_status='FREE' and physical_status='EMPTY';
      select count(*) into v_pending from public.parking_sessions where spot_number is null and status in ('CHECKED_IN','ENTRY_NOT_CONFIRMED');
      if v_free-v_pending<=0 then raise exception 'PARKING_FULL'; end if;
    end if;
    insert into public.parking_sessions(user_id,reservation_id,status,checkin_at)
      values(p_user_id,case when v_res.id is null then null else v_res.id end,'CHECKED_IN',v_now) returning * into v_session;
    if v_res.id is not null then
      update public.reservations set checked_in_at=v_now where id=v_res.id;
      select * into v_spot from public.parking_spots where spot_number=v_res.spot_number for update;
      if v_spot.physical_status='OCCUPIED' then
        insert into public.parking_conflicts(spot_number,conflict_type,related_session_ids,details)
        values(v_res.spot_number,'RESERVED_SPOT_OCCUPIED',array[v_session.id],jsonb_build_object('occupied_since',v_spot.occupied_since,'occupied_detected_since',v_spot.physical_status_since,'reservation_user_id',p_user_id)) on conflict do nothing;
        update public.parking_conflicts set related_session_ids=(select array_agg(distinct x) from unnest(related_session_ids||array[v_session.id]) x)
          where spot_number=v_res.spot_number and conflict_type='RESERVED_SPOT_OCCUPIED' and status in ('OPEN','ACKNOWLEDGED');
        insert into public.parking_notifications(user_id,notification_type,title,body,data,email_to)
          select p_user_id,'RESERVED_SPOT_OCCUPIED','Ô đỗ đã đặt đang bị chiếm',
            'Vị trí bạn đã đặt đang có xe. Bạn vẫn được CHECK-IN; vui lòng liên hệ quản lý để được đổi vị trí.',
            jsonb_build_object('spot_number',v_res.spot_number,'session_id',v_session.id,'occupied_since',v_spot.occupied_since),u.email
          from auth.users u where u.id=p_user_id
            and not exists(select 1 from public.parking_notifications n where n.user_id=p_user_id and n.notification_type='RESERVED_SPOT_OCCUPIED' and n.data->>'spot_number'=v_res.spot_number::text and n.created_at>now()-interval '10 minutes');
        insert into public.parking_notifications(user_id,notification_type,title,body,data,email_to)
          select p.id,'MANAGER_CONFLICT','Khách CHECK-IN nhưng ô đã đặt đang bị chiếm',
            'Khách đã CHECK-IN vào bãi nhưng vị trí đặt trước đang OCCUPIED. Cần hỗ trợ đổi ô.',
            jsonb_build_object('spot_number',v_res.spot_number,'session_id',v_session.id,'user_id',p_user_id,'occupied_since',v_spot.occupied_since),u.email
          from public.profiles p join auth.users u on u.id=p.id where p.role in ('manager','admin')
            and not exists(select 1 from public.parking_notifications n where n.user_id=p.id and n.notification_type='MANAGER_CONFLICT' and n.data->>'spot_number'=v_res.spot_number::text and n.created_at>now()-interval '10 minutes');
      end if;
    end if;
  else
    select * into v_session from public.parking_sessions where user_id=p_user_id and status in ('CHECKED_IN','LOCATION_CONFIRMED','ENTRY_NOT_CONFIRMED') order by checkin_at desc limit 1 for update;
    if not found then raise exception 'NO_ACTIVE_SESSION'; end if;
    if v_session.spot_number is not null then
      select * into v_spot from public.parking_spots where spot_number=v_session.spot_number for update;
      if v_spot.physical_status<>'EMPTY' then
        if v_spot.physical_status='SENSOR_UNKNOWN' then raise exception 'SENSOR_UNAVAILABLE'; else raise exception 'VEHICLE_STILL_PRESENT'; end if;
      end if;
    elsif v_session.status='CHECKED_IN' and v_session.checkin_at<=v_now-interval '10 minutes' then
      update public.parking_sessions set status='ENTRY_NOT_CONFIRMED' where id=v_session.id returning * into v_session;
    elsif v_session.status<>'ENTRY_NOT_CONFIRMED' then
      raise exception 'LOCATION_NOT_CONFIRMED_YET';
    end if;
    update public.parking_sessions set status='COMPLETED',checkout_at=v_now,
      checkout_note=case when v_session.spot_number is null then 'CHECKED_OUT_WITHOUT_CONFIRMED_LOCATION' else null end
      where id=v_session.id returning * into v_session;
    if v_session.spot_number is null then
      if v_session.reservation_id is not null then
        update public.reservations set status='completed',completed_at=now() where id=v_session.reservation_id;
        update public.parking_spots set logical_status='IN_USE'
          where spot_number=(select spot_number from public.reservations where id=v_session.reservation_id);
      end if;
      insert into public.parking_audit_logs(actor_user_id,action,entity_type,entity_id,details)
      values(p_user_id,'CHECKOUT_WITHOUT_LOCATION','parking_session',v_session.id::text,jsonb_build_object('note','Manager review required'));
      insert into public.parking_notifications(user_id,notification_type,title,body,data,email_to)
        select p.id,'CHECKOUT_WITHOUT_LOCATION','Khách rời bãi chưa xác nhận vị trí',
          'Một tài khoản CHECK-OUT khi chưa xác nhận vị trí đỗ. Vui lòng kiểm tra lịch sử.',
          jsonb_build_object('session_id',v_session.id,'user_id',p_user_id),u.email
        from public.profiles p join auth.users u on u.id=p.id where p.role in ('manager','admin');
    end if;
  end if;
  insert into public.esp_commands(command_type,payload,status,idempotency_key)
  values('OPEN_GATE',jsonb_build_object('action',p_action,'session_id',v_session.id,'user_id',p_user_id,'auto_close_seconds',5),'pending',p_action||':'||v_session.id::text)
  on conflict(idempotency_key) where idempotency_key is not null do update set idempotency_key=excluded.idempotency_key
  returning id into v_cmd;
  insert into public.parking_audit_logs(actor_user_id,action,entity_type,entity_id,details)
  values(p_user_id,p_action,'parking_session',v_session.id::text,jsonb_build_object('command_id',v_cmd));
  v_result:=jsonb_build_object('request_id',p_request_id,'action',p_action,'session',to_jsonb(v_session),'command_id',v_cmd,'gate_status','QUEUED',
    'message',case when p_action='CHECK_IN' then 'Xác thực thành công. Đang gửi lệnh mở barie.' else 'Đủ điều kiện ra bãi. Đang gửi lệnh mở barie.' end);
  insert into public.parking_gate_requests(request_id,user_id,action,result) values(p_request_id,p_user_id,p_action,v_result);
  return v_result;
end; $$;
revoke all on function public.parking_gate_action(uuid,text,uuid) from public,anon,authenticated;
grant execute on function public.parking_gate_action(uuid,text,uuid) to service_role;

create or replace function public.parking_confirm_location(p_user_id uuid,p_qr_code text)
returns jsonb language plpgsql security definer set search_path=public as $$
declare v_session public.parking_sessions%rowtype; v_spot public.parking_spots%rowtype; v_res public.reservations%rowtype;
begin
  select * into v_session from public.parking_sessions where user_id=p_user_id and status='CHECKED_IN' order by checkin_at desc limit 1 for update;
  if not found then raise exception 'NO_CHECKIN_SESSION'; end if;
  if now()>v_session.checkin_at+interval '10 minutes' then raise exception 'LOCATION_CONFIRMATION_TIMEOUT'; end if;
  select * into v_spot from public.parking_spots where qr_code=p_qr_code for update;
  if not found then raise exception 'INVALID_QR'; end if;
  if v_spot.physical_status<>'OCCUPIED' then
    if v_spot.physical_status='SENSOR_UNKNOWN' then raise exception 'SENSOR_UNAVAILABLE'; else raise exception 'SPOT_NOT_OCCUPIED'; end if;
  end if;
  if v_spot.occupied_since is null or v_spot.occupied_since<v_session.checkin_at then raise exception 'VEHICLE_ARRIVED_BEFORE_CHECKIN'; end if;
  if v_session.reservation_id is not null then
    select * into v_res from public.reservations where id=v_session.reservation_id for update;
    if v_res.spot_number<>v_spot.spot_number then raise exception 'NOT_YOUR_RESERVED_SPOT'; end if;
    if v_spot.logical_status not in ('RESERVED','FREE') then raise exception 'SPOT_NOT_AVAILABLE'; end if;
  else
    if v_spot.logical_status<>'FREE' then raise exception 'SPOT_NOT_FREE'; end if;
    if exists(select 1 from public.reservations r where r.spot_number=v_spot.spot_number and r.status in ('reserved','overtime')) then raise exception 'SPOT_RESERVED'; end if;
  end if;
  if exists(select 1 from public.parking_sessions ps where ps.spot_number=v_spot.spot_number and ps.status in ('CHECKED_IN','LOCATION_CONFIRMED','ENTRY_NOT_CONFIRMED')) then raise exception 'SPOT_ALREADY_ASSIGNED'; end if;
  update public.parking_sessions set spot_number=v_spot.spot_number,status='LOCATION_CONFIRMED',location_confirmed_at=now() where id=v_session.id returning * into v_session;
  update public.parking_spots set logical_status='IN_USE' where spot_number=v_spot.spot_number;
  if v_res.id is not null then update public.reservations set status='completed',completed_at=now() where id=v_res.id; end if;
  insert into public.parking_audit_logs(actor_user_id,action,entity_type,entity_id,details)
  values(p_user_id,'LOCATION_CONFIRMED','parking_session',v_session.id::text,jsonb_build_object('spot_number',v_spot.spot_number,'qr_code',p_qr_code));
  return jsonb_build_object('session',to_jsonb(v_session),'spot_number',v_spot.spot_number,'logical_status','IN_USE');
end; $$;
revoke all on function public.parking_confirm_location(uuid,text) from public,anon,authenticated;
grant execute on function public.parking_confirm_location(uuid,text) to service_role;

create or replace function public.parking_create_reservation(p_user_id uuid,p_spot_number smallint,p_expected_arrival_at timestamptz)
returns jsonb language plpgsql security definer set search_path=public as $$
declare s public.parking_spots%rowtype; r public.reservations%rowtype; v_free integer; v_pending integer;
begin
  perform pg_advisory_xact_lock(hashtextextended('parking-user:'||p_user_id::text,0));
  perform pg_advisory_xact_lock(hashtextextended('parking-capacity',0));
  perform pg_advisory_xact_lock(hashtextextended('parking-reservation:'||p_spot_number::text,0));
  if p_expected_arrival_at<=now() then raise exception 'EXPECTED_ARRIVAL_MUST_BE_FUTURE'; end if;
  if exists(select 1 from public.parking_sessions where user_id=p_user_id and status in ('CHECKED_IN','LOCATION_CONFIRMED','ENTRY_NOT_CONFIRMED')) then raise exception 'ACTIVE_SESSION_EXISTS'; end if;
  if exists(select 1 from public.reservations where user_id=p_user_id and status in ('reserved','overtime')) then raise exception 'ACTIVE_RESERVATION_EXISTS'; end if;
  select count(*) into v_free from public.parking_spots where logical_status='FREE' and physical_status='EMPTY';
  select count(*) into v_pending from public.parking_sessions where spot_number is null and status in ('CHECKED_IN','ENTRY_NOT_CONFIRMED');
  if v_free-v_pending<=0 then raise exception 'NO_CAPACITY_FOR_RESERVATION'; end if;
  select * into s from public.parking_spots where spot_number=p_spot_number for update;
  if not found then raise exception 'SPOT_NOT_FOUND'; end if;
  if s.physical_status<>'EMPTY' then
    if s.physical_status='SENSOR_UNKNOWN' then raise exception 'SENSOR_UNAVAILABLE'; else raise exception 'SPOT_OCCUPIED'; end if;
  end if;
  if s.logical_status<>'FREE' or exists(select 1 from public.reservations where spot_number=p_spot_number and status in ('reserved','overtime')) then raise exception 'SPOT_ALREADY_RESERVED'; end if;
  insert into public.reservations(user_id,spot_number,pin_code,status,reserved_at,expected_pickup_at,expected_arrival_at,expires_at)
    values(p_user_id,p_spot_number,null,'reserved',now(),p_expected_arrival_at,p_expected_arrival_at,p_expected_arrival_at+interval '15 minutes') returning * into r;
  update public.parking_spots set logical_status='RESERVED' where spot_number=p_spot_number;
  insert into public.parking_audit_logs(actor_user_id,action,entity_type,entity_id,details)
    values(p_user_id,'RESERVATION_CREATED','reservation',r.id::text,jsonb_build_object('spot_number',p_spot_number,'expires_at',r.expires_at));
  return to_jsonb(r);
end; $$;
revoke all on function public.parking_create_reservation(uuid,smallint,timestamptz) from public,anon,authenticated;
grant execute on function public.parking_create_reservation(uuid,smallint,timestamptz) to service_role;

create or replace function public.parking_cancel_reservation(p_user_id uuid,p_reservation_id uuid)
returns jsonb language plpgsql security definer set search_path=public as $$
declare r public.reservations%rowtype;
begin
  perform pg_advisory_xact_lock(hashtextextended('parking-user:'||p_user_id::text,0));
  select * into r from public.reservations where id=p_reservation_id and user_id=p_user_id for update;
  if not found then raise exception 'RESERVATION_NOT_FOUND'; end if;
  if r.status not in ('reserved','overtime') then raise exception 'RESERVATION_NOT_CANCELLABLE'; end if;
  if exists(select 1 from public.parking_sessions where reservation_id=r.id and status in ('CHECKED_IN','LOCATION_CONFIRMED','ENTRY_NOT_CONFIRMED')) then raise exception 'ALREADY_CHECKED_IN'; end if;
  update public.reservations set status='cancelled',cancelled_at=now() where id=r.id returning * into r;
  update public.parking_spots set logical_status='FREE' where spot_number=r.spot_number
    and not exists(select 1 from public.reservations x where x.spot_number=r.spot_number and x.status in ('reserved','overtime'));
  insert into public.parking_audit_logs(actor_user_id,action,entity_type,entity_id,details)
    values(p_user_id,'RESERVATION_CANCELLED','reservation',r.id::text,jsonb_build_object('spot_number',r.spot_number));
  return to_jsonb(r);
end; $$;
revoke all on function public.parking_cancel_reservation(uuid,uuid) from public,anon,authenticated;
grant execute on function public.parking_cancel_reservation(uuid,uuid) to service_role;

create or replace function public.parking_pin_failure(p_user_id uuid)
returns jsonb language plpgsql security definer set search_path=public as $$
declare c public.parking_pin_credentials%rowtype;
begin
  select * into c from public.parking_pin_credentials where user_id=p_user_id for update;
  if not found then return jsonb_build_object('failed_attempts',1,'locked_until',null); end if;
  update public.parking_pin_credentials set failed_attempts=failed_attempts+1,
    locked_until=case when failed_attempts+1>=6 then now()+interval '5 minutes' else locked_until end,
    updated_at=now() where user_id=p_user_id returning * into c;
  insert into public.parking_audit_logs(actor_user_id,action,entity_type,entity_id,details)
    values(p_user_id,'PIN_FAILED','account',p_user_id::text,jsonb_build_object('failed_attempts',c.failed_attempts,'locked_until',c.locked_until));
  return jsonb_build_object('failed_attempts',c.failed_attempts,'locked_until',c.locked_until);
end; $$;
revoke all on function public.parking_pin_failure(uuid) from public,anon,authenticated;
grant execute on function public.parking_pin_failure(uuid) to service_role;

create or replace function public.parking_manager_assign_spot(p_manager_id uuid,p_session_id uuid,p_spot_number smallint,p_reason text)
returns jsonb language plpgsql security definer set search_path=public as $$
declare v_session public.parking_sessions%rowtype; v_target public.parking_spots%rowtype; v_old public.parking_spots%rowtype;
begin
  if length(trim(coalesce(p_reason,'')))<5 then raise exception 'MANAGER_REASON_REQUIRED'; end if;
  if not exists(select 1 from public.profiles where id=p_manager_id and role in ('manager','admin')) then raise exception 'MANAGER_REQUIRED'; end if;
  select * into v_session from public.parking_sessions where id=p_session_id and status in ('CHECKED_IN','ENTRY_NOT_CONFIRMED','LOCATION_CONFIRMED') for update;
  if not found then raise exception 'ACTIVE_SESSION_NOT_FOUND'; end if;
  select * into v_target from public.parking_spots where spot_number=p_spot_number for update;
  if not found then raise exception 'SPOT_NOT_FOUND'; end if;
  if v_target.logical_status='IN_USE' and v_session.spot_number<>p_spot_number then raise exception 'SPOT_ALREADY_IN_USE'; end if;
  if exists(select 1 from public.reservations r where r.spot_number=p_spot_number and r.status in ('reserved','overtime') and r.user_id<>v_session.user_id) then raise exception 'SPOT_RESERVED_BY_OTHER_USER'; end if;
  if v_session.spot_number is not null and v_session.spot_number<>p_spot_number then
    select * into v_old from public.parking_spots where spot_number=v_session.spot_number for update;
    update public.parking_spots set logical_status='IN_USE' where spot_number=v_session.spot_number;
    if v_old.physical_status='OCCUPIED' then
      insert into public.parking_conflicts(spot_number,conflict_type,related_session_ids,details)
      values(v_old.spot_number,'UNKNOWN_VEHICLE',array[v_session.id],jsonb_build_object('reason','Manager moved session to another bay','occupied_since',v_old.occupied_since)) on conflict do nothing;
    end if;
  end if;
  update public.parking_sessions set spot_number=p_spot_number,status='LOCATION_CONFIRMED',location_confirmed_at=coalesce(location_confirmed_at,now()) where id=v_session.id returning * into v_session;
  update public.parking_spots set logical_status='IN_USE' where spot_number=p_spot_number;
  update public.parking_conflicts set status='RESOLVED',handled_by=p_manager_id,
    resolution='Manager confirmed this bay for the active session',resolution_reason=p_reason,resolved_at=now()
    where spot_number=p_spot_number and status in ('OPEN','ACKNOWLEDGED');
  if v_session.reservation_id is not null then
    update public.reservations set spot_number=p_spot_number,status='completed',completed_at=now() where id=v_session.reservation_id;
  end if;
  insert into public.parking_audit_logs(actor_user_id,action,entity_type,entity_id,details)
  values(p_manager_id,'MANAGER_LOCATION_OVERRIDE','parking_session',v_session.id::text,jsonb_build_object('spot_number',p_spot_number,'reason',p_reason,'previous_spot',v_old.spot_number));
  insert into public.parking_notifications(user_id,notification_type,title,body,data,email_to)
    select v_session.user_id,'LOCATION_OVERRIDE','Quản lý đã xác nhận vị trí gửi xe',
      'Quản lý đã hỗ trợ xác nhận hoặc đổi vị trí đỗ cho phiên của bạn.',
      jsonb_build_object('session_id',v_session.id,'spot_number',p_spot_number,'reason',p_reason),u.email
    from auth.users u where u.id=v_session.user_id;
  return jsonb_build_object('session',to_jsonb(v_session),'spot_number',p_spot_number,'override',true,'reason',p_reason);
end; $$;
revoke all on function public.parking_manager_assign_spot(uuid,uuid,smallint,text) from public,anon,authenticated;
grant execute on function public.parking_manager_assign_spot(uuid,uuid,smallint,text) to service_role;

create or replace function public.parking_report_issue(p_user_id uuid,p_reason text)
returns jsonb language plpgsql security definer set search_path=public as $$
declare v_res public.reservations%rowtype; v_conflict public.parking_conflicts%rowtype; v_spot public.parking_spots%rowtype;
begin
  if length(trim(coalesce(p_reason,'')))<5 then raise exception 'REPORT_REASON_REQUIRED'; end if;
  select * into v_res from public.reservations where user_id=p_user_id and status in ('reserved','overtime') order by reserved_at desc limit 1 for update;
  if not found then raise exception 'ACTIVE_RESERVATION_NOT_FOUND'; end if;
  select * into v_spot from public.parking_spots where spot_number=v_res.spot_number for update;
  insert into public.parking_conflicts(spot_number,conflict_type,details)
    values(v_res.spot_number,'RESERVED_SPOT_OCCUPIED',jsonb_build_object('source','APP_REPORT','reported_by',p_user_id,'reason',p_reason,'occupied_since',v_spot.occupied_since))
    on conflict do nothing returning * into v_conflict;
  if v_conflict.id is null then
    update public.parking_conflicts set details=details||jsonb_build_object('latest_user_report',p_reason,'reported_by',p_user_id,'reported_at',now())
      where spot_number=v_res.spot_number and conflict_type='RESERVED_SPOT_OCCUPIED' and status in ('OPEN','ACKNOWLEDGED') returning * into v_conflict;
  end if;
  insert into public.parking_notifications(user_id,notification_type,title,body,data,email_to)
    select p.id,'MANAGER_USER_REPORT','Khách báo sự cố vị trí đặt chỗ',
      'Khách đã báo không thể sử dụng vị trí đã đặt. Vui lòng liên hệ và hỗ trợ đổi ô nếu cần.',
      jsonb_build_object('spot_number',v_res.spot_number,'reservation_id',v_res.id,'user_id',p_user_id,'reason',p_reason),u.email
    from public.profiles p join auth.users u on u.id=p.id where p.role in ('manager','admin');
  insert into public.parking_audit_logs(actor_user_id,action,entity_type,entity_id,details)
    values(p_user_id,'USER_REPORTED_PARKING_ISSUE','parking_conflict',v_conflict.id::text,jsonb_build_object('reservation_id',v_res.id,'reason',p_reason));
  return to_jsonb(v_conflict);
end; $$;
revoke all on function public.parking_report_issue(uuid,text) from public,anon,authenticated;
grant execute on function public.parking_report_issue(uuid,text) to service_role;

-- A phone number can identify an account at the physical keypad; PIN remains a separate secret.
create unique index if not exists profiles_phone_unique on public.profiles(phone) where phone is not null and btrim(phone)<>'';

grant all on public.parking_pin_credentials,public.parking_sessions,public.parking_conflicts,
  public.parking_audit_logs,public.parking_notifications,public.parking_gate_requests to service_role;
grant usage,select on sequence public.parking_audit_logs_id_seq to service_role;
grant all on public.profiles,public.parking_spots,public.reservations,public.esp_events,public.esp_commands to service_role;
