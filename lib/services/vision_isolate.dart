import 'dart:async';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:image/image.dart' as img;

import '../models/currency_result.dart';
import '../models/depth_map.dart';
import '../models/detection.dart';
import 'currency_service.dart';
import 'depth_service.dart';
import 'traffic_light_reader.dart';
import 'yolo_service.dart';

/// Everything the vision pipeline produced for one frame.
class VisionResult {
  final List<Detection> detections;

  /// Non-null only on frames where the currency classifier actually ran.
  final CurrencyResult? currency;

  /// Denomination to announce, already through the temporal-vote latch.
  /// Non-null on exactly the one frame where it becomes announceable.
  final int? announceDenomination;

  /// True when this result came from an explicit user request rather than
  /// background scanning. The caller needs to know because a failed explicit
  /// check must be spoken ("no note detected") while a failed background scan
  /// must stay silent.
  final bool currencyOnDemand;

  /// Set when an explicit check ran out of attempts without identifying a
  /// note. Always-on mode never sets this.
  final bool currencyGaveUp;

  /// Wall-clock time spent inside the isolate for this frame.
  final int inferenceMs;

  /// Source frame dimensions. The UI needs these to align the box overlay
  /// with a BoxFit.cover preview, and it never decodes a frame itself.
  final int frameWidth;
  final int frameHeight;

  /// An unlabelled obstacle found from depth alone — a wall, pole, kerb or
  /// anything else COCO has no class for. Null when depth is unavailable or
  /// the corridor is clear.
  final DepthObstacle? depthObstacle;

  const VisionResult({
    required this.detections,
    this.currency,
    this.announceDenomination,
    this.currencyOnDemand = false,
    this.currencyGaveUp = false,
    required this.inferenceMs,
    this.frameWidth = 0,
    this.frameHeight = 0,
    this.depthObstacle,
  });

  double get frameAspect =>
      (frameWidth > 0 && frameHeight > 0) ? frameWidth / frameHeight : 4 / 3;
}

/// Host-side handle to the vision isolate.
///
/// The whole point: decoding a JPEG, letterboxing it to 320x320, running
/// YOLOv8 and running a MobileNet classifier is far too much work for the UI
/// isolate. Doing it there is why the old build stuttered — every frame
/// blocked the widget tree, so the preview lurched even when the model was
/// keeping up.
///
/// Backpressure is the other half. Frames arrive from the ESP32 faster than
/// the model can consume them, so we never queue: at most one frame is in
/// flight and at most one waiting, and a newly arrived frame *replaces* the
/// waiting one. Stale frames are worthless to someone walking — better to
/// skip three and analyse the fourth than to narrate the past.
class VisionIsolate {
  Isolate? _isolate;
  SendPort? _toIsolate;
  final ReceivePort _fromIsolate = ReceivePort();
  StreamSubscription? _sub;

  final _readyCompleter = Completer<void>();
  Future<void> get ready => _readyCompleter.future;

  /// Emits one result per analysed frame.
  final _results = StreamController<VisionResult>.broadcast();
  Stream<VisionResult> get results => _results.stream;

  bool _busy = false;
  Uint8List? _pending;
  int _seq = 0;
  bool _disposed = false;

  /// Run the currency classifier on every Nth analysed frame. At ~10 FPS of
  /// analysis this is roughly 3 Hz, which is plenty: a user holding up a note
  /// holds it for seconds, and the vote gate needs 4 agreeing reads anyway.
  int currencyEveryNFrames = 3;

  /// Depth is the most expensive stage (MiDaS is a full encoder-decoder, not
  /// a light head), so it runs on every other analysed frame. Obstacles do
  /// not appear and vanish between consecutive frames, and halving the rate
  /// buys back most of the cost.
  int depthEveryNFrames = 2;

  int _frameCount = 0;

  bool _currencyEnabled = true;
  set currencyEnabled(bool v) => _currencyEnabled = v;

  bool _depthEnabled = true;
  set depthEnabled(bool v) => _depthEnabled = v;

  /// Frames remaining in an explicit currency check.
  ///
  /// A window rather than a single frame: the user has just pressed a button
  /// and may still be raising the note, and one unlucky frame — motion blur,
  /// a hand across the note — should not produce "no note detected" when the
  /// note is right there. About two seconds of analysed frames.
  static const int _onDemandFrames = 18;
  int _onDemandRemaining = 0;

  bool get currencyCheckActive => _onDemandRemaining > 0;

  /// Begin an explicit currency check.
  ///
  /// Deliberately source-agnostic: today a volume-button double-press calls
  /// it, tomorrow the button on the camera mount will. Neither needs to know
  /// anything about how currency works.
  void triggerCurrencyCheck() {
    _onDemandRemaining = _onDemandFrames;
    _toIsolate?.send(['begin-on-demand']);
  }

  void cancelCurrencyCheck() => _onDemandRemaining = 0;

  Future<void> start({
    required Uint8List yoloModel,
    required String yoloLabels,
    Uint8List? currencyModel,
    String? currencyLabels,
    Uint8List? depthModel,
    int threads = 4,
  }) async {
    _sub = _fromIsolate.listen(_onMessage);

    _isolate = await Isolate.spawn(
      _isolateEntry,
      _IsolateBoot(
        replyTo: _fromIsolate.sendPort,
        yoloModel: yoloModel,
        yoloLabels: yoloLabels,
        currencyModel: currencyModel,
        currencyLabels: currencyLabels,
        depthModel: depthModel,
        threads: threads,
      ),
      debugName: 'vision',
    );

    return ready;
  }

  /// Offer a frame for analysis. Cheap and non-blocking; the frame may be
  /// dropped if the pipeline is behind, which is intended.
  void offerFrame(Uint8List jpeg) {
    if (_disposed || _toIsolate == null) return;

    if (_busy) {
      _pending = jpeg; // replace, never queue
      return;
    }

    _dispatch(jpeg);
  }

  void _dispatch(Uint8List jpeg) {
    _busy = true;
    _frameCount++;

    // During an explicit check, currency runs on EVERY frame rather than
    // every third — the user is waiting, so latency matters more than the
    // CPU we normally conserve.
    final onDemand = _onDemandRemaining > 0;
    if (onDemand) _onDemandRemaining--;

    final runCurrency = _currencyEnabled &&
        (onDemand || _frameCount % currencyEveryNFrames == 0);

    // Depth is the expensive stage; drop it entirely while the user is
    // waiting on a currency answer.
    final runDepth = _depthEnabled &&
        !onDemand &&
        (_frameCount % depthEveryNFrames == 0);

    // Tell the isolate when this is the last frame of the window, so it can
    // report failure rather than the user waiting on silence.
    final lastOfWindow = onDemand && _onDemandRemaining == 0;

    _toIsolate!.send([_seq++, jpeg, runCurrency, runDepth, onDemand, lastOfWindow]);
  }

  void _onMessage(dynamic message) {
    if (message is SendPort) {
      _toIsolate = message;
      if (!_readyCompleter.isCompleted) _readyCompleter.complete();
      return;
    }

    if (message is Map) {
      _busy = false;

      // A successful identification ends the window early — no reason to keep
      // burning frames once we have the answer.
      if (message['announce'] != null) _onDemandRemaining = 0;

      if (!_disposed) {
        final dets = (message['detections'] as List)
            .map((m) => Detection.fromMap(Map<String, dynamic>.from(m as Map)))
            .toList();

        final currencyMap = message['currency'] as Map?;

        _results.add(VisionResult(
          detections: dets,
          currency: currencyMap == null
              ? null
              : CurrencyResult.fromMap(Map<String, dynamic>.from(currencyMap)),
          announceDenomination: message['announce'] as int?,
          currencyOnDemand: message['onDemand'] as bool? ?? false,
          currencyGaveUp: message['gaveUp'] as bool? ?? false,
          inferenceMs: message['ms'] as int? ?? 0,
          frameWidth: message['w'] as int? ?? 0,
          frameHeight: message['h'] as int? ?? 0,
          depthObstacle: message['obstacle'] == null
              ? null
              : DepthObstacle.fromMap(
                  Map<String, dynamic>.from(message['obstacle'] as Map)),
        ));
      }

      // Immediately pick up whatever arrived while we were busy.
      final next = _pending;
      _pending = null;
      if (next != null && !_disposed) _dispatch(next);
    }
  }

  Future<void> dispose() async {
    _disposed = true;
    _toIsolate?.send('shutdown');
    await _sub?.cancel();
    _fromIsolate.close();
    await _results.close();
    _isolate?.kill(priority: Isolate.immediate);
    _isolate = null;
  }
}

class _IsolateBoot {
  final SendPort replyTo;
  final Uint8List yoloModel;
  final String yoloLabels;
  final Uint8List? currencyModel;
  final String? currencyLabels;
  final Uint8List? depthModel;
  final int threads;

  _IsolateBoot({
    required this.replyTo,
    required this.yoloModel,
    required this.yoloLabels,
    required this.currencyModel,
    required this.currencyLabels,
    required this.depthModel,
    required this.threads,
  });
}

/// Isolate body. Owns the interpreters for their whole lifetime — building an
/// Interpreter costs tens of milliseconds, so it must not happen per frame.
void _isolateEntry(_IsolateBoot boot) {
  final port = ReceivePort();
  boot.replyTo.send(port.sendPort);

  final yolo = YoloService()
    ..initFromBuffer(boot.yoloModel, boot.yoloLabels, threads: boot.threads);

  CurrencyService? currency;
  if (boot.currencyModel != null) {
    currency = CurrencyService();
    try {
      currency.initFromBuffer(boot.currencyModel!, boot.currencyLabels,
          threads: 2);
    } catch (_) {
      currency = null; // a bad/missing currency model must not kill navigation
    }
  }

  DepthService? depth;
  if (boot.depthModel != null) {
    depth = DepthService();
    try {
      depth.initFromBuffer(boot.depthModel!, threads: 2);
    } catch (_) {
      depth = null;
    }
  }

  // Scale anchor persists across frames: it is a property of the camera and
  // scene, not of one image, and rebuilding it every frame would make spoken
  // distances jitter.
  final calibration = DepthCalibration();

  port.listen((message) {
    if (message == 'shutdown') {
      yolo.close();
      currency?.close();
      depth?.close();
      port.close();
      return;
    }

    final list = message as List;

    if (list.isNotEmpty && list[0] == 'begin-on-demand') {
      currency?.beginOnDemand();
      return;
    }

    final seq = list[0] as int;
    final jpeg = list[1] as Uint8List;
    final runCurrency = list[2] as bool;
    final runDepth = list.length > 3 && list[3] as bool;
    final onDemand = list.length > 4 && list[4] as bool;
    final lastOfWindow = list.length > 5 && list[5] as bool;

    final sw = Stopwatch()..start();

    List<Detection> detections = const [];
    Map<String, dynamic>? currencyMap;
    int? announce;
    Map<String, dynamic>? obstacleMap;
    var frameW = 0, frameH = 0;

    try {
      final image = img.decodeJpg(jpeg);
      if (image != null) {
        frameW = image.width;
        frameH = image.height;
        detections = yolo.detect(image);

        if (runDepth && depth != null && depth.isReady) {
          final map = depth.estimate(image);
          if (map != null) {
            // Pass 1 — anchor the scale. Objects of known real size give a
            // distance from pinhole geometry alone; pairing that with their
            // depth reading fixes the arbitrary MiDaS scale.
            for (final d in detections) {
              if (!DepthCalibration.knownHeights.containsKey(d.label)) continue;
              final fromSize =
                  DepthCalibration.distanceFromSize(d.label, d.height);
              if (fromSize == null) continue;
              calibration.observe(
                fromSize,
                map.nearnessIn(d.x, d.y, d.width, d.height),
              );
            }

            // Pass 2 — attach depth to every detection. This replaces box
            // area as the proximity signal, which mis-ranked badly across
            // classes: a bus 50 m away has a bigger box than a chair at 2 m.
            detections = detections.map((d) {
              final nearness = map.nearnessIn(d.x, d.y, d.width, d.height);
              return d.copyWith(
                nearness: nearness,
                metres: DepthCalibration.distanceFromSize(d.label, d.height) ??
                    calibration.metresFor(nearness),
              );
            }).toList();

            // Pass 3 — the part YOLO structurally cannot do: find whatever is
            // close in the walking corridor regardless of whether COCO has a
            // name for it.
            final obstacle = DepthService.findObstacle(
              map,
              calibration: calibration,
            );
            if (obstacle != null) obstacleMap = obstacle.toMap();
          }
        }

        // Read the lit lamp for any traffic light we found. Cheap — it only
        // samples pixels already in memory, inside boxes we already have.
        if (detections.any((d) => d.label == 'traffic light')) {
          detections = detections.map((d) {
            if (d.label != 'traffic light') return d;
            final colour = TrafficLightReader.read(image, d);
            return colour == null ? d : d.copyWith(attribute: colour);
          }).toList();
        }

        if (runCurrency && currency != null && currency.isReady) {
          // The saturation pre-gate exists to keep always-on mode cheap by
          // skipping obviously empty scenes. On an explicit request we skip
          // the skip: the user says a note is there, and refusing to even
          // look because the frame seemed dull would be maddening.
          if (onDemand || CurrencyService.looksLikeNote(image)) {
            final result = currency.classify(image, onDemand: onDemand);
            currencyMap = result.toMap();
            announce = currency.vote(result, onDemand: onDemand);
          } else {
            // Feed the miss through the vote so the latch can release when
            // the note is taken away.
            announce = currency.vote(CurrencyResult.none);
            currencyMap = CurrencyResult.none.toMap();
          }
        }
      }
    } catch (_) {
      // A corrupt frame from a flaky Wi-Fi link must not tear down the
      // pipeline; drop it and carry on with the next.
    }

    sw.stop();

    boot.replyTo.send({
      'seq': seq,
      'detections': detections.map((d) => d.toMap()).toList(),
      'currency': currencyMap,
      'announce': announce,
      'onDemand': onDemand,
      // The window expired without an identification. Only ever true for an
      // explicit request — a silent background scan has nothing to report.
      'gaveUp': onDemand && lastOfWindow && announce == null,
      'ms': sw.elapsedMilliseconds,
      'w': frameW,
      'h': frameH,
      'obstacle': obstacleMap,
    });
  });
}
