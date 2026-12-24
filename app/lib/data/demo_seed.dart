import 'package:flutter/services.dart' show rootBundle;

import 'accounts/account_defaults.dart';
import 'database/app_database.dart';
import 'database/tables.dart';
import 'demo_cleanup.dart';
import 'media/media_store.dart';
import 'repositories/account_repository.dart';
import 'repositories/attachment_repository.dart';
import 'repositories/bill_repository.dart';
import 'repositories/category_repository.dart';
import 'repositories/ledger_repository.dart';
import 'repositories/member_repository.dart';
import 'repositories/refund_repository.dart';
import 'repositories/tag_repository.dart';

class DemoSeedResult {
  const DemoSeedResult({required this.firstBillId, required this.billCount});

  final int firstBillId;
  final int billCount;
}

/// 写入一批用于开发/截图/性能验证的演示数据（真实图片文件通过 MediaStore 落盘）。
/// 仅用于调试与测试，不会在用户首次启动时自动调用。
Future<DemoSeedResult> seedDemoData(
  AppDatabase db, {
  required MediaStore mediaStore,
  int extraBills = 0,
  int attachmentsPerExtraBill = 5,
  DateTime? now,
}) async {
  final ts = now ?? DateTime.now();
  final ledger = await LedgerRepository(db).getDefaultLedger();
  final members = await MemberRepository(db).getMembers();
  final me = members.firstWhere((m) => m.name == '我', orElse: () => members[0]);
  final her = members.firstWhere((m) => m.name == '她', orElse: () => members.last);

  var accounts = await AccountRepository(db).getAccounts();
  if (accounts.isEmpty) {
    await backfillAccounts(db, now: ts);
    accounts = await AccountRepository(db).getAccounts();
  }
  Account accountFor(String name) => accounts.firstWhere(
        (a) => a.name == name,
        orElse: () => accounts.first,
      );

  final categories = await CategoryRepository(db).getCategories();
  Category cat(String name) => categories.firstWhere(
        (c) => c.name == name,
        orElse: () => categories.firstWhere((c) => c.parentId == null),
      );

  // 把 assets/demo 下的 8 张示例图导入 MediaStore，得到真实文件与 sha。
  final demoMedia = <StoredMedia>[];
  for (var i = 1; i <= 8; i++) {
    final data = await rootBundle.load('assets/demo/demo_$i.png');
    final bytes = data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes);
    demoMedia.add(await mediaStore.importBytes(bytes, extension: '.png'));
  }

  final billRepo = BillRepository(db);
  final createdBillIds = <int>[];
  final attachRepo = AttachmentRepository(db);
  final refundRepo = RefundRepository(db);
  final tagRepo = TagRepository(db);

  Future<int> tagId(String name, int slot) async {
    final existing = await tagRepo.getTags();
    for (final t in existing) {
      if (t.name == name) return t.id;
    }
    return tagRepo.createTag(ledgerId: ledger.id, name: name, colorSlot: slot);
  }

  final tagAfternoon = await tagId('下午茶', 1);
  final tagCravings = await tagId('嘴馋', 3);
  final tagWorkday = await tagId('工作日', 2);
  final tagLunch = await tagId('午餐', 0);
  final tagWinter = await tagId('冬装', 1);

  var todayOrder = 0;
  DateTime todayAt(int hour, int minute) {
    final target = DateTime(ts.year, ts.month, ts.day, hour, minute);
    if (!target.isAfter(ts)) return target;
    // 凌晨运行演示数据时，固定时刻可能落在未来；回退到当前时刻前几秒，
    // 保持演示账单先后顺序，也避免新记的账被“未来时间”的演示账单压到列表下方。
    final order = todayOrder++;
    final dayStart = DateTime(ts.year, ts.month, ts.day);
    final elapsed = ts.difference(dayStart).inSeconds;
    final back = order * 2 + 2;
    if (elapsed > back + 1) return ts.subtract(Duration(seconds: back));
    return dayStart;
  }
  DateTime dayBefore(int days, int hour, int minute) {
    final day = ts.day - days < 1 ? 1 : ts.day - days;
    return DateTime(ts.year, ts.month, day, hour, minute);
  }

  Future<void> addImages(
    AttachmentOwnerType ownerType,
    int ownerId,
    List<int> mediaIndexes,
    String kind,
  ) async {
    final items = <NewAttachment>[];
    for (final idx in mediaIndexes) {
      final m = demoMedia[idx % demoMedia.length];
      items.add(
        NewAttachment(
          sha256: m.sha256,
          originalPath: m.originalPath,
          thumbPath: m.thumbPath,
          width: m.width,
          height: m.height,
          kind: kind,
        ),
      );
    }
    await attachRepo.addAttachments(
      ownerType: ownerType,
      ownerId: ownerId,
      items: items,
    );
  }

  // 1) 喜茶：5 张图 + 两次部分退款（净额 13.00）。
  final teaBillId = await billRepo.createBill(
    ledgerId: ledger.id,
    type: BillType.expense,
    amountCents: 1800,
    categoryId: cat('奶茶').id,
    account: accountFor('微信支付').name,
    accountId: accountFor('微信支付').id,
    occurredAt: todayAt(14, 20),
    note: '下午茶，和老公一起',
    merchant: '喜茶 · 多肉葡萄',
    memberId: her.id,
    tagIds: [tagAfternoon, tagCravings],
  );
  createdBillIds.add(teaBillId);
  await addImages(AttachmentOwnerType.bill, teaBillId, [0, 1, 2, 3, 4], 'bill');
  final refund1 = await refundRepo.addRefund(
    billId: teaBillId,
    amountCents: 200,
    occurredAt: todayAt(15, 2),
    reason: '少料 · 去冰没去',
  );
  await addImages(AttachmentOwnerType.refund, refund1, [0], 'refund');
  final refund2 = await refundRepo.addRefund(
    billId: teaBillId,
    amountCents: 300,
    occurredAt: todayAt(16, 30),
    reason: '第二杯半价差价',
  );
  await addImages(AttachmentOwnerType.refund, refund2, [3], 'refund');

  // 2) 食堂午餐：4 张图。
  final lunchBillId = await billRepo.createBill(
    ledgerId: ledger.id,
    type: BillType.expense,
    amountCents: 2200,
    categoryId: cat('正餐').id,
    account: accountFor('微信支付').name,
    accountId: accountFor('微信支付').id,
    occurredAt: todayAt(12, 5),
    note: '工作日午餐',
    merchant: '食堂 · 番茄牛腩饭',
    memberId: me.id,
    tagIds: [tagWorkday, tagLunch],
  );
  createdBillIds.add(lunchBillId);
  await addImages(AttachmentOwnerType.bill, lunchBillId, [5, 0, 6, 3], 'bill');

  // 3) 公交：无图。
  final busBillId = await billRepo.createBill(
    ledgerId: ledger.id,
    type: BillType.expense,
    amountCents: 200,
    categoryId: cat('交通').id,
    account: accountFor('支付宝').name,
    accountId: accountFor('支付宝').id,
    occurredAt: todayAt(8, 10),
    note: '通勤',
    merchant: '公交 · 通勤',
    memberId: me.id,
  );
  createdBillIds.add(busBillId);

  // 4) 昨天：毛绒外套（3 张图）。
  final coatBillId = await billRepo.createBill(
    ledgerId: ledger.id,
    type: BillType.expense,
    amountCents: 12900,
    categoryId: cat('衣服').id,
    account: accountFor('支付宝').name,
    accountId: accountFor('支付宝').id,
    occurredAt: dayBefore(1, 20, 11),
    note: '淘宝冬装',
    merchant: '毛绒外套',
    memberId: her.id,
    tagIds: [tagWinter],
  );
  createdBillIds.add(coatBillId);
  await addImages(AttachmentOwnerType.bill, coatBillId, [4, 6, 2], 'bill');

  // 5) 三天前：超市采购（4 张图）。
  final marketBillId = await billRepo.createBill(
    ledgerId: ledger.id,
    type: BillType.expense,
    amountCents: 15650,
    categoryId: cat('日用').id,
    account: accountFor('微信支付').name,
    accountId: accountFor('微信支付').id,
    occurredAt: dayBefore(3, 18, 40),
    note: '周末囤货',
    merchant: '超市采购',
    memberId: her.id,
  );
  createdBillIds.add(marketBillId);
  await addImages(AttachmentOwnerType.bill, marketBillId, [6, 0, 6, 7], 'bill');

  // 6) 本月工资（收入，无图）。
  final salaryBillId = await billRepo.createBill(
    ledgerId: ledger.id,
    type: BillType.income,
    amountCents: 800000,
    categoryId: cat('工资').id,
    account: accountFor('银行卡').name,
    accountId: accountFor('银行卡').id,
    occurredAt: dayBefore(8, 9, 0),
    note: '12月工资',
    merchant: '工资',
    memberId: me.id,
  );
  createdBillIds.add(salaryBillId);

  // 额外演示账单（性能测试用）：默认不带，调试里可一键生成 100 条 × 5 图。
  final extraCategoryNames = ['正餐', '奶茶', '零食', '交通', '日用', '娱乐', '水果', '咖啡'];
  for (var i = 0; i < extraBills; i++) {
    final extraAccount = accounts[i % accounts.length];
    final day = (ts.day - 1 - (i % 16));
    final occurred = DateTime(
      ts.year,
      ts.month,
      day < 1 ? 1 : day,
      9 + (i % 12),
      (i * 7) % 60,
    );
    final amount = 800 + (i * 137) % 4200;
    final billId = await billRepo.createBill(
      ledgerId: ledger.id,
      type: BillType.expense,
      amountCents: amount,
      categoryId: cat(extraCategoryNames[i % extraCategoryNames.length]).id,
      account: extraAccount.name,
      accountId: extraAccount.id,
      occurredAt: occurred,
      note: '演示账单 #${i + 1}',
      merchant: '演示商户 #${i + 1}',
      memberId: i.isEven ? me.id : her.id,
    );
    createdBillIds.add(billId);
    if (attachmentsPerExtraBill > 0) {
      final idx = <int>[
        for (var j = 0; j < attachmentsPerExtraBill; j++) (i + j) % demoMedia.length,
      ];
      await addImages(AttachmentOwnerType.bill, billId, idx, 'bill');
    }
  }

  // 登记本次演示账单的 uuid，供“清空演示数据”精确识别（不改数据库结构）。
  final seededRows = await (db.select(db.bills)
        ..where((b) => b.id.isIn(createdBillIds)))
      .get();
  await DemoDataRegistry.rememberBillUuidsFromPrefs(
    seededRows.map((b) => b.uuid),
    localId: db.localId,
  );

  return DemoSeedResult(
    firstBillId: teaBillId,
    billCount: 6 + extraBills,
  );
}
