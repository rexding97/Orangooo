import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:chengtuan_ledger/data/media/fit_image.dart';
import 'package:chengtuan_ledger/data/media/media_store.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const mb = 1024 * 1024;

  test('2MB 以内的不动；超过的一档档压，够小就停', () async {
    final sides = <int>[];
    Future<Uint8List> compress(Uint8List _, {required int side, required int quality}) async {
      sides.add(side);
      return Uint8List(side > 2000 ? 3 * mb : mb);
    }

    final small = Uint8List(2 * mb);
    expect(identical(await fitStoredImage(small, compress: compress), small), isTrue);
    expect(sides, isEmpty);
    expect((await fitStoredImage(Uint8List(8 * mb), compress: compress)).length, mb);
    expect(sides, [10000, 2400, 1600]);
  });

  test('压不了的图原样保留，不丢图', () async {
    final big = Uint8List(3 * mb);
    final out = await fitStoredImage(
      big,
      compress: (_, {required side, required quality}) => throw UnsupportedError('x'),
    );
    expect(identical(out, big), isTrue);
  });

  test('存进账本的是压过的图，同一张大图再选一次认得出来', () async {
    final dir = Directory.systemTemp.createTempSync('fit_');
    addTearDown(() => dir.deleteSync(recursive: true));
    final store = MediaStore(
      dir,
      compress: (bytes, {required side, required quality}) async => Uint8List.fromList([bytes.first, 1, 2]),
    );
    final file = File('${dir.path}/big.png')..writeAsBytesSync(Uint8List(3 * mb)..[0] = 7);
    final stored = await store.importFile(file);
    expect(stored.originalPath, endsWith('.jpg'));
    expect(await store.originalFile(stored.originalPath).length(), 3);
    expect(await store.storedSha256(file.path), stored.sha256);
  });
}
