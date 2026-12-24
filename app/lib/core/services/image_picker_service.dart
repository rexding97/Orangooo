import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:image_picker/image_picker.dart';

/// 选图能力抽象：正式环境用 image_picker，测试可以注入假实现。
abstract class ImagePickerService {
  Future<List<XFile>> pickMultiple({int? limit});
  Future<XFile?> pickFromCamera();
}

class DeviceImagePickerService implements ImagePickerService {
  DeviceImagePickerService([ImagePicker? picker]) : _picker = picker ?? ImagePicker();

  final ImagePicker _picker;

  @override
  Future<List<XFile>> pickMultiple({int? limit}) {
    return _picker.pickMultiImage(
      limit: limit,
      imageQuality: 92,
      maxWidth: 2560,
      maxHeight: 2560,
    );
  }

  @override
  Future<XFile?> pickFromCamera() {
    return _picker.pickImage(
      source: ImageSource.camera,
      imageQuality: 92,
      maxWidth: 2560,
      maxHeight: 2560,
    );
  }
}

final imagePickerServiceProvider = Provider<ImagePickerService>(
  (ref) => DeviceImagePickerService(),
);
