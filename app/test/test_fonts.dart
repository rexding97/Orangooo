import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/services.dart' show FontLoader;

/// 测试默认字体把每个字画成方块，文字宽度和真机差很多，所以换成带中文的系统字体。
const _cjkFonts = [
  '/System/Library/Fonts/Supplemental/Arial Unicode.ttf', // macOS
  '/usr/share/fonts/truetype/wqy/wqy-microhei.ttc', // Debian / Ubuntu：fonts-wqy-microhei
];

Future<void> loadTestFonts() async {
  final cjk = _cjkFonts.map(File.new).where((f) => f.existsSync()).firstOrNull;
  if (cjk == null) {
    throw StateError('界面测试需要中文字体。Debian / Ubuntu 请运行：sudo apt-get install fonts-wqy-microhei');
  }
  await _load('Roboto', cjk);
  await _load(
    'MaterialIcons',
    File('${_flutterRoot()}/bin/cache/artifacts/material_fonts/MaterialIcons-Regular.otf'),
  );
}

Future<void> _load(String family, File file) async {
  final bytes = file.readAsBytesSync();
  await (FontLoader(family)..addFont(Future.value(ByteData.sublistView(bytes)))).load();
}

/// 没有 FLUTTER_ROOT 时，从测试程序自己的位置（`<flutter>/bin/cache/…`）往上找。
String _flutterRoot() =>
    Platform.environment['FLUTTER_ROOT'] ?? Platform.resolvedExecutable.split('/bin/cache/').first;
