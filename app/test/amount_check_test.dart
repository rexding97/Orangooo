import 'package:chengtuan_ledger/ai/brain/amount_check.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const order = '原价\n¥28.50\n店铺优惠 -¥5.00\n实付款 ¥23.50\n支付时间 2026-12-24 19:09:26';
  AmountCheck run(
    List<String> texts,
    int amount, {
    int original = 0,
    int discount = 0,
    List<String> at = const [],
    bool only = true,
    List<int> merged = const [],
    String doubts = '',
  }) => AmountChecker(texts).check(
    amount: amount,
    original: original,
    discount: discount,
    amountLines: parseLineRefs(at),
    onlyDraft: only,
    mergedAmounts: merged,
    doubts: doubts,
  );
  List<String> codes(AmountCheck c) => [for (final i in c.issues) i.code];

  test('依据行里有这个数就通过，并记住出处', () {
    final c = run([order], 2350, original: 2850, discount: 500, at: ['0:4']);
    expect(c.level, AmountCheckLevel.ok);
    expect(c.sources, [(image: 0, line: 4)]);
    expect(c.formula, isEmpty);
  });

  test('小数点丢了、多一位：拦住', () {
    for (final wrong in [235000, 235, 42350, 2305]) {
      final c = run([order], wrong, at: ['0:4']);
      expect(c.level, AmountCheckLevel.block, reason: '$wrong');
      expect(codes(c), contains('not_found'));
    }
  });

  test('没给行号或行号写错：在全文里找', () {
    expect(run([order], 2350).sources, [(image: 0, line: 4)]);
    expect(run([order], 2350, at: ['0:99', '7:1', '乱写']).level, AmountCheckLevel.ok);
  });

  test('日期、时间、规格里的数字不能当依据', () {
    expect(run([order], 2400).level, AmountCheckLevel.block);
    expect(run([order], 1900).level, AmountCheckLevel.block);
    expect(run(['可乐 500ml x 24\n满减 30%\n-9.90'], 50000).level, AmountCheckLevel.block);
    expect(run(['可乐 500ml x 24\n满减 30%\n-9.90'], 3000).level, AmountCheckLevel.block);
  });

  test('几张图合记：加起来相等就通过，给出算式', () {
    final c = run(['转账\n+50.00', '转账\n+50.00', '转账\n+50.00'], 15000, at: ['0:2', '1:2', '2:2']);
    expect(c.level, AmountCheckLevel.ok);
    expect(c.formula, '50.00 + 50.00 + 50.00 = 150.00');
    expect(c.sources, hasLength(3));
    expect(
      run(['转账\n+50.00', '转账\n+50.00'], 15000, at: ['0:2', '1:2']).level,
      AmountCheckLevel.block,
    );
  });

  test('没写实付，用原价减优惠算：两个数都要在', () {
    const text = '商品总价 ¥28.50\n优惠券 -¥5.00';
    final c = run([text], 2350, original: 2850, discount: 500, at: ['0:1', '0:2']);
    expect(c.level, AmountCheckLevel.ok);
    expect(c.formula, '28.50 - 5.00 = 23.50');
    expect(run([text], 2250, original: 2850, discount: 600).level, AmountCheckLevel.block);
  });

  test('取成了原价：旁边另有实付，拦住', () {
    final c = run([order], 2850, at: ['0:2']);
    expect(codes(c), ['other_paid']);
    expect(c.sources, contains((image: 0, line: 4)));
    // 一批图里有好几笔账时，别的实付可能属于别的账，不拦，只提醒。
    expect(codes(run([order], 2850, at: ['0:2'], only: false)), ['not_paid_label']);
  });

  test('实付有依据、优惠对不上：只标优惠，不拦', () {
    final c = run([order], 2350, original: 2850, discount: 300, at: ['0:4']);
    expect(c.level, AmountCheckLevel.warn);
    expect(c.issues.single.field, 'discount');
    // 只报了原价时没有可比的，不提醒。
    expect(run([order], 2350, original: 2850).issues, isEmpty);
  });

  test('AI 的疑点、合并掉的金额只提醒；AI 说没问题也不能放行', () {
    expect(run([order], 2350, doubts: '小计对不上').level, AmountCheckLevel.warn);
    expect(codes(run([order], 2350, merged: [2350, 990])), ['merged']);
    expect(run([order], 9999, doubts: '').level, AmountCheckLevel.block);
  });

  test('千分位、整数金额、元', () {
    expect(run(['实付 ¥1,280.00'], 128000).level, AmountCheckLevel.ok);
    expect(run(['实付 ¥361/3次'], 36100).level, AmountCheckLevel.ok);
    expect(run(['共 35元'], 3500).level, AmountCheckLevel.ok);
    expect(run(['¥1,280.00'], 100).level, AmountCheckLevel.block);
  });

  test('存取一遍不变', () {
    final c = run([order], 2850, at: ['0:2']);
    final back = AmountCheck.fromJson(c.toJson())!;
    expect(back.toJson(), c.toJson());
    expect(back.level, c.level);
    expect(AmountCheck.fromJson(null), isNull);
  });

  test('单件的「实付价」不当成另一处实付；标签在上一行也认得', () {
    const text = '示例外套\n实付价￥71.91价格明细\n实付款\n共减￥20.00｜¥133.16明细';
    final check = AmountChecker(const [text]).check(
      amount: 13316,
      amountLines: const [(image: 0, line: 4)],
      images: const [0],
      onlyDraft: true,
    );
    expect(check.issues, isEmpty);
  });
}
