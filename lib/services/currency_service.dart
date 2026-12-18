import 'dart:math';
import 'dart:typed_data';

import 'package:image/image.dart' as img;
import 'package:tflite_flutter/tflite_flutter.dart';

import '../models/currency_result.dart';

/// Indian banknote denomination classifier.
///
/// This is the hard part of "recognise a note without the user pressing
/// anything". A plain 6-class classifier is *always* confident about
/// something — point it at a wall and it will still insist it sees a ₹500
/// note. Running that continuously would make the app announce garbage
/// non-stop, which for a blind user is worse than no feature at all.
///
/// Three gates make always-on viable:
///
///  1. **A `none` class.** The model is trained with a negative class of
///     non-currency images. This is the gate that actually matters; the
///     others only clean up the edges. See tools/train_currency.py.
///  2. **Confidence + margin.** Top-1 must clear [minConfidence] AND beat
///     the runner-up by [minMargin]. Kills ambiguous frames.
///  3. **Temporal voting + latch.** The same denomination must win
///     [votesRequired] classifications in a row before we announce it, and
///     it will not be announced again until the note has been absent for
///     [_absenceToClear] consecutive misses.
///
/// A cheap saturation/edge pre-gate ([looksLikeNote]) skips the classifier
/// entirely on plainly empty scenes, so the common case costs almost nothing.
class CurrencyService {
  /// Class order MUST match the training script's sorted folder order.
  /// tools/train_currency.py writes the authoritative list to labels.txt.
  static const List<String> defaultLabels = [
    '10',
    '100',
    '20',
    '200',
    '2000',
    '50',
    '500',
    'none',
  ];

  late final Interpreter _interpreter;
  late final List<String> _labels;
  late final int _inputSize;
  late final Float32List _inputBuffer;
  late final Uint8List _inputBytes;
  late final bool _quantised;

  final double minConfidence;
  final double minMargin;
  final int votesRequired;

  /// Relaxed gates for an explicitly requested check, where the user is
  /// waiting on an answer and intent is not in doubt.
  final double onDemandConfidence;
  final double onDemandMargin;
  final int onDemandVotes;

  /// Consecutive non-detections before the latch releases and the same note
  /// may be announced again.
  static const int _absenceToClear = 6;

  final List<int> _recentVotes = [];
  int _absentCount = 0;
  int? _latchedDenomination;

  bool _ready = false;
  bool get isReady => _ready;

  CurrencyService({
    this.minConfidence = 0.85,
    this.minMargin = 0.25,
    this.votesRequired = 4,
    this.onDemandConfidence = 0.70,
    this.onDemandMargin = 0.12,
    this.onDemandVotes = 2,
  });

  void initFromBuffer(Uint8List modelBytes, String? labelData,
      {int threads = 2}) {
    final options = InterpreterOptions()..threads = threads;
    try {
      options.addDelegate(XNNPackDelegate(
        options: XNNPackDelegateOptions(numThreads: threads),
      ));
    } catch (_) {
      // Fall back to plain CPU.
    }

    _interpreter = Interpreter.fromBuffer(modelBytes, options: options);

    _labels = (labelData == null || labelData.trim().isEmpty)
        ? defaultLabels
        : labelData
            .split('\n')
            .map((l) => l.trim())
            .where((l) => l.isNotEmpty)
            .toList();

    final inTensor = _interpreter.getInputTensor(0);
    _inputSize = inTensor.shape[1];
    _quantised = inTensor.type == TensorType.uint8;

    _inputBuffer = Float32List(_inputSize * _inputSize * 3);
    _inputBytes = _quantised
        ? Uint8List(_inputSize * _inputSize * 3)
        : _inputBuffer.buffer.asUint8List();

    _ready = true;
  }

  /// Cheap pre-gate run on a small thumbnail.
  ///
  /// A banknote held up for identification fills a big part of the frame and
  /// is strongly coloured. Empty corridors, walls and floors are desaturated.
  /// This is intentionally permissive — it only needs to reject the obvious
  /// nothing-there case so we skip the classifier most of the time.
  static bool looksLikeNote(img.Image image) {
    const sample = 32;
    final thumb = img.copyResize(image,
        width: sample,
        height: sample,
        interpolation: img.Interpolation.nearest);
    final bytes = thumb.getBytes(order: img.ChannelOrder.rgb);

    var saturated = 0;
    for (var i = 0; i < bytes.length; i += 3) {
      final r = bytes[i], g = bytes[i + 1], b = bytes[i + 2];
      final mx = max(r, max(g, b));
      final mn = min(r, min(g, b));
      if (mx == 0) continue;
      // Saturation of the HSV cone, plus a floor on brightness so dark noise
      // does not read as colourful.
      final sat = (mx - mn) / mx;
      if (sat > 0.25 && mx > 60) saturated++;
    }

    final ratio = saturated / (sample * sample);
    return ratio > 0.18;
  }

  /// Runs one classification. Returns the *gated* result — [CurrencyResult.none]
  /// unless confidence and margin both pass.
  ///
  /// [onDemand] relaxes the gates for an explicitly requested check. That is
  /// not sloppiness, it is a different problem: in always-on mode a wrong
  /// announcement is unprompted and misleading, so silence is the right
  /// failure. When the user has deliberately asked, silence is simply broken —
  /// they are standing there holding a note waiting for an answer. Intent is
  /// certain, so we can afford a lower bar and report failure out loud.
  CurrencyResult classify(img.Image image, {bool onDemand = false}) {
    if (!_ready) return CurrencyResult.none;

    _preprocess(image);
    _interpreter.runInference([_inputBytes]);

    final outTensor = _interpreter.getOutputTensor(0);
    final raw = outTensor.data;

    List<double> scores;
    if (outTensor.type == TensorType.uint8) {
      final q = outTensor.params;
      scores = List<double>.generate(
        raw.length,
        (i) => (raw[i] - q.zeroPoint) * q.scale,
      );
    } else {
      scores = Float32List.view(
        raw.buffer,
        raw.offsetInBytes,
        raw.lengthInBytes ~/ 4,
      );
    }

    if (scores.length < _labels.length) return CurrencyResult.none;

    // Top-1 and top-2.
    var bestIdx = 0, secondIdx = -1;
    var best = -1.0, second = -1.0;
    for (var i = 0; i < _labels.length; i++) {
      final s = scores[i];
      if (s > best) {
        second = best;
        secondIdx = bestIdx;
        best = s;
        bestIdx = i;
      } else if (s > second) {
        second = s;
        secondIdx = i;
      }
    }
    if (secondIdx < 0) second = 0;

    final margin = best - second;
    final label = _labels[bestIdx];

    // Gate 2: the negative class, confidence, and margin.
    //
    // The `none` class is never overridden, even on demand — if the model
    // says there is no note, relaxing that would be inventing money.
    final confidenceBar = onDemand ? onDemandConfidence : minConfidence;
    final marginBar = onDemand ? onDemandMargin : minMargin;

    if (label == 'none' || best < confidenceBar || margin < marginBar) {
      return CurrencyResult(confidence: best, margin: margin);
    }

    final denomination = int.tryParse(label);
    if (denomination == null) {
      return CurrencyResult(confidence: best, margin: margin);
    }

    return CurrencyResult(
      denomination: denomination,
      confidence: best,
      margin: margin,
    );
  }

  /// Gate 3. Feed every gated classification through here; it returns a
  /// denomination only on the frame where it becomes announceable.
  ///
  /// Returns null on every other frame, including while the same note is
  /// still being held up — that latch is what stops the app repeating
  /// "five hundred rupees" ten times a second.
  int? vote(CurrencyResult result, {bool onDemand = false}) {
    final required = onDemand ? onDemandVotes : votesRequired;

    if (!result.hasNote) {
      _absentCount++;
      if (_absentCount >= _absenceToClear) {
        _recentVotes.clear();
        _latchedDenomination = null;
      }
      return null;
    }

    _absentCount = 0;
    _recentVotes.add(result.denomination!);
    if (_recentVotes.length > required) _recentVotes.removeAt(0);

    if (_recentVotes.length < required) return null;

    // Unanimous across the window, or it does not count.
    final first = _recentVotes.first;
    if (_recentVotes.any((v) => v != first)) return null;

    // The latch stops always-on mode repeating "five hundred rupees" ten
    // times a second. An explicit request must bypass it — the user asking
    // again about the same note is precisely a request to hear it again.
    if (!onDemand && _latchedDenomination == first) return null;

    _latchedDenomination = first;
    return first;
  }

  /// Clears vote history so an explicit check starts from a clean slate
  /// rather than inheriting frames from before the user asked.
  void beginOnDemand() {
    _recentVotes.clear();
    _latchedDenomination = null;
    _absentCount = 0;
  }

  void _preprocess(img.Image image) {
    // Centre-crop to square before resizing. A note held up to the camera
    // sits in the middle; cropping keeps its aspect ratio intact rather than
    // squashing it, which matters because denomination cues are partly in the
    // note's proportions.
    final side = min(image.width, image.height);
    final cropped = img.copyCrop(
      image,
      x: (image.width - side) ~/ 2,
      y: (image.height - side) ~/ 2,
      width: side,
      height: side,
    );

    final resized = img.copyResize(
      cropped,
      width: _inputSize,
      height: _inputSize,
      interpolation: img.Interpolation.linear,
    );

    final bytes = resized.getBytes(order: img.ChannelOrder.rgb);

    if (_quantised) {
      _inputBytes.setRange(0, bytes.length, bytes);
    } else {
      for (var i = 0; i < bytes.length; i++) {
        _inputBuffer[i] = bytes[i] / 255.0;
      }
    }
  }

  void close() {
    if (_ready) _interpreter.close();
  }
}
