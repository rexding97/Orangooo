// 助手处理「待核对」：看得到、改得了、记得下，都能撤销；金额没核对的不替用户做主。
import 'dart:convert';
import 'dart:io';

import 'package:chengtuan_ledger/ai/agent_actions.dart';
import 'package:chengtuan_ledger/ai/agent_app_actions.dart';
import 'package:chengtuan_ledger/ai/ai_draft_store.dart';
import 'package:chengtuan_ledger/ai/ai_import_job.dart';
import 'package:chengtuan_ledger/ai/assistant_api.dart';
import 'package:chengtuan_ledger/ai/assistant_app.dart';
import 'package:chengtuan_ledger/ai/brain/user_prompts.dart';
import 'package:chengtuan_ledger/core/router/app_router.dart';
import 'package:chengtuan_ledger/core/theme/theme_controller.dart';
import 'package:chengtuan_ledger/data/database/app_database.dart';
import 'package:chengtuan_ledger/data/media/media_store.dart';
import 'package:chengtuan_ledger/data/providers.dart';
import 'package:chengtuan_ledger/data/repositories/models.dart';
import 'package:chengtuan_ledger/data/seed/seed_data.dart';
import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

final _appProvider = Provider((ref) => AssistantApp(ref));
final _png = base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==',
);

Map<String, dynamic> _draft(
  String title,
  int cents, {
  String type = 'expense',
  bool block = false,
  int hour = 9,
  String? category = '餐饮/奶茶',
  int? refundOf,
}) => {
  'type': type,
  'amount_cents': cents,
  'title': title,
  'category': type == 'refund' ? null : category,
  'account': '微信支付',
  'occurred_at': '2026-12-18T${'$hour'.padLeft(2, '0')}:42:00',
  'refund_of': refundOf,
  'original': {'title': title},
  if (block)
    'amount_check': {
      'issues': [
        {'level': 'block', 'code': 'other_paid', 'message': '还有一处实付 18.90', 'cents': 1890},
      ],
      'sources': <Object>[],
    },
};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late AppDatabase db;
  late ProviderContainer container;
  late AgentActionExecutor executor;

  Future<void> open(List<List<Map<String, dynamic>>> jobs) async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    final dir = await Directory.systemTemp.createTemp('assistant_pending_');
    final media = MediaStore(Directory('${dir.path}/support'));
    await media.ensureDirectories();
    db = AppDatabase(NativeDatabase.memory(), deviceId: 'pending');
    await seedIfNeeded(db, now: DateTime(2026, 12, 1));
    final store = AiDraftStore(media.rootDir);
    final shot = File('${dir.path}/shot.png')..writeAsBytesSync(_png);
    for (final (i, drafts) in jobs.indexed) {
      final key = '${DateTime(2026, 12, 20 + i).microsecondsSinceEpoch}';
      await store.keepImages(key, [shot.path]);
      store.write(key, {
        'mode': 'auto',
        'images': ['0.png'],
        'zero_amount_drafts': 0,
        'drafts': drafts,
      });
    }
    container = ProviderContainer(
      overrides: [
        sharedPreferencesProvider.overrideWithValue(prefs),
        appDatabaseProvider.overrideWithValue(db),
        mediaStoreProvider.overrideWithValue(media),
      ],
    );
    executor = AgentActionExecutor(db, prefs: prefs, app: container.read(_appProvider));
    addTearDown(() async {
      // 同步服务在后台读完启动信息再关库。
      await Future<void>.delayed(const Duration(milliseconds: 50));
      container.dispose();
      await db.close();
      await dir.delete(recursive: true);
    });
  }

  var n = 0;
  Future<AgentPreparedAction> prepare(Map<String, dynamic> args) =>
      executor.prepare(AgentAction(id: 'a${n++}', name: 'app.run', risk: 'L1', arguments: args));
  Future<AgentExecution> run(Map<String, dynamic> args) async => executor.execute(await prepare(args));
  Future<List<Map<String, dynamic>>> look() async {
    final seen = await executor.runAppGet(
      const AgentAction(id: 'g', name: 'app.get', risk: 'L0', arguments: {'about': ['pending']}),
    );
    return ((seen.data['pending'] as Map)['bills'] as List).cast();
  }

  Future<Map<String, dynamic>> of(String title) async => (await look()).singleWhere((b) => b['title'] == title);
  Future<List<BillListItem>> bills() => container.read(billRepositoryProvider).getAllItems();
  Matcher fails(String message) =>
      throwsA(isA<AgentActionException>().having((e) => e.message, 'message', contains(message)));

  test('确认原金额会改变可记范围，旧卡不写入，重新预览后只存两笔且可撤销', () async {
    await open([[_draft('手冲咖啡', 1990, block: true), _draft('三明治', 1500)]]);
    final before = await bills();
    final old = await prepare({'do': 'pending.save'});
    expect(old.summary, '记下 1 笔');
    await run({'do': 'pending.update', 'ids': [(await of('手冲咖啡'))['id']], 'amount_cents': 1990});
    await expectLater(executor.executeLogged(old, messageId: 'stale'), fails('刚才变了'));
    expect(await bills(), hasLength(before.length));
    expect(await look(), hasLength(2));
    final fresh = await prepare({'do': 'pending.save'});
    expect(fresh.preview, '支出 ¥34.90');
    final saved = await executor.execute(fresh);
    expect(await bills(), hasLength(before.length + 2));
    await executor.undo(saved.undo);
    expect(await bills(), hasLength(before.length));
    expect(await look(), hasLength(2));
  });

  for (final kind in ['income', 'expense']) {
    test('合并 $kind 无法计入全部退款时保留来源和金额', () async {
      await open([[
        _draft('早餐', 1000, type: kind),
        _draft('退款', 200, type: 'refund'),
        if (kind == 'expense') _draft('另一笔退款', 900, type: 'refund'),
      ]]);
      final before = await look();
      await expectLater(run({'do': 'pending.merge', 'ids': [for (final b in before) b['id']]}), fails('退款'));
      expect(await look(), before);
    });
  }

  test('正常部分退款可以合并入账，净额正确', () async {
    await open([[_draft('早餐', 1000), _draft('早餐退款', 200, type: 'refund', refundOf: 0)]]);
    await run({'do': 'pending.merge', 'ids': [for (final b in await look()) b['id']]});
    await run({'do': 'pending.save'});
    final row = (await bills()).singleWhere((b) => b.bill.title == '早餐');
    expect((row.bill.amount, row.refundedCents, row.netAmountCents), (1000, 200, 800));
  });

  test('「这几笔都算日用，全记下」：两次截的一起改、一起记，两步都能撤销', () async {
    await open([
      [_draft('纸巾', 1290), _draft('洗衣液', 3990, hour: 10)],
      [_draft('垃圾袋', 990, hour: 11)],
    ]);
    final before = await bills();
    final update = await prepare({'do': 'pending.update', 'all': true, 'category': '日用', 'add_tags': <String>[]});
    expect(update.direct, isTrue, reason: '还没进账本，改错了能撤销');
    expect(update.diff.single.after, '购物/日用');
    final changed = await executor.execute(update);
    expect({for (final b in await look()) b['category']}, {'购物/日用'});

    final save = await prepare({'do': 'pending.save'});
    expect(save.direct, isFalse, reason: '进账本要用户点头');
    expect(save.summary, '记下 3 笔');
    expect(save.preview, '支出 ¥62.70');
    expect([for (final d in save.diff) d.label], ['12.90', '39.90', '9.90']);
    expect(save.diff.first.after, '纸巾 · 购物/日用 · 12月18日');
    final saved = await executor.execute(save);
    expect(saved.cardSummary, '已记下 3 笔');
    expect(await bills(), hasLength(before.length + 3));
    expect(await look(), isEmpty);

    await expectLater(executor.undo(changed.undo), fails('没有待核对'));
    expect(await executor.undo(saved.undo), '已从账本里去掉，放回待核对');
    expect(await bills(), hasLength(before.length));
    expect(await look(), hasLength(3));
    expect(await executor.undo(changed.undo), '已改回原样');
    expect({for (final b in await look()) b['category']}, {'餐饮/奶茶'});
  });

  test('金额对不上的说清看到了什么，用户说了是哪个才记', () async {
    await open([
      [_draft('手冲咖啡', 1990, block: true), _draft('三明治', 1500)],
    ]);
    final coffee = await of('手冲咖啡');
    expect(coffee['held'], '金额要核对；还有一处实付 18.90');
    final save = await prepare({'do': 'pending.save'});
    expect(save.summary, '记下 1 笔');
    expect(save.preview, contains('「手冲咖啡」金额要核对，先留着'));
    await expectLater(prepare({'do': 'pending.save', 'ids': [coffee['id']]}), fails('没有能记的'));

    await run({'do': 'pending.update', 'ids': [coffee['id']], 'amount_cents': 1890});
    expect((await of('手冲咖啡'))['amount'], '18.90');
    // 卡片出来以后又改过，不能按旧的记。
    await expectLater(executor.execute(save), fails('刚才变了'));
    expect((await prepare({'do': 'pending.save'})).summary, '记下 2 笔');
  });

  test('只记其中几笔，其他的原样留着；后来又记过别的就不能撤销前一次', () async {
    await open([
      [_draft('纸巾', 1290), _draft('拿铁', 1990, hour: 10), _draft('退纸巾', 290, type: 'refund', refundOf: 0)],
    ]);
    final [tissue, latte, refund] = await look();
    expect(refund['refund_to'], '纸巾');
    // 只记退款、不记原来那笔，没地方退。
    await expectLater(prepare({'do': 'pending.save', 'ids': [refund['id']]}), fails('没有能记的'));
    final first = await run({'do': 'pending.save', 'ids': [latte['id']]});
    expect(first.cardSummary, '已记下 1 笔，还有 2 笔待核对');
    expect([for (final b in await look()) b['id']], [tissue['id'], refund['id']]);
    final all = await run({'do': 'pending.save'});
    expect(all.cardSummary, '已记下 2 笔');
    await expectLater(executor.undo(first.undo), fails('放不回去了'));
    expect((await bills()).where((b) => b.bill.title == '拿铁'), hasLength(1));
    await executor.undo(all.undo);
    expect(await look(), hasLength(2));
  });

  test('合成一笔：金额有几种可能就先问；合完能拆开', () async {
    await open([
      [_draft('纸巾', 1290)],
      [_draft('洗衣液', 3990, hour: 10)],
    ]);
    final ids = [for (final b in await look()) b['id']];
    await expectLater(prepare({'do': 'pending.merge', 'ids': ids}), fails('12.90、39.90、52.80（加起来）'));
    final merged = await run({'do': 'pending.merge', 'ids': ids, 'amount_cents': 5280});
    expect((await look()).single['amount'], '52.80');
    expect(await executor.undo(merged.undo), '已拆回原来的 2 笔');
    expect([for (final b in await look()) b['amount']], ['12.90', '39.90']);
  });

  test('不要的先确认再去掉，能放回来；像是记过的说清楚，用户要记才记', () async {
    await open([
      [_draft('纸巾', 1290), _draft('拿铁', 1990, hour: 10)],
      [_draft('纸巾', 1290)],
    ]);
    final list = await look();
    expect(list[2]['skip'], '像是记过了，不记');
    final drop = await prepare({'do': 'pending.drop', 'ids': [list[1]['id']]});
    expect((drop.summary, drop.direct), ('不要「拿铁」了', false));
    final dropped = await executor.execute(drop);
    expect(await look(), hasLength(2));
    expect(await executor.undo(dropped.undo), '已放回待核对');
    expect((await of('拿铁')).containsKey('skip'), isFalse);

    expect((await prepare({'do': 'pending.save'})).preview, contains('不记：纸巾'));
    await run({'do': 'pending.update', 'ids': [list[2]['id']], 'skip': false});
    expect((await prepare({'do': 'pending.save'})).summary, '记下 3 笔');
  });

  test('写错了说得清：编号不对、几笔一起改金额、没有的分类、收支对不上', () async {
    await open([
      [_draft('纸巾', 1290), _draft('红包', 8800, type: 'income', category: '红包')],
    ]);
    final [tissue, gift] = await look();
    await expectLater(run({'do': 'pending.update', 'ids': [1], 'skip': true}), fails('待核对里没有 1 这条'));
    await expectLater(run({'do': 'pending.update', 'category': '日用'}), fails('要写 ids'));
    await expectLater(run({'do': 'pending.update', 'all': true, 'amount_cents': 100}), fails('一次只能改一笔'));
    await expectLater(run({'do': 'pending.update', 'all': true, 'category': '没有这个'}), fails('没有这个'));
    await expectLater(run({'do': 'pending.update', 'ids': [tissue['id']]}), fails('没有写要改什么'));
    final both = await prepare({'do': 'pending.update', 'all': true, 'category': '日用'});
    expect(both.diff.last.after, '1 笔收支类型对不上');
    await executor.execute(both);
    expect((await of('纸巾'))['category'], '购物/日用');
    expect((await of('红包'))['category'], gift['category']);
  });

  test('没有待核对的时候不提，有的时候提示词里说怎么看', () async {
    String prompt(int? n) => buildAssistantPrompt({'today': '2026-12-26', 'pending': ?n}, const [], const []);
    expect(prompt(3), contains('待核对：3 笔'));
    expect(prompt(0), prompt(null));
    await open(const []);
    await expectLater(prepare({'do': 'pending.save'}), fails('现在没有待核对的账'));
    expect(await look(), isEmpty);
  });

  test('打开核对页', () async {
    await open([
      [_draft('纸巾', 1290)],
    ]);
    expect((await prepare({'do': 'pending.open'})).location, AppRoutes.pending);
    expect(container.read(aiJobsProvider), hasLength(1));
  });
}
