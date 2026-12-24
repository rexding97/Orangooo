import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_image_compress/flutter_image_compress.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

/// 选账单文件。系统把文件复制到 App 缓存里，用完删掉。
class ImportFilePicker {
  const ImportFilePicker();

  static const MethodChannel _channel = MethodChannel('cn.rexding.chengtuan/file_picker');

  /// 没选返回 null。
  Future<({String name, String path})?> pick() async {
    if (!Platform.isAndroid) return null;
    final r = await _channel.invokeMethod<Map<Object?, Object?>>('pickImportFile');
    final path = '${r?['path'] ?? ''}';
    return path.isEmpty ? null : (name: '${r!['name']}', path: path);
  }

  /// 微信、支付宝的部分文件是 GBK 编码，用系统自带的转换。
  Future<String?> decodeLegacyText(Uint8List bytes) async {
    if (!Platform.isAndroid) return null;
    return _channel.invokeMethod<String>('decodeLegacyText', bytes);
  }

  /// 大于 1MB 的图片压到短边 1600，看得清又不占地方。
  Future<Uint8List> shrinkImage(Uint8List bytes) async {
    if (bytes.length <= 1024 * 1024 || !Platform.isAndroid) return bytes;
    final out = await FlutterImageCompress.compressWithList(
      bytes,
      minWidth: 1600,
      minHeight: 1600,
      quality: 85,
    );
    return out.isEmpty || out.length >= bytes.length ? bytes : out;
  }
}

final importFilePickerProvider = Provider<ImportFilePicker>((ref) => const ImportFilePicker());
