import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// User-adjustable settings, persisted across launches.
///
/// The camera address matters most: an ESP32-CAM on DHCP gets a new IP on
/// most reconnects, and hard-coding it in source meant a rebuild every time.
class AppSettings extends ChangeNotifier {
  static const _kUrl = 'esp32_url';
  static const _kRate = 'speech_rate';
  static const _kLang = 'language';
  static const _kHaptics = 'haptics';
  static const _kCurrency = 'currency';
  static const _kOcr = 'ocr';
  static const _kVerbosity = 'verbosity';

  /// Typed as a bare host on purpose: StreamProbe works out the real stream
  /// endpoint, so neither this default nor the user has to know whether the
  /// board serves it on :81/stream, /mjpeg/1 or port 80 root.
  static const defaultUrl = 'http://10.58.69.134';

  /// Supported speech languages. Hindi is included because this is being
  /// built for Indian users and English-only assistive output excludes a
  /// large share of them.
  static const languages = {
    'en-US': 'English',
    'en-IN': 'English (India)',
    'hi-IN': 'हिन्दी (Hindi)',
  };

  SharedPreferences? _prefs;

  String _streamUrl = defaultUrl;
  double _speechRate = 0.52;
  String _language = 'en-IN';
  bool _haptics = true;
  bool _currencyEnabled = true;
  bool _ocrEnabled = true;

  /// 0 = only urgent hazards, 1 = balanced, 2 = describe everything.
  int _verbosity = 1;

  String get streamUrl => _streamUrl;
  double get speechRate => _speechRate;
  String get language => _language;
  bool get haptics => _haptics;
  bool get currencyEnabled => _currencyEnabled;
  bool get ocrEnabled => _ocrEnabled;
  int get verbosity => _verbosity;

  Future<void> load() async {
    _prefs = await SharedPreferences.getInstance();
    _streamUrl = _prefs?.getString(_kUrl) ?? defaultUrl;
    _speechRate = _prefs?.getDouble(_kRate) ?? 0.52;
    _language = _prefs?.getString(_kLang) ?? 'en-IN';
    _haptics = _prefs?.getBool(_kHaptics) ?? true;
    _currencyEnabled = _prefs?.getBool(_kCurrency) ?? true;
    _ocrEnabled = _prefs?.getBool(_kOcr) ?? true;
    _verbosity = _prefs?.getInt(_kVerbosity) ?? 1;
    notifyListeners();
  }

  Future<void> setStreamUrl(String value) async {
    var v = value.trim();
    if (v.isEmpty) return;
    if (!v.startsWith('http')) v = 'http://$v';

    // Store exactly what the user gave (only the scheme is filled in).
    // Working out the actual stream path is StreamProbe's job — guessing here
    // and persisting the guess meant a wrong guess became sticky.
    _streamUrl = v;
    await _prefs?.setString(_kUrl, v);
    notifyListeners();
  }

  Future<void> setSpeechRate(double value) async {
    _speechRate = value;
    await _prefs?.setDouble(_kRate, value);
    notifyListeners();
  }

  Future<void> setLanguage(String value) async {
    _language = value;
    await _prefs?.setString(_kLang, value);
    notifyListeners();
  }

  Future<void> setHaptics(bool value) async {
    _haptics = value;
    await _prefs?.setBool(_kHaptics, value);
    notifyListeners();
  }

  Future<void> setCurrencyEnabled(bool value) async {
    _currencyEnabled = value;
    await _prefs?.setBool(_kCurrency, value);
    notifyListeners();
  }

  Future<void> setOcrEnabled(bool value) async {
    _ocrEnabled = value;
    await _prefs?.setBool(_kOcr, value);
    notifyListeners();
  }

  Future<void> setVerbosity(int value) async {
    _verbosity = value;
    await _prefs?.setInt(_kVerbosity, value);
    notifyListeners();
  }
}
