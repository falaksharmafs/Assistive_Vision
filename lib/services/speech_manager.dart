import 'dart:async';
import 'dart:collection';

import 'package:flutter_tts/flutter_tts.dart';

/// How important an utterance is. Higher wins.
enum SpeechPriority {
  /// Background chatter: "path clear", scene summaries. Dropped freely.
  ambient(0),

  /// Normal navigation reporting.
  normal(1),

  /// Things the user explicitly wanted: a currency reading, text read aloud.
  /// Worth interrupting navigation chatter for.
  important(2),

  /// Imminent collision, or the camera link dropping. Interrupts everything.
  urgent(3);

  const SpeechPriority(this.level);
  final int level;
}

class _Utterance {
  final String text;
  final SpeechPriority priority;

  /// Utterances sharing a tag supersede one another in the queue, so a stale
  /// "chair ahead" never plays after a fresher one has been queued.
  final String? tag;

  /// Part of an ordered batch (a document read). Batched utterances are
  /// exempt from backlog pruning and staleness expiry, and are cancellable
  /// as a group.
  final bool batched;

  final DateTime queuedAt;

  _Utterance(this.text, this.priority, this.tag, {this.batched = false})
      : queuedAt = DateTime.now();
}

/// Serialises everything the app says.
///
/// The previous implementation dropped any utterance arriving within 2s of
/// the last one. That silently discarded whatever mattered most — a warning
/// landing 1.9s after "path clear" simply vanished. Here nothing is dropped
/// for being early; it is ranked, and low-value chatter yields to high-value
/// speech.
class SpeechManager {
  final FlutterTts _tts = FlutterTts();

  final Queue<_Utterance> _queue = Queue();
  bool _speaking = false;
  SpeechPriority? _currentPriority;
  bool _currentBatch = false;
  bool _disposed = false;

  /// Utterances older than this are stale — the world has moved on.
  static const Duration _maxAge = Duration(seconds: 4);

  /// Anything queued while more than this many items are waiting gets the
  /// low-value entries pruned, so we never build a backlog the user has to
  /// sit through.
  static const int _maxQueue = 4;

  String _language = 'en-US';
  String get language => _language;

  Future<void> init({String language = 'en-US', double rate = 0.52}) async {
    _language = language;
    await _tts.setLanguage(language);
    await _tts.setSpeechRate(rate);
    await _tts.setPitch(1.0);
    await _tts.setVolume(1.0);
    await _tts.awaitSpeakCompletion(true);

    _tts.setCompletionHandler(_onDone);
    _tts.setCancelHandler(_onDone);
    _tts.setErrorHandler((_) => _onDone());
  }

  Future<void> setLanguage(String language) async {
    _language = language;
    await _tts.setLanguage(language);
  }

  Future<void> setRate(double rate) => _tts.setSpeechRate(rate);

  /// Queue [text]. Returns immediately; playback is serialised.
  void say(
    String text, {
    SpeechPriority priority = SpeechPriority.normal,
    String? tag,
  }) {
    if (_disposed || text.trim().isEmpty) return;

    // Replace any queued utterance with the same tag.
    if (tag != null) _queue.removeWhere((u) => u.tag == tag);

    // Drop stale and lower-priority chatter if the queue is backing up.
    // Batched utterances are exempt — a document read is not chatter, and
    // pruning it would drop the middle of a page the user asked for.
    final pruneable = _queue.where((u) => !u.batched).length;
    if (pruneable >= _maxQueue) {
      _queue.removeWhere((u) => !u.batched && u.priority.level < priority.level);
      while (_queue.where((u) => !u.batched).length >= _maxQueue) {
        final victim = _queue.firstWhere((u) => !u.batched);
        _queue.remove(victim);
      }
    }

    _queue.add(_Utterance(text, priority, tag));

    // Urgent speech cuts off whatever is playing.
    if (_speaking &&
        priority == SpeechPriority.urgent &&
        (_currentPriority?.level ?? 0) < SpeechPriority.urgent.level) {
      _tts.stop();
      // The cancel handler drives _pump.
      return;
    }

    if (!_speaking) _pump();
  }

  /// Queue an ordered sequence that must play in full — a document read.
  ///
  /// [say]'s backlog pruning exists to stop navigation chatter piling up, but
  /// applied to a page it would silently drop most of the text. A batch is
  /// different in kind: the user asked for the whole thing, order matters,
  /// and nothing may be dropped for being "late".
  void sayAll(
    List<String> parts, {
    SpeechPriority priority = SpeechPriority.important,
  }) {
    if (_disposed || parts.isEmpty) return;

    // Guard against a pathological page monopolising the app forever.
    const maxParts = 40;
    final capped = parts.length > maxParts ? parts.sublist(0, maxParts) : parts;

    for (final part in capped) {
      if (part.trim().isEmpty) continue;
      _queue.add(_Utterance(part, priority, null, batched: true));
    }

    if (parts.length > maxParts) {
      _queue.add(_Utterance(
        'That is as much as I can read at once.',
        priority,
        null,
        batched: true,
      ));
    }

    if (!_speaking) _pump();
  }

  /// Drops a queued batch without silencing ordinary speech, so the user can
  /// escape a long document read.
  void cancelBatch() {
    _queue.removeWhere((u) => u.batched);
    if (_currentBatch) _tts.stop();
  }

  bool get isSpeaking => _speaking;

  void _onDone() {
    _speaking = false;
    _currentPriority = null;
    _currentBatch = false;
    _pump();
  }

  Future<void> _pump() async {
    if (_disposed || _speaking) return;

    // Discard anything that has aged out while waiting. Urgent speech and
    // document batches never expire — a page read must survive however long
    // the earlier chunks took to speak.
    final now = DateTime.now();
    _queue.removeWhere((u) =>
        !u.batched &&
        u.priority != SpeechPriority.urgent &&
        now.difference(u.queuedAt) > _maxAge);

    if (_queue.isEmpty) return;

    // Highest priority first; ties break oldest-first, which preserves the
    // order within a batch since the queue keeps insertion order.
    _Utterance next = _queue.first;
    for (final u in _queue) {
      if (u.priority.level > next.priority.level) next = u;
    }
    _queue.remove(next);

    _speaking = true;
    _currentPriority = next.priority;
    _currentBatch = next.batched;
    await _tts.speak(next.text);
  }

  /// Silence everything pending. Used when switching context.
  Future<void> stop() async {
    _queue.clear();
    await _tts.stop();
    _speaking = false;
    _currentPriority = null;
  }

  Future<void> dispose() async {
    _disposed = true;
    _queue.clear();
    await _tts.stop();
  }
}
