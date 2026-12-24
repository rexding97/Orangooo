import 'dart:typed_data';

import 'package:flutter_image_compress/flutter_image_compress.dart';

/// 存进账本的图片最大多少。
const maxStoredImageBytes = 2 * 1024 * 1024;

/// 压成 JPEG：两边都不小于 [side]（长截图的短边保住，字才看得清），不放大。
typedef JpegCompressor = Future<Uint8List> Function(Uint8List bytes, {required int side, required int quality});

Future<Uint8List> nativeJpeg(Uint8List bytes, {required int side, required int quality}) =>
    FlutterImageCompress.compressWithList(
      bytes,
      minWidth: side,
      minHeight: side,
      quality: quality,
      format: CompressFormat.jpeg,
    );

/// 超过 2MB 的图压到 2MB 以内：先只降质量，不够再一档档缩小，够小就停。
/// 压不了（格式不支持）时原样返回，宁可大一点也不丢图。
Future<Uint8List> fitStoredImage(Uint8List bytes, {JpegCompressor compress = nativeJpeg}) async {
  if (bytes.length <= maxStoredImageBytes) return bytes;
  var best = bytes;
  for (final (side, quality) in const [(10000, 88), (2400, 85), (1600, 85), (1280, 80), (1080, 72), (720, 65)]) {
    try {
      final out = await compress(bytes, side: side, quality: quality);
      if (out.isEmpty) continue;
      if (out.length < best.length) best = out;
      if (best.length <= maxStoredImageBytes) break;
    } catch (_) {
      return best;
    }
  }
  return best;
}
