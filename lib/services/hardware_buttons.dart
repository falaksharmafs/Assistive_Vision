import 'dart:async';

import 'package:flutter/services.dart';

/// A physical-button gesture, whatever hardware produced it.
enum HardwareGesture {
  /// Volume-down pressed twice quickly. Interim trigger for a currency check.
  volumeDoublePress,

  /// Short press of the button on the camera mount. Not wired yet — the
  /// firmware side does not exist. Present so the Dart side is already
  /// source-agnostic and adding it later is a firmware change, not a
  /// refactor.
  mountShortPress,

  /// Long press of the mount button. Reserved for SOS.
  mountLongPress,
}

/// Hardware button gestures from the platform.
///
/// Physical buttons matter disproportionately for this app: a blind user
/// cannot reliably hit an on-screen control while walking, and voice commands
/// fail in exactly the noisy environments where the app is most needed. A
/// button found by touch works in traffic, in rain, with the phone pocketed.
class HardwareButtons {
  static const _channel =
      EventChannel('assistive_vision/hardware_buttons');

  StreamSubscription? _sub;

  /// Start listening. [onGesture] fires on the main isolate.
  void listen(void Function(HardwareGesture gesture) onGesture) {
    _sub ??= _channel.receiveBroadcastStream().listen(
      (event) {
        final gesture = switch (event) {
          'volume_double_press' => HardwareGesture.volumeDoublePress,
          'mount_short_press' => HardwareGesture.mountShortPress,
          'mount_long_press' => HardwareGesture.mountLongPress,
          _ => null,
        };
        if (gesture != null) onGesture(gesture);
      },
      // The channel is Android-only; on other platforms it simply never
      // emits, which is the correct behaviour rather than an error.
      onError: (_) {},
    );
  }

  void dispose() {
    _sub?.cancel();
    _sub = null;
  }
}
