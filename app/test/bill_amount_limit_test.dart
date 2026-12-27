// 本机写入后一直满足「有效退款合计 + 已报销金额 ≤ 账单金额」：仓储、助手和编辑页。
import 'dart:io';

import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:chengtuan_ledger/ai/agent_actions.dart';
import 'package:chengtuan_ledger/ai/assistant_api.dart';
import 'package:chengtuan_ledger/app.dart';
import 'package:chengtuan_ledger/core/router/app_router.dart';
import 'package:chengtuan_ledger/core/theme/theme_controller.dart';
import 'package:chengtuan_ledger/core/widgets/svg_asset_cache.dart';
import 'package:chengtuan_ledger/data/database/app_database.dart';
import 'package:chengtuan_ledger/data/database/tables.dart';
import 'package:chengtuan_ledger/data/media/media_store.dart';
import 'package:chengtuan_ledger/data/providers.dart';
import 'package:chengtuan_ledger/data/repositories/bill_repository.dart';
import 'package:chengtuan_ledger/data/repositories/refund_repository.dart';
import 'package:chengtuan_ledger/data/seed/seed_data.dart';
import 'package:chengtuan_ledger/features/add_bill/add_bill_page.dart';

import 'test_fonts.dart';

final _at = DateTime(2026, 12, 18, 12);

Future<int> _bill(AppDatabase db, {int cents = 10000}) async {
  final ledger = await db.select(db.ledgers).getSingle();
  final cat = (await db.select(db.categories).get())
      .firstWhere((c) => c.parentId != null && c.kind == CategoryKind.expense);
  return BillRepository(db).createBill(
    ledgerId: ledger.id,
    type: BillType.expense,
    amountCents: cents,
    categoryId: cat.id,
    occurredAt: _at,
    title: '团子的猫粮',
    note: '原备注',
  );
}

Future<void> _edit(AppDatabase db, int id, int cents, {String note = '原备注', int? categoryId}) async {
  final bill = (await BillRepository(db).getBill(id))!;
  await BillRepository(db).updateBill(
    id: id,
    type: bill.type,
    amountCents: cents,
    categoryId: categoryId ?? bill.categoryId,
    account: bill.account,
    occurredAt: bill.occurredAt,
    note: note,
    merchant: bill.merchant,
  );
}

Future<int> _refund(AppDatabase db, int id, int cents) =>
    RefundRepository(db).addRefund(billId: id, amountCents: cents, occurredAt: _at);

Future<void> _reimburse(AppDatabase db, int id, int cents) => BillRepository(db)
    .updateReimbursement(billId: id, status: ReimburseStatus.done, reimbursedCents: cents);

/// 绕过仓储直接写，模拟多端同步留下的超额账单。
Future<void> _forceAmount(AppDatabase db, int id, int cents) =>
    (db.update(db.bills)..where((b) => b.id.equals(id))).write(BillsCompanion(amount: Value(cents)));

Future<bool> _accepted(Future<Object?> write) async {
  try {
    await write;
    return true;
  } on RefundLimitError {
    return false;
  } on ArgumentError {
    return false;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('仓储和助手', () {
    late AppDatabase db;
    late BillRepository bills;
    late RefundRepository refunds;
    late AgentActionExecutor agent;

    setUp(() async {
      db = AppDatabase(NativeDatabase.memory(), deviceId: 'limit');
      addTearDown(db.close);
      await seedIfNeeded(db, now: _at);
      bills = BillRepository(db);
      refunds = RefundRepository(db);
      agent = AgentActionExecutor(db);
    });

    Future<AgentPreparedAction> prepare(String name, Map<String, dynamic> args) => agent.prepare(
          AgentAction(id: name, name: name, risk: agentActionRisk(name), arguments: args),
        );
    final refused = throwsA(isA<AgentActionException>());

    test('并发两次退款只成一次', () async {
      final id = await _bill(db);
      final ok = await Future.wait([_accepted(_refund(db, id, 6000)), _accepted(_refund(db, id, 6000))]);
      expect(ok.where((v) => v), hasLength(1));
      expect((await refunds.getRefunds(id)).map((r) => r.amount), [6000]);
    });

    test('并发改大两笔退款只成一次', () async {
      final id = await _bill(db);
      final ids = [await _refund(db, id, 1000), await _refund(db, id, 1000)];
      final ok = await Future.wait([
        for (final rid in ids)
          _accepted(refunds.updateRefund(id: rid, amountCents: 8000, occurredAt: _at, reason: '')),
      ]);
      expect(ok.where((v) => v), hasLength(1));
    });

    test('退款和报销并发只成一个', () async {
      final id = await _bill(db);
      final ok = await Future.wait([_accepted(_refund(db, id, 6000)), _accepted(_reimburse(db, id, 7000))]);
      expect(ok.where((v) => v), hasLength(1));
      expect((await bills.getBillDetail(id))!.netAmountCents, anyOf(3000, 4000));
    });

    test('金额改到低于已退款加已报销时整笔不改', () async {
      final id = await _bill(db);
      await _refund(db, id, 8000);
      final before = (await bills.getBill(id))!;
      final other = (await db.select(db.categories).get())
          .firstWhere((c) => c.kind == CategoryKind.expense && c.id != before.categoryId);
      await expectLater(
        _edit(db, id, 5000, note: '新备注', categoryId: other.id),
        throwsA(isA<BillAmountLimitError>()
            .having((e) => e.refundedCents, 'refundedCents', 8000)
            .having((e) => e.reimbursedCents, 'reimbursedCents', 0)),
      );
      expect(await bills.getBill(id), before);
      await _reimburse(db, id, 2000);
      await expectLater(_edit(db, id, 9999), throwsA(isA<BillAmountLimitError>()));
      await _edit(db, id, 10000, note: '改备注');
    });

    test('已经超额的旧账单可以改备注、调高金额，不能再调低', () async {
      final id = await _bill(db);
      await _refund(db, id, 8000);
      await _forceAmount(db, id, 5000);
      await _edit(db, id, 5000, note: '补个备注');
      await _edit(db, id, 6000);
      await expectLater(_edit(db, id, 5500), throwsA(isA<BillAmountLimitError>()));
      expect((await bills.getBill(id))!.amount, 6000);
    });

    test('助手改低金额：预览时拒绝，预览后才退款则执行时拒绝', () async {
      final id = await _bill(db);
      final plan = await prepare('bill.update', {'bill_id': id, 'patch': {'amount_cents': 5000}});
      await _refund(db, id, 8000);
      await expectLater(agent.execute(plan), refused);
      await expectLater(prepare('bill.update', {'bill_id': id, 'patch': {'amount_cents': 5000}}), refused);
      expect((await bills.getBill(id))!.amount, 10000);
    });

    test('助手预览后又记了退款，退款和报销都按最新余额拒绝', () async {
      final id = await _bill(db);
      final refundPlan = await prepare('refund.create', {'bill_id': id, 'amount_cents': 5000});
      final reimbursePlan = await prepare('reimburse.update', {'bill_id': id, 'status': 'done'});
      await _refund(db, id, 8000);
      await expectLater(agent.execute(refundPlan), refused);
      await expectLater(agent.execute(reimbursePlan), refused);
      expect((await bills.getBillDetail(id))!.netAmountCents, 2000);
    });

    test('撤销报销会超额时拒绝', () async {
      final id = await _bill(db);
      await _reimburse(db, id, 10000);
      final result = await agent.execute(await prepare('reimburse.update', {'bill_id': id, 'status': 'none'}));
      await _refund(db, id, 8000);
      await expectLater(agent.undo(result.undo), refused);
      expect((await bills.getBill(id))!.reimburseStatus, ReimburseStatus.none);
    });

    test('撤销报销放得下时恢复原来的日期和备注', () async {
      final id = await _bill(db);
      await bills.updateReimbursement(
        billId: id,
        status: ReimburseStatus.done,
        reimbursedCents: 3000,
        reimbursedAt: DateTime(2026, 12, 5),
        reimburseNote: '橙子的差旅',
      );
      final result = await agent.execute(await prepare('reimburse.update', {'bill_id': id, 'status': 'none'}));
      await agent.undo(result.undo);
      final bill = (await bills.getBill(id))!;
      expect(
        [bill.reimbursedAmount, bill.reimbursedAt, bill.reimburseNote],
        [3000, DateTime(2026, 12, 5), '橙子的差旅'],
      );
    });
  });

  group('编辑页', () {
    setUpAll(() async {
      await loadTestFonts();
      await SvgAssetCache.preload();
    });

    Future<void> settle(WidgetTester tester) async {
      await tester.pumpAndSettle(const Duration(milliseconds: 100));
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 150)));
      await tester.pumpAndSettle(const Duration(milliseconds: 100));
    }

    /// 建一笔 100 元的账，[arrange] 准备好后打开编辑页。
    Future<(AppDatabase, int)> open(
      WidgetTester tester,
      Future<void> Function(AppDatabase db, int id) arrange,
    ) async {
      tester.view.physicalSize = const Size(720, 1600);
      tester.view.devicePixelRatio = 2.0;
      addTearDown(tester.view.reset);
      late SharedPreferences prefs;
      late Directory tmp;
      late MediaStore store;
      late AppDatabase db;
      late int id;
      await tester.runAsync(() async {
        SharedPreferences.setMockInitialValues({});
        prefs = await SharedPreferences.getInstance();
        tmp = await Directory.systemTemp.createTemp('limit_');
        store = MediaStore(Directory('${tmp.path}/support'));
        await store.ensureDirectories();
        db = AppDatabase(NativeDatabase.memory(), deviceId: 'ui');
        await seedIfNeeded(db, now: _at);
        id = await _bill(db);
        await arrange(db, id);
      });
      final container = ProviderContainer(overrides: [
        sharedPreferencesProvider.overrideWithValue(prefs),
        appDatabaseProvider.overrideWithValue(db),
        mediaStoreProvider.overrideWithValue(store),
      ]);
      addTearDown(() async {
        container.dispose();
        await db.close();
        try {
          tmp.deleteSync(recursive: true);
        } catch (_) {}
      });
      await tester.pumpWidget(UncontrolledProviderScope(container: container, child: const ChengtuanApp()));
      await settle(tester);
      container.read(appRouterProvider).push(AppRoutes.billEditPath(id));
      await settle(tester);
      return (db, id);
    }

    Future<void> typeAmount(WidgetTester tester, String text) async {
      for (var i = 0; i < 8; i++) {
        await tester.tap(find.byKey(const ValueKey('keypad-⌫')));
      }
      for (final ch in text.split('')) {
        await tester.tap(find.byKey(ValueKey('keypad-$ch')));
      }
      await tester.pump();
    }

    Future<void> setReimburse(WidgetTester tester, String status, [String? amount]) async {
      final entry = find.byKey(const ValueKey('reimburse-editor-entry'));
      await tester.ensureVisible(entry);
      await settle(tester);
      await tester.tap(entry);
      await settle(tester);
      await tester.tap(find.byKey(ValueKey('reimburse-status-$status')));
      await settle(tester);
      if (amount != null) {
        await tester.enterText(find.byKey(const ValueKey('reimburse-amount-field')), amount);
      }
      await tester.tap(find.byKey(const ValueKey('reimburse-save')));
      await settle(tester);
    }

    Future<void> save(WidgetTester tester) async {
      await tester.tap(find.text('保存').last);
      await settle(tester);
    }

    Future<Bill> read(WidgetTester tester, AppDatabase db, int id) async =>
        (await tester.runAsync(() => BillRepository(db).getBill(id)))!;

    for (final (name, before, after, status, field, reimbursed) in [
      ('金额和报销一起调低', 10000, '60', 'done', '60', 6000),
      ('调低金额并取消报销', 10000, '60', 'none', null, 0),
      ('金额和报销一起调高', 5000, '150', 'done', '150', 15000),
    ]) {
      testWidgets('$name能一次保存', (tester) async {
        final (db, id) = await open(tester, (db, id) async {
          await _forceAmount(db, id, before);
          await _reimburse(db, id, before);
        });
        await typeAmount(tester, after);
        await setReimburse(tester, status, field);
        await save(tester);
        expect(find.byType(AddBillPage), findsNothing);
        final bill = await read(tester, db, id);
        expect([bill.amount, bill.reimbursedAmount], [int.parse(after) * 100, reimbursed]);
      });
    }

    testWidgets('打开页面后才记的退款放不下：整笔不改，提示看得懂，草稿还在', (tester) async {
      final (db, id) = await open(tester, (db, id) => _reimburse(db, id, 2000));
      await tester.runAsync(() => _refund(db, id, 7000));
      await typeAmount(tester, '60');
      await setReimburse(tester, 'done', '10');
      await save(tester);
      expect(find.textContaining('金额不能低于已退款和已报销的合计'), findsOneWidget);
      expect(find.byType(AddBillPage), findsOneWidget);
      expect(find.text('已报销 ¥10.00'), findsOneWidget);
      final bill = await read(tester, db, id);
      expect([bill.amount, bill.reimbursedAmount], [10000, 2000]);
    });

    testWidgets('已经超额的旧账单只改备注能保存', (tester) async {
      final (db, id) = await open(tester, (db, id) async {
        await _refund(db, id, 4000);
        await _reimburse(db, id, 6000);
        await _forceAmount(db, id, 5000);
      });
      final note = find.widgetWithText(TextField, '原备注');
      await tester.ensureVisible(note);
      await settle(tester);
      await tester.enterText(note, '橙子补的备注');
      await settle(tester);
      await save(tester);
      expect(find.byType(AddBillPage), findsNothing);
      final bill = await read(tester, db, id);
      expect([bill.amount, bill.note, bill.reimbursedAmount], [5000, '橙子补的备注', 6000]);
    });
  });
}
