import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../app_settings.dart';
import '../models/app_mode.dart';
import '../models/depth_map.dart';
import '../models/detection.dart';
import '../services/document_guide.dart';
import '../services/esp32_stream_service.dart';
import '../services/guidance_engine.dart';
import '../services/haptic_service.dart';
import '../services/hardware_buttons.dart';
import '../services/ocr_service.dart';
import '../services/speech_manager.dart';
import '../services/traffic_light_reader.dart';
import '../services/vision_isolate.dart';
// Prefixed: Flutter's painting library exports an unrelated BoxPainter.
import '../widgets/box_painter.dart' as overlay;
import 'settings_page.dart';

/// Low-frequency UI state. Bundled into one object so the status and detail
/// panels rebuild once a second rather than once a frame.
class _Hud {
  final StreamStatus status;
  final String banner;
  final double displayFps;
  final double inferenceFps;
  final int inferenceMs;
  final AppMode mode;
  final List<Detection> detections;

  const _Hud({
    required this.status,
    required this.banner,
    required this.displayFps,
    required this.inferenceFps,
    required this.inferenceMs,
    required this.mode,
    required this.detections,
  });
}

class HomePage extends StatefulWidget {
  final AppSettings settings;
  final Uint8List yoloModel;
  final String yoloLabels;
  final Uint8List? currencyModel;
  final String? currencyLabels;
  final Uint8List? depthModel;

  const HomePage({
    super.key,
    required this.settings,
    required this.yoloModel,
    required this.yoloLabels,
    this.currencyModel,
    this.currencyLabels,
    this.depthModel,
  });

  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> {
  final _vision = VisionIsolate();
  final _speech = SpeechManager();
  final _haptics = HapticService();
  final _ocr = OcrService();
  final _guidance = GuidanceEngine();
  final _buttons = HardwareButtons();

  late Esp32StreamService _stream;
  StreamSubscription<VisionResult>? _resultSub;

  // ── Per-frame state lives in notifiers, never in setState ──────────────
  //
  // The previous build called setState() on every arriving frame, which
  // rebuilt the entire widget tree — status bar, detection list, buttons and
  // all — 20 times a second. That was the remaining source of jank once the
  // model moved off the UI thread. Now only the two widgets that actually
  // change per frame are rebuilt, each behind its own RepaintBoundary.
  final _frame = ValueNotifier<Uint8List?>(null);
  final _detections = ValueNotifier<List<Detection>>(const []);
  final _frameAspect = ValueNotifier<double>(4 / 3);
  final _hud = ValueNotifier<_Hud?>(null);

  AppMode _mode = AppMode.navigate;

  StreamStatus _status = StreamStatus.connecting;
  String _banner = 'Starting…';

  double _displayFps = 0;
  double _inferenceFps = 0;
  int _inferenceMs = 0;
  int _displayFrames = 0;
  int _inferenceFrames = 0;
  Timer? _hudTimer;

  String _lastGuidanceKey = '';
  DateTime _lastGuidanceAt = DateTime.fromMillisecondsSinceEpoch(0);
  DateTime _lastClearAt = DateTime.fromMillisecondsSinceEpoch(0);

  String? _lastTrafficColour;
  DateTime _lastTrafficAt = DateTime.fromMillisecondsSinceEpoch(0);

  FramingAdvice? _lastAdviceSpoken;
  DateTime _lastAdviceAt = DateTime.fromMillisecondsSinceEpoch(0);

  int? _frameWidth;
  int? _frameHeight;
  int _docFrameCounter = 0;

  @override
  void initState() {
    super.initState();
    _boot();
  }

  Future<void> _boot() async {
    await _speech.init(
      language: widget.settings.language,
      rate: widget.settings.speechRate,
    );
    await _haptics.init();
    _haptics.setEnabled(widget.settings.haptics);
    _ocr.setEnabled(widget.settings.ocrEnabled);
    await _ocr.setScript(
        OcrService.scriptForLanguage(widget.settings.language));

    widget.settings.addListener(_applySettings);

    await _vision.start(
      yoloModel: widget.yoloModel,
      yoloLabels: widget.yoloLabels,
      currencyModel: widget.currencyModel,
      currencyLabels: widget.currencyLabels,
      depthModel: widget.depthModel,
    );
    _vision.currencyEnabled = widget.settings.currencyEnabled;
    _resultSub = _vision.results.listen(_onVisionResult);

    _stream = Esp32StreamService(
      widget.settings.streamUrl,
      onFrame: _onFrame,
      onStatus: _onStatus,
      onProbe: (url) => _setBanner('Trying $url'),
      onResolved: (url) => _setBanner('Camera found at $url'),
    );
    _stream.start();

    _buttons.listen(_onHardwareGesture);

    _hudTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      _displayFps = _displayFrames.toDouble();
      _inferenceFps = _inferenceFrames.toDouble();
      _displayFrames = 0;
      _inferenceFrames = 0;
      _publishHud();
    });

    _publishHud();
    _speech.say('Assistive vision ready. ${_mode.announcement}',
        priority: SpeechPriority.important);
  }

  void _applySettings() {
    final s = widget.settings;
    _speech.setLanguage(s.language);
    _speech.setRate(s.speechRate);
    _haptics.setEnabled(s.haptics);
    _ocr.setEnabled(s.ocrEnabled);
    // Reading script follows the speech language: a Hindi-speaking user is
    // overwhelmingly looking at Devanagari signage.
    _ocr.setScript(OcrService.scriptForLanguage(s.language));
    _vision.currencyEnabled = s.currencyEnabled && _mode.runsCurrency;
    if (_stream.streamUrl != s.streamUrl) _stream.updateUrl(s.streamUrl);
  }

  void _publishHud() {
    if (!mounted) return;
    _hud.value = _Hud(
      status: _status,
      banner: _banner,
      displayFps: _displayFps,
      inferenceFps: _inferenceFps,
      inferenceMs: _inferenceMs,
      mode: _mode,
      detections: _detections.value,
    );
  }

  void _setBanner(String text) {
    _banner = text;
    _publishHud();
  }

  // ===========================================================
  // FRAME IN
  // ===========================================================

  void _onFrame(Uint8List jpeg) {
    _displayFrames++;

    // Notifier assignment, not setState: only the preview widget rebuilds.
    _frame.value = jpeg;

    // In document mode the detector is not driving anything the user hears,
    // so throttle it hard and give the CPU to OCR, which needs to be
    // responsive for framing feedback.
    if (_mode == AppMode.document) {
      if (++_docFrameCounter % 4 == 0) _vision.offerFrame(jpeg);
      _runDocumentOcr(jpeg);
    } else {
      _vision.offerFrame(jpeg);
      if (_mode.runsInstantOcr) _runInstantOcr(jpeg);
    }
  }

  void _onStatus(StreamStatus status) {
    _status = status;
    _banner = switch (status) {
      StreamStatus.connecting => 'Connecting to camera…',
      StreamStatus.live => 'Camera live',
      StreamStatus.reconnecting => 'Camera lost — reconnecting…',
      StreamStatus.failed => 'Camera unreachable',
    };
    _publishHud();

    // Losing the camera is a safety event, not a status update: the user is
    // walking and the app has just gone blind. Say so immediately.
    switch (status) {
      case StreamStatus.reconnecting:
        _haptics.stop();
        _speech.say('Camera disconnected',
            priority: SpeechPriority.urgent, tag: 'link');
      case StreamStatus.failed:
        _speech.say('Camera unreachable. Check the device and Wi-Fi.',
            priority: SpeechPriority.urgent, tag: 'link');
      case StreamStatus.live:
        _speech.say('Camera connected',
            priority: SpeechPriority.important, tag: 'link');
      case StreamStatus.connecting:
        break;
    }
  }

  // ===========================================================
  // VISION OUT
  // ===========================================================

  void _onVisionResult(VisionResult result) {
    _inferenceFrames++;
    _inferenceMs = result.inferenceMs;

    if (result.frameHeight > 0) {
      _frameWidth = result.frameWidth;
      _frameHeight = result.frameHeight;
      _frameAspect.value = result.frameAspect;
    }

    _detections.value = result.detections;

    if (result.announceDenomination != null) {
      _haptics.confirmTap();
      _speech.say(
        '${result.announceDenomination} rupees',
        priority: SpeechPriority.important,
        tag: 'currency',
      );
      _restoreCurrencyMode();
      return;
    }

    // An explicit check that found nothing must say so. Leaving the user
    // holding a note in silence, unable to tell "no note found" from "the app
    // froze", is the failure mode this whole path exists to avoid.
    if (result.currencyGaveUp) {
      _haptics.confirmTap();
      _speech.say(
        'No note detected. Hold it flat, closer to the camera, in good light.',
        priority: SpeechPriority.important,
        tag: 'currency',
      );
      _restoreCurrencyMode();
      return;
    }

    if (!_mode.runsNavigation) return;

    _announceTrafficLight(result.detections);
    _speakGuidance(result.detections, result.depthObstacle);
  }

  /// Traffic signals get their own channel — they are neither an obstacle to
  /// avoid nor something to mention once and forget.
  void _announceTrafficLight(List<Detection> detections) {
    final light = detections
        .where((d) => d.label == 'traffic light' && d.attribute != null)
        .fold<Detection?>(null, (best, d) =>
            best == null || d.area > best.area ? d : best);

    if (light == null) {
      _lastTrafficColour = null;
      return;
    }

    final colour = light.attribute!;
    final now = DateTime.now();

    // Announce on change, or re-announce every 8s while it stays visible —
    // a signal the user is waiting at is worth repeating, unlike a chair.
    final changed = colour != _lastTrafficColour;
    if (!changed && now.difference(_lastTrafficAt) < const Duration(seconds: 8)) {
      return;
    }

    _lastTrafficColour = colour;
    _lastTrafficAt = now;

    _speech.say(
      TrafficLightReader.describe(colour),
      priority: SpeechPriority.important,
      tag: 'traffic',
    );
  }

  void _speakGuidance(List<Detection> detections, DepthObstacle? obstacle) {
    final settings = widget.settings;
    final now = DateTime.now();

    var cue = _guidance.evaluate(detections);

    // Fall back to depth when the detector found nothing worth reporting.
    // This is what catches walls, poles, kerbs, steps and parked scooters —
    // things COCO has no class for and YOLO therefore cannot ever report.
    // Only used when YOLO is silent: saying "something ahead" on top of
    // "person ahead" would just be noise.
    var fromDepth = false;
    if (cue == null && obstacle != null) {
      cue = GuidanceEngine.cueForObstacle(obstacle);
      fromDepth = cue != null;
    }

    if (cue == null) {
      _haptics.updateThreat(0);

      if (_lastGuidanceKey != 'clear' &&
          now.difference(_lastClearAt) > const Duration(seconds: 8)) {
        _lastGuidanceKey = 'clear';
        _lastClearAt = now;
        if (settings.verbosity >= 1) {
          _speech.say('Path clear',
              priority: SpeechPriority.ambient, tag: 'nav');
        }
      }
      return;
    }

    _haptics.updateThreat(cue.threatLevel);

    if (settings.verbosity == 0 && !cue.urgent) return;

    // An unlabelled obstacle has no detection to key off, so key on its
    // direction and coarse distance band instead.
    final key = fromDepth
        ? 'depth|${obstacle!.direction}|${(obstacle.nearness * 5).round()}'
        : GuidanceEngine.keyFor(detections);
    final minGap = cue.urgent
        ? const Duration(milliseconds: 1200)
        : (settings.verbosity >= 2
            ? const Duration(milliseconds: 2000)
            : const Duration(milliseconds: 3500));

    final sameSituation = key == _lastGuidanceKey;
    final elapsed = now.difference(_lastGuidanceAt);

    if (sameSituation && !cue.urgent && elapsed < const Duration(seconds: 6)) {
      return;
    }
    if (elapsed < minGap) return;

    _lastGuidanceKey = key;
    _lastGuidanceAt = now;

    if (cue.urgent) HapticFeedback.heavyImpact();

    _speech.say(
      cue.text,
      priority: cue.urgent ? SpeechPriority.urgent : SpeechPriority.normal,
      tag: cue.urgent ? null : 'nav',
    );
  }

  // ===========================================================
  // OCR
  // ===========================================================

  Future<void> _runInstantOcr(Uint8List jpeg) async {
    if (!_ocr.shouldRun()) return;

    // Do not read signs aloud while something is about to be walked into.
    final cue = _guidance.evaluate(_detections.value);
    if (cue != null && cue.urgent) return;

    final text = await _ocr.process(jpeg, frameHeight: _frameHeight);
    if (text == null || !mounted) return;

    _haptics.confirmTap();
    _speech.say('Sign reads: $text',
        priority: SpeechPriority.important, tag: 'ocr');
  }

  Future<void> _runDocumentOcr(Uint8List jpeg) async {
    if (!_ocr.shouldRun(document: true)) return;

    final reading = await _ocr.processDocument(
      jpeg,
      frameWidth: _frameWidth ?? 640,
      frameHeight: _frameHeight ?? 480,
    );
    if (reading == null || !mounted) return;

    if (reading.didRead) {
      _haptics.confirmTap();
      _speech.stop();
      _speech.say('Reading the page.', priority: SpeechPriority.important);
      _speech.sayAll(reading.chunks);
      _setBanner('Reading page (${reading.chunks.length} parts)');
      return;
    }

    final advice = reading.advice;
    if (advice == null) return;

    _setBanner(advice.spoken);

    // Framing coaching must be timely but not a stream of chatter. Repeat the
    // same instruction only every 2.5s; a changed instruction speaks at once
    // because the user just moved and needs to know it worked.
    final now = DateTime.now();
    final changed = advice != _lastAdviceSpoken;
    if (!changed &&
        now.difference(_lastAdviceAt) < const Duration(milliseconds: 2500)) {
      return;
    }

    _lastAdviceSpoken = advice;
    _lastAdviceAt = now;
    _speech.say(advice.spoken,
        priority: SpeechPriority.important, tag: 'framing');
  }

  // ===========================================================
  // MODES AND GESTURES
  // ===========================================================

  void _setMode(AppMode mode) {
    if (_mode == mode) return;

    _mode = mode;
    _speech.stop();
    _haptics.stop();
    _ocr.resetDocument();
    _lastAdviceSpoken = null;
    _lastGuidanceKey = '';
    _docFrameCounter = 0;
    _vision.currencyEnabled = widget.settings.currencyEnabled && mode.runsCurrency;

    HapticFeedback.mediumImpact();
    _speech.say(mode.announcement, priority: SpeechPriority.important);
    _publishHud();
  }

  /// Single tap: describe the scene. Works in every mode because "what is in
  /// front of me" is the question users ask most, and requiring a mode switch
  /// to answer it would be hostile.
  void _describeScene() {
    HapticFeedback.selectionClick();
    _speech.stop();
    _speech.say(
      GuidanceEngine.describeScene(_detections.value),
      priority: SpeechPriority.important,
    );
  }

  void _onHardwareGesture(HardwareGesture gesture) {
    switch (gesture) {
      case HardwareGesture.volumeDoublePress:
      case HardwareGesture.mountShortPress:
        _checkCurrency();
      case HardwareGesture.mountLongPress:
        // Reserved for SOS; nothing wired yet, so acknowledge rather than
        // silently ignoring a press the user definitely felt themselves make.
        _speech.say('Emergency button is not set up yet',
            priority: SpeechPriority.important);
    }
  }

  /// Explicit "what note is this?" check.
  ///
  /// Distinct from the always-on scan in every way that matters: it runs on
  /// every frame instead of every third, skips the saturation pre-gate,
  /// relaxes the confidence bar, bypasses the repeat-latch, and — most
  /// importantly — says so when it fails. Silence is the right failure for a
  /// background scan and completely wrong for a request, where the user is
  /// standing there holding a note waiting for an answer.
  void _checkCurrency() {
    if (widget.currencyModel == null) {
      _speech.say('Currency recognition is not installed',
          priority: SpeechPriority.important);
      return;
    }
    if (!widget.settings.currencyEnabled) {
      _speech.say('Currency recognition is switched off in settings',
          priority: SpeechPriority.important);
      return;
    }

    // Currency is normally disabled outside Navigate and Explore; an explicit
    // request overrides that for the duration of the check.
    _vision.currencyEnabled = true;

    HapticFeedback.mediumImpact();
    _speech.stop();
    _speech.say('Checking the note. Hold it steady.',
        priority: SpeechPriority.important, tag: 'currency');
    _vision.triggerCurrencyCheck();
  }

  /// Put currency scanning back to whatever the current mode wants, after an
  /// explicit check temporarily forced it on.
  void _restoreCurrencyMode() {
    _vision.currencyEnabled =
        widget.settings.currencyEnabled && _mode.runsCurrency;
  }

  /// Long press: silence. The single most important control in a talking app
  /// — there must always be a way to make it stop.
  void _silence() {
    HapticFeedback.heavyImpact();
    _speech.cancelBatch();
    _speech.stop();
    _haptics.stop();
    // Abandon any currency check in progress too — "stop" has to mean stop.
    _vision.cancelCurrencyCheck();
    _restoreCurrencyMode();
    _setBanner('Silenced');
  }

  // ===========================================================
  // UI
  // ===========================================================

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.black,
      body: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: _describeScene,
        onDoubleTap: () => _setMode(_mode.next),
        onLongPress: _silence,
        // Two fingers anywhere = check this note. Chosen because it cannot be
        // confused with the single-finger gestures, needs no aiming, and is
        // performable without sight.
        onScaleStart: (details) {
          if (details.pointerCount >= 2) _checkCurrency();
        },
        child: Stack(
          fit: StackFit.expand,
          children: [
            // Preview: rebuilt per frame, isolated from everything else.
            RepaintBoundary(
              child: ValueListenableBuilder<Uint8List?>(
                valueListenable: _frame,
                builder: (context, jpeg, _) {
                  if (jpeg == null) return _buildPlaceholder();
                  return Image.memory(
                    jpeg,
                    fit: BoxFit.cover,
                    gaplessPlayback: true,
                    filterQuality: FilterQuality.low,
                  );
                },
              ),
            ),

            // Overlay: also per frame, also isolated.
            RepaintBoundary(
              child: ValueListenableBuilder<List<Detection>>(
                valueListenable: _detections,
                builder: (context, dets, _) {
                  return ValueListenableBuilder<double>(
                    valueListenable: _frameAspect,
                    builder: (context, aspect, _) => CustomPaint(
                      painter: overlay.BoxPainter(dets, frameAspect: aspect),
                    ),
                  );
                },
              ),
            ),

            // Everything below rebuilds once a second at most.
            ValueListenableBuilder<_Hud?>(
              valueListenable: _hud,
              builder: (context, hud, _) {
                if (hud == null) return const SizedBox.shrink();
                return SafeArea(
                  child: Column(
                    children: [
                      _buildStatusBar(hud),
                      const Spacer(),
                      _buildDetailPanel(hud),
                      _buildModeBar(hud),
                    ],
                  ),
                );
              },
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildPlaceholder() {
    return Container(
      color: Colors.black,
      alignment: Alignment.center,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const CircularProgressIndicator(color: Colors.white24),
          const SizedBox(height: 20),
          Text(_banner,
              style: const TextStyle(color: Colors.white70, fontSize: 16)),
        ],
      ),
    );
  }

  Color _statusColour(StreamStatus s) => switch (s) {
        StreamStatus.live => const Color(0xFF34C759),
        StreamStatus.connecting => const Color(0xFFFF9500),
        StreamStatus.reconnecting => const Color(0xFFFF9500),
        StreamStatus.failed => const Color(0xFFFF3B30),
      };

  Widget _buildStatusBar(_Hud hud) {
    return Container(
      margin: const EdgeInsets.fromLTRB(8, 8, 8, 0),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      decoration: BoxDecoration(
        color: Colors.black.withValues(alpha: 0.72),
        borderRadius: BorderRadius.circular(14),
      ),
      child: Row(
        children: [
          Semantics(
            label: 'Camera status: ${hud.banner}',
            child: Icon(Icons.circle, size: 10, color: _statusColour(hud.status)),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              hud.banner,
              style: const TextStyle(color: Colors.white, fontSize: 13),
              overflow: TextOverflow.ellipsis,
            ),
          ),
          _stat('view', hud.displayFps.toStringAsFixed(0)),
          _stat('ai', hud.inferenceFps.toStringAsFixed(0)),
          _stat('ms', '${hud.inferenceMs}'),
          IconButton(
            padding: EdgeInsets.zero,
            constraints: const BoxConstraints(minWidth: 40, minHeight: 40),
            icon: const Icon(Icons.settings, color: Colors.white70, size: 22),
            tooltip: 'Settings',
            onPressed: _openSettings,
          ),
        ],
      ),
    );
  }

  Widget _stat(String label, String value) => Padding(
        padding: const EdgeInsets.symmetric(horizontal: 5),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(value,
                style: const TextStyle(
                    color: Colors.white,
                    fontSize: 13,
                    fontWeight: FontWeight.w600)),
            Text(label,
                style: const TextStyle(color: Colors.white38, fontSize: 9)),
          ],
        ),
      );

  Widget _buildDetailPanel(_Hud hud) {
    final visible = hud.detections.take(3).toList();
    if (visible.isEmpty) return const SizedBox.shrink();

    return Container(
      margin: const EdgeInsets.symmetric(horizontal: 8),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: Colors.black.withValues(alpha: 0.72),
        borderRadius: BorderRadius.circular(14),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: visible.map((d) {
          final extra = d.attribute == null ? '' : ' (${d.attribute})';
          // Show the measured distance when depth gave us one, so the number
          // on screen matches what the user is being told.
          final distance = d.metres != null
              ? '${d.metres!.toStringAsFixed(1)} m'
              : GuidanceEngine.proximityOf(d).spoken;
          return Padding(
            padding: const EdgeInsets.symmetric(vertical: 1),
            child: Text(
              '• ${d.label}$extra — $distance, ${d.direction}',
              style: const TextStyle(color: Colors.white70, fontSize: 13),
            ),
          );
        }).toList(),
      ),
    );
  }

  /// Large, high-contrast mode buttons.
  ///
  /// Sized well past the 48dp minimum: the target users have low or no
  /// vision, often use the phone one-handed while holding a cane, and cannot
  /// aim precisely. Every button is also reachable without sight via the
  /// double-tap-to-cycle gesture, with the mode spoken on entry.
  Widget _buildModeBar(_Hud hud) {
    return Container(
      margin: const EdgeInsets.fromLTRB(8, 10, 8, 8),
      padding: const EdgeInsets.all(6),
      decoration: BoxDecoration(
        color: Colors.black.withValues(alpha: 0.78),
        borderRadius: BorderRadius.circular(18),
      ),
      child: Row(
        children: AppMode.values.map((mode) {
          final selected = mode == hud.mode;
          return Expanded(
            child: Semantics(
              button: true,
              selected: selected,
              label: '${mode.label}. ${mode.description}',
              child: GestureDetector(
                onTap: () => _setMode(mode),
                child: AnimatedContainer(
                  duration: const Duration(milliseconds: 180),
                  height: 68,
                  margin: const EdgeInsets.symmetric(horizontal: 3),
                  decoration: BoxDecoration(
                    color: selected
                        ? const Color(0xFF0A84FF)
                        : Colors.white.withValues(alpha: 0.08),
                    borderRadius: BorderRadius.circular(14),
                    border: Border.all(
                      color: selected ? Colors.white : Colors.transparent,
                      width: 2,
                    ),
                  ),
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      Icon(mode.icon,
                          color: selected ? Colors.white : Colors.white60,
                          size: 24),
                      const SizedBox(height: 3),
                      Text(
                        mode.label,
                        textAlign: TextAlign.center,
                        style: TextStyle(
                          color: selected ? Colors.white : Colors.white60,
                          fontSize: 11,
                          fontWeight:
                              selected ? FontWeight.w700 : FontWeight.w500,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          );
        }).toList(),
      ),
    );
  }

  Future<void> _openSettings() async {
    await Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => SettingsPage(settings: widget.settings),
      ),
    );
  }

  @override
  void dispose() {
    widget.settings.removeListener(_applySettings);
    _hudTimer?.cancel();
    _buttons.dispose();
    _resultSub?.cancel();
    _stream.dispose();
    _vision.dispose();
    _haptics.dispose();
    _speech.dispose();
    _ocr.dispose();

    _frame.dispose();
    _detections.dispose();
    _frameAspect.dispose();
    _hud.dispose();

    super.dispose();
  }
}
