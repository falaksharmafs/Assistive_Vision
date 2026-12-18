import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'app_settings.dart';
import 'ui/home_page.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
  runApp(const AssistiveVisionApp());
}

class AssistiveVisionApp extends StatelessWidget {
  const AssistiveVisionApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Assistive Vision',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        useMaterial3: true,
        colorScheme: ColorScheme.fromSeed(
          seedColor: const Color(0xFF0A84FF),
          brightness: Brightness.dark,
        ),
        scaffoldBackgroundColor: Colors.black,
      ),
      home: const _Bootstrap(),
    );
  }
}

/// Loads models and settings before handing control to [HomePage].
///
/// Model bytes are read here, on the UI isolate, once — the vision isolate
/// cannot use rootBundle, so it receives the bytes over the port at spawn.
class _Bootstrap extends StatefulWidget {
  const _Bootstrap();

  @override
  State<_Bootstrap> createState() => _BootstrapState();
}

class _BootstrapState extends State<_Bootstrap> {
  late final Future<_Assets> _future = _load();

  Future<_Assets> _load() async {
    final settings = AppSettings();
    await settings.load();

    final yoloModel =
        (await rootBundle.load('assets/models/yolov8n_float32.tflite'))
            .buffer
            .asUint8List();
    final yoloLabels =
        await rootBundle.loadString('assets/models/coco_labels.txt');

    // The currency model is optional: it is produced by
    // tools/train_currency.py and may not exist yet. Navigation must work
    // without it rather than refusing to start.
    Uint8List? currencyModel;
    String? currencyLabels;
    try {
      currencyModel = (await rootBundle.load('assets/models/currency.tflite'))
          .buffer
          .asUint8List();
      currencyLabels =
          await rootBundle.loadString('assets/models/currency_labels.txt');
    } catch (_) {
      currencyModel = null;
    }

    // Depth is optional too. Without it the app falls back to the apparent-size
    // heuristic for distance and loses unlabelled-obstacle detection, but
    // navigation still works.
    Uint8List? depthModel;
    try {
      depthModel = (await rootBundle.load('assets/models/midas.tflite'))
          .buffer
          .asUint8List();
    } catch (_) {
      depthModel = null;
    }

    return _Assets(
      settings: settings,
      yoloModel: yoloModel,
      yoloLabels: yoloLabels,
      currencyModel: currencyModel,
      currencyLabels: currencyLabels,
      depthModel: depthModel,
    );
  }

  @override
  Widget build(BuildContext context) {
    return FutureBuilder<_Assets>(
      future: _future,
      builder: (context, snapshot) {
        if (snapshot.hasError) {
          return _ErrorScreen(error: snapshot.error!);
        }
        if (!snapshot.hasData) {
          return const Scaffold(
            body: Center(child: CircularProgressIndicator()),
          );
        }

        final a = snapshot.data!;
        return HomePage(
          settings: a.settings,
          yoloModel: a.yoloModel,
          yoloLabels: a.yoloLabels,
          currencyModel: a.currencyModel,
          currencyLabels: a.currencyLabels,
          depthModel: a.depthModel,
        );
      },
    );
  }
}

class _Assets {
  final AppSettings settings;
  final Uint8List yoloModel;
  final String yoloLabels;
  final Uint8List? currencyModel;
  final String? currencyLabels;
  final Uint8List? depthModel;

  _Assets({
    required this.settings,
    required this.yoloModel,
    required this.yoloLabels,
    this.currencyModel,
    this.currencyLabels,
    this.depthModel,
  });
}

class _ErrorScreen extends StatelessWidget {
  final Object error;

  const _ErrorScreen({required this.error});

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: Padding(
        padding: const EdgeInsets.all(24),
        child: Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(Icons.error_outline, size: 48, color: Colors.redAccent),
              const SizedBox(height: 16),
              const Text(
                'Could not load the detection model',
                style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold),
                textAlign: TextAlign.center,
              ),
              const SizedBox(height: 8),
              Text(
                '$error',
                style: const TextStyle(fontSize: 12, color: Colors.white54),
                textAlign: TextAlign.center,
              ),
            ],
          ),
        ),
      ),
    );
  }
}
