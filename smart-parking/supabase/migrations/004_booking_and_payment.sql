-- Đặt chỗ theo khung giờ: bắt đầu = expected_arrival_at, kết thúc = expires_at.
-- Chạy 1 lần trong Supabase SQL Editor. Ô 3-6 vẫn bị khoá như trước.
drop index if exists public.reservations_one_active_spot;

-- Gửi mail người đỗ quá giờ (1 lần) và cập nhật trạng thái ô theo giờ hiện tại.
create or replace function public.parking_time_maintenance()
returns void language plpgsql security definer set search_path=public as $$
begin
  -- Đang có người khác chạy thì bỏ qua, không xếp hàng chờ.
  if not pg_try_advisory_xact_lock(hashtextextended('parking-time-maintenance',0)) then return; end if;
  insert into public.parking_notifications(user_id,notification_type,title,body,data,email_to)
  select ps.user_id,'OVERSTAY','Bạn đã đỗ quá giờ',
    'Lượt đỗ của bạn đã hết giờ. Vui lòng lấy xe ngay để trả chỗ cho người đặt tiếp theo.',
    jsonb_build_object('reservation_id',r.id,'spot_number',r.spot_number),u.email
  from public.parking_sessions ps
  join public.reservations r on r.id=ps.reservation_id
  join auth.users u on u.id=ps.user_id
  where ps.status in ('CHECKED_IN','LOCATION_CONFIRMED','ENTRY_NOT_CONFIRMED') and r.expires_at<now()
    and not exists(select 1 from public.parking_notifications n
      where n.notification_type='OVERSTAY' and n.data->>'reservation_id'=r.id::text);

  update public.parking_spots s set logical_status = case when exists(
      select 1 from public.reservations r where r.spot_number=s.spot_number and r.status in ('reserved','overtime')
        and r.expected_arrival_at-interval '15 minutes'<=now() and r.expires_at>now())
    then 'RESERVED' else 'FREE' end
  where s.spot_number in (1,2) and s.logical_status in ('FREE','RESERVED')
    and s.logical_status is distinct from (case when exists(
      select 1 from public.reservations r where r.spot_number=s.spot_number and r.status in ('reserved','overtime')
        and r.expected_arrival_at-interval '15 minutes'<=now() and r.expires_at>now())
    then 'RESERVED' else 'FREE' end);
end; $$;

create or replace function public.parking_create_booking(p_user_id uuid,p_spot_number smallint,p_start timestamptz,p_end timestamptz)
returns jsonb language plpgsql security definer set search_path=public as $$
declare s public.parking_spots%rowtype; r public.reservations%rowtype;
begin
  perform pg_advisory_xact_lock(hashtextextended('parking-user:'||p_user_id::text,0));
  perform pg_advisory_xact_lock(hashtextextended('parking-capacity',0));
  if p_start is null or p_end is null or p_end<=p_start or p_start<now()-interval '5 minutes' then raise exception 'INVALID_TIME_RANGE'; end if;
  if p_spot_number not in (1,2) then raise exception 'SPOT_NOT_BOOKABLE'; end if;
  if exists(select 1 from public.parking_sessions where user_id=p_user_id and status in ('CHECKED_IN','LOCATION_CONFIRMED','ENTRY_NOT_CONFIRMED')) then raise exception 'ACTIVE_SESSION_EXISTS'; end if;
  if exists(select 1 from public.reservations where user_id=p_user_id and status in ('reserved','overtime')) then raise exception 'ACTIVE_RESERVATION_EXISTS'; end if;
  select * into s from public.parking_spots where spot_number=p_spot_number for update;
  if not found then raise exception 'SPOT_NOT_FOUND'; end if;
  -- Chỉ xét cảm biến khi khung giờ bắt đầu ngay bây giờ.
  if p_start<=now()+interval '15 minutes' and s.physical_status<>'EMPTY' then
    if s.physical_status='SENSOR_UNKNOWN' then raise exception 'SENSOR_UNAVAILABLE'; else raise exception 'SPOT_OCCUPIED'; end if;
  end if;
  -- Trùng giờ: [start,end) nên 8-10 và 10-12 không trùng nhau.
  if exists(select 1 from public.reservations x where x.spot_number=p_spot_number
      and x.expected_arrival_at<p_end and x.expires_at>p_start
      and (x.status in ('reserved','overtime') or exists(select 1 from public.parking_sessions ps
        where ps.reservation_id=x.id and ps.status in ('CHECKED_IN','LOCATION_CONFIRMED','ENTRY_NOT_CONFIRMED'))))
  then raise exception 'BOOKING_TIME_CONFLICT'; end if;
  insert into public.reservations(user_id,spot_number,pin_code,status,reserved_at,expected_pickup_at,expected_arrival_at,expires_at)
    values(p_user_id,p_spot_number,null,'reserved',now(),p_end,p_start,p_end) returning * into r;
  perform public.parking_time_maintenance();
  return to_jsonb(r);
end; $$;

revoke all on function public.parking_time_maintenance() from public,anon,authenticated;
revoke all on function public.parking_create_booking(uuid,smallint,timestamptz,timestamptz) from public,anon,authenticated;
grant execute on function public.parking_time_maintenance() to service_role;
grant execute on function public.parking_create_booking(uuid,smallint,timestamptz,timestamptz) to service_role;


-- ============================================================
-- HIKARI: giữ khung giờ 10 phút + thanh toán mô phỏng
-- Chạy sau phần SQL phía trên trong Supabase SQL Editor.
-- Giá: 50.000 VND/giờ, phần lẻ làm tròn lên.
-- ============================================================

create table if not exists public.parking_booking_holds (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references auth.users(id) on delete cascade,
  spot_number smallint not null check (spot_number in (1,2)),
  start_at timestamptz not null,
  end_at timestamptz not null,
  amount_vnd bigint not null check (amount_vnd > 0),
  status text not null default 'PENDING'
    check (status in ('PENDING','PAID','EXPIRED','CANCELLED')),
  expires_at timestamptz not null default (now() + interval '10 minutes'),
  paid_at timestamptz,
  reservation_id uuid references public.reservations(id),
  created_at timestamptz not null default now(),
  check (end_at > start_at)
);

create index if not exists parking_booking_holds_overlap_idx
  on public.parking_booking_holds (spot_number, start_at, end_at)
  where status = 'PENDING';

create index if not exists parking_booking_holds_user_idx
  on public.parking_booking_holds (user_id, status, expires_at);

create table if not exists public.parking_payment_transactions (
  id uuid primary key default gen_random_uuid(),
  hold_id uuid not null unique references public.parking_booking_holds(id),
  user_id uuid not null references auth.users(id) on delete cascade,
  amount_vnd bigint not null check (amount_vnd > 0),
  payment_method text not null default 'DEMO',
  status text not null check (status in ('PAID','FAILED')),
  transaction_code text not null unique,
  created_at timestamptz not null default now()
);

alter table public.parking_booking_holds enable row level security;
alter table public.parking_payment_transactions enable row level security;
revoke all on public.parking_booking_holds from anon, authenticated;
revoke all on public.parking_payment_transactions from anon, authenticated;
grant all on public.parking_booking_holds to service_role;
grant all on public.parking_payment_transactions to service_role;

create or replace function public.parking_create_booking_hold(
  p_user_id uuid, p_spot_number smallint, p_start timestamptz, p_end timestamptz
) returns jsonb
language plpgsql security definer set search_path=public as $$
declare
  s public.parking_spots%rowtype;
  h public.parking_booking_holds%rowtype;
  v_hours bigint;
  v_amount bigint;
begin
  if p_user_id is null then raise exception 'AUTH_REQUIRED'; end if;
  if p_start is null or p_end is null or p_end <= p_start
     or p_start < now() - interval '5 minutes' then
    raise exception 'INVALID_TIME_RANGE';
  end if;
  if p_spot_number not in (1,2) then raise exception 'SPOT_NOT_BOOKABLE'; end if;

  -- Khóa theo từng ô, không khóa toàn bãi; các khung giờ không giao nhau vẫn đặt được.
  perform pg_advisory_xact_lock(hashtextextended('parking-spot:'||p_spot_number::text,0));
  perform pg_advisory_xact_lock(hashtextextended('parking-user:'||p_user_id::text,0));

  update public.parking_booking_holds
     set status='EXPIRED'
   where status='PENDING' and expires_at <= now();

  if exists (
    select 1 from public.parking_sessions
     where user_id=p_user_id
       and status in ('CHECKED_IN','LOCATION_CONFIRMED','ENTRY_NOT_CONFIRMED')
  ) then raise exception 'ACTIVE_SESSION_EXISTS'; end if;

  if exists (
    select 1 from public.reservations
     where user_id=p_user_id and status in ('reserved','overtime')
  ) or exists (
    select 1 from public.parking_booking_holds
     where user_id=p_user_id and status='PENDING' and expires_at>now()
  ) then raise exception 'ACTIVE_RESERVATION_EXISTS'; end if;

  select * into s from public.parking_spots
   where spot_number=p_spot_number for update;
  if not found then raise exception 'SPOT_NOT_FOUND'; end if;

  if p_start <= now()+interval '15 minutes' and s.physical_status <> 'EMPTY' then
    if s.physical_status='SENSOR_UNKNOWN' then raise exception 'SENSOR_UNAVAILABLE';
    else raise exception 'SPOT_OCCUPIED'; end if;
  end if;

  if exists (
    select 1 from public.reservations r
     where r.spot_number=p_spot_number
       and r.expected_arrival_at < p_end
       and r.expires_at > p_start
       and (
         r.status in ('reserved','overtime')
         or exists (
           select 1 from public.parking_sessions ps
            where ps.reservation_id=r.id
              and ps.status in ('CHECKED_IN','LOCATION_CONFIRMED','ENTRY_NOT_CONFIRMED')
         )
       )
  ) or exists (
    select 1 from public.parking_booking_holds x
     where x.spot_number=p_spot_number and x.status='PENDING'
       and x.expires_at>now()
       and x.start_at<p_end and x.end_at>p_start
  ) then raise exception 'BOOKING_TIME_CONFLICT'; end if;

  v_hours := greatest(1, ceil(extract(epoch from (p_end-p_start))/3600.0)::bigint);
  v_amount := v_hours * 50000;

  insert into public.parking_booking_holds(user_id,spot_number,start_at,end_at,amount_vnd,expires_at)
  values(p_user_id,p_spot_number,p_start,p_end,v_amount,now()+interval '10 minutes')
  returning * into h;

  return jsonb_build_object(
    'hold_id',h.id,'spot_number',h.spot_number,
    'start_at',h.start_at,'end_at',h.end_at,
    'duration_hours',v_hours,'amount_vnd',v_amount,
    'currency','VND','status',h.status,'expires_at',h.expires_at
  );
end;
$$;

create or replace function public.parking_pay_booking_hold(
  p_user_id uuid, p_hold_id uuid
) returns jsonb
language plpgsql security definer set search_path=public as $$
declare
  h public.parking_booking_holds%rowtype;
  r public.reservations%rowtype;
  v_code text;
  v_hours bigint;
begin
  if not exists (
    select 1 from public.parking_booking_holds
     where id=p_hold_id and user_id=p_user_id
  ) then raise exception 'BOOKING_HOLD_NOT_FOUND'; end if;
  perform pg_advisory_xact_lock(hashtextextended(
    'parking-spot:'||(select spot_number::text from public.parking_booking_holds
      where id=p_hold_id and user_id=p_user_id),0));
  select * into h from public.parking_booking_holds
   where id=p_hold_id and user_id=p_user_id for update;
  if not found then raise exception 'BOOKING_HOLD_NOT_FOUND'; end if;

  if h.status='PAID' and h.reservation_id is not null then
    select * into r from public.reservations where id=h.reservation_id;
    return jsonb_build_object('paid',true,'already_paid',true,'reservation',to_jsonb(r),
      'amount_vnd',h.amount_vnd,'transaction_code',
      (select transaction_code from public.parking_payment_transactions where hold_id=h.id));
  end if;
  if h.status <> 'PENDING' then raise exception 'BOOKING_HOLD_NOT_PENDING'; end if;
  if h.expires_at <= now() then
    update public.parking_booking_holds set status='EXPIRED' where id=h.id;
    raise exception 'BOOKING_HOLD_EXPIRED';
  end if;

  -- Kiểm tra lại xung đột ngay lúc thanh toán, trong cùng transaction.
  if exists (
    select 1 from public.reservations x
     where x.spot_number=h.spot_number
       and x.expected_arrival_at<h.end_at and x.expires_at>h.start_at
       and (x.status in ('reserved','overtime') or exists(
         select 1 from public.parking_sessions ps where ps.reservation_id=x.id
          and ps.status in ('CHECKED_IN','LOCATION_CONFIRMED','ENTRY_NOT_CONFIRMED')
       ))
  ) then raise exception 'BOOKING_TIME_CONFLICT'; end if;

  v_hours := greatest(1, ceil(extract(epoch from (h.end_at-h.start_at))/3600.0)::bigint);
  v_code := 'DEMO-'||upper(replace(gen_random_uuid()::text,'-',''));

  insert into public.reservations(
    user_id,spot_number,pin_code,status,reserved_at,
    expected_pickup_at,expected_arrival_at,expires_at
  ) values (
    p_user_id,h.spot_number,null,'reserved',now(),
    h.end_at,h.start_at,h.end_at
  ) returning * into r;

  update public.parking_booking_holds
     set status='PAID',paid_at=now(),reservation_id=r.id
   where id=h.id;

  insert into public.parking_payment_transactions(
    hold_id,user_id,amount_vnd,payment_method,status,transaction_code
  ) values (h.id,p_user_id,h.amount_vnd,'DEMO','PAID',v_code);

  perform public.parking_time_maintenance();

  return jsonb_build_object(
    'paid',true,'simulation',true,'payment_method','DEMO',
    'transaction_code',v_code,'amount_vnd',h.amount_vnd,
    'duration_hours',v_hours,'reservation',to_jsonb(r)
  );
end;
$$;

revoke all on function public.parking_create_booking_hold(uuid,smallint,timestamptz,timestamptz) from public,anon,authenticated;
revoke all on function public.parking_pay_booking_hold(uuid,uuid) from public,anon,authenticated;
grant execute on function public.parking_create_booking_hold(uuid,smallint,timestamptz,timestamptz) to service_role;
grant execute on function public.parking_pay_booking_hold(uuid,uuid) to service_role;
