# Assistive Vision — Operating Guide

How to set up, wear and use the device. Written to be read aloud if needed;
the person operating this may not be able to see the screen.

---

## 1. What the system is

Two pieces that talk over Wi-Fi:

| Piece | What it does |
|---|---|
| **ESP32-CAM** | A small camera worn on the chest or clipped to a strap. It only streams video — it does no thinking. |
| **Android phone** | Receives the video and does all the work: finds obstacles, judges distance, identifies banknotes, reads text, and speaks. |

The phone can stay in a pocket. Everything important is spoken, and every
control works by touch or by the volume buttons.

---

## 2. First-time setup

### Step 1 — Power the camera

Connect the ESP32-CAM to its battery or USB power. The onboard LED blinks
while it joins Wi-Fi.

### Step 2 — Put both devices on the same Wi-Fi

**This is the single most common cause of "it doesn't work".** The phone and
the camera must be on the *same network*. A phone on mobile data, or on a
different Wi-Fi, cannot reach the camera at all.

### Step 3 — Find the camera's address

Open the Arduino Serial Monitor at **115200 baud** and restart the camera. It
prints its address on boot, for example:

```
Camera ready! Stream: http://10.58.69.134:81/stream
```

If you cannot use a serial monitor, check your router's list of connected
devices for one named `espressif` or `esp32`.

### Step 4 — Tell the app

Open the app → **gear icon, top right** → **Stream URL or IP** → type the
address → **Apply and reconnect**.

You can type just the IP (`10.58.69.134`). The app tries the common stream
paths itself and keeps whichever works, so you do not need to know whether
your firmware uses `:81/stream`, `/mjpeg/1` or something else.

The address is remembered, so this is a one-time step unless the camera's IP
changes.

### Step 5 — Confirm

The top bar should read **Camera live** with a green dot, and the app should
say *"Camera connected"*.

---

## 3. Daily use

1. Put the camera on, pointing forward, roughly at chest height and level.
2. Power it on and wait for the spoken *"Camera connected"*.
3. Put the phone in a pocket. Keep the volume up.

That's it. Navigation runs automatically from that point.

---

## 4. Controls

All gestures work **anywhere on the screen** — nothing has to be located
first.

| Gesture | What happens |
|---|---|
| **One tap** | Describes what is in front of you |
| **Two fingers on screen** | Identifies a banknote you are holding up |
| **Volume-down, twice quickly** | Same as two fingers — works with the phone in a pocket |
| **Two taps** | Switches mode; the new mode is announced |
| **Press and hold** | **Stops all speech immediately** |

> Press and hold is the most important control. If the app is talking too
> much, or talking over something you need to hear, hold your finger down and
> it stops.

### Modes

**Navigate** — the default, and where you should normally be. Obstacles,
banknotes and signs are all handled automatically.

**Read document** — for mail, bills, medicine labels and menus. Hold the page
in front of the camera and the app guides you: *"move closer"*, *"move
left"*, *"hold steady"*. Once framed, it reads the page aloud.

**Explore** — navigation stays quiet; tap to ask what is around you. Useful
when standing still and getting your bearings.

---

## 5. What it says, and what it means

| You hear | Meaning |
|---|---|
| *"Path clear"* | Nothing significant ahead |
| *"Chair about two metres away, on your left"* | Named obstacle with a distance |
| *"Something ahead"* | Something is there but the system cannot name it — a wall, pole, kerb or step. **Treat these seriously**; they are often the things that matter most. |
| *"Stop. Person directly ahead, move right"* | Immediate obstacle plus a suggested way around |
| *"Five hundred rupees"* | A banknote was identified |
| *"No note detected…"* | You asked for a note check and it could not read one |
| *"Sign reads: …"* | Printed text was read |
| *"Traffic signal looks green…"* | See the safety warning below |
| *"Camera disconnected"* | **The app has gone blind. Stop walking.** |

Vibration pulses alongside speech, faster as things get closer. It works when
it is too noisy to hear — useful in traffic.

---

## 6. Safety

> ### This is an aid, not a replacement
>
> Keep using your cane, guide dog and your own judgement. This device adds
> information; it does not remove the need for anything you already rely on.

**Traffic signals.** The app reports the colour it sees. It **cannot** tell
which signal governs your crossing, cannot tell a pedestrian signal from a
vehicle one, and cannot tell whether traffic is actually stopping. Never
cross because the app said green. Listen to the traffic.

**If the camera disconnects,** the app says so and stops giving guidance.
Stop and wait for *"Camera connected"* before continuing.

**Distances are approximate.** Where a real distance cannot be worked out,
the app says "close" instead of a number — deliberately, because a confident
wrong distance is more dangerous than an honest vague one.

**Unnamed obstacles matter.** *"Something ahead"* is not a lesser warning
than a named one. It usually means a wall, pole, kerb or step — exactly what
a camera-based object detector has no name for.

---

## 7. Adjusting it

Gear icon, top right.

| Setting | What it does |
|---|---|
| **Stream URL or IP** | The camera's address |
| **Speech language** | English, English (India), or Hindi. Also switches sign reading between Latin and Devanagari. |
| **Speech speed** | Experienced screen-reader users often prefer this faster |
| **How much to say** | **Hazards only** — quiet, speaks only for things in your path. Best in busy places where you need to hear traffic. **Balanced** — the default. **Detailed** — more description, for learning a new place. |
| **Vibration feedback** | Pulses faster as obstacles get closer |
| **Currency recognition** | Automatic banknote identification |
| **Read text aloud** | Automatic sign reading |

---

## 8. When something is wrong

### "Connecting to camera…" and it never connects

1. **Is the phone on the same Wi-Fi as the camera?** This is nearly always
   the cause.
2. Is the camera powered?
3. Open the camera's address in the phone's browser. If the browser shows
   video, the app will connect too — so the problem is the address in
   settings. If the browser shows nothing, the problem is the camera or the
   network.
4. Has the IP changed? Routers hand out new addresses after a restart. Check
   the serial monitor again.

### "Camera unreachable"

Tried repeatedly and failed. Check power and Wi-Fi range. The app keeps
retrying — it will reconnect on its own once the camera is back.

### It says nothing at all

- Phone volume up, and not in silent mode
- Check **Read text aloud** and verbosity in settings
- On **Hazards only**, it stays deliberately quiet unless something is in
  your path

### It talks too much

Settings → **How much to say** → **Hazards only**. Or press and hold to
silence it for now.

### Banknotes are not recognised

- Hold the note **flat, facing the camera, filling most of the view**
- Good light; avoid strong shadow across the note
- Use the deliberate check (two fingers, or volume-down twice) rather than
  waiting for automatic detection — it tries much harder and tells you when
  it fails
- If it says *"Currency recognition is not installed"*, the model has not
  been trained yet — see `README.md`

### Text is not being read

- The camera must be steady; the app waits for stable text
- It only reads text large enough to be legible. At low camera resolutions
  that means signs and headings, not small print.
- For documents, switch to **Read document** and follow the framing prompts

---

## 9. Practical notes

- **Camera placement** matters more than anything else. Chest height, level,
  pointing where you walk. Tilted down sees the floor; tilted up sees
  ceilings and misses obstacles.
- **Battery**: the phone does all the computation and will drain faster than
  usual. Carry a power bank for long trips.
- **Indoors works better than bright sun.** Strong backlight washes out the
  camera and everything degrades.
- **Learn the gestures somewhere safe** before relying on them outdoors.
