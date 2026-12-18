import 'package:camera/camera.dart';

class CameraService {
  late CameraController controller;
  late List<CameraDescription> cameras;

  Future<void> init(Function(CameraImage image) onFrame) async {
    cameras = await availableCameras();

    controller = CameraController(
      cameras[0],
      ResolutionPreset.low,
      enableAudio: false,
    );

    await controller.initialize();

    controller.startImageStream((image) {
      onFrame(image);
    });
  }
}
