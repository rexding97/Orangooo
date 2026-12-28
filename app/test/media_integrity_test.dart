// 图片文件坏了要能认出来，有完好的来源就换掉。
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:chengtuan_ledger/data/media/media_store.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tmp;
  late MediaStore store;
  final image = File('assets/demo/demo_1.png').readAsBytesSync();

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('media_integrity_');
    store = MediaStore(tmp);
  });
  tearDown(() => tmp.deleteSync(recursive: true));

  String digest(File f) => sha256.convert(f.readAsBytesSync()).toString();
  List<String> leftovers() => [
    for (final f in tmp.listSync(recursive: true))
      if (f.path.endsWith('.tmp')) f.path,
  ];

  test('重启后空文件、截断的缩略图需要补图，重新导入后恢复', () async {
    final saved = await store.importBytes(image, extension: '.png');
    final path = saved.thumbPath;
    final file = store.thumbFile(path);
    final good = file.readAsBytesSync();
    for (final length in [0, 12, good.length - 1]) {
      file.writeAsBytesSync(good.sublist(0, length));
      final after = MediaStore(tmp);
      expect(await after.missingThumbs([path]), {path}, reason: '剩余 $length 字节');
      await after.importBytes(image, extension: '.png');
      expect(await after.missingThumbs([path]), isEmpty);
      expect(digest(after.originalFile(saved.originalPath)), saved.sha256);
    }
  });

  test('大于文件头探测范围的 JPEG 从尾部核对结束标记', () async {
    await store.ensureDirectories();
    const path = 'media/thumbs/long.jpg';
    final file = store.thumbFile(path);
    // 仅构造 SOF 尺寸段和 EOI 标记，模拟大缩略图的首尾读取。
    final header = [0xff, 0xd8, 0xff, 0xc0, 0, 11, 8, 3, 32, 2, 208, 1, 1, 17, 0];
    final body = [...header, ...List.filled(65536, 0)];
    await file.writeAsBytes([...body, 0xff, 0xd9]);
    expect(await store.isThumbOutdated(file), isFalse);
    await file.writeAsBytes([...body, 0xff]);
    expect(await MediaStore(tmp).missingThumbs([path]), {path});
  });

  test('同步重新检查曾经核对过的缩略图，消失后恢复旧规格仍需补图', () async {
    await store.ensureDirectories();
    const path = 'media/thumbs/test.jpg';
    final file = store.thumbFile(path);
    // 虚构的 720 和 256 像素 PNG 首尾标记。
    List<int> header(int width) => [137, 80, 78, 71, ...List.filled(12, 0), 0, 0, width >> 8, width & 255, 0, 0, 1, 0,
      0x49, 0x45, 0x4E, 0x44, 0xAE, 0x42, 0x60, 0x82];
    file.writeAsBytesSync(header(720));
    expect(await store.missingThumbs([path]), isEmpty);
    file.deleteSync();
    expect(await store.missingThumbs([path, path]), {path});
    file.writeAsBytesSync(header(256));
    expect(await store.missingThumbs([path]), {path});
    file.writeAsBytesSync(header(720));
    expect(await store.missingThumbs([path]), isEmpty);
    // 大批次走目录枚举，非标准路径仍逐个查。
    final legacy = File('${tmp.path}/legacy.jpg')..writeAsBytesSync(header(720));
    final others = List.generate(32, (i) => 'media/thumbs/missing$i.jpg');
    expect(await store.missingThumbs([...others, 'legacy.jpg', path]), others.toSet());
    legacy.deleteSync();
    file.deleteSync();
    expect(await store.missingThumbs([...others, 'legacy.jpg', path]), {...others, 'legacy.jpg', path});
  });

  for (final sameLength in [false, true]) {
    test('原图、缩略图、图标坏了，再导入一次就换掉（等长=$sameLength）', () async {
      final stored = await store.importBytes(image, extension: '.png');
      final icon = await store.saveIconPng(image);
      final original = store.originalFile(stored.originalPath);
      for (final file in [original, store.iconFile(icon)]) {
        final bytes = file.readAsBytesSync();
        bytes[bytes.length ~/ 2] ^= 1;
        file.writeAsBytesSync(sameLength ? bytes : bytes.sublist(0, 12));
      }
      final thumb = store.thumbFile(stored.thumbPath);
      final good = thumb.readAsBytesSync();
      // 缩略图没有摘要，只认得出空的、没头的和截断的。
      thumb.writeAsBytesSync(sameLength ? List.filled(good.length, 0) : good.sublist(0, good.length - 1));

      await store.importBytes(image, extension: '.png');
      await store.saveIconPng(image);
      expect(digest(original), stored.sha256);
      expect(digest(store.iconFile(icon)), sha256.convert(image).toString());
      expect(thumb.readAsBytesSync(), good);
      expect(leftovers(), isEmpty);
    });
  }

  test('同一张图同时导入几次，不会互相写坏', () async {
    final all = await Future.wait([for (var i = 0; i < 6; i++) store.importBytes(image, extension: '.png')]);
    expect({for (final s in all) s.sha256}, hasLength(1));
    expect(digest(store.originalFile(all.first.originalPath)), all.first.sha256);
    expect(store.thumbFile(all.first.thumbPath).lengthSync(), greaterThan(0));
    expect(leftovers(), isEmpty);
  });
}
