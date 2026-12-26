#include <Arduino.h>
#include <ESP8266WiFi.h>
#include <ESP8266HTTPClient.h>
#include <WiFiClientSecureBearSSL.h>
#include <ArduinoJson.h>

#include <Wire.h>
#include <Adafruit_GFX.h>
#include <Adafruit_SSD1306.h>

#include <Servo.h>
#include <EEPROM.h>
#include <time.h>

extern "C" {
  #include <user_interface.h>
}

// ================= WIFI =======================

const char* WIFI_SSID = "PHANDUNG HOME";
const char* WIFI_PASSWORD = "phandung3883";

const char* API_BASE =
  "https://ntdsjpdjsoanknbflnpf.supabase.co/functions/v1/parking-api";

const char* DEVICE_TOKEN =
  "7v8--GB_M27_FI822_geSqj1TSngdlzFLuOUXB5NoWpfuYyBMhkLYvhCiI_NdcIe";

// ================= UART =======================

// 0: UART TX/RX mac dinh.
// 1: UART phan mem D7 RX, D3 TX.

#define LINK_PHAN_MEM 0

#if LINK_PHAN_MEM == 1

  #include <SoftwareSerial.h>
  SoftwareSerial link(D7, D3);
  #define UART_LINK link

#else

  #define UART_LINK Serial

#endif

// ================= PIN ========================

#define OLED_SDA D2
#define OLED_SCL D1

#define SERVO_PIN D5
#define BUZZER_PIN D6
#define MQ2_PIN A0

#define SCREEN_WIDTH 128
#define SCREEN_HEIGHT 64
#define OLED_ADDRESS 0x3C

Adafruit_SSD1306 display(
  SCREEN_WIDTH,
  SCREEN_HEIGHT,
  &Wire,
  -1,
  100000UL,
  100000UL
);

Servo barrier;

// ================= CONFIG =====================

const int GOC_HA = 0;
const int GOC_NANG = 120;

const int NGUONG_GAS = 850;
const int NGUONG_HET_GAS = 800;

const int COI_KEU = HIGH;

const unsigned long GAS_WARMUP = 30000;
const unsigned long POLL_MS = 1500;
const unsigned long SENSOR_MS = 3000;
const unsigned long LINK_TIMEOUT = 4000;

// ================= NETWORK ====================

BearSSL::WiFiClientSecure secureClient;
HTTPClient http;

// ================= SYSTEM =====================

bool oledOK = false;
bool apiOK = false;

bool gateOpen = false;
bool gateClosing = false;

bool gasAlarm = false;
bool gasReady = false;

bool linkReceived = false;
bool wifiWasConnected = false;

// Backend la nguon chinh cua reservation mask.
// EEPROM chi la cache, khong duoc gui de ghi de Backend khi boot.
bool indicatorSynced = false;

int gasValue = 0;

// -1: UNKNOWN
//  0: EMPTY
//  1: RESERVED
//  2: OCCUPIED

int spot[2] = {-1, -1};

int reservedMask = 0;
int oldMask = 0;
int lastAckMask = -1;

unsigned long bootTime = 0;
unsigned long lastLink = 0;
unsigned long lastPoll = 0;
unsigned long lastSensor = 0;
unsigned long lastOLED = 0;
unsigned long lastGas = 0;
unsigned long lastReserve = 0;
unsigned long lastWiFi = 0;
unsigned long lastAckTry = 0;
unsigned long lastIndicatorSync = 0;

unsigned long gateCloseAt = 0;
unsigned long gateSettledAt = 0;
unsigned long reserveStarted = 0;

String uartBuffer = "";
String serialBuffer = "";

// 0: IDLE
// 1: WAIT_GATE
// 2: WAIT_BOARD1
// 3: WAIT_ACK

int pendingStage = 0;

String pendingId = "";
String pendingMessage = "";
String gateAction = "";

bool pendingSuccess = false;

int gateSeconds = 5;

JsonDocument ackPayload;

String recentIds[8];
bool recentSuccess[8];

int recentPos = 0;

// ================= TIEN ICH ===================

bool wifiOK() {

  return WiFi.status() == WL_CONNECTED;
}

bool linkOK() {

  return linkReceived &&
    millis() - lastLink < LINK_TIMEOUT;
}

bool timeOK() {

  return time(nullptr) > 1700000000;
}

bool deadlineReached(unsigned long deadline) {

  return (int32_t)(millis() - deadline) >= 0;
}

const char* spotText(int state) {

  switch (state) {

    case 0: return "EMPTY";
    case 1: return "RESERVED";
    case 2: return "OCCUPIED";

    default: return "UNKNOWN";
  }
}

String isoNow() {

  time_t now = time(nullptr);

  struct tm t;

  gmtime_r(&now, &t);

  char buffer[32];

  strftime(
    buffer,
    sizeof(buffer),
    "%Y-%m-%dT%H:%M:%SZ",
    &t
  );

  return String(buffer);
}

String uuidV4() {

  uint8_t b[16];

  for (int i = 0; i < 16; i += 4) {

    uint32_t r = os_random();

    memcpy(b + i, &r, 4);
  }

  b[6] = (b[6] & 0x0F) | 0x40;
  b[8] = (b[8] & 0x3F) | 0x80;

  char s[37];

  snprintf(
    s,
    sizeof(s),
    "%02x%02x%02x%02x-"
    "%02x%02x-"
    "%02x%02x-"
    "%02x%02x-"
    "%02x%02x%02x%02x%02x%02x",
    b[0], b[1], b[2], b[3],
    b[4], b[5],
    b[6], b[7],
    b[8], b[9],
    b[10], b[11], b[12],
    b[13], b[14], b[15]
  );

  return String(s);
}

// ================= EEPROM =====================

void loadReservation() {

  EEPROM.begin(32);

  if (
    EEPROM.read(0) == 0xA5 &&
    EEPROM.read(1) <= 3
  ) {

    reservedMask = EEPROM.read(1);

  } else {

    reservedMask = 0;
  }
}

void saveReservation() {

  if (
    EEPROM.read(0) != 0xA5 ||
    EEPROM.read(1) != reservedMask
  ) {

    EEPROM.write(0, 0xA5);
    EEPROM.write(1, reservedMask);

    EEPROM.commit();
  }
}

// ================= WIFI =======================

void wifiTick() {

  unsigned long now = millis();

  if (wifiOK()) {

    if (!wifiWasConnected) {

      wifiWasConnected = true;

      Serial.print("[WIFI] IP: ");
      Serial.println(WiFi.localIP());

      configTime(
        0,
        0,
        "pool.ntp.org",
        "time.google.com"
      );
    }

    return;
  }

  wifiWasConnected = false;

  apiOK = false;

  if (now - lastWiFi >= 15000) {

    lastWiFi = now;

    Serial.println("[WIFI] Reconnecting...");

    WiFi.reconnect();
  }
}

// ================= UART =======================

void sendReservation() {

  UART_LINK.print("R:");

  UART_LINK.println(reservedMask);
}

// Dong bo reservation tu Supabase, khong tin gia tri EEPROM cu.
// A1=bit0, A2=bit1. Chi cap nhat cache sau khi API tra ve hop le.
void syncIndicators() {

  if (!wifiOK() || gateOpen || gateClosing || pendingStage != 0) return;

  JsonDocument response;
  int code = apiCall(
    "GET",
    "/esp/indicator-state",
    "",
    response
  );

  if (code != 200 ||
      !response["ok"].as<bool>() ||
      !response["reserved_mask"].is<int>()) {
    Serial.printf("[INDICATOR_SYNC] failed HTTP:%d\\n", code);
    return;
  }

  int backendMask = response["reserved_mask"].as<int>();
  if (backendMask < 0 || backendMask > 3) {
    Serial.println("[INDICATOR_SYNC] invalid mask");
    return;
  }

  bool firstSync = !indicatorSynced;
  bool changed = backendMask != reservedMask;

  reservedMask = backendMask;
  saveReservation();
  indicatorSynced = true;

  // Gui ca lan sync dau tien de xoa LED cu con luu tren Board 1.
  if (firstSync || changed) {
    lastAckMask = -1;
    sendReservation();
    Serial.printf("[INDICATOR_SYNC] Backend mask=%d\\n", reservedMask);
  }
}

void processUART(String line) {

  line.trim();

  if (line.startsWith("S:")) {

    int a, b;
    char extra;

    if (
      sscanf(
        line.c_str(),
        "S:%d,%d%c",
        &a, &b, &extra
      ) == 2 &&
      a >= -1 && a <= 2 &&
      b >= -1 && b <= 2
    ) {

      spot[0] = a;
      spot[1] = b;

      lastLink = millis();
      linkReceived = true;
    }

  } else if (
    line.length() == 3 &&
    line.startsWith("A:") &&
    line[2] >= '0' &&
    line[2] <= '3'
  ) {

    lastAckMask = line[2] - '0';
  }
}

// ================= MQ2 ========================

void gasTick() {

  if (millis() - lastGas < 200) return;

  lastGas = millis();

  long sum = 0;

  for (int i = 0; i < 8; i++) {

    sum += analogRead(MQ2_PIN);

    delay(1);
  }

  gasValue = sum / 8;

  gasReady =
    millis() - bootTime >= GAS_WARMUP;

  if (!gasReady) {

    gasAlarm = false;

  } else if (gasValue >= NGUONG_GAS) {

    gasAlarm = true;

  } else if (gasValue <= NGUONG_HET_GAS) {

    gasAlarm = false;
  }

  digitalWrite(
    BUZZER_PIN,
    gasAlarm ? COI_KEU : !COI_KEU
  );
}

// ================= OLED =======================

void drawSlot(int x, int y, int number, int state) {

  bool occupied = (state == 2);
  bool reserved = indicatorSynced &&
                  (reservedMask & (1 << (number - 1)));
  bool bookedOccupied = occupied && reserved;

  if (bookedOccupied) {

    display.fillRoundRect(
      x, y, 63, 23, 2,
      SSD1306_WHITE
    );

    display.setTextColor(SSD1306_BLACK);

  } else {

    display.drawRoundRect(
      x, y, 63, 23, 2,
      SSD1306_WHITE
    );

    display.setTextColor(SSD1306_WHITE);
  }

  display.setCursor(x + 10, y + 3);

  display.print("SLOT 0");
  display.print(number);

  // UNVERIF. chi co nghia: co xe nhung khong co giu cho da biet.
  // OCCUPIED + giu cho khong chung minh da xac nhan QR.
  const char* text = occupied && !reserved
                      ? "UNVERIF."
                      : spotText(state);

  int textWidth = strlen(text) * 6;

  display.setCursor(
    x + (63 - textWidth) / 2,
    y + 13
  );

  display.print(text);

  display.setTextColor(SSD1306_WHITE);
}

void updateOLED() {

  if (!oledOK) return;

  if (millis() - lastOLED < 350) return;

  lastOLED = millis();

  display.clearDisplay();

  display.setTextSize(1);
  display.setTextColor(SSD1306_WHITE);
  display.setTextWrap(false);

  int s1 = linkOK() ? spot[0] : -1;
  int s2 = linkOK() ? spot[1] : -1;

  int freeSlots = 0;

  if (s1 == 0) freeSlots++;
  if (s2 == 0) freeSlots++;

  // Header.
  display.setCursor(0, 0);

  display.print("HIKARI");

  display.setCursor(80, 0);

  display.print("FREE:");
  display.print(freeSlots);

  if (s1 < 0 || s2 < 0) {

    display.print("+?");

  } else {

    display.print("/2");
  }

  display.drawLine(
    0, 10, 127, 10,
    SSD1306_WHITE
  );

  // Hai o do xe.
  drawSlot(0, 13, 1, s1);
  drawSlot(65, 13, 2, s2);

  // Trang thai barie.
  display.setCursor(0, 39);

  display.print("GATE:");

  if (gateOpen) {

    display.print("OPEN");

  } else if (gateClosing) {

    display.print("MOVE");

  } else {

    display.print("SHUT");
  }

  // Trang thai MQ2.
  display.setCursor(71, 39);

  if (!gasReady) {

    display.print("GAS:WARM");

  } else if (gasAlarm) {

    display.fillRect(
      70, 37, 58, 12,
      SSD1306_WHITE
    );

    display.setTextColor(SSD1306_BLACK);

    display.print("GAS:ALARM");

    display.setTextColor(SSD1306_WHITE);

  } else {

    display.print("GAS:OK");
  }

  // Trang thai ket noi.
  display.drawLine(
    0, 51, 127, 51,
    SSD1306_WHITE
  );

  display.setCursor(0, 56);

  display.print("WF:");
  display.print(wifiOK() ? "OK" : "--");

  display.setCursor(42, 56);

  display.print("API:");
  display.print(apiOK ? "OK" : "--");

  display.setCursor(84, 56);

  display.print("UART:");
  display.print(linkOK() ? "OK" : "--");

  display.display();
}

// ================= HTTP API ===================

int apiCall(
  const char* method,
  const String& path,
  const String& body,
  JsonDocument& result
) {

  result.clear();

  if (!wifiOK()) return -1;

  // Khong goi mang trong luc servo dang hoat dong.
  if (gateOpen || gateClosing) return -3;

  String url = String(API_BASE) + path;

  if (!http.begin(secureClient, url)) {

    apiOK = false;

    return -2;
  }

  http.setTimeout(3500);

  http.setReuse(true);

  http.addHeader(
    "Content-Type",
    "application/json"
  );

  http.addHeader(
    "x-esp-device-token",
    DEVICE_TOKEN
  );

  int code;

  if (strcmp(method, "POST") == 0) {

    code = http.POST(body);

  } else {

    code = http.GET();
  }

  if (code > 0) {

    String response = http.getString();

    deserializeJson(result, response);
  }

  http.end();

  apiOK = (code >= 200 && code < 300);

  if (!apiOK) {

    Serial.printf(
      "[HTTP] %s => %d | %s\n",
      path.c_str(),
      code,
      result["error"] | "-"
    );
  }

  return code;
}

// ================= SENSOR BACKEND =============

void sendSensors() {

  if (!linkOK() || !timeOK()) return;

  JsonDocument request;

  JsonArray readings =
    request["readings"].to<JsonArray>();

  String timestamp = isoNow();

  int count = 0;

  for (int i = 0; i < 2; i++) {

    // Khong gui EMPTY gia khi cam bien loi.
    if (spot[i] < 0) continue;

    JsonObject reading =
      readings.add<JsonObject>();

    reading["spot_number"] = i + 1;

    reading["occupied"] = (spot[i] == 2);

    reading["measured_at"] = timestamp;

    count++;
  }

  if (count == 0) return;

  request["simulator"] = false;

  String body;

  serializeJson(request, body);

  JsonDocument response;

  int code = apiCall(
    "POST",
    "/esp/sensors",
    body,
    response
  );

  Serial.printf(
    "[SENSOR] O1:%s O2:%s HTTP:%d\n",
    spotText(spot[0]),
    spotText(spot[1]),
    code
  );
}

// ================= ACK ========================

void prepareAck(
  bool success,
  const String& message
) {

  pendingSuccess = success;

  pendingMessage = message;

  pendingStage = 3;

  lastAckTry = millis() - 2000UL;
}

void sendPendingAck() {

  if (pendingStage != 3) return;

  if (millis() - lastAckTry < 2000) return;

  lastAckTry = millis();

  JsonDocument request;

  request["command_id"] = pendingId;

  request["success"] = pendingSuccess;

  request["message"] = pendingMessage;

  request["response_payload"] = ackPayload;

  String body;

  serializeJson(request, body);

  JsonDocument result;

  int code = apiCall(
    "POST",
    "/esp/ack",
    body,
    result
  );

  if (code >= 200 && code < 300) {

    Serial.println("[ACK] OK");

    recentIds[recentPos] = pendingId;

    recentSuccess[recentPos] = pendingSuccess;

    recentPos = (recentPos + 1) % 8;

    pendingStage = 0;

    pendingId = "";

    ackPayload.clear();
  }
}

// ================= SERVO ======================

void openGate(int seconds) {

  gateSeconds = constrain(seconds, 1, 15);

  barrier.write(GOC_NANG);

  gateOpen = true;
  gateClosing = false;

  gateCloseAt =
    millis() + gateSeconds * 1000UL;

  Serial.println("[GATE] OPEN");
}

void closeGate() {

  barrier.write(GOC_HA);

  gateOpen = false;
  gateClosing = true;

  gateSettledAt = millis() + 700;

  Serial.println("[GATE] CLOSE");
}

void gateTick() {

  if (
    gateOpen &&
    deadlineReached(gateCloseAt)
  ) {

    closeGate();
  }

  if (
    gateClosing &&
    deadlineReached(gateSettledAt)
  ) {

    gateClosing = false;

    if (pendingStage == 1) {

      ackPayload["gate"] = "CLOSED";

      ackPayload["action"] = gateAction;

      ackPayload["open_seconds"] = gateSeconds;

      ackPayload["simulated"] = false;

      prepareAck(
        true,
        "GATE_COMMAND_COMPLETED"
      );
    }
  }
}

// ================= RESERVATION ================

int readSpotNumber(JsonObject payload) {

  int n = payload["spot_number"] | 0;

  if (!n) n = payload["spot"] | 0;

  if (!n) n = payload["slot_number"] | 0;

  if (n < 1 || n > 2) return 0;

  return n;
}

void reserveTick() {

  if (indicatorSynced && millis() - lastReserve >= 2000) {

    lastReserve = millis();

    sendReservation();
  }

  if (pendingStage != 2) return;

  if (
    lastAckMask == reservedMask &&
    linkOK()
  ) {

    saveReservation();

    ackPayload["reserved_mask"] =
      reservedMask;

    ackPayload["simulated"] = false;

    prepareAck(
      true,
      "INDICATOR_UPDATED"
    );

  } else if (
    millis() - reserveStarted >= 7000
  ) {

    // Khoi phuc trang thai cu neu loi UART.
    reservedMask = oldMask;

    sendReservation();

    prepareAck(
      false,
      "BOARD1_UART_TIMEOUT"
    );
  }
}

// ================= COMMAND ====================

void handleCommand(JsonObject command) {

  String id = command["id"] | "";

  String type = command["command_type"] | "";

  if (id.length() == 0) return;

  pendingId = id;

  ackPayload.clear();

  JsonObject payload =
    command["payload"].as<JsonObject>();

  Serial.printf(
    "[COMMAND] %s | %s\n",
    type.c_str(),
    id.c_str()
  );

  // Chong thuc thi lai lenh cu.
  for (int i = 0; i < 8; i++) {

    if (recentIds[i] == id) {

      ackPayload["duplicate"] = true;

      prepareAck(
        recentSuccess[i],
        "ALREADY_PROCESSED"
      );

      return;
    }
  }

  // ===== OPEN GATE =====

  if (type == "OPEN_GATE") {

    gateAction =
      payload["action"] | "UNKNOWN";

    int seconds =
      payload["auto_close_seconds"] | 5;

    pendingStage = 1;

    openGate(seconds);

    return;
  }

  // ===== CLOSE GATE =====

  if (type == "CLOSE_GATE") {

    gateAction = "CLOSE_GATE";

    gateSeconds = 0;

    pendingStage = 1;

    closeGate();

    return;
  }

  // ===== PING =====

  if (type == "PING") {

    ackPayload["device"] =
      "ESP8266_HIKARI_REAL";

    ackPayload["online"] = true;

    ackPayload["ip"] =
      WiFi.localIP().toString();

    ackPayload["rssi"] = WiFi.RSSI();

    ackPayload["free_heap"] =
      ESP.getFreeHeap();

    ackPayload["uptime_s"] =
      millis() / 1000;

    ackPayload["uart_online"] = linkOK();

    ackPayload["gas"] = gasValue;

    ackPayload["gas_alarm"] = gasAlarm;

    JsonObject sensors =
      ackPayload["sensors"].to<JsonObject>();

    sensors["1"] =
      spotText(linkOK() ? spot[0] : -1);

    sensors["2"] =
      spotText(linkOK() ? spot[1] : -1);

    prepareAck(true, "PONG");

    return;
  }

  // ===== RESERVE / CANCEL =====

  if (
    type == "sign" ||
    type == "cancel" ||
    type == "SET_INDICATOR"
  ) {

    if (!indicatorSynced) {
      prepareAck(false, "INDICATOR_BACKEND_NOT_SYNCED");
      return;
    }

    int n = readSpotNumber(payload);

    if (!n) {

      prepareAck(
        false,
        "INVALID_OR_UNSUPPORTED_SPOT"
      );

      return;
    }

    if (!linkOK()) {

      prepareAck(
        false,
        "BOARD1_OFFLINE"
      );

      return;
    }

    bool reserve = (type == "sign");

    if (type == "SET_INDICATOR") {

      String state = payload["state"] | "";

      state.toUpperCase();

      if (payload["reserved"].is<bool>()) {

        reserve =
          payload["reserved"].as<bool>();

      } else if (
        state == "RESERVED" ||
        state == "BLINK"
      ) {

        reserve = true;

      } else if (
        state == "EMPTY" ||
        state == "AVAILABLE" ||
        state == "OFF"
      ) {

        reserve = false;

      } else {

        prepareAck(
          false,
          "UNSUPPORTED_INDICATOR_STATE"
        );

        return;
      }
    }

    oldMask = reservedMask;

    int bit = 1 << (n - 1);

    if (reserve) {

      reservedMask |= bit;

    } else {

      reservedMask &= ~bit;
    }

    lastAckMask = -1;

    reserveStarted = millis();

    pendingStage = 2;

    sendReservation();

    return;
  }

  prepareAck(
    false,
    "UNSUPPORTED_COMMAND:" + type
  );
}

// ================= POLL =======================

void pollCommands() {

  JsonDocument response;

  int code = apiCall(
    "GET",
    "/esp/poll",
    "",
    response
  );

  if (code != 200) return;

  if (response["command"].isNull()) return;

  JsonObject command =
    response["command"].as<JsonObject>();

  handleCommand(command);
}

// ================= GATE AUTH ==================

void gateAuth(
  const String& identifier,
  const String& pin
) {

  if (
    !wifiOK() ||
    gateOpen ||
    gateClosing ||
    pendingStage != 0
  ) {

    Serial.println("[KEYPAD] BUSY/OFFLINE");

    return;
  }

  JsonDocument request;

  request["identifier"] = identifier;

  request["pin"] = pin;

  request["request_id"] = uuidV4();

  String body;

  serializeJson(request, body);

  JsonDocument response;

  int code = apiCall(
    "POST",
    "/esp/gate/auth",
    body,
    response
  );

  // Retry voi cung request_id.
  if (code <= 0) {

    code = apiCall(
      "POST",
      "/esp/gate/auth",
      body,
      response
    );
  }

  const char* message =
    response["message"] | "";

  if (strlen(message) == 0) {

    message = response["error"] | "-";
  }

  Serial.printf(
    "[KEYPAD] HTTP:%d | %s\n",
    code,
    message
  );

  // Cho backend gui OPEN_GATE.
}

// ================= STATUS =====================

void printStatus() {

  Serial.println("====== HIKARI STATUS ======");

  Serial.printf(
    "WIFI: %s\n",
    wifiOK() ? "OK" : "OFFLINE"
  );

  Serial.printf(
    "API: %s\n",
    apiOK ? "OK" : "OFFLINE"
  );

  Serial.printf(
    "UART: %s\n",
    linkOK() ? "OK" : "OFFLINE"
  );

  Serial.printf(
    "SPOT 1: %s\n",
    spotText(linkOK() ? spot[0] : -1)
  );

  Serial.printf(
    "SPOT 2: %s\n",
    spotText(linkOK() ? spot[1] : -1)
  );

  Serial.printf(
    "GAS: %d\n",
    gasValue
  );

  Serial.printf(
    "ALARM: %s\n",
    gasAlarm ? "YES" : "NO"
  );

  Serial.printf(
    "GATE: %s\n",
    gateOpen ? "OPEN" : "CLOSED"
  );

  Serial.println("===========================");
}

// ================= SERIAL =====================

void processSerial(String cmd) {

  cmd.trim();

  if (cmd == "status") {

    printStatus();

  } else if (
    cmd == "open" &&
    pendingStage == 0 &&
    !gateClosing
  ) {

    openGate(5);

  } else if (
    cmd == "close" &&
    pendingStage == 0
  ) {

    closeGate();

  } else if (cmd == "ping") {

    if (
      gateOpen ||
      gateClosing ||
      pendingStage != 0
    ) return;

    JsonDocument result;

    int code = apiCall(
      "GET",
      "/health",
      "",
      result
    );

    Serial.printf(
      "[HEALTH] HTTP:%d\n",
      code
    );

  } else if (cmd.startsWith("gate ")) {

    int p = cmd.indexOf(' ', 5);

    if (p > 5) {

      String identifier =
        cmd.substring(5, p);

      String pin =
        cmd.substring(p + 1);

      pin.trim();

      if (pin.length() > 0) {

        gateAuth(identifier, pin);
      }
    }

  } else if (
    cmd.startsWith("res ") &&
    pendingStage == 0
  ) {

    int n, value;

    if (
      sscanf(
        cmd.c_str(),
        "res %d %d",
        &n,
        &value
      ) == 2 &&
      n >= 1 &&
      n <= 2 &&
      (value == 0 || value == 1)
    ) {

      int bit = 1 << (n - 1);

      if (value) {

        reservedMask |= bit;

      } else {

        reservedMask &= ~bit;
      }

      // Chi test tai cho, khong ghi EEPROM.
      sendReservation();
    }

  } else if (cmd == "help") {

    Serial.println("status");
    Serial.println("ping");
    Serial.println("open");
    Serial.println("close");
    Serial.println("res 1 1");
    Serial.println("res 1 0");
    Serial.println("gate <email-or-phone> <PIN>");
  }
}

void uartTick() {

  while (UART_LINK.available()) {

    char c = UART_LINK.read();

    if (c == '\n' || c == '\r') {

      if (uartBuffer.length() > 0) {

        if (
          uartBuffer.startsWith("S:") ||
          uartBuffer.startsWith("A:")
        ) {

          processUART(uartBuffer);

        } else {

          #if LINK_PHAN_MEM == 0

            processSerial(uartBuffer);

          #endif
        }

        uartBuffer = "";
      }

    } else if (uartBuffer.length() < 160) {

      uartBuffer += c;
    }
  }

  #if LINK_PHAN_MEM == 1

    while (Serial.available()) {

      char c = Serial.read();

      if (c == '\n' || c == '\r') {

        if (serialBuffer.length() > 0) {

          processSerial(serialBuffer);

          serialBuffer = "";
        }

      } else if (
        serialBuffer.length() < 160
      ) {

        serialBuffer += c;
      }
    }

  #endif
}

// ================= SETUP ======================

void setup() {

  #if LINK_PHAN_MEM == 1

    Serial.begin(115200);

    UART_LINK.begin(9600);

  #else

    Serial.setRxBufferSize(512);

    Serial.begin(9600);

  #endif

  bootTime = millis();

  // Khoi tao coi.
  pinMode(BUZZER_PIN, OUTPUT);

  digitalWrite(
    BUZZER_PIN,
    !COI_KEU
  );

  // Khoi tao servo.
  barrier.attach(SERVO_PIN);

  barrier.write(GOC_HA);

  delay(700);

  // Khoi tao OLED.
  Wire.begin(OLED_SDA, OLED_SCL);

  Wire.setClock(100000);

  oledOK = display.begin(
    SSD1306_SWITCHCAPVCC,
    OLED_ADDRESS,
    true,
    false
  );

  if (oledOK) {

    display.clearDisplay();

    display.setTextColor(SSD1306_WHITE);

    display.setTextSize(1);

    display.setCursor(22, 10);

    display.println("HIKARI PARKING");

    display.setCursor(22, 30);

    display.println("STARTING...");

    display.display();

  } else {

    Serial.println("[OLED] INIT FAILED");
  }

  loadReservation();

  // Khoi tao WiFi.
  WiFi.persistent(false);

  WiFi.mode(WIFI_STA);

  WiFi.setAutoReconnect(true);

  WiFi.begin(
    WIFI_SSID,
    WIFI_PASSWORD
  );

  lastWiFi = millis();

  // TLS demo, khong xac minh chung chi.
  secureClient.setInsecure();

  // Khong gui reservedMask doc tu EEPROM truoc khi Backend dong bo.
  indicatorSynced = false;

  Serial.println("[SYSTEM] BOARD2 READY - WAIT BACKEND INDICATOR SYNC");
}

// ================= LOOP =======================

void loop() {

  gateTick();

  uartTick();

  wifiTick();

  gasTick();

  reserveTick();

  updateOLED();

  // Tam dung goi HTTP khi servo hoat dong.
  if (gateOpen || gateClosing) {

    delay(2);

    return;
  }

  if (wifiOK()) {

    if (pendingStage == 0 &&
        millis() - lastIndicatorSync >= 5000) {
      lastIndicatorSync = millis();
      syncIndicators();
    }

    if (pendingStage == 3) {

      sendPendingAck();
    }

    uartTick();

    if (gateOpen || gateClosing) return;

    if (
      millis() - lastSensor >= SENSOR_MS
    ) {

      sendSensors();

      lastSensor = millis();
    }

    uartTick();

    if (gateOpen || gateClosing) return;

    if (
      pendingStage == 0 &&
      millis() - lastPoll >= POLL_MS
    ) {

      pollCommands();

      lastPoll = millis();
    }
  }

  delay(2);
}