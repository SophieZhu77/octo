#include <Arduino.h>
#include <WiFi.h>
#include <WebServer.h>
#include <WiFiClientSecure.h>
#include <HTTPClient.h>
#include <ArduinoJson.h>
#include "esp_camera.h"
#include <driver/i2s.h>
#include <math.h>
#include <string.h>
#include <esp_heap_caps.h>
#include <freertos/FreeRTOS.h>
#include <freertos/task.h>
#include <freertos/semphr.h>
#include <edge-impulse-sdk/classifier/ei_run_classifier.h>

// ==========================================
// 1. HARDWARE PIN CONFIGURATION & NETWORK
// ==========================================
const char* ssid = "";
const char* password = "";

// Static IP, so the board always comes up at the same address the app is
// pointed at (esp32Ip in main_navigation.dart) instead of whatever your
// router's DHCP hands out that day.
//
// Defaults assume a typical home router at 192.168.1.1 on a 192.168.1.x
// network. If yours is different (e.g. 192.168.0.x or 10.0.0.x), check your
// router's admin page for its own IP (that's your gateway) and subnet, and
// update all four addresses below to match - localIP just needs to be an
// address on that same network that nothing else is using.
IPAddress localIP(192, 168, 1, 124);
IPAddress gateway(192, 168, 1, 1);
IPAddress subnet(255, 255, 255, 0);
IPAddress primaryDNS(8, 8, 8, 8);
IPAddress secondaryDNS(8, 8, 4, 4);

// Firebase Realtime Database - lets the app queue commands here when it
// can't reach this board directly over local WiFi (i.e. you're away from
// home). Fill this in with your own project's RTDB URL after running
// `flutterfire configure` / creating the Firebase project - it's shown on
// the Realtime Database tab of the Firebase console, looks like
// "https://octo-XXXXX-default-rtdb.firebaseio.com".
#define FIREBASE_DB_URL ""

// These were only ever meant for one-time hardware bring-up (confirming the
// motors/speaker were wired correctly the first time) - off by default now
// that's verified, since they draw real current (the motor test alone
// drives forward/backward for 2 seconds each) right at boot, on top of the
// camera and WiFi that also need power there. Set to 1 temporarily if you
// ever rewire something and want to re-test it.
#define RUN_STARTUP_DIAGNOSTICS 0

// Camera Pins (Freenove WROVER Pinout)
#define PWDN_GPIO_NUM    -1
#define RESET_GPIO_NUM   -1
#define XCLK_GPIO_NUM    21
#define SIOD_GPIO_NUM    26
#define SIOC_GPIO_NUM    27
#define Y9_GPIO_NUM      35
#define Y8_GPIO_NUM      34
#define Y7_GPIO_NUM      39
#define Y6_GPIO_NUM      36
#define Y5_GPIO_NUM      19
#define Y4_GPIO_NUM      18
#define Y3_GPIO_NUM       5
#define Y2_GPIO_NUM       4
#define VSYNC_GPIO_NUM   25
#define HREF_GPIO_NUM    23
#define PCLK_GPIO_NUM    22

// Audio Configuration (Shared on I2S_NUM_1)
#define AUDIO_I2S_PORT I2S_NUM_1
#define SAMPLE_RATE    16000
#define BUFFER_LEN     512

// Speaker Amplifier Pins (MAX98357A)
#define AMP_BCLK       13
#define AMP_LRC        12
#define AMP_DOUT        2

// Microphone Pins (INMP441)
#define MIC_BCLK       15
#define MIC_LRC        33
#define MIC_DIN        14

// L298N Motor Pins (GPIO 32 + RX GPIO 3)
#define MOTOR_IN1      32
#define MOTOR_IN2       3

WebServer server(80);

// Dedicated MJPEG stream server on its own port, matching the classic
// ESP32-CAM convention (and what the Flutter app's StreamTab tries first:
// http://<ip>:81/stream). Kept as a fully separate WebServer instance,
// serviced by its own FreeRTOS task below rather than from the main
// loop()'s server.handleClient() - an MJPEG connection blocks its handler
// for as long as the stream stays open, and if that ran on the same
// server/loop as /move, /status, /play_audio etc., opening the camera tab
// would freeze every other command until the video was closed.
WebServer streamServer(81);

// Runtime handle to the camera sensor's own controls (set by
// initAndTestCamera() once esp_camera_init() succeeds) - lets
// handleStreamRequest() temporarily drop resolution/quality for a smoother
// live feed while a viewer is connected, then restore full quality for
// /capture and the OCR-to-notes flow the rest of the time, instead of
// permanently sharing one compromise setting between two use cases that
// each want something different from it.
sensor_t *camSensor = nullptr;

enum I2SMode { MODE_NONE, MODE_SPEAKER, MODE_MIC };
I2SMode currentI2SMode = MODE_NONE;

// Guards every i2s_read()/i2s_write() call AND every setI2SMode() mode
// switch against each other. run_inference_task's wake-word listening loop
// runs on its own FreeRTOS task, continuously blocked inside i2s_read()
// waiting for the next chunk of mic data - completely independent of
// loop()/server.handleClient(), which is what actually handles /play_audio,
// /chime, and the Firebase remote "chime" command, all of which call
// setI2SMode(MODE_SPEAKER). Without this mutex, setI2SMode() can call
// i2s_driver_uninstall() on the very port run_inference_task is mid-read
// on, on a different core - a real "only works once" failure mode,
// since a read left hanging on a torn-down driver can leave that task
// stuck forever, silently killing wake-word detection until reboot, no
// matter how carefully every call site remembers to switch back to
// MODE_MIC afterward. Created in setup() before anything touches I2S.
SemaphoreHandle_t i2sMutex = NULL;

// State tracking for Birdle app polling
String lastDetectedWord = "none";
unsigned long lastDetectionTime = 0;

// ==========================================
// FULL-COMMAND AUDIO CAPTURE (post wake-word)
// ==========================================
// The wake-word classifier only ever hears a single word. To let the app
// route real commands ("add an event at 3pm", "how are you") through the
// ESP32's own mic instead of the phone's, we record a few seconds of raw
// audio right after "hello octo" is heard, buffer it in PSRAM (a WiFi-camera
// board like this one has plenty), and hand it to the app over HTTP for
// cloud speech-to-text. The same buffer/function also backs a manual
// on-demand recording endpoint for the app's mic button.
#define COMMAND_RECORD_SECONDS 5
#define COMMAND_SAMPLE_COUNT   (SAMPLE_RATE * COMMAND_RECORD_SECONDS)
#define COMMAND_BUFFER_BYTES   (COMMAND_SAMPLE_COUNT * sizeof(int16_t))

int16_t* commandAudioBuffer = nullptr;
size_t commandAudioLen = 0;         // bytes actually captured, ready to serve
volatile bool isRecordingCommand = false;
volatile bool recordingReady = false; // set once an auto (wake-word) capture is ready for /recording

// Forward declarations
void setI2SMode(I2SMode mode);
static int audio_get_data(size_t offset, size_t length, float *out_ptr);
void run_inference_task(void *pvParameters);
void recordCommandAudio();
void handleStreamRequest();
void streamServerTask(void *pvParameters);

// ==========================================
// 2. I2S DRIVER MANAGEMENT
// ==========================================
void setI2SMode(I2SMode mode) {
  if (currentI2SMode == mode) return;

  // Blocks until any in-flight i2s_read()/i2s_write() elsewhere (chiefly
  // run_inference_task's wake-word loop, on its own core) has finished,
  // so the driver never gets torn down out from under a call already in
  // progress against it.
  if (i2sMutex) xSemaphoreTake(i2sMutex, portMAX_DELAY);

  i2s_driver_uninstall(AUDIO_I2S_PORT);

  if (mode == MODE_SPEAKER) {
    i2s_config_t amp_config = {
      .mode = (i2s_mode_t)(I2S_MODE_MASTER | I2S_MODE_TX),
      .sample_rate = SAMPLE_RATE,
      .bits_per_sample = I2S_BITS_PER_SAMPLE_16BIT,
      // Every audio source feeding this (Google Cloud TTS at 16kHz mono,
      // and the locally-generated chime tones) is mono - was previously
      // configured as stereo (RIGHT_LEFT), which made the I2S peripheral
      // consume mono byte data at 2x the intended rate (expecting L+R
      // pairs but only getting one real channel's worth of content),
      // playing everything back sped up and pitch-shifted. This went
      // unnoticed until now because /play_audio only ever delivered a
      // handful of garbage bytes before the raw-body-read fix - too short
      // to hear the speed issue. MAX98357A is a mono amp anyway, so
      // ONLY_LEFT matches both the source data and the hardware.
      .channel_format = I2S_CHANNEL_FMT_ONLY_LEFT,
      .communication_format = I2S_COMM_FORMAT_STAND_I2S,
      .intr_alloc_flags = ESP_INTR_FLAG_LEVEL1,
      .dma_buf_count = 8,
      .dma_buf_len = 256,
      .use_apll = false,
      .tx_desc_auto_clear = true
    };
    i2s_pin_config_t amp_pins = {
      .bck_io_num = AMP_BCLK,
      .ws_io_num = AMP_LRC,
      .data_out_num = AMP_DOUT,
      .data_in_num = I2S_PIN_NO_CHANGE
    };
    i2s_driver_install(AUDIO_I2S_PORT, &amp_config, 0, NULL);
    i2s_set_pin(AUDIO_I2S_PORT, &amp_pins);
  } 
  else if (mode == MODE_MIC) {
    i2s_config_t mic_config = {
      .mode = (i2s_mode_t)(I2S_MODE_MASTER | I2S_MODE_RX),
      .sample_rate = EI_CLASSIFIER_FREQUENCY, // Configured via Edge Impulse model (16000Hz)
      .bits_per_sample = I2S_BITS_PER_SAMPLE_32BIT, // INMP441 raw input format
      // Confirmed via standalone hardware bring-up testing that this
      // specific mic module puts real audio on the RIGHT slot regardless
      // of L/R pin wiring (L/R -> GND, which per the datasheet should mean
      // LEFT, didn't hold up under test - ONLY_LEFT read consistent
      // silence while ONLY_RIGHT read strong, voice-responsive signal).
      .channel_format = I2S_CHANNEL_FMT_ONLY_RIGHT,
      .communication_format = I2S_COMM_FORMAT_I2S,
      .intr_alloc_flags = ESP_INTR_FLAG_LEVEL1,
      .dma_buf_count = 8,
      .dma_buf_len = 512,
      .use_apll = false
    };
    i2s_pin_config_t mic_pins = {
      .bck_io_num = MIC_BCLK,
      .ws_io_num = MIC_LRC,
      .data_out_num = I2S_PIN_NO_CHANGE,
      .data_in_num = MIC_DIN
    };
    i2s_driver_install(AUDIO_I2S_PORT, &mic_config, 0, NULL);
    i2s_set_pin(AUDIO_I2S_PORT, &mic_pins);
    i2s_zero_dma_buffer(AUDIO_I2S_PORT);
  }

  currentI2SMode = mode;

  if (i2sMutex) xSemaphoreGive(i2sMutex);
}

// Records ~COMMAND_RECORD_SECONDS of mic audio into commandAudioBuffer as
// 16-bit PCM (mono, 16kHz) - the same format Google Cloud Speech-to-Text
// expects, and the same raw-sample scaling the Edge Impulse pipeline uses
// in audio_get_data(), so both paths "hear" the mic identically. This is a
// fixed-duration capture with no silence detection: speak your command
// within this window after the wake word (or after tapping the mic button).
void recordCommandAudio() {
  if (!commandAudioBuffer) return;

  isRecordingCommand = true;
  setI2SMode(MODE_MIC);

  const size_t chunkSamples = 512;
  int32_t rawChunk[chunkSamples];
  size_t samplesCaptured = 0;

  while (samplesCaptured < COMMAND_SAMPLE_COUNT) {
    size_t bytesRead = 0;
    if (i2sMutex) xSemaphoreTake(i2sMutex, portMAX_DELAY);
    i2s_read(AUDIO_I2S_PORT, (void*)rawChunk, sizeof(rawChunk), &bytesRead, portMAX_DELAY);
    if (i2sMutex) xSemaphoreGive(i2sMutex);
    size_t samplesRead = bytesRead / sizeof(int32_t);

    for (size_t i = 0; i < samplesRead && samplesCaptured < COMMAND_SAMPLE_COUNT; i++) {
      commandAudioBuffer[samplesCaptured++] = (int16_t)(rawChunk[i] >> 11);
    }
  }

  commandAudioLen = samplesCaptured * sizeof(int16_t);
  isRecordingCommand = false;
}

// ==========================================
// 3. HARDWARE TEST FUNCTIONS
// ==========================================
void stopMotors() {
  digitalWrite(MOTOR_IN1, LOW);
  digitalWrite(MOTOR_IN2, LOW);
}

void testMotors() {
  Serial.println("\n--- 1. TESTING L298N MOTORS ---");
  Serial.println(" -> Driving Forward (2 Sec)...");
  digitalWrite(MOTOR_IN1, HIGH);
  digitalWrite(MOTOR_IN2, LOW);
  delay(2000);

  Serial.println(" -> Driving Backward (2 Sec)...");
  digitalWrite(MOTOR_IN1, LOW);
  digitalWrite(MOTOR_IN2, HIGH);
  delay(2000);

  Serial.println(" -> Stopping Motors...");
  stopMotors();
  Serial.println("Motor Test Complete.");
}

void testSpeakerTone() {
  Serial.println("\n--- 2. TESTING SPEAKER (MAX98357A) ---");
  setI2SMode(MODE_SPEAKER);

  Serial.println(" -> Playing 440 Hz Beep...");
  int16_t toneBuffer[256];
  size_t bytesWritten;

  for (int sec = 0; sec < 100; sec++) {
    for (int i = 0; i < 256; i++) {
      float sample = sin(2.0 * M_PI * 440.0 * i / SAMPLE_RATE);
      toneBuffer[i] = (int16_t)(sample * 10000);
    }
    i2s_write(AUDIO_I2S_PORT, toneBuffer, sizeof(toneBuffer), &bytesWritten, portMAX_DELAY);
  }
  Serial.println("✅ Speaker Test Complete.");
}

// ==========================================
// PET BEHAVIOR: DURATION-BASED MOVEMENT
// ==========================================
// Note on hardware limits: MOTOR_IN1/MOTOR_IN2 drive a single motor channel
// through the L298N (one motor, forward/backward/stop only - no separate
// left/right wheels, so there's no way to actually "turn" or "spin" with
// this wiring). "Dance" is a forward/backward wiggle within that constraint.
void motorForward(unsigned long durationMs) {
  digitalWrite(MOTOR_IN1, HIGH);
  digitalWrite(MOTOR_IN2, LOW);
  delay(durationMs);
  stopMotors();
}

void motorBackward(unsigned long durationMs) {
  digitalWrite(MOTOR_IN1, LOW);
  digitalWrite(MOTOR_IN2, HIGH);
  delay(durationMs);
  stopMotors();
}

void motorWiggle() {
  for (int i = 0; i < 3; i++) {
    motorForward(250);
    motorBackward(250);
  }
  stopMotors();
}

// Quick two-tone "boop-beep" played straight from the ESP32 itself (no
// round trip to the app/TTS needed) - used as instant feedback the moment
// the wake word is heard, before recording even starts.
void playChime() {
  setI2SMode(MODE_SPEAKER);

  int16_t toneBuffer[128];
  size_t bytesWritten;
  const float tones[2] = {880.0, 1318.5};

  for (int t = 0; t < 2; t++) {
    for (int cycle = 0; cycle < 20; cycle++) {
      for (int i = 0; i < 128; i++) {
        float sample = sin(2.0 * M_PI * tones[t] * i / SAMPLE_RATE);
        toneBuffer[i] = (int16_t)(sample * 8000);
      }
      // playChime() is called both from inside run_inference_task itself
      // (after wake-word detection) and from the HTTP/remote-command task
      // (handleChime(), checkRemoteCommands()) - the latter races against
      // run_inference_task's own i2s_read() loop the same way setI2SMode()
      // does, so this write needs the same guard.
      if (i2sMutex) xSemaphoreTake(i2sMutex, portMAX_DELAY);
      i2s_write(AUDIO_I2S_PORT, toneBuffer, sizeof(toneBuffer), &bytesWritten, portMAX_DELAY);
      if (i2sMutex) xSemaphoreGive(i2sMutex);
    }
  }

  // Hand the shared I2S port back to listening mode. playChime() is called
  // both from inside run_inference_task (where recordCommandAudio()
  // happens to restore MIC mode right after anyway) and from callers
  // outside it - handleChime() (the /chime HTTP endpoint) and the
  // Firebase remote "chime" command - which have nothing else to restore
  // it. Without this, the port is left stuck in SPEAKER/TX mode and the
  // wake-word task's i2s_read() calls start failing ("RX mode is not
  // enabled") from that point on, silently breaking wake word detection.
  setI2SMode(MODE_MIC);
}

// ==========================================
// REMOTE COMMAND QUEUE (Firebase Realtime Database)
// ==========================================
// Lets the app control this board from outside the house. The app tries a
// direct local HTTP call first (fast); only if that fails does it queue a
// command here instead. This board polls the queue on its own schedule -
// see checkRemoteCommands() below - executes whatever's pending, and
// deletes it once done. There's a real delay compared to local control
// (bounded by REMOTE_CHECK_INTERVAL_MS), so treat this as "send Octo a
// command from across town," not real-time driving.
//
// setInsecure() skips TLS certificate validation. That's a deliberate
// simplification for a hobby project - avoids having to track Google's
// root CA and update it if it rotates - but it does mean this connection
// isn't protected against a man-in-the-middle on the network path. Fine
// for a personal robot; swap in a pinned root cert if this ever needs to
// be more defensible than that.
const unsigned long REMOTE_CHECK_INTERVAL_MS = 5000;
const unsigned long HEARTBEAT_INTERVAL_MS = 30000;
// Only matters if WiFi timed out during setup() (see WIFI_CONNECT_TIMEOUT_MS
// there) - retries every 15s in the background so the board can still come
// online later without needing a full reboot, instead of being stuck
// offline for the rest of this power-on just because one association
// attempt happened to miss its window.
const unsigned long WIFI_RECONNECT_INTERVAL_MS = 15000;
unsigned long lastRemoteCheckMs = 0;
unsigned long lastHeartbeatMs = 0;
unsigned long lastWifiRetryMs = 0;

void executeRemoteCommand(const String& type, JsonObject payload) {
  if (type == "move") {
    String direction = payload["direction"] | "forward";
    long durationMs = payload["duration_ms"] | 600;
    durationMs = constrain(durationMs, 100, 3000);
    if (direction == "backward") {
      motorBackward((unsigned long)durationMs);
    } else {
      motorForward((unsigned long)durationMs);
    }
  } else if (type == "dance") {
    motorWiggle();
  } else if (type == "stop") {
    stopMotors();
  } else if (type == "chime") {
    playChime();
  }
}

void checkRemoteCommands() {
  if (WiFi.status() != WL_CONNECTED) return;

  WiFiClientSecure client;
  client.setInsecure();
  HTTPClient http;
  http.setTimeout(5000);

  if (!http.begin(client, String(FIREBASE_DB_URL) + "/octo_commands.json")) return;
  int code = http.GET();
  if (code != 200) {
    http.end();
    return;
  }

  String body = http.getString();
  http.end();
  if (body == "null" || body.length() < 3) return; // empty queue

  // Queue is small by design (commands only pile up here while this board
  // is offline), so a generous static buffer is plenty and avoids
  // fragmenting the heap with a dynamic allocation on every poll.
  StaticJsonDocument<4096> doc;
  DeserializationError err = deserializeJson(doc, body);
  if (err) {
    Serial.println("⚠️ Failed to parse remote command queue: " + String(err.c_str()));
    return;
  }

  for (JsonPair kv : doc.as<JsonObject>()) {
    const char* key = kv.key().c_str();
    JsonObject cmd = kv.value().as<JsonObject>();
    if (String(cmd["status"] | "") != "pending") continue;

    String type = cmd["type"] | "";
    JsonObject payload = cmd["payload"].as<JsonObject>();
    Serial.println("📡 Executing remote command: " + type);
    executeRemoteCommand(type, payload);

    // Remove it from the queue now that it's handled.
    WiFiClientSecure deleteClient;
    deleteClient.setInsecure();
    HTTPClient deleteHttp;
    deleteHttp.setTimeout(5000);
    String deleteUrl = String(FIREBASE_DB_URL) + "/octo_commands/" + key + ".json";
    if (deleteHttp.begin(deleteClient, deleteUrl)) {
      deleteHttp.sendRequest("DELETE");
      deleteHttp.end();
    }

    break; // one command per poll cycle keeps this simple and bounded
  }
}

void pushStatusHeartbeat() {
  if (WiFi.status() != WL_CONNECTED) return;

  WiFiClientSecure client;
  client.setInsecure();
  HTTPClient http;
  http.setTimeout(5000);

  if (!http.begin(client, String(FIREBASE_DB_URL) + "/octo_device/status.json")) return;
  http.addHeader("Content-Type", "application/json");
  // {".sv": "timestamp"} is Firebase's special value for "fill this in with
  // the server's clock" - works the same over plain REST as it does from
  // an SDK, and avoids this board needing to know the real time itself.
  http.PUT("{\"lastSeen\":{\".sv\":\"timestamp\"}}");
  http.end();
}

// ==========================================
// 4. EDGE IMPULSE AUDIO PIPELINE
// ==========================================
static int audio_get_data(size_t offset, size_t length, float *out_ptr) {
    size_t bytes_read = 0;
    int32_t *samples = (int32_t*)malloc(length * sizeof(int32_t));
    
    if (!samples) {
        return -1;
    }

    // Held for the duration of the read (not just a quick check-and-go) so
    // setI2SMode() can never uninstall the driver while this call is
    // in-flight against it - see the i2sMutex comment near currentI2SMode.
    if (i2sMutex) xSemaphoreTake(i2sMutex, portMAX_DELAY);
    i2s_read(AUDIO_I2S_PORT, (void*)samples, length * sizeof(int32_t), &bytes_read, portMAX_DELAY);
    if (i2sMutex) xSemaphoreGive(i2sMutex);
    size_t samples_read = bytes_read / sizeof(int32_t);

    for (size_t i = 0; i < samples_read; i++) {
        out_ptr[i] = (float)(samples[i] >> 11); 
    }

    free(samples);
    return 0;
}

void run_inference_task(void *pvParameters) {
  Serial.println("\n--- 3. INITIALIZING EDGE IMPULSE LISTENER ---");
  setI2SMode(MODE_MIC);

  signal_t signal;
  signal.total_length = EI_CLASSIFIER_DSP_INPUT_FRAME_SIZE;
  signal.get_data = &audio_get_data;

  Serial.println("✅ Edge Impulse Listening Task Active (Waiting for wake word)...");

  while (true) {
    ei_impulse_result_t result = { 0 };
    
    EI_IMPULSE_ERROR res = run_classifier(&signal, &result, false);
    
    if (res == EI_IMPULSE_OK) {
      for (size_t ix = 0; ix < EI_CLASSIFIER_LABEL_COUNT; ix++) {
        // Only the "hello_octo" class should ever set the trigger flag that
        // the app polls via /status - "noise" and "unknown" are classifier
        // background classes and must never fire the wake word action.
        // Lowered from 0.85 to 0.3 - hardware bring-up testing showed real
        // "hello octo" utterances landing around 0.74-0.82 even with the
        // mic channel now fixed and reading strong, clean signal, so 0.85
        // was too strict to ever reliably fire. 0.3 trades some false-
        // positive risk (a stray "noise"/"unknown" moment scoring hello_octo
        // that high) for actually triggering on real wake words - worth
        // watching how often it fires unprompted and raising this back up
        // if it's too trigger-happy in practice.
        if (strcmp(result.classification[ix].label, "hello_octo") == 0 &&
            result.classification[ix].value > 0.3) {
          Serial.printf("Wake Word Detected! Label: %s (Confidence: %.2f)\n",
                        result.classification[ix].label,
                        result.classification[ix].value);

          // Instant local feedback - no network round trip, so it's the
          // fastest possible acknowledgement that Octo heard you.
          playChime();

          // Capture whatever the user says right after the wake word
          // *before* flipping the trigger flag, so by the time the app
          // notices triggered=true via /status, /recording is already
          // ready to serve - no race between the two endpoints.
          recordCommandAudio();

          lastDetectedWord = String(result.classification[ix].label);
          lastDetectionTime = millis();
          recordingReady = true;
        }
      }
    }
    
    vTaskDelay(pdMS_TO_TICKS(10));
  }
}

void initAndTestCamera() {
  Serial.println("\n--- 4. TESTING CAMERA (OV2640) ---");
  camera_config_t config;
  config.ledc_channel = LEDC_CHANNEL_0;
  config.ledc_timer   = LEDC_TIMER_0;
  config.pin_d0       = Y2_GPIO_NUM;
  config.pin_d1       = Y3_GPIO_NUM;
  config.pin_d2       = Y4_GPIO_NUM;
  config.pin_d3       = Y5_GPIO_NUM;
  config.pin_d4       = Y6_GPIO_NUM;
  config.pin_d5       = Y7_GPIO_NUM;
  config.pin_d6       = Y8_GPIO_NUM;
  config.pin_d7       = Y9_GPIO_NUM;
  config.pin_xclk     = XCLK_GPIO_NUM;
  config.pin_pclk     = PCLK_GPIO_NUM;
  config.pin_vsync    = VSYNC_GPIO_NUM;
  config.pin_href     = HREF_GPIO_NUM;
  config.pin_sccb_sda = SIOD_GPIO_NUM;
  config.pin_sccb_scl = SIOC_GPIO_NUM;
  config.pin_pwdn     = PWDN_GPIO_NUM;
  config.pin_reset    = RESET_GPIO_NUM;
  // 20MHz, not the 10MHz this had before - the OV2640's internal readout
  // rate scales with XCLK, so halving it (as 10MHz does relative to the
  // usual 20MHz most ESP32-CAM examples run at) roughly halves how fast it
  // can actually produce frames, independent of anything on the network
  // side. This is the single biggest lever for the stream feeling choppy.
  config.xclk_freq_hz = 20000000;
  config.pixel_format = PIXFORMAT_JPEG;

  if (psramFound()) {
    // Boots at full quality (SVGA, quality 12) - this is what /capture and
    // the OCR-to-notes flow use, and those want maximum readable detail,
    // not the smaller/blurrier frames streaming smoothness wants. The
    // stream temporarily drops these two settings on its own (see
    // STREAM_FRAMESIZE/STREAM_JPEG_QUALITY in handleStreamRequest() below)
    // for exactly as long as a viewer is actually connected, then restores
    // them - so streaming and captures no longer have to compromise on the
    // same shared setting.
    config.frame_size = FRAMESIZE_SVGA;
    config.jpeg_quality = 12;
    config.fb_count = 2;
  } else {
    config.frame_size = FRAMESIZE_CIF;
    config.jpeg_quality = 12;
    config.fb_count = 1;
  }

  esp_err_t err = esp_camera_init(&config);
  if (err != ESP_OK) {
    Serial.printf("❌ Camera Init Failed: 0x%x\n", err);
    return;
  }

  // Handle to the sensor's own runtime controls (set_framesize/set_quality
  // etc.) - lets handleStreamRequest() temporarily trade quality for frame
  // rate only while actually streaming, without needing a second camera
  // config or re-running esp_camera_init().
  camSensor = esp_camera_sensor_get();

  camera_fb_t * fb = esp_camera_fb_get();
  if (!fb) {
    Serial.println("Camera Frame Grab Failed!");
  } else {
    Serial.printf("Camera Test Passed! Captured frame size: %u bytes\n", fb->len);
    esp_camera_fb_return(fb);
  }
}

// ==========================================
// 5. BIRDLE APP WEB SERVER ENDPOINTS
// ==========================================
// Plain liveness check - the app's StreamTab GETs "/" on port 80 first to
// decide whether the camera is reachable at all before it bothers pointing
// the video widget at :81/stream, and a browser visiting the bare IP hits
// this too. There was previously no handler for "/" at all, which is
// exactly the "request handler not found" / "not found" the ESP32 serial
// log and a browser were both reporting.
void handleRoot() {
  server.send(200, "text/plain", "Octo is online.");
}

// Classic multipart/x-mixed-replace MJPEG stream, written directly to the
// raw client socket (bypassing server.send()'s single-response model,
// since this response never actually ends while the client stays
// connected) - same technique Espressif's own CameraWebServer example
// uses. Blocks for the entire lifetime of the connection, which is exactly
// why this runs on streamServer/its own task rather than the port-80
// server: it would otherwise stall every /move, /status, /play_audio etc.
// request for as long as the video tab stayed open.
// Only while a stream is actually connected - VGA/quality 14 instead of
// the SVGA/quality 12 boot default, for the frame-rate reasons explained
// on initAndTestCamera()/the config block above. Restored immediately
// after the client disconnects so /capture and the OCR-to-notes flow are
// never left running at the lower streaming quality by accident.
const framesize_t STREAM_FRAMESIZE = FRAMESIZE_VGA;
const int STREAM_JPEG_QUALITY = 14;

void handleStreamRequest() {
  WiFiClient client = streamServer.client();
  if (!client) return;

  // Logged deliberately, on both ends of the connection - if the stream
  // keeps dropping, these two lines in the serial monitor are what tell us
  // whether it's actually closing cleanly (client disconnected, e.g. the
  // app backgrounded or a real network drop) versus the whole board
  // resetting mid-stream (a crash/watchdog reboot would show a totally
  // different serial log: a panic/backtrace, or the board's full boot
  // sequence printing again from "WiFi Connected!" onward).
  Serial.println("📷 Stream client connected");

  // Known, accepted limitation: these settings are shared hardware state,
  // not per-request - if /capture or a captureToNotes() scan happens to
  // land in the exact window a stream is also open, it'll get the lower
  // streaming quality instead of full quality. Rare in normal use (you're
  // either watching the feed or taking a photo, not both at once) and not
  // worth the complexity of a proper lock for a hobby project.
  if (camSensor) {
    camSensor->set_framesize(camSensor, STREAM_FRAMESIZE);
    camSensor->set_quality(camSensor, STREAM_JPEG_QUALITY);
  }

  // Deliberately no "Connection: close" header - this response never
  // actually ends while the client stays subscribed, so advertising it as
  // a closing connection is contradictory and some HTTP client
  // implementations special-case that header in ways that don't play well
  // with an intentionally-endless multipart body.
  client.print(
    "HTTP/1.1 200 OK\r\n"
    "Content-Type: multipart/x-mixed-replace; boundary=frame\r\n\r\n"
  );

  unsigned long frameCount = 0;
  while (client.connected()) {
    camera_fb_t *fb = esp_camera_fb_get();
    if (!fb) {
      delay(50);
      continue;
    }

    client.print("--frame\r\n");
    client.printf("Content-Type: image/jpeg\r\nContent-Length: %u\r\n\r\n", fb->len);
    client.write(fb->buf, fb->len);
    client.print("\r\n");

    esp_camera_fb_return(fb);
    frameCount++;

    if (!client.connected()) break;
    // ~20fps cap (was a tighter 30ms/~33fps) - eases sustained CPU/WiFi
    // load a bit, since this board is also running continuous audio
    // classification and the motor/command server at the same time.
    delay(50);
  }

  // Restore full quality for /capture and OCR now that nobody's watching
  // the live feed anymore.
  if (camSensor) {
    camSensor->set_framesize(camSensor, FRAMESIZE_SVGA);
    camSensor->set_quality(camSensor, 12);
  }

  Serial.printf("📷 Stream client disconnected after %lu frames\n", frameCount);
}

// Runs the stream server's own request loop on core 0 (the main loop()/
// motor-and-audio server and the Edge Impulse task both live on core 1),
// so a wide-open, indefinitely-blocking MJPEG connection here can never
// delay anything else this board is doing.
void streamServerTask(void *pvParameters) {
  streamServer.on("/stream", HTTP_GET, handleStreamRequest);
  streamServer.begin();
  Serial.println("📷 Stream server started on port 81");

  while (true) {
    streamServer.handleClient();
    vTaskDelay(pdMS_TO_TICKS(1));
  }
}

void handleCapture() {
  camera_fb_t * fb = esp_camera_fb_get();
  if (!fb) {
    server.send(500, "text/plain", "Camera capture failed");
    return;
  }
  server.setContentLength(fb->len);
  server.send(200, "image/jpeg", "");
  WiFiClient client = server.client();
  client.write(fb->buf, fb->len);
  esp_camera_fb_return(fb);
}

void handleMotorForward() {
  digitalWrite(MOTOR_IN1, HIGH);
  digitalWrite(MOTOR_IN2, LOW);
  server.send(200, "text/plain", "Motors Forward");
}

void handleMotorStop() {
  stopMotors();
  server.send(200, "text/plain", "Motors Stopped");
}

// Pet-behavior movement for the app's motor commands ("go forward", "back
// up", etc). Accepts direction=forward|backward and an optional duration_ms
// (clamped to a sane range so a bad/huge value from Gemini can't leave the
// motor running unattended). Blocks for the duration, same as the other
// motor handlers here - the app already treats these calls as fire-and-wait.
void handleMove() {
  String direction = server.hasArg("direction") ? server.arg("direction") : "forward";
  long durationMs = server.hasArg("duration_ms") ? server.arg("duration_ms").toInt() : 600;
  durationMs = constrain(durationMs, 100, 3000);

  if (direction == "backward") {
    motorBackward((unsigned long)durationMs);
  } else {
    motorForward((unsigned long)durationMs);
  }
  server.send(200, "text/plain", "OK");
}

// Playful little wiggle in place (forward/back x3) for "dance"/"good boy"
// type commands - the only "trick" a single-motor-channel robot can do.
void handleDance() {
  motorWiggle();
  server.send(200, "text/plain", "OK");
}

// On-demand chime, reused for anything the app wants to cue audibly besides
// the wake-word detection (e.g. timer going off).
void handleChime() {
  playChime();
  server.send(200, "text/plain", "OK");
}

// /play_audio used to be a plain server.on() handler using
// server.arg("plain") to get at the POSTed bytes. Root-caused why it only
// ever played a handful of bytes no matter how large the real clip was:
// the WebServer library builds that "plain" argument with
// `arg.value = String(plainBuf);` - a String(const char*) constructor,
// which determines the copy length via strlen(). Raw 16-bit PCM audio is
// full of 0x00 bytes by nature (silence, zero-crossings), so the first
// null byte anywhere in the clip silently truncates it right there - the
// library had actually already received the full clip correctly into its
// own buffer, this only broke when re-packaging it as a null-terminated
// C-string. Confirmed via logging: declared Content-Length=91680 but
// body.length()=7, with a genuine 200 response - not a network truncation
// or a bad header, just this specific conversion.
//
// The fix is to never let the payload pass through a String at all. The
// WebServer library has a separate "raw" handler mechanism built exactly
// for this - RequestHandler::canRaw()/raw() - which streams the body in
// fixed-size uint8_t chunks (HTTPRaw::buf) instead of buffering it into
// one big null-terminated string. Implementing that here as a small
// RequestHandler subclass, registered via server.addHandler() instead of
// server.on().
// Method signatures below match the RequestHandler base class as it
// actually exists in this project's pinned library version (WebServer
// 2.0.0, bundled with framework-arduinoespressif32 3.20017.241212) -
// confirmed against that exact version's source, NOT the latest
// arduino-esp32 master branch, which has a newer/different RequestHandler
// interface (extra WebServer& params on canHandle/canRaw, const String&
// instead of String by value) that caused the first attempt at this to
// fail to compile with "marked 'override', but does not override".
class PlayAudioRawHandler : public RequestHandler {
public:
  bool canHandle(HTTPMethod method, String uri) override {
    return method == HTTP_POST && uri == "/play_audio";
  }

  bool canRaw(String uri) override {
    return uri == "/play_audio";
  }

  void raw(WebServer &srv, String requestUri, HTTPRaw &raw) override {
    (void)requestUri;
    switch (raw.status) {
      case RAW_START: {
        _expectedLen = (size_t)srv.clientContentLength();
        _writePos = 0;
        _speakerActive = false;
        if (_expectedLen > 0) {
          // Switch to speaker mode and feed I2S directly as each TCP chunk
          // arrives, instead of buffering the whole clip into PSRAM first
          // and only calling i2s_write() once the entire upload finished.
          // That old approach meant total silence for however long the
          // WiFi transfer took - a real chunk of a second or more for a
          // longer spoken reply - before any sound started at all.
          // Streaming means playback starts on the first chunk or two
          // instead of waiting for the last one.
          setI2SMode(MODE_SPEAKER);
          _speakerActive = true;
        }
        break;
      }
      case RAW_WRITE: {
        if (_speakerActive && raw.currentSize > 0) {
          size_t bytesWritten = 0;
          if (i2sMutex) xSemaphoreTake(i2sMutex, portMAX_DELAY);
          i2s_write(AUDIO_I2S_PORT, raw.buf, raw.currentSize, &bytesWritten, portMAX_DELAY);
          if (i2sMutex) xSemaphoreGive(i2sMutex);
          _writePos += bytesWritten;
        }
        break;
      }
      case RAW_END: {
        _respond(srv);
        break;
      }
      case RAW_ABORTED: {
        Serial.println("⚠️ /play_audio: upload aborted mid-transfer");
        // Streaming writes straight to I2S as bytes arrive means the port
        // is already switched to speaker mode by the time an abort could
        // happen (unlike the old buffer-then-play approach, where nothing
        // touched I2S until the transfer had already finished) - so this
        // path needs the same mode restore RAW_END gets, or an aborted
        // upload permanently breaks wake-word listening until reboot.
        _restoreMicMode();
        break;
      }
    }
  }

  // WebServer::_handleRequest() calls _currentHandler->handle(*this, ...)
  // directly (this version has no process() indirection) - by the time
  // that happens, _parseRequest()'s raw loop above has already run to
  // completion and sent the real response via RAW_END/_respond(), so this
  // just needs to report "yes, handled" without doing anything further -
  // otherwise the library would additionally fall through to its
  // 404/notFound path on top of the response already sent.
  bool handle(WebServer &srv, HTTPMethod requestMethod, String requestUri) override {
    (void)srv;
    (void)requestMethod;
    (void)requestUri;
    return true;
  }

private:
  size_t _expectedLen = 0;
  size_t _writePos = 0;
  bool _speakerActive = false;

  void _restoreMicMode() {
    if (!_speakerActive) return;
    // Hand the shared I2S port back to listening mode. run_inference_task
    // runs continuously in the background expecting MODE_MIC/RX - without
    // this, the port stays stuck in SPEAKER/TX mode after every played
    // response, and the wake-word task's i2s_read() calls start failing
    // ("RX mode is not enabled") from here on, silently breaking wake
    // word detection until the next reboot.
    setI2SMode(MODE_MIC);
    _speakerActive = false;
  }

  void _respond(WebServer &srv) {
    Serial.printf("/play_audio: declared Content-Length=%u, streamed to I2S=%u\n",
                  (unsigned)_expectedLen, (unsigned)_writePos);

    _restoreMicMode();

    if (_writePos == 0) {
      srv.send(400, "text/plain", "No audio data received");
      return;
    }

    srv.send(200, "text/plain", "Played " + String(_writePos) + " bytes");
  }
};

PlayAudioRawHandler playAudioRawHandler;

void handleRecording() {
  // Serves the audio auto-captured right after the last "hello octo"
  // detection. The app polls /status to know something happened, then
  // calls this once to fetch what was said.
  if (!recordingReady || commandAudioBuffer == nullptr) {
    server.send(204, "text/plain", "No recording available");
    return;
  }

  server.setContentLength(commandAudioLen);
  server.send(200, "application/octet-stream", "");
  WiFiClient client = server.client();
  client.write((const uint8_t*)commandAudioBuffer, commandAudioLen);

  recordingReady = false; // consumed
}

void handleRecordNow() {
  // On-demand recording for the app's manual mic button (as opposed to the
  // wake-word-triggered path above). Blocks for COMMAND_RECORD_SECONDS and
  // returns the captured audio directly as the response body.
  if (isRecordingCommand) {
    server.send(503, "text/plain", "Already recording");
    return;
  }

  recordCommandAudio();

  server.setContentLength(commandAudioLen);
  server.send(200, "application/octet-stream", "");
  WiFiClient client = server.client();
  client.write((const uint8_t*)commandAudioBuffer, commandAudioLen);
}

void handleStatus() {
  // Check if a wake word was recognized within the last 3 seconds
  bool triggered = (millis() - lastDetectionTime < 3000);
  
  String jsonResponse = "{";
  jsonResponse += "\"triggered\":" + String(triggered ? "true" : "false") + ",";
  jsonResponse += "\"word\":\"" + lastDetectedWord + "\"";
  jsonResponse += "}";

  server.send(200, "application/json", jsonResponse);
  
  // Clear trigger flag after polling
  if (triggered) {
    lastDetectionTime = 0; 
  }
}

// ==========================================
// 6. SETUP AND LOOP
// ==========================================
void setup() {
  Serial.begin(115200);
  delay(1000);

  // Bumped whenever this file changes, so it's obvious from Serial output
  // alone whether a fresh build actually made it onto the board - this file
  // has no other way to tell, and stale/failed uploads have been a
  // recurring source of confusion during bring-up.
  Serial.println("BUILD: v3 - i2sMutex guards every I2S read/write/mode-switch against run_inference_task's background reads");

  // Created before anything touches I2S (including the diagnostics right
  // below, if RUN_STARTUP_DIAGNOSTICS is on) - see the i2sMutex comment
  // near currentI2SMode's declaration for why this exists: without it,
  // setI2SMode() can tear down the I2S driver out from under
  // run_inference_task's background i2s_read() loop mid-call, which can
  // leave that task permanently stuck and wake-word detection dead after
  // exactly one use.
  i2sMutex = xSemaphoreCreateMutex();

  // 1. Initialize GPIOs
  pinMode(MOTOR_IN1, OUTPUT);
  pinMode(MOTOR_IN2, OUTPUT);
  stopMotors();

  // 1b. Allocate the full-command audio buffer in PSRAM (a few hundred KB -
  // trivial there, but would be too much for this chip's internal RAM).
  commandAudioBuffer = (int16_t*) heap_caps_malloc(COMMAND_BUFFER_BYTES, MALLOC_CAP_SPIRAM);
  if (!commandAudioBuffer) {
    Serial.println("⚠️ Failed to allocate PSRAM buffer for command audio - /record and /recording will be unavailable.");
  }

  // 2. Connect Wi-Fi FIRST (static IP - see comment near the top of this
  // file), before the camera or any diagnostics run. WiFi association is
  // itself a real current-hungry moment, and on a single marginal battery
  // it's the one most likely to fail if it has to happen after other
  // power-hungry things have already drawn the supply down - a battery
  // sags temporarily after a heavy pulse and takes a moment to recover, so
  // asking it to also handle WiFi association right in the middle of that
  // recovery window was a big part of why this worked fine on USB
  // (effectively unlimited, always-fresh power) but not on a single 9V.
  // Connecting here first means WiFi gets first dibs on the freshest
  // power this board will ever have on a given boot.
  if (!WiFi.config(localIP, gateway, subnet, primaryDNS, secondaryDNS)) {
    Serial.println("⚠️ Static IP config failed - falling back to DHCP.");
  }

  // Bounded, not indefinite - this used to be a plain `while (not
  // connected) { wait forever }`, which was fine back when camera init ran
  // BEFORE this block (a stuck WiFi wait just meant you'd never see the
  // "WiFi Connected" line, but the camera had already turned on). Now that
  // camera init runs after this block, an unbounded wait here means a
  // WiFi association failure blocks EVERYTHING after it, including the
  // camera - exactly the "camera light doesn't come on at all" symptom.
  // 20s is enough for a normal association; if it's not connected by
  // then, move on anyway and let loop() below keep retrying in the
  // background instead of holding the whole board hostage to one radio
  // handshake.
  const unsigned long WIFI_CONNECT_TIMEOUT_MS = 20000;
  Serial.println("\nConnecting to WiFi...");
  WiFi.begin(ssid, password);
  unsigned long wifiWaitStart = millis();
  while (WiFi.status() != WL_CONNECTED && millis() - wifiWaitStart < WIFI_CONNECT_TIMEOUT_MS) {
    delay(500);
    Serial.print(".");
  }

  if (WiFi.status() == WL_CONNECTED) {
    Serial.println("\nWiFi Connected!");
    Serial.print("ESP32 IP Address: http://");
    Serial.println(WiFi.localIP());
  } else {
    Serial.println("\n⚠️ WiFi didn't connect within 20s - continuing boot anyway "
                    "(camera/servers/etc. still need to come up), loop() will keep "
                    "retrying WiFi in the background.");
  }

  // 3. Camera init - needed for actual operation (not just a diagnostic),
  // so it still runs every boot, just after WiFi now instead of before it -
  // and now unconditionally, whether or not WiFi actually connected above.
  initAndTestCamera();

  // 3b. Optional hardware bring-up diagnostics - see RUN_STARTUP_DIAGNOSTICS
  // near the top of this file for why these are off by default now.
  #if RUN_STARTUP_DIAGNOSTICS
    testMotors();
    testSpeakerTone();
  #endif

  // 4. Register Birdle App REST Endpoints
  server.on("/", HTTP_GET, handleRoot);
  server.on("/capture", HTTP_GET, handleCapture);
  server.on("/forward", HTTP_GET, handleMotorForward);
  server.on("/stop", HTTP_GET, handleMotorStop);
  server.on("/status", HTTP_GET, handleStatus);
  // Registered via addHandler(), not server.on(), so raw() gets called
  // with the body as fixed-size uint8_t chunks instead of being buffered
  // into a null-terminated String first - see PlayAudioRawHandler above
  // for why the String-based approach silently truncated real audio.
  server.addHandler(&playAudioRawHandler);
  server.on("/recording", HTTP_GET, handleRecording);
  server.on("/record", HTTP_POST, handleRecordNow);
  server.on("/move", HTTP_POST, handleMove);
  server.on("/dance", HTTP_POST, handleDance);
  server.on("/chime", HTTP_GET, handleChime);

  server.begin();
  Serial.println("🚀 Web Server started!");

  // 5. Start Edge Impulse background loop pinned to Core 1
  xTaskCreatePinnedToCore(
    run_inference_task,
    "EdgeImpulseTask",
    8192,
    NULL,
    1,
    NULL,
    1
  );

  // 6. Start the MJPEG stream server's request loop pinned to Core 0, kept
  // off Core 1 (loop()/EdgeImpulseTask above) for the reason explained on
  // handleStreamRequest()/streamServerTask() - it blocks for as long as a
  // client stays connected to the video feed.
  //
  // 16384 bytes of stack, not the 8192 EdgeImpulseTask uses above - that
  // number was just copied over when this task was first added and is
  // genuinely tight for what this one actually does: WebServer's own
  // request parsing plus WiFiClient plus the printf-based header
  // formatting in handleStreamRequest() all eat into task stack, and an
  // undersized stack here is a well-known cause of exactly the symptom
  // "the stream keeps randomly disconnecting" on ESP32 camera-streaming
  // projects - it doesn't always crash loudly, it can just silently
  // corrupt state and drop the connection.
  xTaskCreatePinnedToCore(
    streamServerTask,
    "StreamServerTask",
    16384,
    NULL,
    1,
    NULL,
    0
  );
}

void loop() {
  server.handleClient();

  // Background WiFi retry - only actually does anything while
  // disconnected, so this is a no-op the vast majority of the time. Covers
  // both "setup()'s WIFI_CONNECT_TIMEOUT_MS wait ran out before WiFi
  // finished associating" and a later drop mid-session.
  if (WiFi.status() != WL_CONNECTED) {
    unsigned long nowWifi = millis();
    if (nowWifi - lastWifiRetryMs >= WIFI_RECONNECT_INTERVAL_MS) {
      lastWifiRetryMs = nowWifi;
      Serial.println("📶 WiFi not connected - retrying...");
      WiFi.reconnect();
    }
  }

  // Both of these make a blocking outbound HTTPS call when their interval
  // elapses, which briefly delays server.handleClient() from servicing any
  // incoming local request. Kept short (5s HTTPClient timeout) and
  // infrequent (5-30s) so that stall stays small; if it ever becomes a
  // problem, move these onto their own FreeRTOS task the way the Edge
  // Impulse inference loop already is.
  unsigned long now = millis();
  if (now - lastRemoteCheckMs >= REMOTE_CHECK_INTERVAL_MS) {
    lastRemoteCheckMs = now;
    checkRemoteCommands();
  }
  if (now - lastHeartbeatMs >= HEARTBEAT_INTERVAL_MS) {
    lastHeartbeatMs = now;
    pushStatusHeartbeat();
  }
}