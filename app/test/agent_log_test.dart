import 'dart:convert';

import 'package:chengtuan_ledger/ai/agent_actions.dart';
import 'package:chengtuan_ledger/ai/assistant_api.dart';
import 'package:chengtuan_ledger/ai/assistant_controller.dart';
import 'package:chengtuan_ledger/core/theme/theme_controller.dart';
import 'package:chengtuan_ledger/data/database/app_database.dart';
import 'package:chengtuan_ledger/data/database/tables.dart';
import 'package:chengtuan_ledger/data/ledgers/ledger_contracts.dart';
import 'package:chengtuan_ledger/data/ledgers/ledger_providers.dart';
import 'package:chengtuan_ledger/data/providers.dart';
import 'package:chengtuan_ledger/data/repositories/account_repository.dart';
import 'package:chengtuan_ledger/data/repositories/bill_repository.dart';
import 'package:chengtuan_ledger/data/repositories/refund_repository.dart';
import 'package:chengtuan_ledger/data/seed/seed_data.dart';
import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 确认卡、操作日志、账本三者说法一致：最多生效一次。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late AppDatabase db;
  late SharedPreferences prefs;
  late AgentActionExecutor agent;
  late RefundRepository refunds;
  late int ledger;
  late int bill;
  final at = DateTime(2026, 12, 1);

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    prefs = await SharedPreferences.getInstance();
    db = AppDatabase(NativeDatabase.memory(), deviceId: 'agent-log-test');
    addTearDown(db.close);
    await seedIfNeeded(db, now: at);
    ledger = (await db.select(db.ledgers).get()).single.id;
    agent = AgentActionExecutor(db, prefs: prefs);
    refunds = RefundRepository(db);
    bill = await BillRepository(db).createBill(
      ledgerId: ledger,
      type: BillType.expense,
      amountCents: 10000,
      occurredAt: at,
    );
  });

  Future<AgentPreparedAction> prepare(String name, Map<String, dynamic> args, {String id = 'a'}) =>
      agent.prepare(AgentAction(id: id, name: name, risk: agentActionRisk(name), arguments: args));
  Future<AgentPreparedAction> refund() => prepare('refund.create', {'bill_id': bill, 'amount_cents': 1000});

  AssistantMessage message(int id, AgentPreparedAction plan) =>
      AssistantMessage(id: id, fromUser: false, text: '橙子要的操作', createdAt: at)
        ..actions = [AssistantAction(plan)];

  Future<void> store(AssistantMessage m) => db.customStatement(
    'INSERT OR REPLACE INTO assistant_messages(id,body_json) VALUES(?,?)',
    [m.id, jsonEncode(m.toJson())],
  );

  Future<ProviderContainer> boot() async {
    final c = ProviderContainer(
      overrides: [
        appDatabaseProvider.overrideWithValue(db),
        sharedPreferencesProvider.overrideWithValue(prefs),
        ledgerIdentityProvider.overrideWithValue(LedgerIdentity.local),
      ],
    );
    addTearDown(c.dispose);
    await c.read(assistantProvider.notifier).syncWithStorage();
    return c;
  }

  AssistantAction card(ProviderContainer c, [int id = 1]) =>
      c.read(assistantProvider.notifier).byId(id)!.actions.single;

  /// 模拟卡片没存上：之后写对话一律失败。
  Future<void> blockCards() => db.customStatement(
    "CREATE TRIGGER stop_card BEFORE INSERT ON assistant_messages BEGIN SELECT RAISE(ABORT,'card write'); END",
  );
  Future<void> blockLog(String name, String when) => db.customStatement(
    'CREATE TRIGGER $name BEFORE UPDATE ON ai_action_logs WHEN $when '
    "BEGIN SELECT RAISE(ABORT,'$name'); END",
  );

  test('日志写不上时账本回滚；连失败都记不下时仍报原来的错误', () async {
    await store(message(1, await refund()));
    final c = await boot();
    await blockLog('log_down', '1');
    await c.read(assistantProvider.notifier).confirmAction(1, 'a');
    expect(card(c).status, AgentCardStatus.failed);
    expect(card(c).error, contains('log_down'));
    expect(await refunds.getRefunds(bill), isEmpty);
  });

  test('设置页摘要按最新顺序截取，失败原因、时间和完整日志一致', () async {
    final plan = await refund();
    for (var i = 0; i < 3; i++) {
      final id = await agent.createLog(
        messageId: 'm$i', action: plan.action, argsHash: 'h$i', previewJson: '{}',
      );
      if (i == 2) {
        await agent.markLogFailed(id, '模拟失败');
      } else {
        await agent.markLogDone(id, '{"id":$i}');
      }
    }
    final summary = await agent.readRecentLogSummaries(limit: 2);
    final logs = await agent.recentLogs(limit: 2);
    expect(summary, [
      for (final log in logs)
        (name: log.name, status: log.status, error: log.error, createdAt: log.createdAt),
    ]);
    expect(summary.first.error, '模拟失败');
    expect(logs.last.undoJson, '{"id":1}');
  });

  test('清理只留防重复凭据并清空内容，消息不在的照常删', () async {
    final m = message(1, await refund());
    await store(m);
    final first = await agent.executeLogged(m.actions.single.preview, messageId: m.logKey);
    final gone = await agent.executeLogged(await refund(), messageId: 'msg_0_9');
    final c = await boot();
    expect(card(c).status, AgentCardStatus.done);
    expect(card(c).canUndo, isTrue);
    for (var i = 0; i < 200; i++) {
      await agent.createLog(messageId: 'later$i', action: m.actions.single.action, argsHash: 'h', previewJson: '{}');
    }
    expect(await agent.recentLogs(), hasLength(200));
    final kept = (await agent.getLog(first.logId!))!;
    expect([kept.status, kept.argsJson, kept.previewJson, kept.undoJson], ['done', '{}', '{}', '{}']);
    expect(await agent.getLog(gone.logId!), isNull);

    // 内存里还带着快照的卡片，点撤销也不再执行。
    await c.read(assistantProvider.notifier).undoAction(1, 'a');
    expect(card(c).status, AgentCardStatus.done);
    expect(card(c).canUndo, isFalse);
    expect(card(c).error, contains('撤销记录已经清掉'));

    final again = await agent.executeLogged(m.actions.single.preview, messageId: m.logKey);
    expect([again.duplicate, again.undo], [true, null]);
    expect(await refunds.getRefunds(bill), hasLength(2));
    await store(m);
    final restarted = await boot();
    expect([card(restarted).status, card(restarted).canUndo], [AgentCardStatus.done, false]);
  });

  for (final (saved, log, expected) in [
    ('pending', 'done', 'done'),
    ('executing', 'done', 'done'),
    ('pending', 'undone', 'undone'),
    ('executing', 'undone', 'undone'),
    ('done', 'undone', 'undone'),
    ('done', 'done', 'done'),
    ('pending', 'rolledBack', 'pending'),
    ('executing', 'rolledBack', 'pending'),
    ('pending', 'unknown', 'failed'),
    ('executing', 'unknown', 'failed'),
    ('executing', 'failed', 'failed'),
    ('executing', 'none', 'failed'),
    ('pending', 'failed', 'pending'),
    ('pending', 'none', 'pending'),
  ]) {
    test('加载对话：卡片存的 $saved、日志 $log → $expected', () async {
      final m = message(1, await refund());
      m.actions.single.status = AgentCardStatus.values.byName(saved);
      if (log != 'none') {
        final id = await agent.createLog(
          messageId: m.logKey,
          action: m.actions.single.action,
          argsHash: agent.argsHash(m.actions.single.action),
          // 没有 atomic 标记的 pending 当作账本可能已经改了（旧版本留下的也是）。
          previewJson: log == 'rolledBack' ? '{"atomic":true}' : '{}',
        );
        if (log == 'done' || log == 'undone') await agent.markLogDone(id, '{"action":"refund.create"}');
        if (log == 'undone') await agent.markLogUndone(id);
        if (log == 'failed') await agent.markLogFailed(id, '故意失败');
        if (saved == 'done') m.actions.single.logId = id;
      }
      await store(m);
      final c = await boot();
      expect(card(c).status.name, expected);
      expect(card(c).canUndo, expected == 'done');
    });
  }

  test('改本机设置的动作中断后不自动重做', () async {
    final account = await AccountRepository(db).createAccount(ledgerId: ledger, name: '团子的卡');
    final m = message(1, await prepare('settings.default_account', {'account': '团子的卡'}));
    await store(m);
    final c = await boot();
    await blockLog('log_down', "NEW.status='done'");
    await blockCards();
    await c.read(assistantProvider.notifier).confirmAction(1, 'a');
    await c.read(assistantProvider.notifier).syncWithStorage();
    // 设置已经改了，不能说成失败，也给不了撤销。
    expect([card(c).status, card(c).canUndo], [AgentCardStatus.done, false]);
    expect(prefs.getInt(AgentActionExecutor.defaultAccountKey), account);
    expect((await agent.recentLogs()).single.status, 'pending');

    await db.customStatement('DROP TRIGGER stop_card');
    await db.customStatement('DROP TRIGGER log_down');
    await prefs.remove(AgentActionExecutor.defaultAccountKey);
    final restarted = await boot();
    expect(card(restarted).status, AgentCardStatus.failed);
    expect(card(restarted).error, AgentActionExecutor.unfinishedText);
    await expectLater(
      agent.executeLogged(m.actions.single.preview, messageId: m.logKey),
      throwsA(isA<AgentActionException>()),
    );
    expect(prefs.getInt(AgentActionExecutor.defaultAccountKey), isNull);
  });

  test('撤销时日志写不上：账本和卡片都不变，恢复后能再撤销', () async {
    await store(message(1, await refund()));
    final c = await boot();
    final ctl = c.read(assistantProvider.notifier);
    await ctl.confirmAction(1, 'a');
    await blockLog('undo_down', "NEW.status='undone'");
    await ctl.undoAction(1, 'a');
    expect([card(c).status, card(c).canUndo], [AgentCardStatus.done, true]);
    expect(card(c).error, contains('撤销失败'));
    expect(await refunds.getRefunds(bill), hasLength(1));
    expect((await agent.recentLogs()).single.status, 'done');
    await db.customStatement('DROP TRIGGER undo_down');
    await ctl.undoAction(1, 'a');
    expect([card(c).status, card(c).error], [AgentCardStatus.undone, '']);
    expect(await refunds.getRefunds(bill), isEmpty);
  });

  test('同一对话里新发起的同额退款照常记上', () async {
    await store(message(1, await refund()));
    await store(message(2, await refund()));
    final c = await boot();
    final ctl = c.read(assistantProvider.notifier);
    await ctl.confirmAction(1, 'a');
    await ctl.confirmAction(2, 'a');
    expect(await refunds.getRefunds(bill), hasLength(2));
  });

  test('挑过账单后卡片没存上，再确认原来那批也不重复执行', () async {
    final other = await BillRepository(db).createBill(
      ledgerId: ledger,
      type: BillType.expense,
      amountCents: 2000,
      occurredAt: at,
    );
    await store(
      message(1, await prepare('bill.batch_update', {
        'bill_ids': [bill, other],
        'patch': {'reimburse_status': 'pending'},
      })),
    );
    final c = await boot();
    final ctl = c.read(assistantProvider.notifier);
    await blockCards();
    await ctl.pickActionBills(1, 'a', {bill});
    await ctl.confirmAction(1, 'a');
    await ctl.syncWithStorage();
    await db.customStatement('DROP TRIGGER stop_card');
    // 就算拿没挑过的那张卡再确认，也认得出是同一张。
    final original = await prepare('bill.batch_update', {
      'bill_ids': [bill, other],
      'patch': {'reimburse_status': 'pending'},
    });
    final m = c.read(assistantProvider).single;
    final again = await agent.executeLogged(original, messageId: m.logKey);
    expect(again.duplicate, isTrue);
    expect((await BillRepository(db).getBill(other))!.reimburseStatus, ReimburseStatus.none);
  });

  test('重试同一条消息时，日志占掉的编号只让同样内容的操作复用', () async {
    final plan = await refund();
    await agent.executeLogged(plan, messageId: 'msg_1');
    final changed = (await prepare('refund.create', {'bill_id': bill, 'amount_cents': 500})).action;
    expect(await agent.takenActionIds('msg_1', plan.action), isEmpty);
    expect(await agent.takenActionIds('msg_1', changed), {'a'});
    await (db.update(db.aiActionLogs)).write(const AiActionLogsCompanion(status: Value('undone')));
    expect(await agent.takenActionIds('msg_1', plan.action), {'a'});
  });
}
