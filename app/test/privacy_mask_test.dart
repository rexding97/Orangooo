import 'package:chengtuan_ledger/ai/brain/privacy_mask.dart';
import 'package:flutter_test/flutter_test.dart';

/// 例子都是编的。
void main() {
  String mask(String s) => PrivacyMask().text(s);

  test('绝不能动：金额、时间、商品、商户、卡尾号', () {
    for (final s in [
      '实付款 ¥23.50',
      '沙县小吃 2号店 微信支付 18.00',
      '百亿补贴专区 iPhone 16 Pro 256GB 1号店 ¥7999',
      '杭州东站 西湖区 出发 05车12A号 二等座 73.00',
      '西湖区文三路店 尾号1234 实付 ¥23.50',
      '2026-12-24 1299',
      '支付时间 20261224 123045 金额 35',
      '支付时间 20261224123045',
      '2598 100 2498 2026',
      '商品 iPhone16ProMax256GB 数量1',
      '商家电话 0571-88886666',
      '招商银行信用卡(3583)',
      '商户全称 合肥市高新区示例餐厅',
      '收款人 示例餐饮管理有限公司',
      '地铁2号线 4.00',
      'merchant: Supermarket',
      '金额 12345678901',
      '起点和终点都写进备注',
      '示例女士内裤纯棉抗菌透气 ¥39.9',
      '2026-12-18-2026-12-20 住宿 2 晚 399.00',
      '入住 2026-12-18 19:42',
    ]) {
      expect(mask(s), s);
    }
  });

  test('记账用不到的略去', () {
    const cases = {
      '交易单号 4200001234202412181234567890': '4200001234',
      '订单号 88776655': '88776655',
      '订单编号：A202612181234567890 复制': 'A2026',
      '取件码 12-3-4567': '4567',
      '身份证 11010119900101123X 已核验': '1101',
      '收货地址：浙江省杭州市西湖区文三路478号院 3 幢 2 单元 501 室，电话 13812341234': '文三路',
      '张*，86-138****5678，浙江省杭州市西湖区文三路': '西湖',
      '配送地址 示例医院北门左侧外卖柜': '示例医院',
      '丁**（先生）137*＊**1234': '丁',
      '配送骑手 王小明＞': '王小明',
      '配送骑手王小明>': '王小明',
      '王小明 137****1234': '王小明',
      '王女士您好': '王女士',
      '银行卡 6222 0212 3456 7890 123': '6222',
      '银行卡 6222021234567890123': '6222',
      '邮箱 zhangwei88@example.com': 'zhangwei',
      '车牌号 浙A12345': 'A12345',
      'KFC_PRE_PLUSWX10012708775350190000000': '100127',
    };
    for (final s in ['1234-5678-9012 实付 9.9', '订单 2026-1218-998877-1', 'AB12CD34EF56GH']) {
      expect(mask(s), contains('〔单号〕'), reason: s);
    }
    expect(mask('翡翠小区 5-2-301 实付 9.9'), '〔地点1〕 实付 9.9');
    cases.forEach((s, secret) => expect(mask(s), isNot(contains(secret)), reason: s));
    expect(mask('示例咖啡 生椰拿铁 13812345678'), '示例咖啡 生椰拿铁 〔手机号 尾号5678〕');
    // 地址折到下一行的半截也要遮，再下一行不受影响。
    expect(
      mask('张*，86-186****1234，广东省广州市南\n沙区南沙街道\n示例专区 纸巾 9.90'),
      '〔收货信息〕\n〔收货信息〕\n示例专区 纸巾 9.90',
    );
    expect(
      mask('张*，86-186****1234，广东省广州市南\n收货信息\n沙区南沙街道\n积分'),
      '〔收货信息〕\n收货信息\n〔收货信息〕\n积分',
    );
    expect(mask('张*，186****1234，广东省广州市\n区域满减 5.00'), contains('区域满减 5.00'));
    expect(mask('订单号\n88776655\n实付 9.9'), '订单号\n〔已略〕\n实付 9.9');
    expect(mask('收货地址\n翡翠城路12幢2单元301\n实付 9.9'), '收货地址\n〔收货信息〕\n实付 9.9');
  });

  test('手机号各种写法都只留尾号', () {
    for (final s in ['13812345678', '138 1234 5678', '138-1234-5678', '+8613812345678']) {
      expect(mask('为 $s 充值'), '为 〔手机号 尾号5678〕 充值', reason: s);
    }
  });

  test('人名和地点换成代号，同一个用同一个代号，回来能还原', () {
    final m = PrivacyMask();
    const s = '转账-来自山之彼岸\n收款人：王小明\n起点 金色家园南门\n终点 广州市示例路9号示例大厦\n转账-来自山之彼岸';
    final out = m.text(s);
    for (final secret in ['山之彼岸', '王小明', '金色家园', '示例路']) {
      expect(out, isNot(contains(secret)));
    }
    expect(out.split('\n').first, out.split('\n').last);
    expect(m.restore(out), s);
  });

  test('门牌数字两边有空格也遮', () {
    final m = PrivacyMask();
    const s = '浙江省杭州市滨江区示例路 12 号 3 楼 实付 9.9';
    expect(m.text(s), '〔地点1〕 实付 9.9');
    expect(m.restore(m.text(s)), s);
  });

  test('行数不变，金额保底', () {
    const s = '张*，86-138****5678，浙江省杭州市 运费 ¥5.00\n\n实付 ¥23.50\n';
    final out = mask(s);
    expect(out.split('\n'), hasLength(s.split('\n').length));
    expect(out, contains('¥5.00'));
    expect(out, isNot(contains('杭州')));
  });

  test('成员名和遮挡词到处都换；称呼不换；英文名整词匹配', () {
    final m = PrivacyMask(members: ['我', '小明', '老婆', 'Rex'], words: ['翡翠城', '翡翠城东苑', '短']);
    final out = m.names('成员列表：我、小明、老婆、Rex\n{"member":"小明","note":"Rexona 翡翠城东苑 翡翠城"}');
    expect(out, '成员列表：我、〔成员2〕、老婆、〔成员4〕\n{"member":"〔成员2〕","note":"Rexona 〔隐私2〕 〔隐私1〕"}');
  });

  test('AI 把括号写歪也能还原，对不上的不猜', () {
    final m = PrivacyMask(members: ['小明', '小红'])..names('小明 小红');
    expect(
      m.restore({
        'member': '成员1',
        'list': ['[成员2]', '【成员 1】', '（成员2）'],
        'reply': '[[〔成员1〕|s1|member=成员1]] 花了 5 元',
        'unknown': '〔成员9〕买的',
        'n': 3,
      }),
      {
        'member': '小明',
        'list': ['小红', '小明', '小红'],
        'reply': '[[小明|s1|member=小明]] 花了 5 元',
        'unknown': '买的',
        'n': 3,
      },
    );
    expect(PrivacyMask().restore('成员1'), '成员1');
  });

  test('略去的标记不会留在结果里', () {
    final m = PrivacyMask()..text('订单号 88776655');
    expect(m.restore('可乐〔已略〕'), '可乐');
    expect(m.restore('充值 〔手机号 尾号5678〕'), '充值 手机号 尾号5678');
  });
}
