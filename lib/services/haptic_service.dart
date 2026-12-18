import 'dart:async';

import 'package:vibration/vibration.dart';

/// Proximity feedback through vibration.
///
/// Speech is the primary channel but it fails exactly where this device is
/// most needed: traffic, crowds, rain. Haptics keep working there, and they
/// convey "how close" continuously without occupying the user's hearing —
/// which a blind pedestrian is actively using to navigate.
///
/// Pulse *rate* encodes proximity (like a parking sensor): slow ticks far
/// away, rapid ticks up close. Rate is easier to read through a pocket than
/// amplitude, and works on devices without amplitude control.
class HapticService {
  Timer? _timer;
  bool _available = false;
  bool _amplitudeControl = false;
  bool _enabled = true;

  double _threatLevel = 0;

  bool get isEnabled => _enabled;

  Future<void> init() async {
    try {
      _available = await Vibration.hasVibrator();
      if (_available) {
        _amplitudeControl = await Vibration.hasAmplitudeControl();
      }
    } catch (_) {
      _available = false;
    }
  }

  void setEnabled(bool value) {
    _enabled = value;
    if (!value) stop();
  }

  /// [threatLevel] is 0..1 from [GuidanceEngine]. Below the floor we go quiet
  /// entirely — continuous buzzing for a distant chair would be maddening.
  void updateThreat(double threatLevel) {
    if (!_available || !_enabled) return;

    if (threatLevel < 0.25) {
      stop();
      return;
    }

    // Only restart the timer when the interval actually changes materially,
    // otherwise the pulse train stutters on every frame.
    final newInterval = _intervalFor(threatLevel);
    final oldInterval = _intervalFor(_threatLevel);
    _threatLevel = threatLevel;

    if (_timer != null && (newInterval - oldInterval).abs() < 60) return;

    _timer?.cancel();
    _timer = Timer.periodic(Duration(milliseconds: newInterval), (_) => _pulse());
    _pulse();
  }

  /// 900ms apart at the threshold, down to 130ms when about to collide.
  int _intervalFor(double threat) {
    final t = threat.clamp(0.0, 1.0);
    return (900 - (770 * t)).round().clamp(130, 900);
  }

  void _pulse() {
    if (!_available || !_enabled) return;
    final duration = (30 + 50 * _threatLevel).round();
    try {
      if (_amplitudeControl) {
        Vibration.vibrate(
          duration: duration,
          amplitude: (80 + 175 * _threatLevel).round().clamp(1, 255),
        );
      } else {
        Vibration.vibrate(duration: duration);
      }
    } catch (_) {
      // Vibration can fail transiently; not worth surfacing.
    }
  }

  /// A distinct double-tap, used to confirm non-navigation events like a
  /// currency reading, so the user knows the app registered something even
  /// before the speech starts.
  void confirmTap() {
    if (!_available || !_enabled) return;
    try {
      Vibration.vibrate(pattern: [0, 40, 80, 40]);
    } catch (_) {}
  }

  void stop() {
    _timer?.cancel();
    _timer = null;
    _threatLevel = 0;
    try {
      Vibration.cancel();
    } catch (_) {}
  }

  void dispose() => stop();
}
