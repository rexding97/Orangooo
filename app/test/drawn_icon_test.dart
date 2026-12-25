import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:chengtuan_ledger/core/icons/category_icon.dart';
import 'package:chengtuan_ledger/core/icons/drawn_icon.dart';
import 'package:chengtuan_ledger/core/theme/app_themes.dart';
import 'package:flutter_test/flutter_test.dart';

const _box =
    "<rect x='14' y='24' width='36' height='26' rx='6' fill='white'/>"
    "<path d='M25 24v-4a4 4 0 0 1 4-4h6a4 4 0 0 1 4 4v4' fill='none'/>"
    "<g transform='rotate(-10 32 37)'><rect x='29' y='30' width='6' height='14' rx='2' fill='c3' stroke='none'/></g>";

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  Matcher bad(String message) => throwsA(isA<FormatException>().having((e) => e.message, 'message', contains(message)));

  test('只留白名单里的图形和属性，其他的去掉或拒绝', () {
    expect(DrawnIcon.parse(_box, slot: 0).shapes, _box);
    // 多余的属性丢掉，图形照用。
    final cleaned = DrawnIcon.parse(
      '<circle cx="32" cy="32" r="10" fill="white" stroke="red" onclick="x" style="fill:url(#a)" href="http://a"/>',
      slot: 9,
    );
    expect(cleaned.shapes, "<circle cx='32' cy='32' r='10' fill='white'/>");
    expect(cleaned.slot, 3);
    expect(() => DrawnIcon.parse("<image href='http://a/b.png'/>", slot: 0), bad('image'));
    expect(() => DrawnIcon.parse('<script>1</script>', slot: 0), bad('script'));
    expect(() => DrawnIcon.parse("<circle r='1' fill='url(#x)'/>", slot: 0), bad('fill'));
    expect(() => DrawnIcon.parse("<path d='M0 0'", slot: 0), bad('完整'));
    expect(() => DrawnIcon.parse('', slot: 0), bad('没有图形'));
    expect(() => DrawnIcon.parse("<circle r='1'/>" * 41, slot: 0), bad('复杂'));
    expect(() => DrawnIcon.parse('${'<g>' * 7}${'</g>' * 7}', slot: 0), bad('复杂'));
  });

  test('存成 PNG 再读出来还是同一张；颜色跟着主题；普通图片读出来是空', () async {
    final icon = DrawnIcon.parse(_box, slot: 2);
    final png = await icon.toPng();
    expect(await DrawnIcon.parse(_box, slot: 2).toPng(), png, reason: '同一张图是同一个文件');
    final back = DrawnIcon.fromPng(png)!;
    expect((back.shapes, back.slot), (icon.shapes, 2));

    // 看不懂文字块的旧版本，当普通图片一样能显示。
    final image = (await (await ui.instantiateImageCodec(png)).getNextFrame()).image;
    expect((image.width, image.height), (256, 256));
    final pixels = (await image.toByteData())!;
    int alpha(int x, int y) => pixels.getUint8((y * 256 + x) * 4 + 3);
    expect(alpha(1, 1), 0, reason: '圆外面是透明的');
    expect(alpha(128, 128), 255);

    final light = applyThemeToSvg(icon.svg, appThemes.first.colors), dark = applyThemeToSvg(icon.svg, appThemes.last.colors);
    expect(light, isNot(dark));
    expect(light, isNot(contains('var(')));

    expect(DrawnIcon.fromPng(Uint8List.fromList(png.sublist(0, 33) + png.sublist(33 + 12 + 14 + 2 + _box.length))), isNull);
    expect(DrawnIcon.fromPng(Uint8List(10)), isNull);
    // 家人那边传来的内容也要过一遍白名单。
    final forged = latin1.encode(latin1.decode(png).replaceFirst("<rect x='14'", "<rexx x='14'"));
    expect(DrawnIcon.fromPng(forged), isNull);
  });

  test('还没同步到的图标先不记住，到了就认得', () async {
    final dir = Directory.systemTemp.createTempSync('chengtuan_drawn_');
    addTearDown(() => dir.deleteSync(recursive: true));
    final file = File('${dir.path}/a.png');
    expect(DrawnIcon.ofFile(file), isNull);
    file.writeAsBytesSync(await DrawnIcon.parse(_box, slot: 1).toPng());
    expect(DrawnIcon.ofFile(file)?.slot, 1);
  });
}
