import 'dart:io';

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter/services.dart';

/// 截图上的一行字，和它在原图里的位置（像素）。
class OcrRow {
  const OcrRow(this.text, this.box);

  final String text;
  final Rect box;
}

/// 本机中文认字（Android，PP-OCRv6，图片不出手机）。
/// 其他平台返回 null，调用方回退到服务端认字 / 提示不可用。
/// 认字出错抛 [PlatformException]，不能当成图里没字。
class LocalOcrService {
  const LocalOcrService._();

  static const MethodChannel _channel = MethodChannel('cn.rexding.chengtuan/ocr');

  /// 测试里在电脑上走手机那条路。
  @visibleForTesting
  static bool debugAvailable = false;

  /// 从上到下一行一个；第 n 个就是发给 AI 时的第 n 行。
  static Future<List<OcrRow>?> recognize(String path) async {
    if (!Platform.isAndroid && !debugAvailable) return null;
    try {
      return parseRows(await _channel.invokeListMethod<Object?>('recognizeText', path));
    } on MissingPluginException {
      return null;
    }
  }

  /// 图坏了或格式不认识，再试也一样。
  static const unreadable = 'ocr_unreadable';

  /// 出错原因（[PlatformException.code]）说给用户听，接在「第 n 张」后面。
  static String reason(String code) => switch (code) {
    'ocr_memory' => '图太大，手机内存不够',
    unreadable => '打不开',
    _ => '认字出错了',
  };

  static List<OcrRow> parseRows(List<Object?>? raw) => [
    for (final r in raw ?? const [])
      if (r case {
        'text': final String text,
        'box': [final int l, final int t, final int r, final int b],
      })
        // 文字里混进换行或空行会让行号错位。
        if (text.replaceAll('\n', ' ').trim() case final line when line.isNotEmpty)
          OcrRow(line, Rect.fromLTRB(l.toDouble(), t.toDouble(), r.toDouble(), b.toDouble())),
  ];
}
