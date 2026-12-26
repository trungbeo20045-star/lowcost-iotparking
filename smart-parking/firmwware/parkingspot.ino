#include <Arduino.h>

// ================= PIN =================

const int TRIG = D1;
const int ECHO[2] = {D2, D5};

const int LED_XANH[2] = {D6, D0};
const int LED_DO[2]   = {D7, D8};

// ============== CONFIG =================

const float NGUONG_CO_XE = 6.0;
const float NGUONG_TRONG = 8.0;

const int SO_LAN_XAC_NHAN = 3;
const int SO_LAN_LOI = 3;

const unsigned long CHU_KY_DO = 200;
const unsigned long CHU_KY_GUI = 400;

// -1: UNKNOWN
//  0: EMPTY
//  1: RESERVED
//  2: OCCUPIED

int trangThai[2] = {-1, -1};

int demCoXe[2] = {0, 0};
int demTrong[2] = {0, 0};
int demLoi[2] = {0, 0};

float khoangCach[2] = {-1, -1};

bool giuCho[2] = {false, false};

unsigned long lanDoCuoi = 0;
unsigned long lanGuiCuoi = 0;

String uartBuffer = "";

// ========== DOC HAI CAM BIEN ============

void docHaiCamBien() {

  unsigned long rise[2] = {0, 0};
  unsigned long duration[2] = {0, 0};

  bool started[2] = {false, false};
  bool completed[2] = {false, false};

  digitalWrite(TRIG, LOW);
  delayMicroseconds(3);

  digitalWrite(TRIG, HIGH);
  delayMicroseconds(10);

  digitalWrite(TRIG, LOW);

  unsigned long t0 = micros();

  while (micros() - t0 < 25000UL) {

    for (int i = 0; i < 2; i++) {

      if (completed[i]) continue;

      bool level = digitalRead(ECHO[i]);
      unsigned long now = micros();

      if (!started[i] && level == HIGH) {

        rise[i] = now;
        started[i] = true;

      } else if (started[i] && level == LOW) {

        duration[i] = now - rise[i];
        completed[i] = true;
      }
    }

    if (completed[0] && completed[1]) break;
  }

  for (int i = 0; i < 2; i++) {

    if (completed[i] &&
        duration[i] >= 115 &&
        duration[i] <= 23500) {

      khoangCach[i] =
        duration[i] * 0.0343 / 2.0;

    } else {

      // HY-SRF05 khong co Echo hop le: giu UNKNOWN,
      // tuyet doi khong tu suy dien thanh EMPTY.
      khoangCach[i] = -1;
    }
  }

  yield();
}

// ============== LOC NHIEU ===============

void capNhatTrangThai(int i) {

  float d = khoangCach[i];

  if (d < 0) {

    demCoXe[i] = 0;
    demTrong[i] = 0;

    if (++demLoi[i] >= SO_LAN_LOI) {

      trangThai[i] = -1;
      demLoi[i] = SO_LAN_LOI;
    }

    return;
  }

  demLoi[i] = 0;

  if (d <= NGUONG_CO_XE) {

    demTrong[i] = 0;

    if (++demCoXe[i] >= SO_LAN_XAC_NHAN) {

      trangThai[i] = 2;
      demCoXe[i] = SO_LAN_XAC_NHAN;
    }

  } else if (d >= NGUONG_TRONG) {

    demCoXe[i] = 0;

    if (++demTrong[i] >= SO_LAN_XAC_NHAN) {

      trangThai[i] = 0;
      demTrong[i] = SO_LAN_XAC_NHAN;
    }

  } else {

    // Giu trang thai trong khoang 6-8 cm.
    demCoXe[i] = 0;
    demTrong[i] = 0;
  }
}

// ============== LED =====================

void capNhatLED() {
  bool nhayDatCho = (millis() / 400UL) % 2;
  bool nhayChuaXacMinh = (millis() / 250UL) % 2;
  bool nhayLoi = (millis() / 750UL) % 2;

  for (int i = 0; i < 2; i++) {
    if (trangThai[i] == -1) {
      digitalWrite(LED_XANH[i], LOW);
      digitalWrite(LED_DO[i], nhayLoi);
    } else if (trangThai[i] == 2) {
      digitalWrite(LED_XANH[i], LOW);
      // Chi phan biet co/khong giu cho; khong xac minh QR.
      digitalWrite(LED_DO[i], giuCho[i] ? HIGH : nhayChuaXacMinh);
    } else if (giuCho[i]) {
      digitalWrite(LED_XANH[i], nhayDatCho);
      digitalWrite(LED_DO[i], LOW);
    } else {
      digitalWrite(LED_XANH[i], HIGH);
      digitalWrite(LED_DO[i], LOW);
    }
  }
}

// ============== GUI DU LIEU =============

int trangThaiGui(int i) {

  if (trangThai[i] == -1) return -1;

  if (trangThai[i] == 2) return 2;

  if (giuCho[i]) return 1;

  return 0;
}

void guiTrangThai() {

  Serial.printf(
    "S:%d,%d\n",
    trangThaiGui(0),
    trangThaiGui(1)
  );
}

// ============== NHAN LENH ===============

void xuLyLenh(String cmd) {

  cmd.trim();

  if (
    cmd.length() == 3 &&
    cmd.startsWith("R:") &&
    cmd[2] >= '0' &&
    cmd[2] <= '3'
  ) {

    int mask = cmd[2] - '0';

    giuCho[0] = (mask & 1) != 0;
    giuCho[1] = (mask & 2) != 0;

    capNhatLED();

    Serial.printf("A:%d\n", mask);

  } else if (cmd == "d") {

    Serial.printf(
      "CM1: %.2f cm | CM2: %.2f cm\n",
      khoangCach[0],
      khoangCach[1]
    );
  }
}

void nhanUART() {

  while (Serial.available()) {

    char c = Serial.read();

    if (c == '\n' || c == '\r') {

      if (uartBuffer.length() > 0) {

        xuLyLenh(uartBuffer);

        uartBuffer = "";
      }

    } else if (uartBuffer.length() < 160) {

      uartBuffer += c;
    }
  }
}

// ============== SETUP ===================

void setup() {

  Serial.begin(9600);

  pinMode(TRIG, OUTPUT);

  digitalWrite(TRIG, LOW);

  for (int i = 0; i < 2; i++) {

    pinMode(ECHO[i], INPUT);

    pinMode(LED_XANH[i], OUTPUT);
    pinMode(LED_DO[i], OUTPUT);

    digitalWrite(LED_XANH[i], LOW);
    digitalWrite(LED_DO[i], LOW);
  }

  // Test LED khi khoi dong.
  for (int i = 0; i < 2; i++) {

    digitalWrite(LED_XANH[i], HIGH);
    digitalWrite(LED_DO[i], HIGH);

    delay(300);

    digitalWrite(LED_XANH[i], LOW);
    digitalWrite(LED_DO[i], LOW);
  }

  Serial.println("BOARD1 READY");
}

// ============== LOOP ====================

void loop() {

  nhanUART();

  unsigned long now = millis();

  if (now - lanDoCuoi >= CHU_KY_DO) {

    lanDoCuoi = now;

    docHaiCamBien();

    capNhatTrangThai(0);
    capNhatTrangThai(1);
  }

  capNhatLED();

  if (now - lanGuiCuoi >= CHU_KY_GUI) {

    lanGuiCuoi = now;

    guiTrangThai();
  }

  delay(2);
}