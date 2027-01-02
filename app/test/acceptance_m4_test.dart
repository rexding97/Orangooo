import 'dart:io';
import 'dart:typed_data';

import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:chengtuan_ledger/app.dart';
import 'package:chengtuan_ledger/core/router/app_router.dart';
import 'package:chengtuan_ledger/core/theme/theme_controller.dart';
import 'package:chengtuan_ledger/core/widgets/svg_asset_cache.dart';
import 'package:chengtuan_ledger/data/accounts/account_defaults.dart';
import 'package:chengtuan_ledger/data/database/app_database.dart';
import 'package:chengtuan_ledger/data/database/tables.dart';
import 'package:chengtuan_ledger/data/media/media_store.dart';
import 'package:chengtuan_ledger/data/providers.dart';
import 'package:chengtuan_ledger/data/repositories/account_repository.dart';
import 'package:chengtuan_ledger/data/repositories/attachment_repository.dart';
import 'package:chengtuan_ledger/data/repositories/bill_repository.dart';
import 'package:chengtuan_ledger/data/repositories/member_repository.dart';
import 'package:chengtuan_ledger/data/repositories/models.dart';
import 'package:chengtuan_ledger/data/repositories/recurring_repository.dart';
import 'package:chengtuan_ledger/data/repositories/refund_repository.dart';
import 'package:chengtuan_ledger/data/repositories/tag_repository.dart';
import 'package:chengtuan_ledger/data/seed/seed_data.dart';
import 'package:chengtuan_ledger/features/accounts/account_detail_page.dart';
import 'package:chengtuan_ledger/features/tags/tag_detail_page.dart';
import 'package:chengtuan_ledger/sync/sync_engine.dart';
import 'package:chengtuan_ledger/sync/sync_models.dart';
import 'package:chengtuan_ledger/sync/sync_service.dart';

import 'sync_test_helpers.dart';
import 'test_fonts.dart';

const _server = 'https://ledger.test';

Future<void> _login(TestDevice device, String username, String password) async {
  await device.service.login(
    serverUrl: _server,
    username: username,
    password: password,
  );
  expect(device.service.loggedIn, isTrue);
  expect(device.service.state, SyncState.idle);
  expect(device.service.pendingCount, 0);
}

/// 先推 from，再让 to 拉取；两边都应停在 idle 且队列清空。
Future<void> _syncBoth(TestDevice from, TestDevice to) async {
  await from.service.syncNow();
  expect(from.service.state, SyncState.idle);
  expect(from.service.pendingCount, 0);
  await to.service.syncNow();
  expect(to.service.state, SyncState.idle);
  expect(to.service.pendingCount, 0);
}

Future<AppDatabase> _seededDb(String deviceId) async {
  final db = AppDatabase(NativeDatabase.memory(), deviceId: deviceId);
  await seedIfNeeded(db, now: DateTime(2026, 12, 1));
  return db;
}

Future<Tag> _tagById(TagRepository repo, int id) async =>
    (await repo.getTags()).firstWhere((t) => t.id == id);

Future<void> _settle(WidgetTester tester, [int rounds = 3]) async {
  for (var i = 0; i < rounds; i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 30)),
    );
    await tester.pump();
  }
  await tester.pumpAndSettle();
}

class _UiHarness {
  _UiHarness({required this.container, required this.db});

  final ProviderContainer container;
  final AppDatabase db;
}

Future<_UiHarness> _pumpApp(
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
    tmpDir = await Directory.systemTemp.createTemp('chengtuan_accept_m4_');
    store = MediaStore(Directory('${tmpDir.path}/support'));
    await store.ensureDirectories();
    db = AppDatabase(NativeDatabase.memory(), deviceId: 'accept-m4-ui');
    await seedIfNeeded(db, now: DateTime(2026, 12, 1));
    if (prepare != null) await prepare(db);
  });
  final container = ProviderContainer(
    overrides: [
      sharedPreferencesProvider.overrideWithValue(prefs),
      appDatabaseProvider.overrideWithValue(db),
      mediaStoreProvider.overrideWithValue(store),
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
  await tester.runAsync(
    () => Future<void>.delayed(const Duration(milliseconds: 150)),
  );
  await tester.pump(const Duration(milliseconds: 50));
  await tester.pumpAndSettle(const Duration(milliseconds: 100));
  return _UiHarness(container: container, db: db);
}

/// 准备「多笔退款 + 部分报销」的一套数据；所有账单都在当月、同一账户、同一组父子标签下。
Future<
  ({
    int wxId,
    int foodId,
    int teaId,
    int b1,
    int b2,
    int b3,
    int homeExpense,
    int homeIncome,
    int homeBalance,
  })
>
_seedNetData(AppDatabase db) async {
  final ledger = (await db.select(db.ledgers).get()).first;
  final tagRepo = TagRepository(db);
  final foodId = await tagRepo.createTag(ledgerId: ledger.id, name: '餐饮');
  final teaId = await tagRepo.createTag(
    ledgerId: ledger.id,
    name: '下午茶',
    parentId: foodId,
  );
  final accounts = await AccountRepository(db).getAccounts();
  final wx = accounts.firstWhere((a) => a.name == '微信支付');
  final members = await MemberRepository(db).getMembers();
  final me = members.firstWhere((m) => m.isDefault);
  final her = members.firstWhere((m) => !m.isDefault);
  final cats = await db.select(db.categories).get();
  final milkTea = cats.firstWhere(
    (c) => c.name == '奶茶' && c.kind == CategoryKind.expense,
  );
  final salary = cats.firstWhere(
    (c) => c.name == '工资' && c.kind == CategoryKind.income,
  );
  final repo = BillRepository(db);
  final now = DateTime.now();
  final b1 = await repo.createBill(
    ledgerId: ledger.id,
    type: BillType.expense,
    amountCents: 10000,
    categoryId: milkTea.id,
    accountId: wx.id,
    account: wx.name,
    occurredAt: DateTime(now.year, now.month, 10, 12),
    merchant: '朋友聚餐',
    memberId: me.id,
    tagIds: [foodId],
  );
  final b2 = await repo.createBill(
    ledgerId: ledger.id,
    type: BillType.expense,
    amountCents: 5000,
    categoryId: milkTea.id,
    accountId: wx.id,
    account: wx.name,
    occurredAt: DateTime(now.year, now.month, 12, 15),
    merchant: '下午茶',
    memberId: her.id,
    tagIds: [teaId],
  );
  final b3 = await repo.createBill(
    ledgerId: ledger.id,
    type: BillType.income,
    amountCents: 800000,
    categoryId: salary.id,
    accountId: wx.id,
    account: wx.name,
    occurredAt: DateTime(now.year, now.month, 5, 9),
    merchant: '本月工资',
    memberId: me.id,
    tagIds: [foodId],
  );
  // 同一笔支出分两次退款共 3000，再部分报销 3000 → 净额 10000 - 3000 - 3000 = 4000。
  final refunds = RefundRepository(db);
  await refunds.addRefund(
    billId: b1,
    amountCents: 2000,
    occurredAt: DateTime(now.year, now.month, 11, 10),
    reason: '退了套餐',
  );
  await refunds.addRefund(
    billId: b1,
    amountCents: 1000,
    occurredAt: DateTime(now.year, now.month, 12, 10),
    reason: '退了饮料',
  );
  await repo.updateReimbursement(
    billId: b1,
    status: ReimburseStatus.done,
    reimbursedCents: 3000,
    reimbursedAt: DateTime(now.year, now.month, 13, 10),
    reimburseNote: '公司报销',
  );
  return (
    wxId: wx.id,
    foodId: foodId,
    teaId: teaId,
    b1: b1,
    b2: b2,
    b3: b3,
    homeExpense: 9000,
    homeIncome: 800000,
    homeBalance: 791000,
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    await loadTestFonts();
    await SvgAssetCache.preload();
  });

  test('验收1：账户同步往返（新建/改名级联/停用/迁移删除/老客户端兼容/预置不重复）', () async {
    final backend = FakeSyncBackend();
    TestDevice? a;
    TestDevice? b;
    try {
      a = await createTestDevice(backend, 'A');
      await _login(a, 'demo', 'demo-pass');

      final expectedDefaults = {
        for (final d in defaultAccounts) d.$1: accountUuidForName(d.$1),
      };
      expect(
        backend.recordsForTable('accounts').map((r) => r.uuid).toSet(),
        expectedDefaults.values.toSet(),
        reason: 'A 首次登录应把本机 4 个预置账户按确定性 uuid 上传，各一条',
      );

      b = await createTestDevice(backend, 'B');
      await _login(b, 'xiaotuan', 'tt-pass');

      final aAccRepo = AccountRepository(a.db);
      final bAccRepo = AccountRepository(b.db);
      final bInitial = await bAccRepo.getAccounts();
      expect(
        bInitial.map((x) => x.uuid).toSet(),
        expectedDefaults.values.toSet(),
        reason: 'B 登录后应复用服务端的 4 个预置账户，不应出现不同 uuid 的重复账户',
      );
      expect(
        bInitial.map((x) => x.name).toList()..sort(),
        ['微信支付', '支付宝', '银行卡', '现金']..sort(),
      );
      expect(
        backend.recordsForTable('accounts'),
        hasLength(4),
        reason: '两台手机都升到 v5 后，服务端预置账户不应重复',
      );

      // A 新建账户，并挂一笔账单和一条周期规则。
      final aLedger = (await a.db.select(a.db.ledgers).get()).first;
      final ccId = await aAccRepo.createAccount(
        ledgerId: aLedger.id,
        name: '招行信用卡',
        kind: AccountKind.credit,
        note: '尾号 1234',
        initialBalanceCents: -50000,
      );
      final ccUuid = (await aAccRepo.getAccount(ccId))!.uuid;
      final cats = await a.db.select(a.db.categories).get();
      final milkTea = cats.firstWhere(
        (c) => c.name == '奶茶' && c.kind == CategoryKind.expense,
      );
      final aBillRepo = BillRepository(a.db);
      final aMe = await myMemberId(a);
      final ccBillId = await aBillRepo.createBill(
        ledgerId: aLedger.id,
        type: BillType.expense,
        amountCents: 1200,
        categoryId: milkTea.id,
        accountId: ccId,
        account: '招行信用卡',
        occurredAt: DateTime(2026, 12, 10, 12),
        note: '刷信用卡',
        merchant: '招行消费',
        memberId: aMe,
      );
      final ccBillUuid = (await a.db.select(a.db.bills).get())
          .firstWhere((x) => x.id == ccBillId)
          .uuid;
      final rule = await RecurringRepository(a.db).createRule(
        ledgerId: aLedger.id,
        frequency: RecurringFrequency.monthly,
        startDate: DateTime(2099, 1, 1), // 不能到期，到期会自动生成账单再同步一轮
        type: BillType.expense,
        amountCents: 2500,
        accountId: ccId,
        account: '招行信用卡',
        merchant: '会员订阅',
        memberId: aMe,
      );
      await _syncBoth(a, b);

      var bCc = (await bAccRepo.getAccounts()).firstWhere(
        (x) => x.uuid == ccUuid,
      );
      expect(bCc.name, '招行信用卡');
      expect(bCc.kind, AccountKind.credit);
      expect(bCc.note, '尾号 1234');
      expect(bCc.initialBalance, -50000);
      expect(bCc.archived, isFalse);

      var bBill = (await b.db.select(b.db.bills).get()).firstWhere(
        (x) => x.uuid == ccBillUuid,
      );
      expect(bBill.account, '招行信用卡');
      expect(
        bBill.accountId,
        bCc.id,
        reason: 'B 的账单应通过 account_uuid 指向 B 本地的账户',
      );
      var bRule = (await b.db.select(b.db.recurringRules).get()).firstWhere(
        (x) => x.uuid == rule.uuid,
      );
      expect(bRule.account, '招行信用卡');
      expect(bRule.accountId, bCc.id);

      // A 改名：关联账单/规则里的 account 文本跟着改，并同步到 B。
      await aAccRepo.updateAccount(
        id: ccId,
        name: '招行 Visa',
        kind: AccountKind.credit,
        note: '尾号 1234',
        initialBalanceCents: -50000,
      );
      await _syncBoth(a, b);
      bCc = (await bAccRepo.getAccounts()).firstWhere((x) => x.uuid == ccUuid);
      expect(bCc.name, '招行 Visa');
      bBill = (await b.db.select(b.db.bills).get()).firstWhere(
        (x) => x.uuid == ccBillUuid,
      );
      expect(bBill.account, '招行 Visa', reason: '改名后账单的 account 文本应级联更新并同步');
      expect(bBill.accountId, bCc.id);
      bRule = (await b.db.select(b.db.recurringRules).get()).firstWhere(
        (x) => x.uuid == rule.uuid,
      );
      expect(bRule.account, '招行 Visa');
      expect(bRule.accountId, bCc.id);
      expect(
        backend
            .recordsForTable('bills')
            .firstWhere((r) => r.uuid == ccBillUuid)
            .data['account'],
        '招行 Visa',
      );

      // A 停用：同步到 B。
      await aAccRepo.setArchived(ccId, true);
      await _syncBoth(a, b);
      expect(
        (await bAccRepo.getAccounts())
            .firstWhere((x) => x.uuid == ccUuid)
            .archived,
        isTrue,
        reason: '停用状态应同步到另一台',
      );

      // A 新建临时账户 → 把账单迁移到「现金」→ 删除临时账户，同步到 B。
      final tempId = await aAccRepo.createAccount(
        ledgerId: aLedger.id,
        name: '临时钱包',
      );
      final tempUuid = (await aAccRepo.getAccount(tempId))!.uuid;
      final tempBillId = await aBillRepo.createBill(
        ledgerId: aLedger.id,
        type: BillType.expense,
        amountCents: 800,
        categoryId: milkTea.id,
        accountId: tempId,
        account: '临时钱包',
        occurredAt: DateTime(2026, 12, 11, 9),
        merchant: '临时消费',
      );
      final tempBillUuid = (await a.db.select(a.db.bills).get())
          .firstWhere((x) => x.id == tempBillId)
          .uuid;
      // 先同步一次，让 B 上也存在这个临时账户和挂它的账单。
      await _syncBoth(a, b);
      expect(
        (await bAccRepo.getAccounts()).any((x) => x.uuid == tempUuid),
        isTrue,
        reason: '新建的临时账户应同步到 B',
      );
      expect(
        (await b.db.select(b.db.bills).get())
            .firstWhere((x) => x.uuid == tempBillUuid)
            .account,
        '临时钱包',
      );

      final aCash = (await aAccRepo.getAccounts()).firstWhere(
        (x) => x.name == '现金',
      );
      expect(await aAccRepo.migrateAccount(fromId: tempId, toId: aCash.id), 1);
      await aAccRepo.deleteAccount(tempId);
      await _syncBoth(a, b);

      final bCash = (await bAccRepo.getAccounts()).firstWhere(
        (x) => x.uuid == aCash.uuid,
      );
      final bTempBill = (await b.db.select(b.db.bills).get()).firstWhere(
        (x) => x.uuid == tempBillUuid,
      );
      expect(bTempBill.accountId, bCash.id, reason: '迁移后的账单在 B 上应指向迁移目标账户');
      expect(bTempBill.account, '现金');
      expect(
        (await bAccRepo.getAccounts()).any((x) => x.uuid == tempUuid),
        isFalse,
        reason: '被删除的账户不应再出现在 B 的账户列表',
      );
      expect(
        (await b.db.select(b.db.accounts).get())
            .firstWhere((x) => x.uuid == tempUuid)
            .deletedAt,
        isNotNull,
      );
      expect(
        backend
            .recordsForTable('accounts')
            .firstWhere((r) => r.uuid == tempUuid)
            .deletedAt,
        isNotNull,
        reason: '删除账户应以软删（deleted_at）形式同步',
      );

      // 老客户端（v4）推送的账单：只有 account 文本，没有 account_uuid。
      backend.push(const [
        SyncRecord(
          table: 'bills',
          uuid: 'legacy-bill-0001',
          rev: 1,
          updatedAt: '2026-12-18T03:00:00.000Z',
          deviceId: 'old-phone',
          data: {
            'ledger_uuid': 'ledger-home',
            'type': 'expense',
            'amount': 1800,
            'category_uuid': null,
            'account': '支付宝',
            'occurred_at': '2026-12-18T02:00:00.000Z',
            'note': '老手机记的',
            'merchant': '便利店',
            'member_uuid': null,
          },
        ),
      ]);
      await b.service.syncNow();
      expect(b.service.state, SyncState.idle);
      final bAlipay = (await bAccRepo.getAccounts()).firstWhere(
        (x) => x.name == '支付宝',
      );
      final legacyBill = (await b.db.select(b.db.bills).get()).firstWhere(
        (x) => x.uuid == 'legacy-bill-0001',
      );
      expect(legacyBill.account, '支付宝');
      expect(
        legacyBill.accountId,
        bAlipay.id,
        reason: '老客户端账单没有 account_uuid，应按账户名关联到本账本的同名账户',
      );
      expect(legacyBill.amount, 1800);
    } finally {
      await a?.dispose();
      await b?.dispose();
    }
  });

  test('验收2：二级标签改挂父级同步（parent_uuid 正确，有子标签的一级标签不能挂到别处）', () async {
    final backend = FakeSyncBackend();
    TestDevice? a;
    TestDevice? b;
    try {
      a = await createTestDevice(backend, 'A');
      await _login(a, 'demo', 'demo-pass');
      final ledger = (await a.db.select(a.db.ledgers).get()).first;
      final repo = TagRepository(a.db);
      final foodId = await repo.createTag(ledgerId: ledger.id, name: '饮食');
      final milkTeaId = await repo.createTag(
        ledgerId: ledger.id,
        name: '奶茶',
        parentId: foodId,
      );
      final travelId = await repo.createTag(ledgerId: ledger.id, name: '出行');
      final fruitId = await repo.createTag(ledgerId: ledger.id, name: '水果');

      // 有子标签的一级标签不能挂到别的标签下。
      await expectLater(
        repo.reparentTag(id: foodId, parentId: travelId),
        throwsStateError,
        reason: '饮食还有子标签 奶茶，不能移到 出行 下面',
      );
      expect((await _tagById(repo, foodId)).parentId, isNull);
      // 不能挂到二级标签下（最多两级）。
      await expectLater(
        repo.reparentTag(id: fruitId, parentId: milkTeaId),
        throwsArgumentError,
      );
      expect((await _tagById(repo, fruitId)).parentId, isNull);
      // 不能挂到自己下面。
      await expectLater(
        repo.reparentTag(id: fruitId, parentId: fruitId),
        throwsArgumentError,
      );

      // 二级标签改挂到另一个一级标签。
      await repo.reparentTag(id: milkTeaId, parentId: travelId);
      expect((await _tagById(repo, milkTeaId)).parentId, travelId);
      final aFood = await _tagById(repo, foodId);
      final aMilkTea = await _tagById(repo, milkTeaId);
      final aTravel = await _tagById(repo, travelId);

      await a.service.syncNow();
      expect(a.service.state, SyncState.idle);
      final srvTags = backend.recordsForTable('tags');
      final srvMilkTea = srvTags.firstWhere((r) => r.uuid == aMilkTea.uuid);
      expect(srvMilkTea.data['parent_uuid'], aTravel.uuid);
      expect(srvMilkTea.data['parent_uuid'], isNot(aFood.uuid));

      b = await createTestDevice(backend, 'B');
      await _login(b, 'xiaotuan', 'tt-pass');
      final bRepo = TagRepository(b.db);
      final bTags = await bRepo.getTags();
      final bTravel = bTags.firstWhere((t) => t.uuid == aTravel.uuid);
      final bMilkTea = bTags.firstWhere((t) => t.uuid == aMilkTea.uuid);
      final bFood = bTags.firstWhere((t) => t.uuid == aFood.uuid);
      expect(bMilkTea.parentId, bTravel.id, reason: '改挂后的父级应落到 B 本地的「出行」标签');
      expect(bTravel.parentId, isNull);
      expect(bFood.parentId, isNull);

      // 反向：B 再把「奶茶」挂回「饮食」，同步到 A。
      await bRepo.reparentTag(id: bMilkTea.id, parentId: bFood.id);
      await _syncBoth(b, a);
      expect((await _tagById(repo, milkTeaId)).parentId, foodId);
      expect((await _tagById(repo, travelId)).parentId, isNull);
    } finally {
      await a?.dispose();
      await b?.dispose();
    }
  });

  test('验收3：标签/账户详情净额（多次退款 + 部分报销）与主页汇总一致', () async {
    final db = await _seededDb('device-accept-net');
    addTearDown(db.close);
    final data = await _seedNetData(db);
    final start = DateTime(DateTime.now().year, DateTime.now().month, 1);
    final end = DateTime(DateTime.now().year, DateTime.now().month + 1, 1);
    final repo = BillRepository(db);

    // 单笔详情：退款 2000 + 1000，报销 3000（部分），净额 4000。
    final detail = (await repo.getBillDetail(data.b1))!;
    expect(detail.refundedCents, 3000);
    expect(detail.reimbursedCents, 3000);
    expect(detail.netAmountCents, 4000);

    final list = await repo.getBillList(start: start, end: end);
    expect(list.firstWhere((it) => it.bill.id == data.b1).netAmountCents, 4000);
    expect(list.firstWhere((it) => it.bill.id == data.b2).netAmountCents, 5000);

    // 主页月度汇总。
    final home = await repo.getMonthSummary(start: start, end: end);
    expect(
      home.expenseNetCents,
      data.homeExpense,
      reason: '支出净额 = 4000 + 5000',
    );
    expect(home.incomeCents, data.homeIncome);
    expect(home.balanceCents, data.homeBalance);
    expect(home.refundedCents, 3000);
    expect(home.reimbursedCents, 3000);

    // 标签详情：选一级标签「餐饮」要包含二级「下午茶」下的那笔。
    final tagItems = await repo.getBillList(
      start: start,
      end: end,
      tagId: data.foodId,
    );
    expect(tagItems.map((it) => it.bill.id).toSet(), {
      data.b1,
      data.b2,
      data.b3,
    });
    final tagSummary = summarizeBillItems(tagItems);
    expect(tagSummary.expenseNetCents, home.expenseNetCents);
    expect(tagSummary.incomeCents, home.incomeCents);
    expect(tagSummary.balanceCents, home.balanceCents);
    final tagMonth = await repo.getMonthSummary(
      start: start,
      end: end,
      tagId: data.foodId,
    );
    expect(tagMonth.expenseNetCents, home.expenseNetCents);
    expect(tagMonth.incomeCents, home.incomeCents);
    expect(tagMonth.balanceCents, home.balanceCents);

    // 账户详情：本月的账都在「微信支付」下，汇总应与主页完全一致。
    final accountItems = await repo.getBillList(
      start: start,
      end: end,
      accountId: data.wxId,
    );
    expect(accountItems.map((it) => it.bill.id).toSet(), {
      data.b1,
      data.b2,
      data.b3,
    });
    final accountSummary = summarizeBillItems(accountItems);
    expect(accountSummary.expenseNetCents, home.expenseNetCents);
    expect(accountSummary.incomeCents, home.incomeCents);
    expect(accountSummary.balanceCents, home.balanceCents);
    expect(accountSummary.expenseNetCents, data.homeExpense);
    expect(accountSummary.incomeCents, data.homeIncome);
    expect(accountSummary.balanceCents, data.homeBalance);
  });

  testWidgets('验收3b：账户详情与标签详情页面显示的概览与主页口径一致', (tester) async {
    late int wxId;
    late int foodId;
    late int childBillId;
    final h = await _pumpApp(
      tester,
      prepare: (db) async {
        final data = await _seedNetData(db);
        wxId = data.wxId;
        foodId = data.foodId;
        childBillId = data.b2;
      },
    );

    // 账户详情页。
    h.container.read(appRouterProvider).push(AppRoutes.accountDetailPath(wxId));
    await tester.pumpAndSettle();
    await _settle(tester);
    expect(find.byType(AccountDetailPage), findsOneWidget);
    expect(
      tester
          .widget<Text>(find.byKey(const ValueKey('collection-expense')))
          .data,
      '¥90.00',
    );
    expect(
      tester.widget<Text>(find.byKey(const ValueKey('collection-income'))).data,
      '¥8,000.00',
    );
    expect(
      tester
          .widget<Text>(find.byKey(const ValueKey('collection-balance')))
          .data,
      '¥7,910.00',
    );
    expect(
      find.byKey(ValueKey('collection-bill-$childBillId')),
      findsOneWidget,
    );

    h.container.read(appRouterProvider).pop();
    await tester.pumpAndSettle();

    // 标签详情页：一级标签「餐饮」包含二级标签下的账单。
    h.container.read(appRouterProvider).push(AppRoutes.tagDetailPath(foodId));
    await tester.pumpAndSettle();
    await _settle(tester);
    expect(find.byType(TagDetailPage), findsOneWidget);
    expect(
      tester
          .widget<Text>(find.byKey(const ValueKey('collection-expense')))
          .data,
      '¥90.00',
    );
    expect(
      tester.widget<Text>(find.byKey(const ValueKey('collection-income'))).data,
      '¥8,000.00',
    );
    expect(
      tester
          .widget<Text>(find.byKey(const ValueKey('collection-balance')))
          .data,
      '¥7,910.00',
    );
    expect(
      find.byKey(ValueKey('collection-bill-$childBillId')),
      findsOneWidget,
    );
  });

  test('验收4：批量编辑 50 笔（一起加标签、删除）的 outbox 与同步结果', () async {
    final backend = FakeSyncBackend();
    TestDevice? a;
    TestDevice? b;
    try {
      a = await createTestDevice(backend, 'A');
      await _login(a, 'demo', 'demo-pass');
      b = await createTestDevice(backend, 'B');
      await _login(b, 'xiaotuan', 'tt-pass');

      final ledger = (await a.db.select(a.db.ledgers).get()).first;
      final cats = await a.db.select(a.db.categories).get();
      final milkTea = cats.firstWhere(
        (c) => c.name == '奶茶' && c.kind == CategoryKind.expense,
      );
      final tagRepo = TagRepository(a.db);
      final tagA = await tagRepo.createTag(ledgerId: ledger.id, name: '年度');
      final tagB = await tagRepo.createTag(ledgerId: ledger.id, name: '报销');
      final aTags = await tagRepo.getTags();
      final aTagA = aTags.firstWhere((t) => t.id == tagA);
      final aTagB = aTags.firstWhere((t) => t.id == tagB);
      final aBillRepo = BillRepository(a.db);
      final accounts = await AccountRepository(a.db).getAccounts();
      final wx = accounts.firstWhere((x) => x.name == '微信支付');
      final aMe = await myMemberId(a);

      final ids = <int>[];
      for (var i = 0; i < 50; i++) {
        ids.add(
          await aBillRepo.createBill(
            ledgerId: ledger.id,
            type: BillType.expense,
            amountCents: 100 + i,
            categoryId: milkTea.id,
            accountId: wx.id,
            account: wx.name,
            occurredAt: DateTime(2026, 12, 1 + (i % 18), 12),
            merchant: '批量账单 $i',
            memberId: aMe,
          ),
        );
      }
      await _syncBoth(a, b);
      expect(await activeBills(b), hasLength(50));

      final aBillsBefore = await activeBills(a);
      expect(aBillsBefore, hasLength(50));

      // 50 笔一起加两个标签。
      await aBillRepo.batchAddTags(ids, [tagA, tagB]);
      final outboxAfterAdd = await a.db.select(a.db.syncOutbox).get();
      expect(outboxAfterAdd.where((o) => o.tableKey == 'bills'), hasLength(50));
      expect(
        outboxAfterAdd.where((o) => o.tableKey == 'bill_tags'),
        hasLength(100),
      );

      final pendingAfterAdd = await SyncEngine(
        db: a.db,
        mediaStore: a.store,
      ).pendingRecords();
      final pendingBills = pendingAfterAdd
          .where((r) => r.table == 'bills')
          .toList();
      final pendingLinks = pendingAfterAdd
          .where((r) => r.table == 'bill_tags')
          .toList();
      expect(pendingBills, hasLength(50));
      expect(pendingLinks, hasLength(100));
      expect(pendingBills.every((r) => r.deletedAt == null), isTrue);
      expect(pendingBills.map((r) => r.uuid).toSet(), {
        for (final bill in aBillsBefore) bill.uuid,
      });
      expect(pendingLinks.every((r) => r.data['bill_uuid'] != null), isTrue);
      expect(pendingLinks.every((r) => r.data['tag_uuid'] != null), isTrue);

      await _syncBoth(a, b);
      final bBillsAfterAdd = await activeBills(b);
      expect(bBillsAfterAdd, hasLength(50));
      final bTags = await TagRepository(b.db).getTags();
      final bTagA = bTags.firstWhere((t) => t.uuid == aTagA.uuid).id;
      final bTagB = bTags.firstWhere((t) => t.uuid == aTagB.uuid).id;
      final bLinks = await b.db.select(b.db.billTags).get();
      for (final bill in bBillsAfterAdd) {
        final activeTagIds = bLinks
            .where((l) => l.deletedAt == null && l.billId == bill.id)
            .map((l) => l.tagId)
            .toSet();
        expect(activeTagIds, {
          bTagA,
          bTagB,
        }, reason: 'B 上的「${bill.merchant}」应带上刚加的两个标签');
      }
      expect(
        backend.recordsForTable('bill_tags').where((r) => r.deletedAt == null),
        hasLength(100),
      );

      // 给其中两笔加退款、一笔加附件，同步后再批量删除，验证级联墓碑一起同步。
      final refundRepo = RefundRepository(a.db);
      await refundRepo.addRefund(
        billId: ids[0],
        amountCents: 50,
        occurredAt: DateTime(2026, 12, 15),
        reason: '部分退',
      );
      await refundRepo.addRefund(
        billId: ids[1],
        amountCents: 60,
        occurredAt: DateTime(2026, 12, 15),
        reason: '部分退',
      );
      final demoBytes = File('assets/demo/demo_1.png').readAsBytesSync();
      final stored = await a.store.importBytes(
        Uint8List.fromList(demoBytes),
        extension: '.png',
        kind: 'bill',
      );
      await AttachmentRepository(a.db).addAttachments(
        ownerType: AttachmentOwnerType.bill,
        ownerId: ids[2],
        items: [
          NewAttachment(
            sha256: stored.sha256,
            originalPath: stored.originalPath,
            thumbPath: stored.thumbPath,
            width: stored.width,
            height: stored.height,
            kind: 'bill',
          ),
        ],
      );
      await _syncBoth(a, b);
      expect(await b.db.select(b.db.refunds).get(), hasLength(2));
      expect(await b.db.select(b.db.attachments).get(), hasLength(1));

      // 50 笔一起删除（软删，账单连带退款、附件）。
      await aBillRepo.batchDeleteBills(ids);
      final pendingAfterDelete = await SyncEngine(
        db: a.db,
        mediaStore: a.store,
      ).pendingRecords();
      final billTombs = pendingAfterDelete
          .where((r) => r.table == 'bills' && r.deletedAt != null)
          .toList();
      expect(billTombs, hasLength(50), reason: '50 笔都应生成带 deleted_at 的删除记录');
      expect(billTombs.map((r) => r.uuid).toSet(), {
        for (final bill in aBillsBefore) bill.uuid,
      });
      expect(billTombs.every((r) => r.rev >= 3), isTrue);
      expect(
        pendingAfterDelete.where(
          (r) => r.table == 'refunds' && r.deletedAt != null,
        ),
        hasLength(2),
      );
      expect(
        pendingAfterDelete.where(
          (r) => r.table == 'attachments' && r.deletedAt != null,
        ),
        hasLength(1),
      );

      await _syncBoth(a, b);
      expect(await activeBills(b), isEmpty, reason: '批量删除同步后 B 上这 50 笔应全部消失');
      final bAllBills = await b.db.select(b.db.bills).get();
      expect(bAllBills.where((x) => x.deletedAt != null), hasLength(50));
      final bRefunds = await b.db.select(b.db.refunds).get();
      expect(bRefunds, hasLength(2));
      expect(bRefunds.every((r) => r.deletedAt != null), isTrue);
      final bAttachments = await b.db.select(b.db.attachments).get();
      expect(bAttachments, hasLength(1));
      expect(bAttachments.single.deletedAt, isNotNull);
      final srvIds = {for (final bill in aBillsBefore) bill.uuid};
      final srvBills = backend
          .recordsForTable('bills')
          .where((r) => srvIds.contains(r.uuid))
          .toList();
      expect(srvBills, hasLength(50));
      expect(srvBills.every((r) => r.deletedAt != null), isTrue);
    } finally {
      await a?.dispose();
      await b?.dispose();
    }
  });

  test('验收5：搜索边界（金额写法、二级分类名、成员名、跨月份日期范围）', () async {
    final db = await _seededDb('device-accept-search');
    addTearDown(db.close);
    final ledger = (await db.select(db.ledgers).get()).first;
    final accounts = await AccountRepository(db).getAccounts();
    final wx = accounts.firstWhere((a) => a.name == '微信支付');
    final alipay = accounts.firstWhere((a) => a.name == '支付宝');
    final bank = accounts.firstWhere((a) => a.name == '银行卡');
    final members = await MemberRepository(db).getMembers();
    final me = members.firstWhere((m) => m.isDefault);
    final her = members.firstWhere((m) => !m.isDefault);
    final cats = await db.select(db.categories).get();
    final milkTea = cats.firstWhere(
      (c) => c.name == '奶茶' && c.kind == CategoryKind.expense,
    );
    final coffee = cats.firstWhere(
      (c) => c.name == '咖啡' && c.kind == CategoryKind.expense,
    );
    final daily = cats.firstWhere(
      (c) => c.name == '日用' && c.kind == CategoryKind.expense,
    );
    final salary = cats.firstWhere(
      (c) => c.name == '工资' && c.kind == CategoryKind.income,
    );
    final tagRepo = TagRepository(db);
    final weekendTag = await tagRepo.createTag(ledgerId: ledger.id, name: '周末');
    final repo = BillRepository(db);

    // ¥23.50 的支出（二级分类「奶茶」）。
    await repo.createBill(
      ledgerId: ledger.id,
      type: BillType.expense,
      amountCents: 2350,
      categoryId: milkTea.id,
      accountId: wx.id,
      account: wx.name,
      occurredAt: DateTime(2026, 12, 10, 14),
      note: '和同事下午茶',
      merchant: '星巴克咖啡',
      memberId: me.id,
      tagIds: [weekendTag],
    );
    // 原价 ¥30.00、退款 ¥6.50 → 净额 ¥23.50（金额搜索也要匹配净额）。
    final refundedId = await repo.createBill(
      ledgerId: ledger.id,
      type: BillType.expense,
      amountCents: 3000,
      categoryId: coffee.id,
      accountId: wx.id,
      account: wx.name,
      occurredAt: DateTime(2026, 12, 11, 14),
      note: '先买后退',
      merchant: '退款小店',
      memberId: me.id,
    );
    await RefundRepository(db).addRefund(
      billId: refundedId,
      amountCents: 650,
      occurredAt: DateTime(2026, 12, 11, 15),
      reason: '部分退',
    );
    // 跨月：11 月 1 日 00:00（起点含）、11 月 20 日、12 月 1 日 00:00（终点不含）。
    await repo.createBill(
      ledgerId: ledger.id,
      type: BillType.expense,
      amountCents: 200,
      categoryId: daily.id,
      accountId: alipay.id,
      account: alipay.name,
      occurredAt: DateTime(2026, 11, 1),
      merchant: '月初零点',
      memberId: her.id,
    );
    await repo.createBill(
      ledgerId: ledger.id,
      type: BillType.expense,
      amountCents: 15650,
      categoryId: daily.id,
      accountId: alipay.id,
      account: alipay.name,
      occurredAt: DateTime(2026, 11, 20, 18),
      note: '囤货采购',
      merchant: '超市采购',
      memberId: her.id,
    );
    await repo.createBill(
      ledgerId: ledger.id,
      type: BillType.expense,
      amountCents: 100,
      categoryId: daily.id,
      accountId: alipay.id,
      account: alipay.name,
      occurredAt: DateTime(2026, 12, 1),
      merchant: '月初第一笔',
      memberId: her.id,
    );
    await repo.createBill(
      ledgerId: ledger.id,
      type: BillType.income,
      amountCents: 800000,
      categoryId: salary.id,
      accountId: bank.id,
      account: bank.name,
      occurredAt: DateTime(2026, 12, 5, 9),
      note: '12月工资',
      merchant: '本月工资',
      memberId: me.id,
    );

    Future<Set<String>> search(
      String q, {
      DateTime? start,
      DateTime? end,
      BillType? type,
    }) async {
      final list = filterBills(
        await repo.getAllItems(),
        await db.select(db.categories).get(),
        query: q,
        start: start,
        end: end,
        type: type,
      );
      return {for (final it in list) it.bill.merchant};
    }

    // 金额的各种写法都命中 ¥23.50：原金额命中，以及退款后的净额命中。
    for (final q in [
      '23.5',
      '23.50',
      '¥23.5',
      '¥23.50',
      '￥23.5',
      '￥23.50',
      '23.5元',
      '23.50元',
    ]) {
      expect(await search(q), {
        '星巴克咖啡',
        '退款小店',
      }, reason: '金额写法「$q」应匹配原金额或净额为 ¥23.50 的账单');
    }
    expect(
      await search('2350'),
      isEmpty,
      reason: '「2350」是 2350 元，不应匹配 23.50 元',
    );
    expect(await search('23.51'), isEmpty);

    // 二级分类名、父分类名、标签名。
    expect(await search('奶茶'), {'星巴克咖啡'}, reason: '二级分类名「奶茶」应命中');
    expect(await search('咖啡'), {'星巴克咖啡', '退款小店'}, reason: '商户名和二级分类名都能命中');
    expect(await search('餐饮'), {'星巴克咖啡', '退款小店'}, reason: '父分类名应带出所有子分类账单');
    expect(await search('周末'), {'星巴克咖啡'}, reason: '标签名也应命中');

    // 成员名。
    expect(await search('她'), {
      '月初零点',
      '超市采购',
      '月初第一笔',
    }, reason: '按成员名「她」应命中她的 3 笔账');
    expect(await search('我'), {
      '星巴克咖啡',
      '退款小店',
      '本月工资',
    }, reason: '按成员名「我」应命中我的 3 笔账');

    // 日期范围：起点含，终点不含。
    expect(
      await search(
        '',
        start: DateTime(2026, 11, 1),
        end: DateTime(2026, 12, 1),
      ),
      {'月初零点', '超市采购'},
      reason: '11 月 1 日 00:00 的账应包含，12 月 1 日 00:00 的账应排除',
    );
    expect(
      await search(
        '',
        start: DateTime(2026, 11, 20),
        end: DateTime(2026, 11, 21),
      ),
      {'超市采购'},
    );
    expect(
      await search('', start: DateTime(2026, 12, 1), end: DateTime(2027, 1, 1)),
      {'星巴克咖啡', '退款小店', '月初第一笔', '本月工资'},
    );

    // 收支筛选。
    expect(
      await search(
        '',
        start: DateTime(2026, 12, 1),
        end: DateTime(2027, 1, 1),
        type: BillType.income,
      ),
      {'本月工资'},
    );
    expect(
      await search(
        '',
        start: DateTime(2026, 12, 1),
        end: DateTime(2027, 1, 1),
        type: BillType.expense,
      ),
      {'星巴克咖啡', '退款小店', '月初第一笔'},
    );

    // 关键词 + 日期范围组合：12 月 11 日 00:00 作为终点时，12 月 11 日 14:00 的账不在范围内。
    expect(
      await search(
        '23.5',
        start: DateTime(2026, 12, 1),
        end: DateTime(2026, 12, 11),
      ),
      {'星巴克咖啡'},
    );
    expect(
      await search(
        '23.5',
        start: DateTime(2026, 12, 1),
        end: DateTime(2026, 12, 12),
      ),
      {'星巴克咖啡', '退款小店'},
    );

    expect(await search('完全不存在的关键词'), isEmpty);
  });
}
