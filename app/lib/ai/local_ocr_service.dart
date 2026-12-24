import 'dart:io';

import 'package:flutter/services.dart';

/// 本地中文 OCR（Android ML Kit；复用已安装的 text-recognition-chinese）。
/// 其他平台或初始化失败时返回 null，调用方回退到服务端 OCR / 提示不可用。
class LocalOcrService {
  const LocalOcrService._();

  static const MethodChannel _channel = MethodChannel('cn.rexding.chengtuan/ocr');

  static Future<String?> recognizeText(String path) async {
    if (!Platform.isAndroid) return null;
    try {
      final text = await _channel.invokeMethod<String>('recognizeText', path);
      return text ?? '';
    } catch (_) {
      return null;
    }
  }
}
