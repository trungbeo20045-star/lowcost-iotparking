-- CHỈ DÙNG CHO DEMO. Không chạy trên hệ thống thật.
-- Đóng phiên và mọi lịch đang hiệu lực của ô 1.
begin;

with ended as (
  update public.parking_sessions
     set status = 'COMPLETED', checkout_at = now(), checkout_note = 'MANUAL_RESET'
   where spot_number = 1
     and status in ('CHECKED_IN','LOCATION_CONFIRMED','ENTRY_NOT_CONFIRMED')
  returning reservation_id
)
update public.reservations
   set status = 'completed', completed_at = now()
 where id in (select reservation_id from ended)
    or (spot_number = 1 and status in ('reserved','overtime'));

update public.parking_spots
   set logical_status = 'FREE'
 where spot_number = 1;

commit;

select spot_number, physical_status, logical_status
  from public.parking_spots
 where spot_number in (1,2)
 order by spot_number;
