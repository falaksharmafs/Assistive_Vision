#!/usr/bin/env python3
"""
Download the MiDaS v2.1 small TFLite model into assets/models/midas.tflite.

    python tools/fetch_midas.py

The app treats depth as optional — it runs fine without this model, falling
back to apparent-size distance estimates and losing unlabelled-obstacle
detection. Adding it turns both on.

If the automatic download fails (the hosts below move around), fetch it
manually from Kaggle Models and save it as assets/models/midas.tflite:

    https://www.kaggle.com/models/intel/midas/tfLite/v2-1-small-lite

Expect an input of 256x256x3 and an output of 256x256. DepthService reads
both shapes from the model, so a different MiDaS variant works too — but the
larger ones are far too slow for real-time use on a phone.
"""

import sys
import urllib.request
from pathlib import Path

# Tried in order.
SOURCES = [
    "https://tfhub.dev/intel/lite-model/midas/v2_1_small/1/lite/1?lite-format=tflite",
    "https://storage.googleapis.com/tfhub-lite-models/intel/lite-model/midas/v2_1_small/1/lite/1.tflite",
]

DEST = Path("assets/models/midas.tflite")

# The small model is roughly 16-70 MB depending on quantisation. Anything
# far outside that is an error page, not a model.
MIN_BYTES = 4 * 1024 * 1024
MAX_BYTES = 200 * 1024 * 1024


def looks_like_tflite(path: Path) -> bool:
    """TFLite files are FlatBuffers with 'TFL3' at byte offset 4."""
    with path.open("rb") as f:
        head = f.read(8)
    return len(head) >= 8 and head[4:8] == b"TFL3"


def main() -> int:
    DEST.parent.mkdir(parents=True, exist_ok=True)

    if DEST.exists() and looks_like_tflite(DEST):
        size = DEST.stat().st_size / 1e6
        print(f"already present: {DEST} ({size:.1f} MB)")
        return 0

    tmp = DEST.with_suffix(".download")

    for url in SOURCES:
        print(f"trying {url}")
        try:
            req = urllib.request.Request(
                url, headers={"User-Agent": "assistive-vision/1.0"}
            )
            with urllib.request.urlopen(req, timeout=60) as response:
                data = response.read()
        except Exception as exc:  # noqa: BLE001 - any failure means try the next
            print(f"  failed: {exc}")
            continue

        if not (MIN_BYTES <= len(data) <= MAX_BYTES):
            print(f"  rejected: {len(data)} bytes is not a plausible model")
            continue

        tmp.write_bytes(data)
        if not looks_like_tflite(tmp):
            print("  rejected: not a TFLite flatbuffer (probably an error page)")
            tmp.unlink(missing_ok=True)
            continue

        tmp.replace(DEST)
        print(f"\nwrote {DEST} ({len(data) / 1e6:.1f} MB)")
        print("Rebuild the app and depth estimation turns on automatically.")
        return 0

    print(
        "\nAll sources failed. Download it manually from:\n"
        "  https://www.kaggle.com/models/intel/midas/tfLite/v2-1-small-lite\n"
        f"and save it as {DEST}",
        file=sys.stderr,
    )
    return 1


if __name__ == "__main__":
    raise SystemExit(main())
