#!/usr/bin/env python3
"""
Train an Indian banknote denomination classifier and export it to TFLite.

Target dataset:
    https://www.kaggle.com/datasets/apoorvshekher/indian-currency-dataset

Usage
-----
    pip install tensorflow pillow
    python tools/train_currency.py --data /path/to/indian-currency-dataset

    # then copy the outputs into the app:
    #   assets/models/currency.tflite
    #   assets/models/currency_labels.txt


WHY THERE IS A "none" CLASS
---------------------------
The app runs this model continuously, with no button press — the user just
holds a note up and it speaks. A classifier trained only on denomination
folders has no way to express "there is no note here": softmax always sums to
1, so pointed at a wall it will still emit some denomination, often with high
confidence. Always-on inference with such a model announces garbage
constantly.

So we add a negative class. The script will look for a `none/` folder in your
data root and, if it is missing, synthesise a starter set from crops of your
own surroundings (--make-negatives). Synthetic negatives are a fallback, not
a substitute: for a model you actually trust, photograph 300-500 images of
whatever the camera will realistically see — floors, walls, hands, doors,
furniture, faces, printed paper, phone screens — and drop them in `none/`.

Rule of thumb: the negative class should be roughly as large as your largest
denomination class. If `none` is tiny, the model learns to ignore it.
"""

import argparse
import os
import random
import shutil
import sys
from pathlib import Path

# Denomination folder names in the wild are wildly inconsistent:
# "1Hundrednote", "two_thousand", "fifty_new", "Rs_500", "100" ... Map
# whatever we find onto a plain rupee value, because the Dart side parses the
# label with int.parse().
#
# Compound names MUST be listed before their parts — "two_hundred" has to
# match 200 before "hundred" claims it for 100.
WORD_FORMS = [
    ("2000", ["twothousand", "2thousand", "twothousandrupee"]),
    ("500", ["fivehundred", "5hundred", "fivehundredrupee"]),
    ("200", ["twohundred", "2hundred", "twohundredrupee"]),
    ("100", ["hundred", "onehundred", "1hundred", "hundredrupee"]),
    ("50", ["fifty", "1fifty", "fiftyrupee"]),
    ("20", ["twenty", "1twenty", "twentyrupee"]),
    ("10", ["ten", "1ten", "tenrupee"]),
]

# Stripped before matching. `new`/`old` matter most: this dataset splits
# ten/twenty/fifty/hundred into pre- and post-2016 designs, and we merge them.
# The user needs to hear "one hundred rupees" — whether the note is the old or
# new design is irrelevant to them, and merging doubles the data per class.
NOISE_TOKENS = [
    "new", "old", "note", "notes", "rupees", "rupee", "rs", "indian",
    "currency", "inr", "images", "image", "dataset", "front", "back",
]

DENOMINATIONS = {"10", "20", "50", "100", "200", "500", "2000"}

IMG_SIZE = 224
BATCH = 32


def make_camera_simulation(tf):
    """
    Augmentation that degrades images the way the ESP32-CAM does.

    THIS MATTERS MORE THAN IT LOOKS. The denomination classes come from
    Kaggle as clean, sharp, well-lit photographs. The `none` class comes from
    the ESP32 itself: 320x240, heavily JPEG-compressed, noisy, soft.

    Given those two distributions, the cheapest way for a network to separate
    them is not to learn what a banknote looks like at all — it is to learn
    "sharp equals note, soft equals not a note". That shortcut yields superb
    validation accuracy and a model that is useless in the field, because
    every real note seen through the ESP32 is soft and therefore reads as
    `none`.

    Randomly destroying resolution and adding sensor-like noise removes the
    shortcut, forcing the model onto colour, layout and the printed numeral —
    the features that actually transfer.
    """

    class CameraSimulation(tf.keras.layers.Layer):
        def call(self, inputs, training=None):
            if not training:
                return inputs

            x = inputs

            # Random downscale then back up, mimicking a low-resolution
            # sensor followed by the app's upscale to the model input size.
            scale = tf.random.uniform([], 0.18, 1.0)
            small = tf.maximum(
                tf.cast(tf.cast(IMG_SIZE, tf.float32) * scale, tf.int32), 16
            )
            x = tf.image.resize(x, (small, small), method="bilinear")
            x = tf.image.resize(x, (IMG_SIZE, IMG_SIZE), method="bilinear")

            # Sensor noise, strength varying per batch.
            noise_sigma = tf.random.uniform([], 0.0, 14.0)
            x = x + tf.random.normal(tf.shape(x), stddev=noise_sigma)

            return tf.clip_by_value(x, 0.0, 255.0)

        def compute_output_shape(self, input_shape):
            return input_shape

    return CameraSimulation(name="camera_simulation")


def normalise(name: str) -> str | None:
    """Map a raw folder name onto a canonical denomination string."""
    key = "".join(ch for ch in name.lower() if ch.isalnum())

    if key in ("none", "negative", "negatives", "background", "other"):
        return "none"

    # Strip descriptive noise so "fifty_new" and "50 note" both reduce to
    # something matchable. Longest tokens first so "notes" goes before "note".
    for token in sorted(NOISE_TOKENS, key=len, reverse=True):
        key = key.replace(token, "")

    if not key:
        return None

    # A bare number is the easy case.
    if key in DENOMINATIONS:
        return key

    # Word forms, compounds first.
    for denom, forms in WORD_FORMS:
        if key in forms:
            return denom

    # Substring match as a last resort, still compounds-first so
    # "two_hundred" cannot be captured by "hundred".
    for denom, forms in WORD_FORMS:
        if any(form in key for form in forms):
            return denom

    # Digits anywhere, e.g. "Indian_500_series".
    digits = "".join(ch for ch in key if ch.isdigit())
    if digits in DENOMINATIONS:
        return digits

    return None


def build_dataset_dir(src: Path, staged: Path) -> dict[str, int]:
    """Copy the source tree into a clean class-per-folder layout."""
    if staged.exists():
        shutil.rmtree(staged)
    staged.mkdir(parents=True)

    counts: dict[str, int] = {}
    unmapped: list[str] = []

    for child in sorted(src.iterdir()):
        if not child.is_dir():
            continue
        canon = normalise(child.name)
        if canon is None:
            # Some Kaggle dumps nest one level (train/ then classes).
            if any(p.is_dir() for p in child.iterdir()):
                for grand in sorted(child.iterdir()):
                    if not grand.is_dir():
                        continue
                    sub = normalise(grand.name)
                    if sub is None:
                        unmapped.append(str(grand.relative_to(src)))
                        continue
                    counts[sub] = counts.get(sub, 0) + _link_images(grand, staged / sub)
            else:
                unmapped.append(child.name)
            continue
        counts[canon] = counts.get(canon, 0) + _link_images(child, staged / canon)

    if unmapped:
        print("  ! ignored unrecognised folders:", ", ".join(unmapped[:10]))
    return counts


def _link_images(src_dir: Path, dst_dir: Path) -> int:
    dst_dir.mkdir(parents=True, exist_ok=True)
    n = 0
    for f in src_dir.rglob("*"):
        if f.suffix.lower() not in (".jpg", ".jpeg", ".png", ".bmp", ".webp"):
            continue
        target = dst_dir / f"{n:05d}{f.suffix.lower()}"
        try:
            os.link(f, target)  # hard link: no copy, no extra disk
        except OSError:
            shutil.copy2(f, target)
        n += 1
    return n


def make_negatives(staged: Path, count: int) -> int:
    """
    Synthesise a starter negative set: random crops, solid colours and noise.

    This exists so the pipeline runs end-to-end on day one. It teaches the
    model "flat, low-detail, uncoloured things are not notes" — genuinely
    useful, but it will NOT cover hands, faces or printed paper. Replace with
    real photos before relying on this in the field.
    """
    from PIL import Image, ImageDraw, ImageFilter

    out = staged / "none"
    out.mkdir(parents=True, exist_ok=True)
    existing = len(list(out.glob("*")))
    if existing >= count:
        return existing

    random.seed(1337)
    for i in range(existing, count):
        img = Image.new("RGB", (IMG_SIZE, IMG_SIZE))
        d = ImageDraw.Draw(img)
        mode = i % 4
        if mode == 0:  # near-neutral wall / floor tone
            base = random.randint(60, 200)
            jitter = random.randint(-12, 12)
            d.rectangle([0, 0, IMG_SIZE, IMG_SIZE],
                        fill=(base, base + jitter, base - jitter))
        elif mode == 1:  # noise
            px = img.load()
            for y in range(IMG_SIZE):
                for x in range(IMG_SIZE):
                    v = random.randint(0, 255)
                    px[x, y] = (v, v, v)
        elif mode == 2:  # coarse blocks, like furniture or doors
            for _ in range(random.randint(3, 8)):
                x0, y0 = random.randint(0, IMG_SIZE), random.randint(0, IMG_SIZE)
                x1, y1 = random.randint(0, IMG_SIZE), random.randint(0, IMG_SIZE)
                c = tuple(random.randint(30, 220) for _ in range(3))
                d.rectangle([min(x0, x1), min(y0, y1), max(x0, x1), max(y0, y1)], fill=c)
        else:  # soft gradient
            for y in range(IMG_SIZE):
                v = int(40 + 160 * y / IMG_SIZE)
                d.line([(0, y), (IMG_SIZE, y)], fill=(v, v, v))
            img = img.filter(ImageFilter.GaussianBlur(2))
        img.save(out / f"synth_{i:05d}.jpg", quality=88)

    return len(list(out.glob("*")))


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--data", required=True, help="dataset root (folder per denomination)")
    ap.add_argument("--out", default="assets/models")
    ap.add_argument("--epochs", type=int, default=12)
    ap.add_argument("--finetune-epochs", type=int, default=8)
    ap.add_argument("--make-negatives", type=int, default=0,
                    help="synthesise N negative images if none/ is absent")
    ap.add_argument("--int8", action="store_true",
                    help="also export an int8-quantised model (~4x smaller)")
    args = ap.parse_args()

    import tensorflow as tf

    src = Path(args.data).expanduser().resolve()
    if not src.is_dir():
        print(f"error: {src} is not a directory", file=sys.stderr)
        return 1

    staged = Path(".currency_staged").resolve()
    print(f"staging dataset from {src} ...")
    counts = build_dataset_dir(src, staged)
    if not counts:
        print("error: no recognisable class folders found", file=sys.stderr)
        return 1

    if "none" not in counts:
        if args.make_negatives:
            n = make_negatives(staged, args.make_negatives)
            counts["none"] = n
            print(f"  synthesised {n} negative images")
        else:
            print(
                "\nERROR: no `none/` class found.\n"
                "The app runs this model continuously, so it MUST be able to say\n"
                "'no note here'. Either add a none/ folder of non-currency photos,\n"
                "or re-run with --make-negatives 800 for a synthetic starter set.\n",
                file=sys.stderr,
            )
            return 1

    print("\nclass counts:")
    for k in sorted(counts):
        print(f"  {k:>6}: {counts[k]}")

    largest = max(v for k, v in counts.items() if k != "none")
    if counts["none"] < largest * 0.5:
        print(f"\n  WARNING: none/ has {counts['none']} images vs {largest} for the "
              f"largest denomination.\n  The model will under-weight it and the app "
              f"will announce phantom notes.\n  Aim for roughly {largest}.\n")

    train_ds = tf.keras.utils.image_dataset_from_directory(
        staged, validation_split=0.2, subset="training", seed=123,
        image_size=(IMG_SIZE, IMG_SIZE), batch_size=BATCH, label_mode="categorical",
    )
    val_ds = tf.keras.utils.image_dataset_from_directory(
        staged, validation_split=0.2, subset="validation", seed=123,
        image_size=(IMG_SIZE, IMG_SIZE), batch_size=BATCH, label_mode="categorical",
    )

    # This ordering is what the Dart side must agree with. It is
    # image_dataset_from_directory's alphabetical folder order, which is why
    # CurrencyService.defaultLabels looks oddly sorted ('10','100','20',...).
    class_names = train_ds.class_names
    print("\nclass order (written to currency_labels.txt):", class_names)

    # Class weighting for imbalance.
    #
    # Real currency datasets are lopsided — this one has ~6x more ten-rupee
    # images than two-thousand. Untreated, the model minimises loss by rarely
    # predicting the rare classes, so the app would seldom identify a ₹2000
    # note and the user would never know why. Weighting the loss inversely to
    # frequency makes each class matter equally.
    total = sum(counts[c] for c in class_names)
    class_weight = {
        i: total / (len(class_names) * max(counts[c], 1))
        for i, c in enumerate(class_names)
    }
    spread = max(class_weight.values()) / min(class_weight.values())
    print(f"class weights (imbalance {spread:.1f}x):")
    for i, c in enumerate(class_names):
        print(f"  {c:>6}: {counts[c]:>5} images  weight {class_weight[i]:.2f}")

    autotune = tf.data.AUTOTUNE
    train_ds = train_ds.cache().shuffle(1000).prefetch(autotune)
    val_ds = val_ds.cache().prefetch(autotune)

    # Notes get held at arbitrary angles, distances and lighting, and the
    # ESP32-CAM is noisy — augment accordingly.
    augment = tf.keras.Sequential([
        tf.keras.layers.RandomFlip("horizontal"),
        tf.keras.layers.RandomRotation(0.15),
        tf.keras.layers.RandomZoom(0.2),
        tf.keras.layers.RandomTranslation(0.1, 0.1),
        tf.keras.layers.RandomContrast(0.3),
        tf.keras.layers.RandomBrightness(0.25),
        # Must come last: it simulates the capture pipeline, which happens
        # after all the real-world variation above.
        make_camera_simulation(tf),
    ], name="augment")

    base = tf.keras.applications.MobileNetV2(
        input_shape=(IMG_SIZE, IMG_SIZE, 3), include_top=False, weights="imagenet")
    base.trainable = False

    # The app feeds pixels already scaled to 0..1, so rescale to MobileNet's
    # expected -1..1 inside the graph. Keep this in sync with
    # CurrencyService._preprocess.
    inputs = tf.keras.Input(shape=(IMG_SIZE, IMG_SIZE, 3))
    x = augment(inputs)
    x = tf.keras.layers.Rescaling(2.0, offset=-1.0)(x)
    x = base(x, training=False)
    x = tf.keras.layers.GlobalAveragePooling2D()(x)
    x = tf.keras.layers.Dropout(0.3)(x)
    outputs = tf.keras.layers.Dense(len(class_names), activation="softmax")(x)
    model = tf.keras.Model(inputs, outputs)

    model.compile(optimizer=tf.keras.optimizers.Adam(1e-3),
                  loss="categorical_crossentropy", metrics=["accuracy"])

    stop = tf.keras.callbacks.EarlyStopping(
        monitor="val_accuracy", patience=4, restore_best_weights=True)

    print("\n=== phase 1: frozen backbone ===")
    model.fit(train_ds, validation_data=val_ds, epochs=args.epochs,
              callbacks=[stop], class_weight=class_weight)

    if args.finetune_epochs > 0:
        print("\n=== phase 2: fine-tuning top of backbone ===")
        base.trainable = True
        for layer in base.layers[:-40]:
            layer.trainable = False
        model.compile(optimizer=tf.keras.optimizers.Adam(1e-5),
                      loss="categorical_crossentropy", metrics=["accuracy"])
        model.fit(train_ds, validation_data=val_ds,
                  epochs=args.finetune_epochs, callbacks=[stop],
                  class_weight=class_weight)

    loss, acc = model.evaluate(val_ds, verbose=0)
    print(f"\nvalidation accuracy: {acc:.4f}")
    if acc < 0.90:
        print("  NOTE: below 0.90. The app's 0.85 confidence gate will reject most\n"
              "  frames, so it will feel unresponsive. More data per class helps most.")

    # The app strips augmentation-time behaviour by exporting inference mode,
    # but feeds 0..1 pixels — so export a graph WITHOUT the augment layer.
    infer_in = tf.keras.Input(shape=(IMG_SIZE, IMG_SIZE, 3))
    y = tf.keras.layers.Rescaling(2.0, offset=-1.0)(infer_in)
    y = base(y, training=False)
    y = tf.keras.layers.GlobalAveragePooling2D()(y)
    y = model.layers[-1](y)
    infer_model = tf.keras.Model(infer_in, y)

    out_dir = Path(args.out)
    out_dir.mkdir(parents=True, exist_ok=True)

    conv = tf.lite.TFLiteConverter.from_keras_model(infer_model)
    conv.optimizations = [tf.lite.Optimize.DEFAULT]
    tflite = conv.convert()
    (out_dir / "currency.tflite").write_bytes(tflite)

    if args.int8:
        def rep():
            for images, _ in train_ds.take(100):
                yield [tf.cast(images, tf.float32) / 255.0]
        conv8 = tf.lite.TFLiteConverter.from_keras_model(infer_model)
        conv8.optimizations = [tf.lite.Optimize.DEFAULT]
        conv8.representative_dataset = rep
        conv8.target_spec.supported_ops = [tf.lite.OpsSet.TFLITE_BUILTINS_INT8]
        conv8.inference_input_type = tf.uint8
        conv8.inference_output_type = tf.uint8
        (out_dir / "currency_int8.tflite").write_bytes(conv8.convert())
        print(f"wrote {out_dir/'currency_int8.tflite'}")

    (out_dir / "currency_labels.txt").write_text("\n".join(class_names), encoding="utf-8")

    print(f"\nwrote {out_dir/'currency.tflite'}")
    print(f"wrote {out_dir/'currency_labels.txt'}")
    print("\nAdd both to pubspec.yaml under flutter: assets: and rebuild.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
