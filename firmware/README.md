# ESP32-CAM firmware

`esp32cam_stream.ino` — flash this to the ESP32-CAM. It serves the MJPEG
stream the app already expects at `<ip>:81/stream`, using the VGA / quality
12 / double-buffered settings documented in the main README.

## Flash it

1. Arduino IDE → Tools:
   - Board: **AI Thinker ESP32-CAM**
   - Partition Scheme: **Huge APP (3MB No OTA/1MB SPIFFS)**
   - PSRAM: **Enabled**
2. Wire GPIO0 to GND (puts the board in flashing mode), connect the
   USB-UART adapter (5V, not 3.3V — the camera brownouts on 3.3V), press
   reset, then hit Upload.
3. After it finishes, disconnect GPIO0 from GND and reset the board again to
   boot normally.
4. Open Serial Monitor at 115200 baud. It prints either the IP it got from
   your Wi-Fi network, or — if `WIFI_SSID` is left blank at the top of the
   sketch — the access point address `192.168.4.1` to connect your phone to
   directly.

## Point the app at it

Settings → Camera in the app. Type the IP the sketch printed (or leave the
default if you're using the AP fallback — it already matches). No app code
changes are needed for the OV2640; the app talks to the stream over plain
HTTP and doesn't know or care what sensor is on the other end.

## If your board isn't an AI-Thinker ESP32-CAM

Only the `CAMERA_PIN_*` block at the top needs to change to match your
board's pin map (ESP32-S3-CAM, TTGO T-Camera, etc. all differ here).
