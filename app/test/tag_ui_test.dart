import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:chengtuan_ledger/data/ledgers/ledger_contracts.dart';
import 'package:chengtuan_ledger/data/ledgers/ledger_providers.dart';
import 'package:chengtuan_ledger/app.dart';
import 'package:chengtuan_ledger/core/router/app_router.dart';
import 'package:chengtuan_ledger/core/theme/theme_controller.dart';
import 'package:chengtuan_ledger/core/utils/tag_color.dart';
import 'package:chengtuan_ledger/core/utils/tag_style.dart';
import 'package:chengtuan_ledger/core/widgets/svg_asset_cache.dart';
import 'package:chengtuan_ledger/data/database/app_database.dart';
import 'package:chengtuan_ledger/data/database/tables.dart';
import 'package:chengtuan_ledger/data/media/media_store.dart';
import 'package:chengtuan_ledger/data/providers.dart';
import 'package:chengtuan_ledger/data/repositories/bill_repository.dart';
import 'package:chengtuan_ledger/data/repositories/refund_repository.dart';
import 'package:chengtuan_ledger/data/repositories/tag_repository.dart';
import 'package:chengtuan_ledger/data/seed/seed_data.dart';
import 'package:chengtuan_ledger/features/add_bill/add_bill_page.dart';
import 'package:chengtuan_ledger/features/tags/tag_detail_page.dart';
import 'package:chengtuan_ledger/features/tags/tag_management_page.dart';

import 'test_fonts.dart';
import 'ledger_ui_fakes.dart';

class _TagHarness {
  _TagHarness({
    required this.container,
    required this.db,
    required this.store,
    required this.tmpDir,
  });

  final ProviderContainer container;
  final AppDatabase db;
  final MediaStore store;
  final Directory tmpDir;
}

Future<_TagHarness> _pumpTagApp(
  WidgetTester tester, {
  Future<void> Function(AppDatabase db, MediaStore store)? prepare,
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
    tmpDir = await Directory.systemTemp.createTemp('chengtuan_tag_ui_');
    store = MediaStore(Directory('${tmpDir.path}/support'));
    await store.ensureDirectories();
    db = AppDatabase(NativeDatabase.memory(), deviceId: 'device-tag-ui');
    await seedIfNeeded(db, now: DateTime(2026, 12, 1));
    if (prepare != null) await prepare(db, store);
  });

  final container = ProviderContainer(
    overrides: [
      sharedPreferencesProvider.overrideWithValue(prefs),
      appDatabaseProvider.overrideWithValue(db),
      mediaStoreProvider.overrideWithValue(store),
      ledgerManagerProvider.overrideWithValue(FakeLedgerManager([testLedger('main', '家')])),
      syncBackendProvider.overrideWithValue(FakeBackend(LedgerMode.local)),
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

  await tester.pumpWidget(
    UncontrolledProviderScope(
      container: container,
      child: const ChengtuanApp(),
    ),
  );
  await tester.pumpAndSettle(const Duration(milliseconds: 100));
  await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 120)));
  await tester.pumpAndSettle(const Duration(milliseconds: 100));

  return _TagHarness(container: container, db: db, store: store, tmpDir: tmpDir);
}

Future<void> _settle(WidgetTester tester, [int rounds = 3]) async {
  for (var i = 0; i < rounds; i++) {
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 30)));
    await tester.pump();
  }
  await tester.pumpAndSettle();
}

Future<int> _createBill(
  AppDatabase db, {
  required String merchant,
  required int cents,
  List<int> tagIds = const [],
  DateTime? occurredAt,
}) async {
  final ledger = (await db.select(db.ledgers).get()).first;
  final cat = (await db.select(db.categories).get())
      .firstWhere((c) => c.name == '奶茶' && c.kind == CategoryKind.expense);
  final now = DateTime.now();
  return BillRepository(db).createBill(
    ledgerId: ledger.id,
    type: BillType.expense,
    amountCents: cents,
    categoryId: cat.id,
    account: '微信支付',
    occurredAt: occurredAt ?? DateTime(now.year, now.month, 15, 12),
    merchant: merchant,
    title: merchant,
    tagIds: tagIds,
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    await loadTestFonts();
    await SvgAssetCache.preload();
  });

  testWidgets('记一笔：标签按一级分组，一级和二级都能选，新标签可选父级', (tester) async {
    late int parentId;
    late int milkTeaId;
    late int travelId;
    final h = await _pumpTagApp(tester, prepare: (db, store) async {
      final ledger = (await db.select(db.ledgers).get()).first;
      final repo = TagRepository(db);
      parentId = await repo.createTag(ledgerId: ledger.id, name: '饮食');
      milkTeaId = await repo.createTag(ledgerId: ledger.id, name: '奶茶', parentId: parentId);
      await repo.createTag(ledgerId: ledger.id, name: '咖啡', parentId: parentId);
      travelId = await repo.createTag(ledgerId: ledger.id, name: '旅行');
    });

    final router = h.container.read(appRouterProvider);
    router.push(AppRoutes.billNew);
    await tester.pumpAndSettle();

    // 金额 18。
    await tester.tap(find.byKey(const ValueKey('keypad-1')));
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('keypad-8')));
    await tester.pumpAndSettle();

    // 标签区是紧凑的「选择标签」入口，点开弹层后按一级分组切换、二级标签平铺。
    await tester.ensureVisible(find.byKey(const ValueKey('add-bill-tags-open')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('add-bill-tags-open')));
    await tester.pumpAndSettle();

    // 一级分组 Tab 和分组下的父标签、子标签都在。
    expect(find.byKey(ValueKey('tag-toggle-group-$parentId')), findsOneWidget);
    expect(find.byKey(ValueKey('tag-toggle-group-$travelId')), findsOneWidget);
    expect(find.byKey(ValueKey('tag-toggle-$parentId')), findsOneWidget);
    expect(find.byKey(ValueKey('tag-toggle-$milkTeaId')), findsOneWidget);

    // 切换一级分组：只显示该分组下的标签。
    await tester.tap(find.byKey(ValueKey('tag-toggle-group-$travelId')));
    await tester.pumpAndSettle();
    expect(find.byKey(ValueKey('tag-toggle-$travelId')), findsOneWidget);
    expect(find.byKey(ValueKey('tag-toggle-$milkTeaId')), findsNothing);
    await tester.tap(find.byKey(ValueKey('tag-toggle-group-$parentId')));
    await tester.pumpAndSettle();

    // 搜索标签：按名字过滤，跨分组平铺显示。
    await tester.enterText(find.byKey(const ValueKey('tag-toggle-search')), '奶茶');
    await tester.pumpAndSettle();
    expect(find.byKey(ValueKey('tag-toggle-$milkTeaId')), findsOneWidget);
    expect(find.byKey(ValueKey('tag-toggle-group-$parentId')), findsNothing);
    await tester.enterText(find.byKey(const ValueKey('tag-toggle-search')), '');
    await tester.pumpAndSettle();

    // 一级标签本身和二级标签都能选中。
    await tester.tap(find.byKey(ValueKey('tag-toggle-$parentId')));
    await tester.pump();
    await tester.tap(find.byKey(ValueKey('tag-toggle-$milkTeaId')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('add-bill-tags-confirm')));
    await tester.pumpAndSettle();
    expect(find.byKey(ValueKey('selected-tag-$parentId')), findsOneWidget);
    expect(find.byKey(ValueKey('selected-tag-$milkTeaId')), findsOneWidget);

    // 在记一笔页新建二级标签「甜品」，父级选「饮食」。
    await tester.ensureVisible(find.byKey(const ValueKey('add-tag-button')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('add-tag-button')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const ValueKey('new-tag-name-field')), '甜品');
    await tester.tap(find.byKey(ValueKey('new-tag-parent-$parentId')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('new-tag-confirm')));
    await tester.pumpAndSettle();
    final tags = await TagRepository(h.db).getTags();
    final dessert = tags.firstWhere((t) => t.name == '甜品');
    expect(dessert.parentId, parentId);
    expect(find.byKey(ValueKey('selected-tag-${dessert.id}')), findsOneWidget);

    // 再打开弹层，新建的二级标签出现在父分组下。
    await tester.tap(find.byKey(const ValueKey('add-bill-tags-open')));
    await tester.pumpAndSettle();
    expect(find.byKey(ValueKey('tag-toggle-${dessert.id}')), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('add-bill-tags-confirm')));
    await tester.pumpAndSettle();

    await tester.tap(find.text('保存'));
    for (var i = 0; i < 300; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 5)));
      await tester.pump();
      if (find.byType(AddBillPage).evaluate().isEmpty) break;
    }
    await tester.pumpAndSettle();
    expect(find.byType(AddBillPage), findsNothing);

    final bill = (await h.db.select(h.db.bills).get()).single;
    final billTags = await TagRepository(h.db).getTagsForBill(bill.id);
    expect(billTags.map((t) => t.name).toSet(), {'饮食', '奶茶', '甜品'});
  });

  testWidgets('记一笔：标签弹层内新建标签自动挂在当前分组并选中', (tester) async {
    late int parentId;
    final h = await _pumpTagApp(tester, prepare: (db, store) async {
      final ledger = (await db.select(db.ledgers).get()).first;
      final repo = TagRepository(db);
      parentId = await repo.createTag(ledgerId: ledger.id, name: '饮食');
      await repo.createTag(ledgerId: ledger.id, name: '奶茶', parentId: parentId);
      await repo.createTag(ledgerId: ledger.id, name: '旅行');
    });
    final router = h.container.read(appRouterProvider);
    router.push(AppRoutes.billNew);
    await tester.pumpAndSettle();

    await tester.ensureVisible(find.byKey(const ValueKey('add-bill-tags-open')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('add-bill-tags-open')));
    await tester.pumpAndSettle();

    // 当前分组默认是第一个一级标签「饮食」，弹层内新建会自动预选它作为父级。
    await tester.tap(find.byKey(const ValueKey('tag-toggle-create')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const ValueKey('new-tag-name-field')), '甜品');
    await tester.tap(find.byKey(const ValueKey('new-tag-confirm')));
    await tester.pumpAndSettle();
    final dessert = (await TagRepository(h.db).getTags()).firstWhere((t) => t.name == '甜品');
    expect(dessert.parentId, parentId);

    // 新建后自动选中并出现在当前分组下。
    expect(find.byKey(ValueKey('tag-toggle-${dessert.id}')), findsOneWidget);
    expect(find.textContaining('已选 1 个标签'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('add-bill-tags-confirm')));
    await tester.pumpAndSettle();
    expect(find.byKey(ValueKey('selected-tag-${dessert.id}')), findsOneWidget);
  });

  testWidgets('主页标签筛选：选一级包含二级标签的账单，选二级只看该标签', (tester) async {
    late int parentId;
    late int coffeeId;
    await _pumpTagApp(tester, prepare: (db, store) async {
      final ledger = (await db.select(db.ledgers).get()).first;
      final repo = TagRepository(db);
      parentId = await repo.createTag(ledgerId: ledger.id, name: '饮食');
      await repo.createTag(ledgerId: ledger.id, name: '奶茶', parentId: parentId);
      coffeeId = await repo.createTag(ledgerId: ledger.id, name: '咖啡', parentId: parentId);
      await _createBill(db, merchant: '父标签账单', cents: 1100, tagIds: [parentId]);
      await _createBill(db, merchant: '子标签账单', cents: 2200, tagIds: [coffeeId]);
      await _createBill(db, merchant: '无标签账单', cents: 3300);
    });

    expect(find.text('父标签账单'), findsOneWidget);
    expect(find.text('子标签账单'), findsOneWidget);
    expect(find.text('无标签账单'), findsOneWidget);

    // 选一级标签：包含父标签账单和二级标签账单，排除无标签账单。
    await tester.tap(find.byKey(ValueKey('tag-filter-$parentId')));
    await _settle(tester);
    expect(find.text('父标签账单'), findsOneWidget);
    expect(find.text('子标签账单'), findsOneWidget);
    expect(find.text('无标签账单'), findsNothing);
    expect(find.byKey(ValueKey('tag-filter-parent-all-$parentId')), findsOneWidget);

    // 选二级标签：只看子标签账单。
    await tester.tap(find.byKey(ValueKey('tag-filter-$coffeeId')));
    await _settle(tester);
    expect(find.text('子标签账单'), findsOneWidget);
    expect(find.text('父标签账单'), findsNothing);

    // 切回一级（含二级）。
    await tester.tap(find.byKey(ValueKey('tag-filter-parent-all-$parentId')));
    await _settle(tester);
    expect(find.text('父标签账单'), findsOneWidget);
    expect(find.text('子标签账单'), findsOneWidget);

    // 全部标签：三笔都显示。
    await tester.tap(find.byKey(const ValueKey('tag-filter-all')));
    await _settle(tester);
    expect(find.text('父标签账单'), findsOneWidget);
    expect(find.text('子标签账单'), findsOneWidget);
    expect(find.text('无标签账单'), findsOneWidget);
  });

  testWidgets('标签管理：设置入口、新建一级/二级、删除一级可移走或一并删除', (tester) async {
    final h = await _pumpTagApp(tester);
    final router = h.container.read(appRouterProvider);
    router.push(AppRoutes.settings);
    await tester.pumpAndSettle();
    final entry = find.byKey(const ValueKey('settings-tags'));
    expect(entry, findsOneWidget);
    await tester.ensureVisible(entry);
    await tester.pumpAndSettle();
    await tester.tap(entry);
    await tester.pumpAndSettle();
    expect(find.byType(TagManagementPage), findsOneWidget);

    // 新建一级标签「饮食」。
    await tester.tap(find.byKey(const ValueKey('add-top-tag-button')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const ValueKey('tag-name-field')), '饮食');
    await tester.tap(find.byKey(const ValueKey('tag-name-confirm')));
    await tester.pumpAndSettle();
    var tags = await TagRepository(h.db).getTags();
    final parent = tags.firstWhere((t) => t.name == '饮食');
    expect(find.byKey(ValueKey('tag-row-${parent.id}')), findsOneWidget);

    // 点标签 → 新建二级标签「奶茶」。
    await tester.tap(find.byKey(ValueKey('tag-actions-${parent.id}')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('新建二级标签'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const ValueKey('tag-name-field')), '奶茶');
    await tester.tap(find.byKey(const ValueKey('tag-name-confirm')));
    await tester.pumpAndSettle();
    tags = await TagRepository(h.db).getTags();
    final child = tags.firstWhere((t) => t.name == '奶茶');
    expect(child.parentId, parent.id);
    expect(find.byKey(ValueKey('tag-row-${child.id}')), findsOneWidget);

    // 删除一级标签 → 选「移走二级再删」：父标签删除，子标签变成一级。
    await tester.tap(find.byKey(ValueKey('tag-actions-${parent.id}')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('删除标签'));
    await tester.pumpAndSettle();
    expect(find.text('删除一级标签「饮食」？'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('tag-delete-promote')));
    await tester.pumpAndSettle();
    tags = await TagRepository(h.db).getTags();
    expect(tags.any((t) => t.id == parent.id), isFalse);
    expect(tags.firstWhere((t) => t.id == child.id).parentId, isNull);
    expect(find.byKey(ValueKey('tag-row-${parent.id}')), findsNothing);
    expect(find.byKey(ValueKey('tag-row-${child.id}')), findsOneWidget);

    // 直接准备一对父子，再选「一并删除」。
    final ledger = (await h.db.select(h.db.ledgers).get()).first;
    final repo = TagRepository(h.db);
    final parent2 = await repo.createTag(ledgerId: ledger.id, name: '周末');
    final child2 = await repo.createTag(ledgerId: ledger.id, name: '电影', parentId: parent2);
    await _settle(tester);
    await tester.tap(find.byKey(ValueKey('tag-actions-$parent2')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('删除标签'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('tag-delete-cascade')));
    await tester.pumpAndSettle();
    final rawTags = await h.db.select(h.db.tags).get();
    expect(rawTags.firstWhere((t) => t.id == parent2).deletedAt, isNotNull);
    expect(rawTags.firstWhere((t) => t.id == child2).deletedAt, isNotNull);
  });

  testWidgets('标签管理：长按拖动一级标签重新排序', (tester) async {
    late int tagA;
    late int tagB;
    late int tagC;
    final h = await _pumpTagApp(tester, prepare: (db, store) async {
      final ledger = (await db.select(db.ledgers).get()).first;
      final repo = TagRepository(db);
      tagA = await repo.createTag(ledgerId: ledger.id, name: '甲');
      tagB = await repo.createTag(ledgerId: ledger.id, name: '乙');
      tagC = await repo.createTag(ledgerId: ledger.id, name: '丙');
    });
    final router = h.container.read(appRouterProvider);
    router.push(AppRoutes.settingsTags);
    await tester.pumpAndSettle();
    expect(find.byKey(ValueKey('tag-row-$tagC')), findsOneWidget);

    final from = tester.getCenter(find.byKey(ValueKey('tag-row-$tagC')));
    final to = tester.getCenter(find.byKey(ValueKey('tag-row-$tagA')));
    final g = await tester.startGesture(from);
    await tester.pump(const Duration(milliseconds: 320));
    for (var i = 1; i <= 12; i++) {
      await g.moveTo(Offset.lerp(from, to, i / 12)!);
      await tester.pump(const Duration(milliseconds: 16));
    }
    await g.up();
    await tester.pumpAndSettle();
    await _settle(tester, 1);
    final tops = (await TagRepository(h.db).getTags()).where((t) => t.parentId == null).toList();
    expect(tops.map((t) => t.id).toList(), [tagC, tagA, tagB]);
  });

  testWidgets('标签管理：二级标签可拖到另一个一级标签，也可用「移动到…」菜单', (tester) async {
    late int parentA;
    late int parentB;
    late int childA;
    final h = await _pumpTagApp(tester, prepare: (db, store) async {
      final ledger = (await db.select(db.ledgers).get()).first;
      final repo = TagRepository(db);
      parentA = await repo.createTag(ledgerId: ledger.id, name: '饮食');
      parentB = await repo.createTag(ledgerId: ledger.id, name: '日常');
      childA = await repo.createTag(ledgerId: ledger.id, name: '奶茶', parentId: parentA);
      await repo.createTag(ledgerId: ledger.id, name: '咖啡', parentId: parentA);
    });
    final router = h.container.read(appRouterProvider);
    router.push(AppRoutes.settingsTags);
    await tester.pumpAndSettle();
    expect(find.byKey(ValueKey('tag-row-$childA')), findsOneWidget);

    // 长按二级标签「奶茶」拖到一级标签「日常」上 → 改挂过去。
    final from = tester.getCenter(find.byKey(ValueKey('tag-row-$childA')));
    final to = tester.getCenter(find.byKey(ValueKey('tag-row-$parentB')));
    final g = await tester.startGesture(from);
    await tester.pump(const Duration(milliseconds: 320));
    for (var i = 1; i <= 12; i++) {
      await g.moveTo(Offset.lerp(from, to, i / 12)!);
      await tester.pump(const Duration(milliseconds: 16));
    }
    await g.up();
    await tester.pumpAndSettle();
    await _settle(tester, 1);
    var tags = await TagRepository(h.db).getTags();
    expect(tags.firstWhere((t) => t.id == childA).parentId, parentB);

    // 备用菜单：把「奶茶」移动到「饮食」下。
    await tester.tap(find.byKey(ValueKey('tag-actions-$childA')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('tag-move-menu')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(ValueKey('tag-move-to-$parentA')));
    await tester.pumpAndSettle();
    await _settle(tester, 1);
    tags = await TagRepository(h.db).getTags();
    expect(tags.firstWhere((t) => t.id == childA).parentId, parentA);

    // 菜单：移为一级标签。
    await tester.tap(find.byKey(ValueKey('tag-actions-$childA')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('tag-move-menu')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('tag-move-to-top')));
    await tester.pumpAndSettle();
    await _settle(tester, 1);
    tags = await TagRepository(h.db).getTags();
    expect(tags.firstWhere((t) => t.id == childA).parentId, isNull);
  });

  testWidgets('标签详情：概览按净额扣退款与已报销，一级含二级账单，本月/全部切换', (tester) async {
    late int parentId;
    late int childId;
    final h = await _pumpTagApp(tester, prepare: (db, store) async {
      final ledger = (await db.select(db.ledgers).get()).first;
      final repo = TagRepository(db);
      parentId = await repo.createTag(ledgerId: ledger.id, name: '饮食');
      childId = await repo.createTag(ledgerId: ledger.id, name: '奶茶', parentId: parentId);
      final now = DateTime.now();
      final childBillId = await _createBill(
        db,
        merchant: '奶茶账单',
        cents: 1200,
        tagIds: [childId],
      );
      await RefundRepository(db).addRefund(
        billId: childBillId,
        amountCents: 200,
        occurredAt: DateTime(now.year, now.month, 15, 13),
        reason: '少料',
      );
      final parentBillId = await _createBill(
        db,
        merchant: '父标签账单',
        cents: 500,
        tagIds: [parentId],
      );
      await BillRepository(db).updateReimbursement(
        billId: parentBillId,
        status: ReimburseStatus.done,
        reimbursedCents: 100,
        reimbursedAt: DateTime(now.year, now.month, 16, 10),
        reimburseNote: '报销',
      );
      await _createBill(
        db,
        merchant: '去年账单',
        cents: 200,
        tagIds: [childId],
        occurredAt: DateTime(2024, 1, 15, 12),
      );
    });
    final router = h.container.read(appRouterProvider);
    router.push(AppRoutes.settingsTags);
    await tester.pumpAndSettle();
    // 在标签管理里点一级标签 → 进入标签详情。
    await tester.tap(find.byKey(ValueKey('tag-row-$parentId')));
    await tester.pumpAndSettle();
    expect(find.byType(TagDetailPage), findsOneWidget);
    expect(find.textContaining('饮食'), findsWidgets);
    expect(find.text('奶茶账单'), findsOneWidget);
    expect(find.text('父标签账单'), findsOneWidget);
    expect(find.text('去年账单'), findsNothing);
    // 本月：净额 1000 + 400 = 1400，结余 -1400。
    expect(
      tester.widget<Text>(find.byKey(const ValueKey('collection-expense'))).data,
      '¥14.00',
    );
    expect(
      tester.widget<Text>(find.byKey(const ValueKey('collection-balance'))).data,
      '-¥14.00',
    );
    // 全部：加上去年 200 → 1600。
    await tester.tap(find.byKey(const ValueKey('collection-range-all')));
    await _settle(tester);
    expect(find.text('去年账单'), findsOneWidget);
    expect(
      tester.widget<Text>(find.byKey(const ValueKey('collection-expense'))).data,
      '¥16.00',
    );
  });

  test('标签表情样式：字前后都有表情，预置和自建标签都有；配色稳定', () {
    expect(tagLabel('淘宝'), '🛒淘宝🛒');
    expect(tagLabel('小明', parentName: '使用成员'), '${tagGroupEmoji['使用成员']}小明${tagGroupEmoji['使用成员']}');
    expect(tagLabel('喜茶'), '🧋喜茶🧋');
    final custom = tagLabel('我的新标签');
    expect(custom.endsWith('我的新标签${tagEmoji('我的新标签')}'), isTrue);
    expect(tagEmoji('我的新标签'), isNotEmpty);
    expect(tagColorIndex('淘宝'), tagColorIndex('淘宝'));
    expect(tagColorIndex('淘宝'), isNot(tagColorIndex('京东')));
  });

  testWidgets('记一笔：分类在最上面，账户在中间，标签在下面且显示表情和自适应宽度', (tester) async {
    late int parentId;
    late int shortId;
    late int longId;
    final h = await _pumpTagApp(tester, prepare: (db, store) async {
      final ledger = (await db.select(db.ledgers).get()).first;
      final repo = TagRepository(db);
      parentId = await repo.createTag(ledgerId: ledger.id, name: '饮食');
      shortId = await repo.createTag(ledgerId: ledger.id, name: '茶', parentId: parentId);
      longId = await repo.createTag(ledgerId: ledger.id, name: '新加坡斯味洛鲜奶茶', parentId: parentId);
    });
    final router = h.container.read(appRouterProvider);
    router.push(AppRoutes.billNew);
    await tester.pumpAndSettle();

    final catY = tester.getTopLeft(find.byKey(const ValueKey('add-bill-category-section'))).dy;
    final metaY = tester.getTopLeft(find.byKey(const ValueKey('add-bill-meta-section'))).dy;
    final tagsY = tester.getTopLeft(find.byKey(const ValueKey('add-bill-tags-section'))).dy;
    expect(catY, lessThan(metaY));
    expect(metaY, lessThan(tagsY));

    // 打开标签弹层：一级、二级标签都显示彩色表情胶囊，宽度随文字自适应。
    await tester.ensureVisible(find.byKey(const ValueKey('add-bill-tags-open')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('add-bill-tags-open')));
    await tester.pumpAndSettle();
    expect(find.text(tagLabel('饮食')), findsOneWidget);
    expect(find.text(tagLabel('茶', parentName: '饮食')), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('add-bill-tags-confirm')));
    await tester.pumpAndSettle();

    // 标签长度随文字变化，不统一等宽。
    router.push(AppRoutes.settingsTags);
    await tester.pumpAndSettle();
    final shortW = tester.getSize(find.byKey(ValueKey('tag-row-$shortId'))).width;
    final longW = tester.getSize(find.byKey(ValueKey('tag-row-$longId'))).width;
    expect(longW, greaterThan(shortW));
  });

  testWidgets('标签管理：重命名时可以同时修改表情，保存后列表显示新表情', (tester) async {
    late int tagId;
    final h = await _pumpTagApp(tester, prepare: (db, store) async {
      final ledger = (await db.select(db.ledgers).get()).first;
      tagId = await TagRepository(db).createTag(
        ledgerId: ledger.id,
        name: '饮食',
        emoji: '🍜',
      );
    });
    final router = h.container.read(appRouterProvider);
    router.push(AppRoutes.settingsTags);
    await tester.pumpAndSettle();
    expect(find.text('🍜饮食🍜'), findsOneWidget);

    await tester.tap(find.byKey(ValueKey('tag-actions-$tagId')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('重命名'));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('tag-emoji-field')), findsOneWidget);

    await tester.enterText(find.byKey(const ValueKey('tag-name-field')), '美食');
    await tester.enterText(find.byKey(const ValueKey('tag-emoji-field')), '🍣');
    await tester.ensureVisible(find.byKey(const ValueKey('tag-color-field')));
    await tester.enterText(find.byKey(const ValueKey('tag-color-field')), '#123456');
    await tester.pumpAndSettle();
    expect(find.text('🍣美食🍣'), findsWidgets);
    await tester.tap(find.byKey(const ValueKey('tag-name-confirm')));
    await tester.pumpAndSettle();
    await _settle(tester, 2);

    var tags = await TagRepository(h.db).getTags();
    var updated = tags.firstWhere((t) => t.id == tagId);
    expect(updated.name, '美食');
    expect(updated.emoji, '🍣');
    expect(updated.color, '#123456');
    expect(find.text('🍣美食🍣'), findsOneWidget);

    // 再打开重命名，快捷表情也可以一键替换。
    await tester.tap(find.byKey(ValueKey('tag-actions-$tagId')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('重命名'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('tag-emoji-choice-0')));
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('tag-name-confirm')));
    await tester.pumpAndSettle();
    await _settle(tester, 2);
    final after = (await TagRepository(h.db).getTags()).firstWhere((t) => t.id == tagId);
    expect(after.emoji, isNotEmpty);
    expect(after.emoji, isNot('🍣'));
    expect(after.color, '#123456');

    // 快捷色块「换颜色」也能改自定义颜色。
    await tester.tap(find.byKey(ValueKey('tag-actions-$tagId')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('tag-color-menu')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('tag-color-5')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('tag-color-confirm')));
    await tester.pumpAndSettle();
    await _settle(tester, 2);
    final recolored = (await TagRepository(h.db).getTags()).firstWhere((t) => t.id == tagId);
    expect(recolored.color, '#4FC3F7');
  });

  testWidgets('记一笔：选中的标签有勾选标记和「已选标签」汇总，点汇总可取消', (tester) async {
    late int parentId;
    late int childId;
    final h = await _pumpTagApp(tester, prepare: (db, store) async {
      final ledger = (await db.select(db.ledgers).get()).first;
      final repo = TagRepository(db);
      parentId = await repo.createTag(ledgerId: ledger.id, name: '饮食', emoji: '🍜');
      childId = await repo.createTag(
        ledgerId: ledger.id,
        name: '奶茶',
        parentId: parentId,
        emoji: '🧋',
        color: '#FF8A80',
      );
    });
    final router = h.container.read(appRouterProvider);
    router.push(AppRoutes.billNew);
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('add-bill-selected-tags')), findsNothing);
    expect(find.byKey(const ValueKey('add-bill-tags-open')), findsOneWidget);

    // 打开标签弹层，一级和二级都可选，选中后有勾选标记。
    await tester.ensureVisible(find.byKey(const ValueKey('add-bill-tags-open')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('add-bill-tags-open')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(ValueKey('tag-toggle-$parentId')));
    await tester.pumpAndSettle();
    expect(
      find.descendant(
        of: find.byKey(ValueKey('tag-toggle-$parentId')),
        matching: find.byIcon(Icons.check_circle_rounded),
      ),
      findsOneWidget,
    );
    await tester.tap(find.byKey(ValueKey('tag-toggle-$childId')));
    await tester.pumpAndSettle();
    expect(find.textContaining('已选 2 个标签'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('add-bill-tags-confirm')));
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('add-bill-selected-tags')), findsOneWidget);
    expect(find.byKey(ValueKey('selected-tag-$parentId')), findsOneWidget);
    expect(find.byKey(ValueKey('selected-tag-$childId')), findsOneWidget);
    expect(find.textContaining('已选 2 个标签'), findsOneWidget);

    // 在汇总里点一下取消「奶茶」。
    await tester.ensureVisible(find.byKey(ValueKey('selected-tag-$childId')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(ValueKey('selected-tag-$childId')));
    await tester.pumpAndSettle();
    expect(find.byKey(ValueKey('selected-tag-$childId')), findsNothing);
    expect(find.byKey(ValueKey('selected-tag-$parentId')), findsOneWidget);
    expect(find.textContaining('已选 1 个标签'), findsOneWidget);
  });

  test('标签自定义颜色：规范化与配色解析', () {
    expect(normalizeTagColorHex('#ff8a80'), '#FF8A80');
    expect(normalizeTagColorHex('4fc3f7'), '#4FC3F7');
    expect(normalizeTagColorHex('oops'), '');
    expect(normalizeTagColorHex(''), '');
    expect(parseTagColor('#FF8A80'), const Color(0xFFFF8A80));
    expect(parseTagColor('bad'), isNull);
  });
}
