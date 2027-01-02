// 时光照片的本机识别：没有识别组件时一切照旧；有结果时换成贴纸，可以切回照片。
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:chengtuan_ledger/ai/photo_vision.dart';
import 'package:chengtuan_ledger/core/theme/app_themes.dart';
import 'package:chengtuan_ledger/core/theme/theme_controller.dart';
import 'package:chengtuan_ledger/data/database/app_database.dart';
import 'package:chengtuan_ledger/data/database/tables.dart';
import 'package:chengtuan_ledger/data/media/media_store.dart';
import 'package:chengtuan_ledger/data/providers.dart';
import 'package:chengtuan_ledger/features/time/journal_widgets.dart';
import 'package:chengtuan_ledger/features/time/photo_sticker.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

final _png = base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==');

Attachment _photo(String sha, {AttachmentOwnerType owner = AttachmentOwnerType.moment, int id = 1}) => Attachment(
  id: id, uuid: 'photo-$id', ownerType: owner, ownerId: 1, sha256: sha,
  originalPath: '$sha.png', thumbPath: '$sha.png', width: 100, height: 100, sortKey: 1, kind: 'moment',
  createdAt: DateTime(2026, 12, 30), updatedAt: DateTime(2026, 12, 30), rev: 1, deviceId: 'dev-a',
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  late Directory dir;
  late List<MethodCall> calls;
  String? version;
  late Object? Function(Map<Object?, Object?> args) answer;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('photo-vision');
    calls = [];
    version = '1';
    answer = (args) {
      File(args['mask']! as String).writeAsBytesSync(_png);
      File(args['sticker']! as String).writeAsBytesSync(_png);
      return {'group': '饮品', 'name': '咖啡', 'sticker': true};
    };
    messenger.setMockMethodCallHandler(PhotoVision.channel, (call) async {
      if (call.method == 'version') return version;
      calls.add(call);
      return answer(call.arguments as Map);
    });
    for (final sha in ['aa', 'bb']) {
      File(p.join(dir.path, '$sha.png')).writeAsBytesSync(_png);
    }
  });
  tearDown(() {
    messenger.setMockMethodCallHandler(PhotoVision.channel, null);
    dir.deleteSync(recursive: true);
  });

  File original(String sha) => File(p.join(dir.path, '$sha.png'));
  PhotoVision vision() => PhotoVision(cacheDir: () async => dir);

  test('同一张照片只看一次，重开以后直接读结果', () async {
    final v = vision();
    final both = await Future.wait([v.analyze(original('aa'), 'aa'), v.analyze(original('aa'), 'aa')]);
    expect(both.map((r) => r!.label), ['饮品 · 咖啡', '饮品 · 咖啡']);
    final again = await vision().cached('aa');
    expect(again!.sticker!.existsSync(), isTrue);
    await vision().analyze(original('aa'), 'aa');
    expect(calls, hasLength(1));
    expect(await v.cached('bb'), isNull);
  });

  test('没有识别组件、识别出错、图不在时都只是没有结果，出错的下次还能再看', () async {
    version = null;
    expect(await vision().analyze(original('aa'), 'aa'), isNull);
    expect(calls, isEmpty);

    version = '1';
    final v = vision();
    final works = answer;
    answer = (_) => throw PlatformException(code: 'vision_failed');
    expect(await v.analyze(original('aa'), 'aa'), isNull);
    expect(await v.analyze(original('没有'), 'cc'), isNull);
    answer = works;
    expect((await v.analyze(original('aa'), 'aa'))!.group, '饮品');
  });

  test('换了识别组件就不用旧结果；贴纸被系统清掉会重新看', () async {
    final first = (await vision().analyze(original('aa'), 'aa'))!.sticker!;
    first.deleteSync();
    expect(await vision().cached('aa'), isNull);
    expect((await vision().analyze(original('aa'), 'aa'))!.sticker!.existsSync(), isTrue);

    version = '2';
    expect(await vision().cached('aa'), isNull);
    expect(first.existsSync(), isFalse);
  });

  test('没把握的说法', () {
    expect(const PhotoInsight().label, '未分类');
    expect(const PhotoInsight(group: '餐食').label, '餐食');
  });

  Future<ProviderContainer> pump(WidgetTester tester, Widget child) async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    final container = ProviderContainer(overrides: [
      sharedPreferencesProvider.overrideWithValue(prefs),
      mediaStoreProvider.overrideWithValue(MediaStore(dir)),
      photoVisionProvider.overrideWithValue(vision()),
    ]);
    addTearDown(container.dispose);
    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: MaterialApp(theme: buildAppTheme(themeSpecById(defaultThemeId)), home: Scaffold(body: Center(child: child))),
    ));
    return container;
  }

  // 读写文件要在真实的时间里等，每一步接着做什么又要靠 pump 推进，所以来回交替。
  // 机器忙时固定轮数不够，有 [until] 就等到它出现。
  Future<void> settle(WidgetTester tester, {Finder? until}) async {
    for (var i = 0; i < 30 || (until != null && until.evaluate().isEmpty && i < 2000); i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 5)));
      await tester.pump();
    }
  }

  testWidgets('时光里先显示照片，看完换成贴纸，选「照片」又换回来', (tester) async {
    final a = _photo('aa');
    final container = await pump(tester, Column(mainAxisSize: MainAxisSize.min, children: [
      PhotoPile(images: [a, _photo('bb', id: 2)], tapeColor: Colors.orange, width: 120),
      const SizedBox(key: ValueKey('bar')),
    ]));
    await settle(tester);
    expect(find.byType(PhotoSticker), findsNothing);
    expect(find.byType(WashiTape), findsOneWidget);
    expect(calls, isEmpty, reason: '列表滚动不触发识别');
    final size = tester.getSize(find.byType(PhotoPile));

    unawaited(container.read(photoVisionProvider).analyze(original('aa'), 'aa'));
    await settle(tester, until: find.byType(PhotoSticker));
    expect(find.byType(PhotoSticker), findsOneWidget);
    expect(find.byType(WashiTape), findsNothing);
    expect(find.text('2 张'), findsOneWidget);
    expect(tester.getSize(find.byType(PhotoPile)), size);

    container.read(keepPhotoProvider.notifier).set('aa', keep: true);
    await tester.pump();
    expect(find.byType(PhotoSticker), findsNothing);
    expect(container.read(sharedPreferencesProvider).getStringList('photo_vision_keep_photo'), ['aa']);
  });

  testWidgets('账单图片的大图不识别', (tester) async {
    await pump(tester, PhotoInsightBar(attachment: _photo('bb', owner: AttachmentOwnerType.bill)));
    await settle(tester);
    expect(calls, isEmpty);
  });

  testWidgets('打开时光照片的大图才识别，底下说是什么并能切换', (tester) async {
    final container = await pump(tester, PhotoInsightBar(attachment: _photo('aa')));
    await settle(tester, until: find.text('饮品 · 咖啡'));
    expect(calls, hasLength(1));
    expect(find.text('饮品 · 咖啡'), findsOneWidget);
    await tester.tap(find.text('照片'));
    await tester.pump();
    expect(container.read(keepPhotoProvider), {'aa'});
    await tester.tap(find.text('贴纸'));
    await tester.pump();
    expect(container.read(keepPhotoProvider), isEmpty);
  });
}
