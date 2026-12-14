// Sizning MAX30102 + MPU-6050 + OLED kodingiz + BLE orqali JSON yuborish.
// Har 1 soniyada telefonga shunday qator yuboriladi:
// {"bpm":72,"ir":102345,"ax":0.01,"ay":-0.02,"az":0.98,"gx":1.2,"gy":-0.5,"gz":0.3,"temp":28.4}
// Ilova "ESP32-Mini" nomli qurilmani topib ulanadi.

#include <Wire.h>
#include <Adafruit_GFX.h>
#include <Adafruit_SSD1306.h>
#include "MAX30105.h"
#include "heartRate.h"

// ---- BLE ----
#include <BLEDevice.h>
#include <BLEServer.h>
#include <BLEUtils.h>
#include <BLE2902.h>

#define DEVICE_NAME  "ESP32-Mini"
#define SERVICE_UUID "6E400001-B5A3-F393-E0A9-E50E24DCCA9E"
#define TX_UUID      "6E400003-B5A3-F393-E0A9-E50E24DCCA9E"

BLECharacteristic* txChar = nullptr;
volatile bool bleConnected = false;
unsigned long lastBleTime = 0;
// -------------

#define SDA_PIN 2
#define SCL_PIN 1

#define OLED_ADDR 0x3C
#define MPU_ADDR  0x68

Adafruit_SSD1306 display(128, 64, &Wire, -1);
MAX30105 maxSensor;

bool oledOK = false;
bool mpuOK = false;
bool maxOK = false;

// MPU-6050
float ax = 0, ay = 0, az = 0;
float gx = 0, gy = 0, gz = 0;
float temperature = 0;

// MAX30102
long irValue = 0;
long lastBeat = 0;
float bpm = 0;

const byte RATE_SIZE = 4;
byte rates[RATE_SIZE] = {0};
byte rateIndex = 0;
byte rateCount = 0;
int bpmAverage = 0;

unsigned long lastMPUTime = 0;
unsigned long lastDisplayTime = 0;
unsigned long lastSerialTime = 0;

// ================= BLE =================

class ServerCallbacks : public BLEServerCallbacks {
  void onConnect(BLEServer* server) override {
    bleConnected = true;
    Serial.println("BLE: telefon ulandi");
  }
  void onDisconnect(BLEServer* server) override {
    bleConnected = false;
    Serial.println("BLE: telefon uzildi");
    delay(200);
    BLEDevice::startAdvertising();
  }
};

void setupBLE() {
  BLEDevice::init(DEVICE_NAME);
  BLEServer* server = BLEDevice::createServer();
  server->setCallbacks(new ServerCallbacks());

  BLEService* service = server->createService(SERVICE_UUID);
  txChar = service->createCharacteristic(TX_UUID, BLECharacteristic::PROPERTY_NOTIFY);
  txChar->addDescriptor(new BLE2902());
  service->start();

  BLEAdvertising* adv = BLEDevice::getAdvertising();
  adv->addServiceUUID(SERVICE_UUID);
  adv->setScanResponse(true);
  BLEDevice::startAdvertising();

  Serial.println("BLE tayyor (ESP32-Mini)");
}

// JSON qatorni "\n" bilan, 20 baytlik bo'laklarda yuboradi
void bleSendLine(const String& line) {
  if (!bleConnected || txChar == nullptr) return;
  String msg = line + "\n";
  const unsigned int CHUNK = 20;
  for (unsigned int i = 0; i < msg.length(); i += CHUNK) {
    unsigned int end = i + CHUNK;
    if (end > msg.length()) end = msg.length();
    String part = msg.substring(i, end);
    txChar->setValue((uint8_t*)part.c_str(), part.length());
    txChar->notify();
    delay(5);
  }
}

String buildJson() {
  String j = "{";
  j += "\"bpm\":" + String(bpmAverage);
  j += ",\"ir\":" + String(irValue);
  j += ",\"ax\":" + String(ax, 2);
  j += ",\"ay\":" + String(ay, 2);
  j += ",\"az\":" + String(az, 2);
  j += ",\"gx\":" + String(gx, 1);
  j += ",\"gy\":" + String(gy, 1);
  j += ",\"gz\":" + String(gz, 1);
  j += ",\"temp\":" + String(temperature, 1);
  j += "}";
  return j;
}

// ================= Sensorlar (sizning kodingiz) =================

bool writeMPU(byte reg, byte value) {
  Wire.beginTransmission(MPU_ADDR);
  Wire.write(reg);
  Wire.write(value);
  return Wire.endTransmission() == 0;
}

bool readMPU6050() {
  Wire.beginTransmission(MPU_ADDR);
  Wire.write(0x3B);

  if (Wire.endTransmission(false) != 0) {
    return false;
  }

  if (Wire.requestFrom(MPU_ADDR, 14, true) != 14) {
    return false;
  }

  int16_t rawAX = (Wire.read() << 8) | Wire.read();
  int16_t rawAY = (Wire.read() << 8) | Wire.read();
  int16_t rawAZ = (Wire.read() << 8) | Wire.read();

  int16_t rawTemp = (Wire.read() << 8) | Wire.read();

  int16_t rawGX = (Wire.read() << 8) | Wire.read();
  int16_t rawGY = (Wire.read() << 8) | Wire.read();
  int16_t rawGZ = (Wire.read() << 8) | Wire.read();

  ax = rawAX / 16384.0;
  ay = rawAY / 16384.0;
  az = rawAZ / 16384.0;

  gx = rawGX / 131.0;
  gy = rawGY / 131.0;
  gz = rawGZ / 131.0;

  temperature = rawTemp / 340.0 + 36.53;

  return true;
}

void readMAX30102() {
  if (!maxOK) return;

  irValue = maxSensor.getIR();

  if (irValue < 50000) {
    bpm = 0;
    bpmAverage = 0;
    rateCount = 0;
    lastBeat = 0;
    return;
  }

  if (checkForBeat(irValue)) {
    unsigned long now = millis();

    if (lastBeat != 0) {
      unsigned long delta = now - lastBeat;
      bpm = 60000.0 / delta;

      if (bpm >= 40 && bpm <= 200) {
        rates[rateIndex] = (byte)bpm;
        rateIndex = (rateIndex + 1) % RATE_SIZE;

        if (rateCount < RATE_SIZE) {
          rateCount++;
        }

        int total = 0;

        for (byte i = 0; i < rateCount; i++) {
          total += rates[i];
        }

        bpmAverage = total / rateCount;
      }
    }

    lastBeat = now;
  }
}

void showOLED() {
  if (!oledOK) return;

  display.clearDisplay();
  display.setTextColor(SSD1306_WHITE);
  display.setTextSize(1);

  display.setCursor(0, 0);
  display.print("BPM: ");

  if (!maxOK) {
    display.print("MAX ERR");
  } else if (irValue < 50000) {
    display.print("--  Barmoq yoq");
  } else {
    display.print(bpmAverage);
  }

  // Bluetooth holati (o'ng yuqori burchak)
  if (bleConnected) {
    display.setCursor(116, 0);
    display.print("BT");
  }

  display.setCursor(0, 12);
  display.print("IR: ");
  display.print(irValue);

  display.setCursor(0, 25);
  display.print("A:");
  display.print(ax, 1);
  display.print(",");
  display.print(ay, 1);
  display.print(",");
  display.print(az, 1);

  display.setCursor(0, 38);
  display.print("G:");
  display.print(gx, 0);
  display.print(",");
  display.print(gy, 0);
  display.print(",");
  display.print(gz, 0);

  display.setCursor(0, 52);
  display.print("TEMP: ");
  display.print(temperature, 1);
  display.print(" C");

  display.display();
}

void setup() {
  Serial.begin(115200);
  delay(1000);

  Wire.begin(SDA_PIN, SCL_PIN);
  Wire.setClock(100000);
  Wire.setTimeOut(100);

  Serial.println("Tizim ishga tushmoqda...");

  // OLED
  oledOK = display.begin(SSD1306_SWITCHCAPVCC, OLED_ADDR);

  if (oledOK) {
    Serial.println("OLED OK");
  } else {
    Serial.println("OLED XATO");
  }

  // MPU-6050
  Wire.beginTransmission(MPU_ADDR);
  mpuOK = Wire.endTransmission() == 0;

  if (mpuOK) {
    writeMPU(0x6B, 0x00);
    writeMPU(0x1B, 0x00);
    writeMPU(0x1C, 0x00);
    Serial.println("MPU-6050 OK");
  } else {
    Serial.println("MPU-6050 XATO");
  }

  // MAX30102
  maxOK = maxSensor.begin(Wire, I2C_SPEED_STANDARD);

  if (maxOK) {
    maxSensor.setup(
      50,   // LED yorqinligi
      4,    // o'rtachalash
      2,    // Red + IR
      100,  // sample rate
      411,  // pulse width
      4096  // ADC range
    );

    maxSensor.setPulseAmplitudeRed(0x1F);
    maxSensor.setPulseAmplitudeGreen(0);

    Serial.println("MAX30102 OK");
  } else {
    Serial.println("MAX30102 XATO");
  }

  // BLE
  setupBLE();
}

void loop() {
  readMAX30102();

  if (millis() - lastMPUTime >= 100) {
    lastMPUTime = millis();

    if (mpuOK) {
      readMPU6050();
    }
  }

  if (millis() - lastDisplayTime >= 500) {
    lastDisplayTime = millis();
    showOLED();
  }

  // Telefonga har 1 soniyada JSON
  if (millis() - lastBleTime >= 1000) {
    lastBleTime = millis();
    if (bleConnected) {
      bleSendLine(buildJson());
    }
  }

  if (millis() - lastSerialTime >= 500) {
    lastSerialTime = millis();

    Serial.print("BPM=");
    Serial.print(bpmAverage);

    Serial.print(" IR=");
    Serial.print(irValue);

    Serial.print(" AX=");
    Serial.print(ax, 2);
    Serial.print(" AY=");
    Serial.print(ay, 2);
    Serial.print(" AZ=");
    Serial.print(az, 2);

    Serial.print(" GX=");
    Serial.print(gx, 1);
    Serial.print(" GY=");
    Serial.print(gy, 1);
    Serial.print(" GZ=");
    Serial.print(gz, 1);

    Serial.print(" TEMP=");
    Serial.println(temperature, 1);
  }

  delay(2);
}
