// 使用虚构样本核对最终模型输入，不连接模型。
import 'package:chengtuan_ledger/ai/brain/privacy_mask.dart';
import 'package:chengtuan_ledger/ai/brain/user_prompts.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('分行数字只略去个人号，保留同一行相邻价格、时间和原图行号', () {
    final prompt = buildRecognizePrompt({}, [
      '社保卡号：\n\nA1234　9876, 123.50\n会员编号：1234  5678 12:30\n实付 ￥9.90',
      '用户编号\n8812\t3456 1,234.56\n商品编号\nA123456',
    ]);
    expect(prompt, contains('0:1| 社保卡号：\n0:3| 〔已略〕, 123.50'));
    expect(prompt, contains('0:4| 会员编号：〔已略〕 12:30\n0:5| 实付 ￥9.90'));
    expect(prompt, contains('1:2| 〔已略〕 1,234.56\n1:3| 商品编号\n1:4| A123456'));
  });

  test('同一人分行抬头与转账复用代号，保留商户及下一张图的内容', () {
    final mask = PrivacyMask();
    final prompt = buildRecognizePrompt({}, [
      '发票抬头：\n王小橙\n向　王小橙　转账 12.00\n发票抬头\n示例餐饮有限公司\n微信号',
      'A123456\n发票抬头\n实付 9.90',
    ], privacy: mask);
    expect(prompt, contains('0:2| 〔人名1〕\n0:3| 向　〔人名1〕　转账 12.00'));
    expect(prompt, contains('0:5| 示例餐饮有限公司'));
    expect(prompt, contains('1:1| A123456\n1:2| 发票抬头\n1:3| 实付 9.90'));
    expect(mask.restore('〔人名1〕'), '王小橙');
  });

  const cases = [
    ('微信号：tuan_demo', 'tuan_demo'),
    ('微信号\ntuan_demo', 'tuan_demo'),
    ('护照号\nE7654321', 'E7654321'),
    ('发票抬头\n王小橙', '王小橙'),
    ('社保卡号：A1234 9876', '9876'),
    ('会员号：1234 5678', '1234 5678'),
    ('向　王小橙　转账', '王小橙'),
    ('向王小橙转账', '王小橙'),
  ];
  for (final (sample, secret) in cases) {
    test('最终 OCR 提示词遮挡 ${sample.replaceAll("\n", " / ")}', () {
      final prompt = buildRecognizePrompt({}, ['$sample\n实付 9.90']);
      final last = sample.split('\n').length + 1;
      expect(prompt, contains('0:$last| 实付 9.90'));
      expect(prompt.contains(secret), isFalse, reason: '敏感样本仍出现在模型输入中');
    });
  }
  for (final line in ['商品编号：A123456', '会员编号 12345.00', '向商家转账 35.00']) {
    test('保留商品和支付信息 $line', () {
      final prompt = buildRecognizePrompt({}, [line]);
      expect(prompt.contains('0:1| $line'), isTrue);
    });
  }
}
