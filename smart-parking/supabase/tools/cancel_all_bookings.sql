-- CHỈ DÙNG CHO DEMO. Không chạy trên hệ thống thật.
-- HIKARI PARKING: HỦY TOÀN BỘ LƯỢT ĐẶT CHỖ ĐANG CÒN HIỆU LỰC Ở A1/A2
-- Chạy 1 lần trong Supabase SQL Editor.
-- A1 = spot_number 1, A2 = spot_number 2.
-- Không xóa lịch sử completed/cancelled và không xóa giao dịch thanh toán.
-- Không ép cảm biến thành EMPTY; nếu có xe/phiên gửi xe thực tế thì vẫn giữ IN_USE.

begin;

-- 1) Hủy mọi lượt giữ chỗ chưa thanh toán còn hiệu lực của tất cả tài khoản.
update public.parking_booking_holds
set status = 'CANCELLED'
where spot_number in (1, 2)
  and status = 'PENDING';

-- 2) Hủy mọi reservation đang hoạt động (đã thanh toán/xác nhận) ở A1/A2,
--    không phân biệt user_id.
update public.reservations
set status = 'cancelled',
    cancelled_at = coalesce(cancelled_at, now())
where spot_number in (1, 2)
  and status in ('reserved', 'overtime');

-- 3) Đồng bộ trạng thái logic của A1/A2 sau khi hủy.
--    Không ghi đè physical_status vì đây là dữ liệu do cảm biến quyết định.
--    Phiên gửi xe đang hoạt động hoặc cảm biến OCCUPIED vẫn phải giữ IN_USE.
update public.parking_spots s
set logical_status = case
  when exists (
    select 1
    from public.parking_sessions ps
    where ps.spot_number = s.spot_number
      and ps.status in ('CHECKED_IN', 'LOCATION_CONFIRMED', 'ENTRY_NOT_CONFIRMED')
  ) then 'IN_USE'
  when s.physical_status = 'OCCUPIED' then 'IN_USE'
  else 'FREE'
end
where s.spot_number in (1, 2);

commit;

-- Kiểm tra kết quả: không còn reservation active hoặc hold PENDING ở A1/A2.
select 'reservations_active' as item, count(*) as remaining
from public.reservations
where spot_number in (1, 2) and status in ('reserved', 'overtime')
union all
select 'booking_holds_pending', count(*)
from public.parking_booking_holds
where spot_number in (1, 2) and status = 'PENDING';

-- Trạng thái hiện tại của A1/A2.
select spot_number, physical_status, logical_status
from public.parking_spots
where spot_number in (1, 2)
order by spot_number;
