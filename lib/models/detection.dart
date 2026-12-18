/// A single object detection.
///
/// All geometry is normalised to the ORIGINAL camera frame in the range 0..1,
/// with letterbox padding already removed. That means [x]/[y]/[width]/[height]
/// can be multiplied straight by the on-screen size by the painter, and
/// [area] is directly comparable between frames of different resolutions.
class Detection {
  final String label;
  final int classId;
  final double confidence;

  /// Top-left corner, normalised 0..1.
  final double x;
  final double y;

  /// Extent, normalised 0..1.
  final double width;
  final double height;

  /// Optional extra state derived from the pixels inside the box — currently
  /// only the lit colour of a traffic light ('red', 'amber', 'green').
  final String? attribute;

  /// Relative nearness from the depth map, 0..1 with 1 nearest. Null when
  /// depth estimation is unavailable or did not run this frame.
  final double? nearness;

  /// Approximate distance in metres. Null unless the depth scale has been
  /// anchored against an object of known size — a null here must be spoken
  /// as "close", never as a guessed number.
  final double? metres;

  const Detection({
    required this.label,
    required this.classId,
    required this.confidence,
    required this.x,
    required this.y,
    required this.width,
    required this.height,
    this.attribute,
    this.nearness,
    this.metres,
  });

  Detection copyWith({
    String? attribute,
    double? nearness,
    double? metres,
  }) =>
      Detection(
        label: label,
        classId: classId,
        confidence: confidence,
        x: x,
        y: y,
        width: width,
        height: height,
        attribute: attribute ?? this.attribute,
        nearness: nearness ?? this.nearness,
        metres: metres ?? this.metres,
      );

  double get area => width * height;
  double get centerX => x + width / 2;
  double get centerY => y + height / 2;

  /// Which third of the frame the object sits in.
  ///
  /// The centre band is deliberately wide (0.38..0.62): for a person walking,
  /// "straight ahead" is what matters most and a narrow band makes the spoken
  /// direction flip back and forth on small camera movements.
  String get direction {
    final cx = centerX;
    if (cx < 0.38) return 'left';
    if (cx > 0.62) return 'right';
    return 'ahead';
  }

  /// Serialisation across the isolate boundary. Isolates can send plain maps
  /// cheaply, so detections cross as maps and are rehydrated on the far side.
  Map<String, dynamic> toMap() => {
        'label': label,
        'classId': classId,
        'confidence': confidence,
        'x': x,
        'y': y,
        'w': width,
        'h': height,
        'attribute': attribute,
        'nearness': nearness,
        'metres': metres,
      };

  factory Detection.fromMap(Map<String, dynamic> m) => Detection(
        label: m['label'] as String,
        classId: m['classId'] as int,
        confidence: m['confidence'] as double,
        x: m['x'] as double,
        y: m['y'] as double,
        width: m['w'] as double,
        height: m['h'] as double,
        attribute: m['attribute'] as String?,
        nearness: m['nearness'] as double?,
        metres: m['metres'] as double?,
      );

  @override
  String toString() =>
      '$label ${(confidence * 100).toStringAsFixed(0)}% @($x,$y ${width}x$height)';
}
