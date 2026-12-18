import 'dart:math';

import 'package:image/image.dart' as img;

import '../models/detection.dart';

/// Reads which lamp is lit inside a detected traffic-light box.
///
/// SAFETY POSITION
/// ---------------
/// This is assistance, never authorisation. Nothing here is reliable enough
/// to tell a blind person it is safe to step into a road, and Indian traffic
/// makes it worse: signals are irregular, often unlit or burnt out, crossings
/// are informal, and traffic frequently does not obey the signal anyway.
///
/// Concretely, this classifier cannot tell:
///   * which signal governs the user's crossing vs a parallel road,
///   * a pedestrian signal from a vehicle signal,
///   * whether drivers are actually stopping.
///
/// So the output is always phrased as an observation ("signal looks green"),
/// never an instruction ("cross now"), the caller adds an explicit
/// use-your-own-judgement reminder, and green is deliberately reported with
/// less confidence than red. Getting a red wrong is inconvenient; getting a
/// green wrong is lethal — the asymmetry is designed in.
class TrafficLightReader {
  /// Minimum share of box pixels that must be lit for a call to be made.
  static const double _minLitFraction = 0.035;

  /// The winning colour must beat the runner-up by this ratio.
  static const double _dominanceRatio = 1.6;

  /// Green must clear a higher bar than red, per the asymmetry above.
  static const double _greenExtraMargin = 1.35;

  /// Returns 'red', 'amber', 'green', or null when it cannot tell.
  static String? read(img.Image frame, Detection box) {
    final x0 = (box.x * frame.width).round().clamp(0, frame.width - 1);
    final y0 = (box.y * frame.height).round().clamp(0, frame.height - 1);
    final w = (box.width * frame.width).round().clamp(1, frame.width - x0);
    final h = (box.height * frame.height).round().clamp(1, frame.height - y0);

    // Too few pixels to say anything. A distant signal is a smear.
    if (w * h < 48) return null;

    var red = 0, amber = 0, green = 0, total = 0;

    // Step so cost stays flat regardless of how close the signal is.
    final stepX = max(1, w ~/ 24);
    final stepY = max(1, h ~/ 24);

    for (var y = y0; y < y0 + h; y += stepY) {
      for (var x = x0; x < x0 + w; x += stepX) {
        final p = frame.getPixel(x, y);
        final r = p.r.toDouble(), g = p.g.toDouble(), b = p.b.toDouble();
        total++;

        final mx = max(r, max(g, b));
        final mn = min(r, min(g, b));
        if (mx < 90) continue; // unlit housing

        final sat = mx == 0 ? 0.0 : (mx - mn) / mx;
        if (sat < 0.30) continue; // grey/white, not a lamp

        // Coarse hue classification. Deliberately crude: an ESP32-CAM's
        // colour rendition under a bright point source is not trustworthy
        // enough for anything finer.
        if (r == mx && g < r * 0.65) {
          red++;
        } else if (g == mx && r < g * 0.75) {
          green++;
        } else if (r == mx && g >= r * 0.65) {
          amber++;
        }
      }
    }

    if (total == 0) return null;

    final litFraction = (red + amber + green) / total;
    if (litFraction < _minLitFraction) return null;

    // Rank the three.
    if (red >= green * _dominanceRatio && red >= amber * _dominanceRatio) {
      return 'red';
    }
    if (amber >= red * _dominanceRatio && amber >= green * _dominanceRatio) {
      return 'amber';
    }
    if (green >= red * _dominanceRatio * _greenExtraMargin &&
        green >= amber * _dominanceRatio) {
      return 'green';
    }

    return null; // ambiguous — say nothing rather than risk a wrong green
  }

  /// Phrasing for speech. Never imperative.
  static String describe(String colour) => switch (colour) {
        'red' => 'Traffic signal looks red',
        'amber' => 'Traffic signal looks amber',
        'green' => 'Traffic signal looks green. Check traffic yourself before crossing',
        _ => 'Traffic signal ahead',
      };
}
