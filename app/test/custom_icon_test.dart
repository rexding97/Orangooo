import 'dart:io';
import 'dart:ui' as ui;

import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_svg/flutter_svg.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:chengtuan_ledger/core/icons/category_icon.dart';
import 'package:chengtuan_ledger/core/theme/app_themes.dart';
import 'package:chengtuan_ledger/core/widgets/svg_asset_cache.dart';
import 'package:chengtuan_ledger/data/database/app_database.dart';
import 'package:chengtuan_ledger/data/database/tables.dart';
import 'package:chengtuan_ledger/data/media/media_store.dart';
import 'package:chengtuan_ledger/data/providers.dart';
import 'package:chengtuan_ledger/data/repositories/category_repository.dart';
import 'package:chengtuan_ledger/data/seed/seed_data.dart';
import 'package:chengtuan_ledger/features/categories/custom_icon_editor_page.dart';

void main() {
  late Directory tmp;
  late MediaStore store;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('chengtuan_icon_test_');
    store = MediaStore(tmp);
    await store.ensureDirectories();
  });

  tearDown(() {
    if (tmp.existsSync()) tmp.deleteSync(recursive: true);
  });

  test('自定义图标按 sha256 存到 media/icons/，分类可保存并读取自定义图标', () async {
    final bytes = File('assets/demo/demo_1.png').readAsBytesSync();
    final path = await store.saveIconPng(bytes);

    expect(path, startsWith('media/icons/'));
    expect(path, endsWith('.png'));
    final name = path.split('/').last;
    expect(RegExp(r'^[0-9a-f]{64}\.png$').hasMatch(name), isTrue);
    expect(store.iconFile(path).existsSync(), isTrue);
    expect(store.iconFile(path).readAsBytesSync(), bytes);

    // 同图重复保存会复用同一个 sha 文件；不同图片得到不同的文件。
    expect(await store.saveIconPng(bytes), path);
    final second = await store.saveIconPng(
      File('assets/demo/demo_2.png').readAsBytesSync(),
    );
    expect(second, isNot(path));
    final list = await store.listCustomIcons();
    expect(list, containsAll([path, second]));
    expect(list.length, 2);

    final db = AppDatabase(NativeDatabase.memory(), deviceId: 'test-device');
    addTearDown(db.close);
    await seedIfNeeded(db, now: DateTime(2026, 12, 1));
    final repo = CategoryRepository(db);
    final transport = (await repo.getCategories(kind: CategoryKind.expense))
        .firstWhere((c) => c.name == '交通');

    await repo.updateCategory(
      id: transport.id,
      iconType: 'custom',
      iconRef: path,
      colorSlot: 3,
    );
    final saved = (await repo.getCategories(kind: CategoryKind.expense))
        .firstWhere((c) => c.id == transport.id);
    expect(saved.iconType, 'custom');
    expect(saved.iconRef, path);
    expect(saved.colorSlot, 3);

    // 其它更新（重命名）不会把自定义图标覆盖掉。
    await repo.updateCategory(id: transport.id, name: '出行');
    final renamed = (await repo.getCategories(kind: CategoryKind.expense))
        .firstWhere((c) => c.id == transport.id);
    expect(renamed.iconType, 'custom');
    expect(renamed.iconRef, path);
    expect(renamed.colorSlot, 3);
  });

  testWidgets('CategoryIcon：custom 走 Image.file + cacheWidth，内置走 SvgPicture',
      (tester) async {
    final path = await tester.runAsync(() async {
      return store.saveIconPng(File('assets/demo/demo_1.png').readAsBytesSync());
    });
    await tester.runAsync(() async {
      await SvgAssetCache.preload();
    });

    await tester.pumpWidget(
      ProviderScope(
        overrides: [mediaStoreProvider.overrideWithValue(store)],
        child: MaterialApp(
          theme: buildAppTheme(themeSpecById('cream-strawberry')),
          home: Scaffold(
            body: Column(
              children: [
                CategoryIcon(
                  key: const ValueKey('custom-icon'),
                  iconRef: path!,
                  iconType: 'custom',
                  size: 36,
                ),
                const CategoryIcon(
                  key: ValueKey('builtin-icon'),
                  iconRef: 'meal',
                  iconType: 'builtin',
                  size: 36,
                ),
              ],
            ),
          ),
        ),
      ),
    );
    await tester.pump();

    final custom = find.byKey(const ValueKey('custom-icon'));
    expect(custom, findsOneWidget);
    final imageFinder = find.descendant(of: custom, matching: find.byType(Image));
    expect(imageFinder, findsOneWidget);
    final image = tester.widget<Image>(imageFinder);
    // Image.file(cacheWidth: …) 会把 FileImage 包进 ResizeImage 限制解码尺寸。
    expect(image.image, isA<ResizeImage>());
    final resize = image.image as ResizeImage;
    expect(resize.imageProvider, isA<FileImage>());
    expect(resize.width, isNotNull);
    expect(resize.width!, greaterThanOrEqualTo(64));
    // 圆形裁剪。
    expect(
      find.descendant(of: custom, matching: find.byType(ClipOval)),
      findsOneWidget,
    );

    final builtin = find.byKey(const ValueKey('builtin-icon'));
    expect(builtin, findsOneWidget);
    expect(
      find.descendant(of: builtin, matching: find.byType(SvgPicture)),
      findsOneWidget,
    );
    expect(
      find.descendant(of: builtin, matching: find.byType(Image)),
      findsNothing,
    );

    // 文件缺失时回退到内置「其他」图标，不抛异常。
    await tester.pumpWidget(
      ProviderScope(
        overrides: [mediaStoreProvider.overrideWithValue(store)],
        child: MaterialApp(
          theme: buildAppTheme(themeSpecById('cream-strawberry')),
          home: Scaffold(
            body: CategoryIcon(
              iconRef: 'media/icons/missing.png',
              iconType: 'custom',
              size: 36,
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 80)));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.byType(SvgPicture), findsOneWidget);
  });

  testWidgets('自定义图标裁剪页：选底色后导出 256×256 PNG 并保存到 media/icons',
      (tester) async {
    tester.view.physicalSize = const Size(780, 1688);
    tester.view.devicePixelRatio = 2.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final source = await tester.runAsync(() async {
      final dst = File('${tmp.path}/picked.png');
      File('assets/demo/demo_1.png').copySync(dst.path);
      return dst;
    });

    CustomIconResult? result;
    await tester.pumpWidget(
      ProviderScope(
        overrides: [mediaStoreProvider.overrideWithValue(store)],
        child: MaterialApp(
          theme: buildAppTheme(themeSpecById('cream-strawberry')),
          home: Builder(
            builder: (ctx) => Scaffold(
              body: Center(
                child: TextButton(
                  onPressed: () async {
                    result = await Navigator.of(ctx).push<CustomIconResult>(
                      MaterialPageRoute<CustomIconResult>(
                        fullscreenDialog: true,
                        builder: (_) => CustomIconEditorPage(imagePath: source!.path),
                      ),
                    );
                  },
                  child: const Text('打开裁剪'),
                ),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('打开裁剪'));
    await tester.pumpAndSettle();
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 120)));
    await tester.pumpAndSettle();

    expect(find.text('自定义图标'), findsOneWidget);
    expect(find.textContaining('拖动调整位置'), findsOneWidget);
    expect(find.byKey(const ValueKey('icon-bg-0')), findsOneWidget);
    expect(find.byKey(const ValueKey('icon-bg-3')), findsOneWidget);
    expect(find.text('保存图标'), findsOneWidget);

    // 选第 3 个糖果底色（槽位 2）。
    await tester.tap(find.byKey(const ValueKey('icon-bg-2')));
    await tester.pumpAndSettle();

    await tester.tap(find.text('保存图标'));
    for (var i = 0; i < 200; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 8)));
      await tester.pump();
      if (find.byType(CustomIconEditorPage).evaluate().isEmpty && result != null) break;
    }
    await tester.pumpAndSettle();

    expect(find.byType(CustomIconEditorPage), findsNothing);
    expect(result, isNotNull);
    expect(result!.colorSlot, 2);
    expect(result!.relativePath, startsWith('media/icons/'));

    final icons = await tester.runAsync(() => store.listCustomIcons());
    expect(icons, contains(result!.relativePath));
    final bytes = await tester.runAsync(() async {
      return store.iconFile(result!.relativePath).readAsBytes();
    });
    expect(bytes, isNotNull);
    final dims = await tester.runAsync(() async {
      final codec = await ui.instantiateImageCodec(bytes!);
      final frame = await codec.getNextFrame();
      final size = (frame.image.width, frame.image.height);
      frame.image.dispose();
      codec.dispose();
      return size;
    });
    expect(dims, (256, 256));
  });
}
