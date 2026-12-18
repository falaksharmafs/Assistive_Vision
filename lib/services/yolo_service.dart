import 'dart:math';
import 'dart:typed_data';

import 'package:image/image.dart' as img;
import 'package:tflite_flutter/tflite_flutter.dart';

import '../models/detection.dart';

/// YOLOv8 object detector.
///
/// This runs inside the vision isolate, so it must never touch Flutter
/// bindings or rootBundle — the model bytes and labels are handed to
/// [initFromBuffer] by the isolate host.
///
/// Performance notes (this is the hot path at ~15 FPS):
///  * Input and output cross the FFI boundary as raw byte buffers. The old
///    implementation built a `List<List<List<List<double>>>>` — 1.2M boxed
///    doubles per frame — and read the output back into a 705k-element nested
///    list. Both are gone; we write one [Float32List] and read one.
///  * The scratch input buffer is allocated once and reused.
class YoloService {
  late final Interpreter _interpreter;
  late final List<String> labels;

  /// Square model input edge, read from the model itself (320 or 640).
  late final int inputSize;

  /// Output geometry, read from the model. Standard YOLOv8 export is
  /// [1, 4 + numClasses, numAnchors] e.g. [1, 84, 8400].
  late final int _numChannels;
  late final int _numAnchors;

  /// True when the output is laid out [1, anchors, channels] instead of the
  /// usual [1, channels, anchors]. Some exporters transpose it.
  late final bool _anchorsFirst;

  /// Reused input scratch buffer.
  late final Float32List _inputBuffer;
  late final Uint8List _inputBytes;

  /// Letterbox state from the most recent [_preprocess], needed to map boxes
  /// back onto the original frame.
  double _padX = 0, _padY = 0, _scaledW = 1, _scaledH = 1;

  /// Whether model box coords are pixel-space (0..inputSize) or already
  /// normalised (0..1). Exporters differ, so we detect it on first use rather
  /// than guessing — guessing wrong is a silent 640x error.
  bool? _coordsArePixels;

  double confidenceThreshold;
  double iouThreshold;
  int maxDetections;

  YoloService({
    this.confidenceThreshold = 0.45,
    this.iouThreshold = 0.45,
    this.maxDetections = 10,
  });

  /// [modelBytes] and [labelData] are passed in rather than loaded here so
  /// this class stays isolate-safe.
  void initFromBuffer(Uint8List modelBytes, String labelData, {int threads = 4}) {
    final options = InterpreterOptions()..threads = threads;
    try {
      options.addDelegate(XNNPackDelegate(
        options: XNNPackDelegateOptions(numThreads: threads),
      ));
    } catch (_) {
      // XNNPACK is unavailable on some builds; plain CPU still works.
    }

    _interpreter = Interpreter.fromBuffer(modelBytes, options: options);

    labels = labelData
        .split('\n')
        .map((l) => l.trim()) // strips the CRLF the label file ships with
        .where((l) => l.isNotEmpty)
        .toList();

    final inShape = _interpreter.getInputTensor(0).shape; // [1, S, S, 3]
    inputSize = inShape[1];

    final outShape = _interpreter.getOutputTensor(0).shape; // [1, 84, 8400]
    // The channel count is always the smaller of the two trailing dims.
    _anchorsFirst = outShape[1] > outShape[2];
    _numChannels = _anchorsFirst ? outShape[2] : outShape[1];
    _numAnchors = _anchorsFirst ? outShape[1] : outShape[2];

    _inputBuffer = Float32List(inputSize * inputSize * 3);
    _inputBytes = _inputBuffer.buffer.asUint8List();
  }

  int get numClasses => _numChannels - 4;

  List<Detection> detect(img.Image image) {
    _preprocess(image);

    _interpreter.runInference([_inputBytes]);

    // Read the output tensor as a flat Float32List — no nested allocation.
    // `data` is an unmodifiable view over native memory, so take an explicit
    // typed view rather than assuming a zero byte offset.
    final raw = _interpreter.getOutputTensor(0).data;
    final out = Float32List.view(
      raw.buffer,
      raw.offsetInBytes,
      raw.lengthInBytes ~/ 4,
    );

    return _nms(_decode(out));
  }

  /// Letterbox resize into [_inputBuffer].
  ///
  /// Plain `copyResize` to a square distorts a 4:3 camera frame, which skews
  /// both box shape and the left/right direction we speak aloud. Letterboxing
  /// preserves aspect ratio and pads with YOLO's conventional grey (114).
  void _preprocess(img.Image image) {
    final s = inputSize;
    final scale = min(s / image.width, s / image.height);
    final nw = (image.width * scale).round();
    final nh = (image.height * scale).round();

    final resized = img.copyResize(
      image,
      width: nw,
      height: nh,
      interpolation: img.Interpolation.linear,
    );

    _scaledW = nw.toDouble();
    _scaledH = nh.toDouble();
    _padX = ((s - nw) / 2).floorToDouble();
    _padY = ((s - nh) / 2).floorToDouble();

    // Grey fill for the padding bars.
    const pad = 114.0 / 255.0;
    _inputBuffer.fillRange(0, _inputBuffer.length, pad);

    // Flat RGB bytes are far cheaper than per-pixel getPixel() calls.
    final src = resized.getBytes(order: img.ChannelOrder.rgb);
    final px = _padX.toInt();
    final py = _padY.toInt();

    var srcIdx = 0;
    for (var y = 0; y < nh; y++) {
      // Destination index of the first channel of row y.
      var dstIdx = (((y + py) * s) + px) * 3;
      for (var x = 0; x < nw; x++) {
        _inputBuffer[dstIdx++] = src[srcIdx++] / 255.0;
        _inputBuffer[dstIdx++] = src[srcIdx++] / 255.0;
        _inputBuffer[dstIdx++] = src[srcIdx++] / 255.0;
      }
    }
  }

  /// Reads value at [channel], [anchor] honouring the output layout.
  double _at(Float32List o, int channel, int anchor) => _anchorsFirst
      ? o[anchor * _numChannels + channel]
      : o[channel * _numAnchors + anchor];

  List<Detection> _decode(Float32List out) {
    final results = <Detection>[];
    final nc = min(numClasses, labels.length);

    // Detect the coordinate convention once, from the widest box we can find.
    if (_coordsArePixels == null) {
      var maxCoord = 0.0;
      for (var i = 0; i < _numAnchors; i += 37) {
        final v = _at(out, 2, i); // width channel
        if (v > maxCoord) maxCoord = v;
      }
      // Normalised widths never exceed ~1.0; pixel-space ones run to ~640.
      _coordsArePixels = maxCoord > 2.0;
    }
    final coordScale = _coordsArePixels! ? 1.0 : inputSize.toDouble();

    for (var i = 0; i < _numAnchors; i++) {
      // NOTE: YOLOv8 exports already apply sigmoid to class scores. The
      // previous implementation applied it a second time, which squashed
      // every score into [0.5, 0.73] so all 8400 anchors passed the
      // threshold. Use the raw score.
      var best = 0.0;
      var bestClass = 0;
      for (var c = 0; c < nc; c++) {
        final score = _at(out, 4 + c, i);
        if (score > best) {
          best = score;
          bestClass = c;
        }
      }

      if (best < confidenceThreshold) continue;

      // Box in letterboxed input pixels.
      final cx = _at(out, 0, i) * coordScale;
      final cy = _at(out, 1, i) * coordScale;
      final w = _at(out, 2, i) * coordScale;
      final h = _at(out, 3, i) * coordScale;

      // Undo the letterbox, then normalise against the ORIGINAL frame.
      final x0 = (cx - w / 2 - _padX) / _scaledW;
      final y0 = (cy - h / 2 - _padY) / _scaledH;
      final bw = w / _scaledW;
      final bh = h / _scaledH;

      // Clip to frame; boxes can legitimately run off the edge.
      final cx0 = x0.clamp(0.0, 1.0);
      final cy0 = y0.clamp(0.0, 1.0);
      final cx1 = (x0 + bw).clamp(0.0, 1.0);
      final cy1 = (y0 + bh).clamp(0.0, 1.0);
      if (cx1 <= cx0 || cy1 <= cy0) continue;

      results.add(Detection(
        label: labels[bestClass],
        classId: bestClass,
        confidence: best,
        x: cx0,
        y: cy0,
        width: cx1 - cx0,
        height: cy1 - cy0,
      ));
    }

    return results;
  }

  /// Class-aware non-max suppression: a chair overlapping a person should not
  /// suppress the person.
  List<Detection> _nms(List<Detection> boxes) {
    if (boxes.isEmpty) return const [];

    boxes.sort((a, b) => b.confidence.compareTo(a.confidence));
    if (boxes.length > 200) boxes = boxes.sublist(0, 200);

    final selected = <Detection>[];
    final suppressed = List<bool>.filled(boxes.length, false);

    for (var i = 0; i < boxes.length; i++) {
      if (suppressed[i]) continue;
      selected.add(boxes[i]);
      if (selected.length >= maxDetections) break;

      for (var j = i + 1; j < boxes.length; j++) {
        if (suppressed[j]) continue;
        if (boxes[j].classId != boxes[i].classId) continue;
        if (_iou(boxes[i], boxes[j]) > iouThreshold) suppressed[j] = true;
      }
    }

    return selected;
  }

  double _iou(Detection a, Detection b) {
    final x1 = max(a.x, b.x);
    final y1 = max(a.y, b.y);
    final x2 = min(a.x + a.width, b.x + b.width);
    final y2 = min(a.y + a.height, b.y + b.height);

    final iw = x2 - x1;
    final ih = y2 - y1;
    if (iw <= 0 || ih <= 0) return 0;

    final inter = iw * ih;
    return inter / (a.area + b.area - inter + 1e-6);
  }

  void close() => _interpreter.close();
}
