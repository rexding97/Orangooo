// 保存主记录和图片要么都成、要么都不成；库存和存钱的读改写不丢更新。
import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image_picker/image_picker.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:chengtuan_ledger/app.dart';
import 'package:chengtuan_ledger/core/router/app_router.dart';
import 'package:chengtuan_ledger/core/services/image_picker_service.dart';
import 'package:chengtuan_ledger/core/theme/theme_controller.dart';
import 'package:chengtuan_ledger/core/widgets/svg_asset_cache.dart';
import 'package:chengtuan_ledger/data/database/app_database.dart';
import 'package:chengtuan_ledger/data/database/tables.dart';
import 'package:chengtuan_ledger/data/media/media_store.dart';
import 'package:chengtuan_ledger/data/providers.dart';
import 'package:chengtuan_ledger/data/repositories/bill_repository.dart';
import 'package:chengtuan_ledger/data/repositories/item_repository.dart';
import 'package:chengtuan_ledger/data/repositories/savings_repository.dart';
import 'package:chengtuan_ledger/data/seed/seed_data.dart';
import 'package:chengtuan_ledger/features/bill_detail/add_refund_page.dart';
import 'package:chengtuan_ledger/features/items/item_edit_page.dart';
import 'package:chengtuan_ledger/features/savings/savings_page.dart';

import 'test_fonts.dart';

final _at = DateTime(2026, 12, 18, 12);

Future<void> _settle(WidgetTester tester) async {
  for (var i = 0; i < 6; i++) {
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
    await tester.pump();
  }
  await tester.pumpAndSettle();
}

Future<void> _waitUntil(WidgetTester tester, bool Function() done) async {
  for (var i = 0; i < 200; i++) {
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
    await tester.pump(const Duration(milliseconds: 20));
    if (done()) break;
  }
  await tester.pump(const Duration(milliseconds: 20));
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

Future<({ProviderContainer container, AppDatabase db})> _pumpApp(
  WidgetTester tester, {
  required ImagePickerService picker,
  Future<void> Function(AppDatabase db)? prepare,
}) async {
  tester.view.physicalSize = const Size(720, 1600);
  tester.view.devicePixelRatio = 2.0;
  addTearDown(tester.view.reset);
  late SharedPreferences prefs;
  late Directory tmp;
  late MediaStore store;
  late AppDatabase db;
  await tester.runAsync(() async {
    SharedPreferences.setMockInitialValues({});
    prefs = await SharedPreferences.getInstance();
    tmp = await Directory.systemTemp.createTemp('save_atomic_');
    store = MediaStore(Directory('${tmp.path}/support'));
    await store.ensureDirectories();
    db = AppDatabase(NativeDatabase.memory(), deviceId: 'atomic-ui');
    await seedIfNeeded(db, now: _at);
    if (prepare != null) await prepare(db);
  });
  final container = ProviderContainer(overrides: [
    sharedPreferencesProvider.overrideWithValue(prefs),
    appDatabaseProvider.overrideWithValue(db),
    mediaStoreProvider.overrideWithValue(store),
    imagePickerServiceProvider.overrideWithValue(picker),
  ]);
  addTearDown(() async {
    container.dispose();
    await db.close();
    try {
      tmp.deleteSync(recursive: true);
    } catch (_) {}
  });
  await tester.pumpWidget(UncontrolledProviderScope(container: container, child: const ChengtuanApp()));
  await _settle(tester);
  return (container: container, db: db);
}

Future<void> _failAttachmentWrites(AppDatabase db) => db.customStatement(
      "CREATE TRIGGER fail_attachment BEFORE INSERT ON attachments "
      "BEGIN SELECT RAISE(ABORT,'attachment_write'); END",
    );

Future<void> _allowAttachmentWrites(AppDatabase db) =>
    db.customStatement('DROP TRIGGER fail_attachment');

int _activeCount(Iterable<dynamic> rows) => rows.where((r) => r.deletedAt == null).length;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('仓储并发读改写', () {
    late AppDatabase db;
    late int ledgerId;

    setUp(() async {
      db = AppDatabase(NativeDatabase.memory(), deviceId: 'atomic');
      addTearDown(db.close);
      await seedIfNeeded(db, now: _at);
      ledgerId = (await db.select(db.ledgers).get()).single.id;
    });

    test('并发两次补货后库存和累计成本等于流水之和', () async {
      final r = ItemRepository(db);
      final id = await r.createItem(
        ledgerId: ledgerId,
        name: '橙子的茶包',
        quantity: 1,
        totalCostCents: 100,
        purchasedAt: _at,
      );
      await Future.wait([
        for (final cents in [200, 300])
          r.addBuy(itemId: id, quantity: 1, amountCents: cents, occurredAt: _at),
      ]);
      final d = (await r.getItemDetail(id))!;
      final buys = d.buyLogs;
      expect(buys, hasLength(3));
      expect(d.item.quantity, buys.fold<int>(0, (s, l) => s + l.deltaQuantity));
      expect(d.item.totalCost, buys.fold<int>(0, (s, l) => s + l.amount));
      expect((d.item.quantity, d.item.totalCost), (3, 600));
    });

    test('并发一次补货和一次使用后库存与流水一致', () async {
      final r = ItemRepository(db);
      final id = await r.createItem(
        ledgerId: ledgerId,
        name: '团子的水杯',
        quantity: 2,
        totalCostCents: 500,
        purchasedAt: _at,
      );
      await Future.wait([
        r.addBuy(itemId: id, quantity: 2, amountCents: 400, occurredAt: _at),
        r.addUse(itemId: id, quantity: 1, occurredAt: _at),
      ]);
      final d = (await r.getItemDetail(id))!;
      expect(d.item.quantity, d.logs.fold<int>(0, (s, l) => s + l.deltaQuantity));
      expect(d.item.totalCost, d.logs.fold<int>(0, (s, l) => s + l.amount));
      expect((d.item.quantity, d.item.totalCost, d.item.usedCount), (3, 900, 1));
    });

    test('并发两次存钱后目标余额等于流水之和', () async {
      final s = SavingsRepository(db);
      final goalId = await s.createGoal(
        ledgerId: ledgerId,
        name: '团子的旅行基金',
        targetAmountCents: 100000,
      );
      final revBefore = (await s.getGoalDetails()).single.goal.rev;
      await Future.wait([
        s.addEntry(goalId: goalId, amountCents: 1200, occurredAt: _at),
        s.addEntry(goalId: goalId, amountCents: 800, occurredAt: _at),
      ]);
      final d = (await s.getGoalDetails()).single;
      expect(d.entries, hasLength(2));
      expect(d.savedCents, d.entries.fold<int>(0, (sum, e) => sum + e.amount));
      expect(d.savedCents, 2000);
      expect(d.goal.rev, revBefore + 2);
    });
  });

  group('改主记录和存图片同一个事务', () {
    setUpAll(() async {
      await loadTestFonts();
      await SvgAssetCache.preload();
    });

    testWidgets('退款页：附件写入失败时整笔回滚，去掉故障后重试恰好一笔带图', (tester) async {
      final imgPath = File('assets/demo/demo_1.png').absolute.path;
      late int billId;
      final h = await _pumpApp(
        tester,
        picker: _FakePicker([imgPath]),
        prepare: (db) async {
          final ledger = (await db.select(db.ledgers).get()).single;
          final cat = (await db.select(db.categories).get())
              .firstWhere((c) => c.parentId != null && c.kind == CategoryKind.expense);
          billId = await BillRepository(db).createBill(
            ledgerId: ledger.id,
            type: BillType.expense,
            amountCents: 10000,
            categoryId: cat.id,
            occurredAt: _at,
            title: '团子的猫粮',
          );
        },
      );
      h.container.read(appRouterProvider).push(AppRoutes.billRefundPath(billId));
      await _settle(tester);
      expect(find.byType(AddRefundPage), findsOneWidget);

      await tester.enterText(find.byKey(const ValueKey('refund-amount-field')), '20');
      await tester.ensureVisible(find.text('添加图片'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('添加图片'));
      await _settle(tester);
      await tester.tap(find.text('从相册多选'));
      await _settle(tester);
      expect(find.textContaining('退款图片 1/10 张'), findsOneWidget);

      await tester.runAsync(() => _failAttachmentWrites(h.db));
      await tester.tap(find.text('保存'));
      await _waitUntil(tester, () => find.textContaining('保存退款失败').evaluate().isNotEmpty);
      expect(find.byType(AddRefundPage), findsOneWidget);
      final refundsAfterFail = await tester.runAsync(() async => _activeCount(await h.db.select(h.db.refunds).get()));
      expect(refundsAfterFail, 0);

      await tester.runAsync(() => _allowAttachmentWrites(h.db));
      await tester.tap(find.text('保存'));
      await _waitUntil(tester, () => find.byType(AddRefundPage).evaluate().isEmpty);
      expect(find.byType(AddRefundPage), findsNothing);
      final (refunds, attachments) = (await tester.runAsync(() async {
        final rs = (await h.db.select(h.db.refunds).get()).where((r) => r.deletedAt == null).toList();
        final atts = (await h.db.select(h.db.attachments).get()).where((a) => a.deletedAt == null).toList();
        return (rs, atts);
      }))!;
      expect(refunds, hasLength(1));
      expect(attachments, hasLength(1));
      expect(attachments.single.ownerType, AttachmentOwnerType.refund);
      expect(attachments.single.ownerId, refunds.single.id);
    });

    testWidgets('物品新建页：附件写入失败时不留下物品，去掉故障后重试一笔带图', (tester) async {
      final imgPath = File('assets/demo/demo_1.png').absolute.path;
      final h = await _pumpApp(tester, picker: _FakePicker([imgPath]));
      h.container.read(appRouterProvider).push(AppRoutes.itemNew);
      await _settle(tester);
      expect(find.byType(ItemEditPage), findsOneWidget);

      await tester.enterText(find.byKey(const ValueKey('item-name-field')), '橙子的水杯');
      await tester.enterText(find.byKey(const ValueKey('item-cost-field')), '20');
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

      await tester.runAsync(() => _failAttachmentWrites(h.db));
      await tester.tap(find.byKey(const ValueKey('item-save')));
      await _waitUntil(tester, () => find.textContaining('保存失败').evaluate().isNotEmpty);
      expect(find.byType(ItemEditPage), findsOneWidget);
      final itemsAfterFail = await tester.runAsync(() async => _activeCount(await h.db.select(h.db.items).get()));
      expect(itemsAfterFail, 0);

      await tester.runAsync(() => _allowAttachmentWrites(h.db));
      await tester.tap(find.byKey(const ValueKey('item-save')));
      await _waitUntil(tester, () => find.byType(ItemEditPage).evaluate().isEmpty);
      expect(find.byType(ItemEditPage), findsNothing);
      final (items, attachments) = (await tester.runAsync(() async {
        final its = (await h.db.select(h.db.items).get()).where((i) => i.deletedAt == null).toList();
        final atts = (await h.db.select(h.db.attachments).get()).where((a) => a.deletedAt == null).toList();
        return (its, atts);
      }))!;
      expect(items, hasLength(1));
      expect(attachments, hasLength(1));
      expect(attachments.single.ownerType, AttachmentOwnerType.item);
      expect(attachments.single.ownerId, items.single.id);
    });

    testWidgets('存钱新建目标：附件写入失败时不留下目标，去掉故障后重试一笔带图', (tester) async {
      final imgPath = File('assets/demo/demo_1.png').absolute.path;
      final h = await _pumpApp(tester, picker: _FakePicker([imgPath]));
      h.container.read(appRouterProvider).push(AppRoutes.settingsSavings);
      await _settle(tester);
      expect(find.byType(SavingsPage), findsOneWidget);

      Future<void> fillGoal() async {
        await tester.enterText(find.byKey(const ValueKey('savings-name-field')), '橙子的旅行基金');
        await tester.enterText(find.byKey(const ValueKey('savings-target-field')), '1000');
        await tester.ensureVisible(find.text('添加图片'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('添加图片'));
        await _settle(tester);
        expect(find.textContaining('目标图片 · 1 张'), findsOneWidget);
      }

      await tester.tap(find.byKey(const ValueKey('savings-add')));
      await _settle(tester);
      await fillGoal();

      await tester.runAsync(() => _failAttachmentWrites(h.db));
      await tester.tap(find.byKey(const ValueKey('savings-goal-save')));
      await _waitUntil(tester, () => find.textContaining('新建目标失败').evaluate().isNotEmpty);
      final goalsAfterFail = await tester.runAsync(() async => _activeCount(await h.db.select(h.db.savingsGoals).get()));
      expect(goalsAfterFail, 0);

      await tester.runAsync(() => _allowAttachmentWrites(h.db));
      await tester.tap(find.byKey(const ValueKey('savings-add')));
      await _settle(tester);
      await fillGoal();
      await tester.tap(find.byKey(const ValueKey('savings-goal-save')));
      await _waitUntil(tester, () => find.textContaining('已新建存钱目标').evaluate().isNotEmpty);
      final (goals, attachments) = (await tester.runAsync(() async {
        final gs = (await h.db.select(h.db.savingsGoals).get()).where((g) => g.deletedAt == null).toList();
        final atts = (await h.db.select(h.db.attachments).get()).where((a) => a.deletedAt == null).toList();
        return (gs, atts);
      }))!;
      expect(goals, hasLength(1));
      expect(attachments, hasLength(1));
      expect(attachments.single.ownerType, AttachmentOwnerType.savingsGoal);
      expect(attachments.single.ownerId, goals.single.id);
    });
  });
}
