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
