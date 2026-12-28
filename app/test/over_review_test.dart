// 超额「待核对」：多端合并后退款超过原价、存钱取出超过存入。
// 按 0 计、提示出来、能改回正常。
import 'dart:io';

import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:chengtuan_ledger/ai/agent_actions.dart';
import 'package:chengtuan_ledger/ai/assistant_api.dart';
import 'package:chengtuan_ledger/ai/assistant_query_runner.dart';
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
import 'package:chengtuan_ledger/data/repositories/savings_repository.dart';
import 'package:chengtuan_ledger/data/seed/seed_data.dart';

import 'test_fonts.dart';

final _at = DateTime(2026, 12, 18, 12);

/// 一笔账单；[refunds] 里的退款直接写表，模拟两台手机各记一笔后合并出的超额。
Future<int> _bill(
  AppDatabase db, {
  int cents = 10000,
  List<int> refunds = const [],
  BillType type = BillType.expense,
  DateTime? at,
  String title = '团子的猫粮',
}) async {
  final ledger = await db.select(db.ledgers).getSingle();
  final id = await BillRepository(db).createBill(
    ledgerId: ledger.id,
    type: type,
    amountCents: cents,
    occurredAt: at ?? _at,
    title: title,
  );
  for (final (i, amount) in refunds.indexed) {
    await db.into(db.refunds).insert(RefundsCompanion.insert(
          uuid: 'r-$id-$i',
          billId: id,
          amount: amount,
          occurredAt: _at,
          createdAt: _at,
          updatedAt: _at,
        ));
  }
  return id;
}

/// 存 100，本地取 60，再模拟合入另一台设备离线取出的 60。
Future<int> _goal(AppDatabase db, {String name = '旅行'}) async {
  final ledger = await db.select(db.ledgers).getSingle();
  final repo = SavingsRepository(db);
  final id = await repo.createGoal(ledgerId: ledger.id, name: name, targetAmountCents: 50000);
  for (final cents in [10000, -6000]) {
    await repo.addEntry(goalId: id, amountCents: cents, occurredAt: _at);
  }
  await db.into(db.savingsEntries).insert(SavingsEntriesCompanion.insert(
    uuid: 'remote-$id', goalId: id, amount: -6000, occurredAt: _at, createdAt: _at, updatedAt: _at,
  ));
  return id;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('仓储和助手', () {
    late AppDatabase db;
    late BillRepository bills;
    late RefundRepository refunds;
    late AgentActionExecutor agent;

    setUp(() async {
      db = AppDatabase(NativeDatabase.memory(), deviceId: 'over');
      addTearDown(db.close);
      await seedIfNeeded(db, now: _at);
      bills = BillRepository(db);
      refunds = RefundRepository(db);
      agent = AgentActionExecutor(db);
    });

    AgentAction action(String name, Map<String, dynamic> args) =>
        AgentAction(id: name, name: name, risk: agentActionRisk(name), arguments: args);
    Future<AgentPreparedAction> prepare(String name, Map<String, dynamic> args) =>
        agent.prepare(action(name, args));

    test('超额按 0 计，查得出差额；转账和已删除的不算，不分月份', () async {
      final over = await _bill(db, refunds: [6000, 6000], at: DateTime(2025, 3, 1));
      await _bill(db, refunds: [10000]);
      await _bill(db, refunds: [6000, 6000], type: BillType.transfer);
      await bills.softDeleteBill(await _bill(db, refunds: [6000, 6000]));
      await _bill(db, cents: 3000, title: '别的账');

      final found = await bills.getOverBills();
      expect(found.map((it) => it.bill.id), [over]);
      expect([found.single.overCents, found.single.netAmountCents], [2000, 0]);
      final detail = (await bills.getBillDetail(over))!;
      expect([detail.overCents, detail.netAmountCents], [2000, 0]);

      // 超出的部分不冲抵别的账单；实际扣掉的是退款合计减去超出的。
      final summary = await bills.getMonthSummary(start: DateTime(2025, 3), end: DateTime(2025, 4));
      expect([summary.expenseNetCents, summary.refundedCents, summary.overCents], [0, 12000, 2000]);
    });

    test('已经超额：改低、改备注日期、删除都行；改高、新增、恢复照旧拦', () async {
      final id = await _bill(db, refunds: [6000, 6000]);
      final ids = [for (final r in await refunds.getRefunds(id)) r.id];
      Future<void> update(int rid, int cents, {String reason = '', DateTime? at}) =>
          refunds.updateRefund(id: rid, amountCents: cents, occurredAt: at ?? _at, reason: reason);

      await update(ids.first, 6000, reason: '橙子记的', at: DateTime(2026, 12, 19));
      await update(ids.first, 5000);
      await expectLater(
        update(ids.first, 5500),
        throwsA(isA<RefundLimitError>().having((e) => e.maxCents, 'maxCents', 5000)),
      );
      await expectLater(
        refunds.addRefund(billId: id, amountCents: 1, occurredAt: _at),
        throwsA(isA<RefundLimitError>()),
      );
      await refunds.softDeleteRefund(ids.last);
      expect(await bills.getOverBills(), isEmpty);
      await update(ids.first, 6000);
      await refunds.addRefund(billId: id, amountCents: 4000, occurredAt: _at);
      await expectLater(refunds.restoreRefund(ids.last), throwsA(isA<RefundLimitError>()));
    });

    test('已经超额：报销改低、只改备注、取消都行，改高被拦', () async {
      final id = await _bill(db);
      await bills.updateReimbursement(billId: id, status: ReimburseStatus.done, reimbursedCents: 6000);
      await db.into(db.refunds).insert(RefundsCompanion.insert(
            uuid: 'remote', billId: id, amount: 6000, occurredAt: _at, createdAt: _at, updatedAt: _at));
      Future<void> reimburse(int cents, [String note = '']) => bills.updateReimbursement(
          billId: id, status: ReimburseStatus.done, reimbursedCents: cents, reimburseNote: note);

      await reimburse(6000, '团子垫付');
      await reimburse(5000);
      await expectLater(reimburse(5500), throwsArgumentError);
      await bills.updateReimbursement(billId: id, status: ReimburseStatus.none);
      expect(await bills.getOverBills(), isEmpty);
    });

    test('助手：查账带超额标记，能改低、删掉多余的退款', () async {
      final id = await _bill(db, refunds: [6000, 6000]);
      final got = await agent.runRead(action('bill.get', {'bill_id': id}));
      expect([got.data['net_cents'], got.data['over_cents']], [0, 2000]);
      expect(got.data['needs_check'], contains('待核对'));
      final listed = await runAssistantQuery(db, AssistantQuery(ranges: [AssistantRange.all()]));
      final row = ((listed.payload['ranges'] as List).single as Map)['bills'].single as Map;
      expect([row['over'], row['needs_check']], ['20.00', '待核对']);

      final ids = [for (final r in await refunds.getRefunds(id)) r.id];
      await agent.execute(await prepare('refund.update', {'refund_id': ids.first, 'reason': '重复了'}));
      await agent.execute(await prepare('refund.update', {'refund_id': ids.first, 'amount_cents': 5000}));
      await expectLater(
        prepare('refund.update', {'refund_id': ids.first, 'amount_cents': 5500}),
        throwsA(isA<AgentActionException>()),
      );
      final delete = await prepare('refund.delete', {'refund_id': ids.last});
      expect(delete.preview, contains('¥50.00'));
      await agent.execute(delete);
      expect(await bills.getOverBills(), isEmpty);
    });

    test('助手：超额账单只改报销备注不动金额', () async {
      final id = await _bill(db);
      await bills.updateReimbursement(billId: id, status: ReimburseStatus.done, reimbursedCents: 6000);
      await db.into(db.refunds).insert(RefundsCompanion.insert(
            uuid: 'remote', billId: id, amount: 6000, occurredAt: _at, createdAt: _at, updatedAt: _at));
      await agent.execute(await prepare('reimburse.update', {'bill_id': id, 'status': 'done', 'note': '橙子补的'}));
      final bill = (await bills.getBill(id))!;
      expect([bill.reimbursedAmount, bill.reimburseNote], [6000, '橙子补的']);
    });

    test('助手：存钱目标透支带标记，取款提示不出现负数上限，能删掉多取的一笔', () async {
      final goal = await _goal(db);
      final config = await agent.runRead(action('config.get', {}));
      final saving = (config.data['savings'] as List).single as Map;
      expect([saving['saved_cents'], saving['overdrawn_cents']], [-2000, 2000]);
      expect(saving['needs_check'], contains('待核对'));

      await expectLater(
        prepare('config.update', {
          'changes': [
            {'do': 'savings.withdraw', 'goal': '旅行', 'amount_cents': 100},
          ],
        }).then(agent.execute),
        throwsA(isA<AgentActionException>().having(
          (e) => e.message,
          'message',
          allOf(contains('已经没有可取的'), contains('¥20.00'), isNot(contains('最多能取出'))),
        )),
      );

      final entry = (await db.select(db.savingsEntries).get()).lastWhere((e) => e.goalId == goal);
      await agent.execute(await prepare('config.update', {
        'changes': [
          {'do': 'savings.entry_delete', 'entry_id': entry.id},
        ],
      }));
      expect(await SavingsRepository(db).getOverdrawnGoals(), isEmpty);
    });
  });

  group('界面', () {
    setUpAll(() async {
      await loadTestFonts();
      await SvgAssetCache.preload();
    });

    Future<void> settle(WidgetTester tester) async {
      for (var i = 0; i < 3; i++) {
        await tester.pumpAndSettle(const Duration(milliseconds: 100));
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 80)));
      }
      await tester.pumpAndSettle(const Duration(milliseconds: 100));
    }

    Future<(AppDatabase, ProviderContainer)> open(
      WidgetTester tester,
      Future<void> Function(AppDatabase db) arrange,
    ) async {
      tester.view.physicalSize = const Size(780, 1688);
      tester.view.devicePixelRatio = 2.0;
      addTearDown(tester.view.reset);
      late SharedPreferences prefs;
      late Directory tmp;
      late MediaStore store;
      late AppDatabase db;
      await tester.runAsync(() async {
        SharedPreferences.setMockInitialValues({});
        prefs = await SharedPreferences.getInstance();
        tmp = await Directory.systemTemp.createTemp('over_');
        store = MediaStore(Directory('${tmp.path}/support'));
        await store.ensureDirectories();
        db = AppDatabase(NativeDatabase.memory(), deviceId: 'ui');
        await seedIfNeeded(db, now: _at);
        await arrange(db);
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
      return (db, container);
    }

    final billsNotice = find.byKey(const ValueKey('home-over-bills'));
    final goalsNotice = find.byKey(const ValueKey('home-overdrawn-goals'));

    testWidgets('首页提示别的月份的超额账单，点进详情删掉多的一笔后消失', (tester) async {
      late int id;
      // 账单在两年前，首页当前月看不到它。
      final (db, container) = await open(tester, (db) async {
        id = await _bill(db, refunds: [6000, 6000], at: DateTime(2024, 3, 1));
      });
      expect(find.text('有 1 笔账单退的钱比原价多，待核对'), findsOneWidget);
      expect(goalsNotice, findsNothing);

      await tester.tap(billsNotice);
      await settle(tester);
      expect(
        find.text('退款比原价多 ¥20.00，待核对。这笔先按 0 元计入收支，请改掉多余的一笔退款。'),
        findsOneWidget,
      );
      await tester.runAsync(() async {
        final refunds = RefundRepository(db);
        await refunds.softDeleteRefund((await refunds.getRefunds(id)).last.id);
      });
      await settle(tester);
      expect(find.byKey(const ValueKey('bill-detail-over')), findsNothing);
      container.read(appRouterProvider).pop();
      await settle(tester);
      expect(billsNotice, findsNothing);
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 1));
    });

    testWidgets('多笔超额先列出来选；卡片标「待核对」，金额不带负号', (tester) async {
      late int second;
      await open(tester, (db) async {
        final now = DateTime.now().subtract(const Duration(minutes: 1));
        await _bill(db, refunds: [6000, 6000], at: now);
        second = await _bill(db, refunds: [13000], at: DateTime(2024, 3, 1), title: '橙子的球鞋');
      });
      expect(find.text('待核对'), findsOneWidget);
      expect(find.text('超额退款'), findsNothing);
      expect(find.text('¥0.00'), findsWidgets);
      expect(find.text('-¥0.00'), findsNothing);

      await tester.tap(billsNotice);
      await settle(tester);
      expect(find.textContaining('多 ¥30.00'), findsOneWidget);
      await tester.tap(find.byKey(ValueKey('home-over-bill-$second')));
      await settle(tester);
      expect(find.textContaining('退款比原价多 ¥30.00'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 1));
    });

    testWidgets('超额账单的报销备注能改，改高时提示是中文', (tester) async {
      late int id;
      final (db, container) = await open(tester, (db) async {
        id = await _bill(db);
        await BillRepository(db).updateReimbursement(
            billId: id, status: ReimburseStatus.done, reimbursedCents: 6000);
        await db.into(db.refunds).insert(RefundsCompanion.insert(
              uuid: 'remote', billId: id, amount: 6000, occurredAt: _at, createdAt: _at, updatedAt: _at));
      });
      container.read(appRouterProvider).push(AppRoutes.billDetailPath(id));
      await settle(tester);
      expect(find.textContaining('退款和报销加起来比原价多 ¥20.00'), findsOneWidget);

      Future<void> editReimburse({String? amount, String? note}) async {
        await tester.ensureVisible(find.byKey(const ValueKey('bill-reimburse-edit')));
        await tester.tap(find.byKey(const ValueKey('bill-reimburse-edit')));
        await settle(tester);
        if (amount != null) {
          await tester.enterText(find.byKey(const ValueKey('reimburse-amount-field')), amount);
        }
        if (note != null) {
          await tester.enterText(find.byKey(const ValueKey('reimburse-note-field')), note);
        }
        await tester.tap(find.byKey(const ValueKey('reimburse-save')));
        await settle(tester);
      }

      await editReimburse(amount: '70');
      expect(find.text('已退款 ¥60.00，最多还能报销 ¥60.00'), findsOneWidget);
      await tester.tap(find.text('取消').last);
      await settle(tester);
      await editReimburse(note: '团子垫付');
      final bill = (await tester.runAsync(() => BillRepository(db).getBill(id)))!;
      expect([bill.reimbursedAmount, bill.reimburseNote], [6000, '团子垫付']);
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 1));
    });

    testWidgets('超额账单在记账编辑页能改低报销并保存', (tester) async {
      late int id;
      final (db, container) = await open(tester, (db) async {
        id = await _bill(db);
        await BillRepository(db).updateReimbursement(
            billId: id, status: ReimburseStatus.done, reimbursedCents: 6000);
        await db.into(db.refunds).insert(RefundsCompanion.insert(
              uuid: 'remote', billId: id, amount: 6000, occurredAt: _at, createdAt: _at, updatedAt: _at));
      });
      container.read(appRouterProvider).push(AppRoutes.billEditPath(id));
      await settle(tester);
      final entry = find.byKey(const ValueKey('reimburse-editor-entry'));
      await tester.ensureVisible(entry);
      await settle(tester);
      await tester.tap(entry);
      await settle(tester);
      await tester.enterText(find.byKey(const ValueKey('reimburse-amount-field')), '50');
      await tester.tap(find.byKey(const ValueKey('reimburse-save')));
      await settle(tester);
      // 改低后仍超额 10 元，也要能存下。
      await tester.tap(find.text('保存').last);
      await settle(tester);
      final bill = (await tester.runAsync(() => BillRepository(db).getBill(id)))!;
      expect(bill.reimbursedAmount, 5000);
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 1));
    });

    testWidgets('超额账单的退款在编辑页能改低', (tester) async {
      late int id;
      final (db, container) = await open(tester, (db) async => id = await _bill(db, refunds: [6000, 6000]));
      final first = (await tester.runAsync(() => RefundRepository(db).getRefunds(id)))!.first;
      container.read(appRouterProvider).push(AppRoutes.billRefundPath(id, edit: first.id));
      await settle(tester);
      await tester.enterText(find.byKey(const ValueKey('refund-amount-field')), '50');
      await tester.tap(find.text('保存').last);
      await settle(tester);
      final rows = (await tester.runAsync(() => RefundRepository(db).getRefunds(id)))!;
      expect(rows.map((r) => r.amount), [5000, 6000]);
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 1));
    });

    testWidgets('存钱透支：首页提示进存钱页，余额照实为负；删掉多取的一笔后消失', (tester) async {
      late int goal;
      final (db, container) = await open(tester, (db) async => goal = await _goal(db));
      expect(find.text('「旅行」取出的比存入的多 ¥20.00，点这里核对'), findsOneWidget);
      await tester.tap(goalsNotice);
      await settle(tester);
      expect(tester.widget<Text>(find.byKey(ValueKey('savings-saved-$goal'))).data, '-¥20.00');
      expect(find.text('取出的比存入的多 ¥20.00，待核对'), findsOneWidget);
      expect(find.text('还差 ¥520.00'), findsOneWidget);
      expect(find.textContaining('还差 ¥520.00'), findsNWidgets(2), reason: '总览和卡片说的一样');

      await tester.runAsync(() async {
        final repo = SavingsRepository(db);
        await repo.deleteEntry((await repo.getGoalDetails()).single.entries.first.id);
      });
      await settle(tester);
      expect(find.byKey(ValueKey('savings-overdrawn-$goal')), findsNothing);
      container.read(appRouterProvider).pop();
      await settle(tester);
      expect(goalsNotice, findsNothing);
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 1));
    });

    testWidgets('多个透支目标合并成一条；账单和目标改好后提示随数据消失', (tester) async {
      final (db, _) = await open(tester, (db) async {
        await _goal(db);
        await _goal(db, name: '团子的玩具');
        await _bill(db, refunds: [6000, 6000]);
      });
      expect(
        find.text('2 个存钱目标取出的比存入的多：「旅行」¥20.00、「团子的玩具」¥20.00，点这里核对'),
        findsOneWidget,
      );
      expect(billsNotice, findsOneWidget);
      await tester.runAsync(() async {
        await (db.update(db.refunds)..where((r) => r.amount.equals(6000)))
            .write(RefundsCompanion(deletedAt: Value(_at)));
        for (final g in await SavingsRepository(db).getGoalDetails()) {
          await SavingsRepository(db).deleteGoal(g.goal.id);
        }
      });
      await settle(tester);
      expect(billsNotice, findsNothing);
      expect(goalsNotice, findsNothing);
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 1));
    });
  });
}
