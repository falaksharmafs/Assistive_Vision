import 'dart:async';
import 'dart:typed_data';

import 'package:http/http.dart' as http;

import 'stream_probe.dart';

enum StreamStatus { connecting, live, reconnecting, failed }

/// Reads an MJPEG stream from the ESP32-CAM.
///
/// Two changes that matter:
///
/// *Raw bytes out.* The old version decoded every frame to an `img.Image` and
/// the UI then re-encoded it to JPEG just to hand it to `Image.memory` — a
/// full decode/encode round trip per frame, for pixels that were already
/// JPEG. Now the JPEG bytes go straight to the widget, and decoding happens
/// once, in the vision isolate, only for frames actually being analysed.
///
/// *It reconnects.* Previously a dropped Wi-Fi link left the app frozen on
/// its last frame with no indication — for someone relying on this to walk
/// around, silently showing a stale world is the worst possible failure.
/// Now the link is watchdogged and its loss is announced.
class Esp32StreamService {
  String streamUrl;

  /// Raw JPEG bytes of a complete frame.
  final void Function(Uint8List jpeg) onFrame;
  final void Function(StreamStatus status)? onStatus;

  /// Reports which address is currently being tried, so the UI can show
  /// progress during discovery instead of an opaque spinner.
  final void Function(String url)? onProbe;

  /// Fires when discovery settles on an address different from the one the
  /// user typed, so it can be persisted and reused next launch.
  final void Function(String url)? onResolved;

  Esp32StreamService(
    this.streamUrl, {
    required this.onFrame,
    this.onStatus,
    this.onProbe,
    this.onResolved,
  });

  /// The address discovery settled on. Null until the first success.
  String? _resolvedUrl;
  String? get resolvedUrl => _resolvedUrl;

  static const _soi = 0xD8; // start of image (follows 0xFF)
  static const _eoi = 0xD9; // end of image

  /// A frame should arrive every ~60ms. Three seconds of nothing means the
  /// link is gone even if the socket has not reported it — which is the
  /// common case when an ESP32 loses power or drifts out of Wi-Fi range.
  static const Duration _frameTimeout = Duration(seconds: 3);

  http.Client? _client;
  StreamSubscription<List<int>>? _sub;
  Timer? _watchdog;
  Timer? _retryTimer;

  final _buffer = BytesBuilder(copy: false);
  Uint8List _scratch = Uint8List(0);

  int _retryAttempt = 0;
  bool _stopped = false;
  StreamStatus _status = StreamStatus.connecting;
  StreamStatus get status => _status;

  DateTime? _lastFrameAt;
  int _frameCount = 0;
  int get frameCount => _frameCount;

  void start() {
    _stopped = false;
    _retryAttempt = 0;
    _connect();
  }

  /// Point at a different camera without tearing the service down.
  void updateUrl(String url) {
    streamUrl = url;
    _resolvedUrl = null; // a new host needs rediscovery
    if (!_stopped) {
      _teardownConnection();
      _retryAttempt = 0;
      _connect();
    }
  }

  void _setStatus(StreamStatus s) {
    if (_status == s) return;
    _status = s;
    onStatus?.call(s);
  }

  Future<void> _connect() async {
    if (_stopped) return;

    _setStatus(_retryAttempt == 0 ? StreamStatus.connecting : StreamStatus.reconnecting);

    try {
      // Discover the real endpoint the first time. Once found it is reused,
      // so reconnects after a Wi-Fi blip are immediate rather than re-probing
      // six addresses while the user stands there waiting.
      var target = _resolvedUrl;
      if (target == null) {
        target = await StreamProbe.discover(streamUrl, onAttempt: onProbe);
        if (_stopped) return;
        if (target == null) {
          _scheduleRetry();
          return;
        }
        _resolvedUrl = target;
        if (target != streamUrl) onResolved?.call(target);

        // Most ESP32-CAM sketches serve exactly one stream client. The probe
        // just held that slot open, and reconnecting the instant we close it
        // often gets refused. A short pause lets the board release it.
        await Future<void>.delayed(const Duration(milliseconds: 250));
        if (_stopped) return;
      }

      final client = http.Client();
      _client = client;

      final request = http.Request('GET', Uri.parse(target));
      final response = await client.send(request).timeout(
            const Duration(seconds: 8),
          );

      if (response.statusCode != 200) {
        // The endpoint we settled on has stopped working — the board may
        // have been reflashed. Force rediscovery on the next attempt.
        _resolvedUrl = null;
        _scheduleRetry();
        return;
      }

      _buffer.clear();
      _scratch = Uint8List(0);
      _armWatchdog();

      _sub = response.stream.listen(
        _onChunk,
        onDone: _scheduleRetry,
        onError: (_) => _scheduleRetry(),
        cancelOnError: true,
      );
    } catch (_) {
      _scheduleRetry();
    }
  }

  void _onChunk(List<int> chunk) {
    _buffer.add(chunk is Uint8List ? chunk : Uint8List.fromList(chunk));

    // Coalesce into a single scratch buffer we can scan.
    if (_buffer.length > 0) {
      final taken = _buffer.takeBytes();
      if (_scratch.isEmpty) {
        _scratch = taken;
      } else {
        final merged = Uint8List(_scratch.length + taken.length);
        merged.setRange(0, _scratch.length, _scratch);
        merged.setRange(_scratch.length, merged.length, taken);
        _scratch = merged;
      }
    }

    var searchFrom = 0;
    while (true) {
      final start = _indexOfMarker(_scratch, _soi, searchFrom);
      if (start < 0) break;

      final end = _indexOfMarker(_scratch, _eoi, start + 2);
      if (end < 0) {
        // Partial frame: drop everything before it so the buffer cannot grow
        // without bound on a lossy link.
        if (start > 0) _scratch = Uint8List.sublistView(_scratch, start);
        return;
      }

      final frame = Uint8List.sublistView(_scratch, start, end + 2);
      _frameCount++;
      _lastFrameAt = DateTime.now();

      if (_status != StreamStatus.live) {
        _retryAttempt = 0;
        _setStatus(StreamStatus.live);
      }

      // Copy out: sublistView aliases the scratch buffer, which we are about
      // to discard, and the bytes travel to another isolate.
      onFrame(Uint8List.fromList(frame));

      searchFrom = end + 2;
    }

    if (searchFrom > 0) {
      _scratch = searchFrom >= _scratch.length
          ? Uint8List(0)
          : Uint8List.sublistView(_scratch, searchFrom);
    }

    // Safety valve: a stream of garbage that never yields a marker must not
    // eat memory.
    if (_scratch.length > 2 * 1024 * 1024) _scratch = Uint8List(0);
  }

  /// Finds 0xFF followed by [marker], starting at [from].
  static int _indexOfMarker(Uint8List data, int marker, int from) {
    for (var i = from; i < data.length - 1; i++) {
      if (data[i] == 0xFF && data[i + 1] == marker) return i;
    }
    return -1;
  }

  void _armWatchdog() {
    _watchdog?.cancel();
    _watchdog = Timer.periodic(const Duration(seconds: 1), (_) {
      final last = _lastFrameAt;
      if (last == null) return;
      if (DateTime.now().difference(last) > _frameTimeout) {
        _scheduleRetry();
      }
    });
  }

  void _teardownConnection() {
    _watchdog?.cancel();
    _watchdog = null;
    _sub?.cancel();
    _sub = null;
    _client?.close();
    _client = null;
  }

  void _scheduleRetry() {
    if (_stopped) return;
    _teardownConnection();

    _retryAttempt++;
    _setStatus(_retryAttempt > 5 ? StreamStatus.failed : StreamStatus.reconnecting);

    // After a few failures, stop trusting the cached endpoint and rediscover.
    // Connection-refused arrives as an exception rather than a non-200, so
    // without this a reflashed board that moved its stream path would retry
    // the old address forever.
    if (_retryAttempt >= 3) _resolvedUrl = null;

    // Exponential backoff, capped. Aggressive early because a brief Wi-Fi
    // hiccup is the common case and the user is mid-stride.
    final delayMs = (300 * (1 << (_retryAttempt - 1).clamp(0, 5))).clamp(300, 8000);

    _retryTimer?.cancel();
    _retryTimer = Timer(Duration(milliseconds: delayMs), _connect);
  }

  void stop() {
    _stopped = true;
    _retryTimer?.cancel();
    _retryTimer = null;
    _teardownConnection();
  }

  void dispose() => stop();
}
