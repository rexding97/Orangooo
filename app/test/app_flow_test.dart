import 'dart:io';
import 'dart:ui' as ui;

import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:flutter/rendering.dart' show RenderRepaintBoundary;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image_picker/image_picker.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:chengtuan_ledger/app.dart';
import 'package:chengtuan_ledger/core/router/app_router.dart';
import 'package:chengtuan_ledger/core/services/image_picker_service.dart';
import 'package:chengtuan_ledger/core/widgets/candy_widgets.dart';
import 'package:chengtuan_ledger/core/widgets/svg_asset_cache.dart';
import 'package:chengtuan_ledger/core/theme/app_colors.dart';
import 'package:chengtuan_ledger/core/theme/custom_theme.dart';
import 'package:chengtuan_ledger/core/theme/home_layout.dart';
import 'package:chengtuan_ledger/core/theme/theme_controller.dart';
import 'package:chengtuan_ledger/data/database/app_database.dart';
import 'package:chengtuan_ledger/data/database/tables.dart';
import 'package:chengtuan_ledger/data/demo_seed.dart';
import 'package:chengtuan_ledger/data/media/media_store.dart';
import 'package:chengtuan_ledger/data/providers.dart';
import 'package:chengtuan_ledger/data/repositories/budget_repository.dart';
import 'package:chengtuan_ledger/data/seed/seed_data.dart';
import 'package:chengtuan_ledger/features/add_bill/add_bill_page.dart';
import 'package:chengtuan_ledger/features/add_bill/widgets/image_order_grid.dart';
import 'package:chengtuan_ledger/features/bill_detail/add_refund_page.dart';
import 'package:chengtuan_ledger/features/bill_detail/bill_detail_page.dart';
import 'package:chengtuan_ledger/features/categories/category_management_page.dart';
import 'package:chengtuan_ledger/features/home/widgets/bill_card.dart';
import 'package:chengtuan_ledger/features/image_viewer/fullscreen_image_viewer.dart';
import 'package:chengtuan_ledger/features/settings/theme_settings_page.dart';

import 'test_fonts.dart';

class FakeImagePickerService implements ImagePickerService {
  FakeImagePickerService(this.paths);

  final List<String> paths;

  @override
  Future<List<XFile>> pickMultiple({int? limit}) async {
    return paths.take(limit ?? paths.length).map(XFile.new).toList();
  }

  @override
  Future<XFile?> pickFromCamera() async {
    return paths.isEmpty ? null : XFile(paths.first);
  }
}

/// 新记的账按「现在」入账；午夜后跑测试时会排在演示账单（今天 14:20 等）下面，
/// 列表是懒加载的，所以先把它滚进可视区再断言。
Future<void> _scrollHomeTo(WidgetTester tester, Finder finder) async {
  await tester.scrollUntilVisible(
    finder,
    300,
    scrollable: find.byType(Scrollable).first,
    maxScrolls: 60,
  );
  await tester.pumpAndSettle();
}

class _Harness {
  _Harness({
    required this.container,
    required this.db,
    required this.store,
    required this.seed,
    required this.boundaryKey,
    required this.fakePicker,
    required this.tmpDir,
  });

  final ProviderContainer container;
  final AppDatabase db;
  final MediaStore store;
  final DemoSeedResult seed;
  final GlobalKey boundaryKey;
  final FakeImagePickerService fakePicker;
  final Directory tmpDir;
}

Future<_Harness> _pumpApp(
  WidgetTester tester, {
  int extraBills = 0,
  int attachmentsPerExtraBill = 5,
  bool preparePickedFiles = false,
}) async {
  tester.view.physicalSize = const Size(780, 1688);
  tester.view.devicePixelRatio = 2.0;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  late SharedPreferences prefs;
  late Directory tmpDir;
  late MediaStore store;
  late AppDatabase db;
  late DemoSeedResult seed;
  final picked = <String>[];

  await tester.runAsync(() async {
    SharedPreferences.setMockInitialValues({});
    prefs = await SharedPreferences.getInstance();
    tmpDir = await Directory.systemTemp.createTemp('chengtuan_test_');
    store = MediaStore(Directory('${tmpDir.path}/support'));
    await store.ensureDirectories();
    db = AppDatabase(NativeDatabase.memory(), deviceId: 'test-device');
    await seedIfNeeded(db, now: DateTime(2026, 12, 1));
    seed = await seedDemoData(
      db,
      mediaStore: store,
      extraBills: extraBills,
      attachmentsPerExtraBill: attachmentsPerExtraBill,
    );
    if (preparePickedFiles) {
      for (var i = 0; i < 10; i++) {
        final src = File('assets/demo/demo_${(i % 8) + 1}.png');
        final dst = File('${tmpDir.path}/picked_$i.png');
        src.copySync(dst.path);
        picked.add(dst.path);
      }
    }
  });

  final container = ProviderContainer(
    overrides: [
      sharedPreferencesProvider.overrideWithValue(prefs),
      appDatabaseProvider.overrideWithValue(db),
      mediaStoreProvider.overrideWithValue(store),
      imagePickerServiceProvider.overrideWithValue(FakeImagePickerService(picked)),
    ],
  );
  addTearDown(() async {
    container.dispose();
    await db.close();
    if (tmpDir.existsSync()) {
      try {
        tmpDir.deleteSync(recursive: true);
      } catch (_) {}
    }
  });
  final boundaryKey = GlobalKey();
  await tester.pumpWidget(
    UncontrolledProviderScope(
      container: container,
      child: RepaintBoundary(
        key: boundaryKey,
        child: const ChengtuanApp(),
      ),
    ),
  );
  await tester.pumpAndSettle(const Duration(milliseconds: 100));
  await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 120)));
  await tester.pumpAndSettle(const Duration(milliseconds: 100));

  return _Harness(
    container: container,
    db: db,
    store: store,
    seed: seed,
    boundaryKey: boundaryKey,
    fakePicker: FakeImagePickerService(picked),
    tmpDir: tmpDir,
  );
}

Future<void> _capture(WidgetTester tester, GlobalKey key, String fileName) async {
  await tester.runAsync(() async {
    final boundary = key.currentContext!.findRenderObject()! as RenderRepaintBoundary;
    final image = await boundary.toImage(pixelRatio: 2.0);
    final data = await image.toByteData(format: ui.ImageByteFormat.png);
    final dir = Directory('build/screenshots')..createSync(recursive: true);
    File('${dir.path}/$fileName').writeAsBytesSync(data!.buffer.asUint8List());
    image.dispose();
  });
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    await loadTestFonts();
    await SvgAssetCache.preload();
  });

  testWidgets('主页：演示数据截图 + 缩略图全屏 + 详情 + 添加退款后净额重算', (tester) async {
    final h = await _pumpApp(tester);

    expect(find.text('橙团记账'), findsWidgets);
    // 老账单没有 title：标题显示分类名「奶茶」，商户不在主页卡片上显示。
    expect(find.text('奶茶'), findsOneWidget);
    expect(find.text('喜茶 · 多肉葡萄'), findsNothing);
    expect(find.text('已退 ¥5.00'), findsOneWidget);
    expect(find.text('部分退款'), findsOneWidget);

    await _capture(tester, h.boundaryKey, 'img_m1_home.png');

    // 点缩略图 → 全屏看图（加载原图）。
    final thumbKey = ValueKey('thumb-${h.seed.firstBillId}-0');
    expect(find.byKey(thumbKey), findsOneWidget);
    await tester.tap(find.byKey(thumbKey));
    await tester.pumpAndSettle();
    expect(find.byType(ImageViewerPage), findsOneWidget);
    await tester.tap(find.byTooltip('关闭'));
    await tester.pumpAndSettle();
    expect(find.byType(ImageViewerPage), findsNothing);

    // 点卡片标题（分类名）→ 账单详情；详情里单独显示商户。
    await tester.tap(find.text('奶茶'));
    await tester.pumpAndSettle();
    expect(find.byType(BillDetailPage), findsOneWidget);
    expect(find.text('喜茶 · 多肉葡萄'), findsOneWidget);
    expect(find.byKey(const ValueKey('bill-detail-merchant')), findsOneWidget);
    expect(find.textContaining('净额 ¥13.00'), findsWidgets);
    expect(find.text('少料 · 去冰没去'), findsOneWidget);
    expect(find.text('第二杯半价差价'), findsOneWidget);
    expect(find.text('部分退款'), findsWidgets);

    await _capture(tester, h.boundaryKey, 'img_m1_detail.png');

    // 详情页「调整顺序」：用 ↓ 按钮把第 1 张移到第 2 位，保存后数据库顺序改变。
    final attRepo = h.container.read(attachmentRepositoryProvider);
    final billId = h.seed.firstBillId;
    final beforeIds = [
      for (final a in await attRepo.getAttachments(AttachmentOwnerType.bill, billId)) a.id,
    ];
    await tester.tap(find.byKey(const ValueKey('detail-image-order')));
    await tester.pumpAndSettle();
    expect(find.text('调整图片顺序'), findsOneWidget);
    expect(find.text('封面'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('order-down-0')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('image-order-done')));
    for (var i = 0; i < 50; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 5)));
      await tester.pump();
    }
    await tester.pumpAndSettle();
    final afterIds = [
      for (final a in await attRepo.getAttachments(AttachmentOwnerType.bill, billId)) a.id,
    ];
    expect(afterIds, [beforeIds[1], beforeIds[0], ...beforeIds.skip(2)]);
    expect(find.text('图片顺序已保存'), findsOneWidget);

    // 添加退款：金额 2 元，保存后净额从 13.00 变成 11.00。
    // 等「图片顺序已保存」的浮层提示消失，避免挡住底部按钮。
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('添加退款'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('添加退款'));
    await tester.pumpAndSettle();
    expect(find.byType(AddRefundPage), findsOneWidget);
    final fields = find.byType(TextField);
    expect(fields, findsNWidgets(2));
    await tester.enterText(fields.at(0), '2');
    await tester.enterText(fields.at(1), '退运费');
    await tester.pumpAndSettle();
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    expect(find.byType(AddRefundPage), findsNothing);
    expect(find.byType(BillDetailPage), findsOneWidget);
    expect(find.textContaining('净额 ¥11.00'), findsWidgets);
    expect(find.text('退运费'), findsOneWidget);
    expect(h.container.read(appRouterProvider).canPop(), isTrue);
  });

  testWidgets('记一笔存图失败：账单不会先写进去，再点不会记重', (tester) async {
    final h = await _pumpApp(tester, preparePickedFiles: true);
    Future<int> bills() async =>
        (await tester.runAsync(() => h.db.select(h.db.bills).get()))!.length;
    final before = await bills();
    h.container.read(appRouterProvider).push(AppRoutes.billNew);
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('添加图片'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('添加图片'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('从相册多选'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('keypad-1')));
    await tester.pumpAndSettle();
    // 临时图被系统清掉了。
    await tester.runAsync(() async {
      for (var i = 0; i < 10; i++) {
        await File('${h.tmpDir.path}/picked_$i.png').delete();
      }
    });

    await tester.tap(find.text('保存'));
    for (var i = 0; i < 40; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 8)));
      await tester.pump();
    }
    await tester.pumpAndSettle();

    expect(find.byType(AddBillPage), findsOneWidget);
    expect(find.textContaining('保存失败'), findsOneWidget);
    expect(await bills(), before);
  });

  testWidgets('记一笔：选 10 张图 + 金额键盘 + 保存，账单出现在主页', (tester) async {
    final h = await _pumpApp(tester, preparePickedFiles: true);
    final router = h.container.read(appRouterProvider);
    router.push(AppRoutes.billNew);
    await tester.pumpAndSettle();
    expect(find.byType(AddBillPage), findsOneWidget);
    expect(find.text('记一笔'), findsWidgets);

    // 添加 10 张图片（假的 picker 返回 10 个本地文件）。
    await tester.ensureVisible(find.text('添加图片'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('添加图片'));
    await tester.pumpAndSettle();
    expect(find.text('从相册多选'), findsOneWidget);
    await tester.tap(find.text('从相册多选'));
    await tester.pumpAndSettle();
    expect(find.text('图片 10 张'), findsOneWidget);
    expect(find.textContaining('长按拖动'), findsOneWidget);
    expect(find.byKey(const ValueKey('open-image-order')), findsOneWidget);

    // 真实手势：长按第 1 张拖到第 3 张的位置（回归：长按拖动排序）。
    Finder badge(int n) => find.descendant(
          of: find.byType(ImageReorderGrid),
          matching: find.text('$n'),
        );
    final gridState = tester.state<State>(find.byType(AddBillPage));
    List<String> picked() => [
          for (final d in (gridState as dynamic).debugImages as List<DraftImage>)
            d.pickedPath!.split('/').last,
        ];
    final before = picked();
    final from = tester.getCenter(badge(1));
    final to = tester.getCenter(badge(3));
    final g = await tester.startGesture(from);
    await tester.pump(const Duration(milliseconds: 600));
    for (var i = 1; i <= 10; i++) {
      await g.moveTo(Offset.lerp(from, to, i / 10)!);
      await tester.pump(const Duration(milliseconds: 16));
    }
    await g.up();
    await tester.pumpAndSettle();
    final after = picked();
    expect(after[2], before[0], reason: '第 1 张应被拖到第 3 位');

    // 金额键盘输入 18。
    await tester.tap(find.byKey(const ValueKey('keypad-1')));
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('keypad-8')));
    await tester.pumpAndSettle();

    await _capture(tester, h.boundaryKey, 'img_m1_add.png');

    await tester.tap(find.text('保存'));
    // 保存时会真实读图、落盘并写库：反复让出真实事件循环并 pump，直到异步流程完成。
    for (var i = 0; i < 600; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 8)));
      await tester.pump();
      if (find.byType(AddBillPage).evaluate().isEmpty) break;
    }
    await tester.pumpAndSettle();
    expect(find.byType(AddBillPage), findsNothing);
    expect(find.byType(BillCard), findsWidgets);
    await _scrollHomeTo(tester, find.text('-¥18.00'));
    expect(find.text('-¥18.00'), findsOneWidget);
    expect(find.text('+7'), findsOneWidget);
  });

  testWidgets('备注多行：记一笔输入两行备注保存后，主页卡片与详情页按两行显示', (tester) async {
    final h = await _pumpApp(tester);
    final router = h.container.read(appRouterProvider);
    router.push(AppRoutes.billNew);
    await tester.pumpAndSettle();
    expect(find.byType(AddBillPage), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('keypad-1')));
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('keypad-8')));
    await tester.pumpAndSettle();

    final noteField = find.byKey(const ValueKey('add-bill-note-field'));
    expect(noteField, findsOneWidget);
    final field = tester.widget<TextField>(noteField);
    expect(field.minLines, 1);
    expect(field.maxLines, 8);
    expect(field.keyboardType, TextInputType.multiline);
    expect(field.textInputAction, TextInputAction.newline);
    expect(field.onSubmitted, isNull, reason: '回车应插入换行，不触发提交');
    final singleLineHeight = tester.getSize(noteField).height;

    // 数字键盘可以点一下或往下划收起，底部换成保存按钮；点金额再弹出，已输的数字还在。
    final collapse = find.byKey(const ValueKey('keypad-collapse'));
    for (final hide in [() => tester.tap(collapse), () => tester.fling(collapse, const Offset(0, 80), 600)]) {
      await hide();
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('keypad-1')), findsNothing);
      expect(find.byKey(const ValueKey('add-bill-confirm')), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('add-bill-amount')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('keypad-1')), findsOneWidget);
      expect(find.text('18'), findsOneWidget);
    }

    // 聚焦备注：数字键盘隐藏、出现「完成」按钮；输入含换行的备注不触发提交。
    await tester.ensureVisible(noteField);
    await tester.pumpAndSettle();
    await tester.tap(noteField);
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('note-done-button')), findsOneWidget);
    expect(find.byKey(const ValueKey('keypad-1')), findsNothing);
    await tester.enterText(noteField, '第一行备注\n第二行备注');
    await tester.pumpAndSettle();
    expect(find.byType(AddBillPage), findsOneWidget);
    expect(tester.getSize(noteField).height, greaterThan(singleLineHeight), reason: '输入框应随内容长高');

    // 点「完成」收起输入并恢复数字键盘。
    await tester.tap(find.byKey(const ValueKey('note-done-button')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('note-done-button')), findsNothing);
    expect(find.byKey(const ValueKey('keypad-1')), findsOneWidget);

    await tester.tap(find.text('保存'));
    for (var i = 0; i < 200; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 5)));
      await tester.pump();
      if (find.byType(AddBillPage).evaluate().isEmpty) break;
    }
    await tester.pumpAndSettle();
    expect(find.byType(AddBillPage), findsNothing);

    // 数据库原样保存换行符。
    final rows = await tester.runAsync(() => h.db.select(h.db.bills).get());
    final saved = rows!.firstWhere((b) => b.note == '第一行备注\n第二行备注');

    // 主页卡片：标题下方显示备注，最多 2 行，按原样换行。
    final homeNote = find.byKey(ValueKey('bill-card-note-${saved.id}'));
    await _scrollHomeTo(tester, homeNote);
    expect(homeNote, findsOneWidget);
    final homeText = tester.widget<Text>(homeNote);
    expect(homeText.data, '第一行备注\n第二行备注');
    expect(homeText.maxLines, 2);
    expect(homeText.overflow, TextOverflow.ellipsis);
    expect(tester.getSize(homeNote).height, greaterThan(24), reason: '卡片备注应渲染为两行');

    // 点卡片进入详情：备注完整显示两行。
    await tester.tap(homeNote);
    await tester.pumpAndSettle();
    expect(find.byType(BillDetailPage), findsOneWidget);
    final detailNote = find.byKey(const ValueKey('bill-detail-note'));
    expect(detailNote, findsOneWidget);
    final detailText = tester.widget<SelectableText>(detailNote);
    expect(detailText.data, '第一行备注\n第二行备注');
    expect(detailText.maxLines, isNull);
    expect(tester.getSize(detailNote).height, greaterThan(24), reason: '详情备注应渲染为两行');
  });

  testWidgets('备注多行：退款页原因支持换行，详情页按两行显示', (tester) async {
    final h = await _pumpApp(tester);
    final router = h.container.read(appRouterProvider);
    router.push(AppRoutes.billDetailPath(h.seed.firstBillId));
    await tester.pumpAndSettle();
    await tester.tap(find.text('添加退款'));
    await tester.pumpAndSettle();
    expect(find.byType(AddRefundPage), findsOneWidget);

    final fields = find.byType(TextField);
    expect(fields, findsNWidgets(2));
    await tester.enterText(fields.at(0), '2');
    await tester.pumpAndSettle();

    final reasonField = find.byKey(const ValueKey('refund-reason-field'));
    expect(reasonField, findsOneWidget);
    final field = tester.widget<TextField>(reasonField);
    expect(field.minLines, 1);
    expect(field.maxLines, 4);
    expect(field.keyboardType, TextInputType.multiline);
    expect(field.textInputAction, TextInputAction.newline);
    expect(field.onSubmitted, isNull);
    final singleLineHeight = tester.getSize(reasonField).height;

    await tester.tap(reasonField);
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('refund-reason-done-button')), findsOneWidget);
    await tester.enterText(reasonField, '第一行原因\n第二行原因');
    await tester.pumpAndSettle();
    expect(find.byType(AddRefundPage), findsOneWidget, reason: '换行不应触发提交');
    expect(tester.getSize(reasonField).height, greaterThan(singleLineHeight));
    await tester.tap(find.byKey(const ValueKey('refund-reason-done-button')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('refund-reason-done-button')), findsNothing);

    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    expect(find.byType(AddRefundPage), findsNothing);
    expect(find.byType(BillDetailPage), findsOneWidget);
    final reason = find.text('第一行原因\n第二行原因');
    expect(reason, findsOneWidget);
    final text = tester.widget<Text>(reason);
    expect(text.maxLines, 2);
    expect(tester.getSize(reason).height, greaterThan(20), reason: '退款原因应渲染为两行');
  });

  testWidgets('编辑账单：回填字段，改金额保存后详情同步更新', (tester) async {
    final h = await _pumpApp(tester);
    final router = h.container.read(appRouterProvider);
    router.push(AppRoutes.billDetailPath(h.seed.firstBillId));
    await tester.pumpAndSettle();
    expect(find.byType(BillDetailPage), findsOneWidget);

    await tester.tap(find.text('编辑账单'));
    await tester.pumpAndSettle();
    expect(find.byType(AddBillPage), findsOneWidget);
    expect(find.text('18.00'), findsOneWidget);
    expect(find.text('奶茶'), findsWidgets);

    for (var i = 0; i < 5; i++) {
      await tester.tap(find.byKey(const ValueKey('keypad-⌫')));
      await tester.pump();
    }
    await tester.tap(find.byKey(const ValueKey('keypad-2')));
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('keypad-0')));
    await tester.pumpAndSettle();
    expect(find.text('20'), findsOneWidget);

    await tester.tap(find.text('保存'));
    for (var i = 0; i < 200; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 5)));
      await tester.pump();
      if (find.byType(AddBillPage).evaluate().isEmpty) break;
    }
    await tester.pumpAndSettle();
    expect(find.byType(AddBillPage), findsNothing);
    expect(find.byType(BillDetailPage), findsOneWidget);
    expect(find.text('-¥20.00'), findsOneWidget);
    expect(find.textContaining('净额 ¥15.00'), findsWidgets);
  });

  testWidgets('复制账单：内容和图片照搬，时间是现在，退款不带；删掉一张旧图再存，原账单不变', (tester) async {
    final h = await _pumpApp(tester);
    final srcId = h.seed.firstBillId;
    final billRepo = h.container.read(billRepositoryProvider);
    await (h.db.update(h.db.bills)..where((b) => b.id.equals(srcId)))
        .write(const BillsCompanion(note: Value('少冰 备注可以选')));
    await tester.pumpAndSettle();
    final src = (await billRepo.getBillDetail(srcId))!;
    expect(src.attachments.length, greaterThan(1));
    expect(src.refunds, isNotEmpty);

    final router = h.container.read(appRouterProvider);
    router.push(AppRoutes.billDetailPath(srcId));
    await tester.pumpAndSettle();

    // 备注可以长按选字复制，点一下仍然是修改。
    final note = find.byKey(const ValueKey('bill-detail-note'));
    await tester.ensureVisible(note);
    await tester.pumpAndSettle();
    expect(tester.widget(note), isA<SelectableText>());
    final noteEditor = find.descendant(of: note, matching: find.byType(EditableText));
    await tester.longPressAt(tester.getTopLeft(note) + const Offset(8, 8));
    await tester.pumpAndSettle();
    final selection = tester.widget<EditableText>(noteEditor).controller.selection;
    expect(selection.isCollapsed, isFalse, reason: '长按应选中文字');
    expect(find.byType(BottomSheet), findsNothing);
    await tester.tapAt(tester.getCenter(find.text('账单详情').first));
    await tester.pumpAndSettle();

    // 什么都没改就返回：不提示放弃，也不多出一笔。
    final count = (await h.db.select(h.db.bills).get()).length;
    await tester.tap(find.byKey(const ValueKey('detail-copy-bill')));
    await tester.pumpAndSettle();
    expect(find.byType(AddBillPage), findsOneWidget);
    expect(find.text('复制账单'), findsWidgets);
    expect(find.text('18.00'), findsOneWidget);
    expect(find.text('图片 ${src.attachments.length} 张'), findsOneWidget);
    expect(
      tester.getTopLeft(find.byType(ImageReorderGrid)).dy,
      lessThan(tester.getTopLeft(find.byKey(const ValueKey('add-bill-amount'))).dy),
      reason: '要换的是图片，放在最前面',
    );
    await _capture(tester, h.boundaryKey, 'img_copy_bill.png');
    await tester.tap(find.byTooltip('关闭'));
    await tester.pumpAndSettle();
    expect(find.byType(AddBillPage), findsNothing);

    await tester.tap(find.byKey(const ValueKey('detail-copy-bill')));
    await tester.pumpAndSettle();
    final remove = find.byKey(const ValueKey('img-tile-remove')).first;
    await tester.ensureVisible(remove);
    await tester.pumpAndSettle();
    await tester.tap(remove);
    await tester.pumpAndSettle();
    final before = DateTime.now();
    await tester.tap(find.text('保存'));
    for (var i = 0; i < 300; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 5)));
      await tester.pump();
      if (find.byType(AddBillPage).evaluate().isEmpty) break;
    }
    await tester.pumpAndSettle();
    expect(find.byType(AddBillPage), findsNothing);

    final bills = (await h.db.select(h.db.bills).get());
    expect(bills.length, count + 1);
    final newId = bills.map((b) => b.id).reduce((a, b) => a > b ? a : b);
    final copy = (await billRepo.getBillDetail(newId))!;
    expect(copy.bill.amount, src.bill.amount);
    expect(copy.bill.categoryId, src.bill.categoryId);
    expect(copy.bill.accountId, src.bill.accountId);
    expect(copy.bill.merchant, src.bill.merchant);
    expect(copy.bill.note, '少冰 备注可以选');
    expect(copy.tags.map((t) => t.id).toSet(), src.tags.map((t) => t.id).toSet());
    expect(copy.bill.occurredAt.difference(before).inMinutes.abs(), lessThan(2));
    expect(copy.refunds, isEmpty);
    expect(
      copy.attachments.map((a) => a.sha256),
      src.attachments.skip(1).map((a) => a.sha256),
    );
    expect(copy.attachments.first.originalPath, src.attachments[1].originalPath);

    final again = (await billRepo.getBillDetail(srcId))!;
    expect(again.attachments.map((a) => a.id), src.attachments.map((a) => a.id));
    expect(again.refunds.length, src.refunds.length);
  });

  testWidgets('复制账单：原来的分类删掉了就要重选，没选不能存', (tester) async {
    final h = await _pumpApp(tester);
    final srcId = h.seed.firstBillId;
    final bill = await (h.db.select(h.db.bills)..where((b) => b.id.equals(srcId))).getSingle();
    await (h.db.update(h.db.categories)..where((x) => x.id.equals(bill.categoryId!)))
        .write(CategoriesCompanion(deletedAt: Value(DateTime.now())));
    await tester.pumpAndSettle();
    h.container.read(appRouterProvider).push(AppRoutes.billCopyPath(srcId));
    await tester.pumpAndSettle();
    expect(find.text('先选一个分类'), findsOneWidget);
    final confirm = find.byKey(const ValueKey('add-bill-confirm'));
    expect(tester.widget<FilledButton>(confirm).onPressed, isNull);
  });

  testWidgets('主题与外观：6 套主题、切换后主题与图标色板变化并持久化', (tester) async {
    final h = await _pumpApp(tester);
    final router = h.container.read(appRouterProvider);
    router.push(AppRoutes.settingsTheme);
    await tester.pumpAndSettle();
    expect(find.byType(ThemeSettingsPage), findsOneWidget);
    expect(find.text('使用中'), findsOneWidget);
    expect(find.text('奶油草莓'), findsOneWidget);
    expect(find.text('星夜可可'), findsOneWidget);

    await _capture(tester, h.boundaryKey, 'img_m1_themes.png');

    // 手动切到抹茶牛奶。
    await tester.tap(find.byKey(const ValueKey('theme-card-matcha-milk')));
    await tester.pumpAndSettle();
    expect(h.container.read(themeControllerProvider).themeId, 'matcha-milk');
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getString('appearance.themeId'), 'matcha-milk');
    final colors = AppColors.of(tester.element(find.byType(ThemeSettingsPage)));
    expect(colors.primary.toARGB32(), 0xFF7DB86F);
    expect(colors.bg.toARGB32(), 0xFFF8FBF2);

    // 打开“跟随系统深色模式”。
    await tester.tap(find.byType(CandySwitch));
    await tester.pumpAndSettle();
    expect(h.container.read(themeControllerProvider).followSystem, isTrue);
    expect(prefs.getBool('appearance.followSystem'), isTrue);
  });

  testWidgets('主题页：自己配的颜色能选、能删、能撤销；一点就去找助手', (tester) async {
    final h = await _pumpApp(tester);
    final themes = h.container.read(themeControllerProvider.notifier);
    const mine = CustomTheme(id: 'my-1', name: '海盐薄荷', primary: Color(0xFF5CC8B4), background: Color(0xFFF3FBF9));
    await tester.runAsync(() => themes.saveMine(mine));
    h.container.read(appRouterProvider).push(AppRoutes.settingsTheme);
    await tester.pumpAndSettle();
    final card = find.byKey(const ValueKey('theme-card-my-1'));
    await tester.scrollUntilVisible(card, 200, scrollable: find.byType(Scrollable).first);
    await tester.tap(card);
    await tester.pumpAndSettle();
    expect(h.container.read(themeControllerProvider).spec.name, '海盐薄荷');
    await tester.ensureVisible(find.byKey(const ValueKey('theme-delete-my-1')));
    await tester.tap(find.byKey(const ValueKey('theme-delete-my-1')));
    await tester.pumpAndSettle();
    expect(h.container.read(themeControllerProvider).themeId, 'cream-strawberry');
    await tester.tap(find.text('撤销'));
    await tester.pumpAndSettle();
    expect(h.container.read(themeControllerProvider).themeId, 'my-1');

    final ask = find.byKey(const ValueKey('theme-ask-assistant'));
    await tester.scrollUntilVisible(ask, 200, scrollable: find.byType(Scrollable).first);
    await tester.ensureVisible(ask);
    await tester.pumpAndSettle();
    await tester.tap(ask);
    await tester.pumpAndSettle();
    expect(find.text('帮我配一套颜色：'), findsOneWidget);
  });

  testWidgets('首页可以换排法：块的顺序和显示、汇总数字、图片大小、名字；能一键恢复', (tester) async {
    final h = await _pumpApp(tester);
    final layouts = h.container.read(homeLayoutProvider.notifier);
    Future<void> use(HomeLayout layout) async {
      await tester.runAsync(() => layouts.setLayout(layout));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    }

    double top(Finder f) => tester.getTopLeft(f.first).dy;
    final tags = find.byKey(const ValueKey('tag-filter-all')), members = find.text('全部成员');
    final month = find.byKey(const ValueKey('home-month-pill'));
    expect(top(month), lessThan(top(members)));
    // 先选一个标签，再把标签那一排收起来：选过的条件不能还在偷偷起作用。
    final all = tester.widgetList(find.textContaining('共 6 笔')).length;
    await tester.tap(find.textContaining('工作日').first);
    await tester.pumpAndSettle();
    expect(find.textContaining('共 6 笔'), findsNothing);
    await use(const HomeLayout(
      blocks: [HomeBlock.members, HomeBlock.summary, HomeBlock.bills],
      stats: [HomeStat.today, HomeStat.budget, HomeStat.count],
      images: HomeImages.small,
      title: '小窝的账',
      greeting: '',
    ));
    expect(tags, findsNothing);
    expect(find.textContaining('共 6 笔'), findsNWidgets(all));
    expect(top(members), lessThan(top(month)));
    expect(find.text('小窝的账'), findsOneWidget);
    expect(find.textContaining('一起记下小日子'), findsNothing);
    for (final label in ['今天支出', '预算还剩', '6 笔']) {
      expect(find.text(label), findsOneWidget);
    }
    expect(find.text('退款返还'), findsNothing);
    await _capture(tester, h.boundaryKey, 'home_layout_1.png');

    // 只留账单：月份还能换。
    await use(const HomeLayout(blocks: [HomeBlock.bills], images: HomeImages.none, cardTags: false));
    expect(members, findsNothing);
    expect(find.byKey(const ValueKey('home-prev-month')), findsOneWidget);
    expect(find.textContaining('张图'), findsWidgets);
    await _capture(tester, h.boundaryKey, 'home_layout_2.png');
    await tester.tap(find.byKey(const ValueKey('home-prev-month')));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    // 账单放在最上面也行，没账单的月份也不出错。
    await use(const HomeLayout(blocks: [HomeBlock.bills, HomeBlock.summary, HomeBlock.tags, HomeBlock.members], stats: [], jar: false));

    h.container.read(appRouterProvider).push(AppRoutes.settingsTheme);
    await tester.pumpAndSettle();
    final reset = find.byKey(const ValueKey('look-reset'));
    await tester.scrollUntilVisible(reset, 200, scrollable: find.byType(Scrollable).first);
    await tester.ensureVisible(reset);
    await tester.pumpAndSettle();
    await _capture(tester, h.boundaryKey, 'home_layout_3.png');
    await tester.tap(reset);
    await _realAsync(tester);
    expect(h.container.read(homeLayoutProvider), const HomeLayout());
    await tester.tap(find.text('撤销'));
    await _realAsync(tester);
    expect(h.container.read(homeLayoutProvider).jar, isFalse);
  });

  testWidgets('性能烟测：主页 106 条账单（额外 100 条各 5 图）可渲染并可快速滚动', (tester) async {
    final sw = Stopwatch()..start();
    final h = await _pumpApp(tester, extraBills: 100);
    sw.stop();
    expect(h.seed.billCount, 106);
    expect(find.byType(BillCard), findsWidgets);
    expect(tester.takeException(), isNull);

    for (var i = 0; i < 6; i++) {
      await tester.fling(find.byType(CustomScrollView).first, const Offset(0, -2200), 2500);
      await tester.pump(const Duration(milliseconds: 120));
    }
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    // 打印出来方便人工看耗时（非严格性能断言）。
    // ignore: avoid_print
    print('perf smoke: seed+pump 106 bills with ~500 attachments took ${sw.elapsedMilliseconds} ms');
  });

  testWidgets('记一笔：支出 / 收入分类分开，收入默认选中收入分类', (tester) async {
    final h = await _pumpApp(tester);
    final router = h.container.read(appRouterProvider);
    router.push(AppRoutes.billNew);
    await tester.pumpAndSettle();
    expect(find.byType(AddBillPage), findsOneWidget);
    expect(find.text('分类 · 餐饮'), findsOneWidget);
    expect(find.text('奶茶'), findsOneWidget);

    await tester.tap(find.text('收入'));
    await tester.pumpAndSettle();
    expect(find.text('分类 · 工资'), findsOneWidget);
    // 标题输入框的占位文字也会显示当前分类名「月薪」。
    expect(find.text('月薪'), findsWidgets);
    expect(find.text('奖金'), findsOneWidget);
    expect(find.text('餐饮'), findsNothing);

    // 记一笔右上角「管理图标」进入分类管理，且默认落在收入分类。
    await tester.tap(find.text('管理图标'));
    await tester.pumpAndSettle();
    expect(find.byType(CategoryManagementPage), findsOneWidget);
    expect(find.text('分类与图标'), findsOneWidget);
    expect(find.text('工资'), findsWidgets);
    expect(find.text('餐饮'), findsNothing);
    await tester.tap(find.byTooltip('返回'));
    await tester.pumpAndSettle();
    expect(find.byType(AddBillPage), findsOneWidget);
    expect(find.text('分类 · 工资'), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('keypad-1')));
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('keypad-0')));
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('keypad-0')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    expect(find.byType(AddBillPage), findsNothing);
    await _scrollHomeTo(tester, find.text('+¥100.00'));
    expect(find.text('+¥100.00'), findsOneWidget);
    expect(find.text('月薪'), findsOneWidget);
  });

  testWidgets('分类管理：平铺小类、弹框选图标、删除先迁移账单、点完成才保存', (tester) async {
    final h = await _pumpApp(tester);
    final router = h.container.read(appRouterProvider);
    final catRepo = h.container.read(categoryRepositoryProvider);
    final billRepo = h.container.read(billRepositoryProvider);
    final expense = await catRepo.getCategories(includeHidden: true, kind: CategoryKind.expense);
    final daily = expense.firstWhere((c) => c.name == '日用');
    final shopping = expense.firstWhere((c) => c.name == '购物');
    final clothes = expense.firstWhere((c) => c.name == '衣服');
    final beauty = expense.firstWhere((c) => c.name == '美妆');
    final now = DateTime.now();
    final start = DateTime(now.year, now.month - 1, 1);
    final end = DateTime(now.year, now.month + 2, 1);
    var list = await billRepo.getBillList(start: start, end: end);
    final marketBill = list.firstWhere((it) => it.bill.merchant == '超市采购');
    expect(marketBill.category?.name, '日用');

    router.push(AppRoutes.settingsCategoriesPath());
    await tester.pumpAndSettle();
    expect(find.byType(CategoryManagementPage), findsOneWidget);
    expect(find.text('分类与图标'), findsOneWidget);
    expect(find.byKey(const ValueKey('category-done')), findsOneWidget);
    expect(find.byKey(ValueKey('cat-top-${shopping.id}')), findsOneWidget);
    expect(find.byKey(const ValueKey('category-dirty-banner')), findsNothing);

    // 切到收入分类：只显示收入分类树。
    await tester.tap(find.byKey(const ValueKey('kind-tab-income')));
    await tester.pumpAndSettle();
    expect(find.text('工资'), findsWidgets);
    expect(find.text('餐饮'), findsNothing);
    await tester.tap(find.byKey(const ValueKey('kind-tab-expense')));
    await tester.pumpAndSettle();

    // 展开「购物」：小类平铺显示。
    final shoppingChild = find.byKey(ValueKey('cat-child-${beauty.id}'));
    if (shoppingChild.evaluate().isEmpty) {
      await tester.ensureVisible(find.byKey(ValueKey('cat-top-toggle-${shopping.id}')));
      await tester.tap(find.byKey(ValueKey('cat-top-toggle-${shopping.id}')));
      await tester.pumpAndSettle();
    }
    expect(find.byKey(ValueKey('cat-child-${daily.id}')), findsOneWidget);
    expect(find.byKey(ValueKey('cat-add-child-${shopping.id}')), findsOneWidget);
    await _capture(tester, h.boundaryKey, 'img_m1_categories.png');

    // 点「美妆」→ 弹框 → 换图标：弹出图标选择器。
    await tester.ensureVisible(shoppingChild);
    await tester.tap(shoppingChild);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('cat-action-icon')));
    await tester.pumpAndSettle();
    expect(find.text('内置图标'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('icon-tab-1')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('upload-custom-icon')), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('icon-tab-0')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('builtin-icon-coffee')));
    await tester.pumpAndSettle();
    // 还没点完成：数据库不变，顶部提示有未保存修改。
    var beautyNow = (await catRepo.getCategories(includeHidden: true)).firstWhere((c) => c.id == beauty.id);
    expect(beautyNow.iconRef, 'beauty');
    expect(find.byKey(const ValueKey('category-dirty-banner')), findsOneWidget);

    // 返回：提示保存 / 不保存 / 继续编辑，选继续编辑。
    await tester.tap(find.byTooltip('返回'));
    await tester.pumpAndSettle();
    expect(find.text('保存刚才的修改？'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('cat-unsaved-keep')));
    await tester.pumpAndSettle();
    expect(find.byType(CategoryManagementPage), findsOneWidget);

    // 删除「日用」：有账单，必须平铺选择一个迁移目标。
    final dailyTile = find.byKey(ValueKey('cat-child-${daily.id}'));
    await tester.ensureVisible(dailyTile);
    await tester.tap(dailyTile);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('cat-action-delete')));
    await tester.pumpAndSettle();
    expect(find.textContaining('选一个分类把它们迁过去'), findsOneWidget);
    expect(find.byKey(ValueKey('migrate-child-${daily.id}')), findsNothing);
    await tester.tap(find.byKey(ValueKey('migrate-top-${shopping.id}')));
    await tester.pumpAndSettle();
    expect(find.byKey(ValueKey('migrate-child-${daily.id}')), findsNothing, reason: '被删的分类不能做迁移目标');
    await tester.tap(find.byKey(ValueKey('migrate-child-${clothes.id}')));
    await tester.pumpAndSettle();
    expect(find.text('选中：购物 / 衣服'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('migrate-confirm')));
    await tester.pumpAndSettle();
    expect(find.byKey(ValueKey('cat-child-${daily.id}')), findsNothing);

    // 仍未保存：数据库里「日用」还在，账单也没动。
    expect((await catRepo.getCategories(includeHidden: true)).any((c) => c.id == daily.id), isTrue);
    list = await billRepo.getBillList(start: start, end: end);
    expect(list.firstWhere((it) => it.bill.merchant == '超市采购').category?.id, daily.id);

    // 点「完成」：一次性保存并退出。
    await tester.tap(find.byKey(const ValueKey('category-done')));
    for (var i = 0; i < 100; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 5)));
      await tester.pump();
      if (find.byType(CategoryManagementPage).evaluate().isEmpty) break;
    }
    await tester.pumpAndSettle();
    expect(find.byType(CategoryManagementPage), findsNothing);
    final allAfter = await catRepo.getCategories(includeHidden: true);
    expect(allAfter.any((c) => c.id == daily.id), isFalse);
    beautyNow = allAfter.firstWhere((c) => c.id == beauty.id);
    expect(beautyNow.iconRef, 'coffee');
    expect(beautyNow.iconType, 'builtin');
    list = await billRepo.getBillList(start: start, end: end);
    final migrated = list.firstWhere((it) => it.bill.merchant == '超市采购');
    expect(migrated.category?.id, clothes.id);
  });

  testWidgets('分类管理：删没有账单的分类时确认框写明预算将停用，取消不删', (tester) async {
    final h = await _pumpApp(tester);
    final router = h.container.read(appRouterProvider);
    final catRepo = h.container.read(categoryRepositoryProvider);
    final budgetRepo = h.container.read(budgetRepositoryProvider);
    final ledger = (await h.db.select(h.db.ledgers).get()).first;
    final id = await catRepo.createCategory(ledgerId: ledger.id, name: '测试零食');
    final budgetId = await budgetRepo.createBudget(
      ledgerId: ledger.id,
      categoryId: id,
      period: BudgetPeriod.monthly,
      amountCents: 5000,
    );

    router.push(AppRoutes.settingsCategoriesPath());
    await tester.pumpAndSettle();
    final more = find.byKey(ValueKey('cat-top-more-$id'));
    await tester.scrollUntilVisible(
      more,
      200,
      scrollable: find.byType(Scrollable).first,
      maxScrolls: 30,
    );
    await tester.tap(more);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('cat-action-delete')));
    await tester.pumpAndSettle();
    expect(find.textContaining('「测试零食」每月 ¥50.00 的预算将停用。'), findsOneWidget);

    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(find.byKey(ValueKey('cat-top-$id')), findsOneWidget);
    expect((await budgetRepo.getBudgets()).any((b) => b.id == budgetId), isTrue);
  });

  testWidgets('分类管理：有账单且目标有预算时再确认，取消什么都不做', (tester) async {
    final h = await _pumpApp(tester);
    final router = h.container.read(appRouterProvider);
    final catRepo = h.container.read(categoryRepositoryProvider);
    final budgetRepo = h.container.read(budgetRepositoryProvider);
    final ledger = (await h.db.select(h.db.ledgers).get()).first;
    final all = await catRepo.getCategories(includeHidden: true);
    final transport = all.firstWhere((c) => c.parentId == null && c.name == '交通');
    final medical = all.firstWhere((c) => c.parentId == null && c.name == '医疗');
    final oldBudget = await budgetRepo.createBudget(
      ledgerId: ledger.id,
      categoryId: transport.id,
      period: BudgetPeriod.monthly,
      amountCents: 5000,
    );
    final keptBudget = await budgetRepo.createBudget(
      ledgerId: ledger.id,
      categoryId: medical.id,
      period: BudgetPeriod.monthly,
      amountCents: 8000,
    );

    router.push(AppRoutes.settingsCategoriesPath());
    await tester.pumpAndSettle();
    final more = find.byKey(ValueKey('cat-top-more-${transport.id}'));
    await tester.scrollUntilVisible(
      more,
      200,
      scrollable: find.byType(Scrollable).first,
      maxScrolls: 30,
    );
    await tester.tap(more);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('cat-action-delete')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(ValueKey('migrate-top-${medical.id}')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('migrate-confirm')));
    await tester.pumpAndSettle();

    expect(find.textContaining('账单会迁到「医疗」'), findsOneWidget);
    expect(find.textContaining('「交通」每月 ¥50.00 的预算将停用。'), findsOneWidget);
    expect(find.textContaining('目标分类的预算不变'), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('category-delete-budget-cancel')));
    await tester.pumpAndSettle();
    expect(find.byKey(ValueKey('cat-top-${transport.id}')), findsOneWidget);
    expect(find.byKey(const ValueKey('category-dirty-banner')), findsNothing);
    final active = await budgetRepo.getBudgets();
    expect(active.map((b) => b.id).toSet(), {oldBudget, keptBudget});
    expect(active.firstWhere((b) => b.id == oldBudget).categoryId, transport.id);
  });

  testWidgets('分类管理：两个待删分类迁到同一新目标，提示只算后一个会停用的预算', (tester) async {
    final h = await _pumpApp(tester);
    final router = h.container.read(appRouterProvider);
    final catRepo = h.container.read(categoryRepositoryProvider);
    final budgetRepo = h.container.read(budgetRepositoryProvider);
    final billRepo = h.container.read(billRepositoryProvider);
    final ledger = (await h.db.select(h.db.ledgers).get()).first;
    final a = await catRepo.createCategory(ledgerId: ledger.id, name: '甲类');
    final b = await catRepo.createCategory(ledgerId: ledger.id, name: '乙类');
    final c = await catRepo.createCategory(ledgerId: ledger.id, name: '丙类');
    final budgetA = await budgetRepo.createBudget(
      ledgerId: ledger.id,
      categoryId: a,
      period: BudgetPeriod.monthly,
      amountCents: 5000,
    );
    final budgetB = await budgetRepo.createBudget(
      ledgerId: ledger.id,
      categoryId: b,
      period: BudgetPeriod.monthly,
      amountCents: 6000,
    );
    for (final (id, title) in [(a, '甲账单'), (b, '乙账单')]) {
      await billRepo.createBill(
        ledgerId: ledger.id,
        type: BillType.expense,
        amountCents: 1000,
        categoryId: id,
        occurredAt: DateTime(2026, 12, 18),
        title: title,
      );
    }

    router.push(AppRoutes.settingsCategoriesPath());
    await tester.pumpAndSettle();

    // 甲类的预算会挪到丙类，不用额外确认。
    final moreA = find.byKey(ValueKey('cat-top-more-$a'));
    await tester.scrollUntilVisible(
      moreA,
      200,
      scrollable: find.byType(Scrollable).first,
      maxScrolls: 40,
    );
    await tester.tap(moreA);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('cat-action-delete')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(ValueKey('migrate-top-$c')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('migrate-confirm')));
    await tester.pumpAndSettle();
    expect(find.textContaining('预算将停用'), findsNothing);

    // 乙类也迁到丙类：丙类已有甲的月度预算，乙类的预算会停用。
    final moreB = find.byKey(ValueKey('cat-top-more-$b'));
    await tester.scrollUntilVisible(
      moreB,
      200,
      scrollable: find.byType(Scrollable).first,
      maxScrolls: 40,
    );
    await tester.tap(moreB);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('cat-action-delete')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(ValueKey('migrate-top-$c')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('migrate-confirm')));
    await tester.pumpAndSettle();
    expect(find.textContaining('「乙类」每月 ¥60.00 的预算将停用。'), findsOneWidget);
    expect(find.textContaining('「甲类」每月'), findsNothing);
    await tester.tap(find.byKey(const ValueKey('category-delete-budget-confirm')));
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const ValueKey('category-done')));
    for (var i = 0; i < 100; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 5)));
      await tester.pump();
      if (find.byType(CategoryManagementPage).evaluate().isEmpty) break;
    }
    await tester.pumpAndSettle();
    expect(find.byType(CategoryManagementPage), findsNothing);
    final active = await budgetRepo.getBudgets();
    expect(active.map((b) => b.id), [budgetA]);
    expect(active.single.categoryId, c);
    final storedB = (await h.db.select(h.db.budgets).get()).firstWhere((b) => b.id == budgetB);
    expect(storedB.deletedAt, isNotNull);
  });

  testWidgets('分类管理：改了不保存直接退出，数据库不变', (tester) async {
    final h = await _pumpApp(tester);
    final router = h.container.read(appRouterProvider);
    final catRepo = h.container.read(categoryRepositoryProvider);
    final before = await catRepo.getCategories(includeHidden: true);
    final meal = before.firstWhere((c) => c.name == '餐饮');

    router.push(AppRoutes.settingsCategoriesPath());
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(ValueKey('cat-top-more-${meal.id}')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('cat-action-rename')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const ValueKey('category-name-field')), '吃吃喝喝');
    await tester.tap(find.byKey(const ValueKey('category-name-confirm')));
    await tester.pumpAndSettle();
    expect(find.text('吃吃喝喝'), findsWidgets);

    await tester.tap(find.byTooltip('返回'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('cat-unsaved-discard')));
    await tester.pumpAndSettle();
    expect(find.byType(CategoryManagementPage), findsNothing);
    final after = await catRepo.getCategories(includeHidden: true);
    expect(after.firstWhere((c) => c.id == meal.id).name, '餐饮');
    expect(after.length, before.length);
  });

  testWidgets('账单标题：无标题显示分类名、详情显示商户；记一笔可填标题并可编辑', (tester) async {
    final h = await _pumpApp(tester);
    final firstId = h.seed.firstBillId;
    final card = find.byKey(ValueKey('bill-$firstId'));
    expect(find.descendant(of: card, matching: find.text('奶茶')), findsOneWidget);
    expect(
      find.descendant(of: card, matching: find.text('喜茶 · 多肉葡萄')),
      findsNothing,
      reason: '商户名不再作为卡片标题',
    );

    // 详情页：标题用分类名，商户单独一行显示。
    await tester.tap(find.descendant(of: card, matching: find.text('奶茶')));
    await tester.pumpAndSettle();
    expect(find.byType(BillDetailPage), findsOneWidget);
    expect(find.byKey(const ValueKey('bill-detail-merchant')), findsOneWidget);
    expect(find.text('喜茶 · 多肉葡萄'), findsOneWidget);
    await tester.tap(find.byTooltip('返回'));
    await tester.pumpAndSettle();

    // 记一笔填写标题「生椰拿铁」。
    final router = h.container.read(appRouterProvider);
    router.push(AppRoutes.billNew);
    await tester.pumpAndSettle();
    final titleField = find.byKey(const ValueKey('add-bill-title-field'));
    expect(titleField, findsOneWidget);
    await tester.enterText(titleField, '生椰拿铁');
    await tester.tap(find.byKey(const ValueKey('keypad-2')));
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('keypad-0')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('保存'));
    for (var i = 0; i < 200; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 5)));
      await tester.pump();
      if (find.byType(AddBillPage).evaluate().isEmpty) break;
    }
    await tester.pumpAndSettle();
    expect(find.byType(AddBillPage), findsNothing);
    final createdRows = await h.db.select(h.db.bills).get();
    final created = createdRows.firstWhere((b) => b.title == '生椰拿铁');
    expect(created.amount, 2000);
    expect(created.merchant, '');
    await _settleUi(tester);
    expect(find.text('生椰拿铁'), findsOneWidget);

    // 点标题进详情 → 编辑账单：标题回填，改成「冰椰拿铁」。
    await tester.tap(find.text('生椰拿铁'));
    await tester.pumpAndSettle();
    expect(find.byType(BillDetailPage), findsOneWidget);
    await tester.tap(find.text('编辑账单'));
    await tester.pumpAndSettle();
    final editField = find.byKey(const ValueKey('add-bill-title-field'));
    expect(tester.widget<TextField>(editField).controller!.text, '生椰拿铁');
    await tester.enterText(editField, '冰椰拿铁');
    await tester.tap(find.text('保存'));
    for (var i = 0; i < 200; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 5)));
      await tester.pump();
      if (find.byType(AddBillPage).evaluate().isEmpty) break;
    }
    await tester.pumpAndSettle();
    final updated = (await h.db.select(h.db.bills).get())
        .firstWhere((b) => b.id == created.id);
    expect(updated.title, '冰椰拿铁');
  });
}

Future<void> _settleUi(WidgetTester tester) async {
  for (var i = 0; i < 4; i++) {
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 30)));
    await tester.pump();
  }
  await tester.pumpAndSettle();
}

/// 等手机那边回话（测试里没有原生实现，也要转一圈才知道）。
Future<void> _realAsync(WidgetTester tester) async {
  await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
  await tester.pumpAndSettle();
}
