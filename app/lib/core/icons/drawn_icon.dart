import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:archive/archive.dart' show getCrc32;
import 'package:flutter_svg/flutter_svg.dart';
import 'package:material_ui/material_ui.dart';
import 'package:xml/xml.dart';

import '../theme/app_colors.dart';
import '../theme/app_themes.dart';
import 'category_icon.dart';

/// 助手画的图标：垫一个彩色圆底，线条统一，颜色跟着主题变。
///
/// 存成 256×256 的 PNG，图形写在 PNG 自带的文字块里。看得懂的 App 按主题重新上色，
/// 旧版本照样当普通图片显示，同步和备份也不用另外处理。
///
/// 内容可能来自 AI 或家人的手机，读和写都只留白名单里的图形和属性。
class DrawnIcon {
  const DrawnIcon._(this.shapes, this.slot);

  /// 整理过的图形，颜色还是 white、main、c1 这样的名字。
  final String shapes;

  /// 圆底用第几个糖果色，0..3。
  final int slot;

  static const _colors = {
    'white': '#FFFDF8',
    'dark': '#4A3F3A',
    'main': 'var(--primary, #FF8A80)',
    'c1': 'var(--candy-1, #FFD98E)',
    'c2': 'var(--candy-2, #9EE6CF)',
    'c3': 'var(--candy-3, #9CCBFF)',
    'c4': 'var(--candy-4, #C9B6FF)',
    'none': 'none',
  };
  static const _numbers = {
    'circle': {'cx', 'cy', 'r'},
    'ellipse': {'cx', 'cy', 'rx', 'ry'},
    'rect': {'x', 'y', 'width', 'height', 'rx', 'ry'},
    'line': {'x1', 'y1', 'x2', 'y2'},
    'path': <String>{},
    'polygon': <String>{},
    'polyline': <String>{},
    'g': <String>{},
  };
  static final _number = RegExp(r'^-?\d{0,4}(\.\d{1,6})?$');
  static final _path = RegExp(r'^[MmLlHhVvCcSsQqTtAaZz0-9eE+\-.,\s]{1,1500}$');
  static final _points = RegExp(r'^[0-9+\-.,\s]{1,600}$');
  static final _transform = RegExp(r'^(\s*(translate|rotate|scale)\([-0-9.,\s]{1,40}\)){1,4}\s*$');

  /// 看不懂的图形抛 [FormatException]，说清哪里不对，好让 AI 重画。
  static DrawnIcon parse(String raw, {required int slot}) {
    if (raw.length > 5000) throw const FormatException('画得太复杂了，元素少一点');
    final XmlDocumentFragment root;
    try {
      root = XmlDocumentFragment.parse(raw);
    } on XmlException {
      throw const FormatException('draw 不是完整的 SVG 元素');
    }
    final out = StringBuffer();
    var count = 0;
    void walk(Iterable<XmlNode> nodes, int depth) {
      for (final e in nodes.whereType<XmlElement>()) {
        final tag = e.name.qualified;
        final numbers = _numbers[tag];
        if (numbers == null) throw FormatException('不能用 <$tag>');
        if (++count > 40 || depth > 4) throw const FormatException('画得太复杂了，元素少一点');
        out.write('<$tag');
        for (final a in e.attributes) {
          final name = a.name.qualified, v = a.value.trim();
          final ok = switch (name) {
            'd' => tag == 'path' && _path.hasMatch(v),
            'points' => tag.startsWith('poly') && _points.hasMatch(v),
            'transform' => _transform.hasMatch(v),
            'stroke-width' => (double.tryParse(v) ?? 99) <= 6,
            'fill' => _colors.containsKey(v) ? true : throw FormatException('fill 不能写「$v」，只能是 ${_colors.keys.join('、')}'),
            // 描边一律深色；不要描边才写。
            'stroke' => v == 'none',
            _ => numbers.contains(name) && v.isNotEmpty && _number.hasMatch(v),
          };
          if (ok) out.write(" $name='$v'");
        }
        if (tag == 'g') {
          out.write('>');
          walk(e.children, depth + 1);
          out.write('</g>');
        } else {
          out.write('/>');
        }
      }
    }

    walk(root.children, 0);
    if (count == 0) throw const FormatException('draw 里没有图形');
    return DrawnIcon._('$out', slot.clamp(0, 3));
  }

  /// 和内置图标同一种写法，交给 [applyThemeToSvg] 上色。
  String get svg {
    final body = shapes.replaceAllMapped(RegExp(r"fill='(\w+)'"), (m) => "fill='${_colors[m[1]] ?? 'none'}'");
    return '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 64 64" width="64" height="64">'
        '<circle cx="32" cy="32" r="30" fill="${_colors['c${slot + 1}']}"/>'
        '<g fill="none" stroke="var(--stroke, #4A3F3A)" stroke-width="2.5" stroke-linecap="round" stroke-linejoin="round">'
        '$body</g></svg>';
  }

  Widget widget(AppColors colors, {required double size}) => ClipOval(
    child: SvgPicture.string(applyThemeToSvg(svg, colors), width: size, height: size),
  );

  /// 给旧版本看的颜色固定用默认主题，同一张图在谁手机上存都是同一个文件。
  Future<Uint8List> toPng() async {
    const size = 256.0;
    final info = await vg.loadPicture(SvgStringLoader(applyThemeToSvg(svg, appThemes.first.colors)), null);
    final recorder = ui.PictureRecorder();
    final canvas = ui.Canvas(recorder)
      ..clipPath(ui.Path()..addOval(const ui.Rect.fromLTWH(6, 6, size - 12, size - 12)))
      ..scale(size / 64);
    canvas.drawPicture(info.picture);
    final picture = recorder.endRecording();
    final image = await picture.toImage(size.toInt(), size.toInt());
    final png = (await image.toByteData(format: ui.ImageByteFormat.png))!.buffer.asUint8List();
    image.dispose();
    picture.dispose();
    info.picture.dispose();
    // 文字块紧跟在 8 字节文件头和 25 字节的 IHDR 后面，读的时候不用读整张图。
    return Uint8List.fromList([...png.take(_after), ..._chunk('$_keyword\x00$slot;$shapes'), ...png.skip(_after)]);
  }

  static const _keyword = 'orangooo-icon';
  static const _after = 33;

  static List<int> _chunk(String text) {
    final body = [...ascii.encode('tEXt'), ...latin1.encode(text)];
    List<int> u32(int v) => [v >> 24 & 255, v >> 16 & 255, v >> 8 & 255, v & 255];
    return [...u32(body.length - 4), ...body, ...u32(getCrc32(body))];
  }

  /// 不是助手画的、或者内容不对，返回 null，照普通图片显示。
  static DrawnIcon? fromPng(Uint8List head) {
    if (head.length < _after + 8) return null;
    final length = ByteData.sublistView(head).getUint32(_after);
    final start = _after + 8;
    if (length > 6000 || head.length < start + length) return null;
    final text = latin1.decode(head.sublist(_after + 4, start + length));
    if (!text.startsWith('tEXt$_keyword\x00')) return null;
    final body = text.substring(5 + _keyword.length);
    final cut = body.indexOf(';');
    if (cut < 0) return null;
    try {
      return parse(body.substring(cut + 1), slot: int.tryParse(body.substring(0, cut)) ?? 0);
    } on FormatException {
      return null;
    }
  }

  static final Map<String, DrawnIcon?> _known = {};

  /// 文件名就是内容的摘要，读过一次就不会变。
  static DrawnIcon? ofFile(File file) {
    if (_known.containsKey(file.path)) return _known[file.path];
    try {
      final open = file.openSync();
      try {
        return _known[file.path] = fromPng(open.readSync(_after + 8 + 6000));
      } finally {
        open.closeSync();
      }
    } on FileSystemException {
      return null; // 还没同步到，下次再看
    }
  }
}
