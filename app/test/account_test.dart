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
import 'package:chengtuan_ledger/core/utils/account_kind_ui.dart';
import 'package:chengtuan_ledger/core/widgets/svg_asset_cache.dart';
import 'package:chengtuan_ledger/data/database/app_database.dart';
import 'package:chengtuan_ledger/data/database/tables.dart';
import 'package:chengtuan_ledger/data/media/media_store.dart';
import 'package:chengtuan_ledger/data/providers.dart';
import 'package:chengtuan_ledger/data/repositories/account_repository.dart';
import 'package:chengtuan_ledger/data/repositories/bill_repository.dart';
import 'package:chengtuan_ledger/data/repositories/member_repository.dart';
import 'package:chengtuan_ledger/data/repositories/recurring_repository.dart';
import 'package:chengtuan_ledger/data/seed/seed_data.dart';
import 'package:chengtuan_ledger/features/accounts/account_detail_page.dart';
import 'package:chengtuan_ledger/features/accounts/account_management_page.dart';
import 'package:chengtuan_ledger/features/add_bill/add_bill_page.dart';

import 'test_fonts.dart';
import 'ledger_ui_fakes.dart';

class _Harness {
  _Harness({required this.container, required this.db, required this.tmpDir});

  final ProviderContainer container;
  final AppDatabase db;
  final Directory tmpDir;
}

Future<void> _settle(WidgetTester tester, [int rounds = 3]) async {
  for (var i = 0; i < rounds; i++) {
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 30)));
    await tester.pump();
  }
  await tester.pumpAndSettle();
}

Future<_Harness> _pumpApp(
  WidgetTester tester, {
  Future<void> Function(AppDatabase db)? prepare,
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
    tmpDir = await Directory.systemTemp.createTemp('chengtuan_account_ui_');
    store = MediaStore(Directory('${tmpDir.path}/support'));
    await store.ensureDirectories();
    db = AppDatabase(NativeDatabase.memory(), deviceId: 'account-ui-device');
    await seedIfNeeded(db, now: DateTime(2026, 12, 1));
    if (prepare != null) await prepare(db);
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
    UncontrolledProviderScope(container: container, child: const ChengtuanApp()),
  );
  await tester.pump(const Duration(milliseconds: 50));
  await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 150)));
  await tester.pump(const Duration(milliseconds: 50));
  await tester.pumpAndSettle(const Duration(milliseconds: 100));
  return _Harness(container: container, db: db, tmpDir: tmpDir);
}

Future<int> _createBill(
  AppDatabase db, {
  required String merchant,
  required int cents,
  int? accountId,
  String account = '',
  DateTime? occurredAt,
  BillType type = BillType.expense,
}) async {
  final ledger = (await db.select(db.ledgers).get()).first;
  final cat = (await db.select(db.categories).get()).firstWhere(
        (c) =>
            c.name == (type == BillType.income ? '工资' : '奶茶') &&
            c.kind == (type == BillType.income ? CategoryKind.income : CategoryKind.expense),
      );
  final now = DateTime.now();
  return BillRepository(db).createBill(
    ledgerId: ledger.id,
    type: type,
    amountCents: cents,
    categoryId: cat.id,
    accountId: accountId,
    account: account,
    occurredAt: occurredAt ?? DateTime(now.year, now.month, 15, 12),
    merchant: merchant,
    title: merchant,
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    await loadTestFonts();
    await SvgAssetCache.preload();
  });

  test('账户筛选按编号优先，旧账兼容 Unicode 空白，保留同秒倒序', () async {
    final db = AppDatabase(NativeDatabase.memory(), deviceId: 'filter');
    addTearDown(db.close);
    final at = DateTime(2026, 12, 1);
    await seedIfNeeded(db, now: at);
    final ledger = (await db.select(db.ledgers).getSingle()).id;
    final accounts = await AccountRepository(db).getAccounts();
    final repo = BillRepository(db);
    Future<int> add(int? id, String name) => repo.createBill(
      ledgerId: ledger, accountId: id, account: name, type: BillType.expense, amountCents: 100, occurredAt: at,
    );
    final first = await add(accounts.first.id, '旧名称');
    final legacy = await add(null, '　${accounts.first.name}　');
    await add(accounts.last.id, accounts.first.name);
    final result = await repo.getBillList(start: at, end: DateTime(2027), accountId: accounts.first.id);
    expect(result.map((r) => r.bill.id), [legacy, first]);
    expect(await repo.getBills(accountId: -1), isEmpty);
  });

  test('资产账户仓库：新建/重名/改名级联/停用/引用保护/迁移/排序', () async {
    final db = AppDatabase(NativeDatabase.memory(), deviceId: 'device-account');
    addTearDown(db.close);
    await seedIfNeeded(db, now: DateTime(2026, 12, 1));
    final repo = AccountRepository(db);
    final initial = await repo.getAccounts();
    expect(initial.map((a) => a.name).toList(), ['微信支付', '支付宝', '银行卡', '现金']);
    final ledger = (await db.select(db.ledgers).get()).first;
    final members = await MemberRepository(db).getMembers();
    final me = members.firstWhere((m) => m.isDefault);

    // 新建 + 字段校验 + 同级重名拒绝。
    final ccId = await repo.createAccount(
      ledgerId: ledger.id,
      name: '招行信用卡',
      kind: AccountKind.credit,
      note: '尾号 1234',
      memberId: me.id,
      initialBalanceCents: -50000,
    );
    final cc = (await repo.getAccount(ccId))!;
    expect(cc.kind, AccountKind.credit);
    expect(cc.note, '尾号 1234');
    expect(cc.memberId, me.id);
    expect(cc.initialBalance, -50000);
    await expectLater(
      repo.createAccount(ledgerId: ledger.id, name: '招行信用卡'),
      throwsStateError,
    );
    await expectLater(
      repo.createAccount(ledgerId: ledger.id, name: '  '),
      throwsArgumentError,
    );

    // 关联账单与周期规则，然后改名：两者 account 文本跟着更新。
    final billId = await _createBill(
      db,
      merchant: '招行消费',
      cents: 1200,
      accountId: ccId,
      account: '招行信用卡',
    );
    final rule = await RecurringRepository(db).createRule(
      ledgerId: ledger.id,
      frequency: RecurringFrequency.monthly,
      startDate: DateTime(2026, 12, 1),
      type: BillType.expense,
      amountCents: 2500,
      accountId: ccId,
      account: '招行信用卡',
      merchant: '会员订阅',
    );
    await repo.updateAccount(
      id: ccId,
      name: '招商信用卡',
      kind: AccountKind.credit,
      note: '尾号 1234',
      memberId: me.id,
      initialBalanceCents: -50000,
    );
    var bill = (await db.select(db.bills).get()).firstWhere((b) => b.id == billId);
    expect(bill.accountId, ccId);
    expect(bill.account, '招商信用卡');
    expect(bill.rev, 2);
    var ruleRow = (await db.select(db.recurringRules).get()).firstWhere((r) => r.id == rule.id);
    expect(ruleRow.accountId, ccId);
    expect(ruleRow.account, '招商信用卡');
    // 写入触发了同步队列。
    final outbox = await db.select(db.syncOutbox).get();
    expect(outbox.any((o) => o.tableKey == 'bills' && o.rowUuid == bill.uuid), isTrue);
    expect(outbox.any((o) => o.tableKey == 'recurring_rules' && o.rowUuid == rule.uuid), isTrue);

    // 有引用时不能直接删除。
    expect(await repo.countBillsUsingAccount(ccId), 1);
    expect(await repo.countRulesUsingAccount(ccId), 1);
    await expectLater(repo.deleteAccount(ccId), throwsStateError);

    // 停用与恢复。
    await repo.setArchived(ccId, true);
    expect((await repo.getAccount(ccId))!.archived, isTrue);
    expect((await repo.getAccounts(includeArchived: false)).any((a) => a.id == ccId), isFalse);
    expect((await repo.getAccounts()).any((a) => a.id == ccId), isTrue);
    await repo.setArchived(ccId, false);

    // 迁移账单和规则到支付宝，然后可以删除原账户。
    final alipay = (await repo.getAccounts()).firstWhere((a) => a.name == '支付宝');
    final moved = await repo.migrateAccount(fromId: ccId, toId: alipay.id);
    expect(moved, 1);
    bill = (await db.select(db.bills).get()).firstWhere((b) => b.id == billId);
    expect(bill.accountId, alipay.id);
    expect(bill.account, '支付宝');
    ruleRow = (await db.select(db.recurringRules).get()).firstWhere((r) => r.id == rule.id);
    expect(ruleRow.accountId, alipay.id);
    expect(ruleRow.account, '支付宝');
    expect(await repo.countBillsUsingAccount(ccId), 0);
    expect(await repo.countRulesUsingAccount(ccId), 0);
    await repo.deleteAccount(ccId);
    expect((await repo.getAccounts()).any((a) => a.id == ccId), isFalse);

    // 排序：只重排未停用账户。
    await repo.setArchived(initial.last.id, true); // 现金停用
    final active = await repo.getAccounts(includeArchived: false);
    final reversed = active.reversed.map((a) => a.id).toList();
    await repo.reorderAccounts(reversed);
    expect((await repo.getAccounts(includeArchived: false)).map((a) => a.id).toList(), reversed);
    await expectLater(repo.reorderAccounts([active.first.id]), throwsArgumentError);
  });

  testWidgets('资产账户页：新建、改名级联、停用、迁移删除与账户详情概览', (tester) async {
    late int wxId;
    late int alipayId;
    late int billId;
    final h = await _pumpApp(tester, prepare: (db) async {
      final accounts = await AccountRepository(db).getAccounts();
      wxId = accounts.firstWhere((a) => a.name == '微信支付').id;
      alipayId = accounts.firstWhere((a) => a.name == '支付宝').id;
      billId = await _createBill(
        db,
        merchant: '改名前账单',
        cents: 1200,
        accountId: wxId,
        account: '微信支付',
      );
    });
    final router = h.container.read(appRouterProvider);
    router.push(AppRoutes.settings);
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('资产账户'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('资产账户'));
    await tester.pumpAndSettle();
    expect(find.byType(AccountManagementPage), findsOneWidget);
    expect(find.byKey(ValueKey('account-row-$wxId')), findsOneWidget);

    // 新建账户。
    await tester.tap(find.byKey(const ValueKey('add-account-button')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const ValueKey('account-name-field')), '招行储蓄卡');
    await tester.tap(find.byKey(const ValueKey('account-kind-debit')));
    await tester.pump();
    // 选个颜色，和别的储蓄卡分开。
    await tester.tap(find.byKey(const ValueKey('account-color-2')));
    await tester.pump();
    await tester.enterText(find.byKey(const ValueKey('account-note-field')), '尾号 8888');
    await tester.enterText(find.byKey(const ValueKey('account-initial-balance')), '100.5');
    await tester.tap(find.byKey(const ValueKey('account-edit-save')));
    await tester.pumpAndSettle();
    final repo = AccountRepository(h.db);
    final created = (await repo.getAccounts()).firstWhere((a) => a.name == '招行储蓄卡');
    expect(created.kind, AccountKind.debit);
    expect(created.note, '尾号 8888');
    expect(created.initialBalance, 10050);
    expect(created.colorSlot, 2);
    final wxColor = (await repo.getAccount(wxId))!.colorSlot;
    expect(find.byKey(ValueKey('account-row-${created.id}')), findsOneWidget);

    // 改名「微信支付」→ 关联账单里的 account 文本同步更新。
    await tester.tap(find.byKey(ValueKey('account-actions-$wxId')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('编辑账户'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const ValueKey('account-name-field')), '微信零钱');
    await tester.tap(find.byKey(const ValueKey('account-edit-save')));
    await tester.pumpAndSettle();
    var bill = (await h.db.select(h.db.bills).get()).firstWhere((b) => b.id == billId);
    expect(bill.account, '微信零钱');
    expect(bill.accountId, wxId);
    expect((await repo.getAccount(wxId))!.colorSlot, wxColor, reason: '没动颜色就保持原来的');

    // 有账单引用：删除时走「迁移并删除」到支付宝。
    await tester.tap(find.byKey(ValueKey('account-actions-$wxId')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('删除账户'));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('account-delete-archive')), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('account-delete-migrate')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(ValueKey('account-migrate-target-$alipayId')));
    await tester.pumpAndSettle();
    bill = (await h.db.select(h.db.bills).get()).firstWhere((b) => b.id == billId);
    expect(bill.accountId, alipayId);
    expect(bill.account, '支付宝');
    expect((await repo.getAccounts()).any((a) => a.id == wxId), isFalse);
    expect(find.byKey(ValueKey('account-row-$wxId')), findsNothing);

    // 停用一个账户（选「支付宝」会有引用 → 改为停用）。
    await tester.tap(find.byKey(ValueKey('account-actions-$alipayId')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('停用账户'));
    await tester.pumpAndSettle();
    expect((await repo.getAccount(alipayId))!.archived, isTrue);
    expect(find.text('已停用（记账时不再出现，历史账单照常显示）'), findsOneWidget);

    // 账户详情：概览 + 账单列表；「本月 / 全部」切换。
    await tester.tap(find.byKey(ValueKey('account-row-$alipayId')));
    await tester.pumpAndSettle();
    expect(find.byType(AccountDetailPage), findsOneWidget);
    expect(find.text('改名前账单'), findsOneWidget);
    expect(
      tester.widget<Text>(find.byKey(const ValueKey('collection-expense'))).data,
      '¥12.00',
    );
    expect(
      tester.widget<Text>(find.byKey(const ValueKey('collection-balance'))).data,
      '-¥12.00',
    );
    await tester.tap(find.byKey(const ValueKey('collection-range-all')));
    await _settle(tester);
    expect(find.text('改名前账单'), findsOneWidget);
  });

  testWidgets('记一笔选择账户：只列未停用账户，保存写 accountId 和文本；编辑可换账户', (tester) async {
    late int customId;
    late int archivedId;
    final h = await _pumpApp(tester, prepare: (db) async {
      final repo = AccountRepository(db);
      final ledger = (await db.select(db.ledgers).get()).first;
      customId = await repo.createAccount(
        ledgerId: ledger.id,
        name: '招行卡',
        kind: AccountKind.debit,
      );
      final cash = (await repo.getAccounts()).firstWhere((a) => a.name == '现金');
      archivedId = cash.id;
      await repo.setArchived(archivedId, true);
    });
    final router = h.container.read(appRouterProvider);
    router.push(AppRoutes.billNew);
    await tester.pumpAndSettle();
    expect(find.byType(AddBillPage), findsOneWidget);
    // 默认选中第一个未停用账户「微信支付」。
    expect(find.text('微信支付'), findsOneWidget);

    await tester.ensureVisible(find.byKey(const ValueKey('add-bill-account-chip')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('add-bill-account-chip')));
    await tester.pumpAndSettle();
    expect(find.text('选择账户'), findsOneWidget);
    expect(find.text('招行卡'), findsOneWidget);
    expect(find.text('现金'), findsNothing, reason: '已停用的账户不出现在记账选择里');
    // 账户是平铺的图标格子，不是一行一个往下列。
    final tile = find.byKey(ValueKey('add-bill-account-$customId'));
    final tiles = find.byWidgetPredicate((w) {
      final k = w.key;
      return k is ValueKey<String> && k.value.startsWith('add-bill-account-');
    });
    final count = tiles.evaluate().length;
    expect(count, greaterThan(2));
    final tops = {for (final e in tiles.evaluate()) tester.getTopLeft(find.byWidget(e.widget)).dy};
    expect(tops.length, lessThan(count), reason: '有账户排在同一行');
    expect(find.descendant(of: tile, matching: find.byType(AccountKindIcon)), findsOneWidget);
    await tester.tap(find.text('招行卡'));
    await tester.pumpAndSettle();
    expect(find.text('招行卡'), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('keypad-1')));
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('keypad-8')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('保存'));
    for (var i = 0; i < 300; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 5)));
      await tester.pump();
      if (find.byType(AddBillPage).evaluate().isEmpty) break;
    }
    await tester.pumpAndSettle();
    expect(find.byType(AddBillPage), findsNothing);
    var bill = (await h.db.select(h.db.bills).get()).single;
    expect(bill.accountId, customId);
    expect(bill.account, '招行卡');

    // 编辑账单：回填账户，改成「支付宝」保存。
    final alipayId = (await AccountRepository(h.db).getAccounts())
        .firstWhere((a) => a.name == '支付宝')
        .id;
    router.push(AppRoutes.billEditPath(bill.id));
    await tester.pumpAndSettle();
    expect(find.text('招行卡'), findsOneWidget);
    await tester.ensureVisible(find.byKey(const ValueKey('add-bill-account-chip')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('add-bill-account-chip')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('支付宝'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('保存'));
    for (var i = 0; i < 300; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 5)));
      await tester.pump();
      if (find.byType(AddBillPage).evaluate().isEmpty) break;
    }
    await tester.pumpAndSettle();
    bill = (await h.db.select(h.db.bills).get()).single;
    expect(bill.accountId, alipayId);
    expect(bill.account, '支付宝');
  });
}
