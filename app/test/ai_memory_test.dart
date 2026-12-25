import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:chengtuan_ledger/ai/ai_server.dart';
import 'package:chengtuan_ledger/ai/agent_actions.dart';
import 'package:chengtuan_ledger/ai/ai_channel.dart';
import 'package:chengtuan_ledger/ai/ai_context_builder.dart';
import 'package:chengtuan_ledger/ai/ai_draft_resolver.dart';
import 'package:chengtuan_ledger/ai/ai_import_job.dart';
import 'package:chengtuan_ledger/ai/ai_import_models.dart';
import 'package:chengtuan_ledger/ai/ai_preferences.dart';
import 'package:chengtuan_ledger/ai/ai_reflection.dart';
import 'package:chengtuan_ledger/ai/assistant_api.dart';
import 'package:chengtuan_ledger/ai/brain/user_prompts.dart';
import 'package:chengtuan_ledger/core/theme/theme_controller.dart';
import 'package:chengtuan_ledger/data/database/app_database.dart';
import 'package:chengtuan_ledger/data/database/tables.dart';
import 'package:chengtuan_ledger/data/providers.dart';
import 'package:chengtuan_ledger/data/repositories/bill_repository.dart';
import 'package:chengtuan_ledger/data/seed/seed_data.dart';
import 'package:chengtuan_ledger/sync/sync_providers.dart';

import 'sync_test_helpers.dart';

class _FakeReflect implements AiReflectService {
  AiReflection result = const AiReflection();
  Object? error;
  int calls = 0;
  List<Map<String, dynamic>> changes = const [];
  List<String> forgotten = const [];
  Map<String, dynamic> context = const {};

  @override
  Future<AiReflection> reflect({
    required Map<String, dynamic> context,
    required List<Map<String, dynamic>> changes,
    required List<String> forgotten,
    required AiChannelSettings channel,
    required String baseUrl,
    required String token,
  }) async {
    calls++;
    this.context = context;
    this.changes = changes;
    this.forgotten = forgotten;
    if (error != null) throw error!;
    return result;
  }
}

/// 服务器的 AI 总是能用。
class _ReadyServer extends Fake implements AiServer {
  _ReadyServer({this.onTrial = false});
  @override
  final bool onTrial;
  @override
  Future<({String baseUrl, String token})> open() async => (baseUrl: 'https://ledger.test', token: 't');
}

class _Env {
  _Env(this.db, this.container, this.fake, this.ledgerId, this.prefs);
  final AppDatabase db;
  final ProviderContainer container;
  final _FakeReflect fake;
  final int ledgerId;
  final SharedPreferences prefs;

  AiPreferencesRepository get repo => AiPreferencesRepository(db);
  AiReflectionController get reflection => container.read(aiReflectionProvider.notifier);
  Future<List<AiRuleData>> rules() => repo.listRules(ledgerId: ledgerId, owner: '');

  Future<int> _category(String name) async => (await db.select(db.categories).get())
      .firstWhere((c) => c.name == name && c.kind == CategoryKind.expense)
      .id;
  Future<Account> account(String name) async =>
      (await db.select(db.accounts).get()).firstWhere((a) => a.name == name);

  /// 存一笔 AI 账单并留下草稿，返回账单 id。
  Future<int> saveAiBill({String merchant = '喜茶（滨江店）', String? account = '微信支付'}) async {
    final AiDraftState d = (await resolveAiDrafts(db, [
      AiRecognizeDraft(
        type: 'expense',
        amountCents: 1900,
        merchant: merchant,
        title: '多肉葡萄',
        note: '多肉葡萄 13800138000',
        category: '餐饮/奶茶',
        account: account,
      ),
    ])).single;
    final id = await BillRepository(db).createBill(
      ledgerId: ledgerId,
      type: BillType.expense,
      amountCents: d.amountCents,
      categoryId: d.categoryId,
      accountId: d.accountId,
      account: d.accountName ?? '',
      occurredAt: DateTime.now(),
      merchant: d.merchant,
      title: d.title,
      note: d.note,
    );
    await AiBillDraftRepository(db).record(billId: id, draft: d.original);
    return id;
  }

  Future<void> edit(int id, {String category = '奶茶', String account = '微信支付'}) async {
    final b = (await BillRepository(db).getBill(id))!;
    final acc = await this.account(account);
    await BillRepository(db).updateBill(
      id: id,
      type: b.type,
      amountCents: b.amount,
      categoryId: await _category(category),
      accountId: acc.id,
      account: acc.name,
      occurredAt: b.occurredAt,
      merchant: b.merchant,
      title: b.title,
      note: b.note,
      tagIds: const [],
    );
  }

  Future<void> ageDrafts() => db.customStatement(
    'UPDATE ai_bill_drafts SET created_at = created_at - 86400',
  );
}

Future<_Env> _env() async {
  final device = await createTestDevice(FakeSyncBackend(), 'memory');
  final db = device.db;
  final prefs = await SharedPreferences.getInstance();
  final fake = _FakeReflect();
  final container = ProviderContainer(
    overrides: [
      sharedPreferencesProvider.overrideWithValue(prefs),
      appDatabaseProvider.overrideWithValue(db),
      syncServiceProvider.overrideWithValue(device.service),
      aiReflectServiceProvider.overrideWithValue(fake),
      aiServerProvider.overrideWithValue(_ReadyServer()),
    ],
  );
  addTearDown(() async {
    container.dispose();
    await db.close();
  });
  return _Env(db, container, fake, (await db.select(db.ledgers).get()).first.id, prefs);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('每日总结：没登录、用免费试用时不自动做，不花用户的次数', () async {
    final e = await _env();
    final trial = ProviderContainer(
      overrides: [
        sharedPreferencesProvider.overrideWithValue(e.prefs),
        appDatabaseProvider.overrideWithValue(e.db),
        syncServiceProvider.overrideWithValue(e.container.read(syncServiceProvider)),
        aiReflectServiceProvider.overrideWithValue(e.fake),
        aiServerProvider.overrideWithValue(_ReadyServer(onTrial: true)),
      ],
    );
    addTearDown(trial.dispose);
    await e.edit(await e.saveAiBill(), account: '支付宝');
    await e.ageDrafts();
    await trial.read(aiReflectionProvider.notifier).runDaily();
    expect(e.fake.calls, 0);
    await e.reflection.runDaily();
    expect(e.fake.calls, 1, reason: '登录以后照常自动总结');
  });

  test('每日总结：没改过不请求；改过的只学一次，昨天以前的才自动学', () async {
    final e = await _env();
    final id = await e.saveAiBill();
    expect(await e.reflection.runNow(), isNull);
    expect(e.fake.calls, 0, reason: '和 AI 填的一样就不用问 AI');

    await e.edit(id, account: '支付宝');
    await e.reflection.runDaily();
    expect(e.fake.calls, 0, reason: '今天的账可能还在改');

    // 第二天再打开 App。
    await e.prefs.clear();
    final next = ProviderContainer(
      overrides: [
        sharedPreferencesProvider.overrideWithValue(e.prefs),
        appDatabaseProvider.overrideWithValue(e.db),
        syncServiceProvider.overrideWithValue(e.container.read(syncServiceProvider)),
        aiReflectServiceProvider.overrideWithValue(e.fake),
        aiServerProvider.overrideWithValue(_ReadyServer()),
      ],
    );
    addTearDown(next.dispose);
    await e.ageDrafts();
    e.fake.result = const AiReflection(
      summary: '喜茶改用支付宝',
      rules: [
        AiRuleData(text: '喜茶用支付宝', keywords: ['喜茶'], account: '支付宝'),
      ],
    );
    final daily = next.read(aiReflectionProvider.notifier);
    await daily.runDaily();
    expect(e.fake.calls, 1);
    final change = e.fake.changes.single;
    expect(change['fields'], [
      {'field': '账户', 'before': '微信支付', 'after': '支付宝'},
    ]);
    expect(change.toString(), isNot(contains('13800138000')));
    final rule = (await e.rules()).single;
    expect(rule.learned, isTrue);
    expect(rule.account, '支付宝');
    expect(AiReflectionStatus.load(e.prefs)!.added, 1);

    // 同一处改动不重复学；当天不重复跑。
    await daily.runDaily();
    expect(await daily.runNow(), isNull);
    expect(e.fake.calls, 1);
  });

  test('每日总结：失败不丢，下次还能学；自动补上的默认账户不算用户改的', () async {
    final e = await _env();
    final id = await e.saveAiBill(account: null);
    await e.edit(id, account: '微信支付');
    await e.prefs.setInt(
      AgentActionExecutor.defaultAccountKey,
      (await e.account('微信支付')).id,
    );
    expect(await e.reflection.runNow(), isNull);

    await e.edit(id, category: '正餐');
    e.fake.error = const AiImportException('网络异常', code: 'network');
    await expectLater(e.reflection.runNow(), throwsA(isA<AiImportException>()));
    expect(e.container.read(aiReflectionProvider), isFalse);
    e.fake.error = null;
    expect((await e.reflection.runNow())!.changes, 1);
  });

  test('自动经验：不覆盖用户教的规则；同一家店更新而不是堆积；删掉的会告诉 AI 别再加', () async {
    final e = await _env();
    await e.repo.saveRule(
      ledgerId: e.ledgerId,
      owner: '',
      data: const AiRuleData(text: '喜茶用微信', keywords: ['喜茶'], account: '微信支付'),
    );
    Future<(int, int)> apply(List<AiRuleData> rules, [List<String> remove = const []]) =>
        applyReflection(
          e.repo,
          ledgerId: e.ledgerId,
          owner: '',
          result: AiReflection(rules: rules, removeIds: remove),
        );
    expect(
      await apply(const [AiRuleData(text: '喜茶用支付宝', keywords: ['喜茶'], account: '支付宝')]),
      (0, 0),
    );
    expect(
      await apply(const [AiRuleData(text: '瑞幸归奶茶', keywords: ['瑞幸'], category: '餐饮/奶茶')]),
      (1, 0),
    );
    expect(
      await apply(const [AiRuleData(text: '瑞幸归正餐', keywords: ['瑞幸'], category: '餐饮/正餐')]),
      (1, 0),
    );
    var learned = (await e.rules()).where((r) => r.learned).toList();
    expect(learned.single.category, '餐饮/正餐');

    // AI 不能删用户教的；自己总结的可以，删了以后还允许重新学到。
    final taught = (await e.rules()).firstWhere((r) => !r.learned);
    expect(await apply(const [], [taught.shortId, learned.single.shortId]), (0, 1));
    expect((await e.rules()).single.uuid, taught.uuid);
    expect(await e.repo.forgottenLearnedTexts(ledgerId: e.ledgerId, owner: ''), isEmpty);

    // 用户亲手删的，下次总结时要带上。
    await apply(const [AiRuleData(text: '瑞幸打下午茶', keywords: ['瑞幸'], noteStyle: '短')]);
    learned = (await e.rules()).where((r) => r.learned).toList();
    await e.repo.deleteRule(learned.single);
    final id = await e.saveAiBill();
    await e.edit(id, account: '支付宝');
    await e.reflection.runNow();
    expect(e.fake.forgotten, ['瑞幸打下午茶']);
  });

  test('遮挡词和总结开关存在账本里：遮挡词全家共用，开关各人各的，都不算「记住的店」', () async {
    final e = await _env();
    expect(await e.repo.savePrivateWords(e.ledgerId, [' 翡翠城 ', '示例公司', '王']), ['翡翠城', '示例公司']);
    expect(await e.repo.savePrivateWords(e.ledgerId, ['示例公司', '示例小区']), ['示例公司', '示例小区']);
    expect(await e.repo.privateWords(e.ledgerId), ['示例公司', '示例小区']);
    // 谁登录都一样；识别时自动带上，只给遮挡用。
    for (final owner in ['mia', 'leo']) {
      final ctx = await buildAiImportContext(e.db, ownerUsername: owner);
      expect(ctx['private_words'], ['示例公司', '示例小区']);
    }

    expect(await e.repo.reflectOn(ledgerId: e.ledgerId, owner: 'mia'), isNull);
    await e.repo.setReflectOn(ledgerId: e.ledgerId, owner: 'mia', on: false);
    expect(await e.repo.reflectOn(ledgerId: e.ledgerId, owner: 'mia'), isFalse);
    expect(await e.repo.reflectOn(ledgerId: e.ledgerId, owner: 'leo'), isNull);
    await e.repo.setReflectOn(ledgerId: e.ledgerId, owner: 'mia', on: true);
    expect(await e.repo.reflectOn(ledgerId: e.ledgerId, owner: 'mia'), isTrue);

    // 旧版 App 只认 kind = merchant、state = active 的记忆：这些它看不到，「全部忘掉」也不会删。
    final rows = await e.db.select(e.db.aiMemories).get();
    expect(rows.where((r) => r.deletedAt == null).map((r) => (r.kind, r.state)).toSet(), {
      ('private_word', 'hidden'),
      ('setting', 'hidden'),
    });
    for (final owner in ['', 'mia']) {
      expect(await e.repo.listMemories(ledgerId: e.ledgerId, owner: owner), isEmpty);
      await e.repo.clearMemories(ledgerId: e.ledgerId, owner: owner);
    }
    await e.repo.clearMemories(ledgerId: e.ledgerId, owner: AiPreferencesRepository.sharedOwner);
    expect(await e.repo.privateWords(e.ledgerId), ['示例公司', '示例小区']);
    expect(await e.repo.reflectOn(ledgerId: e.ledgerId, owner: 'mia'), isTrue);
  });

  test('规则由 AI 自己判断：手机只负责把对得上的规则带过去，不再改 AI 填好的结果', () async {
    final e = await _env();
    await e.repo.saveRule(
      ledgerId: e.ledgerId,
      owner: '',
      data: const AiRuleData(text: '小岛CAFE都用支付宝', keywords: ['小岛CAFE'], account: '支付宝'),
    );
    final ctx = await buildAiImportContext(e.db, relevantTo: '小岛 CAFE手冲·甜品（一号店） 付款方式 零钱');
    expect(((ctx['ai'] as Map)['rules'] as List).single['account'], '支付宝');
    // AI 看到截图写着零钱，按微信填，就以 AI 的为准。
    final d = (await resolveAiDrafts(e.db, const [
      AiRecognizeDraft(type: 'expense', amountCents: 100, merchant: '小岛CAFE', account: '微信支付'),
    ])).single;
    expect(d.accountName, '微信支付');
  });

  test('发给 AI 的偏好：我的要求每次都带，规则和店只带对得上的，并且遮住敏感信息', () async {
    final e = await _env();
    await e.repo.saveProfile(
      ledgerId: e.ledgerId,
      owner: '',
      data: const AiProfileData(customPrompt: '标题带上口味'),
    );
    await e.repo.saveRule(
      ledgerId: e.ledgerId,
      owner: '',
      data: const AiRuleData(text: '打车归交通', keywords: ['滴滴'], category: '交通'),
    );
    await e.repo.learnFromSavedBill(
      ledgerId: e.ledgerId,
      owner: '',
      merchant: '喜茶',
      title: '多肉葡萄',
      note: '电话 13800138000',
      categoryPath: '餐饮/奶茶',
    );
    Future<Map<String, dynamic>> ai(String text, {bool assistant = false}) async =>
        (await buildAiImportContext(e.db, relevantTo: text, forAssistant: assistant))['ai']
            as Map<String, dynamic>;
    final tea = await ai('喜 茶 实付 19');
    expect(tea['custom_focus'], '标题带上口味');
    expect(tea['rules'], isNull);
    expect((tea['memories'] as List).single['note_style'], '电话 13800138000');
    // 上下文里是原文，出口统一遮。
    final sent = buildRecognizePrompt({'ai': tea}, ['喜 茶 实付 19']);
    expect(sent, contains('〔手机号 尾号8000〕'));
    expect(sent, isNot(contains('13800138000')));
    final taxi = await ai('滴滴出行');
    expect((taxi['rules'] as List).single['text'], '打车归交通');
    expect(taxi['memories'], isNull);
    final assistant = await ai('你好', assistant: true);
    expect((assistant['rules'] as List).single['id'], isNotEmpty);
  });

  test('助手：记住规则、忘掉规则、改我的要求，都能撤销', () async {
    final e = await _env();
    final ex = AgentActionExecutor(e.db, prefs: e.prefs);
    AgentAction act(String name, Map<String, dynamic> args) =>
        AgentAction(id: 'a', name: name, risk: 'L1', arguments: args);

    await expectLater(
      ex.prepare(act('memory.add', {'text': '喜茶', 'keywords': ['喜茶'], 'account': '不存在的卡'})),
      throwsA(isA<AgentActionException>()),
    );
    final add = await ex.prepare(
      act('memory.add', {'text': '喜茶都用支付宝付', 'keywords': ['喜茶'], 'account': '支付宝'}),
    );
    expect(add.preview, contains('账户用 支付宝'));
    expect(await e.rules(), isEmpty, reason: '确认之前不写');
    final added = await ex.execute(add);
    final rule = (await e.rules()).single;
    expect(rule.learned, isFalse);
    await ex.undo(added.undo);
    expect(await e.rules(), isEmpty);
    await ex.execute(add);

    final id = (await e.rules()).single.shortId;
    final removed = await ex.execute(await ex.prepare(act('memory.remove', {'id': id})));
    expect(await e.rules(), isEmpty);
    await ex.undo(removed.undo);
    expect((await e.rules()).single.text, '喜茶都用支付宝付');

    Future<String> prompt() async =>
        (await e.repo.readProfile(ledgerId: e.ledgerId, owner: '')).customPrompt;
    final set = await ex.prepare(act('prompt.set', {'text': '标题带上口味'}));
    expect(set.diff.single.before, '（空）');
    final done = await ex.execute(set);
    expect(await prompt(), '标题带上口味');
    await expectLater(ex.execute(set), throwsA(isA<AgentActionException>()), reason: '期间被改过');
    await ex.undo(done.undo);
    expect(await prompt(), '');
  });

  test('v11 → v12 升级：补建 AI 草稿表，已有账单和 AI 记忆不受影响', () async {
    final dir = await Directory.systemTemp.createTemp('chengtuan_v12_');
    addTearDown(() => dir.deleteSync(recursive: true));
    final file = File('${dir.path}/v11.sqlite');
    final old = AppDatabase(NativeDatabase(file), deviceId: 'd');
    await seedIfNeeded(old, now: DateTime(2026, 12, 1));
    final ledger = (await old.select(old.ledgers).get()).first;
    await AiPreferencesRepository(old).learnFromSavedBill(
      ledgerId: ledger.id,
      owner: 'mia',
      merchant: '喜茶',
      title: '',
      note: '',
      categoryPath: '餐饮/奶茶',
    );
    await old.customStatement('DROP TABLE ai_bill_drafts');
    await old.customStatement('PRAGMA user_version = 11');
    await old.close();

    final db = AppDatabase(NativeDatabase(file), deviceId: 'd');
    addTearDown(db.close);
    expect(await db.select(db.aiBillDrafts).get(), isEmpty);
    expect(
      (await AiPreferencesRepository(db).listMemories(ledgerId: ledger.id, owner: 'mia')).single.category,
      '餐饮/奶茶',
    );
  });
}
