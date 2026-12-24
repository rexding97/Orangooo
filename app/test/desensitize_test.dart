import 'package:flutter_test/flutter_test.dart';
import 'package:chengtuan_ledger/ai/desensitize.dart';

void main() {
  test('身份证保留后 4 位', () {
    final out = desensitizeText('身份证 11010119900101123X 已核验');
    expect(out, isNot(contains('11010119900101')));
    expect(out, contains('********'));
    expect(out, contains('123X'));
  });

  test('手机号打码为 138****1234，不误伤卡号', () {
    for (final input in ['联系电话 13812341234 请查收', '电话:+8613812341234', '电话 86 13812341234']) {
      final out = desensitizeText(input);
      expect(out, contains('138****1234'), reason: input);
      expect(out, isNot(contains('13812341234')), reason: input);
    }
    final card = desensitizeText('卡号 6222021234567890123');
    expect(card, isNot(contains('****1234')));
    expect(card, contains('0123'));
  });

  test('银行卡与长数字保留后 4 位，11 位以下不动', () {
    final out = desensitizeText('银行卡 6222 0212 3456 7890 123');
    expect(out, isNot(contains('6222')));
    expect(out, isNot(contains('7890')));
    expect(out, contains('*'));
    final order = desensitizeText('交易单号 4200001234202412181234567890');
    expect(order, isNot(contains('420000123')));
    expect(order, contains('7890'));
    expect(desensitizeText('金额 12345678901'), '金额 12345678901');
  });

  test('带字母的长订单号保留后 4 位，普通英文不动', () {
    final out = desensitizeText('订单号 A202612181234567890 已发货');
    expect(out, isNot(contains('A20261218')));
    expect(out, contains('7890'));
    expect(desensitizeText('merchant: Supermarket'), 'merchant: Supermarket');
  });

  test('地址保留到区县/街道/道路名', () {
    final out = desensitizeText('收货地址：浙江省杭州市西湖区文三路478号院 3 幢 2 单元 501 室，电话 13812341234');
    expect(out, contains('浙江省杭州市西湖区'));
    expect(out, isNot(contains('文三路')));
    expect(out, isNot(contains('478')));
    expect(out, isNot(contains('501')));
    expect(out, contains('***'));
    expect(out, contains('138****1234'));
    final street = desensitizeText('地址 望京街道阜通东大街6号');
    expect(street, contains('望京街道'));
    expect(street, isNot(contains('6号')));
    final road = desensitizeText('送到文三路478号');
    expect(road, contains('文三路'));
    expect(road, isNot(contains('478号')));
  });

  test('普通商户/人名/金额/时间不变', () {
    const input = '商户：喜茶 多肉葡萄 备注：给小王带一杯，金额 23.50 元，时间 2026-12-18 19:42:00';
    expect(desensitizeText(input), input);
  });

  test('JSON 只脱敏自由文本字段，不动 uuid 与金额', () {
    const uuid = '3f2a9c1e-7b4d-4e8a-9c1f-1234567890ab';
    final out = desensitizeJsonMap({
      'action': 'query_bills',
      'summary': '找到 1 笔，电话 13812341234',
      'data': {
        'bills': [
          {
            'uuid': uuid,
            'amount_cents': 123456789012,
            'note': '送到文三路478号',
            'merchant': '喜茶',
            'title': '订单 A202612181234567890',
          },
        ],
      },
    });
    expect(out['summary'], contains('138****1234'));
    final bill = ((out['data'] as Map)['bills'] as List).single as Map;
    expect(bill['uuid'], uuid);
    expect(bill['amount_cents'], 123456789012);
    expect(bill['note'], isNot(contains('478号')));
    expect(bill['merchant'], '喜茶');
    expect(bill['title'], isNot(contains('A20261218')));
  });
}
