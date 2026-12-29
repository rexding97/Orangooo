import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:drift/drift.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../core/utils/money.dart';
import '../data/database/app_database.dart';
import '../data/database/tables.dart';
import '../data/repositories/bill_repository.dart';
import '../data/repositories/budget_repository.dart';
import '../data/repositories/edit_conflict.dart';
import '../data/repositories/ledger_repository.dart';
import '../data/repositories/refund_repository.dart';
import 'agent_app_actions.dart';
import 'agent_bill_actions.dart';
import 'agent_config_actions.dart';
import 'ai_preferences.dart';
import 'ai_rule_service.dart';
import 'ai_time.dart';
import 'assistant_api.dart';
import 'assistant_app.dart';
import 'assistant_query_runner.dart';
import 'import/import_workspace.dart';

/// 设置页只展示这些字段，避免加载大批量操作的参数和撤销快照。
typedef AgentLogSummary = ({String name, String status, String error, DateTime createdAt});

/// Agent 动作业务校验失败（参数错误、对象不存在、超过可退金额等）。
class AgentActionException implements Exception {
  const AgentActionException(this.message);
  final String message;
  @override
  String toString() => message;
}

/// 读取助手参数里的整数。`12`、`12.0`、`"12"` 都可以；`12.9`、`"12.9"` 返回 null，不能截断。
int? readAgentInt(Object? raw) {
  if (raw is int) return raw;
  if (raw is double) {
    if (!raw.isFinite || raw != raw.truncateToDouble()) return null;
    if (raw < -9223372036854775808.0 || raw >= 9223372036854775808.0) return null;
    return raw.toInt();
  }
  if (raw is String) return int.tryParse(raw.trim());
  return null;
}

/// 同 [readAgentInt]，不是整数时用中文说明是哪个参数。
int requireAgentInt(Object? raw, String what) =>
    readAgentInt(raw) ?? (throw AgentActionException('$what必须是整数'));

class AgentObservation {
  const AgentObservation({
    required this.action,
    required this.summary,
    this.data = const {},
    this.error,
  });

  final String action;
  final String summary;
  final Map<String, dynamic> data;
  final String? error;

  Map<String, dynamic> toJson() => {
        'action': action,
        'summary': summary,
        if (data.isNotEmpty) 'data': data,
        if (error != null) 'error': error,
      };
}

class AgentDiffLine {
  const AgentDiffLine(this.label, this.before, this.after);
  final String label;
  final String before;
  final String after;

  Map<String, dynamic> toJson() => {
        'label': label,
        'before': before,
        'after': after,
      };
}

/// 写操作确认卡：预览 + 归一化后的参数（模型不能直接改）。
class AgentPreparedAction {
  const AgentPreparedAction({
    required this.action,
    required this.summary,
    required this.preview,
    required this.diff,
    required this.normalized,
    this.warning = '',
    this.canUndo = true,
    this.direct = false,
    this.location = '',
  });

  final AgentAction action;

  /// 卡片标题，例如「修改账单」。
  final String summary;

  /// 简短说明 / 影响范围。
  final String preview;
  final List<AgentDiffLine> diff;

  /// 本地执行所需的归一化参数与旧值快照。
  final Map<String, dynamic> normalized;
  final String warning;
  final bool canUndo;

  /// 不用确认，直接做。由手机按内容判断，AI 说了不算；只给改错了也没损失的事。
  final bool direct;

  /// 要打开的页面地址；空表示不是打开页面。
  final String location;

  /// 批量修改 / 删除涉及的账单；其他动作为空。
  List<int> get billIds => [
        for (final id in (action.arguments['bill_ids'] as List? ?? const []))
          ?readAgentInt(id),
      ];

  Map<String, dynamic> toPreviewJson() => {
        'summary': summary,
        'preview': preview,
        'diff': [for (final d in diff) d.toJson()],
        'warning': warning,
        'can_undo': canUndo,
        if (location.isNotEmpty) 'location': location,
      };
}

class AgentExecution {
  const AgentExecution({
    required this.cardSummary,
    required this.observationSummary,
    required this.undo,
    this.observationData = const {},
  });

  final String cardSummary;
  final String observationSummary;
  final Map<String, dynamic> undo;
  final Map<String, dynamic> observationData;
}

/// 撤销快照已经不在了（太久的记录清掉了内容）。
class AgentUndoExpired extends AgentActionException {
  const AgentUndoExpired() : super('这一步太久了，撤销记录已经清掉');
}

/// [AgentActionExecutor.executeLogged] 的结果。
class AgentRun {
  const AgentRun({required this.resultText, this.logId, this.undo, this.duplicate = false});

  final String resultText;
  final int? logId;
  final Map<String, dynamic>? undo;

  /// 以前已经做过，这次没再改。
  final bool duplicate;
}

/// 账本 Agent 的本地 Action Registry：
/// - 只读动作（bill.find / bill.query）直接执行；
/// - 写动作先经 [prepare] 生成 diff/确认卡，用户确认后才 [execute]，并用 undo 快照撤销。
class AgentActionExecutor {
  AgentActionExecutor(
    this.db, {
    this.prefs,
    this.owner = '',
    this.registerSet,
    this.resolveSet,
    this.fileOf,
    this.saveImport,
    this.app,
  });

  /// 改 App 设置、看状态用；只操作账本时可以不给。
  final AssistantApp? app;

  final AppDatabase db;
  final SharedPreferences? prefs;

  /// 当前登录的用户名：规则和「我的要求」存在谁名下。
  final String owner;

  /// 查询结果登记成「一组账单」，返回编号；之后的写动作可以直接指它。
  final String Function(AssistantQuery query, AssistantRangeResult range)? registerSet;
  final List<int>? Function(String id)? resolveSet;

  /// 对话里的账单文件。
  final ImportWorkspace? Function(String id)? fileOf;
  final Future<List<int>> Function(ImportWorkspace file)? saveImport;

  /// 一次最多动多少笔。撤销要给每笔留一份旧值，再多就太大了。
  static const maxBatchBills = 1000;
  static const defaultAccountKey = 'default_account_id_v1';

  /// 没说用哪个账户时记到哪：设过默认的用它，没设过用第一个。
  static Account? defaultAccountOf(SharedPreferences prefs, List<Account> accounts) {
    final active = accounts.where((a) => !a.archived);
    final id = prefs.getInt(defaultAccountKey);
    return active.where((a) => a.id == id).firstOrNull ?? active.firstOrNull;
  }

  /// 只写本账本数据库的动作，可以和操作日志放进同一个事务。
  /// 会写文件或本机设置、联网、切账本的不能放进来（会卡死，或者回滚不掉）；没列出的都按这类处理。
  static const _atomic = {
    'bill.update',
    'bill.batch_update',
    'bill.delete',
    'bill.images',
    'refund.create',
    'refund.update',
    'refund.delete',
    'reimburse.update',
    'budget.set',
    'memory.add',
    'memory.remove',
    'prompt.set',
    'config.update',
  };

  /// 撤销时只写本账本数据库的；导入要存图片，撤销导入只是删账单。
  static const _atomicUndo = {..._atomic, 'import.preview'};

  /// 预览 JSON 里的标记：这条日志没写成 done，就说明账本也没改。
  static const _atomicMark = 'atomic';

  static const unfinishedText = '上次没做完，先看看账本里有没有生效；没有的话重新说一次';

  // ---------------------------------------------------------------------------
  // 日志 / 幂等
  // ---------------------------------------------------------------------------

  String argsHash(AgentAction action) {
    final raw = jsonEncode(action.arguments, toEncodable: (v) => v.toString());
    return sha256.convert(utf8.encode('${action.name}|$raw')).toString();
  }

  Future<AiActionLog?> findDoneLog({
    required String messageId,
    required String actionId,
    required String argsHash,
  }) {
    return (db.select(db.aiActionLogs)
          ..where((l) =>
              l.messageId.equals(messageId) &
              l.actionId.equals(actionId) &
              l.argsHash.equals(argsHash) &
              l.status.equals('done'))
          ..orderBy([(l) => OrderingTerm.desc(l.id)])
          ..limit(1))
        .getSingleOrNull();
  }

  Future<AiActionLog?> getLog(int id) {
    return (db.select(db.aiActionLogs)..where((l) => l.id.equals(id)))
        .getSingleOrNull();
  }

  Future<List<AgentLogSummary>> readRecentLogSummaries({int limit = 20}) async {
    final log = db.aiActionLogs;
    final rows = await (db.selectOnly(log)
          ..addColumns([log.name, log.status, log.error, log.createdAt])
          ..orderBy([OrderingTerm.desc(log.id)])
          ..limit(limit))
        .get();
    return [
      for (final row in rows)
        (name: row.read(log.name)!, status: row.read(log.status)!,
         error: row.read(log.error)!, createdAt: row.read(log.createdAt)!),
    ];
  }

  Future<List<AiActionLog>> recentLogs({int limit = 200}) {
    return (db.select(db.aiActionLogs)
          ..orderBy([(l) => OrderingTerm.desc(l.id)])
          ..limit(limit))
        .get();
  }

  Future<int> createLog({
    required String messageId,
    required AgentAction action,
    required String argsHash,
    required String previewJson,
  }) async {
    final id = await db.into(db.aiActionLogs).insert(
          AiActionLogsCompanion.insert(
            messageId: messageId,
            actionId: action.id,
            name: action.name,
            risk: action.risk,
            argsJson: Value(jsonEncode(action.arguments)),
            argsHash: argsHash,
            previewJson: Value(previewJson),
            createdAt: DateTime.now(),
          ),
        );
    await _trimLogs();
    return id;
  }

  /// 最近 200 条完整保留。更早的，聊天里那张卡还在的话留一条防重复的凭据，
  /// 内容清空（preview/undo 里可能有备注、商户）；其余删掉。
  Future<void> _trimLogs() async {
    const older = 'id NOT IN (SELECT id FROM ai_action_logs ORDER BY id DESC LIMIT 200)';
    await db.customStatement(
      'DELETE FROM ai_action_logs WHERE $older AND NOT ('
      // 没结果的只留「可能已经生效」的那种。
      "(status IN ('done', 'undone') OR (status = 'pending' AND instr(preview_json, '\"$_atomicMark\":true') = 0)) "
      // 和 AssistantMessage.logKey 对应。
      "AND message_id IN (SELECT 'msg_' || json_extract(body_json, '\$.at') || '_' || id "
      'FROM assistant_messages WHERE json_valid(body_json)))',
    );
    await db.customStatement(
      "UPDATE ai_action_logs SET args_json = '{}', preview_json = '{}', undo_json = '{}' WHERE $older",
    );
  }

  /// 这张卡对应的日志：有做成过（或撤销过）的取最新那条，否则取最新一条。
  Future<AiActionLog?> findActionLog({required String messageId, required String actionId}) async {
    final logs = await (db.select(db.aiActionLogs)
          ..where((l) => l.messageId.equals(messageId) & l.actionId.equals(actionId))
          ..orderBy([(l) => OrderingTerm.desc(l.id)]))
        .get();
    return logs.where((l) => l.status == 'done' || l.status == 'undone').firstOrNull ?? logs.firstOrNull;
  }

  /// 没做完、而且账本可能已经改了：不能自动重做。
  bool isUnfinished(AiActionLog log) =>
      log.status == 'pending' && !log.previewJson.contains('"$_atomicMark":true');

  /// 这条消息里，日志已经占掉、不能给 [action] 用的编号。
  /// 同编号同内容且做成了（或没结果）的不算：那是同一个操作，要靠它防重复。
  Future<Set<String>> takenActionIds(String messageId, AgentAction action) async {
    final logs = await (db.select(db.aiActionLogs)
          ..where((l) => l.messageId.equals(messageId))
          ..orderBy([(l) => OrderingTerm.asc(l.id)]))
        .get();
    final latest = {for (final l in logs) l.actionId: l};
    final hash = argsHash(action);
    return {
      for (final l in latest.values)
        if (l.argsHash != hash || (l.status != 'done' && l.status != 'pending')) l.actionId,
    };
  }

  /// 撤销快照；清掉了或本来就没有时是 null。
  Map<String, dynamic>? undoOf(AiActionLog log) {
    final raw = jsonDecode(log.undoJson);
    return raw is Map && raw.isNotEmpty ? Map<String, dynamic>.from(raw) : null;
  }

  AgentRun _ran(AiActionLog log) => AgentRun(
        resultText: '这笔操作已经执行过了，没有重复修改。',
        logId: log.id,
        undo: undoOf(log),
        duplicate: true,
      );

  /// 执行并记日志。同一张卡（消息 + 动作编号）最多生效一次，挑过账单、参数变了也一样。
  /// 只写数据库的动作和日志一起提交，要么都有要么都没有；其他动作执行前的 pending 日志就是记号。
  Future<AgentRun> executeLogged(AgentPreparedAction prep, {required String messageId}) async {
    final action = prep.action;
    // 打开页面、立即同步这类没有改动内容，不记进「助手最近的修改」。
    if (!prep.canUndo && prep.direct) {
      final exec = await execute(prep);
      return AgentRun(resultText: exec.cardSummary, undo: exec.undo);
    }
    Future<AiActionLog?> find() => findActionLog(messageId: messageId, actionId: action.id);
    final last = await find();
    if (last != null) {
      if (last.status == 'done') return _ran(last);
      if (isUnfinished(last)) throw const AgentActionException(unfinishedText);
      if (last.status == 'pending') await markLogFailed(last.id, '上次中断，账本没有改');
    }
    final atomic = _atomic.contains(action.name);
    final id = await createLog(
      messageId: messageId,
      action: action,
      argsHash: argsHash(action),
      previewJson: jsonEncode({...prep.toPreviewJson(), if (atomic) _atomicMark: true}),
    );
    Future<void> failed(Object e) async {
      try {
        await markLogFailed(id, '$e');
      } catch (_) {
        // 记不下来就算了，要报的是原来的错误。
      }
    }

    if (atomic) {
      try {
        return await db.transaction(() async {
          final done = await find();
          if (done?.status == 'done') {
            await markLogFailed(id, '重复提交，没有执行');
            return _ran(done!);
          }
          final exec = await execute(prep);
          await markLogDone(id, jsonEncode(exec.undo));
          return AgentRun(resultText: exec.cardSummary, logId: id, undo: exec.undo);
        });
      } catch (e) {
        await failed(e);
        rethrow;
      }
    }
    final AgentExecution exec;
    try {
      exec = await execute(prep);
    } catch (e) {
      await failed(e);
      rethrow;
    }
    try {
      await markLogDone(id, jsonEncode(exec.undo));
    } catch (_) {
      // 已经生效了，不能说成失败；日志留着 pending，重启后也不会重做。
      return AgentRun(
        resultText: prep.canUndo ? '${exec.cardSummary}（操作记录没存上，这一步撤销不了）' : exec.cardSummary,
        logId: id,
      );
    }
    return AgentRun(resultText: exec.cardSummary, logId: id, undo: exec.undo);
  }

  /// 按日志里的快照撤销；只写数据库的，撤销和日志一起提交。
  Future<String> undoLogged(int logId) async {
    Future<AiActionLog> read() async => await getLog(logId) ?? (throw const AgentUndoExpired());
    final first = await read();
    Future<String> run(AiActionLog log) async {
      if (log.status == 'undone') return '这一步已经撤销过了';
      final snapshot = log.status == 'done' ? undoOf(log) : null;
      if (snapshot == null) throw const AgentUndoExpired();
      final result = await undo(snapshot, doneAt: log.executedAt);
      try {
        await markLogUndone(logId);
      } catch (_) {
        // 事务里的要一起回滚；外面的已经撤销了，照实说。
        if (_atomicUndo.contains(snapshot['action'])) rethrow;
      }
      return result;
    }

    return _atomicUndo.contains(undoOf(first)?['action'])
        ? db.transaction(() async => run(await read()))
        : run(first);
  }

  Future<void> markLogDone(int id, String undoJson) async {
    await (db.update(db.aiActionLogs)..where((l) => l.id.equals(id))).write(
      AiActionLogsCompanion(
        status: const Value('done'),
        undoJson: Value(undoJson),
        executedAt: Value(DateTime.now()),
        error: const Value(''),
      ),
    );
  }

  Future<void> markLogFailed(int id, String error) async {
    await (db.update(db.aiActionLogs)..where((l) => l.id.equals(id))).write(
      AiActionLogsCompanion(
        status: const Value('failed'),
        error: Value(error),
      ),
    );
  }

  Future<void> markLogUndone(int id) async {
    await (db.update(db.aiActionLogs)..where((l) => l.id.equals(id))).write(
      AiActionLogsCompanion(
        status: const Value('undone'),
        undoneAt: Value(DateTime.now()),
      ),
    );
  }

  // ---------------------------------------------------------------------------
  // 公共辅助
  // ---------------------------------------------------------------------------

  Future<int> _ledgerId() async {
    final ledger = await LedgerRepository(db).getDefaultLedger();
    return ledger.id;
  }

  Future<Map<String, dynamic>> _lookupNames() async {
    final categories = await (db.select(db.categories)
          ..where((c) => c.deletedAt.isNull()))
        .get();
    final tagRows = await (db.select(db.tags)..where((t) => t.deletedAt.isNull())).get();
    final accountRows =
        await (db.select(db.accounts)..where((a) => a.deletedAt.isNull())).get();
    final memberRows =
        await (db.select(db.members)..where((m) => m.deletedAt.isNull())).get();
    final catById = {for (final c in categories) c.id: c};
    String catPath(Category? c) {
      if (c == null) return '未分类';
      if (c.parentId == null) return c.name;
      final parent = catById[c.parentId];
      return parent == null ? c.name : '${parent.name}/${c.name}';
    }

    return {
      'categories': categories,
      'tags': tagRows,
      'accounts': accountRows,
      'members': memberRows,
      'catById': catById,
      'catPath': catPath,
      'tagById': {for (final t in tagRows) t.id: t},
      'accountById': {for (final a in accountRows) a.id: a},
      'memberById': {for (final m in memberRows) m.id: m},
    };
  }

  Category? _findCategory(Map<String, dynamic> look, String raw) {
    final categories = look['categories'] as List<Category>;
    final value = raw.trim().replaceAll('／', '/');
    if (value.isEmpty) return null;
    final parts = value.split('/').map((s) => s.trim()).where((s) => s.isNotEmpty).toList();
    if (parts.length >= 2) {
      for (final top in categories.where((c) => c.parentId == null)) {
        if (top.name != parts.first) continue;
        for (final child in categories) {
          if (child.parentId == top.id && child.name == parts[1]) return child;
        }
      }
    }
    for (final c in categories) {
      if (c.parentId == null && c.name == parts.last) return c;
    }
    for (final c in categories) {
      if (c.name == parts.last) return c;
    }
    return null;
  }

  String _catPath(Map<String, dynamic> look, int? id) {
    if (id == null) return '未分类';
    final catById = look['catById'] as Map<int, Category>;
    return (look['catPath'] as String Function(Category?))(catById[id]);
  }

  String _accountNameOf(Map<String, dynamic> look, Bill b) {
    final accounts = look['accountById'] as Map<int, Account>;
    return (b.accountId != null ? accounts[b.accountId]?.name : null) ?? b.account;
  }

  String _typeLabel(BillType t) => switch (t) {
        BillType.expense => '支出',
        BillType.income => '收入',
        BillType.transfer => '转账',
      };

  String _reimburseLabel(ReimburseStatus s) => switch (s) {
        ReimburseStatus.none => '不报销',
        ReimburseStatus.pending => '待报销',
        ReimburseStatus.done => '已报销',
      };

  String _dateTimeText(DateTime d) {
    String two(int n) => n.toString().padLeft(2, '0');
    return '${d.year}-${two(d.month)}-${two(d.day)} ${two(d.hour)}:${two(d.minute)}';
  }

  /// 要写进账单的分类、账户、成员、标签已经删掉时返回是哪一样；都还在返回 null。
  Future<String?> _goneTarget({
    int? categoryId,
    int? accountId,
    int? memberId,
    Iterable<int> tagIds = const [],
  }) async {
    if (categoryId != null &&
        await (db.select(db.categories)..where((c) => c.id.equals(categoryId) & c.deletedAt.isNull()))
                .getSingleOrNull() ==
            null) {
      return '分类';
    }
    if (accountId != null &&
        await (db.select(db.accounts)..where((a) => a.id.equals(accountId) & a.deletedAt.isNull()))
                .getSingleOrNull() ==
            null) {
      return '账户';
    }
    if (memberId != null &&
        await (db.select(db.members)..where((m) => m.id.equals(memberId) & m.deletedAt.isNull()))
                .getSingleOrNull() ==
            null) {
      return '成员';
    }
    final wanted = tagIds.toSet();
    if (wanted.isNotEmpty) {
      final found = await (db.select(db.tags)..where((t) => t.id.isIn(wanted) & t.deletedAt.isNull())).get();
      if (found.length < wanted.length) return '标签';
    }
    return null;
  }

  Future<Budget?> _budgetOf(int ledgerId, BudgetPeriod period, int? categoryId) {
    return (db.select(db.budgets)
          ..where((b) =>
              b.ledgerId.equals(ledgerId) &
              b.period.equals(period.name) &
              b.deletedAt.isNull() &
              (categoryId == null ? b.categoryId.isNull() : b.categoryId.equals(categoryId)))
          ..limit(1))
        .getSingleOrNull();
  }

  Map<String, dynamic> _billSnapshot(Bill b, List<int> tagIds) => {
        'id': b.id,
        'uuid': b.uuid,
        'rev': b.rev,
        'type': b.type.name,
        'amount_cents': b.amount,
        'category_id': b.categoryId,
        'account_id': b.accountId,
        'account': b.account,
        'occurred_at': b.occurredAt.millisecondsSinceEpoch,
        'note': b.note,
        'merchant': b.merchant,
        'title': b.title,
        'member_id': b.memberId,
        'original_amount_cents': b.originalAmount,
        'discount_cents': b.discountAmount,
        'tag_ids': tagIds,
        'reimburse_status': b.reimburseStatus.name,
        'reimbursed_amount': b.reimbursedAmount,
        'reimbursed_at': b.reimbursedAt?.millisecondsSinceEpoch,
        'reimburse_note': b.reimburseNote,
      };

  Future<List<int>> _billTagIds(int billId) async {
    final rows = await (db.select(db.billTags)
          ..where((bt) => bt.billId.equals(billId) & bt.deletedAt.isNull()))
        .get();
    return [for (final r in rows) r.tagId];
  }

  String _billTitleOf(Map<String, dynamic> look, Bill b) {
    final catById = look['catById'] as Map<int, Category>;
    final path = _catPath(look, b.categoryId);
    final name = b.title.trim().isNotEmpty
        ? b.title.trim()
        : (b.categoryId == null ? path : (catById[b.categoryId]?.name ?? path));
    return name;
  }

  // ---------------------------------------------------------------------------
  // 只读动作
  // ---------------------------------------------------------------------------

  Future<AgentObservation> runRead(AgentAction action) async {
    switch (action.name) {
      case 'bill.find':
        return _runBillFind(action);
      case 'bill.query':
        return _runBillQuery(action);
      case 'bill.get':
        return runBillGet(action);
      case 'config.get':
        return runConfigGet(action);
      case 'app.get':
        return runAppGet(action);
      default:
        throw AgentActionException('动作 ${action.name} 不是只读动作');
    }
  }

  Future<AgentObservation> _runBillFind(AgentAction action) async {
    final args = action.arguments;
    DateTime? dateArg(String key) {
      final raw = args[key];
      if (raw == null || '$raw'.trim().isEmpty) return null;
      return AssistantRange.parseDay(raw) ??
          (throw AgentActionException('$key 日期无效：$raw，要写成真实存在的 YYYY-MM-DD'));
    }

    final from = dateArg('date_from');
    final to = dateArg('date_to');
    if (from != null && to != null && from.isAfter(to)) {
      throw const AgentActionException('日期范围不正确：date_from 不能晚于 date_to');
    }
    for (final key in const ['min_amount_cents', 'max_amount_cents']) {
      final raw = args[key];
      if (raw != null && raw != 0 && readAgentInt(raw) == null) {
        throw AgentActionException('$key 必须是整数（分）');
      }
    }
    final all = AssistantRange.all();
    final limitRaw = args['limit'];
    final limit = (limitRaw == null ? 8 : requireAgentInt(limitRaw, 'limit')).clamp(1, 20);
    final query = AssistantQuery.fromJson({...args, 'type': 'all'}).copyWith(
      ranges: [
        from == null && to == null
            ? all
            : AssistantRange(
                label: '查找',
                start: from == null ? all.start : DateTime(from.year, from.month, from.day),
                end: to == null ? all.end : DateTime(to.year, to.month, to.day),
              ),
      ],
    );
    final range = ((await _query(query)).payload['ranges'] as List).single as Map<String, dynamic>;
    final bills = range['bills'] as List;
    final total = (range['summary'] as Map)['count'] as int;
    final shown = bills.take(limit).toList();
    return AgentObservation(
      action: action.name,
      summary: '找到 $total 笔账单${total > shown.length ? '，返回前 ${shown.length} 笔' : ''}',
      data: {
        if (range['set'] != null) 'set': range['set'],
        'total': total,
        'bills': shown,
        if (shown.isEmpty) 'hint': '没有符合条件的账单；请检查筛选条件，不要编造账单。',
      },
    );
  }

  Future<AssistantQueryResult> _query(AssistantQuery query) async {
    final register = registerSet;
    try {
      return await runAssistantQuery(
        db,
        query,
        setIdOf: register == null ? null : (range) => register(query, range),
      );
    } on AssistantQueryException catch (e) {
      throw AgentActionException(e.message);
    }
  }

  Future<AgentObservation> _runBillQuery(AgentAction action) async {
    final rawRanges = action.arguments['ranges'];
    if (rawRanges != null && rawRanges is! List) {
      throw const AgentActionException('ranges 要写成数组');
    }
    for (final raw in (rawRanges as List? ?? const [])) {
      if (raw is! Map) {
        throw const AgentActionException('ranges 每一项要写成 {label,start,end}');
      }
      final json = Map<String, dynamic>.from(raw);
      if (AssistantRange.fromJson(json) == null) {
        throw AgentActionException(
          '日期范围无效：${json['start']} 到 ${json['end']}；日期要写成真实存在的 YYYY-MM-DD，开始不能晚于结束',
        );
      }
    }
    for (final key in const ['min_amount_cents', 'max_amount_cents']) {
      final raw = action.arguments[key];
      if (raw != null && raw != 0 && readAgentInt(raw) == null) {
        throw AgentActionException('$key 必须是整数（分）');
      }
    }
    var query = AssistantQuery.fromJson(action.arguments);
    if (query.ranges.isEmpty) query = query.copyWith(ranges: [AssistantRange.all()]);
    final result = await _query(query);
    return AgentObservation(
      action: action.name,
      summary: '查询完成（${result.filtersText}）',
      data: Map<String, dynamic>.from(result.payload),
    );
  }

  /// 写动作指向的账单：`set` / `sets`（之前查到的组）加上 `bill_ids`，去掉 `exclude_ids`。
  List<int> _targetIds(Map<String, dynamic> args, String what) {
    int toId(Object? raw) {
      final id = readAgentInt(raw);
      if (id == null) throw const AgentActionException('bill_ids 里只能是整数编号');
      return id;
    }

    final ids = <int>{};
    for (final raw in [args['set'], ...(args['sets'] is List ? args['sets'] as List : const [])]) {
      final name = '${raw ?? ''}'.trim();
      if (name.isEmpty) continue;
      final found = resolveSet?.call(name);
      if (found == null) throw AgentActionException('没有「$name」这组账单，请先查一次');
      ids.addAll(found);
    }
    if (args['bill_ids'] is List) ids.addAll((args['bill_ids'] as List).map(toId));
    if (args['exclude_ids'] is List) ids.removeAll((args['exclude_ids'] as List).map(toId));
    if (ids.isEmpty) throw AgentActionException('没有要$what的账单');
    if (ids.length > maxBatchBills) {
      throw AgentActionException('一次最多$what $maxBatchBills 笔账单，请缩小范围');
    }
    return ids.toList();
  }

  /// 把「s1 这一组」换成具体的账单，确认卡之后就不再依赖对话里的编号。
  AgentAction _withBills(AgentAction action, List<Bill> bills) => AgentAction(
        id: action.id,
        name: action.name,
        risk: action.risk,
        summary: action.summary,
        arguments: {
          for (final e in action.arguments.entries)
            if (!const ['set', 'sets', 'exclude_ids', 'bill_ids'].contains(e.key)) e.key: e.value,
          'bill_ids': [for (final b in bills) b.id],
        },
      );

  Future<Map<int, List<int>>> _tagIdsOf(List<int> billIds) async {
    final out = <int, List<int>>{};
    // SQLite 一条语句能带的参数有上限，分批读。
    final rows = [
      for (var i = 0; i < billIds.length; i += 10000)
        ...await (db.select(db.billTags)
              ..where((bt) => bt.billId.isIn(billIds.skip(i).take(10000)) & bt.deletedAt.isNull()))
            .get(),
    ];
    for (final r in rows) {
      out.putIfAbsent(r.billId, () => []).add(r.tagId);
    }
    return out;
  }

  // ---------------------------------------------------------------------------
  // 写动作：预览
  // ---------------------------------------------------------------------------

  Future<AgentPreparedAction> prepare(AgentAction action) async {
    switch (action.name) {
      case 'bill.update':
        return _prepareBillUpdate(action);
      case 'bill.batch_update':
        return _prepareBillBatchUpdate(action);
      case 'bill.delete':
        return _prepareBillDelete(action);
      case 'refund.create':
        return _prepareRefundCreate(action);
      case 'refund.update':
        return prepareRefundUpdate(action);
      case 'refund.delete':
        return prepareRefundDelete(action);
      case 'bill.images':
        return prepareBillImages(action);
      case 'reimburse.update':
        return _prepareReimburseUpdate(action);
      case 'budget.set':
        return _prepareBudgetSet(action);
      case 'settings.default_account':
        return _prepareDefaultAccount(action);
      case 'memory.add':
        return _prepareMemoryAdd(action);
      case 'memory.remove':
        return _prepareMemoryRemove(action);
      case 'prompt.set':
        return _preparePromptSet(action);
      case 'import.preview':
        return _prepareImport(action);
      case 'config.update':
        return prepareConfigUpdate(action);
      case 'settings.update':
        return prepareSettings(action);
      case 'app.run':
        return prepareTask(action);
      case 'page.open':
        return preparePage(action);
      default:
        throw AgentActionException(
          agentActionRisk(action.name) == 'L0'
              ? '${action.name} 是只读动作，不需要确认'
              : '不支持的动作：${action.name}',
        );
    }
  }

  Future<AgentPreparedAction> _prepareBillUpdate(AgentAction action) async {
    final args = action.arguments;
    final billId = readAgentInt(args['bill_id']);
    final rawPatch = args['patch'];
    if (billId == null || rawPatch is! Map) {
      throw const AgentActionException('修改账单需要整数 bill_id 和 patch');
    }
    final patch = Map<String, dynamic>.from(rawPatch);
    final bill = await BillRepository(db).getBill(billId);
    if (bill == null) throw AgentActionException('账单 #$billId 不存在或已删除');
    final look = await _lookupNames();
    final oldTags = await _billTagIds(billId);
    final oldAccount = _accountNameOf(look, bill);
    final oldCatPath = _catPath(look, bill.categoryId);
    final tagById = look['tagById'] as Map<int, Tag>;
    final oldTagNames = [
      for (final id in oldTags)
        if (tagById[id] != null) tagById[id]!.name,
    ];

    var amount = bill.amount;
    if (patch.containsKey('amount_cents')) {
      final raw = patch['amount_cents'];
      final parsed = readAgentInt(raw);
      if (parsed == null) throw const AgentActionException('金额（分）必须是整数');
      amount = parsed;
    }
    if (amount <= 0) throw const AgentActionException('金额必须大于 0');
    // 改低金额时预览阶段就拦下超额，和仓储的规则一致。
    if (amount < bill.amount) {
      final refunded = (await RefundRepository(db).getRefunds(billId)).fold<int>(0, (sum, r) => sum + r.amount);
      final reimbursed = bill.reimburseStatus == ReimburseStatus.done ? bill.reimbursedAmount : 0;
      if (amount < refunded + reimbursed) {
        throw AgentActionException(
          BillAmountLimitError(refundedCents: refunded, reimbursedCents: reimbursed).message,
        );
      }
    }

    var type = bill.type;
    if (patch.containsKey('type')) {
      final rawType = '${patch['type']}'.trim();
      final found = BillType.values.where((t) => t.name == rawType).toList();
      if (found.isEmpty) throw AgentActionException('不支持的账单类型：$rawType');
      if (bill.type == BillType.transfer && found.first != bill.type) {
        throw const AgentActionException('暂不支持直接修改转账类型');
      }
      type = found.first;
    }

    int? categoryId = bill.categoryId;
    if (patch.containsKey('category')) {
      final raw = '${patch['category'] ?? ''}'.trim();
      if (raw.isEmpty) {
        categoryId = null;
      } else {
        final cat = _findCategory(look, raw);
        if (cat == null) throw AgentActionException('找不到分类「$raw」');
        categoryId = cat.id;
      }
    }

    int? accountId = bill.accountId;
    String accountText = bill.account;
    if (patch.containsKey('account')) {
      final raw = '${patch['account'] ?? ''}'.trim();
      if (raw.isEmpty) {
        accountId = null;
        accountText = '';
      } else {
        final accounts = look['accounts'] as List<Account>;
        final matches = accounts.where((a) => a.name == raw && !a.archived).toList();
        if (matches.isEmpty) throw AgentActionException('找不到账户「$raw」');
        accountId = matches.first.id;
        accountText = matches.first.name;
      }
    }

    int? memberId = bill.memberId;
    if (patch.containsKey('member')) {
      final raw = '${patch['member'] ?? ''}'.trim();
      if (raw.isEmpty) {
        memberId = null;
      } else {
        final members = look['members'] as List<Member>;
        final matches = members.where((m) => m.name == raw).toList();
        if (matches.isEmpty) throw AgentActionException('找不到成员「$raw」');
        memberId = matches.first.id;
      }
    }

    var occurredAt = bill.occurredAt;
    if (patch.containsKey('occurred_at')) {
      final parsed = parseAiTime(patch['occurred_at']);
      if (parsed == null) throw const AgentActionException('日期格式不正确');
      occurredAt = parsed;
    }

    final title = patch.containsKey('title')
        ? '${patch['title'] ?? ''}'.trim()
        : bill.title;
    final merchant = patch.containsKey('merchant')
        ? '${patch['merchant'] ?? ''}'.trim()
        : bill.merchant;
    final note = patch.containsKey('note') ? '${patch['note'] ?? ''}'.trim() : bill.note;

    var tagIds = List<int>.from(oldTags);
    if (patch.containsKey('tags')) {
      final rawTags = patch['tags'];
      if (rawTags is! List) throw const AgentActionException('tags 必须是数组');
      final tags = look['tags'] as List<Tag>;
      tagIds = [];
      for (final raw in rawTags) {
        final name = '$raw'.trim();
        if (name.isEmpty) continue;
        final found = tags.where((t) => t.name == name).toList();
        if (found.isEmpty) throw AgentActionException('找不到标签「$name」');
        if (!tagIds.contains(found.first.id)) tagIds.add(found.first.id);
      }
    }

    var original = bill.originalAmount;
    var discount = bill.discountAmount;
    int centsPatch(String key) {
      final parsed = readAgentInt(patch[key]);
      if (parsed == null) throw AgentActionException('$key 必须是整数（分）');
      return parsed;
    }

    if (patch.containsKey('original_amount_cents')) {
      original = centsPatch('original_amount_cents');
    }
    if (patch.containsKey('discount_cents')) {
      discount = centsPatch('discount_cents');
    }
    if (type != BillType.expense) {
      original = 0;
      discount = 0;
    } else if (discount <= 0) {
      discount = 0;
      original = 0;
    } else if (original > 0 && original - amount > 0) {
      discount = original - amount;
    } else {
      original = amount + discount;
    }

    final newCatPath = _catPath(look, categoryId);
    final accountRows = look['accountById'] as Map<int, Account>;
    final memberRows = look['memberById'] as Map<int, Member>;
    final newAccount = accountId == null ? accountText : (accountRows[accountId]?.name ?? accountText);
    final newMember = memberId == null ? '' : (memberRows[memberId]?.name ?? '');
    final oldMember = bill.memberId == null ? '' : (memberRows[bill.memberId]?.name ?? '');
    final newTags = [
      for (final id in tagIds)
        if (tagById[id] != null) tagById[id]!.name,
    ];

    final diff = <AgentDiffLine>[];
    if (amount != bill.amount) {
      diff.add(AgentDiffLine('金额', formatCents(bill.amount, withSymbol: true), formatCents(amount, withSymbol: true)));
    }
    if (oldCatPath != newCatPath) diff.add(AgentDiffLine('分类', oldCatPath, newCatPath));
    if (oldAccount != newAccount) diff.add(AgentDiffLine('账户', oldAccount.isEmpty ? '无' : oldAccount, newAccount.isEmpty ? '无' : newAccount));
    if (oldMember != newMember) diff.add(AgentDiffLine('成员', oldMember.isEmpty ? '无' : oldMember, newMember.isEmpty ? '无' : newMember));
    if (bill.title != title) diff.add(AgentDiffLine('标题', bill.title.trim().isEmpty ? '无' : bill.title, title.isEmpty ? '无' : title));
    if (bill.merchant != merchant) diff.add(AgentDiffLine('商户', bill.merchant.trim().isEmpty ? '无' : bill.merchant, merchant.isEmpty ? '无' : merchant));
    if (bill.note != note) diff.add(AgentDiffLine('备注', bill.note.trim().isEmpty ? '无' : bill.note, note.isEmpty ? '无' : note));
    if (bill.occurredAt != occurredAt) diff.add(AgentDiffLine('时间', _dateTimeText(bill.occurredAt), _dateTimeText(occurredAt)));
    if (bill.type != type) diff.add(AgentDiffLine('类型', _typeLabel(bill.type), _typeLabel(type)));
    if (oldTagNames.join(',') != newTags.join(',')) {
      diff.add(AgentDiffLine('标签', oldTagNames.isEmpty ? '无' : oldTagNames.join('、'), newTags.isEmpty ? '无' : newTags.join('、')));
    }
    if (diff.isEmpty) throw const AgentActionException('没有需要修改的字段');

    final titleText = _billTitleOf(look, bill);
    return AgentPreparedAction(
      action: action,
      summary: '修改账单「$titleText」',
      preview: '共修改 ${diff.length} 个字段，其他字段保持不变。',
      diff: diff,
      normalized: {
        'bill_id': billId,
        'rev': bill.rev,
        'old': _billSnapshot(bill, oldTags),
        'new': {
          'type': type.name,
          'amount_cents': amount,
          'category_id': categoryId,
          'account_id': accountId,
          'account': newAccount,
          'occurred_at': occurredAt.millisecondsSinceEpoch,
          'note': note,
          'merchant': merchant,
          'title': title,
          'member_id': memberId,
          'original_amount_cents': original,
          'discount_cents': discount,
          'tag_ids': tagIds,
        },
      },
    );
  }

  Future<AgentPreparedAction> _prepareBillBatchUpdate(AgentAction action) async {
    final args = action.arguments;
    final rawPatch = args['patch'];
    if (rawPatch is! Map) throw const AgentActionException('批量修改需要 patch');
    final ids = _targetIds(args, '修改');
    final patch = Map<String, dynamic>.from(rawPatch);
    if (patch.isEmpty) throw const AgentActionException('patch 不能为空');
    final look = await _lookupNames();
    final repo = BillRepository(db);
    final found = await repo.getBillsByIds(ids);
    if (found.isEmpty) throw const AgentActionException('这些账单不存在或已删除');
    final tagById = look['tagById'] as Map<int, Tag>;
    final accounts = look['accounts'] as List<Account>;
    final members = look['members'] as List<Member>;

    var categorySet = false;
    int? categoryId;
    if (patch.containsKey('category')) {
      categorySet = true;
      final raw = '${patch['category'] ?? ''}'.trim();
      if (raw.isNotEmpty) {
        final cat = _findCategory(look, raw);
        if (cat == null) throw AgentActionException('找不到分类「$raw」');
        categoryId = cat.id;
      }
    }
    var accountSet = false;
    int? accountId;
    if (patch.containsKey('account')) {
      accountSet = true;
      final raw = '${patch['account'] ?? ''}'.trim();
      if (raw.isNotEmpty) {
        final matches = accounts.where((a) => a.name == raw && !a.archived).toList();
        if (matches.isEmpty) throw AgentActionException('找不到账户「$raw」');
        accountId = matches.first.id;
      }
    }
    var memberSet = false;
    int? memberId;
    if (patch.containsKey('member')) {
      memberSet = true;
      final raw = '${patch['member'] ?? ''}'.trim();
      if (raw.isNotEmpty) {
        final matches = members.where((m) => m.name == raw).toList();
        if (matches.isEmpty) throw AgentActionException('找不到成员「$raw」');
        memberId = matches.first.id;
      }
    }
    final addTags = <int>[];
    final removeTags = <int>[];
    for (final entry in [('add_tags', addTags), ('remove_tags', removeTags)]) {
      final raw = patch[entry.$1];
      if (raw == null) continue;
      if (raw is! List) throw AgentActionException('${entry.$1} 必须是数组');
      for (final t in raw) {
        final name = '$t'.trim();
        if (name.isEmpty) continue;
        final found = tagById.values.where((x) => x.name == name).toList();
        if (found.isEmpty) throw AgentActionException('找不到标签「$name」');
        if (!entry.$2.contains(found.first.id)) entry.$2.add(found.first.id);
      }
    }
    ReimburseStatus? reimburse;
    if (patch.containsKey('reimburse_status')) {
      final raw = '${patch['reimburse_status']}'.trim();
      reimburse = ReimburseStatus.values.where((v) => v.name == raw).firstOrNull;
      if (reimburse == null) throw AgentActionException('不支持的报销状态：$raw');
    }
    if (!categorySet &&
        !accountSet &&
        !memberSet &&
        reimburse == null &&
        addTags.isEmpty &&
        removeTags.isEmpty) {
      throw const AgentActionException('没有可批量修改的字段');
    }

    // 收入不能归到支出分类，反过来也一样；这些账单不动。
    final catById = look['catById'] as Map<int, Category>;
    final kind = catById[categoryId]?.kind;
    final usable = [
      for (final b in found)
        if (kind == null ||
            (kind == CategoryKind.income ? b.type == BillType.income : b.type == BillType.expense))
          b,
    ];
    if (usable.isEmpty) {
      throw AgentActionException(
        '「${_catPath(look, categoryId)}」是${kind == CategoryKind.income ? '收入' : '支出'}分类，不能用在这些账单上',
      );
    }
    final tagsOf = await _tagIdsOf([for (final b in usable) b.id]);
    final noReimburse = <int, String>{
      if (reimburse != null)
        for (final b in usable)
          b.id: ?await repo.reimburseSkipReason(b, reimburse),
    };
    bool changes(Bill b) {
      final tags = tagsOf[b.id] ?? const <int>[];
      return (categorySet && b.categoryId != categoryId) ||
          (accountSet &&
              (b.accountId != accountId || (accountId == null && b.account.isNotEmpty))) ||
          (memberSet && b.memberId != memberId) ||
          (reimburse != null && !noReimburse.containsKey(b.id) && b.reimburseStatus != reimburse) ||
          addTags.any((t) => !tags.contains(t)) ||
          removeTags.any(tags.contains);
    }

    final bills = usable.where(changes).toList();
    final reasons = <String, int>{};
    for (final reason in noReimburse.values) {
      reasons[reason] = (reasons[reason] ?? 0) + 1;
    }
    final reasonText = [for (final e in reasons.entries) '${e.key} ${e.value} 笔'].join('、');
    if (bills.isEmpty) {
      throw AgentActionException(
        reasons.containsKey('已全额退款') ? '没有要改的账单：$reasonText，不用改报销' : '这些账单已经是这样了，不用改',
      );
    }

    // 每个受影响账单的旧值快照（撤销用）。
    final snapshots = [
      for (final b in bills) _billSnapshot(b, tagsOf[b.id] ?? const []),
    ];

    /// 「餐饮/正餐 20 笔、未分类 12 笔」。
    String spread(String Function(Bill b) of) {
      final counts = <String, int>{};
      for (final b in bills) {
        final name = of(b);
        counts[name.isEmpty ? '无' : name] = (counts[name.isEmpty ? '无' : name] ?? 0) + 1;
      }
      final entries = counts.entries.toList()..sort((a, b) => b.value.compareTo(a.value));
      final text = [for (final e in entries.take(3)) '${e.key} ${e.value} 笔'].join('、');
      return entries.length > 3 ? '$text 等 ${entries.length} 种' : text;
    }

    String tagNames(List<int> ids) => ids.map((id) => tagById[id]?.name ?? '$id').join('、');
    final memberById = look['memberById'] as Map<int, Member>;
    final diff = <AgentDiffLine>[
      if (categorySet)
        AgentDiffLine('分类', spread((b) => _catPath(look, b.categoryId)), _catPath(look, categoryId)),
      if (accountSet)
        AgentDiffLine(
          '账户',
          spread((b) => _accountNameOf(look, b)),
          accounts.where((a) => a.id == accountId).firstOrNull?.name ?? '无',
        ),
      if (memberSet)
        AgentDiffLine(
          '成员',
          spread((b) => memberById[b.memberId]?.name ?? ''),
          memberById[memberId]?.name ?? '无',
        ),
      if (reimburse != null)
        AgentDiffLine(
          '报销',
          spread((b) => _reimburseLabel(b.reimburseStatus)),
          _reimburseLabel(reimburse),
        ),
      if (addTags.isNotEmpty) AgentDiffLine('加标签', '—', tagNames(addTags)),
      if (removeTags.isNotEmpty) AgentDiffLine('去掉标签', tagNames(removeTags), '—'),
    ];
    final total = bills.fold<int>(0, (sum, b) => sum + b.amount);
    final skipped = found.length - bills.length;
    return AgentPreparedAction(
      action: _withBills(action, bills),
      summary: '批量修改 ${bills.length} 笔账单',
      preview: '共 ${formatCents(total, withSymbol: true)}，其他内容保持不变。'
          '${skipped > 0 ? '另有 $skipped 笔本来就是这样或不适用，不会动。' : ''}'
          '${reasonText.isEmpty ? '' : '不改报销的：$reasonText。'}',
      diff: diff,
      warning: !memberSet && bills.map((b) => b.memberId).toSet().length > 1
          ? '里面有不同成员记的账单'
          : '',
      normalized: {
        'bills': snapshots,
        'category_set': categorySet,
        'category_id': categoryId,
        'account_set': accountSet,
        'account_id': accountId,
        'member_set': memberSet,
        'member_id': memberId,
        if (reimburse != null) 'reimburse_status': reimburse.name,
        'add_tag_ids': addTags,
        'remove_tag_ids': removeTags,
      },
    );
  }

  Future<AgentPreparedAction> _prepareBillDelete(AgentAction action) async {
    final ids = _targetIds(action.arguments, '删除');
    final look = await _lookupNames();
    // 确认卡只在本机保留本次会删除的行，不把关联记录发给模型或写进预览日志。
    final rows = await BillRepository(db).getDeletionPreview(ids);
    final bills = rows.whereType<Bill>().toList();
    if (bills.isEmpty) throw const AgentActionException('这些账单不存在或已删除');
    final diff = <AgentDiffLine>[];
    for (final b in bills) {
      diff.add(AgentDiffLine(
        _billTitleOf(look, b),
        '${_dateTimeText(b.occurredAt)} · ${formatCents(b.amount, withSymbol: true)}',
        '移入回收站（可撤销）',
      ));
    }
    if (diff.length > 5) {
      final total = bills.fold<int>(0, (sum, b) => sum + b.amount);
      diff.removeRange(5, diff.length);
      diff.add(AgentDiffLine('等共 ${bills.length} 笔', formatCents(total, withSymbol: true), '移入回收站（可撤销）'));
    }
    return AgentPreparedAction(
      action: _withBills(action, bills),
      summary: bills.length == 1 ? '删除 1 笔账单' : '批量删除 ${bills.length} 笔账单',
      preview: '删除后可在完成卡或操作日志里撤销恢复；关联的退款和图片一并移入回收站。',
      diff: diff,
      normalized: {'rows': rows},
    );
  }

  Future<AgentPreparedAction> _prepareRefundCreate(AgentAction action) async {
    final args = action.arguments;
    final billId = readAgentInt(args['bill_id']);
    final amount = readAgentInt(args['amount_cents']);
    if (billId == null || amount == null) {
      throw const AgentActionException('退款需要整数 bill_id 和 amount_cents（分）');
    }
    if (amount <= 0) throw const AgentActionException('退款金额必须大于 0');
    final bill = await BillRepository(db).getBill(billId);
    if (bill == null) throw AgentActionException('原账单 #$billId 不存在或已删除');
    final max = await RefundRepository(db).refundableCents(billId);
    if (amount > max) {
      throw AgentActionException(
        max <= 0
            ? '这笔账单已经没有可退金额了'
            : '退款金额超过可退上限 ${formatCents(max, withSymbol: true)}',
      );
    }
    final occurredAt = parseAiTime(args['occurred_at']) ?? DateTime.now();
    final reason = '${args['reason'] ?? ''}'.trim();
    final look = await _lookupNames();
    final title = _billTitleOf(look, bill);
    return AgentPreparedAction(
      action: action,
      summary: '给「$title」记一笔退款',
      preview: '原账单实付 ${formatCents(bill.amount, withSymbol: true)}，可退上限 ${formatCents(max, withSymbol: true)}。',
      diff: [
        AgentDiffLine('退款金额', '—', formatCents(amount, withSymbol: true)),
        AgentDiffLine('时间', '—', _dateTimeText(occurredAt)),
        if (reason.isNotEmpty) AgentDiffLine('原因', '—', reason),
      ],
      normalized: {
        'bill_id': billId,
        'amount_cents': amount,
        'occurred_at': occurredAt.millisecondsSinceEpoch,
        'reason': reason,
      },
    );
  }

  Future<AgentPreparedAction> _prepareReimburseUpdate(AgentAction action) async {
    final args = action.arguments;
    final billId = readAgentInt(args['bill_id']);
    final rawStatus = '${args['status'] ?? ''}'.trim();
    final statuses = ReimburseStatus.values.where((s) => s.name == rawStatus).toList();
    if (billId == null || statuses.isEmpty) {
      throw const AgentActionException('修改报销需要整数 bill_id 和 status（none/pending/done）');
    }
    final status = statuses.first;
    final bill = await BillRepository(db).getBill(billId);
    if (bill == null) throw AgentActionException('账单 #$billId 不存在或已删除');
    final refunds = await (db.select(db.refunds)
          ..where((r) => r.billId.equals(billId) & r.deletedAt.isNull()))
        .get();
    final refunded = refunds.fold<int>(0, (sum, r) => sum + r.amount);
    final max = bill.amount - refunded;
    var amount = 0;
    if (status == ReimburseStatus.done) {
      final raw = args['reimbursed_amount_cents'];
      final old = bill.reimburseStatus == ReimburseStatus.done ? bill.reimbursedAmount : 0;
      if (raw == null) {
        // 超额账单上只改备注时不动已报销的金额。
        amount = old > max && old > 0 ? old : max;
      } else {
        final parsed = readAgentInt(raw);
        if (parsed == null) throw const AgentActionException('报销金额（分）必须是整数');
        amount = parsed;
      }
      if (amount <= 0) throw const AgentActionException('报销金额必须大于 0');
      if (amount > max && amount > old) {
        throw AgentActionException(
          '报销金额不能超过账单扣掉退款后的金额 ${formatCents(max, withSymbol: true)}',
        );
      }
    }
    final note = status == ReimburseStatus.done ? '${args['note'] ?? ''}'.trim() : '';
    final look = await _lookupNames();
    final title = _billTitleOf(look, bill);
    final oldLabel = _reimburseLabel(bill.reimburseStatus);
    final newLabel = _reimburseLabel(status);
    return AgentPreparedAction(
      action: action,
      summary: '修改「$title」的报销状态',
      preview: '仅修改报销状态与金额，不影响账单其他字段。',
      diff: [
        AgentDiffLine('报销状态', oldLabel, newLabel),
        if (status == ReimburseStatus.done)
          AgentDiffLine('报销金额', bill.reimburseStatus == ReimburseStatus.done ? formatCents(bill.reimbursedAmount, withSymbol: true) : '—', formatCents(amount, withSymbol: true)),
        if (note.isNotEmpty) AgentDiffLine('报销备注', bill.reimburseNote.trim().isEmpty ? '—' : bill.reimburseNote, note),
      ],
      normalized: {
        'bill_id': billId,
        'source': bill,
        'status': status.name,
        'reimbursed_amount_cents': amount,
        'note': note,
        'old': {
          'status': bill.reimburseStatus.name,
          'reimbursed_amount': bill.reimbursedAmount,
          'reimbursed_at': bill.reimbursedAt?.millisecondsSinceEpoch,
          'reimburse_note': bill.reimburseNote,
        },
      },
    );
  }

  Future<AgentPreparedAction> _prepareBudgetSet(AgentAction action) async {
    final args = action.arguments;
    final amount = readAgentInt(args['amount_cents']);
    if (amount == null) {
      throw const AgentActionException('预算金额必须是整数（分）');
    }
    if (amount <= 0) {
      throw const AgentActionException('预算金额必须大于 0');
    }
    final periodRaw = '${args['period'] ?? 'monthly'}'.trim();
    final period = switch (periodRaw) {
      '' || 'monthly' => BudgetPeriod.monthly,
      'yearly' => BudgetPeriod.yearly,
      _ => throw AgentActionException('不支持的预算周期「$periodRaw」（只能是 monthly 或 yearly）'),
    };
    final categoryRaw = '${args['category'] ?? ''}'.trim();
    final look = await _lookupNames();
    int? categoryId;
    String categoryLabel = '总预算';
    if (categoryRaw.isNotEmpty) {
      final cat = _findCategory(look, categoryRaw);
      if (cat == null) throw AgentActionException('找不到分类「$categoryRaw」');
      categoryId = cat.id;
      categoryLabel = _catPath(look, cat.id);
    }
    final ledgerId = await _ledgerId();
    var existing = await _budgetOf(ledgerId, period, categoryId);
    // 带预算的一级分类后来被挪成二级：用「父/子」要改到原来的这项预算上。
    // 二级分类自己没有预算时照旧算到它的一级分类，不给二级分类新建。
    if (existing == null && categoryId != null) {
      final catById = look['catById'] as Map<int, Category>;
      final parentId = catById[categoryId]?.parentId;
      if (parentId != null) {
        final top = catById[parentId];
        if (top == null) throw AgentActionException('找不到分类「$categoryRaw」');
        categoryId = top.id;
        categoryLabel = top.name;
        existing = await _budgetOf(ledgerId, period, categoryId);
      }
    }
    final name = '${args['name'] ?? ''}'.trim();
    final periodLabel = period == BudgetPeriod.yearly ? '年度' : '月度';
    return AgentPreparedAction(
      action: action,
      summary: existing == null ? '新建$periodLabel$categoryLabel预算' : '修改$periodLabel$categoryLabel预算',
      preview: existing == null ? '当前还没有这项预算，确认后新建。' : '仅修改该预算金额 / 名称，历史账单不受影响。',
      diff: [
        AgentDiffLine(
          '预算金额',
          existing == null ? '未设置' : formatCents(existing.amount, withSymbol: true),
          formatCents(amount, withSymbol: true),
        ),
        if (name.isNotEmpty)
          AgentDiffLine('名称', existing == null || existing.name.isEmpty ? '无' : existing.name, name),
      ],
      normalized: {
        'ledger_id': ledgerId,
        'existing_id': existing?.id,
        'rev': existing?.rev,
        'category_id': categoryId,
        'period': period.name,
        'amount_cents': amount,
        'name': name,
        'old': existing == null
            ? null
            : {
                'name': existing.name,
                'amount': existing.amount,
                'color_slot': existing.colorSlot,
              },
      },
    );
  }

  Future<AgentPreparedAction> _prepareDefaultAccount(AgentAction action) async {
    final name = '${action.arguments['account'] ?? ''}'.trim();
    if (name.isEmpty) throw const AgentActionException('默认账户名称不能为空');
    final look = await _lookupNames();
    final accounts = look['accounts'] as List<Account>;
    final matches = accounts.where((a) => a.name == name && !a.archived).toList();
    if (matches.isEmpty) throw AgentActionException('找不到可用账户「$name」');
    final account = matches.first;
    final p = prefs;
    final oldId = p?.getInt(defaultAccountKey);
    final accountById = look['accountById'] as Map<int, Account>;
    final oldName = oldId == null ? '未设置' : (accountById[oldId]?.name ?? '未设置');
    if (oldId == account.id) throw const AgentActionException('已经是默认账户了');
    return AgentPreparedAction(
      action: action,
      summary: '修改默认账户',
      preview: '默认账户用于记一笔时预选账户；只影响本机设置，可撤销。',
      diff: [AgentDiffLine('默认账户', oldName, account.name)],
      normalized: {
        'account_id': account.id,
        'account_name': account.name,
        'old_account_id': oldId,
      },
    );
  }

  // ---------------------------------------------------------------------------
  // AI 记忆：教规则、忘规则、改「我的要求」
  // ---------------------------------------------------------------------------

  AiPreferencesRepository get _aiPrefs => AiPreferencesRepository(db);

  Future<AgentPreparedAction> _prepareMemoryAdd(AgentAction action) async {
    final look = await _lookupNames();
    // 复用规则清洗：名称必须真实存在，危险指令直接拒绝。
    final rules = sanitizeAiRules([action.arguments], {
      'expense_categories': [
        for (final c in look['categories'] as List<Category>)
          if (c.parentId == null)
            {
              'name': c.name,
              'children': [
                for (final x in look['categories'] as List<Category>)
                  if (x.parentId == c.id) x.name,
              ],
            },
      ],
      'tags': [for (final t in look['tags'] as List<Tag>) {'name': t.name}],
      'accounts': [for (final a in look['accounts'] as List<Account>) {'name': a.name}],
    }, max: 1);
    if (rules.isEmpty) throw const AgentActionException('没听明白要记住什么，可以说得更具体一点');
    final rule = rules.first;
    final asked = '${action.arguments['category'] ?? ''}'.trim();
    if (asked.isNotEmpty && rule.category.isEmpty) throw AgentActionException('找不到分类「$asked」');
    final askedAccount = '${action.arguments['account'] ?? ''}'.trim();
    if (askedAccount.isNotEmpty && rule.account.isEmpty) {
      throw AgentActionException('找不到账户「$askedAccount」');
    }
    return AgentPreparedAction(
      action: action,
      summary: '记住一条规则',
      preview: [rule.text, if (rule.effect.isNotEmpty) rule.effect].join('\n'),
      diff: const [],
      normalized: {'ledger_id': await _ledgerId(), 'rule': rule},
    );
  }

  Future<AgentPreparedAction> _prepareMemoryRemove(AgentAction action) async {
    final id = '${action.arguments['id'] ?? ''}'.trim();
    final ledgerId = await _ledgerId();
    final shop = '${action.arguments['merchant'] ?? ''}'.trim();
    if (shop.isNotEmpty) {
      final memory = (await _aiPrefs.listMemories(ledgerId: ledgerId, owner: owner))
          .where((m) => normalizeMerchantKey(m.merchantKey) == normalizeMerchantKey(shop))
          .firstOrNull;
      if (memory == null) throw AgentActionException('没有记住「$shop」这家店');
      return AgentPreparedAction(
        action: action,
        summary: '忘掉「${memory.merchantKey}」',
        preview: '以后识别这家店不再参考以前的分类，已经记的账不变。',
        diff: [if (memory.category.isNotEmpty) AgentDiffLine('记住的分类', memory.category, '不再参考')],
        normalized: {'ledger_id': ledgerId, 'memory': memory},
      );
    }
    final rule = (await _aiPrefs.listRules(ledgerId: ledgerId, owner: owner))
        .where((r) => id.isNotEmpty && (r.shortId == id || r.uuid == id))
        .firstOrNull;
    if (rule == null) throw const AgentActionException('没找到要忘掉的那条规则');
    return AgentPreparedAction(
      action: action,
      summary: '忘掉一条规则',
      preview: [rule.text, if (rule.effect.isNotEmpty) rule.effect].join('\n'),
      diff: const [],
      normalized: {'ledger_id': ledgerId, 'rule': rule},
    );
  }

  Future<AgentPreparedAction> _preparePromptSet(AgentAction action) async {
    final text = '${action.arguments['text'] ?? ''}'.trim();
    if (text.length > AiProfileData.maxPromptLength) {
      throw const AgentActionException('要求太长了，最多 ${AiProfileData.maxPromptLength} 字');
    }
    final ledgerId = await _ledgerId();
    final profile = await _aiPrefs.readProfile(ledgerId: ledgerId, owner: owner);
    if (text == profile.customPrompt) throw const AgentActionException('要求没有变化');
    return AgentPreparedAction(
      action: action,
      summary: '修改「我的要求」',
      preview: '每次识别账单时都会带上，之后可以在「我的 › AI 习惯」里再改。',
      diff: [
        AgentDiffLine(
          '要求',
          profile.customPrompt.isEmpty ? '（空）' : profile.customPrompt,
          text.isEmpty ? '（清空）' : text,
        ),
      ],
      normalized: {'ledger_id': ledgerId, 'old': profile.customPrompt, 'new': text},
    );
  }

  Future<AgentExecution> _executeMemory(AgentPreparedAction prep) async {
    final norm = prep.normalized;
    final ledgerId = norm['ledger_id'] as int;
    switch (prep.action.name) {
      case 'memory.add':
        final saved = await _aiPrefs.saveRule(
          ledgerId: ledgerId,
          owner: owner,
          data: norm['rule'] as AiRuleData,
        );
        return AgentExecution(
          cardSummary: '记住了，可以在「我的 › AI 习惯」里查看',
          observationSummary: '已记住规则',
          undo: {'action': 'memory.add', 'uuid': saved.uuid},
        );
      case 'memory.remove':
        if (norm['memory'] case final AiMemoryData memory) {
          await _aiPrefs.deleteMemory(memory);
          return AgentExecution(
            cardSummary: '已忘掉这家店',
            observationSummary: '已忘掉这家店',
            undo: {
              'action': 'memory.remove',
              'memories': memory.uuids.isEmpty ? [memory.uuid] : memory.uuids,
            },
          );
        }
        final rule = norm['rule'] as AiRuleData;
        await _aiPrefs.deleteRule(rule);
        return AgentExecution(
          cardSummary: '已忘掉这条',
          observationSummary: '已忘掉规则',
          undo: {'action': 'memory.remove', 'uuid': rule.uuid},
        );
      default:
        final before = await _setPrompt(ledgerId, norm['new'] as String, expected: norm['old'] as String);
        return AgentExecution(
          cardSummary: '已更新「我的要求」',
          observationSummary: '已更新用户的要求',
          undo: {'action': 'prompt.set', 'ledger_id': ledgerId, 'old': before},
        );
    }
  }

  Future<String> _setPrompt(int ledgerId, String text, {String? expected}) async {
    final profile = await _aiPrefs.readProfile(ledgerId: ledgerId, owner: owner);
    if (expected != null && profile.customPrompt != expected) {
      throw const AgentActionException('「我的要求」刚刚被改过了，请重新说一次');
    }
    await _aiPrefs.saveProfile(
      ledgerId: ledgerId,
      owner: owner,
      data: profile.copyWith(customPrompt: text),
    );
    return profile.customPrompt;
  }

  // ---------------------------------------------------------------------------
  // 写动作：执行
  // ---------------------------------------------------------------------------

  Future<AgentExecution> execute(AgentPreparedAction prep) async {
    switch (prep.action.name) {
      case 'bill.update':
        return _executeBillUpdate(prep);
      case 'bill.batch_update':
        return _executeBillBatchUpdate(prep);
      case 'bill.delete':
        return _executeBillDelete(prep);
      case 'refund.create':
        return _executeRefundCreate(prep);
      case 'refund.update':
        return executeRefundUpdate(prep);
      case 'refund.delete':
        return executeRefundDelete(prep);
      case 'bill.images':
        return executeBillImages(prep);
      case 'reimburse.update':
        return _executeReimburseUpdate(prep);
      case 'budget.set':
        return _executeBudgetSet(prep);
      case 'settings.default_account':
        return _executeDefaultAccount(prep);
      case 'memory.add':
      case 'memory.remove':
      case 'prompt.set':
        return _executeMemory(prep);
      case 'import.preview':
        return _executeImport(prep);
      case 'config.update':
        return executeConfigUpdate(prep);
      case 'settings.update':
        return executeSettings(prep);
      case 'app.run':
        return executeTask(prep);
      case 'page.open':
        return const AgentExecution(cardSummary: '', observationSummary: '页面已经打开', undo: {});
      default:
        throw AgentActionException('不支持执行动作：${prep.action.name}');
    }
  }

  /// 确认之后、执行之前账单又被改过：整批都不动，让用户重新确认。
  Future<void> _assertBillSnapshots(List<Map<String, dynamic>> snapshots) async {
    final ids = [for (final s in snapshots) s['id'] as int];
    final tags = await _tagIdsOf(ids);
    final current = {
      for (final b in await BillRepository(db).getBillsByIds(ids))
        b.id: _billSnapshot(b, tags[b.id] ?? const []),
    };
    final stale = snapshots.where((s) {
      final now = current[s['id']];
      return now == null || !_sameField(now.keys, now, s);
    }).length;
    if (stale > 0) {
      throw AgentActionException('有 $stale 笔账单刚刚被改过或删除了，请重新说一次');
    }
  }

  Future<AgentPreparedAction> _prepareImport(AgentAction action) async {
    final file = fileOf?.call('${action.arguments['file'] ?? ''}');
    if (file == null) throw const AgentActionException('这份文件已经不在了，请重新发一次');
    if (file.committed) throw const AgentActionException('这份文件已经导入过了');
    final problems = file.report['problems'];
    if (problems != null) {
      throw AgentActionException('草稿里还有问题，修好或给这些行写上 skip 再预览：${jsonEncode(problems)}');
    }
    final ready = file.ready;
    if (ready.isEmpty) throw const AgentActionException('草稿里没有可以导入的账单');
    final chosen = file.chosen;
    int sum(Iterable<ImportedBill> list, int Function(ImportedBill b) of) =>
        list.fold(0, (n, b) => n + of(b));
    final expense = chosen.where((b) => b.type == BillType.expense);
    final income = chosen.where((b) => b.type == BillType.income);
    final refund = sum(expense, (b) => b.refundCents);
    final images = sum(chosen, (b) => b.images.length);
    final repeated = ready.where((b) => b.duplicate.isNotEmpty).length;
    final bare = chosen.where((b) => b.categoryId == null).length;
    final unclear = chosen.where((b) => b.amountUnclear).length;
    final skipped = <String, int>{};
    for (final b in file.bills.where((b) => b.skip.isNotEmpty)) {
      skipped.update(b.skip, (n) => n + 1, ifAbsent: () => 1);
    }
    final reasons = skipped.entries.toList()..sort((a, b) => b.value.compareTo(a.value));
    return AgentPreparedAction(
      action: action,
      summary: '导入 ${chosen.length} 笔账单',
      preview: [
        if (expense.isNotEmpty)
          '支出 ${formatCents(sum(expense, (b) => b.amountCents), withSymbol: true)}'
              '${refund > 0 ? '（其中已退 ${formatCents(refund, withSymbol: true)}）' : ''}',
        if (income.isNotEmpty) '收入 ${formatCents(sum(income, (b) => b.amountCents), withSymbol: true)}',
        if (images > 0) '图片 $images 张',
        '来自「${file.file.name}」',
      ].join(' · '),
      diff: [
        if (repeated > 0) AgentDiffLine('重复 $repeated 笔', '', '账本里已经有，默认不导入'),
        for (final r in reasons.take(5)) AgentDiffLine('跳过 ${r.value} 笔', '', r.key),
        if (unclear > 0) AgentDiffLine('核对 $unclear 笔', '', '金额和原表对不上，请在预览里看一眼'),
        if (bare > 0) AgentDiffLine('没分类 $bare 笔', '', '导入后再补，或在预览里选'),
      ],
      normalized: const {},
    );
  }

  Future<AgentExecution> _executeImport(AgentPreparedAction prep) async {
    final file = fileOf?.call('${prep.action.arguments['file'] ?? ''}');
    if (file == null) throw const AgentActionException('这份文件已经不在了，请重新发一次');
    if (file.chosen.isEmpty) throw const AgentActionException('一笔都没勾选');
    final ids = await saveImport!(file);
    final lost = file.missingImages > 0 ? '，有 ${file.missingImages} 张图片没存上' : '';
    return AgentExecution(
      cardSummary: '已导入 ${ids.length} 笔$lost',
      observationSummary: '已导入 ${ids.length} 笔账单$lost',
      undo: {'action': 'import.preview', 'bill_ids': ids, 'marks': await _importMarks(ids)},
      observationData: {'bill_ids': ids},
    );
  }

  /// 导入的每笔账单现在的样子，撤销时靠它认出后来动过的。
  /// 退款和图片改了账单版本号不动，连删掉的一起记各自的版本号；标签另记一份。
  Future<Map<String, Map<String, dynamic>>> _importMarks(List<int> billIds) async {
    final bills = await BillRepository(db).getBillsByIds(billIds);
    // 一次导入可能很多笔，整表读出来分组，不按编号拼查询。
    final refunds = await db.select(db.refunds).get();
    final images = await db.select(db.attachments).get();
    final links = await (db.select(db.billTags)..where((t) => t.deletedAt.isNull())).get();
    final byBill = {for (final b in bills) b.id: <String>[]};
    final billOfRefund = {for (final r in refunds) r.id: r.billId};
    for (final r in refunds) {
      byBill[r.billId]?.add('r${r.id}:${r.rev}');
    }
    // 物品、存钱目标、时光的图片编号可能和退款撞上，只认账单和退款的。
    for (final a in images) {
      final owner = switch (a.ownerType) {
        AttachmentOwnerType.bill => a.ownerId,
        AttachmentOwnerType.refund => billOfRefund[a.ownerId],
        AttachmentOwnerType.item || AttachmentOwnerType.savingsGoal || AttachmentOwnerType.moment => null,
      };
      byBill[owner]?.add('a${a.id}:${a.rev}');
    }
    final tags = <int, List<int>>{};
    for (final l in links) {
      (tags[l.billId] ??= []).add(l.tagId);
    }
    return {
      for (final b in bills)
        '${b.id}': {
          'rev': b.rev,
          'tags': (tags[b.id] ?? <int>[])..sort(),
          'rows': byBill[b.id]!..sort(),
        },
    };
  }

  /// 撤销导入：只删导入后没再动过的。
  Future<String> _undoImport(Map<String, dynamic> undo) async {
    final ids = [for (final id in undo['bill_ids'] as List) (id as num).toInt()];
    final bills = await BillRepository(db).getBillsByIds(ids);
    final now = await _importMarks(ids);
    final marks = undo['marks'] as Map?;
    // 整个标签被删掉不算改过这笔账单。
    final alive = {for (final t in await (db.select(db.tags)..where((t) => t.deletedAt.isNull())).get()) t.id};
    bool untouched(Bill b) {
      final current = now['${b.id}']!;
      // 旧版记录没存版本号，分不清退款和图片是不是导入时带的：有就留下。
      if (marks == null) return b.rev == 1 && (current['rows'] as List).isEmpty;
      final then = marks['${b.id}'] as Map?;
      return then != null &&
          then['rev'] == b.rev &&
          (then['rows'] as List).join(',') == (current['rows'] as List).join(',') &&
          (then['tags'] as List).where(alive.contains).join(',') == (current['tags'] as List).join(',');
    }

    final gone = [for (final b in bills) if (untouched(b)) b.id];
    final kept = bills.length - gone.length;
    final why = marks == null ? '后来改过或分不清有没有改过' : '后来改过';
    if (gone.isEmpty && kept > 0) throw AgentActionException('这次导入的账单$why，没有撤销');
    await BillRepository(db).batchDeleteBills(gone);
    return '已撤销，删掉了这次导入的 ${gone.length} 笔${kept > 0 ? '，$kept 笔$why，没有动' : ''}';
  }

  Future<AgentExecution> _executeBillUpdate(AgentPreparedAction prep) async {
    final norm = prep.normalized;
    final billId = norm['bill_id'] as int;
    final old = Map<String, dynamic>.from(norm['old'] as Map);
    final next = Map<String, dynamic>.from(norm['new'] as Map);
    late final Map<String, dynamic> after;
    try {
      await db.transaction(() async {
        await _assertBillSnapshots([old]);
        int? changed(String key) => next[key] == old[key] ? null : next[key] as int?;
        final gone = await _goneTarget(
          categoryId: changed('category_id'),
          accountId: changed('account_id'),
          memberId: changed('member_id'),
          tagIds: [
            for (final id in next['tag_ids'] as List)
              if (!(old['tag_ids'] as List).contains(id)) (id as num).toInt(),
          ],
        );
        if (gone != null) throw AgentActionException('要改成的$gone刚刚删掉了，请重新说一次');
        await BillRepository(db).updateBill(
          id: billId,
          type: BillType.values.byName(next['type'] as String),
          amountCents: next['amount_cents'] as int,
          categoryId: next['category_id'] as int?,
          account: next['account'] as String? ?? '',
          accountId: next['account_id'] as int?,
          occurredAt: DateTime.fromMillisecondsSinceEpoch(next['occurred_at'] as int),
          note: next['note'] as String? ?? '',
          merchant: next['merchant'] as String? ?? '',
          title: next['title'] as String? ?? '',
          memberId: next['member_id'] as int?,
          tagIds: [for (final id in (next['tag_ids'] as List)) (id as num).toInt()],
          originalAmountCents: next['original_amount_cents'] as int?,
          discountAmountCents: next['discount_cents'] as int?,
        );
        // 记下实际写成了什么，撤销时靠它认出哪些字段后来又被改过。
        after = _billSnapshot((await BillRepository(db).getBill(billId))!, await _billTagIds(billId));
      });
    } on BillAmountLimitError catch (e) {
      // 预览之后又记了退款（退款不动账单版本号）。
      throw AgentActionException(e.message);
    }
    return AgentExecution(
      cardSummary: '已修改',
      observationSummary: '已修改账单 #$billId',
      undo: {
        'action': 'bill.update',
        'bill_id': billId,
        'old': old,
        'new': after,
      },
      observationData: {'bill_id': billId},
    );
  }

  /// 撤销时成组处理的账单字段：金额、原价、优惠是一组。
  static const _billFields = [
    ['type'],
    ['amount_cents', 'original_amount_cents', 'discount_cents'],
    ['category_id'],
    ['account_id', 'account'],
    ['occurred_at'],
    ['note'],
    ['merchant'],
    ['title'],
    ['member_id'],
    ['tag_ids'],
  ];

  static bool _sameField(Iterable<String> group, Map<String, dynamic> a, Map<String, dynamic> b) {
    Object? value(Map<String, dynamic> m, String key) {
      if (key == 'tag_ids') return ([for (final id in m[key] as List) (id as num).toInt()]..sort()).join(',');
      // 有账户 id 时名字只是跟着走的（账户改名会改它）。
      if (key == 'account' && m['account_id'] != null) return null;
      return m[key];
    }

    return group.every((key) => value(a, key) == value(b, key));
  }

  /// 把 [groups] 这几组字段写回 [old] 里的值，其他字段保持现在的。
  Future<void> _restoreBillFields(
    Map<String, dynamic> current,
    Map<String, dynamic> old,
    List<List<String>> groups,
  ) async {
    if (groups.isEmpty) return;
    final next = {
      ...current,
      for (final group in groups)
        for (final key in group) key: old[key],
    };
    bool touched(String key) => groups.any((g) => g.contains(key));
    final tags = touched('tag_ids') ? [for (final t in next['tag_ids'] as List) (t as num).toInt()] : null;
    final had = [for (final t in current['tag_ids'] as List) (t as num).toInt()];
    final gone = await _goneTarget(
      categoryId: touched('category_id') ? next['category_id'] as int? : null,
      accountId: touched('account_id') ? next['account_id'] as int? : null,
      memberId: touched('member_id') ? next['member_id'] as int? : null,
      tagIds: [...?tags?.where((t) => !had.contains(t))],
    );
    if (gone != null) throw AgentActionException('没有撤销：原来的$gone已经删掉了');
    try {
      await BillRepository(db).updateBill(
        id: current['id'] as int,
        type: BillType.values.byName(next['type'] as String),
        amountCents: next['amount_cents'] as int,
        categoryId: next['category_id'] as int?,
        // 有 id 的按账户现在的名字写。
        account: next['account_id'] != null && touched('account_id') ? '' : next['account'] as String? ?? '',
        accountId: next['account_id'] as int?,
        occurredAt: DateTime.fromMillisecondsSinceEpoch(next['occurred_at'] as int),
        note: next['note'] as String? ?? '',
        merchant: next['merchant'] as String? ?? '',
        title: next['title'] as String? ?? '',
        memberId: next['member_id'] as int?,
        tagIds: tags,
        originalAmountCents: next['original_amount_cents'] as int?,
        discountAmountCents: next['discount_cents'] as int?,
      );
    } on BillAmountLimitError catch (e) {
      throw AgentActionException('没有撤销：${e.message}');
    }
  }

  Future<void> _undoBillUpdate(Map<String, dynamic> undo) async {
    final old = Map<String, dynamic>.from(undo['old'] as Map);
    final id = old['id'] as int;
    final bill = await BillRepository(db).getBill(id);
    if (bill == null) throw const AgentActionException('账单已经删掉了，没有撤销');
    if (old['uuid'] != null && bill.uuid != old['uuid']) {
      throw const AgentActionException('原来的账单已不存在，没有撤销');
    }
    final current = _billSnapshot(bill, await _billTagIds(id));
    var after = undo['new'] is Map ? Map<String, dynamic>.from(undo['new'] as Map) : null;
    if (after == null) {
      // 旧版记录没存改后的值：版本号只走了这一步，才能确定没人再动过。
      if (bill.rev != (old['rev'] as int) + 1) {
        throw const AgentActionException('这条记录是旧版本存的，账单后来又改过，没有撤销');
      }
      after = current;
    }
    final changed = [for (final g in _billFields) if (!_sameField(g, old, after)) g];
    if (changed.any((g) => !_sameField(g, current, after!))) {
      throw const AgentActionException('账单后来又改过，没有撤销');
    }
    await _restoreBillFields(current, old, changed);
  }

  Map<String, dynamic> _reimburseSnapshot(Bill b) => {
        'status': b.reimburseStatus.name,
        'reimbursed_amount': b.reimbursedAmount,
        'reimbursed_at': b.reimbursedAt?.millisecondsSinceEpoch,
        'reimburse_note': b.reimburseNote,
      };

  Future<void> _restoreReimburse(int billId, Map<String, dynamic> old) async {
    final repo = BillRepository(db);
    if (await repo.getBill(billId) == null) return;
    final at = old['reimbursed_at'] as int?;
    final status = ReimburseStatus.values.byName(old['reimburse_status'] as String);
    // 走仓储校验：期间新记了退款，原来的报销金额可能放不下了。
    try {
      await repo.updateReimbursement(
        billId: billId,
        status: status,
        reimbursedCents: status == ReimburseStatus.done ? old['reimbursed_amount'] as int? ?? 0 : null,
        reimbursedAt: at == null ? null : DateTime.fromMillisecondsSinceEpoch(at),
        reimburseNote: old['reimburse_note'] as String? ?? '',
      );
    } on ArgumentError catch (e) {
      throw AgentActionException('没有撤销：${e.message}');
    }
  }

  Future<AgentExecution> _executeBillBatchUpdate(AgentPreparedAction prep) async {
    final norm = prep.normalized;
    final snapshots = [
      for (final s in (norm['bills'] as List))
        Map<String, dynamic>.from(s as Map),
    ];
    final ids = [for (final s in snapshots) s['id'] as int];
    final repo = BillRepository(db);
    final ledgerId = await _ledgerId();
    final addTags = [for (final t in (norm['add_tag_ids'] as List? ?? const [])) (t as num).toInt()];
    final removeTags = [for (final t in (norm['remove_tag_ids'] as List? ?? const [])) (t as num).toInt()];
    final changed = <Map<String, dynamic>>[];
    await db.transaction(() async {
      await _assertBillSnapshots(snapshots);
      final gone = await _goneTarget(
        categoryId: norm['category_set'] == true ? norm['category_id'] as int? : null,
        accountId: norm['account_set'] == true ? norm['account_id'] as int? : null,
        memberId: norm['member_set'] == true ? norm['member_id'] as int? : null,
        tagIds: addTags,
      );
      if (gone != null) throw AgentActionException('要改成的$gone刚刚删掉了，请重新说一次');
      if (norm['category_set'] == true) {
        await repo.batchSetCategory(ids, norm['category_id'] as int?);
      }
      if (norm['account_set'] == true) {
        await repo.batchSetAccount(ids, norm['account_id'] as int?);
      }
      if (norm['member_set'] == true) {
        await repo.batchSetMember(ids, norm['member_id'] as int?);
      }
      if (addTags.isNotEmpty) await repo.batchAddTags(ids, addTags);
      if (removeTags.isNotEmpty) await repo.batchRemoveTags(ids, removeTags);
      if (norm['reimburse_status'] != null) {
        await repo.batchSetReimbursement(
          ids,
          ReimburseStatus.values.byName(norm['reimburse_status'] as String),
        );
      }
      // 日志只增存改过的值，撤销时与旧值合成完整快照，识别相同修订号的不同内容。
      final tags = await _tagIdsOf(ids);
      final after = {for (final b in await repo.getBillsByIds(ids)) b.id: _billSnapshot(b, tags[b.id] ?? const [])};
      for (final s in snapshots) {
        final next = after[s['id']];
        if (next == null || next['rev'] == s['rev']) continue;
        changed.add({
          ...s,
          'rev_after': next['rev'],
          'changes': {
            for (final key in next.keys)
              if (!_sameField([key], s, next)) key: next[key],
          },
        });
      }
      if (changed.isEmpty) throw const AgentActionException('这些账单都不适用，没有改动');
    });
    final changedIds = [for (final s in changed) s['id'] as int];
    final skipped = ids.length - changedIds.length;
    final note = skipped > 0 ? '，$skipped 笔不适用（刚刚退完款等），没有改' : '';
    return AgentExecution(
      cardSummary: '已批量修改 ${changedIds.length} 笔$note',
      observationSummary: '已批量修改 ${changedIds.length} 笔账单$note',
      undo: {
        'action': 'bill.batch_update',
        'ledger_id': ledgerId,
        'bills': changed,
      },
      observationData: {'bill_ids': changedIds},
    );
  }

  Future<AgentExecution> _executeBillDelete(AgentPreparedAction prep) async {
    final shown = prep.normalized['rows'] as Set<Object>;
    final ids = [for (final b in shown.whereType<Bill>()) b.id];
    final List<BillDeletion> deletions;
    try {
      deletions = await BillRepository(db).batchDeleteBills(ids, expected: shown);
    } on EditConflict {
      throw const AgentActionException('账单、标签、退款或图片已有变化，请重新确认');
    }
    return AgentExecution(
      cardSummary: '已删除 ${ids.length} 笔',
      observationSummary: '已删除 ${ids.length} 笔账单（可撤销）',
      undo: {
        'action': 'bill.delete',
        'bill_ids': ids,
        'deletions': [for (final d in deletions) d.toJson()],
      },
      observationData: {'bill_ids': ids},
    );
  }

  Future<AgentExecution> _executeRefundCreate(AgentPreparedAction prep) async {
    final norm = prep.normalized;
    final billId = norm['bill_id'] as int;
    final amount = norm['amount_cents'] as int;
    final occurredAt = DateTime.fromMillisecondsSinceEpoch(norm['occurred_at'] as int);
    final reason = norm['reason'] as String? ?? '';
    final int refundId;
    try {
      refundId = await RefundRepository(db).addRefund(
        billId: billId,
        amountCents: amount,
        occurredAt: occurredAt,
        reason: reason,
      );
    } on RefundLimitError catch (e) {
      throw AgentActionException(
        e.maxCents <= 0 ? e.message : '退款金额超过可退上限 ${formatCents(e.maxCents, withSymbol: true)}',
      );
    }
    return AgentExecution(
      cardSummary: '已记退款 ${formatCents(amount, withSymbol: true)}',
      observationSummary: '已为账单 #$billId 记退款 ${formatCents(amount, withSymbol: true)}',
      undo: {
        'action': 'refund.create',
        'refund_id': refundId,
        'bill_id': billId,
        'new': {'amount': amount, 'at': norm['occurred_at'], 'reason': reason},
      },
      observationData: {'refund_id': refundId, 'bill_id': billId},
    );
  }

  Future<AgentExecution> _executeReimburseUpdate(AgentPreparedAction prep) async {
    final norm = prep.normalized;
    final billId = norm['bill_id'] as int;
    final status = ReimburseStatus.values.byName(norm['status'] as String);
    final amount = norm['reimbursed_amount_cents'] as int;
    final note = norm['note'] as String? ?? '';
    late final Map<String, dynamic> after;
    try {
      await db.transaction(() async {
        if (!sameContent(await BillRepository(db).getBill(billId), norm['source'] as Bill)) {
          throw const AgentActionException('账单已有变化，请重新确认');
        }
        await BillRepository(db).updateReimbursement(
          billId: billId,
          status: status,
          reimbursedCents: status == ReimburseStatus.done ? amount : null,
          reimburseNote: note,
        );
        after = _reimburseSnapshot((await BillRepository(db).getBill(billId))!);
      });
    } on ArgumentError catch (e) {
      throw AgentActionException('${e.message}');
    }
    return AgentExecution(
      cardSummary: '已修改报销状态',
      observationSummary: '已修改账单 #$billId 的报销状态为 ${_reimburseLabel(status)}',
      undo: {
        'action': 'reimburse.update',
        'bill_id': billId,
        'old': norm['old'],
        'new': after,
      },
      observationData: {'bill_id': billId},
    );
  }

  Future<AgentExecution> _executeBudgetSet(AgentPreparedAction prep) => db.transaction(() async {
    final norm = prep.normalized;
    final ledgerId = norm['ledger_id'] as int;
    final existingId = norm['existing_id'] as int?;
    final categoryId = norm['category_id'] as int?;
    final period = norm['period'] as String == 'yearly' ? BudgetPeriod.yearly : BudgetPeriod.monthly;
    final amount = norm['amount_cents'] as int;
    final name = norm['name'] as String? ?? '';
    final old = norm['old'] is Map ? Map<String, dynamic>.from(norm['old'] as Map) : null;
    final repo = BudgetRepository(db);
    // 预览之后这项预算被改过、删掉，或者别人刚建了同一项，都要重新确认。
    final current = await _budgetOf(ledgerId, period, categoryId);
    if (current?.id != existingId || current?.rev != norm['rev']) {
      throw const AgentActionException('这项预算刚刚变过，请重新说一次');
    }
    if (await _goneTarget(categoryId: categoryId) != null) {
      throw const AgentActionException('要设预算的分类刚刚删掉了，请重新说一次');
    }
    if (existingId != null) {
      await repo.updateBudget(
        id: existingId,
        categoryId: categoryId,
        period: period,
        amountCents: amount,
        name: name.isEmpty ? (old?['name'] as String? ?? '') : name,
      );
      return AgentExecution(
        cardSummary: '已修改预算',
        observationSummary: '已修改预算为 ${formatCents(amount, withSymbol: true)}',
        undo: {
          'action': 'budget.set',
          'existing_id': existingId,
          'ledger_id': ledgerId,
          'category_id': categoryId,
          'period': period.name,
          'old': old,
          'new': {'amount': amount, 'name': (await _budgetOf(ledgerId, period, categoryId))!.name},
        },
        observationData: {'budget_id': existingId},
      );
    }
    final newId = await repo.createBudget(
      ledgerId: ledgerId,
      categoryId: categoryId,
      period: period,
      amountCents: amount,
      name: name,
    );
    return AgentExecution(
      cardSummary: '已新建预算',
      observationSummary: '已新建预算 ${formatCents(amount, withSymbol: true)}',
      undo: {
        'action': 'budget.set',
        'existing_id': null,
        'created_id': newId,
        'ledger_id': ledgerId,
        'category_id': categoryId,
        'period': period.name,
        'new': {'amount': amount, 'name': name.trim()},
      },
      observationData: {'budget_id': newId},
    );
  });

  Future<AgentExecution> _executeDefaultAccount(AgentPreparedAction prep) async {
    final norm = prep.normalized;
    final accountId = norm['account_id'] as int;
    final oldId = norm['old_account_id'] as int?;
    final p = prefs;
    if (p == null) throw const AgentActionException('无法保存默认账户设置');
    if (await _goneTarget(accountId: accountId) != null) {
      throw const AgentActionException('要设的账户刚刚删掉了，请重新说一次');
    }
    await p.setInt(defaultAccountKey, accountId);
    return AgentExecution(
      cardSummary: '已修改默认账户',
      observationSummary: '已将默认账户改为「${norm['account_name']}」',
      undo: {
        'action': 'settings.default_account',
        'old_account_id': oldId,
      },
      observationData: {'account_id': accountId},
    );
  }

  // ---------------------------------------------------------------------------
  // 撤销
  // ---------------------------------------------------------------------------

  /// [doneAt] 是这一步当初做成的时间，旧版记录靠它判断。只写数据库的撤销整个在一个事务里。
  Future<String> undo(Map<String, dynamic> undo, {DateTime? doneAt}) => _atomicUndo.contains(undo['action'])
      ? db.transaction(() => _undo(undo, doneAt))
      : _undo(undo, doneAt);

  Future<String> _undoBudgetSet(Map<String, dynamic> undo) async {
    final createdId = (undo['created_id'] as num?)?.toInt();
    final id = createdId ?? (undo['existing_id'] as num?)?.toInt();
    final old = undo['old'] is Map ? Map<String, dynamic>.from(undo['old'] as Map) : null;
    if (id == null || (createdId == null && old == null)) return '已恢复预算';
    final row = await (db.select(db.budgets)..where((b) => b.id.equals(id) & b.deletedAt.isNull()))
        .getSingleOrNull();
    if (row == null) throw const AgentActionException('这项预算后来删掉了，没有撤销');
    final after = undo['new'] is Map ? undo['new'] as Map : null;
    // 旧版记录没存改后的值：新建的还是第 1 版、修改的还是第 2 版，才能确定没人再动过。
    final untouched = after == null
        ? row.rev == (createdId != null ? 1 : 2)
        : row.amount == after['amount'] && row.name == after['name'];
    if (!untouched) throw const AgentActionException('预算后来又改过，没有撤销');
    if (createdId != null) {
      await BudgetRepository(db).deleteBudget(id);
      return '已删除新建的预算';
    }
    // 分类和周期按现在的：分类迁移过的话不能挪回去。
    await BudgetRepository(db).updateBudget(
      id: id,
      categoryId: row.categoryId,
      period: budgetPeriodFrom(row.period),
      amountCents: old!['amount'] as int? ?? 0,
      name: old['name'] as String? ?? '',
    );
    return '已恢复预算';
  }

  Future<String> _undo(Map<String, dynamic> undo, DateTime? doneAt) async {
    final action = undo['action']?.toString() ?? '';
    switch (action) {
      case 'bill.update':
        await _undoBillUpdate(undo);
        return '已恢复修改前的账单内容';
      case 'bill.batch_update':
        final bills = [
          for (final raw in undo['bills'] as List? ?? const []) Map<String, dynamic>.from(raw as Map),
        ];
        var restored = 0;
        var kept = 0;
        final blocked = <String>[];
        final ids = [for (final o in bills) o['id'] as int];
        final tags = await _tagIdsOf(ids);
        final current = {
          for (final b in await BillRepository(db).getBillsByIds(ids)) b.id: b,
        };
        for (final old in bills) {
          final now = current[old['id']];
          // 批量修改之后又单独改过的，不能拿旧内容盖掉。
          if (now == null || (old['rev_after'] != null && now.rev != old['rev_after'])) {
            kept++;
            continue;
          }
          final snapshot = _billSnapshot(now, tags[now.id] ?? const []);
          if (old['changes'] case final Map changes) {
            final expected = {...old, ...Map<String, dynamic>.from(changes)};
            if (!_sameField(snapshot.keys, snapshot, expected)) {
              kept++;
              continue;
            }
          } else {
            // 旧日志没有操作后字段，无法区分批量操作和同版本的后续同步。
            blocked.add('旧版记录缺少修改后的内容，无法核对');
            continue;
          }
          try {
            // 每笔单独一层：这一笔放不回去时只回滚它自己。
            await db.transaction(() async {
              await _restoreBillFields(snapshot, old, [
                for (final g in _billFields)
                  if (!_sameField(g, snapshot, old)) g,
              ]);
              if (now.reimburseStatus.name != old['reimburse_status']) {
                await _restoreReimburse(now.id, old);
              }
            });
            restored++;
          } on AgentActionException catch (e) {
            blocked.add(e.message.replaceFirst('没有撤销：', ''));
          }
        }
        // 一笔都没恢复时不能记成「已撤销」。
        if (restored == 0 && bills.isNotEmpty) {
          throw AgentActionException(blocked.isEmpty
              ? '没有撤销：这些账单后来又改过或删掉了'
              : '没有撤销：${blocked.toSet().join('；')}${kept > 0 ? '，另有 $kept 笔后来又改过或删掉了' : ''}');
        }
        return '已恢复 $restored 笔账单'
            '${kept > 0 ? '，$kept 笔后来又改过或删掉了，没有动' : ''}'
            '${blocked.isEmpty ? '' : '，${blocked.length} 笔放不回原来的内容（${blocked.toSet().join('；')}），没有动'}';
      case 'bill.delete':
        final ids = [for (final id in undo['bill_ids'] as List? ?? const []) (id as num).toInt()];
        final repo = BillRepository(db);
        final restored = undo['deletions'] is List
            ? await repo.restoreDeletions([
                for (final raw in undo['deletions'] as List)
                  BillDeletion.fromJson(Map<String, dynamic>.from(raw as Map)),
              ])
            : await repo.restoreBills(ids, deletedBy: doneAt);
        if (restored == 0 && ids.isNotEmpty) {
          throw const AgentActionException('没有撤销：这些账单后来已经恢复过，或者又改过、删过');
        }
        final kept = ids.length - restored;
        return '已恢复 $restored 笔账单${kept > 0 ? '，$kept 笔后来又动过，没有动' : ''}';
      case 'import.preview':
        return _undoImport(undo);
      case 'refund.create':
        return undoRefundCreate(undo);
      case 'refund.update':
        return undoRefundUpdate(undo);
      case 'refund.delete':
        return undoRefundDelete(undo);
      case 'bill.images':
        return undoBillImages(undo);
      case 'reimburse.update':
        final billId = (undo['bill_id'] as num).toInt();
        final old = Map<String, dynamic>.from(undo['old'] as Map);
        final bill = await BillRepository(db).getBill(billId);
        if (bill == null) throw const AgentActionException('账单已经删掉了，没有撤销');
        final after = undo['new'] is Map ? undo['new'] as Map : null;
        if (after == null) {
          throw const AgentActionException('这条记录是旧版本存的，分不清后来有没有改过报销，没有撤销');
        }
        if (_reimburseSnapshot(bill).entries.any((e) => after[e.key] != e.value)) {
          throw const AgentActionException('报销后来又改过，没有撤销');
        }
        await _restoreReimburse(billId, {...old, 'reimburse_status': old['status']});
        return '已恢复原报销状态';
      case 'budget.set':
        return _undoBudgetSet(undo);
      case 'settings.default_account':
        final p = prefs;
        if (p != null) {
          final oldId = (undo['old_account_id'] as num?)?.toInt();
          if (oldId == null) {
            await p.remove(defaultAccountKey);
          } else {
            await p.setInt(defaultAccountKey, oldId);
          }
        }
        return '已恢复默认账户';
      case 'memory.add':
        final uuid = '${undo['uuid']}';
        await _aiPrefs.deleteRule(AiRuleData(uuid: uuid, text: ''));
        return '已撤销，不记这条了';
      case 'memory.remove':
        if (undo['memories'] case final List uuids) {
          await _aiPrefs.restoreMemories(uuids.cast<String>());
          return '又记住这家店了';
        }
        await _aiPrefs.restoreRule('${undo['uuid']}');
        return '已恢复这条规则';
      case 'prompt.set':
        await _setPrompt((undo['ledger_id'] as num).toInt(), '${undo['old']}');
        return '已恢复原来的要求';
      case 'config.update':
        return undoConfigUpdate(undo);
      case 'settings.update':
        return undoSettings(undo);
      case 'app.run':
        return undoTask(undo);
      default:
        throw AgentActionException('未知的撤销动作：$action');
    }
  }
}
