import 'package:flutter/material.dart';

import '../app_settings.dart';

/// Settings, built for a low-vision user first: large targets, high contrast,
/// and every control labelled for TalkBack rather than relying on the icon.
class SettingsPage extends StatefulWidget {
  final AppSettings settings;

  const SettingsPage({super.key, required this.settings});

  @override
  State<SettingsPage> createState() => _SettingsPageState();
}

class _SettingsPageState extends State<SettingsPage> {
  late final TextEditingController _urlController;

  @override
  void initState() {
    super.initState();
    _urlController = TextEditingController(text: widget.settings.streamUrl);
  }

  @override
  Widget build(BuildContext context) {
    final s = widget.settings;

    return Scaffold(
      appBar: AppBar(title: const Text('Settings')),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          _sectionHeader('Camera'),
          Semantics(
            label: 'ESP32 camera stream address',
            child: TextField(
              controller: _urlController,
              keyboardType: TextInputType.url,
              autocorrect: false,
              decoration: const InputDecoration(
                labelText: 'Stream URL or IP',
                helperText: 'A bare IP works — :81/stream is added for you',
                border: OutlineInputBorder(),
              ),
              onSubmitted: (v) => _applyUrl(v),
            ),
          ),
          const SizedBox(height: 8),
          FilledButton.icon(
            icon: const Icon(Icons.wifi),
            label: const Text('Apply and reconnect'),
            onPressed: () => _applyUrl(_urlController.text),
          ),

          const SizedBox(height: 24),
          _sectionHeader('Voice'),
          DropdownButtonFormField<String>(
            initialValue: AppSettings.languages.containsKey(s.language)
                ? s.language
                : 'en-IN',
            decoration: const InputDecoration(
              labelText: 'Speech language',
              border: OutlineInputBorder(),
            ),
            items: AppSettings.languages.entries
                .map((e) =>
                    DropdownMenuItem(value: e.key, child: Text(e.value)))
                .toList(),
            onChanged: (v) {
              if (v != null) s.setLanguage(v);
              setState(() {});
            },
          ),
          const SizedBox(height: 16),
          Text('Speech speed: ${s.speechRate.toStringAsFixed(2)}'),
          Slider(
            value: s.speechRate,
            min: 0.25,
            max: 1.0,
            divisions: 15,
            label: s.speechRate.toStringAsFixed(2),
            onChanged: (v) {
              s.setSpeechRate(v);
              setState(() {});
            },
          ),

          const SizedBox(height: 8),
          _sectionHeader('How much to say'),
          SegmentedButton<int>(
            segments: const [
              ButtonSegment(value: 0, label: Text('Hazards only')),
              ButtonSegment(value: 1, label: Text('Balanced')),
              ButtonSegment(value: 2, label: Text('Detailed')),
            ],
            selected: {s.verbosity},
            onSelectionChanged: (sel) {
              s.setVerbosity(sel.first);
              setState(() {});
            },
          ),
          const Padding(
            padding: EdgeInsets.only(top: 8),
            child: Text(
              'Hazards only keeps the app quiet unless something is in your '
              'path — useful in busy places where you need to hear traffic.',
              style: TextStyle(fontSize: 12, color: Colors.grey),
            ),
          ),

          const SizedBox(height: 24),
          _sectionHeader('Features'),
          SwitchListTile(
            title: const Text('Vibration feedback'),
            subtitle: const Text('Pulses faster as objects get closer'),
            value: s.haptics,
            onChanged: (v) {
              s.setHaptics(v);
              setState(() {});
            },
          ),
          SwitchListTile(
            title: const Text('Currency recognition'),
            subtitle: const Text('Announces banknotes held up to the camera'),
            value: s.currencyEnabled,
            onChanged: (v) {
              s.setCurrencyEnabled(v);
              setState(() {});
            },
          ),
          SwitchListTile(
            title: const Text('Read text aloud'),
            subtitle: const Text('Reads signs and labels when they are steady'),
            value: s.ocrEnabled,
            onChanged: (v) {
              s.setOcrEnabled(v);
              setState(() {});
            },
          ),
        ],
      ),
    );
  }

  /// Capture the messenger before awaiting, so we never reach back into a
  /// BuildContext across an async gap.
  Future<void> _applyUrl(String value) async {
    final messenger = ScaffoldMessenger.of(context);
    await widget.settings.setStreamUrl(value);
    if (!mounted) return;

    _urlController.text = widget.settings.streamUrl;
    messenger.showSnackBar(
      SnackBar(content: Text('Reconnecting to ${widget.settings.streamUrl}')),
    );
  }

  Widget _sectionHeader(String text) => Padding(
        padding: const EdgeInsets.only(bottom: 8),
        child: Text(
          text,
          style: const TextStyle(fontSize: 18, fontWeight: FontWeight.bold),
        ),
      );

  @override
  void dispose() {
    _urlController.dispose();
    super.dispose();
  }
}
