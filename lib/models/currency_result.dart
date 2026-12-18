/// Result of one currency classification pass.
class CurrencyResult {
  /// Denomination in rupees, or null when no note was confidently seen.
  final int? denomination;

  final double confidence;

  /// Gap between the top and second class. A confident classifier on a real
  /// note shows a wide margin; an ambiguous frame shows a narrow one.
  final double margin;

  const CurrencyResult({
    this.denomination,
    required this.confidence,
    required this.margin,
  });

  static const none = CurrencyResult(confidence: 0, margin: 0);

  bool get hasNote => denomination != null;

  Map<String, dynamic> toMap() => {
        'denomination': denomination,
        'confidence': confidence,
        'margin': margin,
      };

  factory CurrencyResult.fromMap(Map<String, dynamic> m) => CurrencyResult(
        denomination: m['denomination'] as int?,
        confidence: m['confidence'] as double,
        margin: m['margin'] as double,
      );
}
