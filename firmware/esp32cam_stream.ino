/*
  Assistive Vision — ESP32-CAM firmware (OV2640)

  Serves an MJPEG stream the Flutter app's Esp32StreamService already knows
  how to read: raw JPEG frames, one after another, at <ip>:81/stream. No app
  changes are needed to talk to this — the app just scans the byte stream for
  FFD8...FFD9 markers, so it does not care about the multipart boundary text
  in between.

  Board:  AI-Thinker ESP32-CAM (the standard board this pin map targets).
          If your board is different (ESP32-S3-CAM, TTGO T-Camera, etc.) the
          CAMERA_PIN_* block below is the only thing that needs to change.
  Sensor: OV2640.

  Arduino IDE setup:
    - Board:            "AI Thinker ESP32-CAM"
    - Partition Scheme: "Huge APP (3MB No OTA/1MB SPIFFS)"
    - PSRAM:             Enabled
    - Library:           "esp32" board package (Espressif) — provides esp_camera.h

  Wiring: the OV2640 connects to the AI-Thinker board's on-board FPC ribbon
  connector, not via loose jumper wires. Open the small hinged flap, slide the
  ribbon in with the blue/gold contacts facing DOWN toward the board (facing
  the same side as the connector's contacts), then press the flap closed.
  Power the board from a 5V source capable of ~500mA — the USB-UART adapter's
  3.3V pin is not enough for Wi-Fi + camera together and causes brownout
  resets during capture.

  Flashing: GPIO0 must be tied to GND during upload, then released and the
  board reset before it will run normally.
*/

#include "esp_camera.h"
#include <WiFi.h>

// ---------------------------------------------------------------------------
// Wi-Fi
// ---------------------------------------------------------------------------
// Fill these in to have the board join your existing network. Leave
// WIFI_SSID empty (or leave both wrong) and the board falls back to
// broadcasting its own access point at 192.168.4.1 — which is exactly the
// address AppSettings.defaultUrl in the Flutter app already points at, so
// the app connects with zero configuration even before you've set up Wi-Fi.
const char *WIFI_SSID = "";
const char *WIFI_PASSWORD = "";
const unsigned long WIFI_STA_TIMEOUT_MS = 15000;

const char *AP_SSID = "AssistiveVision-Cam";
const char *AP_PASSWORD = "vision1234"; // WiFi AP passwords must be >= 8 chars

// ---------------------------------------------------------------------------
// Camera pins — AI-Thinker ESP32-CAM
// ---------------------------------------------------------------------------
#define CAMERA_PIN_PWDN     32
#define CAMERA_PIN_RESET    -1
#define CAMERA_PIN_XCLK      0
#define CAMERA_PIN_SIOD     26
#define CAMERA_PIN_SIOC     27
#define CAMERA_PIN_Y9       35
#define CAMERA_PIN_Y8       34
#define CAMERA_PIN_Y7       39
#define CAMERA_PIN_Y6       36
#define CAMERA_PIN_Y5       21
#define CAMERA_PIN_Y4       19
#define CAMERA_PIN_Y3       18
#define CAMERA_PIN_Y2        5
#define CAMERA_PIN_VSYNC    25
#define CAMERA_PIN_HREF     23
#define CAMERA_PIN_PCLK     22

#define FLASH_LED_GPIO        4

// ---------------------------------------------------------------------------
// Servers: :80 for a human-readable status page, :81 for the MJPEG stream —
// matching the two-port split the app's default URL already assumes.
// ---------------------------------------------------------------------------
WiFiServer controlServer(80);
WiFiServer streamServer(81);

static const char *STREAM_BOUNDARY = "assistivevisionframe";

uint32_t framesServed = 0;
uint32_t streamClients = 0;

// ---------------------------------------------------------------------------
bool initCamera() {
  camera_config_t config = {};
  config.ledc_channel = LEDC_CHANNEL_0;
  config.ledc_timer = LEDC_TIMER_0;
  config.pin_d0 = CAMERA_PIN_Y2;
  config.pin_d1 = CAMERA_PIN_Y3;
  config.pin_d2 = CAMERA_PIN_Y4;
  config.pin_d3 = CAMERA_PIN_Y5;
  config.pin_d4 = CAMERA_PIN_Y6;
  config.pin_d5 = CAMERA_PIN_Y7;
  config.pin_d6 = CAMERA_PIN_Y8;
  config.pin_d7 = CAMERA_PIN_Y9;
  config.pin_xclk = CAMERA_PIN_XCLK;
  config.pin_pclk = CAMERA_PIN_PCLK;
  config.pin_vsync = CAMERA_PIN_VSYNC;
  config.pin_href = CAMERA_PIN_HREF;
  config.pin_sccb_sda = CAMERA_PIN_SIOD;
  config.pin_sccb_scl = CAMERA_PIN_SIOC;
  config.pin_pwdn = CAMERA_PIN_PWDN;
  config.pin_reset = CAMERA_PIN_RESET;
  config.xclk_freq_hz = 20000000;
  config.pixel_format = PIXFORMAT_JPEG;

  // Matches assistive_vision's README: VGA gives OCR and the currency
  // classifier enough pixels to work; the detector letterboxes every frame
  // down to 320x320 regardless, so this costs nothing on the inference side.
  if (psramFound()) {
    config.frame_size = FRAMESIZE_VGA; // 640x480
    config.jpeg_quality = 12;          // lower number = higher quality
    config.fb_count = 2;
    config.fb_location = CAMERA_FB_IN_PSRAM;
    config.grab_mode = CAMERA_GRAB_LATEST;
  } else {
    // No PSRAM found: degrade gracefully instead of failing outright. OCR
    // and currency reads will be noticeably worse at this size.
    Serial.println("WARNING: no PSRAM found, falling back to a smaller frame");
    config.frame_size = FRAMESIZE_CIF; // 400x296
    config.jpeg_quality = 15;
    config.fb_count = 1;
    config.fb_location = CAMERA_FB_IN_DRAM;
  }

  esp_err_t err = esp_camera_init(&config);
  if (err != ESP_OK) {
    Serial.printf("Camera init failed: 0x%x\n", err);
    return false;
  }

  sensor_t *s = esp_camera_sensor_get();
  if (s != nullptr && s->id.PID == OV2640_PID) {
    // The OV2640 sits upside down on the AI-Thinker board's connector.
    s->set_vflip(s, 1);
    s->set_hmirror(s, 0);
  }

  return true;
}

// ---------------------------------------------------------------------------
void connectWiFi() {
  WiFi.mode(WIFI_STA);

  bool haveCredentials = strlen(WIFI_SSID) > 0;
  bool connected = false;

  if (haveCredentials) {
    Serial.printf("Connecting to '%s'...\n", WIFI_SSID);
    WiFi.begin(WIFI_SSID, WIFI_PASSWORD);

    unsigned long start = millis();
    while (WiFi.status() != WL_CONNECTED && millis() - start < WIFI_STA_TIMEOUT_MS) {
      delay(300);
      Serial.print(".");
    }
    Serial.println();
    connected = WiFi.status() == WL_CONNECTED;
  }

  if (connected) {
    Serial.printf("Wi-Fi connected. Set the app's camera address to: %s\n",
                   WiFi.localIP().toString().c_str());
  } else {
    Serial.println("Starting access point fallback...");
    WiFi.mode(WIFI_AP);
    WiFi.softAP(AP_SSID, AP_PASSWORD);
    Serial.printf("AP '%s' up. Connect your phone to it, then the app's default\n", AP_SSID);
    Serial.printf("address (%s) already points at it: http://%s:81/stream\n",
                   WiFi.softAPIP().toString().c_str(), WiFi.softAPIP().toString().c_str());
  }
}

// ---------------------------------------------------------------------------
// Consumes and discards an incoming HTTP request's headers so the client's
// TCP send doesn't collide with our response. We don't care about the path —
// each port only ever does one thing.
void discardRequest(WiFiClient &client) {
  unsigned long start = millis();
  String line;
  while (client.connected() && millis() - start < 2000) {
    if (client.available()) {
      char c = client.read();
      line += c;
      if (line.endsWith("\r\n\r\n")) return;
      if (line.length() > 2000) return; // don't let a bad client stall us forever
    }
  }
}

void handleControlClient(WiFiClient &client) {
  discardRequest(client);

  String ip = WiFi.status() == WL_CONNECTED
      ? WiFi.localIP().toString()
      : WiFi.softAPIP().toString();

  String body =
      "<html><body style=\"font-family:sans-serif\">"
      "<h2>Assistive Vision camera</h2>"
      "<p>Stream: <a href=\"http://" + ip + ":81/stream\">http://" + ip + ":81/stream</a></p>"
      "<p>Frames served: " + String(framesServed) + "</p>"
      "<p>Active stream clients: " + String(streamClients) + "</p>"
      "</body></html>";

  client.print(
      "HTTP/1.1 200 OK\r\n"
      "Content-Type: text/html\r\n"
      "Connection: close\r\n\r\n");
  client.print(body);
  delay(2);
  client.stop();
}

void handleStreamClient(WiFiClient &client) {
  discardRequest(client);

  client.print(
      "HTTP/1.1 200 OK\r\n"
      "Content-Type: multipart/x-mixed-replace;boundary=" + String(STREAM_BOUNDARY) + "\r\n\r\n");

  streamClients++;

  while (client.connected()) {
    camera_fb_t *fb = esp_camera_fb_get();
    if (!fb) {
      delay(10);
      continue;
    }

    client.printf(
        "--%s\r\n"
        "Content-Type: image/jpeg\r\n"
        "Content-Length: %u\r\n\r\n",
        STREAM_BOUNDARY, fb->len);

    size_t written = client.write(fb->buf, fb->len);
    client.print("\r\n");

    esp_camera_fb_return(fb);
    framesServed++;

    if (written == 0 || !client.connected()) break;
  }

  streamClients--;
  client.stop();
}

// ---------------------------------------------------------------------------
void setup() {
  Serial.begin(115200);
  Serial.setDebugOutput(false);

  pinMode(FLASH_LED_GPIO, OUTPUT);
  digitalWrite(FLASH_LED_GPIO, LOW);

  if (!initCamera()) {
    Serial.println("Halting: camera init failed. Check the ribbon cable seating.");
    while (true) delay(1000);
  }

  connectWiFi();

  controlServer.begin();
  streamServer.begin();
  Serial.println("Servers started.");
}

void loop() {
  WiFiClient stream = streamServer.accept();
  if (stream) {
    handleStreamClient(stream); // blocks for the life of this viewer
  }

  WiFiClient control = controlServer.accept();
  if (control) {
    handleControlClient(control);
  }
}
