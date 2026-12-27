import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:chengtuan_ledger/app.dart';
import 'package:image_picker/image_picker.dart';
import 'package:chengtuan_ledger/core/router/app_router.dart';
import 'package:chengtuan_ledger/core/services/image_picker_service.dart';
import 'package:chengtuan_ledger/core/theme/theme_controller.dart';
import 'package:chengtuan_ledger/core/widgets/svg_asset_cache.dart';
import 'package:chengtuan_ledger/data/database/app_database.dart';
import 'package:chengtuan_ledger/data/database/tables.dart';
import 'package:chengtuan_ledger/data/media/media_store.dart';
import 'package:chengtuan_ledger/data/providers.dart';
import 'package:chengtuan_ledger/data/repositories/item_repository.dart';
import 'package:chengtuan_ledger/data/seed/seed_data.dart';
import 'package:chengtuan_ledger/features/items/item_detail_page.dart';
import 'package:chengtuan_ledger/features/items/item_edit_page.dart';
import 'package:chengtuan_ledger/features/items/items_page.dart';

import 'test_fonts.dart';

Future<void> _settle(WidgetTester tester, [int rounds = 6]) async {
  for (var i = 0; i < rounds; i++) {
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
    await tester.pump();
  }
  await tester.pumpAndSettle();
}

Future<({ProviderContainer container, AppDatabase db, Directory dir})> _pumpApp(
  WidgetTester tester, {
  ImagePickerService? picker,
}) async {
  tester.view.physicalSize = const Size(780, 1688);
  tester.view.devicePixelRatio = 2.0;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  late SharedPreferences prefs;
  late Directory tmpDir;
  late MediaStore store;
  late AppDatabase db;
  await tester.runAsync(() async {
    SharedPreferences.setMockInitialValues({});
    prefs = await SharedPreferences.getInstance();
    tmpDir = await Directory.systemTemp.createTemp('chengtuan_items_');
    store = MediaStore(Directory('${tmpDir.path}/support'));
    await store.ensureDirectories();
    db = AppDatabase(NativeDatabase.memory(), deviceId: 'device-items');
    await seedIfNeeded(db, now: DateTime(2026, 12, 1));
  });
  final container = ProviderContainer(overrides: [
    sharedPreferencesProvider.overrideWithValue(prefs),
    appDatabaseProvider.overrideWithValue(db),
    mediaStoreProvider.overrideWithValue(store),
    if (picker != null) imagePickerServiceProvider.overrideWithValue(picker),
  ]);
  addTearDown(() async {
    container.dispose();
    await db.close();
    if (tmpDir.existsSync()) {
      try {
        tmpDir.deleteSync(recursive: true);
      } catch (_) {}
    }
  });
  await tester.pumpWidget(
    UncontrolledProviderScope(container: container, child: const ChengtuanApp()),
  );
  await tester.pumpAndSettle(const Duration(milliseconds: 100));
  await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 120)));
  await tester.pumpAndSettle(const Duration(milliseconds: 100));
  return (container: container, db: db, dir: tmpDir);
}

class _FakePicker implements ImagePickerService {
  _FakePicker(this.paths);
  final List<String> paths;

  @override
  Future<List<XFile>> pickMultiple({int? limit}) async {
    final n = limit == null ? paths.length : (paths.length < limit ? paths.length : limit);
    return [for (var i = 0; i < n; i++) XFile(paths[i])];
  }

  @override
  Future<XFile?> pickFromCamera() async => null;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    await loadTestFonts();
    await SvgAssetCache.preload();
  });

  test('物品仓库：默认类型、买入/使用日志、次均与日均成本、删除', () async {
    final db = AppDatabase(NativeDatabase.memory(), deviceId: 'test');
    addTearDown(db.close);
    await seedIfNeeded(db, now: DateTime(2026, 12, 1));
    await seedDefaultItemTypes(db);
    await seedDefaultItemTypes(db); // 幂等
    final repo = ItemRepository(db);
    final types = await repo.getTypes();
    expect(types.map((t) => t.name), defaultItemTypes);
    // 时间戳必须是秒（不能用毫秒，否则同步会被服务端判 invalid_record）。
    for (final t in types) {
      expect(t.createdAt.millisecondsSinceEpoch ~/ 1000, lessThan(100000000000));
      expect(t.updatedAt.millisecondsSinceEpoch ~/ 1000, lessThan(100000000000));
    }
    final diaper = types.firstWhere((t) => t.name == '纸尿裤');
    final ledger = (await db.select(db.ledgers).get()).first;
    final now = DateTime.now();

    final id = await repo.createItem(
      ledgerId: ledger.id,
      typeId: diaper.id,
      name: '好奇小森林纸尿裤',
      brand: '好奇',
      spec: 'S码 4-8kg',
      unit: '片',
      quantity: 197,
      totalCostCents: 24088,
      purchasedAt: now,
      channel: '淘宝',
      location: '婴儿房',
    );
    var detail = (await repo.getItemDetail(id))!;
    expect(detail.logs.single.kind, 'create');
    expect(detail.logs.single.deltaQuantity, 197);
    expect(detail.perUseCents, 24088);
    expect(detail.averageCents, 24088 ~/ 197);

    await repo.addBuy(
      itemId: id,
      quantity: 2,
      amountCents: 500,
      occurredAt: now,
      note: '补货',
    );
    detail = (await repo.getItemDetail(id))!;
    expect(detail.item.quantity, 199);
    expect(detail.item.totalCost, 24588);
    expect(detail.logs.first.kind, 'buy');
    expect(detail.logs.first.unitPrice, 250);

    await repo.addUse(itemId: id, quantity: 1, occurredAt: now, note: '换尿布');
    detail = (await repo.getItemDetail(id))!;
    expect(detail.item.quantity, 198);
    expect(detail.item.usedCount, 1);
    expect(detail.perUseCents, 24588);
    expect(detail.useLogs.single.deltaQuantity, -1);

    // 按天统计：已陪伴 65 天，日均成本约 3.62。
    final bottleId = await repo.createItem(
      ledgerId: ledger.id,
      typeId: types.firstWhere((t) => t.name == '奶瓶').id,
      name: '世喜奶瓶',
      unit: '个',
      quantity: 2,
      totalCostCents: 23543,
      purchasedAt: now.subtract(const Duration(days: 65)),
      trackingMode: 'days',
      targetCostCents: 500,
    );
    final bottle = (await repo.getItemDetail(bottleId))!;
    expect(bottle.usesDays, isTrue);
    expect(bottle.companionDays, 65);
    expect(bottle.perDayCents, 23543 ~/ 65);
    expect(bottle.targetProgress, 1.0);

    // 修改与删除。
    await repo.updateItem(
      id: id,
      typeId: diaper.id,
      name: '好奇小森林纸尿裤（改）',
      quantity: 200,
      totalCostCents: 25000,
      purchasedAt: now,
    );
    detail = (await repo.getItemDetail(id))!;
    expect(detail.item.name, '好奇小森林纸尿裤（改）');
    expect(detail.logs.first.kind, 'adjust');
    await repo.deleteItem(id);
    expect(await repo.getItemDetail(id), isNull);
    final logs = await db.select(db.itemLogs).get();
    expect(logs.where((l) => l.itemId == id).every((l) => l.deletedAt != null), isTrue);

    // 类型管理：重命名、新增、删除（物品变未分类）、排序。
    await repo.renameType(diaper.id, '尿不湿');
    expect((await repo.getTypes()).any((t) => t.name == '尿不湿'), isTrue);
    final newTypeId = await repo.createType(ledgerId: ledger.id, name: '玩具');
    expect((await repo.getTypes()).any((t) => t.id == newTypeId), isTrue);
    await repo.deleteType(types.firstWhere((t) => t.name == '奶瓶').id);
    expect((await repo.getItemDetail(bottleId))!.item.typeId, isNull);
  });

  testWidgets('物品页：类型标签、添加物品、卡片统计与详情买入/使用、类型管理', (tester) async {
    final h = await _pumpApp(tester);
    final router = h.container.read(appRouterProvider);
    router.push(AppRoutes.settingsItems);
    await _settle(tester);
    expect(find.byType(ItemsPage), findsOneWidget);
    final types = await tester.runAsync(() => ItemRepository(h.db).getTypes());
    expect(types!.length, defaultItemTypes.length);
    expect(find.byKey(const ValueKey('item-type-tab-all')), findsOneWidget);

    // 类型管理：新增「玩具」。
    await tester.tap(find.byKey(const ValueKey('items-manage-types')));
    await tester.pumpAndSettle();
    expect(find.text('类型管理'), findsWidgets);
    await tester.tap(find.byKey(const ValueKey('item-type-add')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const ValueKey('item-type-new-field')), '玩具');
    await tester.tap(find.byKey(const ValueKey('item-type-new-save')));
    await _settle(tester);
    expect((await h.db.select(h.db.itemTypes).get()).any((t) => t.name == '玩具'), isTrue);
    await tester.tap(find.byKey(const ValueKey('item-types-done')));
    await tester.pumpAndSettle();

    // 新增物品。
    await tester.tap(find.byKey(const ValueKey('items-add')));
    await tester.pumpAndSettle();
    expect(find.byType(ItemEditPage), findsOneWidget);
    await tester.enterText(find.byKey(const ValueKey('item-name-field')), '好奇小森林纸尿裤');
    await tester.enterText(find.byKey(const ValueKey('item-qty-field')), '197');
    await tester.enterText(find.byKey(const ValueKey('item-unit-field')), '片');
    await tester.enterText(find.byKey(const ValueKey('item-cost-field')), '240.88');
    await tester.enterText(find.byKey(const ValueKey('item-channel-field')), '淘宝');
    await tester.enterText(find.byKey(const ValueKey('item-location-field')), '婴儿房');
    final diaper = types.firstWhere((t) => t.name == '纸尿裤');
    await tester.ensureVisible(find.byKey(ValueKey('item-type-option-${diaper.id}')));
    await tester.tap(find.byKey(ValueKey('item-type-option-${diaper.id}')));
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('item-save')));
    await _settle(tester);
    expect(find.byType(ItemsPage), findsOneWidget);
    final item = (await h.db.select(h.db.items).get()).single;
    expect(item.name, '好奇小森林纸尿裤');
    expect(item.quantity, 197);
    expect(item.unit, '片');
    expect(item.totalCost, 24088);
    await _settle(tester);

    expect(tester.widget<Text>(find.byKey(const ValueKey('items-total-cost'))).data, '¥240.88');
    expect(find.byKey(ValueKey('item-card-${item.id}')), findsOneWidget);
    expect(
      tester.widget<Text>(find.byKey(ValueKey('item-status-${item.id}'))).data,
      '已使用 0 次 · 197片',
    );
    expect(
      tester.widget<Text>(find.byKey(ValueKey('item-percost-${item.id}'))).data,
      '¥240.88/次',
    );

    // 进入详情。
    await tester.tap(find.byKey(ValueKey('item-card-${item.id}')));
    await _settle(tester);
    expect(find.byType(ItemDetailPage), findsOneWidget);
    expect(tester.widget<Text>(find.byKey(const ValueKey('item-detail-total'))).data, '¥240.88');
    expect(tester.widget<Text>(find.byKey(const ValueKey('item-detail-qty'))).data, '197片');
    expect(tester.widget<Text>(find.byKey(const ValueKey('item-detail-uses'))).data, '0 次');

    // 买入 2 片 ¥10。
    await tester.tap(find.byKey(const ValueKey('item-action-buy')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const ValueKey('item-buy-qty')), '2');
    await tester.enterText(find.byKey(const ValueKey('item-buy-amount')), '10');
    await tester.tap(find.byKey(const ValueKey('item-buy-save')));
    await _settle(tester);
    expect(tester.widget<Text>(find.byKey(const ValueKey('item-detail-total'))).data, '¥250.88');
    expect(tester.widget<Text>(find.byKey(const ValueKey('item-detail-qty'))).data, '199片');

    // 使用 1 片。
    await tester.tap(find.byKey(const ValueKey('item-action-use')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('item-use-save')));
    await _settle(tester);
    expect(tester.widget<Text>(find.byKey(const ValueKey('item-detail-qty'))).data, '198片');
    expect(tester.widget<Text>(find.byKey(const ValueKey('item-detail-uses'))).data, '1 次');

    await tester.tap(find.byKey(const ValueKey('item-tab-uses')));
    await _settle(tester);
    expect(find.textContaining('-1片'), findsWidgets);
  });

  test('物品类型旧时间戳修复：毫秒折算成秒并重新进同步队列', () async {
    final db = AppDatabase(NativeDatabase.memory(), deviceId: 'test');
    addTearDown(db.close);
    await seedIfNeeded(db, now: DateTime(2026, 12, 1));
    await seedDefaultItemTypes(db);
    final repo = ItemRepository(db);
    final first = (await repo.getTypes()).first;
    final badMs = DateTime(2026, 12, 19, 10).millisecondsSinceEpoch;
    await db.customStatement(
      'UPDATE item_types SET created_at = ?, updated_at = ? WHERE id = ?',
      [badMs, badMs, first.id],
    );
    await db.customStatement('DELETE FROM sync_outbox');
    await seedDefaultItemTypes(db);
    final fixed = (await repo.getTypes()).firstWhere((t) => t.id == first.id);
    expect(fixed.updatedAt.millisecondsSinceEpoch ~/ 1000, lessThan(100000000000));
    expect(fixed.createdAt.millisecondsSinceEpoch ~/ 1000, lessThan(100000000000));
    final outbox = await db.select(db.syncOutbox).get();
    expect(outbox.any((o) => o.tableKey == 'item_types' && o.rowUuid == first.uuid), isTrue);
  });

  testWidgets('物品：编辑页可添加图片附件，详情页显示缩略图', (tester) async {
    final imgPath = File('assets/demo/demo_1.png').absolute.path;
    final h = await _pumpApp(tester, picker: _FakePicker([imgPath]));
    final router = h.container.read(appRouterProvider);
    router.push(AppRoutes.items);
    await _settle(tester);
    await tester.tap(find.byKey(const ValueKey('items-add')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const ValueKey('item-name-field')), '带图物品');
    await tester.enterText(find.byKey(const ValueKey('item-cost-field')), '12.5');
    await tester.scrollUntilVisible(
      find.byKey(const ValueKey('item-images-editor')),
      300,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(
      find.text('添加图片'),
      200,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('添加图片'));
    await _settle(tester);
    expect(find.textContaining('物品图片 · 1 张'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('item-save')));
    for (var i = 0; i < 200; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
      await tester.pump();
      if (find.byType(ItemEditPage).evaluate().isEmpty) break;
    }
    await _settle(tester);
    final item = (await h.db.select(h.db.items).get()).single;
    final atts = (await h.db.select(h.db.attachments).get())
        .where((a) => a.deletedAt == null)
        .toList();
    expect(atts.length, 1);
    expect(atts.single.ownerType, AttachmentOwnerType.item);
    expect(atts.single.ownerId, item.id);
    await _settle(tester);
    await tester.tap(find.byKey(ValueKey('item-card-${item.id}')));
    await _settle(tester);
    expect(find.byKey(const ValueKey('attachment-thumb-0')), findsOneWidget);
  });

  testWidgets('物品详情：手动改花费的调整记录带金额，可增可减', (tester) async {
    final h = await _pumpApp(tester);
    late int id;
    await tester.runAsync(() async {
      final repo = ItemRepository(h.db);
      final ledger = (await h.db.select(h.db.ledgers).get()).first;
      id = await repo.createItem(
        ledgerId: ledger.id,
        name: '茶包',
        quantity: 1,
        totalCostCents: 500,
        purchasedAt: DateTime(2026, 12, 1),
      );
      for (final cents in [800, 700]) {
        await repo.updateItem(
          id: id,
          name: '茶包',
          totalCostCents: cents,
          purchasedAt: DateTime(2026, 12, 1),
        );
      }
    });
    h.container.read(appRouterProvider).push(AppRoutes.itemDetailPath(id));
    await _settle(tester);
    expect(find.text('物品日志 3'), findsOneWidget);
    await tester.scrollUntilVisible(
      find.text('+¥3.00'),
      200,
      scrollable: find.byType(Scrollable).first,
    );
    expect(find.textContaining('调整花费'), findsNWidgets(2));
    expect(find.text('-¥1.00'), findsOneWidget);
    expect(find.text('+0件'), findsNothing);
  });
}
