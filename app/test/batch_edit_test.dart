import 'dart:io';

import 'package:drift/drift.dart' hide isNotNull, isNull;
import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:chengtuan_ledger/app.dart';
import 'package:chengtuan_ledger/core/theme/theme_controller.dart';
import 'package:chengtuan_ledger/core/widgets/svg_asset_cache.dart';
import 'package:chengtuan_ledger/data/database/app_database.dart';
import 'package:chengtuan_ledger/data/database/tables.dart';
import 'package:chengtuan_ledger/data/media/media_store.dart';
import 'package:chengtuan_ledger/data/providers.dart';
import 'package:chengtuan_ledger/data/repositories/account_repository.dart';
import 'package:chengtuan_ledger/data/repositories/bill_repository.dart';
import 'package:chengtuan_ledger/data/repositories/member_repository.dart';
import 'package:chengtuan_ledger/data/repositories/refund_repository.dart';
import 'package:chengtuan_ledger/data/repositories/tag_repository.dart';
import 'package:chengtuan_ledger/data/seed/seed_data.dart';
import 'package:chengtuan_ledger/features/add_bill/add_bill_page.dart';

import 'test_fonts.dart';

Future<void> _settle(WidgetTester tester, [int rounds = 3]) async {
  for (var i = 0; i < rounds; i++) {
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 30)));
    await tester.pump();
  }
  await tester.pumpAndSettle();
}

class _Harness {
  _Harness({required this.container, required this.db, required this.tmpDir});

  final ProviderContainer container;
  final AppDatabase db;
  final Directory tmpDir;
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
    tmpDir = await Directory.systemTemp.createTemp('chengtuan_batch_ui_');
    store = MediaStore(Directory('${tmpDir.path}/support'));
    await store.ensureDirectories();
    db = AppDatabase(NativeDatabase.memory(), deviceId: 'batch-ui-device');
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
  await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 150)));
  await tester.pump(const Duration(milliseconds: 50));
  await tester.pumpAndSettle(const Duration(milliseconds: 100));
  return _Harness(container: container, db: db, tmpDir: tmpDir);
}

Future<int> _createBill(
  AppDatabase db, {
  required String merchant,
  required int cents,
  List<int> tagIds = const [],
  int? accountId,
  String account = '',
  int? memberId,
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
    accountId: accountId,
    account: account,
    occurredAt: DateTime(now.year, now.month, 15, 12),
    merchant: merchant,
    title: merchant,
    tagIds: tagIds,
    memberId: memberId,
  );
}

Future<Set<int>> _activeTagIds(AppDatabase db, int billId) async {
  final rows = await (db.select(db.billTags)
        ..where((bt) => bt.billId.equals(billId) & bt.deletedAt.isNull()))
      .get();
  return {for (final r in rows) r.tagId};
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    await loadTestFonts();
    await SvgAssetCache.preload();
  });

  test('账单批量编辑仓库：加/去标签、改分类/账户/成员/报销、删除，全部入同步队列', () async {
    final db = AppDatabase(NativeDatabase.memory(), deviceId: 'device-batch');
    addTearDown(db.close);
    await seedIfNeeded(db, now: DateTime(2026, 12, 1));
    final ledger = (await db.select(db.ledgers).get()).first;
    final cats = await db.select(db.categories).get();
    final milkTea =
        cats.firstWhere((c) => c.name == '奶茶' && c.kind == CategoryKind.expense);
    final coffee =
        cats.firstWhere((c) => c.name == '咖啡' && c.kind == CategoryKind.expense);
    final memberRepo = MemberRepository(db);
    final members = await memberRepo.getMembers();
    final me = members.firstWhere((m) => m.isDefault);
    final her = members.firstWhere((m) => !m.isDefault);
    final accounts = await AccountRepository(db).getAccounts();
    final wx = accounts.firstWhere((a) => a.name == '微信支付');
    final alipay = accounts.firstWhere((a) => a.name == '支付宝');
    final tagRepo = TagRepository(db);
    final tagA = await tagRepo.createTag(ledgerId: ledger.id, name: '出差');
    final tagB = await tagRepo.createTag(ledgerId: ledger.id, name: '报销');
    final billRepo = BillRepository(db);
    final b1 = await _createBill(db, merchant: '账单一', cents: 1000, accountId: wx.id, account: wx.name, memberId: me.id);
    final b2 = await _createBill(db, merchant: '账单二', cents: 2000, accountId: wx.id, account: wx.name, memberId: me.id);
    final b3 = await _createBill(db, merchant: '账单三', cents: 3000, accountId: wx.id, account: wx.name, memberId: me.id);
    await RefundRepository(db).addRefund(
      billId: b1,
      amountCents: 100,
      occurredAt: DateTime(2026, 12, 18),
      reason: '部分退',
    );

    // 批量加两个标签。
    await billRepo.batchAddTags([b1, b2], [tagA, tagB]);
    expect(await _activeTagIds(db, b1), {tagA, tagB});
    expect(await _activeTagIds(db, b2), {tagA, tagB});
    expect(await _activeTagIds(db, b3), isEmpty);
    var row = (await db.select(db.bills).get()).firstWhere((b) => b.id == b1);
    expect(row.rev, 2);
    final outbox = await db.select(db.syncOutbox).get();
    expect(outbox.any((o) => o.tableKey == 'bills' && o.rowUuid == row.uuid), isTrue);
    expect(outbox.any((o) => o.tableKey == 'bill_tags'), isTrue);

    // 批量去标签：只去掉 b1 的 tagA。
    await billRepo.batchRemoveTags([b1], [tagA]);
    expect(await _activeTagIds(db, b1), {tagB});
    expect(await _activeTagIds(db, b2), {tagA, tagB});

    // 改分类、账户、成员。
    await billRepo.batchSetCategory([b1, b2], coffee.id);
    await billRepo.batchSetAccount([b1], alipay.id);
    await billRepo.batchSetMember([b1], her.id);
    var r1 = (await db.select(db.bills).get()).firstWhere((b) => b.id == b1);
    var r2 = (await db.select(db.bills).get()).firstWhere((b) => b.id == b2);
    expect(r1.categoryId, coffee.id);
    expect(r2.categoryId, coffee.id);
    expect(r1.accountId, alipay.id);
    expect(r1.account, '支付宝');
    expect(r1.memberId, her.id);
    expect(r2.memberId, me.id);
    expect(milkTea.id, isNot(coffee.id));

    // 批量改报销状态：待报销 → 已报销（全额）→ 不报销。
    await billRepo.batchSetReimbursement([b1, b2], ReimburseStatus.pending);
    r1 = (await db.select(db.bills).get()).firstWhere((b) => b.id == b1);
    expect(r1.reimburseStatus, ReimburseStatus.pending);
    expect(r1.reimbursedAmount, 0);
    await billRepo.batchSetReimbursement([b2], ReimburseStatus.done);
    r2 = (await db.select(db.bills).get()).firstWhere((b) => b.id == b2);
    expect(r2.reimburseStatus, ReimburseStatus.done);
    expect(r2.reimbursedAmount, 2000);
    expect(r2.reimbursedAt, isNotNull);
    await billRepo.batchSetReimbursement([b2], ReimburseStatus.none);
    r2 = (await db.select(db.bills).get()).firstWhere((b) => b.id == b2);
    expect(r2.reimburseStatus, ReimburseStatus.none);
    expect(r2.reimbursedAmount, 0);
    expect(r2.reimbursedAt, isNull);

    // 删账单之前就单独删掉的退款和标签，撤销时不能跟着回来（时间只存到秒，往前挪一点）。
    final earlier = Value(DateTime.now().subtract(const Duration(minutes: 5)));
    await (db.update(db.billTags)..where((bt) => bt.deletedAt.isNotNull())).write(BillTagsCompanion(deletedAt: earlier));
    final gone = await RefundRepository(db).addRefund(billId: b1, amountCents: 50, occurredAt: DateTime(2026, 12, 19), reason: '记错了');
    await (db.update(db.refunds)..where((r) => r.id.equals(gone)))
        .write(RefundsCompanion(deletedAt: earlier));

    // 批量删除：账单、退款一起软删，未选中的 b3 保留；都会进同步队列。
    await billRepo.batchDeleteBills([b1, b2]);
    final bills = await db.select(db.bills).get();
    expect(bills.firstWhere((b) => b.id == b1).deletedAt, isNotNull);
    expect(bills.firstWhere((b) => b.id == b2).deletedAt, isNotNull);
    expect(bills.firstWhere((b) => b.id == b3).deletedAt, isNull);
    var refunds = await db.select(db.refunds).get();
    expect(refunds.every((r) => r.deletedAt != null), isTrue);
    expect(await _activeTagIds(db, b1), isEmpty);

    // 撤销：账单、一起删的退款和标签都回来；多撤一次、没删过的不受影响。
    expect(await billRepo.restoreBills([b1, b2, b3]), 2);
    expect(await billRepo.restoreBills([b1, b2]), 0);
    expect(await billRepo.getBill(b1), isNotNull);
    expect(await billRepo.getBill(b2), isNotNull);
    expect(await _activeTagIds(db, b1), {tagB});
    expect(await _activeTagIds(db, b2), {tagA, tagB});
    refunds = await db.select(db.refunds).get();
    expect(refunds.where((r) => r.deletedAt == null).single.reason, '部分退');
  });

  testWidgets('主页多选批量编辑：长按进入、全选、加/去标签、改分类/账户/成员/报销、删除', (tester) async {
    late int billA;
    late int billB;
    late int billC;
    late int tagId;
    late int coffeeId;
    late int alipayId;
    late int herId;
    final h = await _pumpApp(tester, prepare: (db) async {
      final ledger = (await db.select(db.ledgers).get()).first;
      tagId = await TagRepository(db).createTag(ledgerId: ledger.id, name: '出差');
      final cats = await db.select(db.categories).get();
      coffeeId = cats.firstWhere((c) => c.name == '咖啡' && c.kind == CategoryKind.expense).id;
      final accounts = await AccountRepository(db).getAccounts();
      alipayId = accounts.firstWhere((a) => a.name == '支付宝').id;
      final members = await MemberRepository(db).getMembers();
      herId = members.firstWhere((m) => !m.isDefault).id;
      billA = await _createBill(db, merchant: '账单A', cents: 1000);
      billB = await _createBill(db, merchant: '账单B', cents: 2000);
      billC = await _createBill(db, merchant: '账单C', cents: 3000);
    });
    expect(find.text('账单A'), findsOneWidget);
    expect(find.text('账单B'), findsOneWidget);
    expect(find.text('账单C'), findsOneWidget);

    // 长按账单A进入多选，点账单B再加选。
    await tester.longPress(find.text('账单A'));
    await tester.pumpAndSettle();
    expect(find.textContaining('已选 1 / 共 3 笔'), findsOneWidget);
    expect(find.byKey(const ValueKey('batch-action-add-tag')), findsOneWidget);
    await tester.tap(find.text('账单B'));
    await tester.pumpAndSettle();
    expect(find.textContaining('已选 2 / 共 3 笔'), findsOneWidget);

    // 全选 3 笔 → 加标签「出差」。
    await tester.tap(find.byKey(const ValueKey('batch-select-all')));
    await tester.pumpAndSettle();
    expect(find.textContaining('已选 3 / 共 3 笔'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('batch-action-add-tag')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(ValueKey('batch-tag-$tagId')));
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('batch-tag-confirm')));
    await tester.pumpAndSettle();
    await _settle(tester);
    expect(await _activeTagIds(h.db, billA), {tagId});
    expect(await _activeTagIds(h.db, billB), {tagId});
    expect(await _activeTagIds(h.db, billC), {tagId});
    expect(find.byKey(const ValueKey('batch-cancel')), findsNothing, reason: '操作完成后退出多选');

    // 选 A、B 去标签：C 保留标签。
    await tester.longPress(find.text('账单A'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('账单B'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('batch-action-remove-tag')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(ValueKey('batch-tag-$tagId')));
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('batch-tag-confirm')));
    await tester.pumpAndSettle();
    await _settle(tester);
    expect(await _activeTagIds(h.db, billA), isEmpty);
    expect(await _activeTagIds(h.db, billB), isEmpty);
    expect(await _activeTagIds(h.db, billC), {tagId});

    // 改分类。
    await tester.longPress(find.text('账单A'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('batch-action-category')));
    await tester.pumpAndSettle();
    // 平铺选分类：点一级「餐饮」展开，再点二级「咖啡」，确定。
    final coffeeParent = (await (h.db.select(h.db.categories)..where((c) => c.id.equals(coffeeId))).getSingle()).parentId!;
    await tester.tap(find.byKey(ValueKey('batch-category-top-$coffeeParent')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(ValueKey('batch-category-child-$coffeeId')));
    await tester.pumpAndSettle();
    expect(find.text('选中：餐饮 / 咖啡'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('batch-category-confirm')));
    await tester.pumpAndSettle();
    await _settle(tester);
    var row = (await h.db.select(h.db.bills).get()).firstWhere((b) => b.id == billA);
    expect(row.categoryId, coffeeId);

    // 改账户。
    await tester.longPress(find.text('账单A'));
    await tester.pumpAndSettle();
    expect(find.textContaining('已选 1 / 共'), findsOneWidget, reason: '改账户前应进入多选');
    await tester.tap(find.byKey(const ValueKey('batch-action-account')));
    await tester.pumpAndSettle();
    expect(find.textContaining('把 1 笔账单改到账户'), findsOneWidget, reason: '账户选择面板应打开');
    await tester.tap(find.byKey(ValueKey('batch-account-$alipayId')));
    await tester.pumpAndSettle();
    await _settle(tester);
    row = (await h.db.select(h.db.bills).get()).firstWhere((b) => b.id == billA);
    expect(row.accountId, alipayId);
    expect(row.account, '支付宝');

    // 改成员。
    await tester.longPress(find.text('账单A'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('batch-action-member')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(ValueKey('batch-member-$herId')));
    await tester.pumpAndSettle();
    await _settle(tester);
    row = (await h.db.select(h.db.bills).get()).firstWhere((b) => b.id == billA);
    expect(row.memberId, herId);

    // 改报销：A、B 标待报销，再把 B 改已报销（全额 2000）。
    await tester.longPress(find.text('账单A'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('账单B'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('batch-action-reimburse')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('batch-reimburse-pending')));
    await tester.pumpAndSettle();
    await _settle(tester);
    row = (await h.db.select(h.db.bills).get()).firstWhere((b) => b.id == billA);
    final rowB = (await h.db.select(h.db.bills).get()).firstWhere((b) => b.id == billB);
    expect(row.reimburseStatus, ReimburseStatus.pending);
    expect(rowB.reimburseStatus, ReimburseStatus.pending);

    await tester.longPress(find.text('账单B'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('batch-action-reimburse')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('batch-reimburse-done')));
    await tester.pumpAndSettle();
    await _settle(tester);
    final rowBDone = (await h.db.select(h.db.bills).get()).firstWhere((b) => b.id == billB);
    expect(rowBDone.reimburseStatus, ReimburseStatus.done);
    expect(rowBDone.reimbursedAmount, 2000);

    // 删除账单C 前先测试取消多选。
    await tester.longPress(find.text('账单C'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('batch-cancel')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('batch-cancel')), findsNothing);

    await tester.longPress(find.text('账单C'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('batch-action-delete')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('batch-delete-confirm')));
    await tester.pumpAndSettle();
    await _settle(tester);
    final cRow = (await h.db.select(h.db.bills).get()).firstWhere((b) => b.id == billC);
    expect(cRow.deletedAt, isNotNull);
    expect(find.text('账单C'), findsNothing);
    expect(find.text('账单A'), findsOneWidget);
    expect(find.text('账单B'), findsOneWidget);
    // 删错了：点提示上的「撤销」就回来。
    await tester.tap(find.text('撤销'));
    await _settle(tester);
    expect(find.text('账单C'), findsOneWidget);
    // 账单列表重新可见，页面不是 AddBillPage。
    expect(find.byType(AddBillPage), findsNothing);
  });

  testWidgets('主页多选：改成不计入收支、设主从、合并，都能撤销', (tester) async {
    late int billA;
    late int billB;
    late int billC;
    final h = await _pumpApp(tester, prepare: (db) async {
      billA = await _createBill(db, merchant: '账单A', cents: 1000);
      billB = await _createBill(db, merchant: '账单B', cents: 2000);
      billC = await _createBill(db, merchant: '账单C', cents: 3000);
    });
    Future<Bill?> row(int id) async {
      final rows = await (h.db.select(h.db.bills)..where((b) => b.id.equals(id) & b.deletedAt.isNull())).get();
      return rows.firstOrNull;
    }

    Future<void> select(List<String> names) async {
      await tester.longPress(find.text(names.first));
      await tester.pumpAndSettle();
      for (final name in names.skip(1)) {
        await tester.tap(find.text(name));
        await tester.pumpAndSettle();
      }
    }

    Future<void> tapKey(String key) async {
      await tester.tap(find.byKey(ValueKey(key)));
      await tester.pumpAndSettle();
      await _settle(tester);
    }

    Future<void> undo() async {
      await tester.tap(find.text('撤销'));
      await tester.pumpAndSettle();
      await _settle(tester);
    }

    // 不计入收支：卡片上有标记，再点「撤销」改回来。
    await select(['账单A', '账单B']);
    await tapKey('batch-action-counting');
    await tapKey('batch-counting-off');
    expect(find.text('2 笔改成不计入收支了'), findsOneWidget);
    expect(((await row(billA))!.excluded, (await row(billB))!.excluded, (await row(billC))!.excluded), (true, true, false));
    expect(find.byKey(ValueKey('bill-card-excluded-$billA')), findsOneWidget);
    expect(find.textContaining('已选'), findsNothing, reason: '做完退出多选');
    await undo();
    expect((await row(billA))!.excluded, isFalse);
    expect(find.byKey(ValueKey('bill-card-excluded-$billA')), findsNothing);

    // 设主从：从选中的里面挑一笔当主账单。
    await select(['账单A', '账单B', '账单C']);
    await tapKey('batch-action-link');
    await tapKey('batch-link-main-$billC');
    final mainUuid = (await row(billC))!.uuid;
    expect(((await row(billA))!.mainUuid, (await row(billB))!.mainUuid, (await row(billC))!.mainUuid), (mainUuid, mainUuid, null));
    expect(find.byKey(ValueKey('bill-card-main-$billC')), findsOneWidget);
    expect(find.byKey(ValueKey('bill-card-sub-$billA')), findsOneWidget);
    await undo();
    expect((await row(billA))!.mainUuid, isNull);
    expect(find.byKey(ValueKey('bill-card-main-$billC')), findsNothing);

    // 合并：只选一笔时不让合；两笔相加合成一笔，另一笔不见了；撤销后都回来。
    await select(['账单A']);
    await tapKey('batch-action-merge');
    expect(find.text('至少选两笔才能合并'), findsOneWidget);
    await tester.tap(find.text('账单B'));
    await tester.pumpAndSettle();
    await tapKey('batch-action-merge');
    expect(find.text('¥30.00'), findsWidgets);
    await tapKey('batch-merge-3000');
    expect(find.textContaining('合成了一笔'), findsOneWidget);
    expect(await row(billA), isNull);
    expect((await row(billB))!.amount, 3000);
    expect(find.text('账单A'), findsNothing);
    await undo();
    expect(((await row(billA))!.amount, (await row(billB))!.amount), (1000, 2000));
    expect(find.text('账单A'), findsOneWidget);
  });
}
