package com.example.assistive_vision

import android.view.KeyEvent
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.EventChannel

/**
 * Surfaces hardware-button gestures to Dart.
 *
 * A blind user cannot reliably hit an on-screen control while walking, and a
 * voice command is unusable in traffic noise. A physical button they can find
 * by touch is the most dependable input this app has.
 *
 * Volume-down double-press is the interim trigger; the button on the camera
 * mount will eventually feed the same Dart-side entry point.
 *
 * DESIGN NOTE — why the key event is not consumed
 * -----------------------------------------------
 * Returning true here would swallow the volume press and stop the system
 * changing volume. For an app whose entire output is speech, taking away
 * volume control is a worse harm than the minor oddity of the volume moving
 * a step while triggering a check. So we observe and pass through: the user
 * keeps full volume control, and the gesture still fires.
 */
class MainActivity : FlutterActivity() {

    private var events: EventChannel.EventSink? = null

    private var lastVolumeDownAt = 0L

    /** Two presses inside this window count as the gesture. */
    private val doublePressWindowMs = 600L

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)

        EventChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "assistive_vision/hardware_buttons"
        ).setStreamHandler(object : EventChannel.StreamHandler {
            override fun onListen(arguments: Any?, sink: EventChannel.EventSink?) {
                events = sink
            }

            override fun onCancel(arguments: Any?) {
                events = null
            }
        })
    }

    override fun onKeyDown(keyCode: Int, event: KeyEvent?): Boolean {
        if (keyCode == KeyEvent.KEYCODE_VOLUME_DOWN && event?.repeatCount == 0) {
            val now = System.currentTimeMillis()
            if (now - lastVolumeDownAt in 1..doublePressWindowMs) {
                events?.success("volume_double_press")
                lastVolumeDownAt = 0L
            } else {
                lastVolumeDownAt = now
            }
        }
        // Always pass through — see the design note above.
        return super.onKeyDown(keyCode, event)
    }
}
