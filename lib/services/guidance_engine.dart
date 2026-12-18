import 'dart:math';

import '../models/depth_map.dart';
import '../models/detection.dart';

/// How close something is, derived from how much of the frame it fills.
enum Proximity {
  veryClose(0, 'very close'),
  near(1, 'near'),
  far(2, 'ahead'),
  veryFar(3, 'in the distance');

  const Proximity(this.rank, this.spoken);
  final int rank;
  final String spoken;

  bool get isImmediate => rank <= 1;
}

/// One thing worth telling the user about.
class GuidanceCue {
  final String text;
  final bool urgent;

  /// 0..1, drives haptic intensity. 1 = about to walk into it.
  final double threatLevel;

  const GuidanceCue({
    required this.text,
    required this.urgent,
    required this.threatLevel,
  });
}

/// Turns raw detections into speech.
///
/// Design goals, in priority order:
///  1. Never let a hazard be crowded out by trivia.
///  2. Say as little as possible — constant narration is exhausting and
///     masks real environmental sound, which a blind user relies on.
///  3. Be actionable: "obstacle ahead, move right" beats "chair 0.42".
class GuidanceEngine {
  /// Relative danger of walking into each COCO class.
  ///
  /// A car at the same apparent distance as a bottle is not the same event,
  /// and a bottle on a table is not worth interrupting for.
  static const Map<String, double> _hazardWeight = {
    'person': 1.3,
    'bicycle': 1.6,
    'car': 2.2,
    'motorcycle': 2.0,
    'bus': 2.2,
    'truck': 2.2,
    'train': 2.2,
    'traffic light': 1.4,
    'stop sign': 1.2,
    'bench': 1.2,
    'chair': 1.2,
    'couch': 1.1,
    'dining table': 1.2,
    'potted plant': 1.0,
    'dog': 1.4,
    'cat': 1.1,
    'stairs': 2.0,
    'door': 1.1,
  };

  /// Classes not worth announcing during navigation. They are usually small,
  /// on a surface, and not in the walking path — announcing them is noise.
  static const Set<String> _ignored = {
    'tie', 'cell phone', 'book', 'clock', 'vase', 'scissors', 'teddy bear',
    'hair drier', 'toothbrush', 'remote', 'mouse', 'keyboard', 'spoon',
    'fork', 'knife', 'bowl', 'cup', 'banana', 'apple', 'sandwich', 'orange',
    'broccoli', 'carrot', 'donut', 'cake', 'bottle', 'wine glass',
  };

  /// How close something is.
  ///
  /// Prefers real depth when MiDaS has run — metres are directly comparable
  /// across classes, which apparent size is not. Falls back to the size
  /// heuristic when depth is unavailable, so navigation still works without
  /// the depth model installed.
  static Proximity proximityOf(Detection d) {
    // Best case: an actual distance.
    final metres = d.metres;
    if (metres != null) {
      if (metres < 1.2) return Proximity.veryClose;
      if (metres < 2.5) return Proximity.near;
      if (metres < 6.0) return Proximity.far;
      return Proximity.veryFar;
    }

    // Next best: relative depth. Unitless, but still ranks correctly across
    // classes, which is what matters for deciding what to mention first.
    final nearness = d.nearness;
    if (nearness != null) {
      if (nearness > 0.80) return Proximity.veryClose;
      if (nearness > 0.62) return Proximity.near;
      if (nearness > 0.40) return Proximity.far;
      return Proximity.veryFar;
    }

    // Fallback: apparent size. Use height rather than raw area — a person
    // fills a tall narrow box and a sofa a wide flat one at the same
    // distance, so area alone misjudges people badly, and people matter most.
    final metric = max(d.area, d.height * d.height * 0.6);
    if (metric > 0.22) return Proximity.veryClose;
    if (metric > 0.09) return Proximity.near;
    if (metric > 0.03) return Proximity.far;
    return Proximity.veryFar;
  }

  /// Spoken distance for a detection — a real range when we have one,
  /// a qualitative word when we do not. Never a fabricated number.
  static String distancePhrase(Detection d) {
    final metres = d.metres;
    if (metres != null) return DepthCalibration.describe(metres);
    return proximityOf(d).spoken;
  }

  /// Composite threat score: how dangerous, how close, how directly in path.
  static double threatScore(Detection d) {
    final weight = _hazardWeight[d.label] ?? 1.0;

    // Proximity term. Squared so close things dominate sharply.
    //
    // Depth is used when available because apparent size compares badly
    // across classes — without it a distant bus outranks a nearby chair.
    final double proximity;
    final metres = d.metres;
    final nearness = d.nearness;
    if (metres != null) {
      // 1.0 at arm's length, tapering to 0 by about 8 m.
      proximity = (1.0 - (metres - 0.5) / 7.5).clamp(0.0, 1.0);
    } else if (nearness != null) {
      proximity = nearness.clamp(0.0, 1.0);
    } else {
      proximity = min(1.0, sqrt(d.area) * 2.4);
    }

    // Centrality: something dead ahead will be walked into; something at the
    // frame edge will be walked past.
    final offset = (d.centerX - 0.5).abs();
    final centrality = max(0.0, 1.0 - offset * 2.2);

    return weight * proximity * proximity * (0.35 + 0.65 * centrality);
  }

  /// Builds the cue for the current frame, or null when there is nothing
  /// worth saying.
  ///
  /// [lastSpokenKey] is the key of the previous announcement; returning a cue
  /// with the same key is suppressed by the caller via [keyFor].
  GuidanceCue? evaluate(List<Detection> detections) {
    final relevant = detections
        .where((d) => !_ignored.contains(d.label))
        .where((d) => proximityOf(d) != Proximity.veryFar)
        .toList();

    if (relevant.isEmpty) return null;

    relevant.sort((a, b) => threatScore(b).compareTo(threatScore(a)));
    final top = relevant.first;
    final score = threatScore(top);
    final prox = proximityOf(top);

    // Immediate hazard directly in the path: say it short and say it now.
    if (prox == Proximity.veryClose && top.direction == 'ahead') {
      final escape = _escapeDirection(relevant);
      return GuidanceCue(
        text: escape == null
            ? 'Stop. ${top.label} directly ahead'
            : 'Stop. ${top.label} ahead, move $escape',
        urgent: true,
        threatLevel: 1.0,
      );
    }

    // Group same-class objects: "three people ahead" not three sentences.
    final sameClassAhead = relevant
        .where((d) => d.label == top.label && d.direction == top.direction)
        .length;

    final what = sameClassAhead > 1
        ? '$sameClassAhead ${_plural(top.label)}'
        : top.label;

    final where = top.direction == 'ahead'
        ? (prox == Proximity.far ? 'ahead' : 'directly ahead')
        : 'on your ${top.direction}';

    // Speak a real distance when depth anchored one, otherwise the
    // qualitative word. Never invent a number.
    final howFar = distancePhrase(top);

    final text = prox == Proximity.far && top.metres == null
        ? '$what $where'
        : '$what $howFar, $where';

    return GuidanceCue(
      text: text,
      urgent: false,
      threatLevel: min(1.0, score / 2.5),
    );
  }

  /// Cue for an obstacle found by depth alone, with no class label.
  ///
  /// Called only when the detector found nothing worth reporting — if YOLO
  /// has already named the thing, saying "obstacle ahead" on top of "person
  /// ahead" is just noise. This covers what COCO misses: walls, poles, gates,
  /// kerbs, steps, parked scooters, half-open doors.
  ///
  /// The wording stays vague on purpose. We genuinely do not know what it is,
  /// and "something" communicates that honestly — inventing a label would be
  /// worse than admitting ignorance.
  static GuidanceCue? cueForObstacle(DepthObstacle obstacle) {
    // Only speak up when it is close enough to matter.
    if (obstacle.nearness < 0.68) return null;

    final where = obstacle.direction == 'ahead'
        ? 'ahead'
        : 'on your ${obstacle.direction}';

    final metres = obstacle.metres;
    final howFar = metres == null ? '' : ' ${DepthCalibration.describe(metres)}';

    final urgent = obstacle.nearness > 0.86 && obstacle.direction == 'ahead';

    return GuidanceCue(
      text: urgent
          ? 'Stop. Something directly ahead$howFar'
          : 'Something $where$howFar',
      urgent: urgent,
      threatLevel: obstacle.nearness,
    );
  }

  /// Full description of the scene, for Explore mode.
  ///
  /// Unlike [evaluate], this holds nothing back — the user has explicitly
  /// asked what is around them, so ignored classes are included and
  /// everything is grouped by direction so the layout is conveyable in one
  /// utterance.
  static String describeScene(List<Detection> detections) {
    if (detections.isEmpty) return 'I cannot see anything clearly right now';

    final byDirection = <String, List<Detection>>{
      'left': [],
      'ahead': [],
      'right': [],
    };
    for (final d in detections) {
      byDirection[d.direction]!.add(d);
    }

    final parts = <String>[];
    for (final entry in [
      ('ahead', 'ahead of you'),
      ('left', 'on your left'),
      ('right', 'on your right'),
    ]) {
      final items = byDirection[entry.$1]!;
      if (items.isEmpty) continue;

      // Count each class so we say "two chairs", not "chair, chair".
      final counts = <String, int>{};
      for (final d in items) {
        counts[d.label] = (counts[d.label] ?? 0) + 1;
      }

      final described = counts.entries
          .map((e) => e.value > 1 ? '${e.value} ${_plural(e.key)}' : 'a ${e.key}')
          .toList();

      parts.add('${_joinNaturally(described)} ${entry.$2}');
    }

    if (parts.isEmpty) return 'I cannot see anything clearly right now';

    // Mention the nearest thing's distance — the single most useful fact.
    final sorted = detections.toList()
      ..sort((a, b) => b.area.compareTo(a.area));
    final nearest = sorted.first;
    final prox = proximityOf(nearest);

    final summary = _joinNaturally(parts);
    if (prox.isImmediate) {
      return '$summary. The ${nearest.label} is ${prox.spoken}';
    }
    return summary;
  }

  static String _joinNaturally(List<String> items) {
    if (items.isEmpty) return '';
    if (items.length == 1) return items.first;
    return '${items.sublist(0, items.length - 1).join(', ')} and ${items.last}';
  }

  /// Which way is clear, for a "move left/right" hint.
  ///
  /// Returns null when both sides are blocked — better to say nothing about
  /// direction than to send someone into another obstacle.
  String? _escapeDirection(List<Detection> detections) {
    var leftBlocked = false;
    var rightBlocked = false;

    for (final d in detections) {
      if (proximityOf(d).rank > Proximity.near.rank) continue;
      if (d.centerX < 0.45) leftBlocked = true;
      if (d.centerX > 0.55) rightBlocked = true;
    }

    if (!leftBlocked && rightBlocked) return 'left';
    if (!rightBlocked && leftBlocked) return 'right';
    if (!leftBlocked && !rightBlocked) return 'left'; // both clear
    return null;
  }

  /// Dedup key. Two frames describing the same situation share a key, so the
  /// caller can stay quiet instead of repeating itself.
  static String keyFor(List<Detection> detections) {
    final relevant = detections
        .where((d) => !_ignored.contains(d.label))
        .where((d) => proximityOf(d) != Proximity.veryFar)
        .toList();
    if (relevant.isEmpty) return 'clear';

    relevant.sort((a, b) => threatScore(b).compareTo(threatScore(a)));
    final top = relevant.first;
    return '${top.label}|${top.direction}|${proximityOf(top).name}';
  }

  static String _plural(String word) {
    if (word == 'person') return 'people';
    if (word.endsWith('s') || word.endsWith('x') || word.endsWith('ch')) {
      return '${word}es';
    }
    return '${word}s';
  }
}
