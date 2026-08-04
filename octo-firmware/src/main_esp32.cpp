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

// wifi config

const char* ssid = "";
const char* password = "";

// default to static ip
IPAddress localIP(192, 168, 1, 124);
IPAddress gateway(192, 168, 1, 1);
IPAddress subnet(255, 255, 255, 0);
IPAddress primaryDNS(8, 8, 8, 8);
IPAddress secondaryDNS(8, 8, 4, 4);

// firebase realtime database
#define FIREBASE_DB_URL ""

// testing current, 1 to test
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

// audio config
#define AUDIO_I2S_PORT I2S_NUM_1
#define SAMPLE_RATE    16000
#define BUFFER_LEN     512

// MAX98357A
#define AMP_BCLK       13
#define AMP_LRC        12
#define AMP_DOUT        2

// INMP441
#define MIC_BCLK       15
#define MIC_LRC        33
#define MIC_DIN        14

// L298N Motor Pins (GPIO 32 + RX GPIO 3)
#define MOTOR_IN1      32
#define MOTOR_IN2       3

WebServer server(80);


WebServer streamServer(81);


sensor_t *camSensor = nullptr;

enum I2SMode { MODE_NONE, MODE_SPEAKER, MODE_MIC };
I2SMode currentI2SMode = MODE_NONE;


SemaphoreHandle_t i2sMutex = NULL;

// state tracking for octo app polling
String lastDetectedWord = "none";
unsigned long lastDetectionTime = 0;

// wakeword
#define COMMAND_RECORD_SECONDS 5
#define COMMAND_SAMPLE_COUNT   (SAMPLE_RATE * COMMAND_RECORD_SECONDS)
#define COMMAND_BUFFER_BYTES   (COMMAND_SAMPLE_COUNT * sizeof(int16_t))

int16_t* commandAudioBuffer = nullptr;
size_t commandAudioLen = 0;       
volatile bool isRecordingCommand = false;
volatile bool recordingReady = false; 

// forward declarations
void setI2SMode(I2SMode mode);
static int audio_get_data(size_t offset, size_t length, float *out_ptr);
void run_inference_task(void *pvParameters);
void recordCommandAudio();
void handleStreamRequest();
void streamServerTask(void *pvParameters);

// driver management
void setI2SMode(I2SMode mode) {
  if (currentI2SMode == mode) return;

  if (i2sMutex) xSemaphoreTake(i2sMutex, portMAX_DELAY);

  i2s_driver_uninstall(AUDIO_I2S_PORT);

  if (mode == MODE_SPEAKER) {
    i2s_config_t amp_config = {
      .mode = (i2s_mode_t)(I2S_MODE_MASTER | I2S_MODE_TX),
      .sample_rate = SAMPLE_RATE,
      .bits_per_sample = I2S_BITS_PER_SAMPLE_16BIT,
      
      // max98357a mono not stereo amp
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

// hardware testing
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

// pet behavior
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

// wake word feedback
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

      if (i2sMutex) xSemaphoreTake(i2sMutex, portMAX_DELAY);
      i2s_write(AUDIO_I2S_PORT, toneBuffer, sizeof(toneBuffer), &bytesWritten, portMAX_DELAY);
      if (i2sMutex) xSemaphoreGive(i2sMutex);
    }
  }

  // Hand the shared I2S port back to listening mode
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

  config.xclk_freq_hz = 20000000;
  config.pixel_format = PIXFORMAT_JPEG;

  if (psramFound()) {
    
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

  camSensor = esp_camera_sensor_get();

  camera_fb_t * fb = esp_camera_fb_get();
  if (!fb) {
    Serial.println("Camera Frame Grab Failed!");
  } else {
    Serial.printf("Camera Test Passed! Captured frame size: %u bytes\n", fb->len);
    esp_camera_fb_return(fb);
  }
}


void handleRoot() {
  server.send(200, "text/plain", "Octo is online.");
}


const framesize_t STREAM_FRAMESIZE = FRAMESIZE_VGA;
const int STREAM_JPEG_QUALITY = 14;

void handleStreamRequest() {
  WiFiClient client = streamServer.client();
  if (!client) return;


  Serial.println("📷 Stream client connected");


  if (camSensor) {
    camSensor->set_framesize(camSensor, STREAM_FRAMESIZE);
    camSensor->set_quality(camSensor, STREAM_JPEG_QUALITY);
  }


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

    delay(50);
  }

  if (camSensor) {
    camSensor->set_framesize(camSensor, FRAMESIZE_SVGA);
    camSensor->set_quality(camSensor, 12);
  }

  Serial.printf("📷 Stream client disconnected after %lu frames\n", frameCount);
}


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


void handleDance() {
  motorWiggle();
  server.send(200, "text/plain", "OK");
}

void handleChime() {
  playChime();
  server.send(200, "text/plain", "OK");
}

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
   
        _restoreMicMode();
        break;
      }
    }
  }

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


void setup() {
  Serial.begin(115200);
  delay(1000);


  Serial.println("BUILD: v3 - i2sMutex guards every I2S read/write/mode-switch against run_inference_task's background reads");


  i2sMutex = xSemaphoreCreateMutex();

  pinMode(MOTOR_IN1, OUTPUT);
  pinMode(MOTOR_IN2, OUTPUT);
  stopMotors();

  commandAudioBuffer = (int16_t*) heap_caps_malloc(COMMAND_BUFFER_BYTES, MALLOC_CAP_SPIRAM);
  if (!commandAudioBuffer) {
    Serial.println("⚠️ Failed to allocate PSRAM buffer for command audio - /record and /recording will be unavailable.");
  }


  if (!WiFi.config(localIP, gateway, subnet, primaryDNS, secondaryDNS)) {
    Serial.println("⚠️ Static IP config failed - falling back to DHCP.");
  }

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


  initAndTestCamera();

  #if RUN_STARTUP_DIAGNOSTICS
    testMotors();
    testSpeakerTone();
  #endif

  server.on("/", HTTP_GET, handleRoot);
  server.on("/capture", HTTP_GET, handleCapture);
  server.on("/forward", HTTP_GET, handleMotorForward);
  server.on("/stop", HTTP_GET, handleMotorStop);
  server.on("/status", HTTP_GET, handleStatus);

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

  if (WiFi.status() != WL_CONNECTED) {
    unsigned long nowWifi = millis();
    if (nowWifi - lastWifiRetryMs >= WIFI_RECONNECT_INTERVAL_MS) {
      lastWifiRetryMs = nowWifi;
      Serial.println("📶 WiFi not connected - retrying...");
      WiFi.reconnect();
    }
  }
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
