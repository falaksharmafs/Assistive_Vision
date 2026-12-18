# Assistive Vision

An assistive navigation aid for blind and low-vision users. An ESP32-CAM
streams video over Wi-Fi; the phone runs YOLOv8 object detection, Indian
banknote recognition and text reading on it, and reports what matters through
speech and vibration.

---

## Features

| Feature | How it behaves |
|---|---|
| **Obstacle guidance** | YOLOv8n detection with hazard-weighted priority. Speaks the single most important thing, not everything it sees. |
| **Depth / distance** | MiDaS monocular depth gives real distance ranking, plus detection of obstacles COCO has no class for — walls, poles, kerbs, steps, parked scooters. |
| **Currency recognition** | Announces Indian banknotes automatically when one is held up. No button press. |
| **Sign reading** | Reads signs and labels aloud when the camera is held steady on them. |
| **Document reading** | Coaches you into framing a page ("move left", "move closer"), then reads the whole thing in reading order. |
| **Scene description** | Tap anywhere to hear what is around you, grouped by direction. |
| **Traffic signals** | Reports the lit colour — as an observation, never as permission to cross. |
| **Haptic proximity** | Vibration pulses faster as an obstacle gets closer — works when it is too loud to hear speech. |
| **Connection safety** | Announces immediately if the camera link drops, and reconnects with backoff. |
| **Hindi / English** | Speech language switchable, including `hi-IN`. |

## Controls

Every control works without sight. Gestures are global — they work anywhere
on the screen, so nothing has to be located first.

| Gesture | Action |
|---|---|
| **Single tap** | Describe what is in front of you |
| **Double tap** | Switch mode (spoken aloud on entry) |
| **Two-finger touch** | Check this note — explicit currency identification |
| **Long press** | Silence — stops all speech immediately |
| **Volume-down ×2** | Same as two-finger touch; works without finding the screen |

### Currency: automatic *and* on demand

Both, because they cover different moments.

**Automatic** handles money being pressed into your hand with no warning —
hands full, cane in the other. It is heavily gated (see below) because a
wrong announcement nobody asked for is worse than silence.

**On demand** (volume-down twice, or two fingers on screen) handles "I want
to check this note, now". Because intent is certain, the check is far more
aggressive: it runs on every frame instead of every third, skips the
saturation pre-gate, drops the confidence bar from 0.85 to 0.70, needs 2
agreeing frames instead of 4, and bypasses the repeat-latch so asking twice
answers twice.

Most importantly it **speaks its failures**. Silence is the correct outcome
for a background scan and completely wrong for a request — someone standing
there holding a note cannot tell "no note found" from "the app has frozen".
So it says so, and suggests what to change.

The `none` class is never overridden, on demand or not. If the model says
there is no note, relaxing that would be inventing money.

The trigger is deliberately source-agnostic (`triggerCurrencyCheck()`), so
the planned button on the camera mount becomes a firmware change rather than
a rewrite.

### Modes

- **Navigate** (default) — obstacles, currency and signs, all automatic.
- **Read document** — guided page framing, then reads the full page.
- **Explore** — tap to describe the scene; navigation chatter stays quiet.

Currency deliberately needs no mode switch: money can be handed to you at any
moment, and requiring a mode change first would make the feature useless.

> **Traffic signal safety.** Signal detection is assistance, not
> authorisation. It cannot tell which signal governs your crossing, cannot
> distinguish pedestrian from vehicle signals, and cannot tell whether
> traffic is actually stopping. Green is deliberately reported with more
> caution than red — getting a red wrong is inconvenient, getting a green
> wrong is lethal. Always use your own judgement.

---

## Setup

### 1. Install dependencies

```bash
flutter pub get
```

### 2. Point the app at your camera

The stream address is set **in the app** — Settings → Camera. It persists
across launches, so a new DHCP lease only needs typing once. A bare IP works;
`:81/stream` is appended automatically.

### 3. Recommended ESP32 firmware setting

Set the camera to **VGA (640×480)**:

```c
config.frame_size = FRAMESIZE_VGA;
config.jpeg_quality = 12;
config.fb_count = 2;
```

At the previous 320×240 the detector was fine but text reading was not — OCR
needs the extra pixels to resolve anything smaller than a large sign, and
banknote denomination cues are thin at QVGA. Detection cost is unchanged
because frames are letterboxed down to 320×320 for the model either way.

---

## Depth model (MiDaS)

Optional — the app runs without it, falling back to apparent-size distance
estimates. Installing it turns on two things:

```bash
python tools/fetch_midas.py
```

That writes `assets/models/midas.tflite`. Rebuild and it activates.

### Why depth is worth the cost

**It catches what the detector structurally cannot.** YOLO can only report
things it has a class for. COCO's 80 classes do not include walls, poles,
gates, kerbs, steps, open drains, low-hanging branches, parked scooters or
half-open doors — which is most of what a blind pedestrian actually walks
into. A depth map does not care what something is called.

**It fixes distance ranking.** Box area is a poor proximity proxy across
classes: a bus fifty metres away has a bigger box than a chair two metres
away. The old heuristic got that backwards; depth does not.

### What it cannot do

MiDaS outputs **relative inverse depth on an arbitrary, per-frame scale**. It
cannot produce metres on its own. Reading a number straight off it and saying
"2.3 metres" would be fabricated precision — and for someone deciding whether
to step forward, a confidently wrong distance is worse than an honest
"close".

So metres appear only after the scale is anchored. `DepthCalibration` does
this using objects of known real height (a person ≈ 1.7 m, a car ≈ 1.5 m):
pinhole geometry turns their pixel height into a distance, and that distance
paired with their depth reading fixes the scale for the frame. Accuracy is
modest — tens of percent — so distances are always spoken as coarse ranges
("about two metres away"), never decimals. When nothing of known size is in
view, the app says "close" rather than guessing.

Depth runs on every other analysed frame; obstacles do not appear and vanish
between consecutive frames, and halving the rate buys back most of the cost.

## Currency model

The app ships without a currency model and runs fine without one — navigation
works, currency is simply skipped. To enable it:

### 1. Get the dataset

<https://www.kaggle.com/datasets/apoorvshekher/indian-currency-dataset>

### 2. Add negatives — this is the important step

The app runs the classifier continuously, with no button press. A model
trained only on denomination folders **cannot say "there is no note here"** —
softmax always sums to 1, so pointed at a wall it still emits some
denomination, often confidently. Always-on inference with such a model
announces garbage non-stop.

So the training script requires a `none/` class. Fill it with 300–500 photos
of whatever the camera will actually see: floors, walls, hands, faces, doors,
furniture, printed paper, phone screens. Make it roughly as large as your
biggest denomination folder — if it is small, the model learns to ignore it.

```
dataset/
  10/  20/  50/  100/  200/  500/  2000/
  none/          <-- you must provide this
```

For a first run you can synthesise a placeholder set, but it only teaches
"flat grey things are not notes" and will not cover hands or faces:

```bash
python tools/train_currency.py --data ./dataset --make-negatives 800
```

### 3. Train

```bash
pip install tensorflow pillow
python tools/train_currency.py --data ./dataset
```

Outputs `assets/models/currency.tflite` and `currency_labels.txt`. Rebuild the
app and it picks them up automatically.

### How false positives are prevented

Three gates, in order:

1. **The `none` class** — the model can abstain. This is the one that matters.
2. **Confidence ≥ 0.85 and margin ≥ 0.25** over the runner-up — rejects
   ambiguous frames.
3. **Temporal vote + latch** — the same denomination must win 4 consecutive
   classifications (~1.3 s) before it speaks, then will not repeat until the
   note has been absent for 6 reads.

Plus a saturation pre-gate that skips the classifier on plainly empty scenes,
so the common case costs almost nothing.

Tune these in `lib/services/currency_service.dart` if it feels too eager or
too reluctant.

---

## Architecture

```
ESP32-CAM ──MJPEG/HTTP──> Esp32StreamService
                              │  raw JPEG bytes
                              ├──────────────> Image.memory      (preview, every frame)
                              ├──────────────> OcrService        (~1 Hz, ML Kit)
                              └──────────────> VisionIsolate     (newest frame only)
                                                    │
                                          ┌─────────┴─────────┐
                                     YoloService        CurrencyService
                                          │                   │
                                          └─────────┬─────────┘
                                                    ▼
                                      GuidanceEngine ──> SpeechManager
                                                    └──> HapticService
```

**Why an isolate.** Decoding a JPEG, letterboxing to 320×320 and running two
models is far too much work for the UI thread. Doing it there was why the
preview lurched even when the model kept up.

**Backpressure, not queueing.** At most one frame is in flight and one
waiting; a new frame *replaces* the waiting one. Stale frames are worthless to
someone walking — better to skip three and analyse the fourth than narrate the
past.

**Two frame rates.** The preview runs at the camera's rate; the model analyses
a subset. The status bar shows `view` and `ai` separately because they are
genuinely different numbers, and conflating them hid the real bottleneck.

---

## Performance

Everything in the hot path was rebuilt around avoiding allocation:

- Input crosses FFI as one reused `Float32List`, not a
  `List<List<List<List<double>>>>` of 1.2M boxed doubles per frame.
- Output is read as a flat typed view, not a 705k-element nested list.
- Frames reach the preview as the JPEG bytes the camera already sent — the old
  decode-then-re-encode round trip per frame is gone.
- 320×320 model input instead of 640×640 is 4× less compute:

  ```bash
  yolo export model=yolov8n.pt format=tflite imgsz=320
  ```

  Drop the result in `assets/models/`. The code reads its input size from the
  model, so no code change is needed.
- XNNPACK delegate, 4 threads.

Expect **display 15–20 FPS** and **inference 8–15 FPS** on a mid-range phone.
Those are different numbers on purpose: a blind user needs smooth, timely
audio, not 20 inferences per second.

---

## Fixed along the way

Three bugs meant detection was not really working before:

- **Double sigmoid.** YOLOv8 exports already apply sigmoid to class scores;
  applying it again squashed everything into `[0.5, 0.73]`, so all 8400
  anchors passed the threshold. NMS was suppressing noise, not filtering.
- **Coordinate scale.** Boxes were used as if normalised while the model
  emitted input-pixel space — a silent 640× error through the painter and all
  the distance logic.
- **Frame skipping never ran.** `frameCounter % 5` guarded the inference call,
  but `frameCounter` was never incremented.

Also: `INTERNET` permission was missing from the release manifest (debug
builds inject it, so this would have failed only on a release APK);
`dispose()` leaked the HTTP stream, TTS engine and vibration timer; labels
carried CRLF into speech; and the detection panel displayed class IDs instead
of names.
