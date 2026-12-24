import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_image_compress/flutter_image_compress.dart';
import 'package:path/path.dart' as p;

import 'ai_import_models.dart';

/// 计算压缩后的目标尺寸：长边不超过 [maxSide]，不放大。
({int width, int height}) aiTargetSize(
  int width,
  int height, {
  int maxSide = 2400,
}) {
  if (width <= 0 || height <= 0) return (width: width, height: height);
  final longest = math.max(width, height);
  if (longest <= maxSide) return (width: width, height: height);
  final scale = maxSide / longest;
  return (
    width: math.max(1, (width * scale).round()),
    height: math.max(1, (height * scale).round()),
  );
}

/// 读取本地图片并压缩成上传用的 JPEG（长边 ≤ 2400，质量 85）。
/// 解码或原生压缩不可用时退回原始字节，保证仍然可以上传。
Future<AiUploadImage> prepareAiUploadImage(
  String path, {
  required int index,
  int maxSide = 2400,
  int quality = 85,
}) async {
  final original = await File(path).readAsBytes();
  var bytes = original;
  int? width;
  int? height;
  try {
    final codec = await ui.instantiateImageCodec(original);
    final frame = await codec.getNextFrame();
    width = frame.image.width;
    height = frame.image.height;
    frame.image.dispose();
    codec.dispose();
  } catch (_) {
    width = null;
    height = null;
  }
  if (width != null && height != null && width > 0 && height > 0) {
    final target = aiTargetSize(width, height, maxSide: maxSide);
    try {
      final out = await FlutterImageCompress.compressWithList(
        original,
        minWidth: target.width,
        minHeight: target.height,
        quality: quality,
        format: CompressFormat.jpeg,
      );
      if (out.isNotEmpty) bytes = Uint8List.fromList(out);
    } catch (_) {
      // 测试环境没有原生压缩插件：保持原始字节。
    }
  }
  final base = p.basenameWithoutExtension(path).replaceAll(RegExp(r'[^\w\-]'), '_');
  final filename = '${index.toString().padLeft(2, '0')}_${base.isEmpty ? 'image' : base}.jpg';
  return AiUploadImage(filename: filename, bytes: bytes);
}
