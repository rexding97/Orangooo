import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:archive/archive.dart';
import 'package:chengtuan_ledger/core/icons/icon_pack.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late Directory dir;
  setUp(() => dir = Directory.systemTemp.createTempSync('icon_pack'));
  tearDown(() => dir.deleteSync(recursive: true));

  Future<Map<String, Uint8List>> open(List<int> bytes) {
    final f = File('${dir.path}/a.zip')..writeAsBytesSync(bytes);
    return openIconPack(f.path);
  }

  test('按图片名取图标，跳过别的文件', () async {
    final a = Archive()
      ..addFile(ArchiveFile.bytes('图标/工资.png', [1, 2]))
      ..addFile(ArchiveFile.bytes('礼金人情.JPG', [3]))
      ..addFile(ArchiveFile.bytes('__MACOSX/图标/._工资.png', [9]))
      ..addFile(ArchiveFile.string('说明.txt', 'x'));
    expect(await open(ZipEncoder().encode(a)), {'工资': [1, 2], '礼金人情': [3]});
  });

  test('不是压缩包、没有图片都说清楚', () async {
    Matcher fails(String text) => throwsA(isA<IconPackException>().having((e) => e.message, 'message', contains(text)));
    await expectLater(open([0xff, 0xd8, 0xff, 0xe0]), fails('zip'));
    await expectLater(open([]), fails('zip'));
    await expectLater(open(ZipEncoder().encode(Archive()..addFile(ArchiveFile.string('a.txt', 'x')))), fails('没有图片'));
  });

  testWidgets('统一成 256×256', (tester) async {
    await tester.runAsync(() async {
      final png = await iconPackPng(File('assets/demo/demo_1.png').readAsBytesSync());
      final image = (await (await ui.instantiateImageCodec(png)).getNextFrame()).image;
      expect([image.width, image.height], [256, 256]);
    });
  });
}
