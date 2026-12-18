import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:google_mlkit_text_recognition/google_mlkit_text_recognition.dart';
import 'package:path_provider/path_provider.dart';

import 'document_guide.dart';

/// Outcome of one document-mode pass.
class DocumentReading {
  /// Framing instruction to speak, or null once framing is good.
  final FramingAdvice? advice;

  /// The page text, split into speakable chunks. Non-empty only when the
  /// page was framed well enough to commit to a read.
  final List<String> chunks;

  const DocumentReading({this.advice, this.chunks = const []});

  bool get didRead => chunks.isNotEmpty;
}

/// Reads printed text and speaks it, in two distinct modes.
///
/// **Instant** — always-on, for signs, labels and notices encountered while
/// walking. Heavily gated: text is everywhere, and narrating every poster in
/// view would be intolerable. Speaks only when the same text has been seen
/// twice running (so the camera is genuinely pointed at it) and has not been
/// read recently.
///
/// **Document** — an explicit mode for mail, bills, medicine labels and
/// menus. Here the user *wants* everything, so the gating inverts: instead of
/// suppressing, we actively coach them into framing the page ([DocumentGuide]),
/// then read the whole thing in reading order.
///
/// Implementation note: ML Kit is a native call that cannot take JPEG bytes —
/// it wants a file or a raw YUV/BGRA buffer. Decoding to raw in Dart purely
/// to re-wrap it would be wasted work, so we write the JPEG to a reused temp
/// file. At 1–2 Hz that cost is irrelevant.
class OcrService {
  TextRecognizer _recognizer =
      TextRecognizer(script: TextRecognitionScript.latin);
  TextRecognitionScript _script = TextRecognitionScript.latin;

  final _documentGuide = DocumentGuide();

  /// Switch recognition script.
  ///
  /// Devanagari matters here: Indian signage, bus boards, medicine labels and
  /// government notices are routinely Hindi or Marathi, and the Latin
  /// recogniser skips them silently — the user gets no indication that there
  /// was text it could not read, which is worse than a wrong reading.
  ///
  /// ML Kit needs one recogniser per script, so this swaps the instance.
  Future<void> setScript(TextRecognitionScript script) async {
    if (script == _script) return;
    final old = _recognizer;
    _script = script;
    _recognizer = TextRecognizer(script: script);
    _previousText = null;
    _documentGuide.reset();
    await old.close();
  }

  /// Picks the script matching a TTS locale.
  static TextRecognitionScript scriptForLanguage(String language) =>
      language.startsWith('hi')
          ? TextRecognitionScript.devanagiri
          : TextRecognitionScript.latin;

  /// Minimum interval between instant-mode passes.
  static const Duration _instantInterval = Duration(milliseconds: 1000);

  /// Document mode runs faster — the user is actively aiming and needs
  /// responsive framing feedback, not advice about where the page was a
  /// second ago.
  static const Duration _documentInterval = Duration(milliseconds: 450);

  /// Do not re-read the same text within this window (instant mode).
  static const Duration _repeatCooldown = Duration(seconds: 20);

  static const int _minChars = 4;

  /// Blocks must occupy a reasonable share of the frame. Tiny text at the
  /// edge of a low-resolution stream is unreadable anyway and yields garbage.
  static const double _minBlockHeightFraction = 0.06;

  DateTime _lastRun = DateTime.fromMillisecondsSinceEpoch(0);
  String? _previousText;
  final Map<String, DateTime> _spokenAt = {};

  bool _busy = false;
  bool _enabled = true;
  File? _tempFile;

  bool get isEnabled => _enabled;
  void setEnabled(bool v) {
    _enabled = v;
    if (!v) _previousText = null;
  }

  bool shouldRun({bool document = false}) {
    if (!_enabled || _busy) return false;
    final interval = document ? _documentInterval : _instantInterval;
    return DateTime.now().difference(_lastRun) >= interval;
  }

  /// Call when entering or leaving document mode so framing state is fresh.
  void resetDocument() {
    _documentGuide.reset();
    _previousText = null;
  }

  // ===========================================================
  // INSTANT MODE
  // ===========================================================

  /// Returns text worth speaking, or null.
  ///
  /// [frameHeight] is the source frame height in pixels, used to judge
  /// whether a text block is big enough to be legible.
  Future<String?> process(Uint8List jpeg, {int? frameHeight}) async {
    if (!shouldRun()) return null;

    _busy = true;
    _lastRun = DateTime.now();

    try {
      final recognised = await _recognise(jpeg);
      final text = _extract(recognised, frameHeight);
      if (text == null) {
        _previousText = null;
        return null;
      }

      // Stability gate: the same text twice in a row.
      if (_previousText != text) {
        _previousText = text;
        return null;
      }

      // Cooldown gate.
      _pruneCooldowns();
      if (_spokenAt.containsKey(text)) return null;

      _spokenAt[text] = DateTime.now();
      return text;
    } catch (_) {
      return null;
    } finally {
      _busy = false;
    }
  }

  // ===========================================================
  // DOCUMENT MODE
  // ===========================================================

  /// Assesses framing and, once the page is steady and well-placed, reads it.
  Future<DocumentReading?> processDocument(
    Uint8List jpeg, {
    required int frameWidth,
    required int frameHeight,
  }) async {
    if (!shouldRun(document: true)) return null;

    _busy = true;
    _lastRun = DateTime.now();

    try {
      final recognised = await _recognise(jpeg);
      final advice =
          _documentGuide.assess(recognised, frameWidth, frameHeight);

      if (advice != FramingAdvice.good) {
        return DocumentReading(advice: advice);
      }

      final ordered =
          DocumentGuide.toReadingOrder(recognised, frameHeight);
      if (ordered.trim().length < _minChars) {
        return const DocumentReading(advice: FramingAdvice.noText);
      }

      // Committed to a read — reset so the next page starts clean.
      _documentGuide.reset();

      return DocumentReading(
        advice: FramingAdvice.good,
        chunks: DocumentGuide.chunk(ordered),
      );
    } catch (_) {
      return null;
    } finally {
      _busy = false;
    }
  }

  // ===========================================================
  // SHARED
  // ===========================================================

  Future<RecognizedText> _recognise(Uint8List jpeg) async {
    final file = await _writeTemp(jpeg);
    return _recognizer.processImage(InputImage.fromFilePath(file.path));
  }

  /// Keeps only blocks large enough to trust.
  String? _extract(RecognizedText recognised, int? frameHeight) {
    if (recognised.blocks.isEmpty) return null;

    final kept = <String>[];
    for (final block in recognised.blocks) {
      if (frameHeight != null && frameHeight > 0) {
        final fraction = block.boundingBox.height / frameHeight;
        if (fraction < _minBlockHeightFraction) continue;
      }
      final cleaned = block.text.replaceAll(RegExp(r'\s+'), ' ').trim();
      if (cleaned.length < _minChars) continue;
      kept.add(cleaned);
    }

    if (kept.isEmpty) return null;

    var text = kept.join('. ');

    // Keep it speakable. A wall of text read aloud is useless and blocks the
    // navigation channel for a long time.
    const maxChars = 180;
    if (text.length > maxChars) {
      text = '${text.substring(0, maxChars).trimRight()}…';
    }

    // Reject strings that are mostly punctuation/noise — common when the
    // recogniser latches onto texture rather than type. The character class
    // includes the Devanagari block, otherwise every Hindi reading would be
    // discarded here as "not enough letters".
    final letters =
        RegExp(r'[A-Za-z0-9ऀ-ॿ]').allMatches(text).length;
    if (letters < text.length * 0.5) return null;

    return text;
  }

  void _pruneCooldowns() {
    final now = DateTime.now();
    _spokenAt.removeWhere((_, at) => now.difference(at) > _repeatCooldown);
  }

  Future<File> _writeTemp(Uint8List jpeg) async {
    if (_tempFile == null) {
      final dir = await getTemporaryDirectory();
      _tempFile = File('${dir.path}/ocr_frame.jpg');
    }
    await _tempFile!.writeAsBytes(jpeg, flush: false);
    return _tempFile!;
  }

  Future<void> dispose() async {
    await _recognizer.close();
    try {
      await _tempFile?.delete();
    } catch (_) {}
  }
}
