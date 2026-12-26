-- Tự huỷ đặt chỗ khi khách không đến. Cần extension pg_cron.
-- ĐANG ĐẶT 30 giây để demo/test. Dùng thật: đổi '30 seconds' thành '15 minutes'.
create extension if not exists pg_cron;

create or replace function public.parking_cancel_no_show()
returns void language plpgsql security definer set search_path to 'public' as $$
begin
  -- 1. Đã CHECK-IN nhưng không vào ô
  with bo as (
    select s.id
      from public.parking_sessions s
      join public.reservations r on r.id = s.reservation_id
      join public.parking_spots p on p.spot_number = r.spot_number
     where s.status in ('CHECKED_IN','ENTRY_NOT_CONFIRMED')
       and r.status in ('reserved','overtime')
       and r.spot_number in (1,2)
       and p.physical_status = 'EMPTY'
       and (p.empty_since is null or p.empty_since <= now() - interval '30 seconds')
       and greatest(r.expected_arrival_at, r.checked_in_at) + interval '30 seconds' <= now()
  ), dong as (
    update public.parking_sessions
       set status = 'COMPLETED', checkout_at = now(), checkout_note = 'AUTO_CANCEL_NOT_PARKED'
     where id in (select id from bo)
       and status in ('CHECKED_IN','ENTRY_NOT_CONFIRMED')
    returning reservation_id
  ), huy as (
    update public.reservations set status = 'expired'
     where id in (select reservation_id from dong)
    returning id, user_id, spot_number
  )
  insert into public.parking_notifications(user_id,notification_type,title,body,data,email_to)
  select h.user_id, 'RESERVATION_EXPIRED', 'Đặt chỗ đã bị hủy',
         'Bạn đã CHECK-IN nhưng không vào ô đỗ đúng hạn.',
         jsonb_build_object('reservation_id',h.id,'spot_number',h.spot_number), u.email
    from huy h join auth.users u on u.id = h.user_id;

  -- 2. Chưa CHECK-IN
  with huy as (
    update public.reservations set status = 'expired'
     where status in ('reserved','overtime')
       and checked_in_at is null
       and spot_number in (1,2)
       and greatest(expected_arrival_at, reserved_at) + interval '30 seconds' <= now()
    returning id, user_id, spot_number
  )
  insert into public.parking_notifications(user_id,notification_type,title,body,data,email_to)
  select h.user_id, 'RESERVATION_EXPIRED', 'Đặt chỗ đã bị hủy',
         'Bạn chưa CHECK-IN đúng hạn.',
         jsonb_build_object('reservation_id',h.id,'spot_number',h.spot_number), u.email
    from huy h join auth.users u on u.id = h.user_id;

  perform public.parking_time_maintenance();
end $$;
revoke all on function public.parking_cancel_no_show() from public,anon,authenticated;

select cron.schedule('huy-khong-checkin', '5 seconds', 'select public.parking_cancel_no_show()');
