// 账单合并：几笔合成一笔，图片、退款、标签并过去，被合并的进回收站，能整体撤销。
import 'package:chengtuan_ledger/data/database/app_database.dart';
import 'package:chengtuan_ledger/data/database/tables.dart';
import 'package:chengtuan_ledger/data/repositories/attachment_repository.dart';
import 'package:chengtuan_ledger/data/repositories/bill_merge.dart';
import 'package:chengtuan_ledger/data/repositories/bill_repository.dart';
import 'package:chengtuan_ledger/data/repositories/event_repository.dart';
import 'package:chengtuan_ledger/data/repositories/ledger_repository.dart';
import 'package:chengtuan_ledger/data/repositories/models.dart';
import 'package:chengtuan_ledger/data/repositories/refund_repository.dart';
import 'package:chengtuan_ledger/data/repositories/tag_repository.dart';
import 'package:chengtuan_ledger/data/seed/seed_data.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late AppDatabase db;
  late BillRepository bills;
  late BillMerger merger;
  late int ledgerId;
  final day = DateTime(2026, 12, 18, 12);

  setUp(() async {
    db = AppDatabase(NativeDatabase.memory(), deviceId: 'dev-a');
    await seedIfNeeded(db, now: DateTime(2026, 12, 1));
    ledgerId = (await LedgerRepository(db).getDefaultLedger()).id;
    bills = BillRepository(db);
    merger = BillMerger(db);
  });
  tearDown(() => db.close());

  var minute = 0;
  Future<int> add(
    int cents, {
    String title = '',
    BillType type = BillType.expense,
    String note = '',
    List<int> tags = const [],
    bool excluded = false,
  }) => bills.createBill(
    ledgerId: ledgerId, type: type, amountCents: cents, occurredAt: day.add(Duration(minutes: minute++)),
    title: title, note: note, tagIds: tags, excluded: excluded,
  );
  Future<int> image(int billId, String name) => AttachmentRepository(db).addAttachment(
    ownerType: AttachmentOwnerType.bill, ownerId: billId, sha256: name.padRight(64, '0'),
    originalPath: 'media/originals/$name.jpg', thumbPath: 'media/thumbs/$name.jpg', kind: 'bill',
  );
  Future<List<BillListItem>> month() => bills.getBillList(start: DateTime(2026, 12), end: DateTime(2027, 1));
  Future<BillListItem> item(int id) async => (await month()).singleWhere((it) => it.bill.id == id);
  Future<List<Tag>> makeTags() async {
    for (final name in ['家具', '大件']) {
      await TagRepository(db).createTag(ledgerId: ledgerId, name: name);
    }
    return TagRepository(db).getTags();
  }

  Matcher refuses(String part) => throwsA(isA<BillMergeError>().having((e) => e.message, 'message', contains(part)));

  test('几笔相加合成一笔：图片、退款、标签、备注都并过去，其余几笔进回收站，收支合计不变', () async {
    final tags = await makeTags();
    final deposit = await add(10000, title: '沙发定金', note: '淘宝', tags: [tags[0].id]);
    final balance = await add(40000, title: '沙发尾款', note: '淘宝\n送货上门', tags: [tags[0].id, tags[1].id]);
    final fee = await add(5000, note: '安装费');
    await image(deposit, 'a');
    final b1 = await image(balance, 'b');
    final b2 = await image(balance, 'c');
    final refund = await RefundRepository(db).addRefund(billId: fee, amountCents: 1000, occurredAt: day);
    final before = summarizeBillItems(await month());

    final merged = await merger.merge([deposit, balance, fee]);
    // 留金额最大的那一笔。
    expect((merged.keptId, merged.mergedCount), (balance, 3));
    final left = await month();
    expect([for (final it in left) it.bill.id], [balance]);
    final kept = left.single;
    expect((kept.bill.amount, kept.refundedCents, kept.netAmountCents), (55000, 1000, 54000));
    expect(kept.bill.title, '沙发尾款');
    expect(kept.bill.note, '淘宝\n送货上门\n安装费\n合并了 3 笔：沙发尾款 ¥400.00、沙发定金 ¥100.00、支出 ¥50.00');
    expect({for (final t in kept.tags) t.id}, {tags[0].id, tags[1].id});
    // 自己的图在前，并过来的接在后面。
    expect([for (final a in kept.attachments) a.id].take(2), [b1, b2]);
    expect(kept.attachments, hasLength(3));
    expect((await RefundRepository(db).getRefunds(balance)).single.id, refund);
    final after = summarizeBillItems(left);
    expect((after.expenseNetCents, after.refundedCents), (before.expenseNetCents, before.refundedCents));
  });

  test('记重了的两笔：只留一份的金额', () async {
    final a = await add(2500, title: '午饭');
    final b = await add(2500, title: '午饭');
    expect(BillMerger.amountChoices([(await bills.getBill(a))!, (await bills.getBill(b))!]), [5000, 2500]);
    await merger.merge([a, b], amountCents: 2500);
    expect(summarizeBillItems(await month()).expenseNetCents, 2500);
  });

  test('合不了的情况都说清原因，什么都不改', () async {
    final lunch = await add(2500, title: '午饭');
    final salary = await add(800000, type: BillType.income);
    final transfer = await add(1000, type: BillType.transfer);
    final lent = await add(3000, excluded: true);
    final claimed = await add(4000);
    await bills.updateReimbursement(billId: claimed, status: ReimburseStatus.pending);
    final refunded = await add(2500);
    await RefundRepository(db).addRefund(billId: refunded, amountCents: 2000, occurredAt: day);
    final twin = await add(2500);
    await RefundRepository(db).addRefund(billId: twin, amountCents: 2000, occurredAt: day);

    await expectLater(merger.merge([lunch]), refuses('至少选两笔'));
    await expectLater(merger.merge([lunch, salary]), refuses('支出和收入'));
    await expectLater(merger.merge([lunch, transfer]), refuses('转账'));
    await expectLater(merger.merge([lunch, lent]), refuses('有的计入收支'));
    await expectLater(merger.merge([lunch, claimed]), refuses('报销情况不一样'));
    await expectLater(merger.merge([lunch, claimed], amountCents: 123), refuses('报销情况不一样'));
    await expectLater(merger.merge([lunch, twin], amountCents: 999), refuses('只能是几笔相加'));
    // 两笔各退过 20，只留一份 25 的金额就退超了。
    await expectLater(merger.merge([refunded, twin], amountCents: 2500), refuses('比合并后的 ¥25.00 多'));
    await expectLater(merger.merge([lunch, 99999]), refuses('不在了'));
    expect(await month(), hasLength(7));
    expect((await bills.getBill(lunch))!.rev, 1);
  });

  test('主账单被合并：留带着从账单的那笔；另一笔带的从账单也改挂过来', () async {
    final trip = await add(1000, title: '门票');
    final taxi = await add(3000, title: '打车');
    final hotel = await add(90000, title: '酒店');
    final breakfast = await add(2000, title: '早饭');
    await bills.linkSubBills(trip, [taxi]);
    await bills.linkSubBills(hotel, [breakfast]);

    // 酒店金额最大，也带着从账单；门票也带着：都算主账单，留金额大的。
    final merged = await merger.merge([trip, hotel]);
    expect(merged.keptId, hotel);
    final main = await item(hotel);
    expect((main.bill.amount, main.subCount), (91000, 2));
    expect((await item(taxi)).main!.id, hotel);

    // 要留下的挂在别人下面、被合并的又带着从账单：两头顾不上，不合。
    final other = await add(500, title: '水');
    final lead = await add(100, title: '小主账单');
    final tail = await add(50, title: '它的从账单');
    await bills.unlinkSubBills([taxi]);
    await bills.linkSubBills(hotel, [other]);
    await bills.linkSubBills(lead, [tail]);
    final pair = [(await bills.getBill(other))!, (await bills.getBill(taxi))!];
    expect(BillMerger.check(pair, amountCents: 3500, leading: const {}).id, taxi, reason: '相加时留金额大的');
    // 「水」挂在酒店下面，和带着从账单的「小主账单」合：留小主账单，水的关联跟着没了，不报错。
    final again = await merger.merge([other, lead]);
    expect(again.keptId, lead);
    expect((await item(lead)).subCount, 1);
    expect((await item(lead)).main, isNull);
  });

  test('被合并的账单在一件事里：留下的那笔顶进去，那件事的合计不变', () async {
    final a = await add(3000, title: '门票');
    final b = await add(9000, title: '午饭');
    final events = EventRepository(db);
    final event = await events.createEvent(ledgerId: ledgerId, name: '周六动物园');
    await events.attach(event, billUuids: [(await bills.getBill(a))!.uuid]);
    expect((await events.getEvent(event))!.spentCents, 3000);

    final merged = await merger.merge([a, b]);
    expect(merged.keptId, b);
    final detail = (await events.getEvent(event))!;
    expect([for (final it in detail.bills) it.bill.id], [b]);
    expect(detail.spentCents, 12000);

    expect(await merger.undo(merged), isTrue);
    final back = (await events.getEvent(event))!;
    expect([for (final it in back.bills) it.bill.id], [a]);
    expect(back.spentCents, 3000);
  });

  test('撤销：金额、图片、退款、标签、主从关联都回到原样；合并后又改过就不撤', () async {
    final tags = await makeTags();
    final a = await add(10000, title: '定金', note: '甲', tags: [tags[0].id]);
    final b = await add(40000, title: '尾款', note: '乙', tags: [tags[1].id]);
    final sub = await add(500, title: '运费');
    await bills.linkSubBills(a, [sub]);
    final ia = await image(a, 'a');
    final ib = await image(b, 'b');
    final refund = await RefundRepository(db).addRefund(billId: b, amountCents: 1000, occurredAt: day);
    Future<Object> snapshot() async => [
      for (final it in await month())
        '${it.bill.id} ${it.bill.amount} ${it.bill.title} ${it.bill.note} ${it.bill.mainUuid} ${it.refundedCents} '
            '${[for (final t in it.tags) t.id]..sort()} ${[for (final x in it.attachments) (x.id, x.sortKey)]} ${it.subCount}',
    ];
    final before = await snapshot();

    final merged = await merger.merge([a, b]);
    // 带着从账单的「定金」留下，尾款的图和退款并过来。
    expect(merged.keptId, a);
    final kept = await item(a);
    expect((kept.bill.amount, kept.refundedCents, kept.subCount), (50000, 1000, 1));
    expect([for (final x in kept.attachments) x.id], [ia, ib]);

    expect(await merger.undo(merged), isTrue);
    expect(await snapshot(), before);
    expect((await RefundRepository(db).getRefunds(b)).single.id, refund);
    // 撤过一次的不能再撤一遍。
    expect(await merger.undo(merged), isFalse);

    final again = await merger.merge([a, b]);
    await bills.setExcluded([a], true);
    expect(await merger.undo(again), isFalse, reason: '合并后又改过，撤销会把后来的修改盖掉');
    expect(await month(), hasLength(2));
  });
}
