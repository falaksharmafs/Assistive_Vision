import 'dart:math';

import 'package:google_mlkit_text_recognition/google_mlkit_text_recognition.dart';

/// What the user should do to get the page properly in frame.
enum FramingAdvice {
  noText('Point the camera at the page'),
  moveCloser('Move closer'),
  moveBack('Move back, the page is cut off'),
  moveLeft('Move left'),
  moveRight('Move right'),
  moveUp('Move up'),
  moveDown('Move down'),
  holdSteady('Hold steady'),
  good('Got it, reading now');

  const FramingAdvice(this.spoken);
  final String spoken;
}

/// Guides a blind user into framing a document, then reads it.
///
/// This is the part that makes document OCR actually usable without sight.
/// A sighted user frames a page by looking at it; a blind user cannot, so
/// without guidance they get half-pages, cut-off columns and blurred edges,
/// and the text that comes back is garbage they have no way to diagnose.
///
/// Rather than detect page edges from raw pixels — unreliable on a page lying
/// on a similarly-coloured surface — we use the recognised text blocks
/// themselves as the page proxy. If the text is centred and fills a good part
/// of the frame, the page is framed. It is more robust than edge detection
/// precisely because it measures the thing we actually care about.
class DocumentGuide {
  /// Fraction of the frame the text should span before we call it framed.
  static const double _minCoverage = 0.22;

  /// Above this, the page is probably overflowing the frame.
  static const double _maxCoverage = 0.92;

  /// How far off-centre before we ask the user to move.
  static const double _centreTolerance = 0.13;

  /// Consecutive good frames before we commit to reading. Stops us reading
  /// mid-wobble, which produces mangled text.
  static const int _stableFramesRequired = 3;

  int _stableCount = 0;
  FramingAdvice _lastAdvice = FramingAdvice.noText;

  FramingAdvice get lastAdvice => _lastAdvice;

  void reset() {
    _stableCount = 0;
    _lastAdvice = FramingAdvice.noText;
  }

  /// Assess framing. Returns [FramingAdvice.good] only once the page has been
  /// steady and well-framed for several consecutive frames.
  FramingAdvice assess(
    RecognizedText recognised,
    int frameWidth,
    int frameHeight,
  ) {
    if (recognised.blocks.isEmpty || frameWidth == 0 || frameHeight == 0) {
      _stableCount = 0;
      return _remember(FramingAdvice.noText);
    }

    // Union of all text blocks approximates the page's text area.
    var left = double.infinity, top = double.infinity;
    var right = 0.0, bottom = 0.0;

    for (final block in recognised.blocks) {
      final r = block.boundingBox;
      left = min(left, r.left.toDouble());
      top = min(top, r.top.toDouble());
      right = max(right, r.right.toDouble());
      bottom = max(bottom, r.bottom.toDouble());
    }

    final w = (right - left) / frameWidth;
    final h = (bottom - top) / frameHeight;
    final coverage = w * h;

    final centreX = ((left + right) / 2) / frameWidth;
    final centreY = ((top + bottom) / 2) / frameHeight;

    // Touching an edge means the page is very likely cut off.
    final touchesEdge = left <= 2 ||
        top <= 2 ||
        right >= frameWidth - 2 ||
        bottom >= frameHeight - 2;

    FramingAdvice advice;

    if (touchesEdge && coverage > _maxCoverage) {
      advice = FramingAdvice.moveBack;
    } else if (coverage < _minCoverage) {
      advice = FramingAdvice.moveCloser;
    } else if ((centreX - 0.5).abs() > _centreTolerance) {
      // Camera should move toward the text, i.e. opposite the offset.
      advice = centreX < 0.5 ? FramingAdvice.moveLeft : FramingAdvice.moveRight;
    } else if ((centreY - 0.5).abs() > _centreTolerance) {
      advice = centreY < 0.5 ? FramingAdvice.moveUp : FramingAdvice.moveDown;
    } else {
      _stableCount++;
      advice = _stableCount >= _stableFramesRequired
          ? FramingAdvice.good
          : FramingAdvice.holdSteady;
      return _remember(advice);
    }

    _stableCount = 0;
    return _remember(advice);
  }

  FramingAdvice _remember(FramingAdvice a) {
    _lastAdvice = a;
    return a;
  }

  /// Assembles blocks into natural reading order.
  ///
  /// ML Kit returns blocks in detection order, which is not reading order —
  /// read aloud raw, a two-column page interleaves its columns into nonsense.
  /// We sort into rough rows first, then left-to-right within each row.
  static String toReadingOrder(RecognizedText recognised, int frameHeight) {
    final blocks = recognised.blocks.toList();
    if (blocks.isEmpty) return '';

    // Rows are bands roughly one block-height tall.
    final avgHeight = blocks
            .map((b) => b.boundingBox.height)
            .reduce((a, b) => a + b) /
        blocks.length;
    final band = max(avgHeight * 0.6, frameHeight * 0.02);

    blocks.sort((a, b) {
      final rowA = (a.boundingBox.top / band).floor();
      final rowB = (b.boundingBox.top / band).floor();
      if (rowA != rowB) return rowA.compareTo(rowB);
      return a.boundingBox.left.compareTo(b.boundingBox.left);
    });

    final buffer = StringBuffer();
    for (final block in blocks) {
      final text = block.text.replaceAll(RegExp(r'\s+'), ' ').trim();
      if (text.isEmpty) continue;
      buffer.write(text);
      // Keep sentence boundaries so TTS phrases sensibly.
      if (!text.endsWith('.') && !text.endsWith('?') && !text.endsWith('!')) {
        buffer.write('.');
      }
      buffer.write(' ');
    }

    return buffer.toString().trim();
  }

  /// Splits a long document into speakable chunks.
  ///
  /// A whole page read as one utterance cannot be paused, replayed or
  /// escaped, and it blocks the navigation channel for a minute or more.
  static List<String> chunk(String text, {int maxChars = 220}) {
    if (text.length <= maxChars) return [text];

    final sentences = text.split(RegExp(r'(?<=[.!?])\s+'));
    final chunks = <String>[];
    var current = StringBuffer();

    for (final sentence in sentences) {
      if (current.length + sentence.length > maxChars && current.isNotEmpty) {
        chunks.add(current.toString().trim());
        current = StringBuffer();
      }
      // A single sentence longer than the budget gets hard-split.
      if (sentence.length > maxChars) {
        for (var i = 0; i < sentence.length; i += maxChars) {
          chunks.add(sentence.substring(
              i, min(i + maxChars, sentence.length)));
        }
        continue;
      }
      current.write('$sentence ');
    }

    if (current.isNotEmpty) chunks.add(current.toString().trim());
    return chunks.where((c) => c.isNotEmpty).toList();
  }
}
