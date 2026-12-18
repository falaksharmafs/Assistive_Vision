#!/usr/bin/env python3
"""
Capture negative ("not a banknote") training images from the ESP32-CAM.

    python tools/capture_negatives.py --url http://10.58.69.134 --count 600

WHY CAPTURE RATHER THAN SYNTHESISE
----------------------------------
The currency classifier runs continuously with no button press, so it must be
able to say "there is no note here". It learns that from the `none` class —
and the quality of that class decides whether the feature works or babbles.

train_currency.py can synthesise placeholder negatives, but they only teach
"flat grey things are not notes". They contain no hands, no faces, no
furniture, no printed paper, and none of your camera's particular noise and
colour rendition. A model trained on them will still call your palm a ₹500
note.

Frames pulled from the ESP32 itself are the exact distribution the model
meets in deployment: same lens, same sensor, same lighting, same rooms. This
is the single highest-leverage thing you can do for currency accuracy.

HOW TO USE IT
-------------
Run it, then spend a few minutes walking the camera around everything it will
normally see — floors, walls, doors, furniture, your hands, faces, books,
packaging, phone screens, the street. Deliberately include things that might
fool it: colourful paper, printed leaflets, plastic cards, magazines.

Do NOT have any banknote in frame while this runs.

Frames are saved straight from the MJPEG stream as JPEGs, so there is no
re-encoding and no quality loss.
"""

import argparse
import sys
import time
import urllib.request
from pathlib import Path

# Candidate stream endpoints, same order the app's StreamProbe uses.
CANDIDATE_PATHS = [":81/stream", "/stream", ":81/", "/mjpeg/1", "/video", "/"]

SOI = b"\xff\xd8"  # JPEG start of image
EOI = b"\xff\xd9"  # JPEG end of image


def candidates(base: str) -> list[str]:
    base = base.strip().rstrip("/")
    if not base.startswith("http"):
        base = "http://" + base

    # An explicit port or path is honoured as-is first.
    tail = base.split("//", 1)[1]
    if ":" in tail or "/" in tail:
        return [base]

    return [base + p if p.startswith(":") else base + p for p in CANDIDATE_PATHS]


def open_stream(base: str):
    for url in candidates(base):
        print(f"trying {url} ...")
        try:
            response = urllib.request.urlopen(url, timeout=6)
        except Exception as exc:  # noqa: BLE001
            print(f"  failed: {exc}")
            continue

        ctype = response.headers.get("Content-Type", "").lower()
        if "multipart" in ctype or "image" in ctype:
            print(f"  connected ({ctype})")
            return response

        # Some sketches do not declare the type; sniff for a JPEG marker.
        peek = response.read(8192)
        if SOI in peek:
            print("  connected (sniffed JPEG)")
            return _Prefixed(response, peek)

        print(f"  not a stream ({ctype or 'no content-type'})")
    return None


class _Prefixed:
    """Wraps a response whose first bytes were already consumed while sniffing."""

    def __init__(self, response, prefix: bytes):
        self._response = response
        self._prefix = prefix

    def read(self, n: int) -> bytes:
        if self._prefix:
            out, self._prefix = self._prefix, b""
            return out
        return self._response.read(n)


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--url", required=True, help="camera IP or stream URL")
    ap.add_argument("--out", default="dataset/none", help="output directory")
    ap.add_argument("--count", type=int, default=600, help="images to capture")
    ap.add_argument(
        "--every",
        type=float,
        default=0.35,
        help="seconds between saved frames; spacing avoids near-duplicates, "
        "which inflate the class count without adding information",
    )
    args = ap.parse_args()

    out_dir = Path(args.out)
    out_dir.mkdir(parents=True, exist_ok=True)
    existing = len(list(out_dir.glob("esp32_*.jpg")))

    stream = open_stream(args.url)
    if stream is None:
        print("\nCould not find the stream. Check the IP and that your "
              "computer is on the same Wi-Fi as the camera.", file=sys.stderr)
        return 1

    print(
        f"\nCapturing {args.count} frames into {out_dir}\n"
        f"\n  >>> Make sure NO banknote is in view. <<<\n"
        f"\n  Walk the camera around: floors, walls, doors, furniture, hands,\n"
        f"  faces, books, packaging, screens, the street. Include colourful\n"
        f"  paper and leaflets — those are what cause false positives.\n"
        f"\n  Ctrl-C to stop early; whatever is saved still counts.\n"
    )

    buffer = b""
    saved = 0
    last_save = 0.0
    started = time.time()

    try:
        while saved < args.count:
            chunk = stream.read(4096)
            if not chunk:
                print("\nstream ended early", file=sys.stderr)
                break
            buffer += chunk

            while True:
                start = buffer.find(SOI)
                if start < 0:
                    break
                end = buffer.find(EOI, start + 2)
                if end < 0:
                    # Keep only the partial frame so the buffer cannot grow
                    # without bound on a lossy link.
                    if start > 0:
                        buffer = buffer[start:]
                    break

                frame = buffer[start:end + 2]
                buffer = buffer[end + 2:]

                now = time.time()
                if now - last_save < args.every:
                    continue
                last_save = now

                path = out_dir / f"esp32_{existing + saved:05d}.jpg"
                path.write_bytes(frame)
                saved += 1

                elapsed = now - started
                print(
                    f"\r  saved {saved}/{args.count}  ({elapsed:.0f}s)",
                    end="",
                    flush=True,
                )
                if saved >= args.count:
                    break
    except KeyboardInterrupt:
        print("\n\nstopped early")

    print(f"\n\nWrote {saved} negative images to {out_dir}")
    print(
        "\nNext:\n"
        "  1. Put the Kaggle denomination folders alongside this one, e.g.\n"
        "       dataset/10/  dataset/20/ ... dataset/500/  dataset/none/\n"
        "  2. python tools/train_currency.py --data ./dataset\n"
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
