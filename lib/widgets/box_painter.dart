import 'package:flutter/material.dart';

import '../models/detection.dart';
import '../services/guidance_engine.dart';

/// Draws detection boxes over the camera preview.
///
/// The preview is painted with BoxFit.cover, which crops the frame to fill
/// the widget. Normalised box coordinates therefore cannot be multiplied by
/// the widget size directly — they must go through the same crop, or boxes
/// drift away from the objects they mark. [frameAspect] carries the source
/// aspect ratio so we can replicate it.
class BoxPainter extends CustomPainter {
  final List<Detection> detections;

  /// width / height of the source frame (ESP32-CAM is typically 4:3).
  final double frameAspect;

  BoxPainter(this.detections, {this.frameAspect = 4 / 3});

  @override
  void paint(Canvas canvas, Size size) {
    if (detections.isEmpty) return;

    // Replicate BoxFit.cover: scale so the frame covers the widget, then
    // centre the overflow.
    final widgetAspect = size.width / size.height;
    double drawW, drawH;
    if (widgetAspect > frameAspect) {
      drawW = size.width;
      drawH = size.width / frameAspect;
    } else {
      drawH = size.height;
      drawW = size.height * frameAspect;
    }
    final offsetX = (size.width - drawW) / 2;
    final offsetY = (size.height - drawH) / 2;

    final textPainter = TextPainter(textDirection: TextDirection.ltr);

    for (final d in detections) {
      final proximity = GuidanceEngine.proximityOf(d);
      final color = switch (proximity) {
        Proximity.veryClose => const Color(0xFFFF3B30),
        Proximity.near => const Color(0xFFFF9500),
        Proximity.far => const Color(0xFF34C759),
        Proximity.veryFar => const Color(0xFF8E8E93),
      };

      final rect = Rect.fromLTWH(
        offsetX + d.x * drawW,
        offsetY + d.y * drawH,
        d.width * drawW,
        d.height * drawH,
      );

      final stroke = Paint()
        ..color = color
        ..style = PaintingStyle.stroke
        ..strokeWidth = proximity.isImmediate ? 3.5 : 2.0;

      canvas.drawRRect(
        RRect.fromRectAndRadius(rect, const Radius.circular(6)),
        stroke,
      );

      textPainter.text = TextSpan(
        text: ' ${d.label} ${(d.confidence * 100).toStringAsFixed(0)}% ',
        style: const TextStyle(
          color: Colors.white,
          fontSize: 12,
          fontWeight: FontWeight.w600,
        ),
      );
      textPainter.layout();

      // Keep the label on-screen when the box is at the top edge.
      final labelTop = rect.top - textPainter.height - 2 < 0
          ? rect.top + 2
          : rect.top - textPainter.height - 2;

      canvas.drawRRect(
        RRect.fromRectAndRadius(
          Rect.fromLTWH(rect.left, labelTop, textPainter.width, textPainter.height),
          const Radius.circular(3),
        ),
        Paint()..color = color,
      );
      textPainter.paint(canvas, Offset(rect.left, labelTop));
    }
  }

  @override
  bool shouldRepaint(covariant BoxPainter oldDelegate) =>
      !identical(oldDelegate.detections, detections) ||
      oldDelegate.frameAspect != frameAspect;
}
