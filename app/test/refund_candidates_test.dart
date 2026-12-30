import 'package:chengtuan_ledger/data/database/app_database.dart';
import 'package:chengtuan_ledger/data/database/tables.dart';
import 'package:chengtuan_ledger/data/repositories/models.dart';
import 'package:chengtuan_ledger/ai/refund_candidates.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  var id = 0;
  BillListItem bill(String title, int cents, DateTime at, {BillType type = BillType.expense, int refunded = 0}) {
    id++;
    return BillListItem(
      bill: Bill(
        id: id, uuid: 'b$id', ledgerId: 1, type: type, amount: cents, occurredAt: at, title: title,
        note: '', merchant: '', account: '', reimburseStatus: ReimburseStatus.none, reimbursedAmount: 0,
        reimburseNote: '', originalAmount: 0, discountAmount: 0, excluded: false, createdAt: at, updatedAt: at, rev: 1, deviceId: '',
      ),
      category: null, member: null, tags: const [], attachments: const [],
      refundedCents: refunded, netAmountCents: cents - refunded,
    );
  }

  test('退款选原账单：金额一样、名字对得上的排前面，退不下的和日期更晚的不列', () {
    final d = DateTime(2026, 12, 20, 12);
    DateTime ago(int n) => d.subtract(Duration(days: n));
    final items = [
      bill('退款之后才买的', 12900, d.add(const Duration(days: 2))),
      bill('午饭', 12900, ago(1)),
      bill('打车', 13000, ago(2)),
      bill('运动鞋 42 码', 12900, ago(3)),
      bill('运动鞋清洗', 20000, ago(4)),
      bill('工资', 900000, ago(5), type: BillType.income),
      bill('奶茶', 1800, ago(6)),
      bill('运动鞋（旧）', 12900, ago(7), refunded: 12900),
    ];
    final r = rankRefundTargets(items, amountCents: 12900, names: ['运动鞋退款', '淘宝'], at: d);
    expect([for (final i in r.likely) i.bill.title], ['运动鞋 42 码', '运动鞋清洗', '午饭']);
    expect([for (final i in r.others) i.bill.title], ['打车']);
  });

  test('可能的太多时只留前五个，剩下的按日期排回去', () {
    final d = DateTime(2026, 12, 20);
    final items = [for (var i = 0; i < 8; i++) bill(i.isEven ? '咖啡豆' : '别的', 5000, d.subtract(Duration(days: i)))];
    final r = rankRefundTargets(items, amountCents: 5000, names: ['咖啡豆'], at: d);
    expect(r.likely.length, 5);
    expect(r.likely.take(4).every((i) => i.bill.title == '咖啡豆'), isTrue);
    expect(r.others.length, 3);
    for (var i = 1; i < r.others.length; i++) {
      expect(r.others[i].bill.occurredAt.isBefore(r.others[i - 1].bill.occurredAt), isTrue);
    }
  });
}
