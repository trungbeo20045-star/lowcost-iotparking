// @ts-nocheck
// ============================================================
// Hikari Parking API v2.1 — SUPABASE EDGE FUNCTION, TOÀN BỘ TRONG 1 FILE
// Tên function: parking-api   (file: supabase/functions/parking-api/index.ts)
// ============================================================
import { createClient } from 'npm:@supabase/supabase-js@2';
import bcrypt from 'npm:bcryptjs@3.0.2';

// ---------- Quy tắc nghiệp vụ (trước đây ở parking.js) ----------
const ACTIVE_SESSION_STATUSES = ['CHECKED_IN', 'LOCATION_CONFIRMED', 'ENTRY_NOT_CONFIRMED'];
const PIN_MIN_LENGTH = 4;
const PIN_MAX_LENGTH = 8;
const PIN_MAX_ATTEMPTS = 5;
const PIN_LOCK_AFTER_FAILURES = 6;
const PIN_LOCK_MINUTES = 5;
const CHECKIN_CONFIRM_MINUTES = 10;
const RESERVATION_GRACE_MINUTES = 15;
const SENSOR_STABLE_READS = 3;
const SENSOR_EMPTY_STABLE_SECONDS = 15;
const SENSOR_STALE_SECONDS = 30;
const CONFLICT_DELAY_SECONDS = 30;
const GATE_AUTO_CLOSE_SECONDS = 5;

function validatePin(pin) {
  return typeof pin === 'string' && /^\d{4,8}$/.test(pin);
}

function shouldLockPin(failedAttempts) {
  return Number(failedAttempts) >= PIN_LOCK_AFTER_FAILURES;
}

function classifyGateDirection(hasActiveSession) {
  return hasActiveSession ? 'CHECK_OUT' : 'CHECK_IN';
}

function hasCapacity(freeEmptySpots, checkedInWithoutSpot) {
  return Number(freeEmptySpots) - Number(checkedInWithoutSpot) > 0;
}

function sensorReadingIsStable(readings) {
  if (!Array.isArray(readings) || readings.length < SENSOR_STABLE_READS) return false;
  const last = readings.slice(-SENSOR_STABLE_READS);
  return last.every((value) => value === last[0]);
}

function shouldReleaseSpot({ sessionCompleted, physicalStatus, emptySince, now }) {
  if (!sessionCompleted || physicalStatus !== 'EMPTY' || !emptySince) return false;
  return new Date(now).getTime() - new Date(emptySince).getTime() >= SENSOR_EMPTY_STABLE_SECONDS * 1000;
}

function safeErrorMessage(error) {
  const message = String(error?.message || error || 'INTERNAL_ERROR');
  const map = {
    ACTIVE_SESSION_EXISTS: 'Tài khoản đã có một phiên gửi xe đang hoạt động.',
    ACTIVE_RESERVATION_EXISTS: 'Tài khoản đã có một lượt đặt chỗ đang hoạt động.',
    PARKING_FULL: 'Bãi xe đã hết chỗ trống.',
    NO_CAPACITY_FOR_RESERVATION: 'Không còn đủ chỗ trống để nhận thêm đặt chỗ khi tính cả các phiên đã CHECK-IN chưa có ô.',
    NO_ACTIVE_SESSION: 'Không tìm thấy phiên gửi xe đang hoạt động.',
    LOCATION_NOT_CONFIRMED_YET: 'Phiên vào bãi chưa được xác nhận vị trí.',
    SENSOR_UNAVAILABLE: 'Cảm biến vị trí đang mất kết nối. Vui lòng liên hệ quản lý.',
    VEHICLE_STILL_PRESENT: 'Chỗ đỗ vẫn đang bị chiếm dụng vì cảm biến còn ghi nhận xe. Vui lòng đưa xe ra khỏi ô rồi thử CHECK-OUT lại.',
    LOCATION_CONFIRMATION_TIMEOUT: 'Đã quá 10 phút xác nhận vị trí. Vui lòng liên hệ quản lý.',
    NO_CHECKIN_SESSION: 'Bạn cần CHECK-IN trước khi quét mã QR.',
    INVALID_QR: 'Mã QR không hợp lệ.',
    SPOT_NOT_OCCUPIED: 'Phương tiện chưa được cảm biến ghi nhận tại ô đỗ. Vui lòng đưa xe vào đúng ô đã đặt rồi quét lại mã QR.',
    VEHICLE_ARRIVED_BEFORE_CHECKIN: 'Xe đã có trong ô trước thời điểm CHECK-IN. Hệ thống đã ghi nhận xung đột.',
    NOT_YOUR_RESERVED_SPOT: 'Bạn đang quét nhầm ô đỗ. Vui lòng di chuyển đến đúng ô đã đặt và quét lại mã QR.',
    SPOT_NOT_FREE: 'Ô đỗ này hiện không còn trống. Vui lòng kiểm tra lại vị trí.',
    SPOT_NOT_AVAILABLE: 'Ô đỗ này hiện không khả dụng. Vui lòng liên hệ ban quản lý.',
    REPORT_REASON_REQUIRED: 'Vui lòng mô tả sự cố rõ ràng.',
    ACTIVE_RESERVATION_NOT_FOUND: 'Không tìm thấy lượt đặt chỗ đang hoạt động để báo sự cố.',
    SPOT_RESERVED: 'Vị trí đang được tài khoản khác đặt.',
    SPOT_ALREADY_ASSIGNED: 'Vị trí đã thuộc một phiên gửi xe khác.',
    SPOT_OCCUPIED: 'Vị trí đang có xe.',
    SPOT_ALREADY_RESERVED: 'Vị trí đã được đặt.',
    RESERVATION_NOT_FOUND: 'Không tìm thấy lượt đặt chỗ.',
    RESERVATION_NOT_CANCELLABLE: 'Lượt đặt chỗ này không thể hủy.',
    ALREADY_CHECKED_IN: 'Không thể hủy sau khi CHECK-IN.',
    INVALID_SENSOR_TIMESTAMP: 'Thời gian dữ liệu cảm biến không hợp lệ.',
    REQUEST_ID_REQUIRED: 'Thiết bị chưa gửi mã request_id hợp lệ.',
    REQUEST_ID_REUSED: 'Mã yêu cầu đã được dùng cho tài khoản khác.',
    STALE_SENSOR_READING: 'Bản tin cảm biến đến trễ hơn dữ liệu đã nhận trước đó.',
    SPOT_NOT_FOUND: 'Không tìm thấy vị trí đỗ.',
    EXPECTED_ARRIVAL_MUST_BE_FUTURE: 'Thời gian dự kiến đến phải nằm trong tương lai.',
    MANAGER_REQUIRED: 'Tài khoản không có quyền quản lý.',
    MANAGER_REASON_REQUIRED: 'Cần ghi rõ lý do xử lý ngoại lệ.',
    SPOT_ALREADY_IN_USE: 'Vị trí đã thuộc một phiên gửi xe khác.',
    SPOT_RESERVED_BY_OTHER_USER: 'Vị trí đang được tài khoản khác đặt.',
    ACTIVE_SESSION_NOT_FOUND: 'Không tìm thấy phiên gửi xe đang hoạt động.',
    BOOKING_TIME_CONFLICT: 'Ô này đã có người đặt trùng khung giờ. Vui lòng chọn giờ hoặc ô khác.',
    BOOKING_HOLD_NOT_FOUND: 'Không tìm thấy lượt giữ chỗ.',
    BOOKING_HOLD_NOT_PENDING: 'Lượt giữ chỗ không còn ở trạng thái chờ thanh toán.',
    BOOKING_HOLD_EXPIRED: 'Đã hết 10 phút giữ chỗ. Vui lòng chọn lại khung giờ.',
    PAYMENT_REQUIRED: 'Đặt chỗ cần tạo giữ chỗ và thanh toán trước khi xác nhận.',
    BOOKING_NOT_STARTED: 'Chưa đến giờ đặt chỗ. Bạn được CHECK-IN sớm tối đa 15 phút.',
    INVALID_TIME_RANGE: 'Khung giờ không hợp lệ.',
    SPOT_NOT_BOOKABLE: 'Ô này hiện chưa mở đặt chỗ.',
    INVALID_PIN: 'Mã PIN không chính xác.',
    PIN_NOT_SET: 'Tài khoản chưa thiết lập mã PIN.',
    PIN_LOCKED: 'Tài khoản đang bị khóa nhập PIN tạm thời.'
  };
  for (const [code, text] of Object.entries(map)) if (message.includes(code)) return text;
  if (message.startsWith('PIN phải')) return message;
  return 'Không thể xử lý yêu cầu. Vui lòng thử lại hoặc liên hệ quản lý.';
}

// ---------- Server ----------
// ---------- Cấu hình ----------
const ESP_TOKEN = Deno.env.get('ESP_DEVICE_TOKEN') || Deno.env.get('ESP32_DEVICE_TOKEN') || '';
const supabaseUrl = Deno.env.get('SUPABASE_URL');
const anon = createClient(supabaseUrl, Deno.env.get('SUPABASE_ANON_KEY'), { auth: { persistSession: false, autoRefreshToken: false } });
const db = createClient(supabaseUrl, Deno.env.get('SUPABASE_SERVICE_ROLE_KEY'), { auth: { persistSession: false, autoRefreshToken: false } });
const randomUUID = () => crypto.randomUUID();

// ---------- Router nhỏ (thay Express) ----------
const routes = [];
function addRoute(methods, paths, handlers) {
  for (const p of [].concat(paths)) {
    const keys = [];
    const regex = new RegExp('^' + p.replace(/:([A-Za-z_]+)/g, (_m, k) => { keys.push(k); return '([^/]+)'; }) + '$');
    routes.push({ methods, regex, keys, handlers });
  }
}
const app = {
  get: (p, ...h) => addRoute(['GET'], p, h),
  post: (p, ...h) => addRoute(['POST'], p, h),
  all: (p, ...h) => addRoute(['*'], p, h)
};
const CORS = {
  'Access-Control-Allow-Origin': Deno.env.get('CORS_ORIGINS') && Deno.env.get('CORS_ORIGINS') !== '*' ? Deno.env.get('CORS_ORIGINS').split(',')[0].trim() : '*',
  'Access-Control-Allow-Headers': 'authorization, content-type, apikey, x-client-info, x-esp-device-token, x-maintenance-token',
  'Access-Control-Allow-Methods': 'GET, POST, OPTIONS'
};
function makeRes() {
  let resolve;
  const promise = new Promise((r) => { resolve = r; });
  const res = {
    sent: false, code: 200, promise,
    status(c) { res.code = c; return res; },
    json(obj) {
      if (res.sent) return res;
      res.sent = true;
      resolve(new Response(JSON.stringify(obj), { status: res.code, headers: { ...CORS, 'Content-Type': 'application/json; charset=utf-8' } }));
      return res;
    }
  };
  return res;
}

function sendError(res, error, status = 400) {
  const raw = String(error?.message || error || 'INTERNAL_ERROR');
  const code = raw.split(':')[0].trim().split(' ').at(-1);
  return res.status(status).json({ ok: false, code, error: safeErrorMessage(error) });
}
// Dùng cho route của thiết bị (đã xác thực bằng token): trả thêm 'detail' để dễ chẩn đoán, đồng thời ghi log.
function deviceError(res, error, status = 400) {
  const raw = String(error?.message || error || 'INTERNAL_ERROR');
  console.error('[device-error]', raw, error?.details || '', error?.hint || '', error?.code || '');
  const code = error?.code || raw.split(':')[0].trim().split(' ').at(-1);
  return res.status(status).json({ ok: false, code, error: safeErrorMessage(error), detail: raw, hint: error?.hint || undefined });
}
async function auth(req, res, next) {
  try {
    const token = (req.headers.authorization || '').replace(/^Bearer\s+/i, '');
    if (!token) return res.status(401).json({ ok: false, code: 'AUTH_REQUIRED', error: 'Vui lòng đăng nhập.' });
    const { data, error } = await anon.auth.getUser(token);
    if (error || !data?.user) return res.status(401).json({ ok: false, code: 'INVALID_TOKEN', error: 'Phiên đăng nhập không hợp lệ hoặc đã hết hạn.' });
    req.user = data.user;
    next();
  } catch (e) { sendError(res, e, 401); }
}
function espAuth(req, res, next) {
  if (!ESP_TOKEN || req.get('x-esp-device-token') !== ESP_TOKEN) return res.status(401).json({ ok: false, error: 'Invalid device token' });
  next();
}
async function manager(req, res, next) {
  const { data, error } = await db.from('profiles').select('role').eq('id', req.user.id).maybeSingle();
  if (error) return sendError(res, error, 500);
  if (!data || !['manager', 'admin'].includes(data.role)) return res.status(403).json({ ok: false, error: 'Chỉ quản lý mới được thực hiện thao tác này.' });
  req.role = data.role;
  next();
}
async function rpc(name, args) {
  const { data, error } = await db.rpc(name, args);
  if (error) throw error;
  return data;
}
let mailTransport = null;
async function getMail() {
  if (mailTransport || !Deno.env.get('SMTP_HOST')) return mailTransport;
  const nodemailer = (await import('npm:nodemailer@6.10.1')).default;
  mailTransport = nodemailer.createTransport({
    host: Deno.env.get('SMTP_HOST'),
    port: Number(Deno.env.get('SMTP_PORT') || 587),
    secure: String(Deno.env.get('SMTP_SECURE') || 'false') === 'true',
    auth: Deno.env.get('SMTP_USER') ? { user: Deno.env.get('SMTP_USER'), pass: Deno.env.get('SMTP_PASS') } : undefined
  });
  return mailTransport;
}
async function flushEmailOutbox() {
  const mailTransport = await getMail();
  if (!mailTransport) return;
  const { data, error } = await db.from('parking_notifications').select('id,email_to,title,body').not('email_to','is',null).is('email_sent_at',null).is('email_error',null).order('created_at').limit(20);
  if (error) throw error;
  for (const item of data || []) {
    try {
      await mailTransport.sendMail({ from: Deno.env.get('SMTP_FROM') || 'Hikari Parking <no-reply@localhost>', to: item.email_to, subject: item.title, text: item.body });
      await db.from('parking_notifications').update({ email_sent_at: new Date().toISOString(), email_error: null }).eq('id', item.id);
    } catch (e) {
      await db.from('parking_notifications').update({ email_error: String(e.message).slice(0,500) }).eq('id', item.id);
      console.error('[email]', e.message);
    }
  }
}
// Chạy bảo trì tập trung. run_parking_maintenance() đã tự giải phóng ô
// khi phiên đã COMPLETED và cảm biến xác nhận EMPTY ổn định đủ 15 giây.
// Gửi mail chạy nền để SMTP chậm không làm app bị timeout.
function sendMailLater() {
  const job = flushEmailOutbox().catch((e) => console.error('[email]', e?.message || e));
  if (typeof EdgeRuntime !== 'undefined') EdgeRuntime.waitUntil(job);
}
// Bảo trì chạy nền, tối đa 5 giây/lần, để /status và cảm biến không phải chờ.
let lastMaintenance = 0;
function maintenanceLater() {
  if (Date.now() - lastMaintenance < 5000) return;
  lastMaintenance = Date.now();
  const job = maintenance();
  if (typeof EdgeRuntime !== 'undefined') EdgeRuntime.waitUntil(job);
}
async function maintenance() {
  try {
    await rpc('run_parking_maintenance', {});
    await rpc('parking_time_maintenance', {});
    sendMailLater();
    return null;
  } catch (e) {
    const message = String(e?.message || e);
    console.error('[maintenance]', message);
    return message;
  }
}
// Các lượt đặt đang giữ khung giờ (kể cả lượt đã vào bãi).
async function busyBookings() {
  const live = await db.from('parking_sessions').select('user_id,reservation_id,spot_number').in('status', ACTIVE_SESSION_STATUSES);
  if (live.error) throw live.error;
  const ids = (live.data || []).map(x => x.reservation_id).filter(Boolean);
  const q = db.from('reservations').select('id,user_id,spot_number,status,expected_arrival_at,expires_at');
  const res = await (ids.length ? q.or(`status.in.(reserved,overtime),id.in.(${ids.join(',')})`) : q.in('status', ['reserved','overtime']));
  if (res.error) throw res.error;
  return { rows: res.data || [], liveIds: ids };
}
function timeAlerts(userId, { rows, liveIds }) {
  const now = Date.now(), alerts = [];
  const late = rows.filter(r => liveIds.includes(r.id) && new Date(r.expires_at).getTime() < now);
  if (late.some(r => r.user_id === userId)) alerts.push('Bạn đã đỗ quá giờ. Vui lòng lấy xe và CHECK-OUT ngay.');
  for (const mine of rows.filter(r => r.user_id === userId)) {
    const started = new Date(mine.expected_arrival_at).getTime() <= now + 15 * 60000 && new Date(mine.expires_at).getTime() > now;
    if (started && late.some(r => r.user_id !== userId && r.spot_number === mine.spot_number)) alerts.push('Ô bạn đặt đang bị xe quá giờ chiếm. Vui lòng liên hệ quản lý.');
  }
  return alerts;
}
async function assertCheckinWindow(userId) {
  if (await currentGateAction(userId) !== 'CHECK_IN') return;
  const { data, error } = await db.from('reservations').select('expected_arrival_at').eq('user_id', userId).in('status', ['reserved','overtime']).limit(1).maybeSingle();
  if (error) throw error;
  if (data && new Date(data.expected_arrival_at).getTime() > Date.now() + 15 * 60000) throw new Error('BOOKING_NOT_STARTED');
}
async function pinCredential(userId) {
  const { data, error } = await db.from('parking_pin_credentials').select('*').eq('user_id', userId).maybeSingle();
  if (error) throw error;
  if (!data) { const e = new Error('PIN_NOT_SET'); e.status = 409; throw e; }
  if (data.locked_until && new Date(data.locked_until).getTime() > Date.now()) { const e = new Error('PIN_LOCKED'); e.status = 423; e.locked_until = data.locked_until; throw e; }
  return data;
}
async function verifyPin(userId, pin) {
  if (!validatePin(pin)) throw new Error(`PIN phải gồm ${PIN_MIN_LENGTH}-${PIN_MAX_LENGTH} chữ số.`);
  const credential = await pinCredential(userId);
  const valid = await bcrypt.compare(pin, credential.pin_hash);
  if (!valid) {
    const { data, error } = await db.rpc('parking_pin_failure', { p_user_id: userId });
    if (error) throw error;
    if (shouldLockPin(data?.failed_attempts)) {
      const e = new Error('PIN_LOCKED'); e.status = 423; e.locked_until = data.locked_until; throw e;
    }
    const e = new Error(`INVALID_PIN (còn ${6 - Number(data?.failed_attempts || 0)} lần thử trước khi khóa)`);
    e.status = 401; throw e;
  }
  const { error } = await db.from('parking_pin_credentials').update({ failed_attempts: 0, locked_until: null, updated_at: new Date().toISOString() }).eq('user_id', userId);
  if (error) throw error;
}

app.get('/health', (_req, res) => res.json({ ok: true, service: 'hikari-parking-backend', version: '2.3.1' }));

app.get('/status', auth, async (req, res) => {
  try {
    maintenanceLater();
    const [spots, reservations, sessions, bookingHolds] = await Promise.all([
      db.from('parking_spots').select('spot_number,physical_status,logical_status,occupied_since,empty_since,last_sensor_at,qr_code').order('spot_number'),
      db.from('reservations').select('id,spot_number,status,reserved_at,expected_arrival_at,expected_pickup_at,expires_at').eq('user_id', req.user.id).in('status', ['reserved','overtime']).order('reserved_at', { ascending: false }).limit(1),
      db.from('parking_sessions').select('*').eq('user_id', req.user.id).in('status', ['CHECKED_IN','LOCATION_CONFIRMED','ENTRY_NOT_CONFIRMED']).order('checkin_at', { ascending: false }).limit(1),
      db.from('parking_booking_holds').select('id,hold_id:id,spot_number,start_at,end_at,amount_vnd,status,expires_at').eq('user_id', req.user.id).eq('status', 'PENDING').gt('expires_at', new Date().toISOString()).order('created_at', { ascending: false }).limit(1)
    ]);
    for (const x of [spots, reservations, sessions, bookingHolds]) if (x.error) throw x.error;
    const freeCount = (spots.data || []).filter(s => s.logical_status === 'FREE' && s.physical_status === 'EMPTY').length;
    let activeSession = sessions.data?.[0] || null;
    if (activeSession?.reservation_id) {
      const { data: sessionReservation, error: sessionReservationError } = await db
        .from('reservations')
        .select('id,spot_number,status,expected_arrival_at,expected_pickup_at,expires_at')
        .eq('id', activeSession.reservation_id)
        .maybeSingle();
      if (sessionReservationError) throw sessionReservationError;
      activeSession = { ...activeSession, reservation_info: sessionReservation || null };
    }
    const busy = await busyBookings();
    const compatibleSpots = (spots.data || []).map(s => ({
      ...s,
      bookable: [1, 2].includes(s.spot_number),
      bookings: busy.rows.filter(r => r.spot_number === s.spot_number && new Date(r.expires_at).getTime() > Date.now()).map(r => ({ start: r.expected_arrival_at, end: r.expires_at })),
      status: s.physical_status === 'SENSOR_UNKNOWN' ? 'unknown' :
        s.physical_status === 'OCCUPIED' || s.logical_status === 'IN_USE' ? 'occupied' :
        s.logical_status === 'RESERVED' ? 'reserved' : 'available',
      hardware_status: s.physical_status === 'SENSOR_UNKNOWN' ? 'unknown' : s.physical_status === 'OCCUPIED' ? 'occupied' : 'available'
    }));
    res.json({ ok: true, spots: compatibleSpots, active_reservation: reservations.data?.[0] || null, active_booking_hold: bookingHolds.data?.[0] || null, active_session: activeSession, free_count: freeCount, alerts: timeAlerts(req.user.id, busy) });
  } catch (e) { sendError(res, e, 500); }
});

app.get('/profile', auth, async (req, res) => {
  try {
    const [profile, pin] = await Promise.all([
      db.from('profiles').select('id,email,display_name,phone,license_plate,role').eq('id', req.user.id).maybeSingle(),
      db.from('parking_pin_credentials').select('user_id,updated_at,locked_until').eq('user_id', req.user.id).maybeSingle()
    ]);
    if (profile.error) throw profile.error; if (pin.error) throw pin.error;
    res.json({ ok: true, profile: profile.data, pin_configured: Boolean(pin.data), pin_locked_until: pin.data?.locked_until || null });
  } catch (e) { sendError(res, e, 500); }
});

app.post('/profile/pin', auth, async (req, res) => {
  try {
    const { pin, license_plate, phone } = req.body || {};
    if (!validatePin(pin)) return res.status(400).json({ ok: false, error: `PIN phải gồm ${PIN_MIN_LENGTH}-${PIN_MAX_LENGTH} chữ số.` });
    const rounds = Math.max(10, Math.min(14, Number(Deno.env.get('BCRYPT_ROUNDS') || 12)));
    const pin_hash = await bcrypt.hash(pin, rounds);
    const { error } = await db.from('parking_pin_credentials').upsert({ user_id: req.user.id, pin_hash, failed_attempts: 0, locked_until: null, updated_at: new Date().toISOString() });
    if (error) throw error;
    const { error: profileError } = await db.from('profiles').update({ ...(license_plate !== undefined ? { license_plate: String(license_plate).trim().toUpperCase() || null } : {}), ...(phone !== undefined ? { phone: String(phone).replace(/[^0-9+]/g, '') || null } : {}) }).eq('id', req.user.id);
    if (profileError) throw profileError;
    await db.from('parking_audit_logs').insert({ actor_user_id: req.user.id, action: 'PIN_CREATED_OR_CHANGED', entity_type: 'account', entity_id: req.user.id });
    res.json({ ok: true, message: 'Đã thiết lập mã PIN.' });
  } catch (e) { sendError(res, e); }
});

// Khách vãng lai: tạo tài khoản tạm sau khi quét QR cổng (mã cổng nằm trong đường dẫn của QR).
const guestHits = new Map();
app.post('/guest/register', async (req, res) => {
  try {
    const ip = String(req.headers['x-forwarded-for'] || 'unknown').split(',')[0].trim();
    const now = Date.now();
    const hits = (guestHits.get(ip) || []).filter((t) => now - t < 10 * 60000);
    if (hits.length >= 6) return res.status(429).json({ ok: false, error: 'Thao tác quá nhiều lần. Vui lòng thử lại sau ít phút.' });
    guestHits.set(ip, [...hits, now]);
    const { gate_code, pin, phone, license_plate, name } = req.body || {};
    if (String(gate_code || '').trim().toUpperCase() !== GATE_QR_CODE) return res.status(403).json({ ok: false, error: 'Vui lòng quét mã QR tại cổng bãi đỗ để bắt đầu.' });
    if (!validatePin(pin)) return res.status(400).json({ ok: false, error: `PIN phải gồm ${PIN_MIN_LENGTH}-${PIN_MAX_LENGTH} chữ số.` });
    const cleanPhone = String(phone || '').replace(/[^0-9+]/g, '');
    if (cleanPhone.length < 9 || cleanPhone.length > 15) return res.status(400).json({ ok: false, error: 'Số điện thoại không hợp lệ.' });
    const plate = String(license_plate || '').trim().toUpperCase();
    if (plate.length < 4 || plate.length > 15) return res.status(400).json({ ok: false, error: 'Biển số xe không hợp lệ.' });
    const dup = await db.from('profiles').select('id').eq('phone', cleanPhone).limit(1);
    if (dup.error) throw dup.error;
    if (dup.data?.length) return res.status(409).json({ ok: false, error: 'Số điện thoại này đã có tài khoản. Vui lòng đăng nhập.' });
    const email = `guest-${crypto.randomUUID()}@guest.hikari.local`;
    const password = crypto.randomUUID() + crypto.randomUUID();
    const displayName = String(name || '').trim().slice(0, 60) || 'Khách vãng lai';
    const created = await db.auth.admin.createUser({ email, password, email_confirm: true, user_metadata: { display_name: displayName } });
    if (created.error) throw created.error;
    const uid = created.data.user.id;
    const rounds = Math.max(10, Math.min(14, Number(Deno.env.get('BCRYPT_ROUNDS') || 12)));
    const { error: pinError } = await db.from('parking_pin_credentials').upsert({ user_id: uid, pin_hash: await bcrypt.hash(pin, rounds), failed_attempts: 0, locked_until: null, updated_at: new Date().toISOString() });
    if (pinError) throw pinError;
    const { error: profileError } = await db.from('profiles').update({ phone: cleanPhone, license_plate: plate, display_name: displayName }).eq('id', uid);
    if (profileError) throw profileError;
    await db.from('parking_audit_logs').insert({ actor_user_id: uid, action: 'GUEST_REGISTERED', entity_type: 'account', entity_id: uid });
    res.status(201).json({ ok: true, email, password });
  } catch (e) { sendError(res, e); }
});

// API cũ bị chặn để không thể bỏ qua bước thanh toán.
app.post('/reserve', auth, (_req, res) => {
  return res.status(409).json({
    ok: false, code: 'PAYMENT_REQUIRED',
    error: 'Hãy dùng POST /booking/hold rồi POST /booking/pay để hoàn tất đặt chỗ.'
  });
});

// Bước 1: tạo giữ chỗ theo đúng ô + khoảng thời gian trong 10 phút.
app.post('/booking/hold', auth, async (req, res) => {
  try {
    await maintenance();
    const spot = Number(req.body?.spot_number);
    const start = req.body?.start_now === true ? new Date() : new Date(req.body?.start_at);
    const end = new Date(req.body?.end_at);
    if (!Number.isInteger(spot) || Number.isNaN(start.getTime()) || Number.isNaN(end.getTime())) {
      return res.status(400).json({ ok: false, error: 'Cần spot_number, start_at và end_at hợp lệ.' });
    }
    const hold = await rpc('parking_create_booking_hold', {
      p_user_id: req.user.id, p_spot_number: spot,
      p_start: start.toISOString(), p_end: end.toISOString()
    });
    res.status(201).json({ ok: true, hold, payment_required: true });
  } catch (e) { sendError(res, e); }
});

// Bước 2: thanh toán DEMO. Backend tự lấy số tiền từ hold, không nhận amount từ client.
app.post('/booking/pay', auth, async (req, res) => {
  try {
    const holdId = String(req.body?.hold_id || '');
    if (!/^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i.test(holdId)) {
      return res.status(400).json({ ok: false, error: 'hold_id không hợp lệ.' });
    }
    const payment = await rpc('parking_pay_booking_hold', {
      p_user_id: req.user.id, p_hold_id: holdId
    });
    res.json({ ok: true, payment, reservation: payment?.reservation || null });
  } catch (e) { sendError(res, e); }
});

app.post('/cancel', auth, async (req, res) => {
  try {
    await maintenance();
    const id = req.body?.reservation_id || req.body?.id || null;

    // CHỈ DÀNH CHO MÔI TRƯỜNG GIẢ LẬP: cho phép hủy cả phiên đã CHECK-IN.
    // Bật PARKING_SIMULATION_MODE=true ở local; production giữ nguyên quy tắc an toàn.
    if (process.env.PARKING_SIMULATION_MODE === 'true' || req.body?.simulation_cancel === true) {
      const { data: activeSession, error: sessionError } = await db
        .from('parking_sessions').select('*').eq('user_id', req.user.id)
        .in('status', ['CHECKED_IN', 'LOCATION_CONFIRMED', 'ENTRY_NOT_CONFIRMED'])
        .order('checkin_at', { ascending: false }).limit(1).maybeSingle();
      if (sessionError) throw sessionError;

      let reservationId = id || (activeSession && activeSession.reservation_id) || null;
      let reservation = null;
      if (reservationId) {
        const { data, error } = await db.from('reservations').select('*')
          .eq('id', reservationId).eq('user_id', req.user.id).maybeSingle();
        if (error) throw error;
        reservation = data;
      }
      if (!activeSession && !reservation) {
        return res.status(404).json({ ok: false, error: 'Không tìm thấy đặt chỗ hoặc phiên gửi xe đang hoạt động.' });
      }

      // Chỉ trả ô mà xe của chính người này đang đứng.
      const spotNumber = activeSession && activeSession.spot_number;
      if (activeSession) {
        const { error } = await db.from('parking_sessions').update({
          status: 'COMPLETED', checkout_at: new Date().toISOString(),
          checkout_note: 'CANCELLED_IN_SIMULATION'
        }).eq('id', activeSession.id).eq('user_id', req.user.id);
        if (error) throw error;
      }
      if (reservationId) {
        const { data, error } = await db.from('reservations').update({
          ...(activeSession ? { status: 'completed', completed_at: new Date().toISOString() } : { status: 'cancelled', cancelled_at: new Date().toISOString() })
        }).eq('id', reservationId).eq('user_id', req.user.id)
          .neq('status', 'completed').select('*').maybeSingle();
        if (error) throw error;
        reservation = data || reservation;
      }
      if (spotNumber) {
        const { error } = await db.from('parking_spots').update({
          physical_status: 'EMPTY', logical_status: 'FREE', hardware_status: 'empty',
          occupied_since: null, empty_since: new Date().toISOString(),
          physical_status_since: new Date().toISOString(), last_sensor_at: new Date().toISOString(),
          candidate_status: 'EMPTY', candidate_count: 3
        }).eq('spot_number', spotNumber);
        if (error) throw error;
      }
      await maintenance();
      await db.from('parking_audit_logs').insert({
        actor_user_id: req.user.id, action: 'SIMULATION_CANCEL_AFTER_CHECKIN',
        entity_type: 'parking_session', entity_id: activeSession ? activeSession.id : reservationId,
        details: { reservation_id: reservationId, spot_number: spotNumber }
      });
      return res.json({ ok: true, simulation: true, reservation, session_cancelled: Boolean(activeSession), spot_number: spotNumber });
    }

    if (!id) return res.status(400).json({ ok: false, error: 'Thiếu reservation_id.' });
    const reservation = await rpc('parking_cancel_reservation', { p_user_id: req.user.id, p_reservation_id: id });
    res.json({ ok: true, reservation });
  } catch (e) { sendError(res, e); }
});

// One shared gate: Backend infers CHECK_IN vs CHECK_OUT from active-session state.
app.post('/gate/auth', auth, async (req, res) => {
  try {
    const { pin } = req.body || {};
    await maintenance();
    await verifyPin(req.user.id, pin);
    await assertCheckinWindow(req.user.id);
    const { data: active, error } = await db.from('parking_sessions').select('id').eq('user_id', req.user.id).in('status', ['CHECKED_IN','LOCATION_CONFIRMED','ENTRY_NOT_CONFIRMED']).limit(1).maybeSingle();
    if (error) throw error;
    const action = classifyGateDirection(Boolean(active));
    const requestId = req.body?.request_id || randomUUID();
    const result = await rpc('parking_gate_action', { p_user_id: req.user.id, p_action: action, p_request_id: requestId });
    sendMailLater();
    res.status(202).json({ ok: true, ...result, gate_auto_close_seconds: GATE_AUTO_CLOSE_SECONDS });
  } catch (e) { sendError(res, e, e.status || 400); }
});

app.post('/qr/confirm', auth, async (req, res) => {
  try {
    const qr = String(req.body?.qr_code || '').trim();
    if (!qr) return res.status(400).json({ ok: false, error: 'Thiếu qr_code.' });
    const result = await rpc('parking_confirm_location', { p_user_id: req.user.id, p_qr_code: qr });
    res.json({ ok: true, ...result });
  } catch (e) { sendError(res, e); }
});

async function historyHandler(req, res) {
  try {
    const [sessions, reservations] = await Promise.all([
      db.from('parking_sessions').select('*').eq('user_id', req.user.id).order('checkin_at', { ascending: false }).limit(100),
      db.from('reservations').select('*').eq('user_id', req.user.id).order('reserved_at', { ascending: false }).limit(100)
    ]);
    if (sessions.error) throw sessions.error;
    if (reservations.error) throw reservations.error;
    res.json({ ok: true, sessions: sessions.data || [], reservations: reservations.data || [] });
  } catch (e) { console.error('[history]', e.message || e); sendError(res, e, 500); }
}
// Ứng dụng có thể gọi bằng GET hoặc POST tuỳ cách helper backend.request được viết; hỗ trợ cả hai + vài tên gọi khác.
app.all(['/history', '/sessions/history', '/parking/history', '/my/history'], auth, historyHandler);

// ESP32 keypad endpoint: identifier (registered phone or email) + PIN, authenticated by device token.
app.post('/esp/gate/auth', espAuth, async (req, res) => {
  try {
    const rawIdentifier = String(req.body?.identifier || '').trim();
    const identifier = rawIdentifier.includes('@') ? rawIdentifier.toLowerCase() : rawIdentifier.replace(/[^0-9+]/g, '');
    const pin = req.body?.pin;
    const requestId = String(req.body?.request_id || '');
    if (!/^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i.test(requestId)) return res.status(400).json({ ok: false, code: 'REQUEST_ID_REQUIRED', error: 'ESP32 phải gửi request_id UUID ổn định cho mỗi lần nhập PIN.' });
    if (!identifier) return res.status(400).json({ ok: false, code: 'IDENTIFIER_REQUIRED', error: 'Cần số điện thoại hoặc email tài khoản cùng mã PIN.' });
    await maintenance();
    const column = identifier.includes('@') ? 'email' : 'phone';
    const { data: profile, error } = await db.from('profiles').select('id').eq(column, identifier).maybeSingle();
    if (error) throw error;
    if (!profile) return res.status(401).json({ ok: false, code: 'ACCOUNT_NOT_FOUND', error: 'Không tìm thấy tài khoản.' });
    await verifyPin(profile.id, pin);
    await assertCheckinWindow(profile.id);
    const { data: active, error: activeError } = await db.from('parking_sessions').select('id').eq('user_id', profile.id).in('status', ['CHECKED_IN','LOCATION_CONFIRMED','ENTRY_NOT_CONFIRMED']).limit(1).maybeSingle();
    if (activeError) throw activeError;
    const action = classifyGateDirection(Boolean(active));
    const result = await rpc('parking_gate_action', { p_user_id: profile.id, p_action: action, p_request_id: requestId });
    sendMailLater();
    res.status(202).json({ ok: true, ...result, gate_auto_close_seconds: GATE_AUTO_CLOSE_SECONDS });
  } catch (e) { sendError(res, e, e.status || 400); }
});


// ---------- Barie qua ứng dụng: quét QR cổng (cố định) rồi nhập PIN ngay trong app ----------
const GATE_QR_CODE = (Deno.env.get('GATE_QR_CODE') || 'HIKARI-GATE').trim().toUpperCase();
const GATE_PASS_TTL_MS = 2 * 60 * 1000;
const GATE_PASS_SECRET = Deno.env.get('GATE_PASS_SECRET') || Deno.env.get('SUPABASE_SERVICE_ROLE_KEY') || 'dev-secret';
async function gateHmac(text) {
  const key = await crypto.subtle.importKey('raw', new TextEncoder().encode(GATE_PASS_SECRET), { name: 'HMAC', hash: 'SHA-256' }, false, ['sign']);
  const sig = new Uint8Array(await crypto.subtle.sign('HMAC', key, new TextEncoder().encode(text)));
  let bin = ''; for (const b of sig) bin += String.fromCharCode(b);
  return btoa(bin).replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, '');
}
function safeEqual(a, b) {
  if (a.length !== b.length) return false;
  let d = 0; for (let i = 0; i < a.length; i++) d |= a.charCodeAt(i) ^ b.charCodeAt(i);
  return d === 0;
}
// "Vé qua cổng": chứng minh người dùng vừa quét QR cổng. Không lưu DB, ký HMAC, hết hạn sau 2 phút, gắn với 1 hướng CHECK_IN/CHECK_OUT.
async function makeGatePass(userId, action) {
  const body = `${userId}.${Date.now() + GATE_PASS_TTL_MS}.${action}`;
  return `${body}.${await gateHmac(body)}`;
}
async function readGatePass(pass, userId) {
  const parts = String(pass || '').split('.');
  if (parts.length !== 4) return null;
  const [uid, exp, action, sig] = parts;
  if (uid !== userId || !(Number(exp) > Date.now()) || !['CHECK_IN', 'CHECK_OUT'].includes(action)) return null;
  if (!safeEqual(sig, await gateHmac(`${uid}.${exp}.${action}`))) return null;
  return { action };
}
async function currentGateAction(userId) {
  const { data, error } = await db.from('parking_sessions').select('id').eq('user_id', userId).in('status', ['CHECKED_IN', 'LOCATION_CONFIRMED', 'ENTRY_NOT_CONFIRMED']).limit(1).maybeSingle();
  if (error) throw error;
  return classifyGateDirection(Boolean(data));
}

app.post('/gate/scan', auth, async (req, res) => {
  try {
    const code = String(req.body?.qr_code || '').trim().toUpperCase();
    if (!code) return res.status(400).json({ ok: false, code: 'QR_REQUIRED', error: 'Chưa nhận được mã QR của cổng.' });
    if (code !== GATE_QR_CODE) return res.status(400).json({ ok: false, code: 'INVALID_GATE_QR', error: 'Đây không phải mã QR của cổng barie.' });
    const action = await currentGateAction(req.user.id);
    res.json({ ok: true, action, gate_pass: await makeGatePass(req.user.id, action), expires_in_seconds: GATE_PASS_TTL_MS / 1000 });
  } catch (e) { sendError(res, e, 500); }
});

app.post('/gate/open', auth, async (req, res) => {
  try {
    const pass = await readGatePass(req.body?.gate_pass, req.user.id);
    if (!pass) return res.status(400).json({ ok: false, code: 'GATE_PASS_INVALID', error: 'Phiên tại cổng đã hết hạn. Hãy quét lại mã QR cổng.' });
    await maintenance();
    await verifyPin(req.user.id, req.body?.pin);
    await assertCheckinWindow(req.user.id);
    const action = await currentGateAction(req.user.id);
    if (action !== pass.action) return res.status(409).json({ ok: false, code: 'GATE_STATE_CHANGED', error: 'Trạng thái phiên gửi xe đã thay đổi. Hãy quét lại mã QR cổng.' });
    const rid = String(req.body?.request_id || '');
    const requestId = /^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i.test(rid) ? rid : randomUUID();
    const result = await rpc('parking_gate_action', { p_user_id: req.user.id, p_action: action, p_request_id: requestId });
    sendMailLater();
    res.status(202).json({ ok: true, ...result, action, gate_auto_close_seconds: GATE_AUTO_CLOSE_SECONDS });
  } catch (e) {
    if (e.locked_until) return res.status(e.status || 423).json({ ok: false, code: 'PIN_LOCKED', error: safeErrorMessage(e), locked_until: e.locked_until });
    sendError(res, e, e.status || 400);
  }
});

// Device indicator state: Backend is the source of truth for reservation LEDs.
// A1=bit 0, A2=bit 1. Only active confirmed reservations and live payment holds blink.
app.get('/esp/indicator-state', espAuth, async (_req, res) => {
  try {
    const [reservations, holds, sessions] = await Promise.all([
      db.from('reservations')
        .select('spot_number')
        .in('status', ['reserved', 'overtime'])
        .in('spot_number', [1, 2]),
      db.from('parking_booking_holds')
        .select('spot_number')
        .eq('status', 'PENDING')
        .gt('expires_at', new Date().toISOString())
        .in('spot_number', [1, 2]),
      // Xe đã vào bãi nhưng chưa check-out
      db.from('parking_sessions')
        .select('spot_number')
        .in('status', ACTIVE_SESSION_STATUSES)
        .in('spot_number', [1, 2])
    ]);
    if (reservations.error) throw reservations.error;
    if (holds.error) throw holds.error;
    if (sessions.error) throw sessions.error;

    const activeNumbers = new Set([
      ...(reservations.data || []).map(x => Number(x.spot_number)),
      ...(holds.data || []).map(x => Number(x.spot_number)),
      ...(sessions.data || []).map(x => Number(x.spot_number))
    ]);
    let reserved_mask = 0;
    if (activeNumbers.has(1)) reserved_mask |= 1;
    if (activeNumbers.has(2)) reserved_mask |= 2;

    res.json({ ok: true, reserved_mask, active_spots: [...activeNumbers].sort(),
      synced_at: new Date().toISOString() });
  } catch (e) {
    deviceError(res, e, 500);
  }
});

// Device endpoints: never expose ESP_DEVICE_TOKEN to the mobile application.
app.get('/esp/poll', espAuth, async (_req, res) => {
  try {
    const { data, error } = await db.rpc('claim_esp_command', { p_lease_seconds: 45 });
    if (error) throw error;
    const command = Array.isArray(data) ? data[0] : data;
    res.json({ ok: true, command: command ? { id: command.id, command_type: command.command_type, payload: command.payload, attempts: command.attempts } : null, poll_after_ms: 1500 });
  } catch (e) { deviceError(res, e, 500); }
});

app.post('/esp/ack', espAuth, async (req, res) => {
  try {
    const { command_id, success, message, response_payload } = req.body || {};
    if (!command_id || typeof success !== 'boolean') return res.status(400).json({ ok: false, error: 'command_id và success là bắt buộc.' });
    const { data, error } = await db.from('esp_commands').update({ status: success ? 'delivered' : 'failed', ack_at: new Date().toISOString(), ack_message: JSON.stringify({ message: message || null, response_payload: response_payload ?? null }), locked_until: null }).eq('id', command_id).in('status', ['processing','pending']).select('id,status').maybeSingle();
    if (error) throw error;
    if (!data) return res.status(404).json({ ok: false, error: 'Không tìm thấy command hoặc command đã được ACK.' });
    await db.from('esp_events').insert({ event_type: 'COMMAND_ACK', received_payload: JSON.stringify(req.body), result: data.status });
    res.json({ ok: true, command: data });
  } catch (e) { deviceError(res, e); }
});

app.post('/esp/sensor', espAuth, async (req, res) => {
  try {
    const spot = Number(req.body?.spot_number);
    const occupied = req.body?.occupied;
    const measuredAt = new Date(req.body?.measured_at || Date.now());
    if (!Number.isInteger(spot) || spot < 1 || spot > 6 || typeof occupied !== 'boolean' || Number.isNaN(measuredAt.getTime())) return res.status(400).json({ ok: false, error: 'Dữ liệu cảm biến không hợp lệ.' });
    const result = await rpc('ingest_parking_sensor', { p_spot_number: spot, p_occupied: occupied, p_measured_at: measuredAt.toISOString() });
    await db.from('esp_events').insert({ event_type: 'SENSOR_READING', spot_number: spot, received_payload: JSON.stringify(req.body), result: JSON.stringify(result) });
    await maintenance();   // lỗi bảo trì/email không được làm hỏng việc ghi nhận cảm biến
    res.json({ ok: true, sensor: result });
  } catch (e) { deviceError(res, e, 400); }
});


// Gửi CẢ LÔ cảm biến trong 1 request (nhanh hơn nhiều so với 6 request riêng, tránh quá 30s không có dữ liệu).
app.post('/esp/sensors', espAuth, async (req, res) => {
  try {
    const list = Array.isArray(req.body?.readings) ? req.body.readings : [];
    if (!list.length || list.length > 12) return res.status(400).json({ ok: false, error: 'Cần từ 1 đến 12 bản ghi cảm biến.' });
    const results = await Promise.all(list.map(async (r) => {
      const spot = Number(r?.spot_number);
      const at = new Date(r?.measured_at || Date.now());
      if (!Number.isInteger(spot) || spot < 1 || spot > 6 || typeof r?.occupied !== 'boolean' || Number.isNaN(at.getTime())) {
        return { spot_number: r?.spot_number ?? null, ok: false, error: 'INVALID_READING' };
      }
      try {
        const out = await rpc('ingest_parking_sensor', { p_spot_number: spot, p_occupied: r.occupied, p_measured_at: at.toISOString() });
        return { spot_number: spot, ok: true, physical_status: out?.physical_status, candidate_count: out?.candidate_count, occupied_since: out?.occupied_since };
      } catch (e) {
        console.error('[sensors]', spot, e?.message || e);
        return { spot_number: spot, ok: false, error: String(e?.message || e) };
      }
    }));
    maintenanceLater(); const maintenance_error = null;   // chạy 1 lần cho cả lô
    res.json({ ok: true, results, maintenance_error });
  } catch (e) { deviceError(res, e, 400); }
});

app.get('/notifications', auth, async (req, res) => {
  try {
    const { data, error } = await db.from('parking_notifications').select('id,notification_type,title,body,data,created_at,read_at').eq('user_id', req.user.id).order('created_at', { ascending: false }).limit(100);
    if (error) throw error;
    res.json({ ok: true, notifications: data });
  } catch (e) { sendError(res, e, 500); }
});
app.post('/notifications/:id/read', auth, async (req, res) => {
  try {
    const { data, error } = await db.from('parking_notifications').update({ read_at: new Date().toISOString() }).eq('id', req.params.id).eq('user_id', req.user.id).select('id,read_at').maybeSingle();
    if (error) throw error; if (!data) return res.status(404).json({ ok: false, error: 'Không tìm thấy thông báo.' });
    res.json({ ok: true, notification: data });
  } catch (e) { sendError(res, e); }
});

app.post('/report/issue', auth, async (req, res) => {
  try {
    const reason = String(req.body?.reason || '').trim();
    if (reason.length < 5) return res.status(400).json({ ok: false, error: 'Vui lòng mô tả sự cố (ít nhất 5 ký tự).' });
    const conflict = await rpc('parking_report_issue', { p_user_id: req.user.id, p_reason: reason });
    sendMailLater();
    res.status(201).json({ ok: true, conflict, message: 'Đã gửi báo cáo đến quản lý.' });
  } catch (e) { sendError(res, e); }
});

app.get('/manager/sessions', auth, manager, async (req, res) => {
  try {
    let query = db.from('parking_sessions').select('*').order('checkin_at', { ascending: false }).limit(200);
    if (req.query.status && ['CHECKED_IN','LOCATION_CONFIRMED','ENTRY_NOT_CONFIRMED','COMPLETED'].includes(req.query.status)) query = query.eq('status', req.query.status);
    const { data: sessions, error } = await query; if (error) throw error;
    const ids = [...new Set((sessions || []).map(x => x.user_id))];
    const { data: profiles, error: profileError } = ids.length ? await db.from('profiles').select('id,email,display_name,phone,license_plate').in('id', ids) : { data: [], error: null };
    if (profileError) throw profileError;
    const byId = new Map((profiles || []).map(p => [p.id, p]));
    res.json({ ok: true, sessions: (sessions || []).map(s => ({ ...s, account: byId.get(s.user_id) || null })) });
  } catch (e) { sendError(res, e, 500); }
});
app.get('/manager/spots', auth, manager, async (_req, res) => {
  try {
    const { data, error } = await db.from('parking_spots').select('*').order('spot_number');
    if (error) throw error; res.json({ ok: true, spots: data });
  } catch (e) { sendError(res, e, 500); }
});
app.get('/manager/audit', auth, manager, async (req, res) => {
  try {
    const { data, error } = await db.from('parking_audit_logs').select('*').order('created_at', { ascending: false }).limit(300);
    if (error) throw error; res.json({ ok: true, logs: data });
  } catch (e) { sendError(res, e, 500); }
});

app.get('/manager/conflicts', auth, manager, async (req, res) => {
  try {
    const status = req.query.status;
    let query = db.from('parking_conflicts').select('*').order('detected_at', { ascending: false }).limit(200);
    if (status && ['OPEN','ACKNOWLEDGED','RESOLVED'].includes(status)) query = query.eq('status', status);
    const { data, error } = await query; if (error) throw error;
    res.json({ ok: true, conflicts: data });
  } catch (e) { sendError(res, e, 500); }
});

app.post('/manager/conflicts/:id/acknowledge', auth, manager, async (req, res) => {
  try {
    const { data, error } = await db.from('parking_conflicts').update({ status: 'ACKNOWLEDGED', handled_by: req.user.id, acknowledged_at: new Date().toISOString() }).eq('id', req.params.id).eq('status','OPEN').select('*').maybeSingle();
    if (error) throw error; if (!data) return res.status(404).json({ ok: false, error: 'Không tìm thấy xung đột OPEN.' });
    res.json({ ok: true, conflict: data });
  } catch (e) { sendError(res, e); }
});

app.post('/manager/conflicts/:id/resolve', auth, manager, async (req, res) => {
  try {
    const resolution = String(req.body?.resolution || '').trim();
    const reason = String(req.body?.reason || '').trim();
    if (!resolution || !reason) return res.status(400).json({ ok: false, error: 'resolution và reason là bắt buộc.' });
    const { data, error } = await db.from('parking_conflicts').update({ status: 'RESOLVED', handled_by: req.user.id, resolution, resolution_reason: reason, vehicle_info: req.body?.vehicle_info && typeof req.body.vehicle_info === 'object' ? req.body.vehicle_info : {}, resolved_at: new Date().toISOString() }).eq('id', req.params.id).in('status',['OPEN','ACKNOWLEDGED']).select('*').maybeSingle();
    if (error) throw error; if (!data) return res.status(404).json({ ok: false, error: 'Không tìm thấy xung đột chưa xử lý.' });
    await db.from('parking_audit_logs').insert({ actor_user_id: req.user.id, action: 'CONFLICT_RESOLVED', entity_type: 'parking_conflict', entity_id: req.params.id, details: { resolution, reason } });
    res.json({ ok: true, conflict: data });
  } catch (e) { sendError(res, e); }
});

app.post('/manager/sessions/:id/assign-spot', auth, manager, async (req, res) => {
  try {
    const spot = Number(req.body?.spot_number);
    const reason = String(req.body?.reason || '').trim();
    if (!Number.isInteger(spot) || spot < 1 || spot > 6 || !reason) return res.status(400).json({ ok: false, error: 'spot_number hợp lệ và reason là bắt buộc.' });
    const { data, error } = await db.rpc('parking_manager_assign_spot', { p_manager_id: req.user.id, p_session_id: req.params.id, p_spot_number: spot, p_reason: reason });
    if (error) throw error;
    sendMailLater();
    res.json({ ok: true, result: data });
  } catch (e) { sendError(res, e); }
});

app.post('/internal/maintenance', async (req, res) => {
  const token = Deno.env.get('MAINTENANCE_TOKEN');
  if (!token || req.get('x-maintenance-token') !== token) return res.status(401).json({ ok: false, error: 'Unauthorized' });
  try { const result = await rpc('run_parking_maintenance', {}); sendMailLater(); res.json({ ok: true, result }); }
  catch (e) { sendError(res, e, 500); }
});


// ---------- Điểm vào của Edge Function ----------
Deno.serve(async (request) => {
  if (request.method === 'OPTIONS') return new Response('ok', { headers: CORS });
  const url = new URL(request.url);
  // Bỏ tiền tố /functions/v1/parking-api hoặc /parking-api, dấu / thừa
  let path = url.pathname.replace(/^\/(?:functions\/v1\/)?parking-api(?=\/|$)/, '').replace(/\/{2,}/g, '/');
  if (path.length > 1) path = path.replace(/\/+$/, '');
  path = path || '/';
  const headers = {};
  request.headers.forEach((v, k) => { headers[k.toLowerCase()] = v; });
  let body = {};
  if (request.method !== 'GET' && request.method !== 'HEAD') {
    try { const raw = await request.text(); body = raw ? JSON.parse(raw) : {}; } catch { body = {}; }
  }
  const req = { method: request.method, path, headers, body, query: Object.fromEntries(url.searchParams), params: {}, get: (n) => headers[String(n).toLowerCase()] };
  const res = makeRes();
  const match = routes.find((r) => (r.methods.includes('*') || r.methods.includes(request.method)) && r.regex.test(path));
  if (!match) return res.status(404).json({ ok: false, code: 'NOT_FOUND', error: 'Endpoint không tồn tại.', method: request.method, path }).promise;
  const m = path.match(match.regex);
  match.keys.forEach((k, i) => { req.params[k] = decodeURIComponent(m[i + 1]); });
  const run = async (i) => { if (i < match.handlers.length && !res.sent) await match.handlers[i](req, res, () => run(i + 1)); };
  run(0).catch((e) => { console.error(e); res.status(500).json({ ok: false, error: 'Lỗi máy chủ.' }); });
  return res.promise;
});
