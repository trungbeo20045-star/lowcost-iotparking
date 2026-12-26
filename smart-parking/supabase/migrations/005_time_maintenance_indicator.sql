-- Thay thế hàm bảo trì theo giờ: thêm lệnh bật/tắt đèn "đã đặt" ở cổng (ESP8266 board 2).
-- Chạy sau 004_booking_and_payment.sql. Chạy lại nhiều lần cũng được.
create or replace function public.parking_time_maintenance()
returns void language plpgsql security definer set search_path=public as $$
begin
  if not pg_try_advisory_xact_lock(hashtextextended('parking-time-maintenance',0)) then return; end if;

  insert into public.parking_notifications(user_id,notification_type,title,body,data,email_to)
  select ps.user_id,'OVERSTAY','Bạn đã đỗ quá giờ',
    'Lượt đỗ của bạn đã hết giờ. Vui lòng lấy xe ngay để trả chỗ cho người đặt tiếp theo.',
    jsonb_build_object('reservation_id',r.id,'spot_number',r.spot_number),u.email
  from public.parking_sessions ps
  join public.reservations r on r.id=ps.reservation_id
  join auth.users u on u.id=ps.user_id
  where ps.status in ('CHECKED_IN','LOCATION_CONFIRMED','ENTRY_NOT_CONFIRMED') and r.expires_at<now()
    and u.email not like '%@guest.hikari.local'
    and not exists(select 1 from public.parking_notifications n
      where n.notification_type='OVERSTAY' and n.data->>'reservation_id'=r.id::text);

  -- Ô 1-2: trạng thái FREE/RESERVED theo khung giờ.
  update public.parking_spots s set logical_status = case when exists(
      select 1 from public.reservations r where r.spot_number=s.spot_number and r.status in ('reserved','overtime')
        and r.expected_arrival_at-interval '15 minutes'<=now() and r.expires_at>now())
    then 'RESERVED' else 'FREE' end
  where s.spot_number in (1,2) and s.logical_status in ('FREE','RESERVED')
    and s.logical_status is distinct from (case when exists(
      select 1 from public.reservations r where r.spot_number=s.spot_number and r.status in ('reserved','overtime')
        and r.expected_arrival_at-interval '15 minutes'<=now() and r.expires_at>now())
    then 'RESERVED' else 'FREE' end);

  -- Đèn "đã đặt" ở mạch: so với LỆNH GẦN NHẤT đã gửi (không so với logical_status),
  -- vì CHECK-IN/CHECK-OUT cũng làm đổi trạng thái ô mà không gửi lệnh.
  with want as (
    select s.spot_number, exists(
      select 1 from public.reservations r where r.spot_number=s.spot_number and r.status in ('reserved','overtime')
        and r.expected_arrival_at-interval '15 minutes'<=now() and r.expires_at>now()) as res
    from public.parking_spots s where s.spot_number in (1,2)),
  last_cmd as (
    select distinct on ((payload->>'spot_number')::int) (payload->>'spot_number')::int as sn, payload->>'state' as st
    from public.esp_commands
    where command_type='SET_INDICATOR' and status in ('pending','processing','delivered')
    order by (payload->>'spot_number')::int, created_at desc)
  insert into public.esp_commands(command_type,payload,status,idempotency_key)
  select 'SET_INDICATOR',
         jsonb_build_object('spot_number',w.spot_number,'state',case when w.res then 'RESERVED' else 'EMPTY' end),
         'pending',
         'indicator-'||w.spot_number||'-'||case when w.res then 'R' else 'E' end||'-'||floor(extract(epoch from now())/30)::bigint
  from want w left join last_cmd l on l.sn=w.spot_number
  where l.st is distinct from (case when w.res then 'RESERVED' else 'EMPTY' end)
  on conflict do nothing;
end; $$;
revoke all on function public.parking_time_maintenance() from public,anon,authenticated;
grant execute on function public.parking_time_maintenance() to service_role;
