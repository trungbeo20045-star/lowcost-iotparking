# Smart Parking (ESP8266 + Supabase)

## Cấu trúc
- `web/` giao diện web (Netlify)
- `supabase/migrations/` SQL, chạy theo số thứ tự
- `supabase/functions/parking-api/` backend (Edge Function)
- `supabase/tools/` script demo, chạy tay khi cần
- `firmware/board1_sensor_led/` 2 cảm biến và LED
- `firmware/board2_gate_oled/` WiFi, cổng barie, OLED

## Cài đặt
1. Tạo project Supabase **mới**. Trong SQL Editor, chạy lần lượt `001` đến `007`. Không chạy lại trên database đang có dữ liệu.
2. Đặt secrets theo `.env.example`, rồi deploy:
   `supabase functions deploy parking-api --no-verify-jwt --project-ref <ref>`
3. Trong `web/index.html` điền `SB_URL`, `SB_KEY` (anon key), rồi đưa thư mục `web` lên Netlify.
4. Board 2: chép `secrets.example.h` thành `secrets.h` và điền giá trị.
5. Arduino IDE: cài gói ESP8266 và thư viện ArduinoJson, Adafruit GFX, Adafruit SSD1306. Nạp 2 board.
6. (Demo) chạy `tools/create_demo_admin.sql`, `tools/create_demo_users.sql`. Mật khẩu là `123`.

## Chân Board 1
TRIG D1; ECHO D2, D5; LED xanh D6, D0; LED đỏ D7, D8; UART 9600.
ECHO của HY-SRF05 là 5 V, cần cầu phân áp trước khi vào ESP8266.

## Lưu ý
- `007` đang tự huỷ sau 30 giây (để test).
- Quét QR tại ô quá 10 phút sau CHECK-IN sẽ bị từ chối (`parking_confirm_location`).
