import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:drift/drift.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../core/utils/money.dart';
import '../data/database/app_database.dart';
import '../data/database/tables.dart';
import '../data/repositories/bill_repository.dart';
import '../data/repositories/budget_repository.dart';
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

/// Agent 动作业务校验失败（参数错误、对象不存在、超过可退金额等）。
class AgentActionException implements Exception {
  const AgentActionException(this.message);
  final String message;
  @override
  String toString() => message;
}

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
        for (final id in (action.arguments['bill_ids'] as List? ?? const [])) (id as num).toInt(),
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
    // 本地日志只保留最近 200 条；preview/undo 里可能包含备注、商户等敏感内容。
    await db.customStatement(
      'DELETE FROM ai_action_logs WHERE id NOT IN '
      '(SELECT id FROM ai_action_logs ORDER BY id DESC LIMIT 200)',
    );
    return id;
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

  Map<String, dynamic> _billSnapshot(Bill b, List<int> tagIds) => {
        'id': b.id,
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
    final from = DateTime.tryParse('${args['date_from'] ?? ''}');
    final to = DateTime.tryParse('${args['date_to'] ?? ''}');
    final all = AssistantRange.all();
    final limit = ((args['limit'] as num?)?.toInt() ?? 8).clamp(1, 20);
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
      final id = raw is num ? raw.toInt() : int.tryParse('$raw');
      if (id == null) throw const AgentActionException('bill_ids 含有无效 id');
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
    final rows = await (db.select(db.billTags)
          ..where((bt) => bt.billId.isIn(billIds) & bt.deletedAt.isNull()))
        .get();
    final out = <int, List<int>>{};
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
    final billId = (args['bill_id'] as num?)?.toInt() ?? int.tryParse('${args['bill_id']}');
    final rawPatch = args['patch'];
    if (billId == null || rawPatch is! Map) {
      throw const AgentActionException('修改账单需要 bill_id 和 patch');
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
      amount = raw is num ? raw.toInt() : (int.tryParse('$raw') ?? 0);
    }
    if (amount <= 0) throw const AgentActionException('金额必须大于 0');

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
    if (patch.containsKey('original_amount_cents')) {
      final raw = patch['original_amount_cents'];
      original = raw is num ? raw.toInt() : (int.tryParse('$raw') ?? original);
    }
    if (patch.containsKey('discount_cents')) {
      final raw = patch['discount_cents'];
      discount = raw is num ? raw.toInt() : (int.tryParse('$raw') ?? discount);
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
    bool changes(Bill b) {
      final tags = tagsOf[b.id] ?? const <int>[];
      return (categorySet && b.categoryId != categoryId) ||
          (accountSet &&
              (b.accountId != accountId || (accountId == null && b.account.isNotEmpty))) ||
          (memberSet && b.memberId != memberId) ||
          (reimburse != null && b.reimburseStatus != reimburse) ||
          addTags.any((t) => !tags.contains(t)) ||
          removeTags.any(tags.contains);
    }

    final bills = usable.where(changes).toList();
    if (bills.isEmpty) throw const AgentActionException('这些账单已经是这样了，不用改');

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
          '${skipped > 0 ? '另有 $skipped 笔本来就是这样或不适用，不会动。' : ''}',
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
    final bills = await BillRepository(db).getBillsByIds(ids);
    if (bills.isEmpty) throw const AgentActionException('这些账单不存在或已删除');
    final snapshots = <Map<String, dynamic>>[];
    final refundIds = <int>[];
    final attachmentIds = <int>[];
    final diff = <AgentDiffLine>[];
    for (final b in bills) {
      final tags = await _billTagIds(b.id);
      snapshots.add(_billSnapshot(b, tags));
      final refunds = await (db.select(db.refunds)
            ..where((r) => r.billId.equals(b.id) & r.deletedAt.isNull()))
          .get();
      final billRefundIds = <int>[];
      for (final r in refunds) {
        refundIds.add(r.id);
        billRefundIds.add(r.id);
      }
      if (billRefundIds.isNotEmpty) {
        final refundAtts = await (db.select(db.attachments)
              ..where((a) =>
                  a.deletedAt.isNull() &
                  a.ownerType.equalsValue(AttachmentOwnerType.refund) &
                  a.ownerId.isIn(billRefundIds)))
            .get();
        for (final a in refundAtts) {
          attachmentIds.add(a.id);
        }
      }
      final billAtts = await (db.select(db.attachments)
            ..where((a) =>
                a.deletedAt.isNull() &
                a.ownerType.equalsValue(AttachmentOwnerType.bill) &
                a.ownerId.equals(b.id)))
          .get();
      for (final a in billAtts) {
        attachmentIds.add(a.id);
      }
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
      normalized: {
        'bills': snapshots,
        'refund_ids': refundIds,
        'attachment_ids': attachmentIds,
      },
    );
  }

  Future<AgentPreparedAction> _prepareRefundCreate(AgentAction action) async {
    final args = action.arguments;
    final billId = (args['bill_id'] as num?)?.toInt() ?? int.tryParse('${args['bill_id']}');
    final amount = (args['amount_cents'] as num?)?.toInt() ?? int.tryParse('${args['amount_cents']}');
    if (billId == null || amount == null) {
      throw const AgentActionException('退款需要 bill_id 和 amount_cents');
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
    final billId = (args['bill_id'] as num?)?.toInt() ?? int.tryParse('${args['bill_id']}');
    final rawStatus = '${args['status'] ?? ''}'.trim();
    final statuses = ReimburseStatus.values.where((s) => s.name == rawStatus).toList();
    if (billId == null || statuses.isEmpty) {
      throw const AgentActionException('修改报销需要 bill_id 和 status（none/pending/done）');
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
      amount = raw == null
          ? max
          : (raw is num ? raw.toInt() : (int.tryParse('$raw') ?? 0));
      if (amount <= 0) throw const AgentActionException('报销金额必须大于 0');
      if (amount > max) {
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
        'rev': bill.rev,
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
    final amount = (args['amount_cents'] as num?)?.toInt() ?? int.tryParse('${args['amount_cents']}');
    if (amount == null || amount <= 0) {
      throw const AgentActionException('预算金额必须大于 0');
    }
    final periodRaw = '${args['period'] ?? 'monthly'}'.trim();
    final period = periodRaw == 'yearly' ? BudgetPeriod.yearly : BudgetPeriod.monthly;
    final categoryRaw = '${args['category'] ?? ''}'.trim();
    final look = await _lookupNames();
    int? categoryId;
    String categoryLabel = '总预算';
    if (categoryRaw.isNotEmpty) {
      final cat = _findCategory(look, categoryRaw);
      if (cat == null) throw AgentActionException('找不到分类「$categoryRaw」');
      final top = cat.parentId == null ? cat : (look['catById'] as Map<int, Category>)[cat.parentId];
      if (top == null) throw AgentActionException('找不到分类「$categoryRaw」');
      categoryId = top.id;
      categoryLabel = top.name;
    }
    final ledgerId = await _ledgerId();
    final existing = await (db.select(db.budgets)
          ..where((b) =>
              b.ledgerId.equals(ledgerId) &
              b.period.equals(period.name) &
              b.deletedAt.isNull() &
              (categoryId == null
                  ? b.categoryId.isNull()
                  : b.categoryId.equals(categoryId)))
          ..limit(1))
        .getSingleOrNull();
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
  Future<void> _assertRevs(List<Map<String, dynamic>> snapshots) async {
    final current = {
      for (final b in await BillRepository(db).getBillsByIds([for (final s in snapshots) s['id'] as int]))
        b.id: b.rev,
    };
    final stale = snapshots.where((s) => current[s['id']] != s['rev']).length;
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
        if (repeated > 0) AgentDiffLine('重复', '$repeated 笔', '账本里已经有，默认不导入'),
        for (final r in reasons.take(5)) AgentDiffLine('跳过', '${r.value} 笔', r.key),
        if (unclear > 0) AgentDiffLine('核对', '$unclear 笔', '金额和原表对不上，请在预览里看一眼'),
        if (bare > 0) AgentDiffLine('没分类', '$bare 笔', '导入后再补，或在预览里选'),
      ],
      normalized: const {},
    );
  }

  Future<AgentExecution> _executeImport(AgentPreparedAction prep) async {
    final file = fileOf?.call('${prep.action.arguments['file'] ?? ''}');
    if (file == null) throw const AgentActionException('这份文件已经不在了，请重新发一次');
    if (file.chosen.isEmpty) throw const AgentActionException('一笔都没勾选');
    final ids = await saveImport!(file);
    return AgentExecution(
      cardSummary: '已导入 ${ids.length} 笔',
      observationSummary: '已导入 ${ids.length} 笔账单',
      undo: {'action': 'import.preview', 'bill_ids': ids},
      observationData: {'bill_ids': ids},
    );
  }

  Future<void> _assertRev(int billId, int expectedRev) async {
    final current = await (db.select(db.bills)
          ..where((b) => b.id.equals(billId) & b.deletedAt.isNull()))
        .getSingleOrNull();
    if (current == null) throw AgentActionException('账单 #$billId 已被删除，请重新发起');
    if (current.rev != expectedRev) {
      throw AgentActionException('账单 #$billId 已被其他设备或其他操作修改，请重新确认');
    }
  }

  Future<AgentExecution> _executeBillUpdate(AgentPreparedAction prep) async {
    final norm = prep.normalized;
    final billId = norm['bill_id'] as int;
    final old = Map<String, dynamic>.from(norm['old'] as Map);
    final next = Map<String, dynamic>.from(norm['new'] as Map);
    await _assertRev(billId, old['rev'] as int);
    final repo = BillRepository(db);
    await repo.updateBill(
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
    return AgentExecution(
      cardSummary: '已修改',
      observationSummary: '已修改账单 #$billId',
      undo: {
        'action': 'bill.update',
        'bill_id': billId,
        'old': old,
      },
      observationData: {'bill_id': billId},
    );
  }

  Future<void> _restoreBillFromSnapshot(Map<String, dynamic> old) async {
    final id = old['id'] as int;
    final current = await BillRepository(db).getBill(id);
    if (current == null) return;
    final tags = [for (final t in (old['tag_ids'] as List)) (t as num).toInt()];
    await BillRepository(db).updateBill(
      id: id,
      type: BillType.values.byName(old['type'] as String),
      amountCents: old['amount_cents'] as int,
      categoryId: old['category_id'] as int?,
      account: old['account'] as String? ?? '',
      accountId: old['account_id'] as int?,
      occurredAt: DateTime.fromMillisecondsSinceEpoch(old['occurred_at'] as int),
      note: old['note'] as String? ?? '',
      merchant: old['merchant'] as String? ?? '',
      title: old['title'] as String? ?? '',
      memberId: old['member_id'] as int?,
      tagIds: tags,
      originalAmountCents: old['original_amount_cents'] as int?,
      discountAmountCents: old['discount_cents'] as int?,
    );
  }

  Future<void> _restoreReimburse(int billId, Map<String, dynamic> old) async {
    final current = await BillRepository(db).getBill(billId);
    if (current == null) return;
    final at = old['reimbursed_at'] as int?;
    await (db.update(db.bills)..where((b) => b.id.equals(billId))).write(
      BillsCompanion(
        reimburseStatus: Value(ReimburseStatus.values.byName(old['reimburse_status'] as String)),
        reimbursedAmount: Value(old['reimbursed_amount'] as int? ?? 0),
        reimbursedAt: Value(at == null ? null : DateTime.fromMillisecondsSinceEpoch(at)),
        reimburseNote: Value(old['reimburse_note'] as String? ?? ''),
        updatedAt: Value(DateTime.now()),
        rev: Value(current.rev + 1),
      ),
    );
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
    await db.transaction(() async {
      await _assertRevs(snapshots);
      if (norm['category_set'] == true) {
        await repo.batchSetCategory(ids, norm['category_id'] as int?);
      }
      if (norm['account_set'] == true) {
        await repo.batchSetAccount(ids, norm['account_id'] as int?);
      }
      if (norm['member_set'] == true) {
        await repo.batchSetMember(ids, norm['member_id'] as int?);
      }
      final addTags = [for (final t in (norm['add_tag_ids'] as List? ?? const [])) (t as num).toInt()];
      final removeTags = [for (final t in (norm['remove_tag_ids'] as List? ?? const [])) (t as num).toInt()];
      if (addTags.isNotEmpty) await repo.batchAddTags(ids, addTags);
      if (removeTags.isNotEmpty) await repo.batchRemoveTags(ids, removeTags);
      if (norm['reimburse_status'] != null) {
        await repo.batchSetReimbursement(
          ids,
          ReimburseStatus.values.byName(norm['reimburse_status'] as String),
        );
      }
    });
    // 撤销时靠它认出哪些账单后来又被改过。
    final after = {for (final b in await repo.getBillsByIds(ids)) b.id: b.rev};
    for (final s in snapshots) {
      s['rev_after'] = after[s['id']];
    }
    return AgentExecution(
      cardSummary: '已批量修改 ${ids.length} 笔',
      observationSummary: '已批量修改 ${ids.length} 笔账单',
      undo: {
        'action': 'bill.batch_update',
        'ledger_id': ledgerId,
        'bills': snapshots,
      },
      observationData: {'bill_ids': ids},
    );
  }

  Future<AgentExecution> _executeBillDelete(AgentPreparedAction prep) async {
    final norm = prep.normalized;
    final snapshots = [
      for (final s in (norm['bills'] as List))
        Map<String, dynamic>.from(s as Map),
    ];
    final ids = [for (final s in snapshots) s['id'] as int];
    await db.transaction(() async {
      await _assertRevs(snapshots);
      await BillRepository(db).batchDeleteBills(ids);
    });
    return AgentExecution(
      cardSummary: '已删除 ${ids.length} 笔',
      observationSummary: '已删除 ${ids.length} 笔账单（可撤销）',
      undo: {
        'action': 'bill.delete',
        'bill_ids': ids,
        'refund_ids': norm['refund_ids'],
        'attachment_ids': norm['attachment_ids'],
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
    final refundId = await RefundRepository(db).addRefund(
      billId: billId,
      amountCents: amount,
      occurredAt: occurredAt,
      reason: reason,
    );
    return AgentExecution(
      cardSummary: '已记退款 ${formatCents(amount, withSymbol: true)}',
      observationSummary: '已为账单 #$billId 记退款 ${formatCents(amount, withSymbol: true)}',
      undo: {
        'action': 'refund.create',
        'refund_id': refundId,
        'bill_id': billId,
      },
      observationData: {'refund_id': refundId, 'bill_id': billId},
    );
  }

  Future<AgentExecution> _executeReimburseUpdate(AgentPreparedAction prep) async {
    final norm = prep.normalized;
    final billId = norm['bill_id'] as int;
    await _assertRev(billId, norm['rev'] as int);
    final status = ReimburseStatus.values.byName(norm['status'] as String);
    final amount = norm['reimbursed_amount_cents'] as int;
    final note = norm['note'] as String? ?? '';
    await BillRepository(db).updateReimbursement(
      billId: billId,
      status: status,
      reimbursedCents: status == ReimburseStatus.done ? amount : null,
      reimburseNote: note,
    );
    return AgentExecution(
      cardSummary: '已修改报销状态',
      observationSummary: '已修改账单 #$billId 的报销状态为 ${_reimburseLabel(status)}',
      undo: {
        'action': 'reimburse.update',
        'bill_id': billId,
        'old': norm['old'],
      },
      observationData: {'bill_id': billId},
    );
  }

  Future<AgentExecution> _executeBudgetSet(AgentPreparedAction prep) async {
    final norm = prep.normalized;
    final ledgerId = norm['ledger_id'] as int;
    final existingId = norm['existing_id'] as int?;
    final categoryId = norm['category_id'] as int?;
    final period = norm['period'] as String == 'yearly' ? BudgetPeriod.yearly : BudgetPeriod.monthly;
    final amount = norm['amount_cents'] as int;
    final name = norm['name'] as String? ?? '';
    final old = norm['old'] is Map ? Map<String, dynamic>.from(norm['old'] as Map) : null;
    final repo = BudgetRepository(db);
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
      },
      observationData: {'budget_id': newId},
    );
  }

  Future<AgentExecution> _executeDefaultAccount(AgentPreparedAction prep) async {
    final norm = prep.normalized;
    final accountId = norm['account_id'] as int;
    final oldId = norm['old_account_id'] as int?;
    final p = prefs;
    if (p == null) throw const AgentActionException('无法保存默认账户设置');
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

  Future<String> undo(Map<String, dynamic> undo) async {
    final action = undo['action']?.toString() ?? '';
    switch (action) {
      case 'bill.update':
        final old = Map<String, dynamic>.from(undo['old'] as Map);
        await _restoreBillFromSnapshot(old);
        return '已恢复修改前的账单内容';
      case 'bill.batch_update':
        final bills = [
          for (final raw in undo['bills'] as List? ?? const []) Map<String, dynamic>.from(raw as Map),
        ];
        var restored = 0;
        await db.transaction(() async {
          final current = {
            for (final b in await BillRepository(db).getBillsByIds([for (final o in bills) o['id'] as int]))
              b.id: b,
          };
          for (final old in bills) {
            final now = current[old['id']];
            if (now == null) continue;
            // 批量修改之后又单独改过的，不能拿旧内容盖掉。
            if (old['rev_after'] != null && now.rev != old['rev_after']) continue;
            await _restoreBillFromSnapshot(old);
            if (now.reimburseStatus.name != old['reimburse_status']) {
              await _restoreReimburse(old['id'] as int, old);
            }
            restored++;
          }
        });
        final kept = bills.length - restored;
        return '已恢复 $restored 笔账单${kept > 0 ? '，$kept 笔后来又改过或删掉了，没有动' : ''}';
      case 'bill.delete':
        final billIds = [for (final id in (undo['bill_ids'] as List? ?? const [])) (id as num).toInt()];
        final refundIds = [for (final id in (undo['refund_ids'] as List? ?? const [])) (id as num).toInt()];
        final attIds = [for (final id in (undo['attachment_ids'] as List? ?? const [])) (id as num).toInt()];
        final now = DateTime.now();
        await db.transaction(() async {
          for (final id in billIds) {
            final row = await (db.select(db.bills)..where((b) => b.id.equals(id))).getSingleOrNull();
            if (row == null || row.deletedAt == null) continue;
            await (db.update(db.bills)..where((b) => b.id.equals(id))).write(
              BillsCompanion(deletedAt: const Value(null), updatedAt: Value(now), rev: Value(row.rev + 1)),
            );
          }
          for (final id in refundIds) {
            final row = await (db.select(db.refunds)..where((r) => r.id.equals(id))).getSingleOrNull();
            if (row == null || row.deletedAt == null) continue;
            await (db.update(db.refunds)..where((r) => r.id.equals(id))).write(
              RefundsCompanion(deletedAt: const Value(null), updatedAt: Value(now), rev: Value(row.rev + 1)),
            );
          }
          for (final id in attIds) {
            final row = await (db.select(db.attachments)..where((a) => a.id.equals(id))).getSingleOrNull();
            if (row == null || row.deletedAt == null) continue;
            await (db.update(db.attachments)..where((a) => a.id.equals(id))).write(
              AttachmentsCompanion(deletedAt: const Value(null), updatedAt: Value(now), rev: Value(row.rev + 1)),
            );
          }
        });
        return '已恢复 ${billIds.length} 笔账单';
      case 'import.preview':
        final ids = [for (final id in undo['bill_ids'] as List) (id as num).toInt()];
        final left = await BillRepository(db).getBillsByIds(ids);
        await BillRepository(db).batchDeleteBills([for (final b in left) b.id]);
        return '已撤销，删掉了这次导入的 ${left.length} 笔';
      case 'refund.create':
        final refundId = (undo['refund_id'] as num?)?.toInt();
        if (refundId != null) await RefundRepository(db).softDeleteRefund(refundId);
        return '已撤销退款';
      case 'refund.update':
        return undoRefundUpdate(undo);
      case 'refund.delete':
        return undoRefundDelete(undo);
      case 'bill.images':
        return undoBillImages(undo);
      case 'reimburse.update':
        final billId = (undo['bill_id'] as num).toInt();
        final old = Map<String, dynamic>.from(undo['old'] as Map);
        await _restoreReimburse(billId, {...old, 'reimburse_status': old['status']});
        return '已恢复原报销状态';
      case 'budget.set':
        final createdId = (undo['created_id'] as num?)?.toInt();
        final existingId = (undo['existing_id'] as num?)?.toInt();
        final period = undo['period'] == 'yearly' ? BudgetPeriod.yearly : BudgetPeriod.monthly;
        final categoryId = (undo['category_id'] as num?)?.toInt();
        if (createdId != null) {
          await BudgetRepository(db).deleteBudget(createdId);
          return '已删除新建的预算';
        }
        if (existingId != null) {
          final old = undo['old'] is Map ? Map<String, dynamic>.from(undo['old'] as Map) : null;
          if (old != null) {
            await BudgetRepository(db).updateBudget(
              id: existingId,
              categoryId: categoryId,
              period: period,
              amountCents: old['amount'] as int? ?? 0,
              name: old['name'] as String? ?? '',
            );
          }
        }
        return '已恢复预算';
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
