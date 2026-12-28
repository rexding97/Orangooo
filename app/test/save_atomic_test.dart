// 保存主记录和图片要么都成、要么都不成；库存和存钱的读改写不丢更新。
import 'dart:async';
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
import 'package:chengtuan_ledger/data/backup/ledger_backup.dart';
import 'package:chengtuan_ledger/data/repositories/models.dart';
import 'package:chengtuan_ledger/data/database/tables.dart';
import 'package:chengtuan_ledger/data/media/media_store.dart';
import 'package:chengtuan_ledger/data/providers.dart';
import 'package:chengtuan_ledger/data/repositories/attachment_repository.dart';
import 'package:chengtuan_ledger/data/repositories/bill_repository.dart';
import 'package:chengtuan_ledger/data/repositories/refund_repository.dart';
import 'package:chengtuan_ledger/data/repositories/item_repository.dart';
import 'package:chengtuan_ledger/data/repositories/savings_repository.dart';
import 'package:chengtuan_ledger/data/repositories/tag_repository.dart';
import 'package:chengtuan_ledger/data/seed/seed_data.dart';
import 'package:chengtuan_ledger/features/bill_detail/add_refund_page.dart';
import 'package:chengtuan_ledger/features/items/item_edit_page.dart';
import 'package:chengtuan_ledger/features/savings/savings_page.dart';

import 'package:chengtuan_ledger/features/add_bill/add_bill_page.dart';
import 'package:chengtuan_ledger/data/repositories/ledger_repository.dart';

import 'package:chengtuan_ledger/sync/sync_engine.dart';
import 'test_fonts.dart';

class _DelayedLedger extends LedgerRepository {
  _DelayedLedger(super.db);
  final gate = Completer<void>();
  int calls = 0;

  @override
  Future<Ledger> getDefaultLedger() async {
    calls++;
    await gate.future;
    return super.getDefaultLedger();
  }
}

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
  LedgerRepository Function(AppDatabase)? ledger,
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
    if (ledger != null) ledgerRepositoryProvider.overrideWithValue(ledger(db)),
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

    test('同一账本同时取两次六十元，百元余额只允许一次成功', () async {
      final repo = SavingsRepository(db);
      final id = await repo.createGoal(ledgerId: ledgerId, name: '橙子的车票', targetAmountCents: 20000);
      await repo.addEntry(goalId: id, amountCents: 10000, occurredAt: _at);
      final before = (await repo.getGoalDetails()).single.goal.rev;
      Future<bool> withdraw() async {
        try {
          await repo.addEntry(goalId: id, amountCents: -6000, occurredAt: _at);
          return true;
        } on StateError catch (e) {
          expect(e.message, contains('余额不足'));
          return false;
        }
      }
      final outcomes = await Future.wait([withdraw(), withdraw()]);
      final goal = (await repo.getGoalDetails()).single;
      expect(goal.savedCents, 4000);
      expect(outcomes.where((ok) => ok), hasLength(1));
      expect(goal.entries, hasLength(2));
      expect(goal.goal.rev, before + 1);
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

    for (final copy in [false, true]) {
      testWidgets('转账${copy ? '复制' : '编辑'}只改标题，保留类型、账户和空分类，备份仍为转账', (tester) async {
        late int id;
        final h = await _pumpApp(tester, picker: _FakePicker([]), prepare: (db) async {
          id = await BillRepository(db).createBill(
            ledgerId: (await db.select(db.ledgers).getSingle()).id,
            type: BillType.transfer, amountCents: 10000, occurredAt: _at, title: '原转账', account: '备用金',
          );
        });
        h.container.read(appRouterProvider).push(copy ? AppRoutes.billCopyPath(id) : AppRoutes.billEditPath(id));
        await _settle(tester);
        await tester.enterText(find.byKey(const ValueKey('add-bill-title-field')), '修改后的转账');
        await tester.pumpAndSettle();
        await tester.tap(find.text('保存').first);
        await _settle(tester);
        final entries = await BillRepository(h.db).getAllItems();
        expect(entries, hasLength(copy ? 2 : 1));
        final after = entries.singleWhere((e) => e.bill.title == '修改后的转账').bill;
        expect((after.type, after.amount, after.categoryId, after.accountId, after.account),
            (BillType.transfer, 10000, null, null, '备用金'));
        final summary = summarizeBillItems(entries);
        expect((summary.expenseNetCents, summary.incomeCents), (0, 0));
        final backup = await LedgerBackupService(db: h.db, mediaStore: h.container.read(mediaStoreProvider)).read();
        expect(backup.all.singleWhere((r) => r.uuid == after.uuid).data['type'], 'transfer');
      });
    }

    for (final type in ['账单', '退款', '物品', '存钱目标', '账单图片', '账单标签']) {
      testWidgets('$type 编辑中记录改变，旧表单不能覆盖新内容或增加待同步记录', (tester) async {
        late int id;
        late int billId;
        final h = await _pumpApp(tester, picker: _FakePicker([]), prepare: (db) async {
          final ledger = (await db.select(db.ledgers).getSingle()).id;
          if (type == '物品') {
            id = await ItemRepository(db).createItem(
              ledgerId: ledger, name: '茶杯', quantity: 1, totalCostCents: 100, purchasedAt: _at,
            );
          } else if (type == '存钱目标') {
            id = await SavingsRepository(db).createGoal(ledgerId: ledger, name: '旅行', targetAmountCents: 5000);
          } else {
            final category = (await db.select(db.categories).get()).firstWhere(
              (c) => c.parentId != null && c.kind == CategoryKind.expense,
            );
            billId = await BillRepository(db).createBill(
              ledgerId: ledger, type: BillType.expense, amountCents: 10000, occurredAt: _at,
              categoryId: category.id, title: '早餐',
            );
            id = type.startsWith('账单') ? billId : await RefundRepository(db).addRefund(
              billId: billId, amountCents: 1000, occurredAt: _at, reason: '退款',
            );
          }
        });
        final db = h.db;
        final router = h.container.read(appRouterProvider);
        router.push(switch (type) {
          '物品' => AppRoutes.itemEditPath(id),
          '存钱目标' => AppRoutes.settingsSavings,
          '退款' => AppRoutes.billRefundPath(billId, edit: id),
          _ => AppRoutes.billEditPath(id),
        });
        await _settle(tester);
        if (type == '存钱目标') {
          await tester.tap(find.byKey(ValueKey('savings-more-$id')));
          await _settle(tester);
          await tester.tap(find.byKey(const ValueKey('savings-action-edit')));
          await _settle(tester);
        }
        final field = find.byKey(ValueKey(switch (type) {
          '物品' => 'item-name-field',
          '存钱目标' => 'savings-name-field',
          '退款' => 'refund-reason-field',
          _ => 'add-bill-title-field',
        }));
        await tester.enterText(field, '我的修改');
        await tester.pumpAndSettle();
        final table = switch (type) {
          '物品' => 'items', '存钱目标' => 'savings_goals', '退款' => 'refunds', _ => 'bills',
        };
        if (type == '物品') {
          await ItemRepository(db).addBuy(itemId: id, quantity: 2, amountCents: 200, occurredAt: _at);
        } else if (type == '账单图片') {
          await AttachmentRepository(db).addAttachment(
            ownerType: AttachmentOwnerType.bill, ownerId: id,
            sha256: 'demo', originalPath: 'demo', thumbPath: 'thumb',
          );
        } else if (type == '账单标签') {
          final tag = await TagRepository(db).createTag(
            ledgerId: (await db.select(db.ledgers).getSingle()).id, name: '早餐标签',
          );
          await db.into(db.billTags).insert(BillTagsCompanion.insert(
            uuid: 'other-link', billId: id, tagId: tag, createdAt: _at, updatedAt: _at,
          ));
        } else {
          // 另一端的修订号可能与本地相同。
          final column = type == '退款' ? 'reason' : 'note';
          await db.customStatement("UPDATE $table SET $column = '同步后', device_id = 'other' WHERE id = ?", [id]);
        }
        await db.customStatement('DELETE FROM sync_outbox');
        Future<String> snapshot() async {
          final row = await db.customSelect('SELECT * FROM $table WHERE id = $id').getSingle();
          final logs = await db.select(db.itemLogs).get();
          final queue = await db.customSelect('SELECT * FROM sync_outbox').get();
          final links = await db.select(db.billTags).get();
          final images = await db.select(db.attachments).get();
          return [row.data, logs, links, images, queue.length].toString();
        }
        final before = await snapshot();
        await tester.tap(find.text('保存').first);
        await _settle(tester);
        expect(await snapshot(), before);
        expect(find.textContaining('重新打开'), findsOneWidget);
        expect(tester.widget<TextField>(field).controller!.text, '我的修改');
      });
    }

    testWidgets('首页删除弹窗打开后新增退款，旧确认保留账单和退款', (tester) async {
      late int id;
      final h = await _pumpApp(tester, picker: _FakePicker([]), prepare: (db) async {
        id = await BillRepository(db).createBill(
          ledgerId: (await db.select(db.ledgers).getSingle()).id,
          type: BillType.expense, amountCents: 1000, occurredAt: DateTime.now(), title: '橙子早餐',
        );
      });
      await tester.longPress(find.text('橙子早餐'));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('batch-action-delete')));
      await _settle(tester);
      await RefundRepository(h.db).addRefund(billId: id, amountCents: 300, occurredAt: _at);
      await h.db.customStatement('DELETE FROM sync_outbox');
      await tester.tap(find.byKey(const ValueKey('batch-delete-confirm')));
      await _settle(tester);
      final detail = await BillRepository(h.db).getBillDetail(id);
      expect(detail?.netAmountCents, 700);
      expect(await h.db.customSelect('SELECT * FROM sync_outbox').get(), isEmpty);
      expect(find.textContaining('重新确认'), findsOneWidget);
    });

    testWidgets('首页旧撤销不能复活恢复后再次删除的账单', (tester) async {
      late int id;
      final h = await _pumpApp(tester, picker: _FakePicker([]), prepare: (db) async {
        id = await BillRepository(db).createBill(
          ledgerId: (await db.select(db.ledgers).getSingle()).id,
          type: BillType.expense, amountCents: 100, occurredAt: DateTime.now(), title: '橙子早餐',
        );
      });
      await tester.longPress(find.text('橙子早餐'));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('batch-action-delete')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('batch-delete-confirm')));
      await _settle(tester);
      final repo = BillRepository(h.db);
      expect(await repo.restoreBills([id]), 1);
      await repo.softDeleteBill(id);
      await tester.tap(find.text('撤销'));
      await _settle(tester);
      expect(await tester.runAsync(() => repo.getBill(id)), isNull);
    });

    testWidgets('物品保存等待期间连点和返回都不打断本次提交', (tester) async {
      late _DelayedLedger ledger;
      final h = await _pumpApp(tester, picker: _FakePicker([]), ledger: (db) => ledger = _DelayedLedger(db));
      h.container.read(appRouterProvider).push(AppRoutes.itemNew);
      await _settle(tester);
      await tester.enterText(find.byKey(const ValueKey('item-name-field')), '团子的茶杯');
      final before = ledger.calls;
      final save = find.byKey(const ValueKey('item-save'));
      await tester.tap(save);
      await tester.tap(save);
      await tester.pump();
      expect(ledger.calls, before + 1);
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(find.byType(ItemEditPage), findsOneWidget);
      ledger.gate.complete();
      await _settle(tester);
      expect(find.byType(ItemEditPage), findsNothing);
      expect(await tester.runAsync(() async => (await h.db.select(h.db.items).get()).length), 1);
    });

    for (final callback in ['来源通知', '原图处理']) {
      testWidgets('账单提交后$callback回调异常不提示重新保存', (tester) async {
        final h = await _pumpApp(tester, picker: _FakePicker([]));
        final context = h.container.read(appRouterProvider).routerDelegate.navigatorKey.currentContext!;
        Navigator.of(context).push(MaterialPageRoute<bool>(builder: (_) => AddBillPage(
          onCreated: callback == '来源通知' ? (_) => throw StateError('模拟回调中断') : null,
          onTrash: callback == '原图处理' ? (_) => throw StateError('模拟原图处理失败') : null,
        )));
        await _settle(tester);
        await tester.tap(find.byKey(const ValueKey('keypad-1')));
        await tester.pumpAndSettle();
        await tester.tap(find.text('保存'));
        await _settle(tester);
        expect(await tester.runAsync(() async => (await h.db.select(h.db.bills).get()).length), 1);
        expect(find.textContaining('保存失败'), findsNothing);
        expect(find.textContaining('账单已保存'), findsOneWidget);
        expect(find.byType(AddBillPage), findsNothing);
      });
    }

    testWidgets('存入写入失败保留金额和备注，重试只记一次', (tester) async {
      late int id;
      final h = await _pumpApp(tester, picker: _FakePicker([]), prepare: (db) async {
        final ledger = await db.select(db.ledgers).getSingle();
        id = await SavingsRepository(db).createGoal(ledgerId: ledger.id, name: '橙子', targetAmountCents: 5000);
        await db.customStatement("CREATE TRIGGER fail_entry BEFORE INSERT ON savings_entries "
            "BEGIN SELECT RAISE(ABORT,'entry_write'); END");
      });
      h.container.read(appRouterProvider).push(AppRoutes.settingsSavings);
      await _settle(tester);
      await tester.tap(find.byKey(ValueKey('savings-deposit-$id')));
      await _settle(tester);
      await tester.enterText(find.byKey(const ValueKey('savings-entry-amount')), '12');
      await tester.enterText(find.byKey(const ValueKey('savings-entry-note')), '早餐');
      final save = find.byKey(const ValueKey('savings-entry-save'));
      await tester.tap(save);
      await _settle(tester);
      expect(find.text('早餐'), findsOneWidget);
      expect(find.textContaining('entry_write'), findsNothing);
      expect(await tester.runAsync(() async => (await h.db.select(h.db.savingsEntries).get()).length), 0);
      await tester.runAsync(() => h.db.customStatement('DROP TRIGGER fail_entry'));
      await tester.tap(save);
      await tester.tap(save);
      await _settle(tester);
      final row = await tester.runAsync(() => h.db.select(h.db.savingsEntries).getSingle());
      expect((row!.amount, row.note), (1200, '早餐'));
      expect(save, findsNothing);
    });

    testWidgets('切换账本卸载旧界面后，迟到的物品保存不写入任一账本', (tester) async {
      late _DelayedLedger ledger;
      final old = await _pumpApp(tester, picker: _FakePicker([]), ledger: (db) => ledger = _DelayedLedger(db));
      old.container.read(appRouterProvider).push(AppRoutes.itemNew);
      await _settle(tester);
      await tester.enterText(find.byKey(const ValueKey('item-name-field')), '团子的茶杯');
      final before = ledger.calls;
      await tester.tap(find.byKey(const ValueKey('item-save')));
      await tester.pump();
      expect(ledger.calls, before + 1);
      await tester.pumpWidget(const SizedBox());
      final next = await _pumpApp(tester, picker: _FakePicker([]));
      ledger.gate.complete();
      await _settle(tester);
      for (final db in [old.db, next.db]) {
        expect(await tester.runAsync(() async => (await db.select(db.items).get()).length), 0);
      }
    });

    testWidgets('取款时按最新余额提示限额，改为可取余额后一次成功', (tester) async {
      late int id;
      final h = await _pumpApp(tester, picker: _FakePicker([]), prepare: (db) async {
        final ledger = await db.select(db.ledgers).getSingle();
        final repo = SavingsRepository(db);
        id = await repo.createGoal(ledgerId: ledger.id, name: '车票', targetAmountCents: 50000);
        await repo.addEntry(goalId: id, amountCents: 10000, occurredAt: _at);
      });
      h.container.read(appRouterProvider).push(AppRoutes.settingsSavings);
      await _settle(tester);
      await tester.tap(find.byKey(ValueKey('savings-withdraw-$id')));
      await _settle(tester);
      final amount = find.byKey(const ValueKey('savings-entry-amount'));
      final save = find.byKey(const ValueKey('savings-entry-save'));
      await tester.enterText(amount, '60');
      final repo = SavingsRepository(h.db);
      await tester.runAsync(() => repo.addEntry(goalId: id, amountCents: -6000, occurredAt: _at));
      await tester.tap(save);
      await _settle(tester);
      expect(find.text('最多能取出 ¥40.00'), findsOneWidget);
      await tester.enterText(amount, '40');
      await tester.tap(save);
      await _settle(tester);
      final goal = (await tester.runAsync(repo.getGoalDetails))!.single;
      expect((goal.savedCents, goal.entries.length), (0, 3));
    });

    testWidgets('删除流水遇到数据库错误保留原记录，重试后才消失', (tester) async {
      late int id;
      final h = await _pumpApp(tester, picker: _FakePicker([]), prepare: (db) async {
        final ledger = await db.select(db.ledgers).getSingle();
        final repo = SavingsRepository(db);
        id = await repo.createGoal(ledgerId: ledger.id, name: '橙子', targetAmountCents: 5000);
        await repo.addEntry(goalId: id, amountCents: 1200, occurredAt: _at);
        await db.customStatement("CREATE TRIGGER fail_delete BEFORE UPDATE ON savings_entries "
            "BEGIN SELECT RAISE(ABORT,'delete_write'); END");
      });
      h.container.read(appRouterProvider).push(AppRoutes.settingsSavings);
      await _settle(tester);
      await tester.tap(find.byKey(ValueKey('savings-entries-$id')));
      await _settle(tester);
      final remove = find.byTooltip('删除这条记录');
      await tester.tap(remove);
      await _settle(tester);
      expect(tester.takeException(), isNull);
      expect(find.textContaining('删除失败'), findsOneWidget);
      final repo = SavingsRepository(h.db);
      expect((await tester.runAsync(repo.getGoalDetails))!.single.savedCents, 1200);
      await tester.runAsync(() => h.db.customStatement('DROP TRIGGER fail_delete'));
      await tester.tap(remove);
      await _settle(tester);
      expect((await tester.runAsync(repo.getGoalDetails))!.single.savedCents, 0);
      expect(remove, findsNothing);
    });

    testWidgets('编辑存钱目标失败时保留新值，重试更新原目标', (tester) async {
      late int id;
      final h = await _pumpApp(tester, picker: _FakePicker([]), prepare: (db) async {
        final ledger = await db.select(db.ledgers).getSingle();
        id = await SavingsRepository(db).createGoal(ledgerId: ledger.id, name: '旅行', targetAmountCents: 5000);
        await db.customStatement("CREATE TRIGGER fail_edit BEFORE UPDATE ON savings_goals "
            "BEGIN SELECT RAISE(ABORT,'edit_write'); END");
      });
      h.container.read(appRouterProvider).push(AppRoutes.settingsSavings);
      await _settle(tester);
      await tester.tap(find.byKey(ValueKey('savings-more-$id')));
      await _settle(tester);
      await tester.tap(find.byKey(const ValueKey('savings-action-edit')));
      await _settle(tester);
      await tester.enterText(find.byKey(const ValueKey('savings-name-field')), '海边旅行');
      final save = find.byKey(const ValueKey('savings-goal-save'));
      await tester.tap(save);
      await _settle(tester);
      expect(find.text('海边旅行'), findsOneWidget);
      expect(find.textContaining('保存目标失败'), findsOneWidget);
      final goals = h.db.select(h.db.savingsGoals);
      expect((await tester.runAsync(goals.getSingle))!.name, '旅行');
      await tester.runAsync(() => h.db.customStatement('DROP TRIGGER fail_edit'));
      await tester.tap(save);
      await _settle(tester);
      final goal = (await tester.runAsync(goals.getSingle))!;
      expect((goal.id, goal.name), (id, '海边旅行'));
      expect(save, findsNothing);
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
      expect(find.text('橙子的旅行基金'), findsOneWidget);
      expect(find.textContaining('目标图片 · 1 张'), findsOneWidget);
      expect(find.textContaining('attachment_write'), findsNothing);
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

  // 自己的推送原样回来：和真实同步一样，先出队再应用。
  Future<void> echo(AppDatabase db, MediaStore store) async {
    final engine = SyncEngine(db: db, mediaStore: store);
    final sent = await engine.pendingRecords();
    await engine.clearPushed(sent);
    await engine.applyRemoteRecords(sent, keepLocalPending: true);
  }

  Future<({ProviderContainer container, AppDatabase db, int id})> openShared(WidgetTester tester) async {
    late int id;
    final h = await _pumpApp(tester, picker: _FakePicker([]), prepare: (db) async {
      final category = (await db.select(db.categories).get()).firstWhere((c) => c.parentId != null && c.kind == CategoryKind.expense);
      id = await BillRepository(db).createBill(
        ledgerId: (await db.select(db.ledgers).getSingle()).id, type: BillType.expense, amountCents: 10000,
        occurredAt: _at, categoryId: category.id, title: '早餐',
      );
      // 对方手机记的
      await db.customStatement("UPDATE bills SET device_id='partner', created_at=created_at-100, updated_at=updated_at-100 WHERE id=$id");
      await db.customStatement('DELETE FROM sync_outbox');
      await BillRepository(db).updateTexts(id, merchant: '刚改过一次');
    });
    return (container: h.container, db: h.db, id: id);
  }

  testWidgets('编辑期间自己上次修改的同步回声到达，仍能保存', (tester) async {
    final h = await openShared(tester);
    h.container.read(appRouterProvider).push(AppRoutes.billEditPath(h.id));
    await _settle(tester);
    await tester.enterText(find.byKey(const ValueKey('add-bill-title-field')), '新标题');
    await tester.runAsync(() => echo(h.db, h.container.read(mediaStoreProvider)));
    await _settle(tester);
    await tester.tap(find.text('保存').first);
    await _settle(tester);
    expect((await BillRepository(h.db).getBill(h.id))!.title, '新标题');
  });
}
