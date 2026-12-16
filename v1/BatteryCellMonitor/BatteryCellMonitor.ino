/*
 * BatteryCellMonitor.ino
 * Board: Arduino Nano (ATmega328P)
 * Baud Rate: 115200
 *
 * HARDWARE WIRING:
 * 1. Connect Arduino Nano '3V3' pin physically to the 'AREF' pin.
 *    WARNING: analogReference(EXTERNAL) is configured before any analogRead()
 *    to prevent internal shorting between AVCC and AREF.
 * 2. Connect Battery Pack Negative (Cell 1 -) to Arduino 'GND'.
 * 3. Connect Series Battery Taps 1..6 (via voltage dividers) to Analog Pins A1..A6:
 *      A1 = Tap 1 (Cell 1 +)
 *      A2 = Tap 2 (Cell 2 +)
 *      A3 = Tap 3 (Cell 3 +)
 *      A4 = Tap 4 (Cell 4 +)
 *      A5 = Tap 5 (Cell 5 +)
 *      A6 = Tap 6 (Cell 6 +)
 *
 * OUTPUT FORMAT (CSV Data Line):
 *   Cell1_V,Cell2_V,Cell3_V,Cell4_V,Cell5_V,Cell6_V,A1_V,A2_V,A3_V,A4_V,A5_V,A6_V
 *   (PC logger prepends the computer's wall-clock Timestamp to each line)
 *
 * SERIAL COMMANDS (for GUI & Calibration Wizard, 115200 baud, newline terminated):
 *   PAUSE                  - Pause periodic CSV output during calibration
 *   RESUME                 - Resume periodic CSV output
 *   READRAW                - Read oversampled ADC counts (0..1023) and calibrated V
 *   GETCAL                 - Print active EEPROM slot, sequence number, and m/b values
 *   CAL1 <mask> <voltage>  - Capture Point 1 for bitmask (1..63, bit0=A1 .. bit5=A6)
 *   CAL2 <mask> <voltage>  - Capture Point 2, compute linear fit, save to circular EEPROM
 *   RESETCAL <mask>        - Reset specified pins (1..63) to default 0-3.3V and save to EEPROM
 *   INTERVAL <ms>          - Set logging interval in ms (default 1000, min 100)
 */

#include <Arduino.h>
#include <EEPROM.h>

// --- Constants ---
const uint8_t NUM_CELLS = 6;
const uint8_t ANALOG_PINS[NUM_CELLS] = {A1, A2, A3, A4, A5, A6};
const float DEFAULT_VREF = 3.3f;
const float DEFAULT_SLOPE = DEFAULT_VREF / 1023.0f;
const float DEFAULT_OFFSET = 0.0f;

// Oversampling count per channel (64 samples reduces ADC noise by 8x)
const uint8_t OVERSAMPLE_COUNT = 64;

// --- Circular EEPROM Wear-Leveling Configuration ---
// ATmega328P has 1024 bytes of EEPROM.
// 16 slots * 64 bytes/slot = 1024 bytes.
const uint16_t EEPROM_MAGIC = 0xB477;
const uint8_t EEPROM_SLOT_SIZE = 64;
const uint8_t EEPROM_NUM_SLOTS = 16;

struct CalSlot {
  uint16_t magic;            // 2 bytes: 0xB477 when valid
  uint32_t seq;              // 4 bytes: Monotonically increasing write counter
  float slope[NUM_CELLS];    // 24 bytes: Linear gain (m) for A1..A6
  float offset[NUM_CELLS];   // 24 bytes: Linear offset (b) for A1..A6
  uint8_t calibratedMask;    // 1 byte: Bitmask (bits 0..5) for calibrated pins
  uint8_t reserved[7];       // 7 bytes: Padding to total 64 bytes
  uint16_t crc;              // 2 bytes: CRC-16 checksum of preceding 62 bytes
};

// Compile-time check that CalSlot is exactly 64 bytes
static_assert(sizeof(CalSlot) == 64, "CalSlot struct must be exactly 64 bytes");

// --- Runtime State ---
CalSlot activeCal;
int8_t activeSlotIndex = -1; // -1 if no EEPROM slot has been written yet

// Temporary Point 1 storage during 2-point calibration wizard
bool calPoint1Valid = false;
uint8_t calPoint1Mask = 0;
float calPoint1Voltage = 0.0f;
float calPoint1ADC[NUM_CELLS];

// Streaming timing
unsigned long sampleIntervalMs = 1000;
unsigned long lastSampleTimeMs = 0;
bool isPaused = false;
unsigned long pauseStartTimeMs = 0;
const unsigned long PAUSE_TIMEOUT_MS = 120000UL; // Auto-resume after 2 minutes if GUI disconnects

String serialBuffer = "";

// --- CRC-16 (CCITT / Modbus style) ---
uint16_t computeCRC16(const uint8_t *data, size_t length) {
  uint16_t crc = 0xFFFF;
  for (size_t i = 0; i < length; i++) {
    crc ^= (uint16_t)data[i];
    for (uint8_t b = 0; b < 8; b++) {
      if (crc & 0x0001) {
        crc = (crc >> 1) ^ 0xA001;
      } else {
        crc >>= 1;
      }
    }
  }
  return crc;
}

// --- Initialize Default Uncalibrated State (0 - 3.3V) ---
void setDefaultCalibration(uint8_t mask) {
  for (uint8_t i = 0; i < NUM_CELLS; i++) {
    if (mask & (1 << i)) {
      activeCal.slope[i] = DEFAULT_SLOPE;
      activeCal.offset[i] = DEFAULT_OFFSET;
      activeCal.calibratedMask &= ~(1 << i);
    }
  }
}

// --- Load Latest Valid Calibration Slot from Circular EEPROM ---
void loadCalibrationFromEEPROM() {
  activeCal.magic = EEPROM_MAGIC;
  activeCal.seq = 0;
  activeCal.calibratedMask = 0;
  memset(activeCal.reserved, 0, sizeof(activeCal.reserved));
  setDefaultCalibration(0x3F); // All 6 channels default to 0-3.3V

  uint32_t highestSeq = 0;
  int8_t bestSlot = -1;
  CalSlot candidate;

  for (uint8_t slot = 0; slot < EEPROM_NUM_SLOTS; slot++) {
    int addr = (int)slot * EEPROM_SLOT_SIZE;
    EEPROM.get(addr, candidate);

    if (candidate.magic == EEPROM_MAGIC) {
      uint16_t expectedCrc = computeCRC16((const uint8_t *)&candidate, sizeof(CalSlot) - sizeof(uint16_t));
      if (candidate.crc == expectedCrc) {
        if (bestSlot == -1 || candidate.seq > highestSeq) {
          highestSeq = candidate.seq;
          bestSlot = (int8_t)slot;
          activeCal = candidate;
        }
      }
    }
  }

  activeSlotIndex = bestSlot;
}

// --- Save Calibration to Next Slot in Circular EEPROM ---
uint8_t saveCalibrationToEEPROM() {
  uint8_t nextSlot = (activeSlotIndex < 0) ? 0 : (uint8_t)((activeSlotIndex + 1) % EEPROM_NUM_SLOTS);
  activeCal.magic = EEPROM_MAGIC;
  activeCal.seq += 1;
  memset(activeCal.reserved, 0, sizeof(activeCal.reserved));
  activeCal.crc = computeCRC16((const uint8_t *)&activeCal, sizeof(CalSlot) - sizeof(uint16_t));

  int addr = (int)nextSlot * EEPROM_SLOT_SIZE;
  EEPROM.put(addr, activeCal); // EEPROM.put uses update() to avoid unnecessary writes
  activeSlotIndex = (int8_t)nextSlot;
  return nextSlot;
}

// --- Oversampled Analog Read ---
float readOversampledADC(uint8_t channelIndex) {
  uint8_t pin = ANALOG_PINS[channelIndex];

  // Throwaway reads so the ADC mux and sample-and-hold capacitor settle
  analogRead(pin);
  delayMicroseconds(250);
  analogRead(pin);

  uint32_t sum = 0;
  for (uint8_t s = 0; s < OVERSAMPLE_COUNT; s++) {
    sum += (uint32_t)analogRead(pin);
  }
  return (float)sum / (float)OVERSAMPLE_COUNT;
}

// --- Measure All 6 Channels ---
void measureAllChannels(float rawADC[NUM_CELLS], float absVolts[NUM_CELLS], float cellVolts[NUM_CELLS]) {
  for (uint8_t i = 0; i < NUM_CELLS; i++) {
    rawADC[i] = readOversampledADC(i);
    absVolts[i] = (activeCal.slope[i] * rawADC[i]) + activeCal.offset[i];
  }

  // Cell 1 = A1, Cell N = A(N) - A(N-1)
  cellVolts[0] = absVolts[0];
  for (uint8_t i = 1; i < NUM_CELLS; i++) {
    cellVolts[i] = absVolts[i] - absVolts[i - 1];
  }
}

// --- Print One CSV Sample Line ---
void printDataSample() {
  float rawADC[NUM_CELLS];
  float absVolts[NUM_CELLS];
  float cellVolts[NUM_CELLS];

  measureAllChannels(rawADC, absVolts, cellVolts);

  // Print Cell1_V .. Cell6_V
  for (uint8_t i = 0; i < NUM_CELLS; i++) {
    Serial.print(cellVolts[i], 4);
    Serial.print(',');
  }
  // Print A1_V .. A6_V
  for (uint8_t i = 0; i < NUM_CELLS; i++) {
    Serial.print(absVolts[i], 4);
    if (i < NUM_CELLS - 1) {
      Serial.print(',');
    }
  }
  Serial.println();
}

// --- Print Active Calibration Metadata ---
void printCalibrationInfo() {
  Serial.print(F("#CAL_INFO,slot="));
  Serial.print(activeSlotIndex);
  Serial.print(F(",seq="));
  Serial.print(activeCal.seq);
  Serial.print(F(",mask="));
  Serial.print(activeCal.calibratedMask);
  for (uint8_t i = 0; i < NUM_CELLS; i++) {
    Serial.print(',');
    Serial.print(activeCal.slope[i], 7);
    Serial.print(',');
    Serial.print(activeCal.offset[i], 5);
  }
  Serial.println();
}

// --- Print Raw Oversampled Readings + Current Voltages ---
void printRawReadings() {
  float rawADC[NUM_CELLS];
  float absVolts[NUM_CELLS];
  float cellVolts[NUM_CELLS];
  measureAllChannels(rawADC, absVolts, cellVolts);

  Serial.print(F("#RAW"));
  for (uint8_t i = 0; i < NUM_CELLS; i++) {
    Serial.print(',');
    Serial.print(rawADC[i], 2);
  }
  for (uint8_t i = 0; i < NUM_CELLS; i++) {
    Serial.print(',');
    Serial.print(absVolts[i], 4);
  }
  Serial.println();
}

// --- Parse and Execute Serial Command ---
void processCommand(String cmd) {
  cmd.trim();
  if (cmd.length() == 0) return;

  if (cmd.equalsIgnoreCase("PAUSE")) {
    isPaused = true;
    pauseStartTimeMs = millis();
    Serial.println(F("#OK,PAUSED"));
    return;
  }

  if (cmd.equalsIgnoreCase("RESUME")) {
    isPaused = false;
    lastSampleTimeMs = millis();
    Serial.println(F("#OK,RESUMED"));
    return;
  }

  if (cmd.equalsIgnoreCase("GETCAL")) {
    printCalibrationInfo();
    return;
  }

  if (cmd.equalsIgnoreCase("READRAW")) {
    if (isPaused) pauseStartTimeMs = millis();
    printRawReadings();
    return;
  }

  if (cmd.startsWith("INTERVAL ")) {
    long ms = cmd.substring(9).toInt();
    if (ms >= 100 && ms <= 3600000L) {
      sampleIntervalMs = (unsigned long)ms;
      Serial.print(F("#OK,INTERVAL="));
      Serial.println(sampleIntervalMs);
    } else {
      Serial.println(F("#ERR,INVALID_INTERVAL"));
    }
    return;
  }

  if (cmd.startsWith("RESETCAL")) {
    uint8_t mask = 0x3F;
    int spaceIdx = cmd.indexOf(' ');
    if (spaceIdx > 0) {
      int parsedMask = cmd.substring(spaceIdx + 1).toInt();
      if (parsedMask > 0 && parsedMask <= 0x3F) {
        mask = (uint8_t)parsedMask;
      }
    }
    setDefaultCalibration(mask);
    uint8_t slot = saveCalibrationToEEPROM();
    Serial.print(F("#RESET_OK,slot="));
    Serial.print(slot);
    Serial.print(F(",seq="));
    Serial.print(activeCal.seq);
    Serial.print(F(",mask="));
    Serial.println(activeCal.calibratedMask);
    return;
  }

  if (cmd.startsWith("CAL1 ")) {
    if (isPaused) pauseStartTimeMs = millis();
    // Format: CAL1 <mask> <voltage>
    int firstSpace = cmd.indexOf(' ');
    int secondSpace = cmd.indexOf(' ', firstSpace + 1);
    if (firstSpace < 0 || secondSpace < 0) {
      Serial.println(F("#CAL_ERR,SYNTAX"));
      return;
    }
    int maskInt = cmd.substring(firstSpace + 1, secondSpace).toInt();
    float v1 = cmd.substring(secondSpace + 1).toFloat();
    if (maskInt <= 0 || maskInt > 0x3F) {
      Serial.println(F("#CAL_ERR,INVALID_MASK"));
      return;
    }

    calPoint1Mask = (uint8_t)maskInt;
    calPoint1Voltage = v1;
    for (uint8_t i = 0; i < NUM_CELLS; i++) {
      calPoint1ADC[i] = readOversampledADC(i);
    }
    calPoint1Valid = true;

    Serial.print(F("#CAL1_OK,mask="));
    Serial.print(calPoint1Mask);
    Serial.print(F(",v1="));
    Serial.print(calPoint1Voltage, 4);
    for (uint8_t i = 0; i < NUM_CELLS; i++) {
      Serial.print(',');
      Serial.print(calPoint1ADC[i], 2);
    }
    Serial.println();
    return;
  }

  if (cmd.startsWith("CAL2 ")) {
    if (isPaused) pauseStartTimeMs = millis();
    // Format: CAL2 <mask> <voltage>
    if (!calPoint1Valid) {
      Serial.println(F("#CAL_ERR,NO_POINT1"));
      return;
    }
    int firstSpace = cmd.indexOf(' ');
    int secondSpace = cmd.indexOf(' ', firstSpace + 1);
    if (firstSpace < 0 || secondSpace < 0) {
      Serial.println(F("#CAL_ERR,SYNTAX"));
      return;
    }
    int maskInt = cmd.substring(firstSpace + 1, secondSpace).toInt();
    float v2 = cmd.substring(secondSpace + 1).toFloat();
    uint8_t mask = (uint8_t)maskInt;

    if (mask == 0 || mask > 0x3F || mask != calPoint1Mask) {
      Serial.println(F("#CAL_ERR,MASK_MISMATCH"));
      return;
    }
    if (fabs(v2 - calPoint1Voltage) < 0.001f) {
      Serial.println(F("#CAL_ERR,SAME_VOLTAGE"));
      return;
    }

    float adc2[NUM_CELLS];
    for (uint8_t i = 0; i < NUM_CELLS; i++) {
      adc2[i] = readOversampledADC(i);
    }

    // Verify ADC delta is large enough on all target channels
    for (uint8_t i = 0; i < NUM_CELLS; i++) {
      if (mask & (1 << i)) {
        if (fabs(adc2[i] - calPoint1ADC[i]) < 2.0f) {
          Serial.print(F("#CAL_ERR,ADC_DELTA_TOO_SMALL_A"));
          Serial.println(i + 1);
          return;
        }
      }
    }

    // Compute slope (m) and offset (b) for each selected pin
    for (uint8_t i = 0; i < NUM_CELLS; i++) {
      if (mask & (1 << i)) {
        float m = (v2 - calPoint1Voltage) / (adc2[i] - calPoint1ADC[i]);
        float b = calPoint1Voltage - (m * calPoint1ADC[i]);
        activeCal.slope[i] = m;
        activeCal.offset[i] = b;
        activeCal.calibratedMask |= (1 << i);
      }
    }

    uint8_t savedSlot = saveCalibrationToEEPROM();
    calPoint1Valid = false;

    Serial.print(F("#CAL2_OK,slot="));
    Serial.print(savedSlot);
    Serial.print(F(",seq="));
    Serial.print(activeCal.seq);
    Serial.print(F(",mask="));
    Serial.println(activeCal.calibratedMask);
    return;
  }

  Serial.print(F("#ERR,UNKNOWN_CMD:"));
  Serial.println(cmd);
}

void setup() {
  // CRITICAL: Set EXTERNAL analog reference (3V3 wired to AREF) BEFORE any analogRead()
  analogReference(EXTERNAL);

  // Settle ADC with external reference
  for (uint8_t i = 0; i < NUM_CELLS; i++) {
    analogRead(ANALOG_PINS[i]);
  }

  Serial.begin(115200);
  serialBuffer.reserve(64);

  loadCalibrationFromEEPROM();

  Serial.println();
  Serial.print(F("#READY,BatteryCellMonitor,VREF=3.3V_EXT_AREF,slot="));
  Serial.print(activeSlotIndex);
  Serial.print(F(",seq="));
  Serial.print(activeCal.seq);
  Serial.print(F(",mask="));
  Serial.println(activeCal.calibratedMask);

  lastSampleTimeMs = millis();
}

void loop() {
  // Read incoming serial commands non-blockingly
  while (Serial.available() > 0) {
    char c = (char)Serial.read();
    if (c == '\n' || c == '\r') {
      if (serialBuffer.length() > 0) {
        processCommand(serialBuffer);
        serialBuffer = "";
      }
    } else if (serialBuffer.length() < 60) {
      serialBuffer += c;
    }
  }

  unsigned long now = millis();

  // Safety auto-resume if paused for too long
  if (isPaused && (now - pauseStartTimeMs >= PAUSE_TIMEOUT_MS)) {
    isPaused = false;
  }

  if (!isPaused && (now - lastSampleTimeMs >= sampleIntervalMs)) {
    lastSampleTimeMs = now;
    printDataSample();
  }
}
