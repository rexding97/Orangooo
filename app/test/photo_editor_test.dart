// 时光照片的编辑：裁剪调色的结果、涂抹蒙版、贴纸的保存，以及保存前先看一眼。
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:chengtuan_ledger/ai/photo_vision.dart';
import 'package:chengtuan_ledger/core/services/image_picker_service.dart';
import 'package:chengtuan_ledger/core/theme/app_themes.dart';
import 'package:chengtuan_ledger/core/theme/theme_controller.dart';
import 'package:chengtuan_ledger/data/database/app_database.dart';
import 'package:chengtuan_ledger/data/media/media_store.dart';
import 'package:chengtuan_ledger/data/providers.dart';
import 'package:chengtuan_ledger/data/seed/seed_data.dart';
import 'package:chengtuan_ledger/features/time/mask_canvas.dart';
import 'package:chengtuan_ledger/features/time/moment_editor.dart';
import 'package:chengtuan_ledger/features/time/photo_adjust.dart';
import 'package:chengtuan_ledger/features/time/photo_editor_page.dart';
import 'package:chengtuan_ledger/features/time/photo_sticker.dart';
import 'package:chengtuan_ledger/features/time/sticker_store.dart';
import 'package:drift/native.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image_picker/image_picker.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

/// 40×20：左半红，右半蓝。
Future<ui.Image> _halves({Color left = const Color(0xffff0000), Color right = const Color(0xff0000ff)}) {
  final recorder = ui.PictureRecorder();
  Canvas(recorder)
    ..drawRect(const Rect.fromLTWH(0, 0, 20, 20), Paint()..color = left)
    ..drawRect(const Rect.fromLTWH(20, 0, 20, 20), Paint()..color = right);
  return recorder.endRecording().toImage(40, 20);
}

Future<Color Function(int x, int y)> _reader(ui.Image image) async {
  final data = (await image.toByteData(format: ui.ImageByteFormat.rawStraightRgba))!;
  return (x, y) {
    final i = (y * image.width + x) * 4;
    return Color.fromARGB(data.getUint8(i + 3), data.getUint8(i), data.getUint8(i + 1), data.getUint8(i + 2));
  };
}

class _Picker extends Fake implements ImagePickerService {
  _Picker(this.paths);
  final List<String> paths;
  @override
  Future<List<XFile>> pickMultiple({int? limit}) async => [for (final path in paths) XFile(path)];
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  const red = Color(0xffff0000), blue = Color(0xff0000ff);

  late Directory dir;
  late Uint8List photo;
  late Uint8List mask;
  late List<MethodCall> calls;
  Completer<void>? hold;
  var hasSticker = true;

  List<MethodCall> of(String method) => [for (final c in calls) if (c.method == method) c];

  setUp(() async {
    dir = Directory.systemTemp.createTempSync('photo-editor');
    photo = await encodePng(await _halves());
    mask = await encodePng(await _halves(left: Colors.white, right: const Color(0x00ffffff)));
    File(p.join(dir.path, 'photo.png')).writeAsBytesSync(photo);
    File(p.join(dir.path, 'mask.png')).writeAsBytesSync(mask);
    calls = [];
    hold = null;
    hasSticker = true;
    messenger.setMockMethodCallHandler(PhotoVision.channel, (call) async {
      if (call.method == 'version') return '1';
      calls.add(call);
      final args = call.arguments as Map;
      if (call.method == 'analyze') {
        await hold?.future;
        if (hasSticker) {
          File(args['mask'] as String).writeAsBytesSync(mask);
          File(args['sticker'] as String).writeAsBytesSync(photo);
        }
        return {'group': '饮品', 'name': '咖啡', 'sticker': hasSticker};
      }
      File(args[call.method == 'cutout' ? 'mask' : 'sticker'] as String).writeAsBytesSync(mask);
      return true;
    });
  });
  tearDown(() {
    messenger.setMockMethodCallHandler(PhotoVision.channel, null);
    dir.deleteSync(recursive: true);
  });

  group('裁剪和调色', () {
    test('右转以后左边的颜色到上面，翻过来到右边，裁剪只留框里的', () async {
      final image = await _halves();
      final turned = await const PhotoAdjust(turns: 1).apply(image);
      expect((turned.width, turned.height), (20, 40));
      var at = await _reader(turned);
      expect((at(10, 5), at(10, 35)), (red, blue));

      final flipped = await const PhotoAdjust(flipped: true).apply(image);
      at = await _reader(flipped);
      expect((at(5, 10), at(35, 10)), (blue, red));

      final cropped = await const PhotoAdjust(crop: Rect.fromLTWH(0.5, 0, 0.5, 0.5)).apply(image);
      expect((cropped.width, cropped.height), (20, 10));
      at = await _reader(cropped);
      expect((at(1, 5), at(18, 5)), (blue, blue));

      // 先转再翻再裁：裁的是看到的那张。
      final all = await const PhotoAdjust(turns: 1, flipped: true, crop: Rect.fromLTWH(0, 0.5, 1, 0.5)).apply(image);
      expect((all.width, all.height), (20, 20));
      at = await _reader(all);
      expect(at(10, 10), blue);
    });

    test('调色：去掉鲜艳变灰；蒙版跟着裁但不调色', () async {
      const grey = PhotoAdjust(saturation: -1, brightness: 0.5);
      final at = await _reader(await grey.apply(await _halves()));
      final c = at(5, 10);
      expect(c.r, closeTo(c.g, 0.01));
      expect(c.g, closeTo(c.b, 0.01));
      final plain = await _reader(await grey.apply(await _halves(), recolor: false));
      expect(plain(5, 10), red);
    });

    test('固定比例的裁剪框居中、最大', () {
      expect(CropFrame.largest(1, const Size(40, 20)), const Rect.fromLTWH(0.25, 0, 0.5, 1));
      expect(CropFrame.largest(1, const Size(20, 40)), const Rect.fromLTWH(0, 0.25, 1, 0.5));
      expect(CropFrame.largest(null, const Size(20, 40)), PhotoAdjust.full);
    });
  });

  test('涂抹：擦掉变透明，补回变回来，按先后算', () async {
    final base = await _halves(left: Colors.white, right: const Color(0x00ffffff));
    MaskStroke dot(double x, {required bool erase}) => MaskStroke(erase: erase, width: 6, start: Offset(x, 10));
    final at = await _reader(await bakeMask(base, [dot(8, erase: true), dot(30, erase: false)]));
    expect((at(8, 10).a, at(16, 10).a, at(30, 10).a, at(38, 10).a), (0, 1, 1, 0));
    final back = await _reader(await bakeMask(base, [dot(8, erase: true), dot(8, erase: false)]));
    expect(back(8, 10).a, 1);
  });

  group('改过的贴纸', () {
    EditedSticker edited({double edge = 0.03}) => EditedSticker(
      mask: File(p.join(dir.path, 'mask.png')), sticker: File(p.join(dir.path, 'photo.png')),
      style: StickerStyle(edge: edge, color: 0xFFFFD9DE, shadow: false));

    test('重开还在；再改一次换新文件名，旧的清掉；不放在会被交接打包的目录里', () async {
      final store = StickerStore(MediaStore(dir));
      expect(await store.read('aa'), isNull);
      await store.save('aa', edited());
      final first = (await StickerStore(MediaStore(dir)).read('aa'))!;
      expect(first.style, edited().style);
      expect(first.sticker.readAsBytesSync(), photo);

      await store.save('aa', edited(edge: 0));
      final second = (await store.read('aa'))!;
      expect(second.style.edge, 0);
      expect(second.sticker.path, isNot(first.sticker.path));
      expect(first.sticker.existsSync() || first.mask.existsSync(), isFalse);
      expect(p.isWithin(p.join(dir.path, 'media'), second.sticker.path), isFalse);
    });

    test('记录坏了或图没了就当没改过', () async {
      final store = StickerStore(MediaStore(dir));
      await store.save('aa', edited());
      (await store.read('aa'))!.sticker.deleteSync();
      expect(await store.read('aa'), isNull);
      File(p.join(dir.path, 'stickers', 'aa.json')).writeAsStringSync('{');
      expect(await store.read('aa'), isNull);
    });
  });

  Future<void> settle(WidgetTester tester, {int times = 40, int draws = 0, Finder? until}) async {
    // 机器忙的时候固定等几轮不够：还在转圈、保存，贴纸没重画够 [draws] 次，
    // 或 [until] 还没出现，就接着等。
    // 故意卡住识别的那几步除外。
    bool busy() => of('draw').length < draws || (until != null && until.evaluate().isEmpty) || (hold == null || hold!.isCompleted) &&
        (find.byType(CircularProgressIndicator).evaluate().isNotEmpty || find.text('正在保存…').evaluate().isNotEmpty);
    for (var i = 0, quiet = 0; (i < times || quiet < 10) && i < 2000; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 5)));
      await tester.pump(const Duration(milliseconds: 30));
      quiet = busy() ? 0 : quiet + 1;
    }
  }

  Future<ProviderContainer> pump(WidgetTester tester, Widget Function() page, {AppDatabase? db}) async {
    tester.view.physicalSize = const Size(1080, 2340);
    tester.view.devicePixelRatio = 3;
    addTearDown(tester.view.reset);
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    final container = ProviderContainer(overrides: [
      sharedPreferencesProvider.overrideWithValue(prefs),
      mediaStoreProvider.overrideWithValue(MediaStore(
        dir, compress: (bytes, {required side, required quality}) async => bytes)),
      if (db != null) appDatabaseProvider.overrideWithValue(db),
      imagePickerServiceProvider.overrideWithValue(_Picker([p.join(dir.path, 'photo.png')])),
      photoVisionProvider.overrideWith((ref) =>
          PhotoVision(cacheDir: () async => dir, style: () => ref.read(stickerStyleProvider))),
    ]);
    addTearDown(container.dispose);
    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: MaterialApp(
        theme: buildAppTheme(themeSpecById(defaultThemeId)),
        home: Builder(builder: (context) => Scaffold(body: Center(child: TextButton(
          onPressed: () async => result = await Navigator.push<Object?>(
              context, MaterialPageRoute(builder: (_) => page())),
          child: const Text('打开'),
        )))),
      ),
    ));
    await tester.tap(find.text('打开'));
    await settle(tester);
    return container;
  }

  PhotoEditorPage page({bool sticker = true, bool stickers = true}) => PhotoEditorPage(
    photo: File(p.join(dir.path, 'photo.png')),
    workDir: dir,
    asPhoto: false,
    style: const StickerStyle(),
    stickers: stickers,
    mask: sticker ? File(p.join(dir.path, 'mask.png')) : null,
    sticker: sticker ? File(p.join(dir.path, 'photo.png')) : null,
  );

  setUp(() => result = null);

  testWidgets('涂一笔就重画贴纸，能撤销；换粗细和颜色；完成才交回去', (tester) async {
    await pump(tester, page);
    final canvas = find.byKey(const ValueKey('mask-canvas'));
    await tester.timedDragFrom(tester.getCenter(canvas) - const Offset(80, 0), const Offset(20, 0), const Duration(milliseconds: 100));
    await settle(tester, draws: 1);
    expect(of('draw'), hasLength(1));
    final painted = (of('draw').single.arguments as Map)['mask'] as String;
    expect(painted, isNot(p.join(dir.path, 'mask.png')), reason: '用涂过的蒙版画');

    await tester.tap(find.byKey(const ValueKey('mask-undo')));
    await settle(tester, draws: 2);
    expect(of('draw'), hasLength(2));
    expect(tester.widget<IconButton>(find.byKey(const ValueKey('mask-undo'))).onPressed, isNull);

    await tester.tap(find.byKey(const ValueKey('photo-tab-border')));
    await settle(tester);
    final slider = tester.widget<Slider>(find.byKey(const ValueKey('sticker-edge')));
    slider.onChanged!(0.04);
    slider.onChangeEnd!(0.04);
    await settle(tester, draws: 3);
    await tester.tap(find.byKey(const ValueKey('sticker-color-2')));
    await settle(tester, draws: 4);
    final last = of('draw').last.arguments as Map;
    expect((last['edge'], last['color'], last['shadow']), (0.04, 0xFFFFD9DE, true));

    await tester.tap(find.byKey(const ValueKey('photo-done')));
    await settle(tester);
    final edited = result! as PhotoEditResult;
    expect((edited.photo, edited.asPhoto, edited.sticker!.style.edge), (null, false, 0.04));
  });

  testWidgets('两根手指是放大，不会留下一笔', (tester) async {
    await pump(tester, page);
    final center = tester.getCenter(find.byKey(const ValueKey('mask-canvas')));
    final one = await tester.startGesture(center - const Offset(20, 0));
    final two = await tester.startGesture(center + const Offset(20, 0));
    await one.moveBy(const Offset(-40, 0));
    await two.moveBy(const Offset(40, 0));
    await one.up();
    await two.up();
    await settle(tester);
    expect(of('draw'), isEmpty);
  });

  testWidgets('裁剪后是一张新照片，贴纸跟着裁；没动过直接完成什么都不改', (tester) async {
    await pump(tester, page);
    await tester.tap(find.byKey(const ValueKey('photo-tab-crop')));
    await settle(tester);
    await tester.tap(find.text('1:1'));
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('photo-done')));
    await settle(tester, times: 80);
    final edited = result! as PhotoEditResult;
    final size = MediaStore.parseImageSize(edited.photo!.readAsBytesSync());
    expect(size, (20, 20));
    expect(MediaStore.parseImageSize(edited.sticker!.mask.readAsBytesSync()), (20, 20));

    await tester.tap(find.text('打开'));
    await settle(tester);
    await tester.tap(find.byKey(const ValueKey('photo-done')));
    await settle(tester);
    final same = result! as PhotoEditResult;
    expect((same.photo, same.sticker, same.asPhoto), (null, null, false));
  });

  testWidgets('没自动做贴纸的可以点「做成贴纸」；没有识别组件时只有裁剪和调色', (tester) async {
    await pump(tester, () => page(sticker: false));
    await tester.tap(find.byKey(const ValueKey('make-sticker')));
    await settle(tester);
    expect((of('cutout').length, of('draw').length), (1, 1));
    expect(find.byKey(const ValueKey('mask-canvas')), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('photo-done')));
    await settle(tester);
    expect((result! as PhotoEditResult).sticker, isNotNull);

    await pump(tester, () => page(sticker: false, stickers: false));
    expect(find.byKey(const ValueKey('photo-tab-cutout')), findsNothing);
    expect(find.byKey(const ValueKey('photo-tab-tone')), findsOneWidget);
  });

  group('写一篇', () {
    late AppDatabase db;
    setUp(() async {
      db = AppDatabase(NativeDatabase.memory(), deviceId: 'dev-a');
      await seedIfNeeded(db, now: DateTime(2026, 12, 1));
    });
    tearDown(() => db.close());

    Future<ProviderContainer> write(WidgetTester tester) async {
      final container = await pump(tester, () => MomentEditor(day: DateTime(2026, 12, 20)), db: db);
      await tester.tap(find.text('添加照片'));
      await settle(tester, until: hold == null ? find.byType(PhotoSticker) : find.byKey(const ValueKey('img-tile-view')));
      return container;
    }

    Future<int> saved() async => (await db.customSelect('SELECT COUNT(*) AS c FROM moments').getSingle()).data['c'] as int;

    testWidgets('加了照片，保存前就看到贴纸；选了照片就按照片存', (tester) async {
      final container = await write(tester);
      expect(find.byType(PhotoSticker), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('img-tile-view')));
      await settle(tester, until: find.byType(PhotoEditorPage));
      expect(find.byType(PhotoEditorPage), findsOneWidget);
      expect(find.text('饮品 · 咖啡'), findsOneWidget);
      await tester.tap(find.widgetWithText(ChoiceChip, '照片'));
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('photo-done')));
      await settle(tester);
      expect(find.byType(PhotoSticker), findsNothing);
      expect(container.read(keepPhotoProvider), isEmpty, reason: '还没保存');
      await tester.tap(find.byKey(const ValueKey('moment-save-top')));
      await settle(tester, times: 80);
      expect(await tester.runAsync(saved), 1);
      expect(container.read(keepPhotoProvider), hasLength(1));
    });

    testWidgets('改过边框的贴纸随整条保存，新照片沿用', (tester) async {
      final container = await write(tester);
      await tester.tap(find.byKey(const ValueKey('img-tile-view')));
      await settle(tester, until: find.byType(PhotoEditorPage));
      await tester.tap(find.byKey(const ValueKey('photo-tab-border')));
      await settle(tester);
      await tester.tap(find.byKey(const ValueKey('sticker-color-4')));
      await settle(tester);
      await tester.tap(find.byKey(const ValueKey('photo-done')));
      await settle(tester);
      expect(Directory(p.join(dir.path, 'stickers')).existsSync(), isFalse, reason: '还没保存');
      await tester.tap(find.byKey(const ValueKey('moment-save-top')));
      await settle(tester, times: 80);
      final records = Directory(p.join(dir.path, 'stickers')).listSync().where((f) => f.path.endsWith('.json'));
      final json = jsonDecode(File(records.single.path).readAsStringSync()) as Map;
      expect((json['style'] as Map)['color'], 0xFF4A3B36);
      expect(container.read(stickerStyleProvider).color, 0xFF4A3B36);
    });

    testWidgets('还没识别完就点保存：抠好了先停下来看一眼，再点才存', (tester) async {
      hold = Completer();
      await write(tester);
      await tester.tap(find.byKey(const ValueKey('moment-save-top')));
      await settle(tester, times: 5);
      expect(await tester.runAsync(saved), 0);
      hold!.complete();
      await settle(tester);
      expect(await tester.runAsync(saved), 0);
      expect(find.textContaining('看一眼合不合适'), findsOneWidget);
      expect(find.byType(PhotoSticker), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('moment-save-top')));
      await settle(tester, times: 80);
      expect(await tester.runAsync(saved), 1);
    });

    testWidgets('还没识别完就点保存，结果不做贴纸就直接存', (tester) async {
      hold = Completer();
      hasSticker = false;
      await write(tester);
      await tester.tap(find.byKey(const ValueKey('moment-save-top')));
      await settle(tester, times: 5);
      hold!.complete();
      await settle(tester, times: 80);
      expect(await tester.runAsync(saved), 1);
    });
  });
}

Object? result;
