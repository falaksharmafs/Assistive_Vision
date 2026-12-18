import 'dart:async';

import 'package:http/http.dart' as http;

/// Finds the real MJPEG endpoint on an ESP32-CAM.
///
/// Users type an IP, not a URL. The stock Espressif CameraWebServer sketch
/// serves its control page on port 80 but the actual stream on port 81 at
/// `/stream`, while other common sketches use `/mjpeg/1`, `/video`, or just
/// port 80 root. Guessing wrong leaves the app sitting on "connecting" with
/// nothing to tell the user.
///
/// So we probe: open each candidate, read the first few kilobytes, and accept
/// the first one that either declares a multipart content type or actually
/// contains a JPEG start-of-image marker. Verifying real bytes matters —
/// several of these endpoints return 200 with an HTML page.
class StreamProbe {
  /// Per-candidate budget. Short, because we may try half a dozen.
  static const Duration _timeout = Duration(seconds: 3);

  /// Builds the candidate list for whatever the user typed.
  ///
  /// If they gave an explicit port or path, that goes first — an explicit
  /// choice should always be honoured before our guesses.
  static List<String> candidatesFor(String input) {
    var raw = input.trim();
    if (raw.isEmpty) return const [];
    if (!raw.startsWith('http')) raw = 'http://$raw';

    final uri = Uri.tryParse(raw);
    if (uri == null || uri.host.isEmpty) return [raw];

    final host = uri.host;
    final hasPath = uri.path.isNotEmpty && uri.path != '/';
    final explicit = uri.hasPort || hasPath;

    final candidates = <String>[
      if (explicit) uri.toString(),
      'http://$host:81/stream',
      'http://$host/stream',
      'http://$host:81/',
      'http://$host/mjpeg/1',
      'http://$host/video',
      'http://$host/',
    ];

    // Preserve order, drop duplicates.
    final seen = <String>{};
    return candidates.where(seen.add).toList();
  }

  /// Returns the first candidate that yields JPEG data, or null.
  ///
  /// [onAttempt] reports progress so the UI can say which address it is
  /// trying rather than showing an opaque spinner.
  static Future<String?> discover(
    String input, {
    void Function(String url)? onAttempt,
  }) async {
    for (final url in candidatesFor(input)) {
      onAttempt?.call(url);
      if (await _looksLikeMjpeg(url)) return url;
    }
    return null;
  }

  static Future<bool> _looksLikeMjpeg(String url) async {
    final client = http.Client();
    try {
      final request = http.Request('GET', Uri.parse(url));
      final response = await client.send(request).timeout(_timeout);

      if (response.statusCode != 200) return false;

      final contentType =
          (response.headers['content-type'] ?? '').toLowerCase();

      // A declared multipart stream is conclusive.
      if (contentType.contains('multipart')) return true;

      // An HTML control page is conclusively NOT the stream.
      if (contentType.contains('text/html')) return false;

      // Otherwise inspect the bytes: look for the JPEG SOI marker.
      final found = await _hasJpegMarker(response.stream).timeout(
        _timeout,
        onTimeout: () => false,
      );
      return found;
    } catch (_) {
      return false;
    } finally {
      client.close();
    }
  }

  static Future<bool> _hasJpegMarker(http.ByteStream stream) async {
    var inspected = 0;
    var sawFF = false;

    await for (final chunk in stream) {
      for (final byte in chunk) {
        if (sawFF && byte == 0xD8) return true;
        sawFF = byte == 0xFF;
      }
      inspected += chunk.length;
      // A real stream shows a marker almost immediately; anything that has
      // not by 16KB is not what we want.
      if (inspected > 16 * 1024) return false;
    }
    return false;
  }
}
