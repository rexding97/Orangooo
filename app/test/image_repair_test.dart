// 打开大图时发现原图坏了：有完好的来源就换掉，没有就说清楚，坏文件原样留着。
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:chengtuan_ledger/core/theme/app_themes.dart';
import 'package:chengtuan_ledger/data/database/app_database.dart';
import 'package:chengtuan_ledger/data/database/tables.dart';
import 'package:chengtuan_ledger/data/ledgers/ledger_providers.dart';
import 'package:chengtuan_ledger/data/repositories/attachment_repository.dart';
import 'package:chengtuan_ledger/features/image_viewer/fullscreen_image_viewer.dart';
import 'package:chengtuan_ledger/p2p/p2p_contracts.dart';
import 'package:chengtuan_ledger/sync/sync_backend.dart';
import 'package:chengtuan_ledger/sync/sync_models.dart';
import 'package:chengtuan_ledger/sync/sync_providers.dart';
import 'package:chengtuan_ledger/sync/thumbnail_upgrader.dart';

import 'sync_test_helpers.dart';

const _server = 'http://fake.local';

Future<List<int>> _png(int width, int height) async {
  final recorder = ui.PictureRecorder();
  ui.Canvas(recorder).drawColor(const ui.Color(0xff3366cc), ui.BlendMode.src);
  final image = await recorder.endRecording().toImage(width, height);
  final data = await image.toByteData(format: ui.ImageByteFormat.png);
  image.dispose();
  return data!.buffer.asUint8List().toList();
}

class _P2p extends Fake implements P2pLedgerService {}

/// 直连账本取原图：[bytes] 为 null 表示没人给得了。
class _Devices extends Fake implements SyncBackend {
  List<int>? bytes;
  int calls = 0;

  @override
  Future<File?> fetchOriginal(String sha256, Directory into) async {
    calls++;
    if (bytes == null) return null;
    await into.create(recursive: true);
    return File('${into.path}/original-$sha256').writeAsBytes(bytes!);
  }
}

class _Fixture {
  _Fixture(this.backend, this.phone, this.good, this.attachment);

  final FakeSyncBackend backend;
  final TestDevice phone;
  final List<int> good;
  final Attachment attachment;

  File get original => phone.store.originalFile(attachment.originalPath);

  List<String> get leftovers => [
    for (final f in original.parent.listSync())
      if (f.path != original.path) f.path,
  ];
}

/// 一张 40×20 的原图；[local] 是手机上现在的内容。
Future<_Fixture> _fixture({bool login = true, List<int>? Function(List<int> good)? local}) async {
  final backend = FakeSyncBackend();
  final phone = await createTestDevice(backend, 'viewer');
  addTearDown(phone.dispose);
  if (login) await phone.service.login(serverUrl: _server, username: 'demo', password: 'demo-pass');
  final good = await _png(40, 20);
  final stored = await phone.store.importBytes(Uint8List.fromList(good), extension: '.png');
  final repo = AttachmentRepository(phone.db);
  await repo.addAttachment(
    ownerType: AttachmentOwnerType.bill,
    ownerId: 1,
    sha256: stored.sha256,
    originalPath: stored.originalPath,
    thumbPath: stored.thumbPath,
    kind: 'bill',
  );
  final attachment = (await repo.getAttachments(AttachmentOwnerType.bill, 1)).single;
  final file = phone.store.originalFile(stored.originalPath);
  final bytes = local?.call(good);
  if (bytes != null) await file.writeAsBytes(bytes);
  return _Fixture(backend, phone, good, attachment);
}

Future<void> _until(WidgetTester tester, bool Function() done) async {
  for (var i = 0; i < 200 && !done(); i++) {
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
    await tester.pump(const Duration(milliseconds: 20));
  }
  expect(done(), isTrue, reason: '等太久了');
}

Future<void> _open(WidgetTester tester, _Fixture f, {_Devices? devices, int count = 1}) async {
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        syncServiceProvider.overrideWithValue(f.phone.service),
        if (devices != null) ...[
          p2pLedgerServiceProvider.overrideWithValue(_P2p()),
          syncBackendProvider.overrideWithValue(devices),
        ],
      ],
      child: MaterialApp(
        theme: buildAppTheme(themeSpecById(defaultThemeId)),
        home: ImageViewerPage(
          images: [
            ViewerImage.attachment(f.attachment),
            for (var i = 1; i < count; i++) ViewerImage.file('${f.phone.dir.path}/other-$i.png'),
          ],
          mediaStore: f.phone.store,
        ),
      ),
    ),
  );
}

/// 屏幕上正画着的图有多宽；还没解码出来返回 null。
int? _shownWidth(WidgetTester tester) =>
    [for (final w in tester.widgetList<RawImage>(find.byType(RawImage))) ?w.image?.width].firstOrNull;

final _damaged = <String, List<int> Function(List<int>)>{
  '截断': (good) => good.sublist(0, 12),
  '等长损坏': (good) => [...good]..[good.length ~/ 2] ^= 1,
};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  for (final MapEntry(key: name, value: damage) in _damaged.entries) {
    testWidgets('原图$name：打开大图自动从服务器下回完好的', (tester) async {
      final f = (await tester.runAsync(() => _fixture(local: damage)))!;
      f.backend.blobs[f.attachment.sha256] = Uint8List.fromList(f.good);
      await _open(tester, f);
      await _until(tester, () => listEquals(f.original.readAsBytesSync(), f.good) && _shownWidth(tester) == 40);
      expect(find.text('点一下重试'), findsNothing);
      expect(find.textContaining('坏了'), findsNothing);
      expect(f.leftovers, isEmpty);
    });
  }

  testWidgets('换掉坏文件后，界面不再用缓存里的旧图', (tester) async {
    final other = (await tester.runAsync(() => _png(30, 30)))!;
    final f = (await tester.runAsync(() => _fixture(local: (_) => other)))!;
    // 服务器晚一点给，先看到坏文件解出来的图。
    await _open(tester, f);
    await _until(tester, () => find.textContaining('服务器上也没有完整的').evaluate().isNotEmpty);
    await _until(tester, () => _shownWidth(tester) == 30);
    f.backend.blobs[f.attachment.sha256] = Uint8List.fromList(f.good);
    await tester.tap(find.text('点一下重试'));
    await _until(tester, () => _shownWidth(tester) == 40);
    expect(find.textContaining('坏了'), findsNothing);
  });

  for (final wrong in [true, false]) {
    testWidgets('服务器${wrong ? '给的内容不对' : '上没有'}：坏文件原样留着，说清楚', (tester) async {
      final f = (await tester.runAsync(() => _fixture(local: _damaged['截断'])))!;
      if (wrong) f.backend.blobs[f.attachment.sha256] = Uint8List.fromList(f.good.sublist(0, 20));
      await _open(tester, f);
      await _until(tester, () => find.text('这张图片的文件坏了，服务器上也没有完整的').evaluate().isNotEmpty);
      expect(f.original.readAsBytesSync(), f.good.sublist(0, 12));
      expect(f.leftovers, isEmpty);
      // 原图解不开时退回缩略图，不是一块空白。
      await _until(tester, () => _shownWidth(tester) != null);
    });
  }

  testWidgets('手机上没有原图，下回来的内容不对就不写进去', (tester) async {
    final f = (await tester.runAsync(() => _fixture()))!;
    f.original.deleteSync();
    f.backend.blobs[f.attachment.sha256] = Uint8List.fromList(f.good.sublist(0, 20));
    await _open(tester, f);
    await _until(tester, () => find.text('点一下重试').evaluate().isNotEmpty);
    expect(f.original.existsSync(), isFalse);
  });

  testWidgets('没开同步：说明没有别的副本，不给重试', (tester) async {
    final f = (await tester.runAsync(() => _fixture(login: false, local: _damaged['截断'])))!;
    await _open(tester, f);
    await _until(tester, () => find.text('这张图片在手机上的文件坏了，没有别的副本').evaluate().isNotEmpty);
    expect(find.text('点一下重试'), findsNothing);
    expect(f.original.readAsBytesSync(), f.good.sublist(0, 12));
  });

  testWidgets('直连账本：对方给不了就留着坏文件，给得了就换掉', (tester) async {
    final f = (await tester.runAsync(() => _fixture(login: false, local: _damaged['截断'])))!;
    final devices = _Devices();
    await _open(tester, f, devices: devices);
    await _until(tester, () => find.text('点一下重试').evaluate().isNotEmpty);
    expect(find.textContaining('这张图片的文件坏了'), findsOneWidget);
    expect(f.original.readAsBytesSync(), f.good.sublist(0, 12));

    devices.bytes = f.good.sublist(0, 20);
    await tester.tap(find.text('点一下重试'));
    await _until(tester, () => devices.calls == 2 && find.text('点一下重试').evaluate().isNotEmpty);
    expect(f.original.readAsBytesSync(), f.good.sublist(0, 12));

    devices.bytes = f.good;
    await tester.tap(find.text('点一下重试'));
    await _until(tester, () => _shownWidth(tester) == 40 && find.textContaining('坏了').evaluate().isEmpty);
    expect(f.original.readAsBytesSync(), f.good);
    expect(f.leftovers, isEmpty);
  });

  test('看大图：超大图等比缩小再解码，普通截图和长截图不动', () {
    for (final (w, h) in [(1216, 2640), (1216, 5490), (1216, 12000)]) {
      final t = viewerDecodeSize(w, h);
      expect((t.width, t.height), (w, h));
    }
    for (final (w, h) in [(8192, 5758), (9000, 12000), (1216, 20000), (200, 40000)]) {
      final t = viewerDecodeSize(w, h);
      expect(t.width! * t.height!, lessThanOrEqualTo(16000000));
      expect(t.height, lessThanOrEqualTo(16384));
      expect(t.width! / t.height!, closeTo(w / h, w / h * 0.02));
    }
  });

  testWidgets('看大图：8192×5758 的图按缩小后的尺寸画', (tester) async {
    final f = (await tester.runAsync(() async => _fixture()))!;
    final big = (await tester.runAsync(() => _png(8192, 5758)))!;
    f.original.writeAsBytesSync(big);
    await _open(tester, f);
    await _until(tester, () => _shownWidth(tester) != null);
    expect(_shownWidth(tester), viewerDecodeSize(8192, 5758).width);
  });

  testWidgets('翻页来回不重复核对同一张', (tester) async {
    final f = (await tester.runAsync(() => _fixture()))!;
    f.backend.blobs[f.attachment.sha256] = Uint8List.fromList(f.good);
    await _open(tester, f, count: 3);
    await _until(tester, () => _shownWidth(tester) == 40);
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 200)));
    final controller = tester.widget<PageView>(find.byType(PageView)).controller!;
    controller.jumpToPage(2);
    await tester.pump();
    // 翻走以后才坏的，这次打开的页面里不再查。
    f.original.writeAsBytesSync(f.good.sublist(0, 12));
    controller.jumpToPage(0);
    await tester.pump();
    for (var i = 0; i < 5; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 40)));
      await tester.pump();
    }
    expect(f.backend.blobGetCalls, 0);
  });

  test('补好原图后，下一次同步撤掉「文件已损坏」', () async {
    final f = await _fixture(local: _damaged['等长损坏']);
    final bill = await addTestBill(f.phone, merchant: '橙子水果店', amountCents: 800, attachmentCount: 0);
    await AttachmentRepository(f.phone.db).addAttachment(
      ownerType: AttachmentOwnerType.bill,
      ownerId: bill,
      sha256: f.attachment.sha256,
      originalPath: f.attachment.originalPath,
      thumbPath: f.attachment.thumbPath,
      kind: 'bill',
    );
    await f.phone.service.syncNow();
    expect(f.phone.service.lastError, contains('已损坏'));
    await expectLater(f.phone.service.ensureOriginal(f.attachment), throwsA(isA<SyncException>()));
    expect(f.original.existsSync(), isTrue);
    // 另一台手机把完好的传上去了。
    f.backend.blobs[f.attachment.sha256] = Uint8List.fromList(f.good);
    await f.phone.service.ensureOriginal(f.attachment);
    expect('${sha256.convert(f.original.readAsBytesSync())}', f.attachment.sha256);
    await f.phone.service.syncNow();
    expect(f.phone.service.lastError, isNull);
  });

  test('原图坏了时不拿它重做缩略图', () async {
    final f = await _fixture(local: _damaged['截断']);
    final thumb = f.phone.store.thumbFile(f.attachment.thumbPath)..deleteSync();
    final result = await ThumbnailUpgrader(db: f.phone.db, mediaStore: f.phone.store).run();
    expect(result.regenerated, 0);
    expect(thumb.existsSync(), isFalse);
  });
}
