import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:archive/archive_io.dart';
import 'package:path/path.dart' as p;

/// 图标包：一个压缩包，里面每张图片用分类名命名（如 `工资.png`）。
class IconPackException implements Exception {
  const IconPackException(this.message);
  final String message;

  @override
  String toString() => message;
}

const _types = {'.png', '.jpg', '.jpeg', '.webp'};
const _maxIcons = 200;
const _maxImageBytes = 20 * 1024 * 1024;

/// 分类名 → 图片原始内容。
Future<Map<String, Uint8List>> openIconPack(String path) async {
  final input = InputFileStream(path);
  try {
    final Archive archive;
    try {
      if (input.length < 4 || input.peekBytes(2).toUint8List().join(',') != '80,75') {
        throw const IconPackException('图标包要选 zip 压缩包，里面的图片用分类名命名');
      }
      archive = ZipDecoder().decodeStream(input);
    } on IconPackException {
      rethrow;
    } catch (_) {
      throw const IconPackException('压缩包打不开，可能没有下载完整');
    }
    final out = <String, Uint8List>{};
    for (final f in archive.files) {
      final file = p.posix.basename(f.name);
      if (!f.isFile || f.name.startsWith('__MACOSX') || file.startsWith('.')) continue;
      if (!_types.contains(p.extension(file).toLowerCase()) || f.size > _maxImageBytes) continue;
      final name = p.basenameWithoutExtension(file).trim();
      if (name.isEmpty || out.containsKey(name)) continue;
      if (out.length >= _maxIcons) throw const IconPackException('图标太多了，一次最多 $_maxIcons 个');
      try {
        final bytes = f.readBytes();
        if (bytes != null) out[name] = bytes;
      } catch (_) {
        throw const IconPackException('压缩包里的图片读不出来；有密码的话先解压，再重新打包');
      }
    }
    if (out.isEmpty) throw const IconPackException('压缩包里没有图片');
    return out;
  } finally {
    await input.close();
  }
}

/// 居中裁成 256×256 的 PNG，和自己上传的图标一样大。
Future<Uint8List> iconPackPng(Uint8List bytes) async {
  const side = 256;
  final buffer = await ui.ImmutableBuffer.fromUint8List(bytes);
  final codec = await ui.instantiateImageCodecWithSize(
    buffer,
    // 大图按短边缩着解码，省内存。
    getTargetSize: (w, h) {
      final scale = side / math.min(w, h);
      return scale >= 1
          ? ui.TargetImageSize(width: w, height: h)
          : ui.TargetImageSize(width: math.max(side, (w * scale).round()), height: math.max(side, (h * scale).round()));
    },
  );
  final image = (await codec.getNextFrame()).image;
  codec.dispose();
  final short = math.min(image.width, image.height).toDouble();
  final recorder = ui.PictureRecorder();
  ui.Canvas(recorder).drawImageRect(
    image,
    ui.Rect.fromCenter(center: ui.Offset(image.width / 2, image.height / 2), width: short, height: short),
    const ui.Rect.fromLTWH(0, 0, side + 0.0, side + 0.0),
    ui.Paint()..filterQuality = ui.FilterQuality.medium,
  );
  final picture = recorder.endRecording();
  final out = await picture.toImage(side, side);
  picture.dispose();
  image.dispose();
  final data = await out.toByteData(format: ui.ImageByteFormat.png);
  out.dispose();
  return data!.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes);
}
