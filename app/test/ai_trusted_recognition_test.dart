import 'dart:convert';

import 'package:chengtuan_ledger/ai/ai_import_models.dart';
import 'package:chengtuan_ledger/ai/ai_private_words.dart';
import 'package:chengtuan_ledger/ai/brain/ai_brain.dart';
import 'package:chengtuan_ledger/ai/brain/ai_model.dart';
import 'package:chengtuan_ledger/ai/brain/amount_check.dart';
import 'package:flutter_test/flutter_test.dart';

/// 记下收到的内容，照给定的草稿回答。
class _Model implements AiModel {
  _Model(this.answer);
  final Object answer;
  String system = '', user = '';

  @override
  String get name => 'fake';
  @override
  void close() {}
  @override
  Future<String> complete(String systemPrompt, String userPrompt) async {
    system = systemPrompt;
    user = userPrompt;
    return jsonEncode(answer);
  }
}

Map<String, dynamic> _draft(int cents, {List<String>? lines, Map<String, dynamic> more = const {}}) => {
  'type': 'expense',
  'amount_cents': cents,
  'amount_lines': ?lines,
  'image_indexes': [0],
  ...more,
};

Future<AiRecognizeResponse> _run(
  List<Map<String, dynamic>> drafts,
  List<String> texts, {
  Map<String, dynamic> context = const {'mode': 'auto'},
}) => recognizeTexts(_Model({'drafts': drafts}), context: context, texts: texts);

/// 从拼提示词到出草稿整条走一遍。例子都是编的。
void main() {
  test('人名、遮挡词不出手机，草稿里是原文', () async {
    final model = _Model({
      'drafts': [
        _draft(3500, lines: ['0:3'], more: {
          'member': '〔成员1〕',
          'merchant': '示例出行',
          'note': '〔成员1〕 从〔地点1〕到〔隐私1〕',
        }),
      ],
    });
    const text = '示例出行 乘客小明\n起点 金色家园南门\n实付 ¥35.00\n终点 翡翠城';
    final r = await recognizeTexts(
      model,
      context: const {
        'mode': 'auto',
        'me': '小明',
        'members': ['小明'],
        'private_words': ['翡翠城'],
      },
      texts: const [text],
    );
    for (final secret in ['小明', '金色家园', '翡翠城', 'private_words']) {
      expect(model.user, isNot(contains(secret)));
    }
    expect(model.user, contains('0:3| 实付 ¥35.00'));
    expect(model.system, contains('【代号】'));
    // 只给看截图文字，和发出去的逐行一致。
    final shown = r.sent.single.split('\n');
    expect(shown, hasLength(4));
    for (final (i, line) in shown.indexed) {
      expect(model.user, contains('0:${i + 1}| $line\n'));
    }
    final d = r.drafts.single;
    expect(d.member, '小明');
    expect(d.note, '小明 从金色家园南门到翡翠城');
    expect(d.amountCheck!.level, AmountCheckLevel.ok);
    expect(d.amountCheck!.sources, [(image: 0, line: 3)]);
  });

  test('截图里没有的金额要拦住', () async {
    final r = await _run([_draft(19900, lines: ['0:2'])], ['示例咖啡\n实付 ¥19.90']);
    expect(r.drafts.single.amountCheck!.level, AmountCheckLevel.block);
  });

  test('优惠对不上：凑平之前就发现，只提醒优惠；极简档不提醒', () async {
    final drafts = [
      _draft(2350, lines: ['0:2'], more: {'original_amount_cents': 3000, 'discount_cents': 500}),
    ];
    const texts = ['原价 ¥30.00 优惠 ¥5.00\n实付 ¥23.50'];
    final check = (await _run(drafts, texts)).drafts.single.amountCheck!;
    expect(check.level, AmountCheckLevel.warn);
    expect(check.issues.single.field, 'discount');
    final simple = await _run(drafts, texts, context: const {'mode': 'auto', 'ai': {'level': 'simple'}});
    expect(simple.drafts.single.amountCheck!.issues, isEmpty);
  });

  test('几行相加得到的总额通过，并带上算式', () async {
    final r = await _run([_draft(10000, lines: ['0:1', '0:2'])], ['支付 ¥50.00\n支付 ¥50.00']);
    final check = r.drafts.single.amountCheck!;
    expect(check.level, AmountCheckLevel.ok);
    expect(check.formula, '50.00 + 50.00 = 100.00');
  });

  test('没认出金额的笔数要报出来', () async {
    final r = await _run([_draft(0), _draft(990, lines: ['0:1'])], ['实付 ¥9.90']);
    expect(r.drafts, hasLength(1));
    expect(r.zeroAmountDrafts, 1);
  });

  test('不像账单也照常填，带上告警，不拦保存', () async {
    final r = await _run([
      _draft(6990, lines: ['0:2'], more: {'not_bill': '商品页，还没付款'}),
    ], ['团子抱枕\n¥69.90\n加入购物车']);
    final d = r.drafts.single;
    expect(d.amountCents, 6990);
    expect(d.amountCheck!.level, AmountCheckLevel.warn);
    expect(d.amountCheck!.notBill!.message, '可能不是账单：商品页，还没付款');
  });

  test('一笔金额都没有：留一条让用户自己填金额', () async {
    final r = await _run([_draft(0, more: {'not_bill': '聊天记录'}), _draft(0)], ['周末吃火锅吗']);
    expect(r.drafts.single.amountCents, 0);
    expect(r.drafts.single.amountCheck!.issues.single.code, AmountCheck.notBillCode);
    expect(r.zeroAmountDrafts, 1);
  });

  test('AI 一笔都没给：图上只有一个金额就先填上，有几个金额不猜', () async {
    const blocked = '9:41 11.0\n微信 现在\n1个联系人发来1条消息\n橙子零食店(*橙)\n¥23.50\n2\n摇一摇，有优惠\n完成';
    final r = await _run([], [blocked]);
    expect(r.drafts.single.amountCents, 2350);
    expect(r.drafts.single.imageIndexes, [0]);
    expect(r.drafts.single.amountCheck!.notBill, isNotNull);
    expect((await _run([], ['抱枕 ¥69.90\n杯子 ¥19.90'])).drafts, isEmpty);
    expect((await _run([], ['周末吃火锅吗'])).drafts, isEmpty);
  });

  test('自己退款的那笔合并后仍带核对结果', () async {
    final r = await _run([
      _draft(5000, lines: ['0:9']),
      {'type': 'refund', 'amount_cents': 1000, 'refund_of': 0, 'image_indexes': [0]},
    ], ['实付 ¥60.00\n退款 ¥10.00']);
    expect(foldSameOrderRefunds(r.drafts).first.amountCheck!.level, AmountCheckLevel.block);
  });

  test('遮挡词：去空白、去重、不收单个字', () async {
    expect(AiPrivateWords.clean([' 翡翠城 ', '翡翠城', '王', '']), ['翡翠城']);
  });
}
