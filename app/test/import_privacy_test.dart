import 'dart:convert';
import 'dart:io';

import 'package:chengtuan_ledger/ai/brain/ai_brain.dart';
import 'package:chengtuan_ledger/ai/brain/ai_model.dart';
import 'package:chengtuan_ledger/ai/brain/privacy_mask.dart';
import 'package:chengtuan_ledger/ai/import/import_file.dart';
import 'package:chengtuan_ledger/ai/import/import_privacy.dart';
import 'package:chengtuan_ledger/ai/import/import_workspace.dart';
import 'package:chengtuan_ledger/data/database/app_database.dart';
import 'package:chengtuan_ledger/data/seed/seed_data.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

/// 记下真正发出去的整段文字，按写好的内容回答。
class _Model implements AiModel {
  String sent = '';
  String Function(String sent) answer = (_) => '{"reply":"ok","actions":[]}';

  @override
  String get name => 'fake';
  @override
  void close() {}
  @override
  Future<String> complete(String system, String user) async {
    sent = user;
    return answer(user);
  }
}

const _wechat = '''
微信支付账单明细,,,,,,,,,,
微信昵称：[王小橙],,,,,,,,,,
起始时间：[2026-11-01 00:00:00],,,,,,,,,,
交易时间,交易类型,交易对方,商品,收/支,金额(元),支付方式,当前状态,交易单号,商户单号,备注
2026-11-08 12:00:00,转账,李小团,"转账备注:还饭钱",支出,¥200.00,零钱,对方已收钱,1	,"/","/"
2026-11-07 12:00:00,扫二维码付款,陈小柚,"收款方备注:二维码收款",支出,¥12.00,零钱,已转账,2	,"/","/"
2026-11-07 09:00:00,扫二维码付款,张记包子铺,"收款方备注:二维码收款",支出,¥6.00,零钱,已转账,3	,"/","/"
2026-11-06 12:00:00,商户消费,示例咖啡,"生椰拿铁",支出,¥19.90,零钱,支付成功,4200001234202611061234567890	,"M1	","/"
2026-11-05 12:00:00,微信红包,团团圆圆🎈,"/",收入,¥66.00,/,已存入零钱,5	,"/","/"
''';

const _other = '''
姓名,王小橙,,,
日期,金额,对方,联系方式,备注
2026-11-08,200.00,收款人：李小团,微信号：chengzi_tuan,转账给李小团
2026-11-09,30.00,陈小柚,护照号 E12345678,收货人：陈小柚 会员号 88123456
2026-11-10,18.00,示例便利店,zuo***@example.com,早餐
''';

void main() {
  late AppDatabase db;
  late Directory dir;
  setUp(() async {
    dir = Directory.systemTemp.createTempSync('import_privacy_');
    db = AppDatabase(NativeDatabase.memory(), deviceId: 'd');
    await seedIfNeeded(db, now: DateTime(2026, 12, 1));
  });
  tearDown(() async {
    await db.close();
    dir.deleteSync(recursive: true);
  });

  Future<ImportFile> open(String csv) =>
      openImportFile((File('${dir.path}/f')..writeAsStringSync(csv)).path, name: '王小橙13812345678的微信账单.csv');

  const secrets = ['王小橙', '李小团', '陈小柚', '团团圆圆', 'chengzi_tuan', 'E12345678', '88123456', '13812345678', '4200001234202611061234567890', 'zuo***'];

  for (final (name, csv, kept) in [
    ('微信', _wechat, ['张记包子铺', '示例咖啡', '生椰拿铁', '237.90', '微信账单.csv']),
    ('不认得的格式', _other, ['示例便利店', '早餐', '200.00', '联系方式']),
  ]) {
    test('$name：打开、打印和报告里都没有人名和号码，店名和金额照常', () async {
      final w = ImportWorkspace(id: 'f1', file: await open(csv), db: db);
      final observations = [
        {'action': 'import.open', 'data': await w.open()},
      ];
      if (w.preset.isEmpty) {
        observations.add({
          'action': 'import.run',
          'data': await w.run('''
            draft = objects(tables[0], 1).map((o) => ({
              row: o._row, time: o["日期"], type: "expense", amount: money(o["金额"]), merchant: o["对方"], note: o["备注"], member: o["对方"],
            }));
            print(tables[0].rows.map((r) => r.join("|")).join("\\n"));
          '''),
        });
      }
      final model = _Model();
      await assistantTurn(
        model,
        context: {PrivacyMask.privatePeopleKey: w.people.toList()},
        messages: [{'role': 'user', 'content': '李小团那笔是还饭钱'}],
        observations: observations,
        withFile: true,
      );
      for (final s in secrets) {
        expect(model.sent, isNot(contains(s)), reason: s);
      }
      for (final s in kept) {
        expect(model.sent, contains(s), reason: s);
      }
    });
  }

  test('AI 照着代号写的程序，回到手机上能对上原文', () async {
    final w = ImportWorkspace(id: 'f1', file: await open(_wechat), db: db);
    final opened = await w.open();
    final model = _Model()
      ..answer = (sent) {
        // 从「转账」那一行里认出对方的代号。
        final token = RegExp(r'(〔人名\d+〕) \| 转账备注').firstMatch(sent)!.group(1)!;
        return jsonEncode({
          'reply': '把 $token 的转账跳过',
          'actions': [
            {'id': 'a', 'name': 'import.run', 'arguments': {'file': 'f1', 'code': 'draft.forEach((b) => { if (b.merchant === "$token") b.skip = "转账"; }); print(draft.filter((b) => b.skip).length)'}},
          ],
        });
      };
    final turn = await assistantTurn(
      model,
      context: {PrivacyMask.privatePeopleKey: w.people.toList()},
      messages: [{'role': 'user', 'content': '转账不要'}],
      observations: [{'action': 'import.open', 'data': opened}],
      withFile: true,
    );
    expect(turn.reply, '把 李小团 的转账跳过');
    final ran = await w.run(turn.actions.single.arguments['code'] as String);
    expect(ran['error'], isNull);
    expect(w.bills.firstWhere((b) => b.merchant == '李小团').skip, '转账');
  });

  test('昵称和普通词一样时不误伤；全名夹在句子里也遮；几千个名字不慢', () {
    final many = [for (var i = 0; i < 5000; i++) '橙友$i号'];
    final m = PrivacyMask(members: ['小橙'], people: ['李小团', '奶茶', '小橙', ...many]);
    final watch = Stopwatch()..start();
    final out = m.names('奶茶店 | 奶茶 | 转给李小团的 | 小橙 | ${'平常的一句话。' * 3000}橙友42号');
    expect(watch.elapsedMilliseconds, lessThan(1500));
    expect(out, startsWith('奶茶店 | 〔人名1〕 | 转给〔人名2〕的 | 〔成员1〕 | '));
    expect(out, endsWith('〔人名3〕'));
    expect(m.restore('〔人名2〕、〔人名3〕'), '李小团、橙友42号');
  });

  test('分类、账户和表头同名的词不当成昵称', () {
    final file = ImportFile(name: 'a.csv', tables: const [
      ImportTable('', [
        ['时间', '交易类型', '交易对方', '金额'],
        ['1', '转账', '餐饮', '1'],
        ['1', '转账', '转账', '1'],
        ['1', '转账', '小王', '1'],
        ['1', '转账', '橙子(*小团)', '1'],
        ['1', '商户消费', '李宁', '1'],
        ['1', '转账', '示例科技有限公司', '1'],
      ]),
    ]);
    expect(importPeople(file, known: {'餐饮'}), {'小王', '橙子(*小团)', '橙子'});
  });

  test('文件名只留来源；截断不切开名字和号码', () {
    expect(safeFileName('李小团的银行流水 2026.xlsx'), '银行流水.xlsx');
    expect(safeFileName('李小团.csv'), '文件.csv');
    expect(clipPrivate('abc 李小团 def', 5, {'李小团'}), 'abc 李小团…');
    expect(clipPrivate('电话 13812345678 晚上', 7, {}), '电话 13812345678…');
    expect(clipPrivate('短', 7, {}), '短');
  });
}
