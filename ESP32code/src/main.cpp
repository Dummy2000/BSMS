#include <Arduino.h>
#include <Wire.h>
#include <Adafruit_ADS1X15.h>
#include <BLEDevice.h>
#include <BLEServer.h>
#include <BLEUtils.h>
#include <BLE2902.h>
#include <SPI.h>
#include <SD.h>
#include <Preferences.h>
#include <atomic>
#include <esp_mac.h>

// ===== Serial-Ausgabe =====
// false → im Serial Monitor erscheint nur der SD-Karten-Status
// true  → alle Debug-Ausgaben (Samples, BLE, Init, ...) wieder aktiv
constexpr bool SERIAL_VERBOSE = false;
#define LOG_PRINTF(...)  do { if (SERIAL_VERBOSE) Serial.printf(__VA_ARGS__);  } while (0)
#define LOG_PRINTLN(...) do { if (SERIAL_VERBOSE) Serial.println(__VA_ARGS__); } while (0)

volatile uint8_t currentHR = 0;

// ===== UUIDs =====
#define SERVICE_UUID        "4fafc201-1fb5-459e-8fcc-c5c9c331914b"
#define CHARACTERISTIC_UUID "beb5483e-36e1-4688-b7f5-ea07361b26a8"

// ===== Pins =====
#if defined(ARDUINO_XIAO_ESP32S3)
// Seeed XIAO ESP32-S3
//   I²C (Wire default):  SDA = D4 (GPIO5), SCL = D5 (GPIO6)
//   SPI (SPI default):   SCK = D8 (GPIO7), MISO = D9 (GPIO8), MOSI = D10 (GPIO9)
constexpr uint8_t LO_PLUS_PIN  = D0;  // GPIO1
constexpr uint8_t LO_MINUS_PIN = D1;  // GPIO2
constexpr uint8_t SD_CS_PIN    = D3;  // GPIO4 – externes SD-Modul
// Hinweis: Beim Sense-Erweiterungsboard liegt SD-CS auf GPIO21 (= User-LED).
// Dann SD_CS_PIN = 21 setzen und USE_LED auf false.
constexpr bool    USE_LED      = true;
constexpr uint8_t LED_PIN      = LED_BUILTIN;  // GPIO21, gelb, active-low
constexpr bool    LED_ACTIVE_LOW = true;
#else
// Generisches ESP32 DevKit
constexpr uint8_t LO_PLUS_PIN  = 35;
constexpr uint8_t LO_MINUS_PIN = 36;
constexpr uint8_t SD_CS_PIN    = 5;
constexpr bool    USE_LED      = true;
constexpr uint8_t LED_PIN      = 2;
constexpr bool    LED_ACTIVE_LOW = false;
#endif

// ===== Zeitzone =====
// UTC-Offset des Handys in Minuten (inkl. Sommerzeit), schickt die App beim
// Verbinden. Nur für die lokale Uhrzeit im Serial-Log; Timestamps bleiben UTC.
// 0 (= UTC), bis die App ihn gesendet hat.
static volatile int32_t g_utcOffsetMin = 0;

// ===== Sampling =====
constexpr float SAMPLE_RATE_HZ        = 500.0f;
unsigned long   nextSampleTime;
constexpr unsigned long REFRACTORY_MS = 200;

// ===== ADS1115 =====
Adafruit_ADS1115 ads;
int16_t baseline = 13200;

// ===== BLE Globals =====
BLECharacteristic* pCharacteristic = nullptr;
bool deviceConnected = false;
char bleDeviceName[24] = "EKG-Holter";  // wird in setup() eindeutig gemacht

// ===== Mess-Status =====
// Nach dem Einschalten steht der ESP im Standby (misst nicht, schreibt nichts).
// Start (0x01) von der App → aktiv: sampeln, per BLE senden (falls verbunden)
// und auf SD schreiben. Jeder Start legt eine neue EKG_xxx.bin an.
// Ein BLE-Disconnect beendet die Messung NICHT – die SD-Aufzeichnung läuft als
// Backup weiter. Nur Standby (0x00) von der App stoppt sie und schließt die Datei.
//
// Der Zustand wird im NVS gespeichert: Startet der ESP während einer Messung
// neu (Brownout, Watchdog, ...), zeichnet er sofort in eine neue Datei weiter auf.
static volatile bool g_active = false;

// Befehl aus dem BLE-Callback (läuft in einem anderen Task). Ausgeführt wird er
// in loop(), damit SD und NVS nur aus einem Task angefasst werden.
// -1 = kein Befehl, 0 = Standby, 1 = Start. Der letzte Befehl gewinnt.
static std::atomic<int> g_pendingCmd{-1};

Preferences prefs;
constexpr const char* PREFS_NS         = "ekg";
constexpr const char* PREFS_KEY_ACTIVE = "active";

// ===== Zeit-Synchronisation =====
// Die App schickt beim Verbinden die aktuelle Uhrzeit (Unix-ms, 8 Byte LE).
// Damit werden boot-relative millis() in echte Timestamps umgerechnet.
static volatile uint64_t g_syncWallMs = 0;  // Uhrzeit vom App-Paket (Unix ms)
static volatile uint32_t g_syncBootMs = 0;  // millis() zum Sync-Zeitpunkt
static volatile bool     g_timeSynced = false;

inline uint64_t realTimestampMs(unsigned long now_ms) {
  if (!g_timeSynced) return (uint64_t)now_ms;
  return g_syncWallMs + (uint64_t)(now_ms - g_syncBootMs);
}

// ===== SD-Karte =====
File ekgFile;                 // nur während einer Messung geöffnet
char ekgFileName[20] = "";    // Name der aktuellen/letzten Aufnahme
bool sdCardReady = false;     // Karte erkannt und gemountet
uint64_t sdSizeMb = 0;
constexpr unsigned long FLUSH_INTERVAL_MS = 5000;
unsigned long lastFlushMs = 0;

// SD-Status wird periodisch wiederholt, damit man ihn auch sieht,
// wenn der Serial Monitor erst nach dem Boot verbunden wird.
constexpr unsigned long SD_STATUS_INTERVAL_MS = 2000;
unsigned long lastSdStatusMs = 0;
char sdStatusMsg[96] = "SD-Karte: noch nicht initialisiert";

void printSdStatus() {
  Serial.println(sdStatusMsg);
}

// ===== Batch-Konfiguration =====
constexpr uint8_t SAMPLES_PER_BATCH = 20;

struct __attribute__((packed)) EcgPacket {
  uint64_t timestamp_ms;   // Unix-Epoch ms (uint64) — Paketgröße = 51 Bytes
  uint8_t  hr_avg;
  uint8_t  sample_count;
  uint8_t  status_flags;
  int16_t  samples[SAMPLES_PER_BATCH];
};

constexpr uint8_t STATUS_LO_PLUS  = 0x01;
constexpr uint8_t STATUS_LO_MINUS = 0x02;

EcgPacket currentPacket;
uint8_t   batchIndex = 0;

struct EcgSample {
  uint64_t timestamp_ms;
  int16_t  adc_value;
  uint8_t  hr_avg;
  uint8_t  status;
};


// (NEU) LED setzen - kapselt die active-low-Logik
void setLed(bool on) {
  if (!USE_LED) return;
  digitalWrite(LED_PIN, (on != LED_ACTIVE_LOW) ? HIGH : LOW);
}


// ============================================================================
//  PAN-TOMPKINS PIPELINE
// ============================================================================

struct Biquad {
  float b0, b1, b2;
  float a1, a2;
  float x1, x2;
  float y1, y2;

  float process(float x) {
    float y = b0 * x + b1 * x1 + b2 * x2 - a1 * y1 - a2 * y2;
    x2 = x1; x1 = x;
    y2 = y1; y1 = y;
    return y;
  }
};

Biquad bandpass = {
  0.0305f, 0.0f, -0.0305f, -1.9347f, 0.9389f, 0, 0, 0, 0
};

float diffBuf[5] = {0};

float differentiate(float x) {
  diffBuf[4] = diffBuf[3];
  diffBuf[3] = diffBuf[2];
  diffBuf[2] = diffBuf[1];
  diffBuf[1] = diffBuf[0];
  diffBuf[0] = x;
  return 0.125f * (-diffBuf[4] - 2.0f * diffBuf[3] + 2.0f * diffBuf[1] + diffBuf[0]);
}

inline float square(float x) { return x * x; }

constexpr uint8_t MWI_WINDOW = 75;
float    mwiBuf[MWI_WINDOW] = {0};
uint8_t  mwiIdx = 0;
float    mwiSum = 0;

float integrate(float x) {
  mwiSum -= mwiBuf[mwiIdx];
  mwiBuf[mwiIdx] = x;
  mwiSum += x;
  mwiIdx = (mwiIdx + 1) % MWI_WINDOW;
  return mwiSum / MWI_WINDOW;
}

float SPKI = 0;
float NPKI = 0;
unsigned long lastPeakTime = 0;
unsigned long lastBeatTimeForRR = 0;
float hrSmoothed = 0;
float    candidatePeak = 0;
unsigned long candidateTime = 0;
bool     trackingPeak = false;

// Searchback buffer: 800 samples = 1.6 s at 500 Hz (3.2 KB)
constexpr uint16_t SB_SIZE = 800;
float    sbBuf[SB_SIZE]  = {0};
uint16_t sbHead           = 0;   // next-write position
uint32_t samplesSinceBeat = 0;   // samples since last confirmed beat
float    meanRrMs         = 0;   // exp-avg RR interval in ms
float    lastBeatMwi      = 0;   // MWI of last confirmed beat (T-wave check)
constexpr uint32_t SB_REFRACTORY = 100;  // samples = 200 ms

// MWI value k samples before the current one (k = 0 → current sample).
// k must be < SB_SIZE.
static inline float sbAt(uint32_t k) {
  return sbBuf[(sbHead + SB_SIZE - 1 - k) % SB_SIZE];
}

// Confirm a beat: update thresholds, HR, and searchback state.
static void confirmBeat(unsigned long beatTime, float mwiVal, bool fromSearchback = false) {
  // SPKI update: half weight for searchback peaks; cap at ×1.5 (normal) / ×1.3
  // (searchback) to prevent a single noise spike from inflating the threshold
  // so high that real R-peaks are missed for tens of seconds (Biomed Eng Online).
  float weight  = fromSearchback ? 0.0625f : 0.125f;
  float rawSpki = weight * mwiVal + (1.0f - weight) * SPKI;
  float maxSpki = fromSearchback ? SPKI * 1.3f : SPKI * 1.5f;
  SPKI = (rawSpki < maxSpki) ? rawSpki : maxSpki;
  if (lastBeatTimeForRR > 0) {
    unsigned long rr = beatTime - lastBeatTimeForRR;
    // Only use RR ≥ 250 ms (< 240 BPM). Shorter RRs are searchback/tracking
    // artefacts and would lock hrSmoothed at 220 via the EMA.
    if (rr >= 250) {
      meanRrMs = (meanRrMs == 0) ? (float)rr : 0.125f * rr + 0.875f * meanRrMs;
      uint16_t hrInst = (uint16_t)(60000UL / rr);
      if (hrInst >= 30 && hrInst <= 200) {
        // Pure EMA — no hard rejection window. Recovers from a bad estimate
        // within ~10 beats instead of getting permanently stuck.
        hrSmoothed = (hrSmoothed == 0) ? hrInst : 0.2f * hrInst + 0.8f * hrSmoothed;
        currentHR  = (uint8_t)hrSmoothed;
      }
    }
  }
  // Don't overwrite the T-wave reference with a searchback peak — it may be
  // a noise artefact and would cause genuine R-peaks to be rejected as T-waves.
  if (!fromSearchback) lastBeatMwi = mwiVal;
  lastBeatTimeForRR = beatTime;
  lastPeakTime      = beatTime;
  samplesSinceBeat  = 0;
}

void detectPeakPT(float mwiValue, unsigned long now_ms) {
  static unsigned long initStartTime = 0;
  static float initMaxMwi = 0;
  static uint32_t initCount = 0;
  static bool initialized = false;

  // ── Write MWI into searchback buffer ─────────────────────────────────────
  sbBuf[sbHead] = mwiValue;
  sbHead = (sbHead + 1) % SB_SIZE;
  samplesSinceBeat++;

  // ── 2-second initialisation ───────────────────────────────────────────────
  if (!initialized) {
    if (initStartTime == 0) initStartTime = now_ms;
    if (mwiValue > initMaxMwi) initMaxMwi = mwiValue;
    initCount++;
    if (now_ms - initStartTime >= 2000) {
      SPKI = initMaxMwi * 0.5f;   // 50 % of max → conservative signal estimate
      NPKI = initMaxMwi * 0.05f;  // 5 % of max → initial noise floor
      initialized = true;
      LOG_PRINTF("PT init: SPKI=%.0f NPKI=%.0f\n", SPKI, NPKI);
    }
    return;
  }

  // ── Active threshold decay ─────────────────────────────────────────────────
  // If no beat for > 1.5 × meanRR, decay BOTH thresholds at 5.75 %/s (PLOS ONE
  // 2016). Decaying SPKI alone is not enough: a noise burst can inflate NPKI
  // (via T-wave/refractory/sub-threshold updates) so that the threshold
  // 0.75·NPKI + 0.25·SPKI stays locked high — only restart would clear it.
  // Decaying both brings the whole threshold down so the signal is reacquired;
  // both recover automatically once beats resume.
  // decayGap in samples: meanRrMs/2 (2 ms/sample) × 1.5 = meanRrMs × 0.75.
  float decayGapSamples = (meanRrMs > 0) ? meanRrMs * 0.75f : 700.0f;
  if (samplesSinceBeat > decayGapSamples) {
    SPKI *= 0.99988f;  // ≈ 5.75 %/s at 500 Hz
    NPKI *= 0.99988f;
  }

  // ── HR timeout ─────────────────────────────────────────────────────────────
  // No beat for > 3 s (HR < 20 → implausible): clear HR so the app shows
  // "no value" instead of freezing on a stale reading. lastBeatTimeForRR is
  // zeroed to force a clean re-acquisition when the signal returns.
  if (lastBeatTimeForRR > 0 && (now_ms - lastBeatTimeForRR) > 3000) {
    currentHR         = 0;
    hrSmoothed        = 0;
    lastBeatTimeForRR = 0;
  }

  float threshold = NPKI + 0.25f * (SPKI - NPKI);

  // ── Searchback ────────────────────────────────────────────────────────────
  // If no beat for > 1.66 × meanRR, look back for a missed beat at 50 %
  // threshold. Window, in samples before the current one (k):
  //   k >= SB_REFRACTORY                     skip the newest 200 ms; normal
  //                                          tracking still handles them
  //   k <= samplesSinceBeat - SB_REFRACTORY  start 200 ms after the last beat,
  //                                          so its falling tail can't be
  //                                          picked again
  // Only a real local maximum counts (a maximum at the window edge is just the
  // slope of a neighbouring beat), and a candidate within 360 ms of the last
  // beat must pass the same T-wave check as normal tracking. Not while a peak
  // is being tracked: that stretch is handled below, and searching it here
  // could store the same beat twice.
  float expectedGapMs = (meanRrMs > 0) ? meanRrMs * 1.66f : 1500.0f;
  if (lastBeatTimeForRR > 0 && !trackingPeak &&
      (float)(now_ms - lastBeatTimeForRR) > expectedGapMs) {
    float halfThr = threshold * 0.5f;
    uint32_t kMax = (samplesSinceBeat > SB_REFRACTORY) ? samplesSinceBeat - SB_REFRACTORY : 0;
    if (kMax > SB_SIZE - 2) kMax = SB_SIZE - 2;  // k + 1 must still be buffered
    float    maxVal = halfThr;
    uint32_t bestK  = 0;
    bool     found  = false;
    for (uint32_t k = SB_REFRACTORY; k <= kMax; k++) {
      float v = sbAt(k);
      if (v <= maxVal) continue;
      if (v <= sbAt(k - 1) || v < sbAt(k + 1)) continue;  // not a local maximum
      unsigned long candTime = now_ms - k * 2UL;           // 2 ms/sample
      if (candTime - lastBeatTimeForRR < 360 && v < 0.5f * lastBeatMwi) continue;  // T wave
      maxVal = v;
      bestK  = k;
      found  = true;
    }
    if (found) {
      unsigned long beatTime = now_ms - bestK * 2UL;  // 2 ms/sample
      confirmBeat(beatTime, maxVal, true);            // fromSearchback = true
      samplesSinceBeat = bestK;                       // samples elapsed since found beat
    }
    // Re-read threshold (SPKI may have changed).
    threshold = NPKI + 0.25f * (SPKI - NPKI);
  }

  // ── Normal peak tracking ──────────────────────────────────────────────────
  if (mwiValue > threshold) {
    if (!trackingPeak || mwiValue > candidatePeak) {
      candidatePeak = mwiValue;
      candidateTime = now_ms;
    }
    trackingPeak = true;
  } else if (trackingPeak) {
    trackingPeak = false;
    bool refractoryOk = (candidateTime - lastPeakTime >= REFRACTORY_MS);
    if (refractoryOk) {
      // T-wave discrimination: within 360 ms of last beat AND < 50 % amplitude.
      bool isTWave = (lastBeatTimeForRR > 0) &&
                     (candidateTime - lastBeatTimeForRR < 360) &&
                     (candidatePeak < 0.5f * lastBeatMwi);
      if (isTWave) {
        NPKI = 0.125f * candidatePeak + 0.875f * NPKI;
      } else {
        confirmBeat(candidateTime, candidatePeak);
      }
    } else {
      NPKI = 0.125f * candidatePeak + 0.875f * NPKI;
    }
    candidatePeak = 0;
  }
}


// ============================================================================
//  Serial / BLE
// ============================================================================

void printSample(const EcgSample& s) {
  uint32_t hours, minutes, seconds, ms_part;
  if (g_timeSynced) {
    // Real wall-clock time: apply the phone's UTC offset, extract time-of-day
    int64_t  localMs = (int64_t)s.timestamp_ms + (int64_t)g_utcOffsetMin * 60000LL;
    uint64_t dayMs   = (uint64_t)(((localMs % 86400000LL) + 86400000LL) % 86400000LL);
    hours   = (uint32_t)(dayMs / 3600000ULL);
    minutes = (uint32_t)((dayMs % 3600000ULL) / 60000ULL);
    seconds = (uint32_t)((dayMs % 60000ULL)   / 1000ULL);
    ms_part = (uint32_t)(dayMs % 1000ULL);
  } else {
    // No sync yet: show elapsed time since boot
    uint64_t t = s.timestamp_ms;
    hours   = (uint32_t)(t / 3600000ULL);
    minutes = (uint32_t)((t % 3600000ULL) / 60000ULL);
    seconds = (uint32_t)((t % 60000ULL)   / 1000ULL);
    ms_part = (uint32_t)(t % 1000ULL);
  }

  const char* statusStr = "OK";
  if (s.status & STATUS_LO_PLUS && s.status & STATUS_LO_MINUS) statusStr = "BOTH-OFF";
  else if (s.status & STATUS_LO_PLUS)                          statusStr = "LO+OFF";
  else if (s.status & STATUS_LO_MINUS)                         statusStr = "LO-OFF";

  LOG_PRINTF("%02u:%02u:%02u.%03u,%d,%03u,%s\n",
                hours, minutes, seconds, ms_part, s.adc_value, s.hr_avg, statusStr);
}

// Empfängt Schreibzugriffe der Flutter-App:
//   8 Bytes  → Unix-Uhrzeit in ms (little-endian uint64) → Zeit-Sync
//   4 Bytes  → UTC-Offset des Handys in Minuten (little-endian int32)
//   1 Byte 0x01 → Start   (Messung + SD-Aufzeichnung in neuer Datei)
//   1 Byte 0x00 → Standby (Messung beenden, Datei schließen)
class MyCharCallbacks : public BLECharacteristicCallbacks {
  void onWrite(BLECharacteristic* pChar) override {
    std::string value = pChar->getValue();
    size_t      len   = value.length();
    const uint8_t* data = (const uint8_t*)value.data();

    if (len == 8) {
      uint64_t wallMs = 0;
      memcpy(&wallMs, data, 8);
      g_syncWallMs = wallMs;
      g_syncBootMs = (uint32_t)millis();
      g_timeSynced = true;
      LOG_PRINTF("Zeit synchronisiert: %llu ms (Unix-Epoch)\n", wallMs);
    } else if (len == 4) {
      int32_t offsetMin = 0;
      memcpy(&offsetMin, data, 4);
      if (offsetMin >= -14 * 60 && offsetMin <= 14 * 60) {  // gültige Zeitzonen
        g_utcOffsetMin = offsetMin;
        LOG_PRINTF("UTC-Offset: %ld min\n", (long)offsetMin);
      }
    } else if (len == 1) {
      if (data[0] == 0x01) {
        g_pendingCmd.store(1);   // Start – ausgeführt in loop()
      } else if (data[0] == 0x00) {
        g_pendingCmd.store(0);   // Standby – ausgeführt in loop()
      } else {
        LOG_PRINTF("Befehl empfangen: 0x%02X\n", data[0]);
      }
    }
  }
};

class MyServerCallbacks: public BLEServerCallbacks {
  void onConnect(BLEServer* pServer) override {
    deviceConnected = true;
    setLed(true);
    LOG_PRINTLN("Client connected");
  }
  void onDisconnect(BLEServer* pServer) override {
    deviceConnected = false;
    // Messung + SD-Aufzeichnung laufen bewusst weiter (Backup).
    setLed(false);
    LOG_PRINTLN("Client disconnected");
    BLEDevice::startAdvertising();
  }
};


// ============================================================================
//  SD-KARTEN-SETUP
// ============================================================================

String findNextFilename() {
  for (int i = 1; i < 1000; i++) {
    char buf[20];
    snprintf(buf, sizeof(buf), "/EKG_%03d.bin", i);
    if (!SD.exists(buf)) {
      return String(buf);
    }
  }
  return String("/EKG_999.bin");
}

// Mountet die SD-Karte (ohne Datei anzulegen). Gibt true zurück, wenn bereit.
bool setupSD() {
  if (sdCardReady) return true;

  if (!SD.begin(SD_CS_PIN)) {
    snprintf(sdStatusMsg, sizeof(sdStatusMsg), "SD-Karte: FEHLER - nicht gefunden!");
    printSdStatus();
    return false;
  }

  if (SD.cardType() == CARD_NONE) {
    SD.end();
    snprintf(sdStatusMsg, sizeof(sdStatusMsg), "SD-Karte: FEHLER - keine Karte erkannt!");
    printSdStatus();
    return false;
  }

  sdSizeMb    = SD.cardSize() / (1024 * 1024);
  sdCardReady = true;
  snprintf(sdStatusMsg, sizeof(sdStatusMsg),
           "SD-Karte: OK (%llu MB), Standby - keine Aufnahme", sdSizeMb);
  printSdStatus();
  return true;
}

// Legt die nächste freie EKG_xxx.bin an. Ohne Karte läuft die Messung trotzdem
// (nur BLE); beim nächsten Start wird erneut versucht, die Karte zu mounten.
void openNewRecordingFile() {
  if (!setupSD()) return;

  String filename = findNextFilename();
  snprintf(ekgFileName, sizeof(ekgFileName), "%s", filename.c_str());
  ekgFile = SD.open(filename, FILE_WRITE);
  if (!ekgFile) {
    snprintf(sdStatusMsg, sizeof(sdStatusMsg),
             "SD-Karte: gefunden (%llu MB), FEHLER - %s konnte nicht angelegt werden!",
             sdSizeMb, filename.c_str());
    printSdStatus();
    return;
  }

  snprintf(sdStatusMsg, sizeof(sdStatusMsg),
           "SD-Karte: OK (%llu MB), schreibe nach %s", sdSizeMb, filename.c_str());
  printSdStatus();
}

void closeRecordingFile() {
  if (!ekgFile) return;
  ekgFile.close();   // close() flusht die restlichen Daten
  snprintf(sdStatusMsg, sizeof(sdStatusMsg),
           "SD-Karte: OK (%llu MB), Standby - %s gespeichert",
           sdSizeMb, ekgFileName);
  printSdStatus();
}


// ============================================================================
//  MESSUNG STARTEN / STOPPEN
// ============================================================================

// Startet Messung + SD-Aufzeichnung. Läuft schon eine Messung, passiert nichts
// (z.B. wenn die App nach einem Reconnect noch einmal Start schickt).
void startMeasurement() {
  if (g_active) return;

  openNewRecordingFile();
  batchIndex     = 0;          // kein halbes Paket aus einer früheren Messung
  nextSampleTime = micros();   // Sample-Timer zurücksetzen (kein Burst)
  lastFlushMs    = millis();
  g_active       = true;
  prefs.putBool(PREFS_KEY_ACTIVE, true);
  LOG_PRINTLN("Messung gestartet (aktiv)");
}

// Beendet Messung + SD-Aufzeichnung (nur über den Standby-Befehl der App).
void stopMeasurement() {
  if (!g_active) return;

  g_active   = false;
  batchIndex = 0;
  closeRecordingFile();
  prefs.putBool(PREFS_KEY_ACTIVE, false);
  LOG_PRINTLN("Standby");
}


// ============================================================================
//  SETUP
// ============================================================================

void setup() {
  Serial.begin(921600);
#if ARDUINO_USB_CDC_ON_BOOT
  // USB-CDC: nicht blockieren, wenn kein PC angeschlossen ist
  // (sonst bricht das 500-Hz-Timing ein).
  Serial.setTxTimeoutMs(0);
#endif
  delay(500);
  LOG_PRINTLN("Start (ADS1115 + Pan-Tompkins + SD)...");

  // (NEU) LED-Pin konfigurieren, initial AUS
  if (USE_LED) pinMode(LED_PIN, OUTPUT);
  setLed(false);

  // ----- I²C + ADS1115 -----
  Wire.begin();
  Wire.setClock(400000);

  if (!ads.begin()) {
    LOG_PRINTLN("FEHLER: ADS1115 nicht gefunden!");
    while (1) { delay(1000); }
  }
  LOG_PRINTLN("ADS1115 gefunden.");

  ads.setGain(GAIN_ONE);
  ads.setDataRate(RATE_ADS1115_860SPS);
  ads.startADCReading(MUX_BY_CHANNEL[0], true);

  // ----- Lead-Off-Pins -----
  pinMode(LO_PLUS_PIN,  INPUT);
  pinMode(LO_MINUS_PIN, INPUT);

  // ----- Auto-Baseline -----
  LOG_PRINTLN("Kalibriere Baseline (0,5 s)...");
  long sum = 0;
  int  count = 0;
  unsigned long start = millis();
  while (millis() - start < 500) {
    sum += ads.getLastConversionResults();
    count++;
    delay(2);
  }
  if (count > 0) baseline = sum / count;
  LOG_PRINTF("Baseline: %d\n", baseline);

  // ----- SD-Karte (nur mounten, Datei erst beim Start) -----
  setupSD();

  // ----- Gespeicherter Mess-Status -----
  prefs.begin(PREFS_NS, false);
  const bool resumeAfterReset = prefs.getBool(PREFS_KEY_ACTIVE, false);

  // ----- BLE-Init -----
  // Eindeutiger Name aus den letzten 2 Bytes der Bluetooth-MAC, z.B.
  // "EKG-Holter-A1B2". So kann die App mehrere Geräte unterscheiden; die
  // Endung passt zur Geräte-ID (MAC), die Android in der App anzeigt.
  uint8_t btMac[6];
  esp_read_mac(btMac, ESP_MAC_BT);
  snprintf(bleDeviceName, sizeof(bleDeviceName), "EKG-Holter-%02X%02X",
           btMac[4], btMac[5]);

  BLEDevice::init(bleDeviceName);
  BLEDevice::setMTU(247);

  BLEServer* pServer = BLEDevice::createServer();
  pServer->setCallbacks(new MyServerCallbacks());

  BLEService* pService = pServer->createService(SERVICE_UUID);
  pCharacteristic = pService->createCharacteristic(
    CHARACTERISTIC_UUID,
    BLECharacteristic::PROPERTY_READ     |
    BLECharacteristic::PROPERTY_NOTIFY   |
    BLECharacteristic::PROPERTY_WRITE    |
    BLECharacteristic::PROPERTY_WRITE_NR
  );
  pCharacteristic->setCallbacks(new MyCharCallbacks());
  pCharacteristic->addDescriptor(new BLE2902());
  pService->start();

  BLEAdvertising* pAdvertising = BLEDevice::getAdvertising();
  pAdvertising->addServiceUUID(SERVICE_UUID);
  pAdvertising->setScanResponse(true);
  // Scan-Response nur mit dem Namen: Standardmäßig käme dort zusätzlich die
  // 128-Bit-UUID hinein (18 Bytes) – zusammen mit dem längeren Namen wird das
  // 31-Byte-Limit knapp und der Name würde ggf. gekürzt.
  BLEAdvertisementData scanResponse;
  scanResponse.setName(bleDeviceName);
  pAdvertising->setScanResponseData(scanResponse);
  BLEDevice::startAdvertising();

  LOG_PRINTF("BLE Advertising gestartet als '%s'\n", bleDeviceName);
  LOG_PRINTF("Paketgröße: %u Bytes\n", sizeof(EcgPacket));

  nextSampleTime = micros();
  lastFlushMs = millis();
  lastSdStatusMs = millis();

  // War vor dem Reset eine Messung aktiv (kein Standby gedrückt)? Dann sofort
  // weiter aufzeichnen. Bis die App wieder verbindet, sind die Timestamps
  // boot-relativ (keine Uhrzeit vom Handy).
  if (resumeAfterReset) {
    LOG_PRINTLN("Messung war vor dem Reset aktiv - wird fortgesetzt");
    startMeasurement();
  }
}


// ============================================================================
//  LOOP
// ============================================================================

void loop() {
  // SD-Status periodisch wiederholen (auch im Standby)
  if (millis() - lastSdStatusMs >= SD_STATUS_INTERVAL_MS) {
    lastSdStatusMs = millis();
    printSdStatus();
  }

  // Befehl von der App (Start/Standby) ausführen
  const int cmd = g_pendingCmd.exchange(-1);
  if (cmd == 1)      startMeasurement();
  else if (cmd == 0) stopMeasurement();

  // Standby: nicht sampeln/senden/schreiben; BLE bleibt im Hintergrund verbindbar.
  if (!g_active) {
    delay(10);
    return;
  }

  if ((long)(micros() - nextSampleTime) >= 0) {
    nextSampleTime += 2000;   // 500 SPS

    int16_t adcValue = ads.getLastConversionResults();
    unsigned long now_ms = millis();

    float x   = (float)adcValue - (float)baseline;
    float bp  = bandpass.process(x);
    float dx  = differentiate(bp);
    float sq  = square(dx);
    float mwi = integrate(sq);
    detectPeakPT(mwi, now_ms);

    uint8_t status = 0;
    if (digitalRead(LO_PLUS_PIN))  status |= STATUS_LO_PLUS;
    if (digitalRead(LO_MINUS_PIN)) status |= STATUS_LO_MINUS;

    if (batchIndex == 0) {
      currentPacket.timestamp_ms = realTimestampMs(now_ms);
      currentPacket.status_flags = status;
    }

    currentPacket.samples[batchIndex] = adcValue;
    batchIndex++;

    if (SERIAL_VERBOSE && batchIndex == 1) {
      EcgSample s;
      s.timestamp_ms = currentPacket.timestamp_ms;
      s.adc_value    = adcValue;
      s.hr_avg       = currentHR;
      s.status       = status;
      printSample(s);
    }

    if (batchIndex >= SAMPLES_PER_BATCH) {
      currentPacket.hr_avg       = currentHR;
      currentPacket.sample_count = SAMPLES_PER_BATCH;

      if (deviceConnected) {
        pCharacteristic->setValue((uint8_t*)&currentPacket, sizeof(currentPacket));
        pCharacteristic->notify();
      }

      if (ekgFile) {
        ekgFile.write((uint8_t*)&currentPacket, sizeof(currentPacket));
        if (now_ms - lastFlushMs >= FLUSH_INTERVAL_MS) {
          ekgFile.flush();
          lastFlushMs = now_ms;
        }
      }

      batchIndex = 0;
    }
  }
}