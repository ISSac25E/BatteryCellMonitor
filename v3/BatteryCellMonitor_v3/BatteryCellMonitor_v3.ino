/*
 * BatteryCellMonitor_v3.ino
 * Version: 3.0
 * Board: Arduino Nano (ATmega328P, 16 MHz)
 * Baud Rate: 115200
 *
 * V3 IMPROVEMENTS OVER V2:
 * 1. Reversed Cell Tap Input Order (A6 -> A1) WITH ZERO RECALIBRATION NEEDED:
 *    - Physical pin calibration in EEPROM remains strictly indexed by physical pin:
 *        EEPROM index 0 = physical A1
 *        EEPROM index 1 = physical A2
 *        EEPROM index 2 = physical A3
 *        EEPROM index 3 = physical A4
 *        EEPROM index 4 = physical A5
 *        EEPROM index 5 = physical A6
 *    - Logical cell series taps now map in reverse physical pin order:
 *        Cell 1 = A6          (lowest cell, negative on GND)
 *        Cell 2 = A5 - A6
 *        Cell 3 = A4 - A5
 *        Cell 4 = A3 - A4
 *        Cell 5 = A2 - A3
 *        Cell 6 = A1 - A2     (top cell, pack positive on A1)
 *    - Existing v1/v2 circular EEPROM calibration slots load automatically without
 *      needing to recalibrate a single pin!
 * 2. Retains all V2 improvements:
 *    - Bidirectional Interleaved Round-Robin Burst Sampling (A1->A6 + A6->A1) to
 *      eliminate phantom cell spikes during sharp load transients.
 *    - 250 kHz ADC clock (Prescaler 64) for full 10-bit accuracy at half the skew.
 *    - 1000 ms power-on default for seamless compatibility with v1/v2/v3 PC tools
 *      (v2/v3 GUI automatically sets 100 ms / 10 Hz or user-selected rate on connect).
 *    - 16-slot x 64-byte circular EEPROM wear-leveling with CRC-16.
 *
 * OUTPUT FORMAT (CSV Data Line):
 *   Cell1_V,Cell2_V,Cell3_V,Cell4_V,Cell5_V,Cell6_V,A1_V,A2_V,A3_V,A4_V,A5_V,A6_V
 *   (Note: A1_V..A6_V are always reported in physical pin order A1..A6)
 */

#include <Arduino.h>
#include <EEPROM.h>

// --- Constants ---
const uint8_t NUM_CELLS = 6;

// Physical pin array: ALWAYS index 0=A1 .. index 5=A6 so EEPROM calibration stays per physical pin
const uint8_t ANALOG_PINS[NUM_CELLS] = {A1, A2, A3, A4, A5, A6};

// Logical tap order for series cells (Cell 1 -> Cell 6):
// Tap 1 (Cell 1) = physical A6 (index 5) ... Tap 6 (Pack +) = physical A1 (index 0)
const uint8_t CELL_TAP_PIN_INDEX[NUM_CELLS] = {5, 4, 3, 2, 1, 0};

const float DEFAULT_VREF = 3.3f;
const float DEFAULT_SLOPE = DEFAULT_VREF / 1023.0f;
const float DEFAULT_OFFSET = 0.0f;

// Bidirectional sweep pairs per sample:
// 8 pairs = 8 forward (A1..A6) + 8 reverse (A6..A1) = 16 interleaved samples/channel (~10.8 ms total)
uint8_t burstPairs = 8;
const uint8_t CAL_BURST_PAIRS = 32; // 64 interleaved samples/channel during calibration

// --- Circular EEPROM Wear-Leveling Configuration (100% Identical to V1/V2) ---
const uint16_t EEPROM_MAGIC = 0xB477;
const uint8_t EEPROM_SLOT_SIZE = 64;
const uint8_t EEPROM_NUM_SLOTS = 16;

struct CalSlot {
  uint16_t magic;            // 2 bytes: 0xB477 when valid
  uint32_t seq;              // 4 bytes: Monotonically increasing write counter
  float slope[NUM_CELLS];    // 24 bytes: Linear gain (m) for physical A1..A6
  float offset[NUM_CELLS];   // 24 bytes: Linear offset (b) for physical A1..A6
  uint8_t calibratedMask;    // 1 byte: Bitmask (bit 0=A1 .. bit 5=A6)
  uint8_t reserved[7];       // 7 bytes: Padding to total 64 bytes
  uint16_t crc;              // 2 bytes: CRC-16 checksum of preceding 62 bytes
};

static_assert(sizeof(CalSlot) == 64, "CalSlot struct must be exactly 64 bytes");

// --- Runtime State ---
CalSlot activeCal;
int8_t activeSlotIndex = -1;

// Temporary Point 1 storage during 2-point calibration wizard
bool calPoint1Valid = false;
uint8_t calPoint1Mask = 0;
float calPoint1Voltage = 0.0f;
float calPoint1ADC[NUM_CELLS];

// Streaming timing (1000 ms default for v1 GUI compatibility; v2/v3 GUI sets 100 ms / 10 Hz on connect)
unsigned long sampleIntervalMs = 1000;
unsigned long lastSampleTimeMs = 0;
bool isPaused = false;
unsigned long pauseStartTimeMs = 0;
const unsigned long PAUSE_TIMEOUT_MS = 120000UL;

String serialBuffer = "";

// --- CRC-16 (Modbus / CCITT style, identical to V1/V2) ---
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
  setDefaultCalibration(0x3F);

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
  EEPROM.put(addr, activeCal);
  activeSlotIndex = (int8_t)nextSlot;
  return nextSlot;
}

// --- Bidirectional Interleaved Round-Robin Burst ADC Read ---
void readBurstInterleaved(uint8_t numPairs, float rawADC[NUM_CELLS]) {
  uint32_t sums[NUM_CELLS] = {0, 0, 0, 0, 0, 0};

  for (uint8_t p = 0; p < numPairs; p++) {
    // Forward sweep: physical A1 -> A6
    for (uint8_t i = 0; i < NUM_CELLS; i++) {
      uint8_t pin = ANALOG_PINS[i];
      (void)analogRead(pin); // 1st read settles ADC mux & S&H cap (~52 us)
      sums[i] += (uint32_t)analogRead(pin);
    }
    // Reverse sweep: physical A6 -> A1
    for (int8_t i = NUM_CELLS - 1; i >= 0; i--) {
      uint8_t pin = ANALOG_PINS[i];
      (void)analogRead(pin); // 1st read settles ADC mux & S&H cap (~52 us)
      sums[i] += (uint32_t)analogRead(pin);
    }
  }

  float divisor = (float)(numPairs * 2);
  for (uint8_t i = 0; i < NUM_CELLS; i++) {
    rawADC[i] = (float)sums[i] / divisor;
  }
}

// --- Measure All 6 Physical Pins & Compute Reversed-Order Cell Differences ---
void measureAllChannels(uint8_t numPairs, float rawADC[NUM_CELLS], float absVolts[NUM_CELLS], float cellVolts[NUM_CELLS]) {
  readBurstInterleaved(numPairs, rawADC);

  // Apply per-physical-pin calibration (index 0=A1 .. index 5=A6)
  for (uint8_t i = 0; i < NUM_CELLS; i++) {
    absVolts[i] = (activeCal.slope[i] * rawADC[i]) + activeCal.offset[i];
  }

  // Compute individual cell voltages using CELL_TAP_PIN_INDEX (A6=Cell 1 .. A1=Cell 6)
  cellVolts[0] = absVolts[CELL_TAP_PIN_INDEX[0]];
  for (uint8_t c = 1; c < NUM_CELLS; c++) {
    cellVolts[c] = absVolts[CELL_TAP_PIN_INDEX[c]] - absVolts[CELL_TAP_PIN_INDEX[c - 1]];
  }
}

// --- Print One CSV Sample Line ---
void printDataSample() {
  float rawADC[NUM_CELLS];
  float absVolts[NUM_CELLS];
  float cellVolts[NUM_CELLS];

  measureAllChannels(burstPairs, rawADC, absVolts, cellVolts);

  // Print Cell1_V .. Cell6_V
  for (uint8_t i = 0; i < NUM_CELLS; i++) {
    Serial.print(cellVolts[i], 4);
    Serial.print(',');
  }
  // Print physical A1_V .. A6_V
  for (uint8_t i = 0; i < NUM_CELLS; i++) {
    Serial.print(absVolts[i], 4);
    if (i < NUM_CELLS - 1) {
      Serial.print(',');
    }
  }
  Serial.println();
}

// --- Print Active Calibration Metadata (Per Physical Pin A1..A6) ---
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

// --- Print Raw Interleaved Readings + Current Voltages (Per Physical Pin A1..A6) ---
void printRawReadings() {
  float rawADC[NUM_CELLS];
  float absVolts[NUM_CELLS];
  float cellVolts[NUM_CELLS];
  measureAllChannels(CAL_BURST_PAIRS, rawADC, absVolts, cellVolts);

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
    if (ms >= 25 && ms <= 3600000L) {
      sampleIntervalMs = (unsigned long)ms;
      Serial.print(F("#OK,INTERVAL="));
      Serial.println(sampleIntervalMs);
    } else {
      Serial.println(F("#ERR,INVALID_INTERVAL"));
    }
    return;
  }

  if (cmd.startsWith("BURST ")) {
    long pairs = cmd.substring(6).toInt();
    if (pairs >= 1 && pairs <= 32) {
      burstPairs = (uint8_t)pairs;
      Serial.print(F("#OK,BURST="));
      Serial.println(burstPairs);
    } else {
      Serial.println(F("#ERR,INVALID_BURST"));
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
    readBurstInterleaved(CAL_BURST_PAIRS, calPoint1ADC);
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
    readBurstInterleaved(CAL_BURST_PAIRS, adc2);

    for (uint8_t i = 0; i < NUM_CELLS; i++) {
      if (mask & (1 << i)) {
        if (fabs(adc2[i] - calPoint1ADC[i]) < 2.0f) {
          Serial.print(F("#CAL_ERR,ADC_DELTA_TOO_SMALL_A"));
          Serial.println(i + 1);
          return;
        }
      }
    }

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

  // Set ADC prescaler to 64 (16 MHz / 64 = 250 kHz ADC clock -> ~52 us/conversion)
  ADCSRA = (ADCSRA & ~((1 << ADPS2) | (1 << ADPS1) | (1 << ADPS0))) | (1 << ADPS2) | (1 << ADPS1);

  for (uint8_t i = 0; i < NUM_CELLS; i++) {
    analogRead(ANALOG_PINS[i]);
  }

  Serial.begin(115200);
  serialBuffer.reserve(64);

  loadCalibrationFromEEPROM();

  Serial.println();
  Serial.print(F("#READY,BatteryCellMonitor_v3,ORDER=A6_TO_A1,VREF=3.3V_EXT_AREF,INTERVAL="));
  Serial.print(sampleIntervalMs);
  Serial.print(F(",BURST="));
  Serial.print(burstPairs);
  Serial.print(F(",slot="));
  Serial.print(activeSlotIndex);
  Serial.print(F(",seq="));
  Serial.print(activeCal.seq);
  Serial.print(F(",mask="));
  Serial.println(activeCal.calibratedMask);

  lastSampleTimeMs = millis();
}

void loop() {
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

  if (isPaused && (now - pauseStartTimeMs >= PAUSE_TIMEOUT_MS)) {
    isPaused = false;
  }

  if (!isPaused && (now - lastSampleTimeMs >= sampleIntervalMs)) {
    lastSampleTimeMs = now;
    printDataSample();
  }
}
