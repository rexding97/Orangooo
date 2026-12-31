// 第十轮：真实磁盘 SQLite + 真的被杀掉的子进程，检查账务写入的事务边界。
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:chengtuan_ledger/ai/agent_actions.dart';
import 'package:chengtuan_ledger/ai/assistant_api.dart';
import 'package:chengtuan_ledger/ai/assistant_controller.dart';
import 'package:chengtuan_ledger/data/database/app_database.dart';
import 'package:chengtuan_ledger/data/database/tables.dart';
import 'package:chengtuan_ledger/data/repositories/attachment_repository.dart';
import 'package:chengtuan_ledger/data/repositories/bill_repository.dart';
import 'package:chengtuan_ledger/data/repositories/refund_repository.dart';
import 'package:chengtuan_ledger/data/repositories/tag_repository.dart';
import 'package:chengtuan_ledger/data/seed/seed_data.dart';
import 'package:drift/drift.dart';
import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
// ignore: depend_on_referenced_packages
import 'package:sqlite3/sqlite3.dart' show sqlite3;

import 'kill_child.dart';

final _at = DateTime(2026, 12, 1);
const _ledgerTables = ['bills', 'bill_tags', 'refunds', 'attachments'];

/// 日志被写成某状态的两种写法都拦，不依赖实现用插入还是更新。
List<String> _logStatus(String timing, String status) => [
  for (final op in ['INSERT', 'UPDATE'])
    "$timing $op ON main.ai_action_logs WHEN NEW.status='$status'",
];
List<String> _cardSaved(String status) => [
  "BEFORE INSERT ON main.assistant_messages WHEN json_extract(NEW.body_json,'\$.actions[0].status')='$status'",
  "BEFORE UPDATE ON main.assistant_messages WHEN json_extract(NEW.body_json,'\$.actions[0].status')='$status'",
];

/// 一本磁盘账本：父进程造数据后关闭，子进程写，父进程重开检查。
class _Disk {
  _Disk(this.dir);
  final Directory dir;
  late AppDatabase db;
  late int ledger;
  String get path => p.join(dir.path, 'ledger.sqlite');

  static Future<_Disk> create(Directory tmp, String name) async {
    final disk = _Disk(await Directory(p.join(tmp.path, name)).create());
    disk.db = openDisk(disk.path);
    await seedIfNeeded(disk.db, now: _at);
    disk.ledger = (await disk.db.select(disk.db.ledgers).get()).single.id;
    return disk;
  }

  Future<int> bill(int cents, {List<int> tags = const []}) =>
      BillRepository(db).createBill(
        ledgerId: ledger,
        type: BillType.expense,
        amountCents: cents,
        occurredAt: _at,
        tagIds: tags,
      );

  Future<int> tag(String name) =>
      TagRepository(db).createTag(ledgerId: ledger, name: name);

  /// 在对话里放一张待确认的卡片。
  Future<void> card(String name, Map<String, dynamic> args) async {
    final plan = await AgentActionExecutor(db).prepare(
      AgentAction(
        id: 'a',
        name: name,
        risk: agentActionRisk(name),
        arguments: args,
      ),
    );
    final msg = AssistantMessage(
      id: 1,
      fromUser: false,
      text: '待确认',
      createdAt: _at,
    )..actions = [AssistantAction(plan)];
    await db.customStatement(
      'INSERT INTO assistant_messages(id,body_json) VALUES(1,?)',
      [jsonEncode(msg.toJson())],
    );
  }

  /// 造数据结束：清空待推送队列，之后队列里的内容都来自被测操作。
  Future<Map<String, List<String>>> seal() async {
    await db.customStatement('DELETE FROM sync_outbox');
    final state = await dump();
    await db.close();
    return state;
  }

  Future<List<Map<String, dynamic>>> rows(String sql) async => [
    for (final r in await db.customSelect(sql).get()) r.data,
  ];

  Future<Map<String, List<String>>> dump() async => {
    for (final t in [..._ledgerTables, 'sync_outbox'])
      t: [for (final r in await rows('SELECT * FROM $t ORDER BY 1,2')) '$r'],
  };

  Map<String, dynamic> job(
    String op, {
    List<String> triggers = const [],
    int nth = 1,
    Map<String, dynamic> extra = const {},
  }) => {
    'db': path,
    'op': op,
    'triggers': triggers,
    'nth': nth,
    'hit': p.join(dir.path, 'hit'),
    'done': p.join(dir.path, 'done'),
    ...extra,
  };

  /// 重开文件（回滚日志在这里回放），先做 Z06 的两项检查。
  Future<void> reopen() async {
    db = openDisk(path);
    addTearDown(db.close);
    expect(
      (await rows('PRAGMA integrity_check')).map((r) => r.values.single),
      ['ok'],
      reason: 'Z06 integrity_check',
    );
    expect(
      await rows('PRAGMA foreign_key_check'),
      isEmpty,
      reason: 'Z06 foreign_key_check',
    );
  }
}

Future<({int code, String output})> _spawn(
  List<Map<String, dynamic>> jobs,
) async {
  final root = Platform.environment['FLUTTER_ROOT'];
  final process = await Process.start(
    root == null ? 'flutter' : p.join(root, 'bin', 'flutter'),
    ['test', '--no-pub', '--reporter', 'expanded', 'scenarios/kill_child.dart'],
    environment: {jobEnv: jsonEncode(jobs)},
  );
  final out = process.stdout.transform(utf8.decoder).join();
  final err = process.stderr.transform(utf8.decoder).join();
  final code = await process.exitCode.timeout(
    const Duration(minutes: 3),
    onTimeout: () {
      process.kill(ProcessSignal.sigkill); // 只停自己启动的这一个。
      return -1;
    },
  );
  return (code: code, output: '${await out}\n${await err}');
}

/// 启动子进程，确认它确实停在断点上被杀，然后重开账本。
Future<void> _kill(_Disk disk, Map<String, dynamic> job) async {
  final result = await _spawn([job]);
  final hit = File(job['hit'] as String);
  expect(hit.existsSync(), isTrue, reason: '没有走到断点\n${result.output}');
  expect(File(job['done'] as String).existsSync(), isFalse);
  expect(result.code, isNot(0));
  final child = hit.readAsStringSync();
  expect(Process.runSync('kill', ['-0', child]).exitCode, isNot(0));
  debugPrint(
    '子进程 $child 已杀，回滚日志残留=${File('${disk.path}-journal').existsSync()}',
  );
  await disk.reopen();
}

typedef _View = ({String card, List<String> logs, bool canUndo});

Future<_View> _view(_Disk disk, AssistantController ctl) async {
  final card = ctl.byId(1)!.actions.single;
  return (
    card: card.status.name,
    logs: [
      for (final l in await AgentActionExecutor(disk.db).recentLogs()) l.status,
    ],
    canUndo: card.canUndo,
  );
}

/// 重开后、用户还没再点之前：日志说完成当且仅当账本改了；卡片不能谎报完成。
void _restartConsistent(_View v, bool applied) {
  final reason = '重开后 卡片=${v.card} 日志=${v.logs} 账本已改=$applied';
  expect(v.logs.where((s) => s == 'done').length, applied ? 1 : 0, reason: reason);
  if (v.card == 'done') expect(applied, isTrue, reason: reason);
}

/// 卡片、日志、账本三处说法一致。[applied] 是账本里实际有没有这次修改。
void _consistent(_View v, bool applied) {
  final reason = '卡片=${v.card} 日志=${v.logs} 账本已改=$applied';
  expect(v.logs.where((s) => s == 'done').length, applied ? 1 : 0, reason: reason);
  expect(v.card == 'done', applied, reason: reason);
  if (applied) expect(v.canUndo, isTrue, reason: '已完成的操作应当还能撤销；$reason');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  // 同一个文件重开、两个连接同时开都是本文件故意做的。
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
  late Directory tmp;
  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('kill_');
    addTearDown(() => tmp.delete(recursive: true));
  });
  const timeout = Timeout(Duration(minutes: 5));

  // ---- 造数据 ----

  Future<(_Disk, int, Map<String, List<String>>)> refundCase(
    String name,
  ) async {
    final disk = await _Disk.create(tmp, name);
    final bill = await disk.bill(10000);
    await disk.card('refund.create', {'bill_id': bill, 'amount_cents': 1000});
    return (disk, bill, await disk.seal());
  }

  Future<(_Disk, int, Map<String, List<String>>)> undoCase(String name) async {
    final disk = await _Disk.create(tmp, name);
    final bill = await disk.bill(10000);
    await disk.card('refund.create', {'bill_id': bill, 'amount_cents': 1000});
    final c = await bootAssistant(disk.db);
    final ctl = c.read(assistantProvider.notifier);
    await ctl.confirmAction(1, 'a');
    await ctl.syncWithStorage();
    expect(ctl.byId(1)!.actions.single.status, AgentCardStatus.done);
    c.dispose();
    return (disk, bill, await disk.seal());
  }

  Future<(_Disk, List<int>, Map<String, List<String>>)> batchCase(
    String name,
    String field,
  ) async {
    final disk = await _Disk.create(tmp, name);
    final ids = [for (var i = 0; i < 3; i++) await disk.bill(10000)];
    final category = (await disk.rows(
      "SELECT name FROM categories WHERE parent_id IS NULL AND kind='expense' ORDER BY id LIMIT 1",
    )).single['name'];
    await disk.card('bill.batch_update', {
      'bill_ids': ids,
      'patch': field == 'category'
          ? {'category': category}
          : {'reimburse_status': 'done'},
    });
    return (disk, ids, await disk.seal());
  }

  /// create 只用标签；delete 删带两笔退款和三张图的账单；retag 换两个标签。
  Future<(_Disk, Map<String, dynamic>, Map<String, List<String>>)> repoCase(
    String name,
  ) async {
    final disk = await _Disk.create(tmp, name);
    final oldTags = [await disk.tag('橙子'), await disk.tag('团子')];
    final newTags = [await disk.tag('旅行'), await disk.tag('聚餐')];
    final bill = await disk.bill(10000, tags: oldTags);
    final attachments = AttachmentRepository(disk.db);
    Future<void> image(AttachmentOwnerType type, int owner, String sha) =>
        attachments.addAttachment(
          ownerType: type,
          ownerId: owner,
          sha256: sha,
          originalPath: 'media/originals/$sha.png',
          thumbPath: 'media/thumbs/$sha.jpg',
        );
    await image(AttachmentOwnerType.bill, bill, 'bill-image');
    for (var i = 0; i < 2; i++) {
      final refund = await RefundRepository(
        disk.db,
      ).addRefund(billId: bill, amountCents: 1000, occurredAt: _at);
      await image(AttachmentOwnerType.refund, refund, 'refund-image-$i');
    }
    return (
      disk,
      {'ledger': disk.ledger, 'bill': bill, 'tags': newTags},
      await disk.seal(),
    );
  }

  // ---- 对照 ----

  test('Z00 对照：不杀进程，各操作在子进程里正常写完', () async {
    final confirm = await refundCase('confirm');
    final undo = await undoCase('undo');
    final category = await batchCase('category', 'category');
    final reimburse = await batchCase('reimburse', 'reimburse');
    final create = await repoCase('create');
    final delete = await repoCase('delete');
    final retag = await repoCase('retag');
    final result = await _spawn([
      confirm.$1.job('confirm'),
      undo.$1.job('undo'),
      category.$1.job('confirm'),
      reimburse.$1.job('confirm'),
      create.$1.job('create', extra: create.$2),
      delete.$1.job('delete', extra: delete.$2),
      retag.$1.job('retag', extra: retag.$2),
    ]);
    expect(result.code, 0, reason: result.output);

    Future<int> count(_Disk disk, String sql) async =>
        (await disk.rows('SELECT count(*) AS n FROM $sql')).single['n'] as int;
    Future<void> card(_Disk disk, String status) async {
      final c = await bootAssistant(disk.db);
      final v = await _view(disk, c.read(assistantProvider.notifier));
      expect([v.card, v.logs], [
        status,
        [status],
      ]);
      c.dispose();
    }

    await confirm.$1.reopen();
    expect(await count(confirm.$1, 'refunds WHERE deleted_at IS NULL'), 1);
    expect(await count(confirm.$1, "sync_outbox WHERE table_name='refunds'"), 1);
    await card(confirm.$1, 'done');
    await undo.$1.reopen();
    expect(await count(undo.$1, 'refunds WHERE deleted_at IS NULL'), 0);
    await card(undo.$1, 'undone');
    await category.$1.reopen();
    expect(await count(category.$1, 'bills WHERE category_id IS NOT NULL'), 3);
    await card(category.$1, 'done');
    await reimburse.$1.reopen();
    expect(
      await count(reimburse.$1, "bills WHERE reimburse_status='done'"),
      3,
    );
    await card(reimburse.$1, 'done');
    await create.$1.reopen();
    expect(await count(create.$1, 'bills'), 2);
    expect(await count(create.$1, 'bill_tags WHERE deleted_at IS NULL'), 4);
    await delete.$1.reopen();
    for (final t in _ledgerTables) {
      expect(await count(delete.$1, '$t WHERE deleted_at IS NULL'), 0, reason: t);
    }
    await retag.$1.reopen();
    expect(await count(retag.$1, "bills WHERE note='橙子改过'"), 1);
    expect(await count(retag.$1, 'bill_tags WHERE deleted_at IS NULL'), 2);
  }, timeout: timeout);

  // ---- Z01 确认退款 ----

  for (final (name, triggers) in [
    ('卡片记为执行中之前', _cardSaved('executing')),
    ('意图日志写入后、退款插入前', ['BEFORE INSERT ON main.refunds']),
    ('退款已插入、提交前', ['AFTER INSERT ON main.refunds']),
    ('退款写完、日志标为完成之前', _logStatus('BEFORE', 'done')),
    ('日志完成后卡片保存之前', _cardSaved('done')),
  ]) {
    test('Z01 确认退款被杀：$name', () async {
      final (disk, bill, _) = await refundCase('y01');
      await _kill(disk, disk.job('confirm', triggers: triggers));
      final refunds = RefundRepository(disk.db);
      Future<int> count() async => (await refunds.getRefunds(bill)).length;
      Future<String> snapshot() async =>
          '账单=${await disk.rows('SELECT amount,rev FROM bills')} '
          '退款=${await count()} '
          '待推送=${await disk.rows('SELECT table_name FROM sync_outbox')} '
          '日志=${await disk.rows('SELECT status FROM ai_action_logs')} '
          "卡片=${await disk.rows("SELECT json_extract(body_json,'\$.actions[0].status') AS s FROM assistant_messages")}";
      debugPrint('Z01 $name 重开：${await snapshot()}');
      final bills = await disk.rows('SELECT amount,rev,deleted_at FROM bills');
      expect(bills, [
        {'amount': 10000, 'rev': 1, 'deleted_at': null},
      ]);
      final before = await count();
      expect(before, lessThanOrEqualTo(1));
      expect(
        await disk.rows(
          "SELECT 1 FROM sync_outbox WHERE table_name='refunds'",
        ),
        hasLength(before),
      );

      final c = await bootAssistant(disk.db);
      addTearDown(c.dispose);
      final ctl = c.read(assistantProvider.notifier);
      final restarted = await _view(disk, ctl);
      final restartedCount = await count();
      debugPrint(
        'Z01 $name 重建：卡片=${restarted.card} 日志=${restarted.logs} 退款=$restartedCount',
      );
      if (restarted.card == 'pending') {
        await ctl.confirmAction(1, 'a');
        await ctl.syncWithStorage();
      }
      final end = await _view(disk, ctl);
      final total = await count();
      debugPrint('Z01 $name 结束：卡片=${end.card} 日志=${end.logs} 退款=$total');
      expect(total, lessThanOrEqualTo(1), reason: '退款只能有一笔');
      if (restarted.card == 'pending') expect(total, 1);
      _restartConsistent(restarted, restartedCount == 1);
      _consistent(end, total == 1);
    }, timeout: timeout);
  }

  // ---- Z02 撤销退款 ----

  for (final (name, triggers) in [
    (
      '撤销写入后、事务提交前',
      ['AFTER UPDATE ON main.refunds WHEN NEW.deleted_at IS NOT NULL'],
    ),
    ('日志标为已撤销之前', _logStatus('BEFORE', 'undone')),
    ('日志撤销后卡片保存之前', _cardSaved('undone')),
  ]) {
    test('Z02 撤销退款被杀：$name', () async {
      final (disk, bill, state) = await undoCase('y02');
      await _kill(disk, disk.job('undo', triggers: triggers));
      final refunds = RefundRepository(disk.db);
      Future<int> count() async => (await refunds.getRefunds(bill)).length;
      final left = await count();
      final outbox = await disk.rows('SELECT table_name FROM sync_outbox');
      // 撤销没提交就整批原样；提交了就一定进了待推送队列。
      if (left == 1) {
        expect(await disk.dump(), state);
      } else {
        expect(outbox, [
          {'table_name': 'refunds'},
        ]);
      }
      final c = await bootAssistant(disk.db);
      addTearDown(c.dispose);
      final ctl = c.read(assistantProvider.notifier);
      final restarted = await _view(disk, ctl);
      debugPrint(
        'Z02 $name 重建：卡片=${restarted.card} 日志=${restarted.logs} 退款=$left 待推送=$outbox',
      );
      if (restarted.canUndo) {
        await ctl.undoAction(1, 'a');
        await ctl.syncWithStorage();
      }
      final end = await _view(disk, ctl);
      final total = await count();
      debugPrint('Z02 $name 结束：卡片=${end.card} 日志=${end.logs} 退款=$total');
      if (restarted.canUndo) expect(total, 0);
      expect(
        restarted.logs.single,
        left == 0 ? 'undone' : 'done',
        reason: '重开后日志要和账本一致；退款=$left',
      );
      final reason = '卡片=${end.card} 日志=${end.logs} 退款=$total';
      expect(
        [end.card, end.logs.single, total],
        total == 0 ? ['undone', 'undone', 0] : ['done', 'done', 1],
        reason: reason,
      );
    }, timeout: timeout);
  }

  // ---- Z03 批量修改 ----

  for (final (field, name, triggers, nth) in [
    ('category', '改分类，第二笔写入时', ['AFTER UPDATE ON main.bills'], 2),
    ('reimburse', '改报销，第二笔写入时', ['AFTER UPDATE ON main.bills'], 2),
    ('reimburse', '账单全部写完、日志完成之前', _logStatus('BEFORE', 'done'), 1),
  ]) {
    test('Z03 批量被杀：$name', () async {
      final (disk, _, state) = await batchCase('y03', field);
      await _kill(disk, disk.job('confirm', triggers: triggers, nth: nth));
      final changedSql = field == 'category'
          ? 'SELECT id FROM bills WHERE category_id IS NOT NULL'
          : "SELECT id FROM bills WHERE reimburse_status='done'";
      Future<int> changed() async => (await disk.rows(changedSql)).length;
      final first = await changed();
      final outbox = (await disk.rows('SELECT * FROM sync_outbox')).length;
      debugPrint('Z03 $name 重开：已改=$first/3 待推送=$outbox');
      expect(first, anyOf(0, 3), reason: '批量只能全改或全不改');
      if (first == 0) expect(await disk.dump(), state);

      final c = await bootAssistant(disk.db);
      addTearDown(c.dispose);
      final ctl = c.read(assistantProvider.notifier);
      final restarted = await _view(disk, ctl);
      final restartedCount = await changed();
      debugPrint('Z03 $name 重建：卡片=${restarted.card} 日志=${restarted.logs}');
      if (restarted.card == 'pending') {
        await ctl.confirmAction(1, 'a');
        await ctl.syncWithStorage();
      }
      final end = await _view(disk, ctl);
      final total = await changed();
      debugPrint('Z03 $name 结束：卡片=${end.card} 日志=${end.logs} 已改=$total/3');
      expect(total, anyOf(0, 3));
      if (restarted.card == 'pending') expect(total, 3);
      // 重复执行会让版本号多走一步。
      expect(
        (await disk.rows('SELECT rev FROM bills')).map((r) => r['rev']),
        everyElement(total == 3 ? 2 : 1),
      );
      _restartConsistent(restarted, restartedCount == 3);
      _consistent(end, total == 3);
    }, timeout: timeout);
  }

  // ---- Z04 仓储直接写入 ----

  for (final (op, name, triggers, nth) in [
    ('create', '账单行插入后、标签之前', ['AFTER INSERT ON main.bills'], 1),
    ('create', '第二个标签插入后', ['AFTER INSERT ON main.bill_tags'], 2),
    ('delete', '第二笔退款软删后', ['AFTER UPDATE ON main.refunds'], 2),
    ('delete', '账单行软删后、提交前', ['AFTER UPDATE ON main.bills'], 1),
    ('retag', '旧标签已撤、第一个新标签插入后', ['AFTER INSERT ON main.bill_tags'], 1),
  ]) {
    test('Z04 $op 被杀：$name', () async {
      final (disk, extra, state) = await repoCase('y04');
      await _kill(
        disk,
        disk.job(op, triggers: triggers, nth: nth, extra: extra),
      );
      // 事务还没提交，所有表和待推送队列都应原样。
      expect(await disk.dump(), state);
      expect(state['sync_outbox'], isEmpty);
    }, timeout: timeout);
  }

  // ---- Z07 升级 ----

  test('Z07 旧库升级到一半被杀：版本和表结构原样，重开能升完', () async {
    final disk = _Disk(await Directory(p.join(tmp.path, 'z07')).create());
    File('test/fixtures/ledger_v2.sqlite').copySync(disk.path);
    Map<String, Object?> state() {
      final raw = sqlite3.open(disk.path);
      try {
        return {
          'version': raw.userVersion,
          'schema': raw.select('SELECT name, sql FROM sqlite_master ORDER BY name').rows,
          'bills': raw.select('SELECT * FROM bills ORDER BY id').rows,
        };
      } finally {
        raw.close();
      }
    }

    final before = state();
    expect(before['version'], 2);
    // v5 回填账户时账单第一次被改写，此前已经建了表、加了列。
    final job = disk.job('upgrade', extra: {
      'setup': ['CREATE TEMP TRIGGER kill_0 BEFORE UPDATE ON main.bills BEGIN SELECT die(); END'],
    });
    final result = await _spawn([job]);
    expect(File(job['hit'] as String).existsSync(), isTrue, reason: result.output);
    expect(File(job['done'] as String).existsSync(), isFalse);
    expect(result.code, isNot(0));
    expect(state(), before);

    await disk.reopen();
    expect((await disk.rows('PRAGMA user_version')).single.values.single, disk.db.schemaVersion);
    expect(await disk.rows('SELECT 1 FROM moments'), isEmpty);
    expect(await disk.rows('SELECT 1 FROM bills WHERE excluded = 0 AND main_uuid IS NULL'), hasLength(2));
    expect(await disk.rows('SELECT 1 FROM bills WHERE account_id IS NOT NULL'), isNotEmpty);
    expect(await disk.rows('SELECT 1 FROM refunds'), hasLength(1));
    expect(await disk.rows('SELECT 1 FROM attachments'), hasLength(1));
  }, timeout: timeout);

  // ---- Z05 两个连接 ----

  test('Z05 两个连接交错读可退金额再写退款，合计不能超过实付', () async {
    final disk = await _Disk.create(tmp, 'y05');
    final bill = await disk.bill(10000);
    await disk.seal();

    // 两边都读完可退金额、走到插入时才放行。一边根本进不来（先拿了写锁或
    // 直接报忙）时，另一边等一秒后自己继续。
    final gate = _Gate();
    final dbs = [
      for (var i = 0; i < 2; i++)
        AppDatabase(
          openDisk(disk.path).executor.interceptWith(gate),
          deviceId: 'kill-test-$i',
        ),
    ];
    for (final db in dbs) {
      addTearDown(db.close);
      await db.customSelect('SELECT 1').get();
    }
    for (final pragma in [
      'journal_mode',
      'busy_timeout',
      'synchronous',
      'foreign_keys',
    ]) {
      final row = await dbs.first.customSelect('PRAGMA $pragma').getSingle();
      debugPrint('Z05 PRAGMA $pragma=${row.data.values.single}');
    }
    gate.armed = true;
    final results = await Future.wait([
      for (final db in dbs)
        RefundRepository(db)
            .addRefund(billId: bill, amountCents: 8000, occurredAt: _at)
            .then((_) => 'ok', onError: (Object e) => '$e'.split('\n').first),
    ]);
    await disk.reopen();
    final refunds = await RefundRepository(disk.db).getRefunds(bill);
    final total = refunds.fold<int>(0, (sum, r) => sum + r.amount);
    debugPrint('Z05 结果=$results 退款合计=$total');
    expect(total, lessThanOrEqualTo(10000));
    expect(refunds.length, results.where((r) => r == 'ok').length);
  });
}

/// 让两个连接的退款插入在双方都读过之后才执行。
class _Gate extends QueryInterceptor {
  bool armed = false;
  int _arrived = 0;
  final _both = Completer<void>();

  @override
  Future<int> runInsert(
    QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) async {
    if (armed && statement.contains('"refunds"')) {
      if (++_arrived == 2) _both.complete();
      await _both.future.timeout(const Duration(seconds: 1), onTimeout: () {});
    }
    return executor.runInsert(statement, args);
  }
}
