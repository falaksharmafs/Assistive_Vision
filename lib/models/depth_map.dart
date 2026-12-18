import 'dart:math';
import 'dart:typed_data';

/// A relative depth map produced by MiDaS.
///
/// IMPORTANT: MiDaS emits *relative inverse depth*, not metres. Larger values
/// mean nearer, but the scale is arbitrary and changes from frame to frame —
/// there is no way to read a distance in metres out of it directly. Anything
/// that wants metres has to anchor the scale against something of known real
/// size (see [DepthCalibration]).
///
/// Values here are min-max normalised to 0..1 within the frame, where 1 is
/// the nearest thing visible.
class DepthMap {
  final Float32List values;
  final int width;
  final int height;

  /// Raw (un-normalised) inverse depth range this frame, kept so callers can
  /// tell a flat scene from one with real depth variation.
  final double rawMin;
  final double rawMax;

  const DepthMap({
    required this.values,
    required this.width,
    required this.height,
    required this.rawMin,
    required this.rawMax,
  });

  bool get isFlat => (rawMax - rawMin).abs() < 1e-3;

  double at(int x, int y) {
    final cx = x.clamp(0, width - 1);
    final cy = y.clamp(0, height - 1);
    return values[cy * width + cx];
  }

  /// Sample at normalised 0..1 coordinates.
  double atNormalised(double nx, double ny) =>
      at((nx * width).round(), (ny * height).round());

  /// Robust nearness for a normalised box: the 75th percentile of samples
  /// inside it.
  ///
  /// Not the mean — a box usually contains background around the object, and
  /// averaging pulls the reading toward the background. Not the max either,
  /// which latches onto a single noisy pixel. The upper quartile tracks "the
  /// near surface of the thing" well.
  double nearnessIn(double x, double y, double w, double h) {
    final x0 = (x * width).round().clamp(0, width - 1);
    final y0 = (y * height).round().clamp(0, height - 1);
    final x1 = ((x + w) * width).round().clamp(x0 + 1, width);
    final y1 = ((y + h) * height).round().clamp(y0 + 1, height);

    final samples = <double>[];
    final stepX = max(1, (x1 - x0) ~/ 12);
    final stepY = max(1, (y1 - y0) ~/ 12);

    for (var yy = y0; yy < y1; yy += stepY) {
      for (var xx = x0; xx < x1; xx += stepX) {
        samples.add(values[yy * width + xx]);
      }
    }

    if (samples.isEmpty) return 0;
    samples.sort();
    return samples[(samples.length * 0.75).floor().clamp(0, samples.length - 1)];
  }
}

/// An obstacle found from depth alone, with no class label.
///
/// This is the whole reason depth earns its cost. COCO's 80 classes do not
/// include walls, poles, gates, kerbs, steps, open drains, low-hanging
/// branches, parked scooters or half-closed doors — and those are exactly
/// what a blind pedestrian in an Indian street walks into. A detector can
/// only report what it has a class for; a depth map reports whatever is
/// physically there.
class DepthObstacle {
  /// 'left', 'ahead' or 'right'.
  final String direction;

  /// Normalised nearness 0..1, 1 being closest in frame.
  final double nearness;

  /// Approximate metres, when the scale has been anchored. Null otherwise —
  /// and null must be reported as "close", never as a fabricated number.
  final double? metres;

  const DepthObstacle({
    required this.direction,
    required this.nearness,
    this.metres,
  });

  Map<String, dynamic> toMap() => {
        'direction': direction,
        'nearness': nearness,
        'metres': metres,
      };

  factory DepthObstacle.fromMap(Map<String, dynamic> m) => DepthObstacle(
        direction: m['direction'] as String,
        nearness: m['nearness'] as double,
        metres: m['metres'] as double?,
      );
}

/// Converts MiDaS's arbitrary scale into approximate metres.
///
/// The trick: some detections have a known real-world size. A person is about
/// 1.7 m tall, a car about 1.5 m, a door about 2.0 m. Pinhole geometry turns
/// their pixel height into a distance estimate, and that distance paired with
/// their MiDaS nearness fixes the scale constant for the whole frame.
///
/// Accuracy is modest — expect tens of percent, worse for partially visible
/// objects — so callers should round hard and speak ranges, never decimals.
class DepthCalibration {
  /// Typical real heights in metres. Only classes whose height is genuinely
  /// consistent are listed; a "chair" or "dog" varies far too much to anchor
  /// anything.
  static const Map<String, double> knownHeights = {
    'person': 1.70,
    'car': 1.50,
    'bus': 3.00,
    'truck': 3.20,
    'motorcycle': 1.10,
    'bicycle': 1.05,
    'stop sign': 2.10,
    'traffic light': 3.00,
  };

  /// Vertical field of view of the ESP32-CAM's OV2640 module, in radians.
  /// The stock lens is about 65 degrees diagonal, giving roughly 40 vertical
  /// on a 4:3 sensor.
  static const double _verticalFovRad = 0.70;

  /// Running scale constant k, where metres ≈ k / nearness.
  double? _k;
  int _samples = 0;

  bool get isCalibrated => _k != null;

  /// Distance from apparent size alone, independent of MiDaS.
  ///
  /// [normalisedHeight] is the box height as a fraction of frame height.
  static double? distanceFromSize(String label, double normalisedHeight) {
    final real = knownHeights[label];
    if (real == null || normalisedHeight <= 0.01) return null;

    // Pinhole: d = realHeight / (2 * tan(fov/2) * fractionOfFrame)
    final d = real / (2 * tan(_verticalFovRad / 2) * normalisedHeight);

    // Beyond this the estimate is noise; below it the object is touching the
    // lens and the model has bigger problems.
    if (d < 0.3 || d > 40) return null;
    return d;
  }

  /// Feed a (distance, nearness) pair to refine the scale.
  void observe(double metres, double nearness) {
    if (nearness <= 0.02 || metres <= 0) return;
    final k = metres * nearness;

    // Exponential moving average — the scale drifts as the scene changes, so
    // recent observations should dominate without throwing away history.
    _k = _k == null ? k : (_k! * 0.7 + k * 0.3);
    _samples++;
  }

  /// Approximate metres for a nearness value, or null if not yet anchored.
  double? metresFor(double nearness) {
    final k = _k;
    if (k == null || _samples < 2 || nearness <= 0.02) return null;
    final d = k / nearness;
    if (d < 0.2 || d > 40) return null;
    return d;
  }

  /// Speech-friendly distance. Deliberately coarse: the underlying estimate
  /// does not support decimals, and "about two metres" is both more honest
  /// and easier to act on than "2.3 metres".
  static String describe(double metres) {
    if (metres < 0.8) return 'right in front of you';
    if (metres < 1.5) return 'about a metre away';
    if (metres < 2.5) return 'about two metres away';
    if (metres < 3.5) return 'about three metres away';
    if (metres < 5) return 'about four metres away';
    if (metres < 8) return 'about six metres away';
    if (metres < 15) return 'about ten metres away';
    return 'far away';
  }

  void reset() {
    _k = null;
    _samples = 0;
  }
}
