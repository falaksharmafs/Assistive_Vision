import 'dart:math';
import 'dart:typed_data';

import 'package:image/image.dart' as img;
import 'package:tflite_flutter/tflite_flutter.dart';

import '../models/depth_map.dart';

/// Monocular depth estimation with MiDaS.
///
/// WHY THIS EARNS ITS COST
/// -----------------------
/// YOLO can only report things it has a class for. COCO's 80 classes do not
/// include walls, poles, gates, kerbs, steps, open drains, low-hanging
/// branches, parked scooters or half-open doors — which is most of what a
/// blind pedestrian actually collides with. A depth map does not care what
/// something is called; if it is physically there and close, it shows up.
///
/// It also fixes a real flaw in the old distance logic. Box area is a terrible
/// proximity proxy across classes: a bus fifty metres away has a larger box
/// than a chair two metres away. Depth ranks them correctly.
///
/// WHAT IT CANNOT DO
/// -----------------
/// MiDaS outputs *relative inverse depth* on an arbitrary, per-frame scale.
/// It cannot produce metres on its own. Reading a number straight off it and
/// speaking "2.3 metres" would be fabricated precision — and for a user
/// deciding whether to step forward, a confidently wrong distance is worse
/// than an honest "close". Metres only appear once [DepthCalibration] has
/// anchored the scale against something of known real size, and even then
/// they are spoken as coarse ranges.
///
/// MODEL
/// -----
/// Optional, like currency — navigation works without it. Fetch
/// `midas_v2_1_small` TFLite (Intel, via Kaggle Models / TF Hub) and drop it
/// at `assets/models/midas.tflite`. Input 256x256x3, output 256x256.
class DepthService {
  late final Interpreter _interpreter;
  late final int _inputSize;
  late final int _outWidth;
  late final int _outHeight;
  late final Float32List _inputBuffer;
  late final Uint8List _inputBytes;

  /// MiDaS expects ImageNet-normalised input rather than plain 0..1.
  static const _mean = [0.485, 0.456, 0.406];
  static const _std = [0.229, 0.224, 0.225];

  bool _ready = false;
  bool get isReady => _ready;

  void initFromBuffer(Uint8List modelBytes, {int threads = 2}) {
    final options = InterpreterOptions()..threads = threads;
    try {
      options.addDelegate(XNNPackDelegate(
        options: XNNPackDelegateOptions(numThreads: threads),
      ));
    } catch (_) {
      // Plain CPU still works.
    }

    _interpreter = Interpreter.fromBuffer(modelBytes, options: options);

    final inShape = _interpreter.getInputTensor(0).shape; // [1, S, S, 3]
    _inputSize = inShape[1];

    final outShape = _interpreter.getOutputTensor(0).shape;
    // Output is [1, H, W] or [1, H, W, 1] depending on the export.
    _outHeight = outShape.length >= 3 ? outShape[1] : _inputSize;
    _outWidth = outShape.length >= 3 ? outShape[2] : _inputSize;

    _inputBuffer = Float32List(_inputSize * _inputSize * 3);
    _inputBytes = _inputBuffer.buffer.asUint8List();

    _ready = true;
  }

  DepthMap? estimate(img.Image image) {
    if (!_ready) return null;

    _preprocess(image);
    _interpreter.runInference([_inputBytes]);

    final raw = _interpreter.getOutputTensor(0).data;
    final out = Float32List.view(
      raw.buffer,
      raw.offsetInBytes,
      raw.lengthInBytes ~/ 4,
    );

    final count = _outWidth * _outHeight;
    if (out.length < count) return null;

    // Min-max normalise so downstream code has a stable 0..1 scale, with 1
    // meaning nearest. MiDaS emits inverse depth, so larger is already nearer.
    var lo = double.infinity, hi = -double.infinity;
    for (var i = 0; i < count; i++) {
      final v = out[i];
      if (v < lo) lo = v;
      if (v > hi) hi = v;
    }

    final span = hi - lo;
    final normalised = Float32List(count);
    if (span.abs() < 1e-6) {
      // Perfectly flat map — a blank wall, or the model failing. Report it as
      // flat rather than amplifying noise into fake structure.
      for (var i = 0; i < count; i++) {
        normalised[i] = 0.5;
      }
    } else {
      for (var i = 0; i < count; i++) {
        normalised[i] = (out[i] - lo) / span;
      }
    }

    return DepthMap(
      values: normalised,
      width: _outWidth,
      height: _outHeight,
      rawMin: lo,
      rawMax: hi,
    );
  }

  /// Scans the walking corridor for anything close, labelled or not.
  ///
  /// Splits the frame into left/centre/right columns and looks only at the
  /// lower portion — the part of the view the user is about to walk into.
  /// The top of the frame is sky, ceilings and distant scenery, and including
  /// it produced constant false alarms on overhead lights.
  static DepthObstacle? findObstacle(
    DepthMap depth, {
    DepthCalibration? calibration,
    double nearnessThreshold = 0.62,
  }) {
    if (depth.isFlat) return null;

    // Lower 60% of the frame, ignoring the very bottom rows which are
    // usually the user's own feet or the ground immediately underfoot.
    final yStart = (depth.height * 0.40).round();
    final yEnd = (depth.height * 0.92).round();

    const columns = [
      ('left', 0.0, 0.34),
      ('ahead', 0.34, 0.66),
      ('right', 0.66, 1.0),
    ];

    String? bestDirection;
    var bestNearness = 0.0;

    for (final (name, from, to) in columns) {
      final xStart = (depth.width * from).round();
      final xEnd = (depth.width * to).round();

      // Upper-quartile nearness within the column, same reasoning as
      // DepthMap.nearnessIn: robust to both background and single hot pixels.
      final samples = <double>[];
      for (var y = yStart; y < yEnd; y += 2) {
        for (var x = xStart; x < xEnd; x += 2) {
          samples.add(depth.at(x, y));
        }
      }
      if (samples.isEmpty) continue;

      samples.sort();
      final nearness =
          samples[(samples.length * 0.90).floor().clamp(0, samples.length - 1)];

      // Centre is weighted up: something dead ahead will be walked into,
      // something at the edge will be walked past.
      final weighted = name == 'ahead' ? nearness * 1.12 : nearness;

      if (weighted > bestNearness) {
        bestNearness = weighted;
        bestDirection = name;
      }
    }

    if (bestDirection == null || bestNearness < nearnessThreshold) return null;

    return DepthObstacle(
      direction: bestDirection,
      nearness: min(1.0, bestNearness),
      metres: calibration?.metresFor(min(1.0, bestNearness)),
    );
  }

  void _preprocess(img.Image image) {
    // MiDaS is trained on whole scenes and tolerates a plain resize better
    // than YOLO does; letterboxing here would inject two grey bars that the
    // model reads as flat surfaces at a fixed depth.
    final resized = img.copyResize(
      image,
      width: _inputSize,
      height: _inputSize,
      interpolation: img.Interpolation.linear,
    );

    final bytes = resized.getBytes(order: img.ChannelOrder.rgb);

    for (var i = 0, p = 0; i < bytes.length; i += 3, p += 3) {
      _inputBuffer[p] = (bytes[i] / 255.0 - _mean[0]) / _std[0];
      _inputBuffer[p + 1] = (bytes[i + 1] / 255.0 - _mean[1]) / _std[1];
      _inputBuffer[p + 2] = (bytes[i + 2] / 255.0 - _mean[2]) / _std[2];
    }
  }

  void close() {
    if (_ready) _interpreter.close();
  }
}
