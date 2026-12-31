import 'dart:convert';
import 'dart:math' as math;

import 'package:drift/drift.dart';
import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/widgets.dart' show StringCharacters;

import '../core/icons/icon_catalog.dart';
import '../core/utils/money.dart';
import '../core/utils/tag_color.dart';
import '../data/database/app_database.dart';
import '../data/database/tables.dart';
import '../data/recurring/recurring_schedule.dart';
import '../data/repositories/account_repository.dart';
import '../data/repositories/attachment_repository.dart';
import '../data/repositories/bill_merge.dart';
import '../data/repositories/bill_repository.dart';
import '../data/repositories/budget_repository.dart';
import '../data/repositories/category_repository.dart';
import '../data/repositories/event_repository.dart';
import '../data/repositories/item_repository.dart';
import '../data/repositories/ledger_repository.dart';
import '../data/repositories/models.dart';
import '../data/repositories/moment_repository.dart';
import '../data/repositories/recurring_repository.dart';
import '../data/repositories/savings_repository.dart';
import '../data/repositories/tag_repository.dart';
import '../sync/item_recount.dart';
import 'agent_actions.dart';
import 'ai_preferences.dart';
import 'ai_private_words.dart';
import 'assistant_api.dart';

part 'agent_config_bills.dart';
part 'agent_config_more.dart';

/// 一次最多调整多少项配置。
const int _maxConfigChanges = 40;

/// 只影响显示的改动：直接做，能撤销。
const Set<String> directConfigChanges = {
  'category.sort',
  'category.icon',
  'tag.sort',
  'tag.style',
  'account.sort',
  'account.color',
  'item_type.sort',
};

/// 账户能选几种颜色，和 AccountKindIcon.colorCount 一致。
const int _accountColors = 4;

const List<String> _configSections = ['categories', 'tags', 'accounts', 'budgets', 'recurring', 'savings', 'items', 'private_words', 'moments', 'bills'];

/// 少用的几类怎么写，AI 查配置时才告诉它，免得每次提问都带着。
const Map<String, String> configHow = {
  'budgets': '预算新建和修改用 budget.set；删除：{"do":"budget.delete","period":"monthly|yearly","category":"一级分类，空字符串是总预算"}',
  'recurring': '周期记账（rule 写规则标题；type 用 expense|income|transfer）：'
      '{"do":"recurring.add",…} 还可以写 end_date、note、merchant、tags；'
      '{"do":"recurring.update","rule":"房租","amount_cents":320000} 只写要改的字段，可改 title、amount_cents、type、frequency、every_n、start_date、end_date、category、account、note、merchant、tags；'
      '{"do":"recurring.pause","rule":"健身卡","paused":true}，恢复写 false；{"do":"recurring.delete","rule":"…"}',
  'savings': '存钱目标（goal 写目标名称，金额单位是分）：'
      '{"do":"savings.add","name":"旅行","target_cents":500000,"deadline":"2027-06-01","note":""}；'
      '{"do":"savings.update","goal":"旅行","target_cents":600000} 只写要改的字段，可改 name、target_cents、deadline、note；'
      '{"do":"savings.delete","goal":"…"}；'
      '{"do":"savings.deposit","goal":"旅行","amount_cents":50000,"date":"2026-12-01","note":""} 存入，取出用 savings.withdraw；'
      '{"do":"savings.entry_delete","entry_id":1} 删一条存取记录',
  'items': '物品（type 写类型名，item 写物品名）：'
      '{"do":"item_type.add","name":"玩具"}、{"do":"item_type.rename","type":"…","name":"…"}、{"do":"item_type.delete","type":"…"}、'
      '{"do":"item_type.sort","first":["排在最前面的类型"]}、{"do":"item.delete","item":"…"}；'
      '{"do":"item.add","name":"纸尿裤 L 码","type":"纸尿裤","quantity":2,"unit":"包","cost_cents":19800} 还可以写 brand、spec、purchased_at、channel、location、expiry_at、tracking（count 按次数、days 按天数算成本）、target_cents（目标成本）；'
      '{"do":"item.update","item":"…"} 只写要改的，字段同上；'
      '{"do":"item.buy","item":"…","quantity":1,"amount_cents":9900,"date":"","note":""} 又买了；{"do":"item.use","item":"…","quantity":1} 用掉了。日期不写就是今天',
  'accounts': '账户新建和修改还可以写 initial_balance_cents（期初余额，可以是负数）、note、member（归谁，空字符串是不指定）',
  'moments': '时光记录（不是花钱的事：去了哪、做了什么、心情）。账本成员都能看到。'
      '{"do":"moment.add","date":"2026-12-20","title":"","body":"带团子去公园","mood":""}，date 不写就是今天，title、body、mood 至少写一样，mood 只用 开心、平静、期待、疲惫、低落 或留空；'
      '{"do":"moment.update","moment_id":1,"body":"…"} 只写要改的字段，可改 date、title、body、mood；'
      '{"do":"moment.delete","moment_id":1}。照片要用户自己在时光里添加。'
      '收藏（想去的地方、想买的东西、有用的办法）也用 moment.add，多写 "kind":"collect"，title 写它是什么；已有的收藏在 collected 里，改和删同样用 moment_id。'
      '一件事是把几笔账单和几条时光圈在一起（一次出游、一次搬家），明细各自保留，现有的在 events 里：'
      '{"do":"event.add","name":"周六动物园"}；{"do":"event.rename","event":"周六动物园","name":"…"}；'
      '{"do":"event.attach","event":"周六动物园","bill_ids":[12,13],"moment_ids":[4]} 圈进去，bill_ids 用查账得到的账单 id，两样至少写一样；'
      '移出用 event.detach，写法相同；{"do":"event.delete","event":"…"} 只拆掉这件事，账单和时光都留着',
  'bills': '整理已经记下的账单，bill_ids 用查账得到的账单 id：'
      '{"do":"bill.exclude","bill_ids":[12],"excluded":true} 标成不计入收支：账单照常留着、能搜到，不算进支出、收入、预算和统计（帮人垫付的、借出去又还回来的）；改回来写 false。'
      '{"do":"bill.merge","bill_ids":[12,13]} 几笔合成一笔，金额相加，图片、退款、标签并到一笔上，其余几笔进回收站；同一笔记了两次的多写 "amount_cents"，填其中一笔的金额。支出和收入不能合，转账不能合。'
      '{"do":"bill.link","main_id":12,"sub_ids":[13,14]} 把几笔挂到一笔主账单下面（同一次出门的几笔、别人转回来的钱），各自照常计入收支，主账单上能看到合计；只有一层，从账单不能再带从账单。{"do":"bill.unlink","bill_ids":[13]} 解除。'
      '{"do":"bill.restore","bill_ids":[15]} 把回收站里的账单放回账本，退款和图片一起回来；回收站只留三天内删的，现有的在 trash 里。'
      '不要了的识别草稿也在回收站里留三天，要用户自己打开「回收站」放回去',
  'private_words': '遮挡词是用户不想让 AI 看到的人名、小区名，这里只告诉你有几个：{"do":"word.add","word":"…"}、{"do":"word.remove","word":"…"}。对话里的〔隐私1〕就是已经遮住的词，要去掉它就原样写进 word。要看有哪些，打开「AI 习惯」',
};

const _accountKindLabels = {
  AccountKind.wechat: '微信',
  AccountKind.alipay: '支付宝',
  AccountKind.debit: '储蓄卡',
  AccountKind.credit: '信用卡',
  AccountKind.cash: '现金',
  AccountKind.other: '其他',
};

class _ConfigBatchResult {
  final diff = <AgentDiffLine>[];
  final undo = <Map<String, dynamic>>[];
  final categoryBills = <int>{};
  final tagBills = <int>{};
  final accountBills = <int>{};
  bool hasDelete = false;
}

/// 分类、标签、账户的查看与批量调整动作。
extension AgentConfigActions on AgentActionExecutor {
  // ---------------------------------------------------------------------------
  // 只读：config.get
  // ---------------------------------------------------------------------------

  Future<AgentObservation> runConfigGet(AgentAction action) async {
    final ledgerId = await _defaultLedgerId(db);
    final cats = await _activeCategories(db, ledgerId);
    final tags = await _activeTags(db, ledgerId);
    final accounts = await _activeAccounts(db, ledgerId);
    final bills = await (db.select(db.bills)
          ..where((b) => b.ledgerId.equals(ledgerId) & b.deletedAt.isNull()))
        .get();
    final billIds = {for (final b in bills) b.id};

    final categoryCounts = <int, int>{};
    for (final b in bills) {
      final id = b.categoryId;
      if (id != null) categoryCounts[id] = (categoryCounts[id] ?? 0) + 1;
    }

    final links = await (db.select(db.billTags)..where((bt) => bt.deletedAt.isNull())).get();
    final tagBills = <int, Set<int>>{};
    for (final link in links) {
      if (!billIds.contains(link.billId)) continue;
      tagBills.putIfAbsent(link.tagId, () => <int>{}).add(link.billId);
    }

    final accountCounts = <int, int>{};
    final accountByName = {for (final a in accounts) a.name: a.id};
    for (final b in bills) {
      int? id = b.accountId;
      if (id == null && b.account.trim().isNotEmpty) id = accountByName[b.account.trim()];
      if (id != null) accountCounts[id] = (accountCounts[id] ?? 0) + 1;
    }

    Map<String, dynamic> catNode(Category c, {required bool withChildren}) {
      final node = <String, dynamic>{
        'name': c.name,
        if (c.hidden) 'hidden': true,
        'bills': categoryCounts[c.id] ?? 0,
      };
      if (withChildren) {
        node['children'] = [
          for (final child in cats)
            if (child.parentId == c.id) catNode(child, withChildren: false),
        ];
      }
      return node;
    }

    List<Map<String, dynamic>> catTree(CategoryKind kind) => [
          for (final c in cats)
            if (c.parentId == null && c.kind == kind) catNode(c, withChildren: true),
        ];

    Map<String, dynamic> tagNode(Tag t, {required bool withChildren}) {
      final node = <String, dynamic>{
        'name': t.name,
        'bills': tagBills[t.id]?.length ?? 0,
      };
      if (withChildren) {
        node['children'] = [
          for (final child in tags)
            if (child.parentId == t.id) tagNode(child, withChildren: false),
        ];
      }
      return node;
    }

    final tagTree = [
      for (final t in tags)
        if (t.parentId == null) tagNode(t, withChildren: true),
    ];

    final memberName = {
      for (final m in await (db.select(db.members)..where((m) => m.deletedAt.isNull())).get()) m.id: m.name,
    };
    final accountList = [
      for (final a in accounts)
        {
          'name': a.name,
          'kind': a.kind.name,
          if (a.archived) 'archived': true,
          if (a.initialBalance != 0) 'initial_balance_cents': a.initialBalance,
          if (a.note.isNotEmpty) 'note': a.note,
          if (a.memberId != null) 'member': ?memberName[a.memberId],
          'bills': accountCounts[a.id] ?? 0,
        },
    ];

    final budgets = await _activeBudgets(db, ledgerId);
    final now = DateTime.now();
    final yearBills = budgets.isEmpty
        ? const <BillListItem>[]
        : await BillRepository(db).getBillList(start: DateTime(now.year), end: DateTime(now.year + 1));
    int spent(Budget b) => budgetSpentCents(
          b.period == BudgetPeriod.yearly.name
              ? yearBills
              : yearBills.where((it) => it.bill.occurredAt.month == now.month),
          b.categoryId,
          cats,
        );
    final budgetList = [
      for (final b in budgets)
        {
          'period': b.period,
          'category': _budgetCategoryLabel(cats, b.categoryId),
          'amount_cents': b.amount,
          'spent_cents': spent(b),
          'left_cents': b.amount - spent(b),
          if (b.name.isNotEmpty) 'name': b.name,
        },
    ];

    final rules = await _activeRules(db, ledgerId);
    final accountById = {for (final a in accounts) a.id: a};
    final today = dateOnly(DateTime.now());
    final recurringList = [
      for (final r in rules)
        {
          'title': r.title,
          'amount_cents': r.amount,
          'type': r.type.name,
          'category': _ruleCategoryPath(cats, r.categoryId),
          'account': _ruleAccountName(r, accountById),
          'frequency': r.frequency.name,
          'every_n': r.everyN,
          'start_date': occurrenceDateKey(dateOnly(r.startDate)),
          if (r.endDate != null) 'end_date': occurrenceDateKey(dateOnly(r.endDate!)),
          'next_date': _nextOccurrenceKey(r, today),
          'enabled': r.enabled,
        },
    ];

    final goalDetails = [
      for (final d in await SavingsRepository(db).getGoalDetails())
        if (d.goal.ledgerId == ledgerId) d,
    ];
    final savingsList = [
      for (final d in goalDetails)
        {
          'name': d.goal.name,
          'target_cents': d.goal.targetAmount,
          'saved_cents': d.savedCents,
          if (d.overdrawnCents > 0) ...{
            'overdrawn_cents': d.overdrawnCents,
            'needs_check': '待核对：取出的比存入的多',
          },
          if (d.goal.deadline != null)
            'deadline': occurrenceDateKey(dateOnly(d.goal.deadline!)),
          if (d.goal.note.isNotEmpty) 'note': d.goal.note,
          'entries': [
            for (final e in d.entries.take(20))
              {
                'entry_id': e.id,
                'date': occurrenceDateKey(e.occurredAt),
                'amount_cents': e.amount,
                if (e.note.isNotEmpty) 'note': e.note,
              },
          ],
        },
    ];

    final itemTypes = await _activeItemTypes(db, ledgerId);
    final items = await _activeItems(db, ledgerId);
    final typeNameById = {for (final t in itemTypes) t.id: t.name};
    final typeCounts = <int, int>{};
    for (final item in items) {
      final typeId = item.typeId;
      if (typeId != null && typeNameById.containsKey(typeId)) {
        typeCounts[typeId] = (typeCounts[typeId] ?? 0) + 1;
      }
    }
    final itemTypeList = [
      for (final t in itemTypes) {'name': t.name, 'items': typeCounts[t.id] ?? 0},
    ];
    final shownItems = items.take(100).toList();
    final details = {for (final d in await ItemRepository(db).getItemDetails()) d.item.id: d};
    final itemDetails = [for (final i in shownItems) ?details[i.id]];

    final summaryParts = <String>[
      '分类 ${cats.length} 个',
      '标签 ${tags.length} 个',
      '账户 ${accounts.length} 个',
      if (budgets.isNotEmpty) '预算 ${budgets.length} 条',
      if (rules.isNotEmpty) '周期规则 ${rules.length} 条',
      if (goalDetails.isNotEmpty) '存钱目标 ${goalDetails.length} 个',
      if (items.isNotEmpty) '物品 ${items.length} 个',
    ];

    final raw = action.arguments['about'];
    final about = {for (final a in raw is List ? raw : [?raw]) '$a'.trim()};
    // 时光是用户写的私人内容，点名要看才给，不跟着「全部配置」一起发出去。
    if (about.isEmpty) about.addAll(_configSections.where((s) => s != 'moments'));
    for (final a in about) {
      if (!_configSections.contains(a)) {
        throw AgentActionException('没有「$a」这一类，about 只能是 ${_configSections.join('、')}');
      }
    }
    return AgentObservation(
      action: action.name,
      summary: summaryParts.join('、'),
      data: {
        if (about.contains('categories')) ...{
          'expense_categories': catTree(CategoryKind.expense),
          'income_categories': catTree(CategoryKind.income),
        },
        if (about.contains('tags')) 'tags': tagTree,
        if (about.contains('accounts')) 'accounts': accountList,
        if (about.contains('budgets')) 'budgets': budgetList,
        if (about.contains('recurring')) 'recurring': recurringList,
        if (about.contains('savings')) 'savings': savingsList,
        if (about.contains('items')) ...{
          'item_types': itemTypeList,
          'items': [for (final d in itemDetails) _itemInfo(d)],
          if (items.length > shownItems.length) 'items_more': items.length - shownItems.length,
        },
        if (about.contains('private_words'))
          'private_words': (await AiPreferencesRepository(db).privateWords(ledgerId)).length,
        if (about.contains('moments'))
          'moments': [
            for (final m in await MomentRepository(db).getMoments(limit: 30))
              {
                'moment_id': m.moment.id,
                'date': occurrenceDateKey(m.moment.occurredAt),
                if (m.moment.title.isNotEmpty) 'title': m.moment.title,
                if (m.moment.body.isNotEmpty) 'body': m.moment.body,
                if (m.moment.mood.isNotEmpty) 'mood': m.moment.mood,
                if (m.images.isNotEmpty) 'photos': m.images.length,
              },
          ],
        if (about.contains('moments'))
          'collected': [
            for (final m in await MomentRepository(db).getMoments(limit: 30, kind: MomentRepository.collect))
              {
                'moment_id': m.moment.id,
                'date': occurrenceDateKey(m.moment.occurredAt),
                if (m.moment.title.isNotEmpty) 'title': m.moment.title,
                if (m.moment.body.isNotEmpty) 'body': m.moment.body,
                if (m.images.isNotEmpty) 'photos': m.images.length,
              },
          ],
        if (about.contains('bills')) 'trash': await _trashForAgent(db),
        if (about.contains('moments'))
          'events': [
            for (final e in await EventRepository(db).getEvents())
              {
                'name': e.event.title,
                'spent_cents': e.spentCents,
                'bill_ids': [for (final b in e.bills) b.bill.id],
                'moment_ids': [for (final m in e.moments) m.moment.id],
              },
          ],
        'how': [for (final a in about) ?configHow[a]],
      },
    );
  }

  // ---------------------------------------------------------------------------
  // 写动作：config.update
  // ---------------------------------------------------------------------------

  Future<AgentPreparedAction> prepareConfigUpdate(AgentAction action) async {
    final raw = action.arguments['changes'];
    if (raw is! List) throw const AgentActionException('changes 必须是数组');
    if (raw.isEmpty) throw const AgentActionException('没有要调整的内容');
    if (raw.length > _maxConfigChanges) {
      throw const AgentActionException('一次最多调整 $_maxConfigChanges 项，请分成几次');
    }
    final changes = _normalizeChanges(raw);
    final ledgerId = await _defaultLedgerId(db);
    _ConfigBatchResult? result;
    final rollback = Object();
    try {
      await db.transaction(() async {
        result = await _applyConfigChanges(db, ledgerId, changes, recordUndo: false);
        throw rollback;
      });
    } catch (e) {
      if (!identical(e, rollback)) rethrow;
    }
    final r = result!;
    final types = <String>[];
    if (changes.any((c) => '${c['do']}'.startsWith('category.'))) types.add('分类');
    if (changes.any((c) => '${c['do']}'.startsWith('tag.'))) types.add('标签');
    if (changes.any((c) => '${c['do']}'.startsWith('account.'))) types.add('账户');
    if (changes.any((c) => '${c['do']}'.startsWith('budget.'))) types.add('预算');
    if (changes.any((c) => '${c['do']}'.startsWith('recurring.'))) types.add('周期记账');
    if (changes.any((c) => '${c['do']}'.startsWith('savings.'))) types.add('存钱计划');
    if (changes.any((c) =>
        '${c['do']}'.startsWith('item_type.') || '${c['do']}'.startsWith('item.'))) {
      types.add('物品');
    }
    if (changes.any((c) => '${c['do']}'.startsWith('word.'))) types.add('遮挡词');
    if (changes.any((c) => '${c['do']}'.startsWith('moment.'))) types.add('时光');
    if (changes.any((c) => '${c['do']}'.startsWith('event.'))) types.add('一件事');
    final touchesBills = changes.any((c) => _billChanges.contains(c['do']));
    if (touchesBills) types.add('账单');
    final label = types.length == 1
        ? types.first
        : '${types.sublist(0, types.length - 1).join('、')}和${types.last}';
    final parts = <String>[
      if (r.categoryBills.isNotEmpty) '会移动 ${r.categoryBills.length} 笔账单的分类',
      if (r.tagBills.isNotEmpty) '会移动 ${r.tagBills.length} 笔账单的标签',
      if (r.accountBills.isNotEmpty) '会移动 ${r.accountBills.length} 笔账单的账户',
      if (touchesBills) '会改动下面列出的账单',
    ];
    return AgentPreparedAction(
      action: action,
      summary: '调整$label（${changes.length} 项）',
      preview: parts.isEmpty ? '不影响已有账单。' : '${parts.join('，')}。',
      diff: r.diff,
      normalized: {'changes': changes},
      warning: r.hasDelete ? '删除和合并不能撤销，请看清楚再确认。' : '',
      canUndo: !r.hasDelete,
      direct: changes.every((c) => directConfigChanges.contains(c['do'])),
    );
  }

  Future<AgentExecution> executeConfigUpdate(AgentPreparedAction prep) async {
    final raw = prep.normalized['changes'];
    if (raw is! List || raw.isEmpty) {
      throw const AgentActionException('没有要调整的内容，请重新说一次');
    }
    final changes = [
      for (final c in raw) Map<String, dynamic>.from(c as Map),
    ];
    final ledgerId = await _defaultLedgerId(db);
    late _ConfigBatchResult result;
    try {
      result = await db.transaction(
        () => _applyConfigChanges(db, ledgerId, changes, recordUndo: prep.canUndo),
      );
    } on AgentActionException catch (e) {
      throw AgentActionException('${e.message}，请重新说一次');
    }
    final canUndo = prep.canUndo && !result.hasDelete;
    return AgentExecution(
      cardSummary: '已完成 ${changes.length} 项调整',
      observationSummary: '已完成 ${changes.length} 项调整',
      undo: canUndo ? {'action': 'config.update', 'entries': result.undo} : const {},
    );
  }

  Future<String> undoConfigUpdate(Map<String, dynamic> undo) async {
    final entries = [
      for (final raw in (undo['entries'] as List? ?? const []))
        if (raw is Map) Map<String, dynamic>.from(raw),
    ];
    var restored = 0;
    var kept = 0;
    final blocked = <String>[];
    for (final entry in entries.reversed) {
      var ok = false;
      try {
        // 单独一层：这一项撤到一半出错时只回滚它自己。
        ok = await db.transaction(() => _undoConfigEntry(db, entry));
      } on _UndoBlocked catch (e) {
        blocked.add(e.reason);
        continue;
      } catch (_) {
        ok = false;
      }
      if (ok) {
        restored++;
      } else {
        kept++;
      }
    }
    // 一项都没撤成：卡片保持「已完成」，只说原因。
    if (restored == 0 && blocked.isNotEmpty) throw AgentActionException('没有撤销：${blocked.join('；')}');
    return '已撤销 $restored 项${kept > 0 ? '，$kept 项后来已经在用，没有动' : ''}'
        '${blocked.isEmpty ? '' : '，${blocked.length} 项没有撤销（${blocked.join('；')}）'}';
  }

  /// 支出和收入里都找；[kind] 写了就只找那一边。
  Future<({Category category, String path})?> findCategoryByName(String name, {Object? kind}) async {
    final all = await _activeCategories(db, await _defaultLedgerId(db));
    for (final k in kind == null ? CategoryKind.values : [_parseCategoryKind(kind)]) {
      final found = _findCategory(all, kind: k, raw: name);
      if (found != null) return (category: found, path: _categoryPath(all, found));
    }
    return null;
  }

  Future<Tag?> findTagByName(String name) async =>
      _findTag(await _activeTags(db, await _defaultLedgerId(db)), name);

  Future<Account?> findAccountByName(String name) async =>
      _findAccount(await _activeAccounts(db, await _defaultLedgerId(db)), name);
}

// ---------------------------------------------------------------------------
// 规范化
// ---------------------------------------------------------------------------

List<Map<String, dynamic>> _normalizeChanges(List raw) {
  final out = <Map<String, dynamic>>[];
  for (var i = 0; i < raw.length; i++) {
    try {
      out.add(_normalizeChange(raw[i]));
    } on AgentActionException catch (e) {
      throw AgentActionException('第 ${i + 1} 条：${e.message}');
    }
  }
  return out;
}

Map<String, dynamic> _normalizeChange(Object? raw) {
  if (raw is! Map) throw const AgentActionException('格式不对，需要是一个对象');
  final map = Map<String, dynamic>.from(raw);
  final doName = '${map['do'] ?? ''}'.trim();
  if (doName.isEmpty) throw const AgentActionException('缺少 do');
  if (_billChanges.contains(doName)) return _normalizeBills(doName, map);
  if (_moreChanges.contains(doName)) return _normalizeMore(doName, map);
  switch (doName) {
    case 'category.add':
      return {
        'do': doName,
        'kind': _parseCategoryKind(map['kind']).name,
        'name': _requireText(map['name'], '分类名'),
        'parent': _optionalText(map['parent']),
      };
    case 'category.rename':
      return {
        'do': doName,
        'kind': _parseCategoryKind(map['kind']).name,
        'category': _requireText(map['category'], '分类'),
        'name': _requireText(map['name'], '分类名'),
      };
    case 'category.move':
      return {
        'do': doName,
        'kind': _parseCategoryKind(map['kind']).name,
        'category': _requireText(map['category'], '分类'),
        'parent': _optionalText(map['parent']),
      };
    case 'category.hide':
      if (map['hidden'] is! bool) throw const AgentActionException('hidden 必须是 true 或 false');
      return {
        'do': doName,
        'kind': _parseCategoryKind(map['kind']).name,
        'category': _requireText(map['category'], '分类'),
        'hidden': map['hidden'],
      };
    case 'category.delete':
      return {
        'do': doName,
        'kind': _parseCategoryKind(map['kind']).name,
        'category': _requireText(map['category'], '分类'),
        'move_to': _optionalText(map['move_to']),
      };
    case 'tag.add':
      return {
        'do': doName,
        'name': _requireText(map['name'], '标签名'),
        'parent': _optionalText(map['parent']),
      };
    case 'tag.rename':
      return {
        'do': doName,
        'tag': _requireText(map['tag'], '标签'),
        'name': _requireText(map['name'], '标签名'),
      };
    case 'tag.move':
      return {
        'do': doName,
        'tag': _requireText(map['tag'], '标签'),
        'parent': _optionalText(map['parent']),
      };
    case 'tag.delete':
      return {
        'do': doName,
        'tag': _requireText(map['tag'], '标签'),
        'move_to': _optionalText(map['move_to']),
      };
    case 'account.add':
      return {
        'do': doName,
        'name': _requireText(map['name'], '账户名'),
        'kind': _parseAccountKind(map['kind']).name,
        ..._accountExtras(map),
      };
    case 'account.update':
      final out = <String, dynamic>{
        'do': doName,
        'account': _requireText(map['account'], '账户'),
      };
      if (map.containsKey('name')) out['name'] = _requireText(map['name'], '账户名');
      if (map.containsKey('kind')) out['kind'] = _parseAccountKind(map['kind']).name;
      if (map.containsKey('archived')) {
        if (map['archived'] is! bool) {
          throw const AgentActionException('archived 必须是 true 或 false');
        }
        out['archived'] = map['archived'];
      }
      out.addAll(_accountExtras(map));
      if (out.length == 2) {
        throw const AgentActionException('没有要修改的字段（name、kind、archived、initial_balance_cents、note 或 member）');
      }
      return out;
    case 'account.delete':
      return {
        'do': doName,
        'account': _requireText(map['account'], '账户'),
        'move_to': _optionalText(map['move_to']),
      };
    case 'budget.delete':
      return {
        'do': doName,
        'period': _parseBudgetPeriod(map['period']).name,
        'category': _optionalText(map['category']) ?? '',
      };
    case 'recurring.add':
      return {
        'do': doName,
        'title': _requireText(map['title'], '周期记账标题'),
        'amount_cents': _requirePositiveInt(map['amount_cents'], '金额'),
        'type': _parseBillType(map['type']).name,
        'frequency': _parseFrequency(map['frequency']).name,
        'every_n': _parseEveryN(map['every_n']),
        'start_date': _requireDateText(map['start_date'], '开始日期'),
        if (map.containsKey('end_date'))
          'end_date': _optionalDateText(map['end_date'], '结束日期'),
        'category': _optionalText(map['category']) ?? '',
        'account': _optionalText(map['account']) ?? '',
        'note': '${map['note'] ?? ''}'.trim(),
        'merchant': '${map['merchant'] ?? ''}'.trim(),
        if (map.containsKey('tags')) 'tags': _parseTextList(map['tags'], '标签'),
      };
    case 'recurring.update':
      final out = <String, dynamic>{
        'do': doName,
        'rule': _requireText(map['rule'], '周期记账'),
      };
      if (map.containsKey('title')) out['title'] = _requireText(map['title'], '标题');
      if (map.containsKey('amount_cents')) {
        out['amount_cents'] = _requirePositiveInt(map['amount_cents'], '金额');
      }
      if (map.containsKey('type')) out['type'] = _parseBillType(map['type']).name;
      if (map.containsKey('frequency')) {
        out['frequency'] = _parseFrequency(map['frequency']).name;
      }
      if (map.containsKey('every_n')) out['every_n'] = _parseEveryN(map['every_n']);
      if (map.containsKey('start_date')) {
        out['start_date'] = _requireDateText(map['start_date'], '开始日期');
      }
      if (map.containsKey('end_date')) {
        out['end_date'] = _optionalDateText(map['end_date'], '结束日期');
      }
      if (map.containsKey('category')) out['category'] = _optionalText(map['category']) ?? '';
      if (map.containsKey('account')) out['account'] = _optionalText(map['account']) ?? '';
      if (map.containsKey('note')) out['note'] = '${map['note'] ?? ''}'.trim();
      if (map.containsKey('merchant')) out['merchant'] = '${map['merchant'] ?? ''}'.trim();
      if (map.containsKey('tags')) out['tags'] = _parseTextList(map['tags'], '标签');
      if (out.length == 2) {
        throw const AgentActionException(
          '没有要修改的字段（title、amount_cents、type、frequency、every_n、start_date、end_date、category、account、note、merchant 或 tags）',
        );
      }
      return out;
    case 'recurring.pause':
      if (map['paused'] is! bool) throw const AgentActionException('paused 必须是 true 或 false');
      return {
        'do': doName,
        'rule': _requireText(map['rule'], '周期记账'),
        'paused': map['paused'],
      };
    case 'recurring.delete':
      return {
        'do': doName,
        'rule': _requireText(map['rule'], '周期记账'),
      };
    case 'savings.add':
      return {
        'do': doName,
        'name': _requireText(map['name'], '存钱目标名称'),
        'target_cents': _requirePositiveInt(map['target_cents'], '目标金额'),
        'deadline': _optionalDateText(map['deadline'], '截止日'),
        'note': '${map['note'] ?? ''}'.trim(),
      };
    case 'savings.update':
      final out = <String, dynamic>{
        'do': doName,
        'goal': _requireText(map['goal'], '存钱目标'),
      };
      if (map.containsKey('name')) out['name'] = _requireText(map['name'], '名称');
      if (map.containsKey('target_cents')) {
        out['target_cents'] = _requirePositiveInt(map['target_cents'], '目标金额');
      }
      if (map.containsKey('deadline')) {
        out['deadline'] = _optionalDateText(map['deadline'], '截止日');
      }
      if (map.containsKey('note')) out['note'] = '${map['note'] ?? ''}'.trim();
      if (out.length == 2) {
        throw const AgentActionException('没有要修改的字段（name、target_cents、deadline 或 note）');
      }
      return out;
    case 'savings.delete':
      return {
        'do': doName,
        'goal': _requireText(map['goal'], '存钱目标'),
      };
    case 'item_type.add':
      return {
        'do': doName,
        'name': _requireText(map['name'], '类型名称'),
      };
    case 'item_type.rename':
      return {
        'do': doName,
        'type': _requireText(map['type'], '物品类型'),
        'name': _requireText(map['name'], '类型名称'),
      };
    case 'item_type.delete':
      return {
        'do': doName,
        'type': _requireText(map['type'], '物品类型'),
      };
    case 'item.rename':
      return {
        'do': doName,
        'item': _requireText(map['item'], '物品'),
        'name': _requireText(map['name'], '物品名称'),
      };
    case 'item.delete':
      return {
        'do': doName,
        'item': _requireText(map['item'], '物品'),
      };
    case 'category.sort':
      return {
        'do': doName,
        'kind': _parseCategoryKind(map['kind']).name,
        'parent': _optionalText(map['parent']),
        'first': _requireNames(map['first']),
      };
    case 'tag.sort':
      return {'do': doName, 'parent': _optionalText(map['parent']), 'first': _requireNames(map['first'])};
    case 'account.sort':
    case 'item_type.sort':
      return {'do': doName, 'first': _requireNames(map['first'])};
    case 'category.icon':
      final icon = _requireText(map['icon'], '图标');
      final found = builtinIcons.where((i) => i.name == icon || i.ref == icon).firstOrNull;
      if (found == null) {
        throw AgentActionException('没有「$icon」图标，只能选：${[for (final i in builtinIcons) i.name].join('、')}');
      }
      return {
        'do': doName,
        'kind': _parseCategoryKind(map['kind']).name,
        'category': _requireText(map['category'], '分类'),
        'icon': found.ref,
      };
    case 'tag.style':
      final color = _optionalText(map['color']);
      if (color != null && normalizeTagColorHex(color).isEmpty) {
        throw const AgentActionException('颜色写成 #RRGGBB');
      }
      final emoji = _optionalText(map['emoji']);
      if (color == null && emoji == null) throw const AgentActionException('要给 color 或 emoji');
      if (emoji != null && emoji.characters.length > 1) throw const AgentActionException('emoji 只能是一个表情');
      return {
        'do': doName,
        'tag': _requireText(map['tag'], '标签'),
        'color': ?(color == null ? null : normalizeTagColorHex(color)),
        'emoji': ?emoji,
      };
    case 'account.color':
      final color = readAgentInt(map['color']);
      if (color == null || color < 1 || color > _accountColors) {
        throw const AgentActionException('账户颜色只能是 1 到 $_accountColors');
      }
      return {'do': doName, 'account': _requireText(map['account'], '账户'), 'color': color - 1};
    default:
      throw AgentActionException('不支持的操作「$doName」');
  }
}

/// 账户的期初余额、备注、归属成员；只取写了的。
Map<String, dynamic> _accountExtras(Map<String, dynamic> map) {
  final cents = map['initial_balance_cents'];
  return {
    if (cents != null)
      'initial_balance_cents': readAgentInt(cents) ??
          (throw const AgentActionException('initial_balance_cents 必须是整数（分）')),
    if (map.containsKey('note')) 'note': '${map['note'] ?? ''}'.trim(),
    if (map.containsKey('member')) 'member': '${map['member'] ?? ''}'.trim(),
  };
}

Future<int?> _memberIdOf(AppDatabase db, String? name) async {
  if (name == null || name.isEmpty) return null;
  final all = await (db.select(db.members)..where((m) => m.deletedAt.isNull())).get();
  return (all.where((m) => m.name == name).firstOrNull ?? (throw AgentActionException('找不到成员「$name」'))).id;
}

String _requireText(Object? raw, String what) {
  final text = '${raw ?? ''}'.trim();
  if (text.isEmpty) throw AgentActionException('$what不能为空');
  return text;
}

List<String> _requireNames(Object? raw) {
  final names = _parseTextList(raw, 'first');
  if (names.isEmpty) throw const AgentActionException('first 要写排在最前面的名字');
  return names;
}

String? _optionalText(Object? raw) {
  if (raw == null) return null;
  final text = '$raw'.trim();
  return text.isEmpty ? null : text;
}

CategoryKind _parseCategoryKind(Object? raw) {
  final text = '${raw ?? ''}'.trim();
  if (text.isEmpty) return CategoryKind.expense;
  for (final kind in CategoryKind.values) {
    if (kind.name == text) return kind;
  }
  throw AgentActionException('不支持的分类类型「$text」（只能是 expense 或 income）');
}

AccountKind _parseAccountKind(Object? raw) {
  final text = '${raw ?? ''}'.trim();
  if (text.isEmpty) return AccountKind.other;
  for (final kind in AccountKind.values) {
    if (kind.name == text) return kind;
  }
  throw AgentActionException(
    '不支持的账户类型「$text」（只能是 wechat、alipay、debit、credit、cash、other）',
  );
}

BudgetPeriod _parseBudgetPeriod(Object? raw) {
  final text = '${raw ?? ''}'.trim();
  if (text.isEmpty) return BudgetPeriod.monthly;
  if (text == 'monthly') return BudgetPeriod.monthly;
  if (text == 'yearly') return BudgetPeriod.yearly;
  throw AgentActionException('不支持的预算周期「$text」（只能是 monthly 或 yearly）');
}

RecurringFrequency _parseFrequency(Object? raw) {
  final text = '${raw ?? ''}'.trim();
  for (final f in RecurringFrequency.values) {
    if (f.name == text) return f;
  }
  if (text.isEmpty) {
    throw const AgentActionException('缺少频率（daily、weekly、monthly 或 yearly）');
  }
  throw AgentActionException('不支持的频率「$text」（只能是 daily、weekly、monthly 或 yearly）');
}

BillType _parseBillType(Object? raw) {
  final text = '${raw ?? ''}'.trim();
  if (text.isEmpty) return BillType.expense;
  for (final t in BillType.values) {
    if (t.name == text) return t;
  }
  throw AgentActionException('不支持的收支类型「$text」（只能是 expense、income 或 transfer）');
}

int _requirePositiveInt(Object? raw, String what) {
  final value = readAgentInt(raw);
  if (value == null) throw AgentActionException('$what必须是整数');
  if (value <= 0) throw AgentActionException('$what必须大于 0');
  return value;
}

int _parseEveryN(Object? raw) {
  final text = '${raw ?? ''}'.trim();
  if (text.isEmpty) return 1;
  final value = readAgentInt(raw);
  if (value == null) throw const AgentActionException('间隔必须是整数');
  if (value < 1) throw const AgentActionException('间隔至少为 1');
  return value;
}

DateTime _parseDate(Object? raw, String what) {
  final text = '${raw ?? ''}'.trim();
  final key = text.length >= 10 ? text.substring(0, 10) : text;
  final d = tryParseOccurrenceDateKey(key);
  if (d == null) throw AgentActionException('$what格式不对，写成 YYYY-MM-DD');
  return d;
}

String _requireDateText(Object? raw, String what) => occurrenceDateKey(_parseDate(raw, what));

String? _optionalDateText(Object? raw, String what) {
  final text = _optionalText(raw);
  return text == null ? null : occurrenceDateKey(_parseDate(text, what));
}

List<String> _parseTextList(Object? raw, String what) {
  if (raw == null) return const [];
  if (raw is! List) throw AgentActionException('$what必须是数组');
  return [
    for (final item in raw)
      if ('${item ?? ''}'.trim().isNotEmpty) '${item ?? ''}'.trim(),
  ];
}

String _errorText(Object error) {
  if (error is ArgumentError) {
    final message = error.message;
    return message == null ? '$error' : '$message';
  }
  if (error is StateError) return error.message;
  return '$error';
}

// ---------------------------------------------------------------------------
// 依次执行（预演和执行共用）
// ---------------------------------------------------------------------------

Future<_ConfigBatchResult> _applyConfigChanges(
  AppDatabase db,
  int ledgerId,
  List<Map<String, dynamic>> changes, {
  required bool recordUndo,
}) async {
  final result = _ConfigBatchResult();
  for (var i = 0; i < changes.length; i++) {
    try {
      final had = result.undo.length;
      await _applyConfigChange(db, ledgerId, changes[i], result, recordUndo: recordUndo);
      // 记下改完的样子。排序和物品那几种自己记。
      final entry = result.undo.length > had ? result.undo.last : null;
      if (entry != null &&
          !_sortLabels.containsKey(entry['do']) &&
          !_moreChanges.contains(entry['do']) &&
          !_billChanges.contains(entry['do'])) {
        entry['new'] = await _rowFields(db, entry['do'] as String, entry['id'] as int);
      }
    } on AgentActionException catch (e) {
      throw AgentActionException('第 ${i + 1} 条：${e.message}');
    } on StateError catch (e) {
      throw AgentActionException('第 ${i + 1} 条：${_errorText(e)}');
    } on ArgumentError catch (e) {
      throw AgentActionException('第 ${i + 1} 条：${_errorText(e)}');
    }
  }
  return result;
}

Future<void> _applyConfigChange(
  AppDatabase db,
  int ledgerId,
  Map<String, dynamic> change,
  _ConfigBatchResult result, {
  required bool recordUndo,
}) async {
  final doName = change['do'] as String;
  if (_billChanges.contains(doName)) return _applyBills(db, change, result, recordUndo: recordUndo);
  if (_moreChanges.contains(doName)) return _applyMore(db, ledgerId, change, result, recordUndo: recordUndo);
  switch (doName) {
    case 'category.sort':
      final kind = CategoryKind.values.byName(change['kind'] as String);
      final parentName = change['parent'] as String?;
      final all = await _activeCategories(db, ledgerId);
      final parent = parentName == null ? null : _findTopCategory(all, kind: kind, name: parentName);
      if (parentName != null && parent == null) throw AgentActionException('找不到分类「$parentName」');
      final level = {
        for (final c in all)
          if (c.kind == kind && c.parentId == parent?.id) c.id: c.name,
      };
      await _reorder(db, change, level, result, recordUndo, parentId: parent?.id);
      return;

    case 'tag.sort':
      final parentName = change['parent'] as String?;
      final all = await _activeTags(db, ledgerId);
      final parent = parentName == null ? null : _findTopTag(all, parentName);
      if (parentName != null && parent == null) throw AgentActionException('找不到标签「$parentName」');
      final level = {for (final t in all) if (t.parentId == parent?.id) t.id: t.name};
      await _reorder(db, change, level, result, recordUndo, parentId: parent?.id);
      return;

    case 'account.sort':
      final level = {for (final a in await _activeAccounts(db, ledgerId)) if (!a.archived) a.id: a.name};
      await _reorder(db, change, level, result, recordUndo);
      return;

    case 'item_type.sort':
      final level = {for (final t in await _activeItemTypes(db, ledgerId)) t.id: t.name};
      await _reorder(db, change, level, result, recordUndo);
      return;

    case 'category.icon':
      final kind = CategoryKind.values.byName(change['kind'] as String);
      final rawCategory = change['category'] as String;
      final all = await _activeCategories(db, ledgerId);
      final cat = _findCategory(all, kind: kind, raw: rawCategory);
      if (cat == null) throw AgentActionException('找不到分类「$rawCategory」');
      final icon = builtinIconByRef[change['icon']]!;
      if (cat.iconType == 'builtin' && cat.iconRef == icon.ref) {
        throw AgentActionException('分类「${cat.name}」已经是这个图标了');
      }
      await CategoryRepository(db).updateCategory(
        id: cat.id,
        iconType: 'builtin',
        iconRef: icon.ref,
        colorSlot: icon.colorSlot,
      );
      result.diff.add(AgentDiffLine(
        '${_categoryPath(all, cat)}的图标',
        cat.iconType == 'builtin' ? resolveBuiltinIcon(cat.iconRef).name : '自己上传的',
        icon.name,
      ));
      if (recordUndo) {
        result.undo.add({
          'do': doName,
          'id': cat.id,
          'type': cat.iconType,
          'ref': cat.iconRef,
          'slot': cat.colorSlot,
        });
      }
      return;

    case 'tag.style':
      final all = await _activeTags(db, ledgerId);
      final tag = _findTag(all, change['tag'] as String);
      if (tag == null) throw AgentActionException('找不到标签「${change['tag']}」');
      final color = change['color'] as String? ?? tag.color;
      final emoji = change['emoji'] as String? ?? tag.emoji;
      if (color == tag.color && emoji == tag.emoji) throw AgentActionException('标签「${tag.name}」已经是这样了');
      await TagRepository(db).renameTag(id: tag.id, name: tag.name, emoji: emoji, color: color);
      String show(String color, String emoji) =>
          [if (emoji.isNotEmpty) emoji, if (color.isNotEmpty) color].join(' ');
      result.diff.add(AgentDiffLine(
        '标签「${tag.name}」',
        tag.color.isEmpty && tag.emoji.isEmpty ? '默认' : show(tag.color, tag.emoji),
        show(color, emoji),
      ));
      if (recordUndo) result.undo.add({'do': doName, 'id': tag.id, 'color': tag.color, 'emoji': tag.emoji});
      return;

    case 'account.color':
      final rawAccount = change['account'] as String;
      final account = _findAccount(await _activeAccounts(db, ledgerId), rawAccount);
      if (account == null) throw AgentActionException('找不到账户「$rawAccount」');
      final color = change['color'] as int;
      if (account.colorSlot == color) throw AgentActionException('账户「${account.name}」已经是这个颜色了');
      await _setAccountColor(db, account, color);
      result.diff.add(AgentDiffLine('账户「${account.name}」', '颜色 ${account.colorSlot + 1}', '颜色 ${color + 1}'));
      if (recordUndo) result.undo.add({'do': doName, 'id': account.id, 'color': account.colorSlot});
      return;

    case 'category.add':
      final kind = CategoryKind.values.byName(change['kind'] as String);
      final name = change['name'] as String;
      final parentName = change['parent'] as String?;
      final all = await _activeCategories(db, ledgerId);
      Category? parent;
      if (parentName != null) {
        parent = _findTopCategory(all, kind: kind, name: parentName);
        if (parent == null) throw AgentActionException('找不到分类「$parentName」');
      }
      final id = await CategoryRepository(db).createCategory(
        ledgerId: ledgerId,
        name: name,
        parentId: parent?.id,
        kind: kind,
        iconType: parent?.iconType ?? 'builtin',
        iconRef: parent?.iconRef ?? 'other',
        colorSlot: parent?.colorSlot,
      );
      final path = parent == null ? name : '${parent.name}/$name';
      result.diff.add(AgentDiffLine('新建分类', '', path));
      if (recordUndo) result.undo.add({'do': 'category.add', 'id': id});
      return;

    case 'category.rename':
      final kind = CategoryKind.values.byName(change['kind'] as String);
      final rawCategory = change['category'] as String;
      final newName = change['name'] as String;
      final all = await _activeCategories(db, ledgerId);
      final cat = _findCategory(all, kind: kind, raw: rawCategory);
      if (cat == null) throw AgentActionException('找不到分类「$rawCategory」');
      final oldPath = _categoryPath(all, cat);
      if (cat.name == newName) throw AgentActionException('分类「$oldPath」名字没有变化');
      await CategoryRepository(db).updateCategory(id: cat.id, name: newName);
      final parent = cat.parentId == null ? null : _categoryInList(all, cat.parentId!);
      final newPath = parent == null ? newName : '${parent.name}/$newName';
      result.diff.add(AgentDiffLine('分类改名', oldPath, newPath));
      if (recordUndo) result.undo.add({'do': 'category.rename', 'id': cat.id, 'old': cat.name});
      return;

    case 'category.move':
      final kind = CategoryKind.values.byName(change['kind'] as String);
      final rawCategory = change['category'] as String;
      final parentName = change['parent'] as String?;
      final all = await _activeCategories(db, ledgerId);
      final cat = _findCategory(all, kind: kind, raw: rawCategory);
      if (cat == null) throw AgentActionException('找不到分类「$rawCategory」');
      Category? newParent;
      if (parentName != null) {
        newParent = _findTopCategory(all, kind: kind, name: parentName);
        if (newParent == null) throw AgentActionException('找不到分类「$parentName」');
      }
      final oldPath = _categoryPath(all, cat);
      if (cat.parentId == newParent?.id) {
        throw AgentActionException('分类「$oldPath」已经在这个位置了');
      }
      await CategoryRepository(db).moveCategory(id: cat.id, parentId: newParent?.id);
      final newPath = newParent == null ? cat.name : '${newParent.name}/${cat.name}';
      result.diff.add(AgentDiffLine('分类移动', oldPath, newPath));
      if (recordUndo) {
        result.undo.add({'do': 'category.move', 'id': cat.id, 'old_parent_id': cat.parentId});
      }
      return;

    case 'category.hide':
      final kind = CategoryKind.values.byName(change['kind'] as String);
      final rawCategory = change['category'] as String;
      final hidden = change['hidden'] as bool;
      final all = await _activeCategories(db, ledgerId);
      final cat = _findCategory(all, kind: kind, raw: rawCategory);
      if (cat == null) throw AgentActionException('找不到分类「$rawCategory」');
      final path = _categoryPath(all, cat);
      if (cat.hidden == hidden) {
        throw AgentActionException('分类「$path」已经${hidden ? '隐藏' : '显示'}了');
      }
      await CategoryRepository(db).updateCategory(id: cat.id, hidden: hidden);
      result.diff.add(AgentDiffLine(hidden ? '隐藏分类' : '显示分类', path, hidden ? '隐藏' : '显示'));
      if (recordUndo) result.undo.add({'do': 'category.hide', 'id': cat.id, 'old': cat.hidden});
      return;

    case 'category.delete':
      final kind = CategoryKind.values.byName(change['kind'] as String);
      final rawCategory = change['category'] as String;
      final targetName = change['move_to'] as String?;
      final all = await _activeCategories(db, ledgerId);
      final cat = _findCategory(all, kind: kind, raw: rawCategory);
      if (cat == null) throw AgentActionException('找不到分类「$rawCategory」');
      Category? target;
      if (targetName != null) {
        target = _findCategory(all, kind: kind, raw: targetName);
        if (target == null) throw AgentActionException('找不到分类「$targetName」');
      }
      final treeIds = [cat.id, for (final c in all) if (c.parentId == cat.id) c.id];
      final bills = await (db.select(db.bills)
            ..where(
              (b) =>
                  b.ledgerId.equals(ledgerId) &
                  b.categoryId.isIn(treeIds) &
                  b.deletedAt.isNull(),
            ))
          .get();
      final path = _categoryPath(all, cat);
      final targetPath = target == null ? '' : _categoryPath(all, target);
      final disabledBudgets = await CategoryRepository(db).budgetsToDisableOnDeleteTree(
        categoryId: cat.id,
        targetCategoryId: target?.id,
      );
      await CategoryRepository(db).deleteCategoryTree(
        categoryId: cat.id,
        targetCategoryId: target?.id,
      );
      for (final b in bills) {
        result.categoryBills.add(b.id);
      }
      result.diff.add(AgentDiffLine(
        '删除分类',
        bills.isEmpty ? path : '$path（${bills.length} 笔账单）',
        target != null ? '账单移到 $targetPath' : '删除',
      ));
      for (final budget in disabledBudgets) {
        result.diff.add(AgentDiffLine(
          '停用预算',
          '${_budgetCategoryLabel(all, budget.categoryId)} '
              '${budget.period == BudgetPeriod.yearly.name ? '每年' : '每月'} '
              '${formatCents(budget.amount, withSymbol: true)}',
          '停用',
        ));
      }
      result.hasDelete = true;
      return;

    case 'tag.add':
      final name = change['name'] as String;
      final parentName = change['parent'] as String?;
      final all = await _activeTags(db, ledgerId);
      Tag? parent;
      if (parentName != null) {
        parent = _findTopTag(all, parentName);
        if (parent == null) throw AgentActionException('找不到标签「$parentName」');
      }
      final id = await TagRepository(db).createTag(
        ledgerId: ledgerId,
        name: name,
        parentId: parent?.id,
      );
      final path = parent == null ? name : '${parent.name}/$name';
      result.diff.add(AgentDiffLine('新建标签', '', path));
      if (recordUndo) result.undo.add({'do': 'tag.add', 'id': id});
      return;

    case 'tag.rename':
      final rawTag = change['tag'] as String;
      final newName = change['name'] as String;
      final all = await _activeTags(db, ledgerId);
      final tag = _findTag(all, rawTag);
      if (tag == null) throw AgentActionException('找不到标签「$rawTag」');
      final oldPath = _tagPath(all, tag);
      if (tag.name == newName) throw AgentActionException('标签「$oldPath」名字没有变化');
      await TagRepository(db).renameTag(id: tag.id, name: newName);
      final parent = tag.parentId == null ? null : _tagInList(all, tag.parentId!);
      final newPath = parent == null ? newName : '${parent.name}/$newName';
      result.diff.add(AgentDiffLine('标签改名', oldPath, newPath));
      if (recordUndo) result.undo.add({'do': 'tag.rename', 'id': tag.id, 'old': tag.name});
      return;

    case 'tag.move':
      final rawTag = change['tag'] as String;
      final parentName = change['parent'] as String?;
      final all = await _activeTags(db, ledgerId);
      final tag = _findTag(all, rawTag);
      if (tag == null) throw AgentActionException('找不到标签「$rawTag」');
      Tag? newParent;
      if (parentName != null) {
        newParent = _findTopTag(all, parentName);
        if (newParent == null) throw AgentActionException('找不到标签「$parentName」');
      }
      final oldPath = _tagPath(all, tag);
      if (tag.parentId == newParent?.id) {
        throw AgentActionException('标签「$oldPath」已经在这个位置了');
      }
      await TagRepository(db).reparentTag(id: tag.id, parentId: newParent?.id);
      final newPath = newParent == null ? tag.name : '${newParent.name}/${tag.name}';
      result.diff.add(AgentDiffLine('标签移动', oldPath, newPath));
      if (recordUndo) {
        result.undo.add({'do': 'tag.move', 'id': tag.id, 'old_parent_id': tag.parentId});
      }
      return;

    case 'tag.delete':
      final rawTag = change['tag'] as String;
      final targetName = change['move_to'] as String?;
      final all = await _activeTags(db, ledgerId);
      final tag = _findTag(all, rawTag);
      if (tag == null) throw AgentActionException('找不到标签「$rawTag」');
      Tag? target;
      if (targetName != null) {
        target = _findTag(all, targetName);
        if (target == null) throw AgentActionException('找不到标签「$targetName」');
      }
      final treeIds = [tag.id, for (final t in all) if (t.parentId == tag.id) t.id];
      final affected = await _billsWithTags(db, treeIds);
      final path = _tagPath(all, tag);
      final targetPath = target == null ? '' : _tagPath(all, target);
      if (target != null) {
        await TagRepository(db).mergeTag(fromId: tag.id, toId: target.id);
      } else {
        await TagRepository(db).deleteTag(tag.id);
      }
      result.tagBills.addAll(affected);
      result.diff.add(AgentDiffLine(
        '删除标签',
        affected.isEmpty ? path : '$path（${affected.length} 笔账单）',
        target != null ? '账单加到 $targetPath' : '删除',
      ));
      result.hasDelete = true;
      return;

    case 'account.add':
      final name = change['name'] as String;
      final kind = AccountKind.values.byName(change['kind'] as String);
      final id = await AccountRepository(db).createAccount(
        ledgerId: ledgerId,
        name: name,
        kind: kind,
        note: change['note'] as String? ?? '',
        memberId: await _memberIdOf(db, change['member'] as String?),
        initialBalanceCents: change['initial_balance_cents'] as int? ?? 0,
      );
      result.diff.add(AgentDiffLine('新建账户', '', name));
      if (change['initial_balance_cents'] case final int cents) {
        result.diff.add(AgentDiffLine('「$name」期初余额', '', _yuan(cents)));
      }
      if (recordUndo) result.undo.add({'do': 'account.add', 'id': id});
      return;

    case 'account.update':
      final rawAccount = change['account'] as String;
      final all = await _activeAccounts(db, ledgerId);
      final account = _findAccount(all, rawAccount);
      if (account == null) throw AgentActionException('找不到账户「$rawAccount」');
      final newName = change.containsKey('name') ? change['name'] as String : account.name;
      final newKind = change.containsKey('kind')
          ? AccountKind.values.byName(change['kind'] as String)
          : account.kind;
      final newArchived = change.containsKey('archived')
          ? change['archived'] as bool
          : account.archived;
      final nameChanged = newName != account.name;
      final kindChanged = newKind != account.kind;
      final archivedChanged = newArchived != account.archived;
      final newNote = change['note'] as String? ?? account.note;
      final newBalance = change['initial_balance_cents'] as int? ?? account.initialBalance;
      final newMember = change.containsKey('member')
          ? await _memberIdOf(db, change['member'] as String?)
          : account.memberId;
      final memberNames = {for (final m in await db.select(db.members).get()) m.id: m.name};
      final extras = [
        if (newBalance != account.initialBalance)
          AgentDiffLine('「${account.name}」期初余额', _yuan(account.initialBalance), _yuan(newBalance)),
        if (newNote != account.note)
          AgentDiffLine('「${account.name}」备注', account.note.isEmpty ? '没填' : account.note, newNote.isEmpty ? '没填' : newNote),
        if (newMember != account.memberId)
          AgentDiffLine('「${account.name}」归属', memberNames[account.memberId] ?? '不指定', memberNames[newMember] ?? '不指定'),
      ];
      if (!nameChanged && !kindChanged && !archivedChanged && extras.isEmpty) {
        throw AgentActionException('账户「${account.name}」没有需要修改的内容');
      }
      final repo = AccountRepository(db);
      if (nameChanged || kindChanged || extras.isNotEmpty) {
        await repo.updateAccount(
          id: account.id,
          name: newName,
          kind: newKind,
          note: newNote,
          memberId: newMember,
          initialBalanceCents: newBalance,
        );
      }
      if (archivedChanged) await repo.setArchived(account.id, newArchived);
      result.diff.addAll(extras);
      if (!nameChanged && !kindChanged && !archivedChanged) {
        // 只改了上面几项。
      } else if (nameChanged && !kindChanged && !archivedChanged) {
        result.diff.add(AgentDiffLine('账户改名', account.name, newName));
      } else if (kindChanged && !nameChanged && !archivedChanged) {
        result.diff.add(AgentDiffLine(
          '账户类型',
          _accountKindLabels[account.kind] ?? account.kind.name,
          _accountKindLabels[newKind] ?? newKind.name,
        ));
      } else if (archivedChanged && !nameChanged && !kindChanged) {
        result.diff.add(AgentDiffLine(
          newArchived ? '停用账户' : '启用账户',
          account.name,
          newArchived ? '停用' : '启用',
        ));
      } else {
        String describe(String name, AccountKind kind, bool archived) {
          final label = _accountKindLabels[kind] ?? kind.name;
          return archived ? '$name · $label · 停用' : '$name · $label';
        }

        result.diff.add(AgentDiffLine(
          '修改账户',
          describe(account.name, account.kind, account.archived),
          describe(newName, newKind, newArchived),
        ));
      }
      if (recordUndo) {
        result.undo.add({
          'do': 'account.update',
          'id': account.id,
          'old': {
            'name': account.name,
            'kind': account.kind.name,
            'note': account.note,
            'member_id': account.memberId,
            'initial_balance': account.initialBalance,
            'archived': account.archived,
          },
        });
      }
      return;

    case 'account.delete':
      final rawAccount = change['account'] as String;
      final targetName = change['move_to'] as String?;
      final all = await _activeAccounts(db, ledgerId);
      final account = _findAccount(all, rawAccount);
      if (account == null) throw AgentActionException('找不到账户「$rawAccount」');
      Account? target;
      if (targetName != null) {
        target = _findAccount(all, targetName);
        if (target == null) throw AgentActionException('找不到账户「$targetName」');
      }
      final repo = AccountRepository(db);
      final bills = await repo.billsUsingAccount(account);
      final rules = await repo.countRulesUsingAccount(account.id);
      if ((bills.isNotEmpty || rules > 0) && target == null) {
        final parts = <String>[
          if (bills.isNotEmpty) '${bills.length} 笔账单',
          if (rules > 0) '$rules 条周期规则',
        ];
        throw AgentActionException(
          '账户「${account.name}」还有 ${parts.join('、')}在使用，请给 move_to 指定要迁移到的账户',
        );
      }
      if (target != null) {
        await repo.migrateAccount(fromId: account.id, toId: target.id);
        for (final b in bills) {
          result.accountBills.add(b.id);
        }
      }
      await repo.deleteAccount(account.id);
      result.diff.add(AgentDiffLine(
        '删除账户',
        bills.isEmpty ? account.name : '${account.name}（${bills.length} 笔账单）',
        target != null ? '账单移到 ${target.name}' : '删除',
      ));
      result.hasDelete = true;
      return;

    case 'budget.delete':
      final period = change['period'] as String;
      final rawCategory = change['category'] as String;
      final allCats = await _activeCategories(db, ledgerId);
      int? categoryId;
      var categoryLabel = '总预算';
      if (rawCategory.isNotEmpty) {
        final cat = _findCategory(allCats, kind: CategoryKind.expense, raw: rawCategory) ??
            _findCategory(allCats, kind: CategoryKind.income, raw: rawCategory);
        if (cat == null) throw AgentActionException('找不到分类「$rawCategory」');
        categoryId = cat.id;
        categoryLabel = _categoryPath(allCats, cat);
      }
      final budgets = await _activeBudgets(db, ledgerId);
      Budget? budget;
      for (final b in budgets) {
        if (b.period == period && b.categoryId == categoryId) {
          budget = b;
          break;
        }
      }
      final periodLabel = period == BudgetPeriod.yearly.name ? '年度' : '月度';
      if (budget == null) throw AgentActionException('找不到$periodLabel$categoryLabel预算');
      await BudgetRepository(db).deleteBudget(budget.id);
      result.diff.add(AgentDiffLine(
        '删除预算',
        '$periodLabel $categoryLabel ${formatCents(budget.amount, withSymbol: true)}',
        '删除',
      ));
      result.hasDelete = true;
      return;

    case 'recurring.add': {
      final title = change['title'] as String;
      final type = BillType.values.byName(change['type'] as String);
      final frequency = RecurringFrequency.values.byName(change['frequency'] as String);
      final everyN = change['every_n'] as int;
      final startDate = _parseStoredDate(change['start_date']);
      final endDate = change['end_date'] == null ? null : _parseStoredDate(change['end_date']);
      final amount = change['amount_cents'] as int;
      final allCats = await _activeCategories(db, ledgerId);
      int? categoryId;
      final rawCategory = change['category'] as String;
      if (rawCategory.isNotEmpty) {
        final cat = _findCategoryForBillType(allCats, type, rawCategory);
        if (cat == null) throw AgentActionException('找不到分类「$rawCategory」');
        categoryId = cat.id;
      }
      Account? account;
      final rawAccount = change['account'] as String;
      if (rawAccount.isNotEmpty) {
        account = _findAccount(await _activeAccounts(db, ledgerId), rawAccount);
        if (account == null) throw AgentActionException('找不到账户「$rawAccount」');
      }
      final tagIds = await _resolveTagIdsForChange(
        db,
        ledgerId,
        (change['tags'] as List?)?.cast<String>() ?? const [],
      );
      final rule = await RecurringRepository(db).createRule(
        ledgerId: ledgerId,
        frequency: frequency,
        everyN: everyN,
        startDate: startDate,
        endDate: endDate,
        type: type,
        amountCents: amount,
        categoryId: categoryId,
        account: account?.name ?? '',
        accountId: account?.id,
        note: change['note'] as String,
        merchant: change['merchant'] as String,
        title: title,
        tagIds: tagIds,
      );
      result.diff.add(AgentDiffLine(
        '新建周期记账',
        '',
        _recurringSummary(title, frequency, everyN, startDate, amount),
      ));
      if (recordUndo) result.undo.add({'do': 'recurring.add', 'id': rule.id});
      return;
    }

    case 'recurring.update': {
      final rule = await _findRuleByTitle(db, ledgerId, change['rule'] as String);
      final newTitle = change.containsKey('title') ? change['title'] as String : rule.title;
      final newAmount =
          change.containsKey('amount_cents') ? change['amount_cents'] as int : rule.amount;
      final newType = change.containsKey('type')
          ? BillType.values.byName(change['type'] as String)
          : rule.type;
      final newFrequency = change.containsKey('frequency')
          ? RecurringFrequency.values.byName(change['frequency'] as String)
          : rule.frequency;
      final newEveryN = change.containsKey('every_n') ? change['every_n'] as int : rule.everyN;
      final oldStart = dateOnly(rule.startDate);
      final newStart =
          change.containsKey('start_date') ? _parseStoredDate(change['start_date']) : oldStart;
      final oldEnd = rule.endDate == null ? null : dateOnly(rule.endDate!);
      final newEnd = change.containsKey('end_date')
          ? (change['end_date'] == null ? null : _parseStoredDate(change['end_date']))
          : oldEnd;
      final allCats = await _activeCategories(db, ledgerId);
      var newCategoryId = rule.categoryId;
      if (change.containsKey('category')) {
        final raw = change['category'] as String;
        if (raw.isEmpty) {
          newCategoryId = null;
        } else {
          final cat = _findCategoryForBillType(allCats, newType, raw);
          if (cat == null) throw AgentActionException('找不到分类「$raw」');
          newCategoryId = cat.id;
        }
      }
      final allAccounts = await _activeAccounts(db, ledgerId);
      var newAccountText = rule.account;
      var newAccountId = rule.accountId;
      if (change.containsKey('account')) {
        final raw = change['account'] as String;
        if (raw.isEmpty) {
          newAccountText = '';
          newAccountId = null;
        } else {
          final account = _findAccount(allAccounts, raw);
          if (account == null) throw AgentActionException('找不到账户「$raw」');
          newAccountText = account.name;
          newAccountId = account.id;
        }
      }
      final newNote = change.containsKey('note') ? change['note'] as String : rule.note;
      final newMerchant =
          change.containsKey('merchant') ? change['merchant'] as String : rule.merchant;
      final oldTagIds = await _tagIdsFromUuids(db, rule.tagUuids);
      final newTagIds = change.containsKey('tags')
          ? await _resolveTagIdsForChange(
              db,
              ledgerId,
              (change['tags'] as List?)?.cast<String>() ?? const [],
            )
          : oldTagIds;
      final changed = newTitle != rule.title ||
          newAmount != rule.amount ||
          newType != rule.type ||
          newFrequency != rule.frequency ||
          newEveryN != rule.everyN ||
          newStart != oldStart ||
          newEnd != oldEnd ||
          newCategoryId != rule.categoryId ||
          newAccountText != rule.account ||
          newAccountId != rule.accountId ||
          newNote != rule.note ||
          newMerchant != rule.merchant ||
          !_sameIdSet(newTagIds, oldTagIds);
      if (!changed) {
        throw AgentActionException('周期记账「${rule.title}」没有需要修改的内容');
      }
      await RecurringRepository(db).updateRule(
        id: rule.id,
        enabled: null,
        frequency: newFrequency,
        everyN: newEveryN,
        startDate: newStart,
        endDate: newEnd,
        type: newType,
        amountCents: newAmount,
        categoryId: newCategoryId,
        account: newAccountText,
        accountId: newAccountId,
        note: newNote,
        merchant: newMerchant,
        title: newTitle,
        memberId: rule.memberId,
        tagIds: change.containsKey('tags') ? newTagIds : null,
      );
      result.diff.add(AgentDiffLine(
        '修改周期记账',
        _recurringSummary(rule.title, rule.frequency, rule.everyN, oldStart, rule.amount),
        _recurringSummary(newTitle, newFrequency, newEveryN, newStart, newAmount),
      ));
      if (recordUndo) {
        result.undo.add({
          'do': 'recurring.update',
          'id': rule.id,
          'old': {
            'title': rule.title,
            'amount_cents': rule.amount,
            'type': rule.type.name,
            'frequency': rule.frequency.name,
            'every_n': rule.everyN,
            'start_date': occurrenceDateKey(oldStart),
            'end_date': oldEnd == null ? null : occurrenceDateKey(oldEnd),
            'category_id': rule.categoryId,
            'account': rule.account,
            'account_id': rule.accountId,
            'note': rule.note,
            'merchant': rule.merchant,
            'member_id': rule.memberId,
            'tag_ids': oldTagIds,
            'enabled': rule.enabled,
          },
        });
      }
      return;
    }

    case 'recurring.pause':
      final rule = await _findRuleByTitle(db, ledgerId, change['rule'] as String);
      final paused = change['paused'] as bool;
      final enabled = !paused;
      if (rule.enabled == enabled) {
        throw AgentActionException('周期记账「${rule.title}」已经${paused ? '暂停' : '启用'}了');
      }
      await RecurringRepository(db).setRuleEnabled(rule.id, enabled);
      result.diff.add(AgentDiffLine(
        paused ? '暂停周期记账' : '启用周期记账',
        rule.title,
        paused ? '暂停' : '启用',
      ));
      if (recordUndo) {
        result.undo.add({'do': 'recurring.pause', 'id': rule.id, 'old_enabled': rule.enabled});
      }
      return;

    case 'recurring.delete':
      final rule = await _findRuleByTitle(db, ledgerId, change['rule'] as String);
      await RecurringRepository(db).softDeleteRule(rule.id);
      result.diff.add(AgentDiffLine(
        '删除周期记账',
        _recurringSummary(
          rule.title,
          rule.frequency,
          rule.everyN,
          dateOnly(rule.startDate),
          rule.amount,
        ),
        '删除',
      ));
      result.hasDelete = true;
      return;

    case 'savings.add':
      final name = change['name'] as String;
      final target = change['target_cents'] as int;
      final deadline = change['deadline'] == null ? null : _parseStoredDate(change['deadline']);
      final id = await SavingsRepository(db).createGoal(
        ledgerId: ledgerId,
        name: name,
        targetAmountCents: target,
        deadline: deadline,
        note: change['note'] as String,
      );
      result.diff.add(AgentDiffLine(
        '新建存钱目标',
        '',
        _savingsSummary(name, target, deadline),
      ));
      if (recordUndo) result.undo.add({'do': 'savings.add', 'id': id});
      return;

    case 'savings.update':
      final goal = await _findSavingsGoalByName(db, ledgerId, change['goal'] as String);
      final newName = change.containsKey('name') ? change['name'] as String : goal.name;
      final newTarget = change.containsKey('target_cents')
          ? change['target_cents'] as int
          : goal.targetAmount;
      final oldDeadline = goal.deadline == null ? null : dateOnly(goal.deadline!);
      final newDeadline = change.containsKey('deadline')
          ? (change['deadline'] == null ? null : _parseStoredDate(change['deadline']))
          : oldDeadline;
      final newNote = change.containsKey('note') ? change['note'] as String : goal.note;
      if (newName == goal.name &&
          newTarget == goal.targetAmount &&
          newDeadline == oldDeadline &&
          newNote == goal.note) {
        throw AgentActionException('存钱目标「${goal.name}」没有需要修改的内容');
      }
      await SavingsRepository(db).updateGoal(
        id: goal.id,
        name: newName,
        targetAmountCents: newTarget,
        deadline: newDeadline,
        note: newNote,
      );
      result.diff.add(AgentDiffLine(
        '修改存钱目标',
        _savingsSummary(goal.name, goal.targetAmount, oldDeadline),
        _savingsSummary(newName, newTarget, newDeadline),
      ));
      if (recordUndo) {
        result.undo.add({
          'do': 'savings.update',
          'id': goal.id,
          'old': {
            'name': goal.name,
            'target_cents': goal.targetAmount,
            'deadline': oldDeadline == null ? null : occurrenceDateKey(oldDeadline),
            'note': goal.note,
          },
        });
      }
      return;

    case 'savings.delete':
      final goal = await _findSavingsGoalByName(db, ledgerId, change['goal'] as String);
      await SavingsRepository(db).deleteGoal(goal.id);
      result.diff.add(AgentDiffLine(
        '删除存钱目标',
        _savingsSummary(
          goal.name,
          goal.targetAmount,
          goal.deadline == null ? null : dateOnly(goal.deadline!),
        ),
        '删除',
      ));
      result.hasDelete = true;
      return;

    case 'item_type.add':
      final name = change['name'] as String;
      final id = await ItemRepository(db).createType(ledgerId: ledgerId, name: name);
      result.diff.add(AgentDiffLine('新建物品类型', '', name));
      if (recordUndo) result.undo.add({'do': 'item_type.add', 'id': id});
      return;

    case 'item_type.rename': {
      final rawType = change['type'] as String;
      final newName = change['name'] as String;
      final type = _findItemType(await _activeItemTypes(db, ledgerId), rawType);
      if (type == null) throw AgentActionException('找不到物品类型「$rawType」');
      if (type.name == newName) throw AgentActionException('物品类型「$rawType」名字没有变化');
      await ItemRepository(db).renameType(type.id, newName);
      result.diff.add(AgentDiffLine('物品类型改名', type.name, newName));
      if (recordUndo) {
        result.undo.add({'do': 'item_type.rename', 'id': type.id, 'old': type.name});
      }
      return;
    }

    case 'item_type.delete': {
      final rawType = change['type'] as String;
      final type = _findItemType(await _activeItemTypes(db, ledgerId), rawType);
      if (type == null) throw AgentActionException('找不到物品类型「$rawType」');
      final affected = [
        for (final item in await _activeItems(db, ledgerId))
          if (item.typeId == type.id) item,
      ];
      await ItemRepository(db).deleteType(type.id);
      result.diff.add(AgentDiffLine(
        '删除物品类型',
        affected.isEmpty ? type.name : '${type.name}（${affected.length} 个物品）',
        affected.isEmpty ? '删除' : '物品变成未分类',
      ));
      result.hasDelete = true;
      return;
    }

    case 'item.rename': {
      final rawItem = change['item'] as String;
      final newName = change['name'] as String;
      final item = await _findActiveItemByName(db, ledgerId, rawItem);
      if (item.name == newName) throw AgentActionException('物品「$rawItem」名字没有变化');
      await ItemRepository(db).renameItem(item.id, newName);
      result.diff.add(AgentDiffLine('物品改名', item.name, newName));
      if (recordUndo) result.undo.add({'do': 'item.rename', 'id': item.id, 'old': item.name});
      return;
    }

    case 'item.delete': {
      final item = await _findActiveItemByName(db, ledgerId, change['item'] as String);
      await ItemRepository(db).deleteItem(item.id);
      result.diff.add(AgentDiffLine('删除物品', item.name, '删除'));
      result.hasDelete = true;
      return;
    }

    default:
      throw AgentActionException('不支持的操作「$doName」');
  }
}

// ---------------------------------------------------------------------------
// 撤销
// ---------------------------------------------------------------------------

/// 把 `first` 里的名字排到最前面，其他的保持原来的先后。
Future<void> _reorder(
  AppDatabase db,
  Map<String, dynamic> change,
  Map<int, String> level,
  _ConfigBatchResult result,
  bool recordUndo, {
  int? parentId,
}) async {
  final first = <int>[];
  for (final name in (change['first'] as List).cast<String>()) {
    final id = level.entries.where((e) => e.value == name.split('/').last).firstOrNull?.key;
    if (id == null) throw AgentActionException('同一级里没有「$name」');
    if (!first.contains(id)) first.add(id);
  }
  final old = [...level.keys];
  final next = [...first, for (final id in old) if (!first.contains(id)) id];
  if (listEquals(old, next)) throw const AgentActionException('已经是这个顺序了');
  final what = change['do'] as String;
  await _writeOrder(db, what, next, kind: change['kind'] as String?, parentId: parentId);
  String show(List<int> ids) {
    final n = first.length < 3 ? 3 : first.length;
    return '${[for (final id in ids.take(n)) level[id]].join('、')}${ids.length > n ? '…' : ''}';
  }

  result.diff.add(AgentDiffLine('${_sortLabels[what]}顺序', show(old), show(next)));
  if (recordUndo) {
    result.undo.add({'do': what, 'order': old, 'new': next, 'kind': change['kind'], 'parent_id': parentId});
  }
}

const _sortLabels = {'category.sort': '分类', 'tag.sort': '标签', 'account.sort': '账户', 'item_type.sort': '物品类型'};

Future<void> _writeOrder(AppDatabase db, String what, List<int> ids, {String? kind, int? parentId}) =>
    switch (what) {
      'category.sort' => CategoryRepository(db).reorderSiblings(
          kind: CategoryKind.values.byName(kind!),
          parentId: parentId,
          orderedIds: ids,
        ),
      'tag.sort' => TagRepository(db).reorderSiblings(parentId: parentId, orderedIds: ids),
      'account.sort' => AccountRepository(db).reorderAccounts(ids),
      _ => ItemRepository(db).reorderTypes(ids),
    };

/// 恢复原来的顺序；这期间新增的排在后面，删掉的跳过。
Future<bool> _undoOrder(AppDatabase db, Map<String, dynamic> entry) async {
  final what = entry['do'] as String;
  final kind = entry['kind'] as String?;
  final parentId = (entry['parent_id'] as num?)?.toInt();
  final ledgerId = await _defaultLedgerId(db);
  final now = switch (what) {
    'category.sort' => [
        for (final c in await _activeCategories(db, ledgerId))
          if (c.kind.name == kind && c.parentId == parentId) c.id,
      ],
    'tag.sort' => [for (final t in await _activeTags(db, ledgerId)) if (t.parentId == parentId) t.id],
    'account.sort' => [for (final a in await _activeAccounts(db, ledgerId)) if (!a.archived) a.id],
    _ => [for (final t in await _activeItemTypes(db, ledgerId)) t.id],
  };
  final old = [for (final id in entry['order'] as List) (id as num).toInt()];
  if (entry['new'] case final List saved) {
    final after = [for (final id in saved) (id as num).toInt()];
    if (after.where(now.contains).join(',') != now.where(after.contains).join(',')) {
      throw _UndoBlocked('${_sortLabels[what]}顺序后来又调过');
    }
  }
  await _writeOrder(
    db,
    what,
    [...old.where(now.contains), ...now.where((id) => !old.contains(id))],
    kind: kind,
    parentId: parentId,
  );
  return true;
}

Future<void> _setAccountColor(AppDatabase db, Account a, int color) => AccountRepository(db).updateAccount(
      id: a.id,
      name: a.name,
      kind: a.kind,
      note: a.note,
      memberId: a.memberId,
      initialBalanceCents: a.initialBalance,
      colorSlot: color,
    );

Future<bool> _undoConfigEntry(AppDatabase db, Map<String, dynamic> entry) async {
  final doName = '${entry['do'] ?? ''}';
  if (_sortLabels.containsKey(doName)) return _undoOrder(db, entry);
  if (_billChanges.contains(doName)) return _undoBills(db, entry);
  if (_moreChanges.contains(doName)) return _undoMore(db, entry);
  final id = (entry['id'] as num?)?.toInt();
  if (id == null) return false;
  if (entry['new'] is Map) {
    final current = await _rowFields(db, doName, id);
    if (current != null) entry = _keepLaterChanges(entry, current);
  }
  switch (doName) {
    case 'category.icon':
      await CategoryRepository(db).updateCategory(
        id: id,
        iconType: entry['type'] as String,
        iconRef: entry['ref'] as String,
        colorSlot: (entry['slot'] as num?)?.toInt(),
      );
      return true;

    case 'tag.style':
      final tag = await _tagById(db, id);
      if (tag == null) return false;
      await TagRepository(db).renameTag(
        id: id,
        name: tag.name,
        emoji: entry['emoji'] as String,
        color: entry['color'] as String,
      );
      return true;

    case 'account.color':
      final account = await AccountRepository(db).getAccount(id);
      if (account == null) return false;
      await _setAccountColor(db, account, (entry['color'] as num).toInt());
      return true;

    case 'category.add':
      final cat = await _categoryById(db, id);
      if (cat == null) return true;
      final children = await (db.select(db.categories)
            ..where((c) => c.parentId.equals(id) & c.deletedAt.isNull()))
          .get();
      if (children.isNotEmpty) return false;
      final rules = await (db.select(db.recurringRules)
            ..where((r) => r.categoryId.equals(id) & r.deletedAt.isNull()))
          .get();
      if (rules.isNotEmpty) return false;
      final budgets = await (db.select(db.budgets)
            ..where((b) => b.categoryId.equals(id) & b.deletedAt.isNull()))
          .get();
      if (budgets.isNotEmpty) return false;
      if (await CategoryRepository(db).countBillsUsingCategory(id) > 0) return false;
      await CategoryRepository(db).softDeleteCategory(id);
      return true;

    case 'category.rename':
      await CategoryRepository(db).updateCategory(id: id, name: entry['old'] as String);
      return true;

    case 'category.move':
      await CategoryRepository(db).moveCategory(
        id: id,
        parentId: (entry['old_parent_id'] as num?)?.toInt(),
      );
      return true;

    case 'category.hide':
      await CategoryRepository(db).updateCategory(id: id, hidden: entry['old'] as bool);
      return true;

    case 'tag.add':
      final tag = await _tagById(db, id);
      if (tag == null) return true;
      // 周期记账用上了的不能删，删了会从它的模板里摘掉。
      if ((await RecurringRepository(db).getRules()).any((r) => r.tagUuids.contains(tag.uuid))) return false;
      final children = await (db.select(db.tags)
            ..where((t) => t.parentId.equals(id) & t.deletedAt.isNull()))
          .get();
      if (children.isNotEmpty) return false;
      final links = await (db.select(db.billTags)
            ..where((bt) => bt.tagId.equals(id) & bt.deletedAt.isNull()))
          .get();
      if (links.isNotEmpty) return false;
      await TagRepository(db).deleteTag(id);
      return true;

    case 'tag.rename':
      await TagRepository(db).renameTag(id: id, name: entry['old'] as String);
      return true;

    case 'tag.move':
      await TagRepository(db).reparentTag(
        id: id,
        parentId: (entry['old_parent_id'] as num?)?.toInt(),
      );
      return true;

    case 'account.add':
      final repo = AccountRepository(db);
      final account = await repo.getAccount(id);
      if (account == null) return true;
      if (await repo.countBillsUsingAccount(id) > 0) return false;
      if (await repo.countRulesUsingAccount(id) > 0) return false;
      await repo.deleteAccount(id);
      return true;

    case 'account.update':
      final old = Map<String, dynamic>.from(entry['old'] as Map);
      final repo = AccountRepository(db);
      await repo.updateAccount(
        id: id,
        name: old['name'] as String,
        kind: AccountKind.values.byName(old['kind'] as String),
        note: old['note'] as String? ?? '',
        memberId: (old['member_id'] as num?)?.toInt(),
        initialBalanceCents: (old['initial_balance'] as num?)?.toInt() ?? 0,
      );
      await repo.setArchived(id, old['archived'] as bool? ?? false);
      return true;

    case 'recurring.add':
      final rule = await RecurringRepository(db).getRule(id);
      if (rule == null) return true;
      final bills = await (db.select(db.bills)..where((b) => b.recurringRuleId.equals(id))).get();
      if (bills.isNotEmpty) return false;
      await RecurringRepository(db).softDeleteRule(id);
      return true;

    case 'recurring.update':
      final old = Map<String, dynamic>.from(entry['old'] as Map);
      await RecurringRepository(db).updateRule(
        id: id,
        enabled: old['enabled'] as bool?,
        frequency: RecurringFrequency.values.byName(old['frequency'] as String),
        everyN: old['every_n'] as int,
        startDate: _parseStoredDate(old['start_date']),
        endDate: old['end_date'] == null ? null : _parseStoredDate(old['end_date']),
        type: BillType.values.byName(old['type'] as String),
        amountCents: old['amount_cents'] as int,
        categoryId: (old['category_id'] as num?)?.toInt(),
        account: old['account'] as String? ?? '',
        accountId: (old['account_id'] as num?)?.toInt(),
        note: old['note'] as String? ?? '',
        merchant: old['merchant'] as String? ?? '',
        title: old['title'] as String? ?? '',
        memberId: (old['member_id'] as num?)?.toInt(),
        tagIds: [
          for (final x in old['tag_ids'] as List? ?? const []) (x as num).toInt(),
        ],
      );
      return true;

    case 'recurring.pause':
      await RecurringRepository(db).setRuleEnabled(id, entry['old_enabled'] as bool);
      return true;

    case 'savings.add':
      final goal = await (db.select(db.savingsGoals)
            ..where((g) => g.id.equals(id) & g.deletedAt.isNull()))
          .getSingleOrNull();
      if (goal == null) return true;
      final entries = await (db.select(db.savingsEntries)
            ..where((e) => e.goalId.equals(id) & e.deletedAt.isNull()))
          .get();
      if (entries.isNotEmpty) return false;
      final images = await (db.select(db.attachments)
            ..where((a) =>
                a.ownerType.equalsValue(AttachmentOwnerType.savingsGoal) & a.ownerId.equals(id) & a.deletedAt.isNull()))
          .get();
      if (images.isNotEmpty) return false;
      await SavingsRepository(db).deleteGoal(id);
      return true;

    case 'savings.update':
      final old = Map<String, dynamic>.from(entry['old'] as Map);
      await SavingsRepository(db).updateGoal(
        id: id,
        name: old['name'] as String,
        targetAmountCents: old['target_cents'] as int,
        deadline: old['deadline'] == null ? null : _parseStoredDate(old['deadline']),
        note: old['note'] as String? ?? '',
      );
      return true;

    case 'item_type.add':
      final type = await (db.select(db.itemTypes)
            ..where((t) => t.id.equals(id) & t.deletedAt.isNull()))
          .getSingleOrNull();
      if (type == null) return true;
      final items = await (db.select(db.items)
            ..where((i) => i.typeId.equals(id) & i.deletedAt.isNull()))
          .get();
      if (items.isNotEmpty) return false;
      await ItemRepository(db).deleteType(id);
      return true;

    case 'item_type.rename':
      await ItemRepository(db).renameType(id, entry['old'] as String);
      return true;

    case 'item.rename':
      await ItemRepository(db).renameItem(id, entry['old'] as String);
      return true;

    default:
      return false;
  }
}

/// 改动涉及的那一行现在的样子，键名和撤销记录里的 old 一致。行不在了是 null。
/// 做完时存一份，撤销时靠它认出后来又改过没有。
Future<Map<String, Object?>?> _rowFields(AppDatabase db, String doName, int id) async {
  switch (doName.split('.').first) {
    case 'category':
      final c = await _categoryById(db, id);
      if (c == null) return null;
      return {
        'name': c.name,
        'parent_id': c.parentId,
        'icon_type': c.iconType,
        'icon_ref': c.iconRef,
        'color_slot': c.colorSlot,
        'hidden': c.hidden,
      };
    case 'tag':
      final t = await _tagById(db, id);
      if (t == null) return null;
      return {'name': t.name, 'parent_id': t.parentId, 'color': t.color, 'emoji': t.emoji};
    case 'account':
      final a = await AccountRepository(db).getAccount(id);
      if (a == null) return null;
      return {
        'name': a.name,
        'kind': a.kind.name,
        'note': a.note,
        'member_id': a.memberId,
        'initial_balance': a.initialBalance,
        'archived': a.archived,
        'color_slot': a.colorSlot,
      };
    case 'recurring':
      final r = await RecurringRepository(db).getRule(id);
      if (r == null) return null;
      return {
        'title': r.title,
        'amount_cents': r.amount,
        'type': r.type.name,
        'frequency': r.frequency.name,
        'every_n': r.everyN,
        'start_date': occurrenceDateKey(dateOnly(r.startDate)),
        'end_date': r.endDate == null ? null : occurrenceDateKey(dateOnly(r.endDate!)),
        'category_id': r.categoryId,
        // 有账户 id 时名字只是跟着走的（账户改名会改它）。
        'account': r.accountId == null ? r.account : null,
        'account_id': r.accountId,
        'note': r.note,
        'merchant': r.merchant,
        'member_id': r.memberId,
        'tag_ids': [...await _tagIdsFromUuids(db, r.tagUuids)]..sort(),
        'enabled': r.enabled,
      };
    case 'savings':
      final g = await (db.select(db.savingsGoals)..where((g) => g.id.equals(id) & g.deletedAt.isNull()))
          .getSingleOrNull();
      if (g == null) return null;
      return {
        'name': g.name,
        'target_cents': g.targetAmount,
        'deadline': g.deadline == null ? null : occurrenceDateKey(dateOnly(g.deadline!)),
        'note': g.note,
        'archived': g.archived,
      };
    case 'item_type':
      final t = await (db.select(db.itemTypes)..where((t) => t.id.equals(id) & t.deletedAt.isNull()))
          .getSingleOrNull();
      return t == null ? null : {'name': t.name};
    default:
      final item = (await ItemRepository(db).getItemDetail(id))?.item;
      return item == null ? null : {'name': item.name};
  }
}

/// 撤销记录里这一步改之前的值，键名同 [_rowFields]；新建的没有。
Map<String, Object?>? _oldFields(Map<String, dynamic> entry) {
  switch (entry['do']) {
    case 'category.icon':
      return {'icon_type': entry['type'], 'icon_ref': entry['ref'], 'color_slot': entry['slot']};
    case 'category.rename' || 'tag.rename' || 'item_type.rename' || 'item.rename':
      return {'name': entry['old']};
    case 'category.move' || 'tag.move':
      return {'parent_id': entry['old_parent_id']};
    case 'category.hide':
      return {'hidden': entry['old']};
    case 'tag.style':
      return {'color': entry['color'], 'emoji': entry['emoji']};
    case 'account.color':
      return {'color_slot': entry['color']};
    case 'recurring.pause':
      return {'enabled': entry['old_enabled']};
    case 'account.update' || 'savings.update':
      return Map<String, Object?>.from(entry['old'] as Map);
    case 'recurring.update':
      final old = Map<String, Object?>.from(entry['old'] as Map);
      return {
        ...old,
        'account': old['account_id'] == null ? old['account'] : null,
        'tag_ids': [for (final id in old['tag_ids'] as List) (id as num).toInt()]..sort(),
      };
    default:
      return null;
  }
}

/// 这一步改过（新建的是全部）的项后来又变了就不撤；这次没改的项按现在的写回，不盖掉后来的改动。
Map<String, dynamic> _keepLaterChanges(Map<String, dynamic> entry, Map<String, Object?> current) {
  final after = entry['new'] as Map;
  final old = _oldFields(entry);
  bool same(Object? a, Object? b) => jsonEncode(a) == jsonEncode(b);
  final changed = {
    for (final key in old?.keys ?? after.keys.cast<String>())
      if (old == null || !same(old[key], after[key])) key,
  };
  if (changed.any((k) => !same(current[k], after[k]))) {
    throw _UndoBlocked('「${current['name'] ?? current['title']}」后来又改过');
  }
  final next = {...entry};
  final values = next['old'] is Map ? next['old'] = Map<String, dynamic>.from(next['old'] as Map) : next;
  const names = {'icon_type': 'type', 'icon_ref': 'ref', 'color_slot': 'slot'};
  for (final key in old?.keys ?? const <String>[]) {
    // 有账户 id 时名字没单独比，留着原来记下的：账户在别的手机上删了，还能显示名字。
    if (key == 'account' && current[key] == null) continue;
    if (!changed.contains(key)) values[identical(values, next) ? names[key] ?? key : key] = current[key];
  }
  return next;
}

// ---------------------------------------------------------------------------
// 查询辅助：每次都查当时的数据库
// ---------------------------------------------------------------------------

Future<int> _defaultLedgerId(AppDatabase db) async {
  final ledger = await LedgerRepository(db).getDefaultLedger();
  return ledger.id;
}

Future<List<Category>> _activeCategories(AppDatabase db, int ledgerId) {
  return (db.select(db.categories)
        ..where((c) => c.ledgerId.equals(ledgerId) & c.deletedAt.isNull())
        ..orderBy([
          (c) => OrderingTerm.asc(c.sort),
          (c) => OrderingTerm.asc(c.id),
        ]))
      .get();
}

Future<List<Tag>> _activeTags(AppDatabase db, int ledgerId) {
  return (db.select(db.tags)
        ..where((t) => t.ledgerId.equals(ledgerId) & t.deletedAt.isNull())
        ..orderBy([
          (t) => OrderingTerm.asc(t.sort),
          (t) => OrderingTerm.asc(t.id),
        ]))
      .get();
}

Future<List<Account>> _activeAccounts(AppDatabase db, int ledgerId) {
  return (db.select(db.accounts)
        ..where((a) => a.ledgerId.equals(ledgerId) & a.deletedAt.isNull())
        ..orderBy([
          (a) => OrderingTerm.asc(a.sort),
          (a) => OrderingTerm.asc(a.id),
        ]))
      .get();
}

Future<Category?> _categoryById(AppDatabase db, int id) {
  return (db.select(db.categories)..where((c) => c.id.equals(id) & c.deletedAt.isNull()))
      .getSingleOrNull();
}

Future<Tag?> _tagById(AppDatabase db, int id) {
  return (db.select(db.tags)..where((t) => t.id.equals(id) & t.deletedAt.isNull()))
      .getSingleOrNull();
}

Category? _categoryInList(List<Category> all, int id) {
  for (final c in all) {
    if (c.id == id) return c;
  }
  return null;
}

Tag? _tagInList(List<Tag> all, int id) {
  for (final t in all) {
    if (t.id == id) return t;
  }
  return null;
}

List<String> _splitPath(String raw) => raw
    .trim()
    .replaceAll('／', '/')
    .split('/')
    .map((s) => s.trim())
    .where((s) => s.isNotEmpty)
    .toList();

Category? _findCategory(List<Category> all, {required CategoryKind kind, required String raw}) {
  final parts = _splitPath(raw);
  if (parts.isEmpty || parts.length > 2) return null;
  final scoped = [for (final c in all) if (c.kind == kind) c];
  if (parts.length == 2) {
    for (final top in scoped) {
      if (top.parentId != null || top.name != parts[0]) continue;
      for (final child in scoped) {
        if (child.parentId == top.id && child.name == parts[1]) return child;
      }
    }
    return null;
  }
  for (final c in scoped) {
    if (c.parentId == null && c.name == parts[0]) return c;
  }
  final children = [for (final c in scoped) if (c.parentId != null && c.name == parts[0]) c];
  return children.length == 1 ? children.first : null;
}

Category? _findTopCategory(List<Category> all, {required CategoryKind kind, required String name}) {
  final wanted = name.trim().replaceAll('／', '/');
  for (final c in all) {
    if (c.kind == kind && c.parentId == null && c.name == wanted) return c;
  }
  return null;
}

String _categoryPath(List<Category> all, Category cat) {
  if (cat.parentId == null) return cat.name;
  final parent = _categoryInList(all, cat.parentId!);
  return parent == null ? cat.name : '${parent.name}/${cat.name}';
}

Tag? _findTag(List<Tag> all, String raw) {
  final parts = _splitPath(raw);
  if (parts.isEmpty || parts.length > 2) return null;
  if (parts.length == 2) {
    for (final top in all) {
      if (top.parentId != null || top.name != parts[0]) continue;
      for (final child in all) {
        if (child.parentId == top.id && child.name == parts[1]) return child;
      }
    }
    return null;
  }
  for (final t in all) {
    if (t.parentId == null && t.name == parts[0]) return t;
  }
  final children = [for (final t in all) if (t.parentId != null && t.name == parts[0]) t];
  return children.length == 1 ? children.first : null;
}

Tag? _findTopTag(List<Tag> all, String name) {
  final wanted = name.trim().replaceAll('／', '/');
  for (final t in all) {
    if (t.parentId == null && t.name == wanted) return t;
  }
  return null;
}

String _tagPath(List<Tag> all, Tag tag) {
  if (tag.parentId == null) return tag.name;
  final parent = _tagInList(all, tag.parentId!);
  return parent == null ? tag.name : '${parent.name}/${tag.name}';
}

Account? _findAccount(List<Account> all, String raw) {
  final name = raw.trim();
  for (final a in all) {
    if (a.name == name) return a;
  }
  return null;
}

Future<Set<int>> _billsWithTags(AppDatabase db, List<int> tagIds) async {
  if (tagIds.isEmpty) return {};
  final links = await (db.select(db.billTags)
        ..where((bt) => bt.tagId.isIn(tagIds) & bt.deletedAt.isNull()))
      .get();
  final billIds = {for (final l in links) l.billId};
  if (billIds.isEmpty) return {};
  final bills = await (db.select(db.bills)
        ..where((b) => b.id.isIn(billIds) & b.deletedAt.isNull()))
      .get();
  return {for (final b in bills) b.id};
}

Future<List<Budget>> _activeBudgets(AppDatabase db, int ledgerId) {
  return (db.select(db.budgets)
        ..where((b) => b.ledgerId.equals(ledgerId) & b.deletedAt.isNull())
        ..orderBy([
          (b) => OrderingTerm.asc(b.sort),
          (b) => OrderingTerm.asc(b.id),
        ]))
      .get();
}

Future<List<RecurringRule>> _activeRules(AppDatabase db, int ledgerId) async {
  final rules = await RecurringRepository(db).getRules();
  return [for (final r in rules) if (r.ledgerId == ledgerId) r];
}

Future<List<SavingsGoal>> _activeGoals(AppDatabase db, int ledgerId) {
  return (db.select(db.savingsGoals)
        ..where((g) =>
            g.ledgerId.equals(ledgerId) &
            g.deletedAt.isNull() &
            g.archived.equals(false))
        ..orderBy([
          (g) => OrderingTerm.asc(g.sort),
          (g) => OrderingTerm.asc(g.id),
        ]))
      .get();
}

Future<List<ItemType>> _activeItemTypes(AppDatabase db, int ledgerId) {
  return (db.select(db.itemTypes)
        ..where((t) => t.ledgerId.equals(ledgerId) & t.deletedAt.isNull())
        ..orderBy([
          (t) => OrderingTerm.asc(t.sort),
          (t) => OrderingTerm.asc(t.id),
        ]))
      .get();
}

Future<List<Item>> _activeItems(AppDatabase db, int ledgerId) {
  return (db.select(db.items)
        ..where((i) =>
            i.ledgerId.equals(ledgerId) &
            i.deletedAt.isNull() &
            i.archived.equals(false))
        ..orderBy([
          (i) => OrderingTerm.asc(i.sort),
          (i) => OrderingTerm.desc(i.purchasedAt),
          (i) => OrderingTerm.desc(i.id),
        ]))
      .get();
}

String _budgetCategoryLabel(List<Category> cats, int? categoryId) {
  if (categoryId == null) return '';
  final cat = _categoryInList(cats, categoryId);
  return cat == null ? '已删除分类' : _categoryPath(cats, cat);
}

String _ruleCategoryPath(List<Category> cats, int? categoryId) {
  if (categoryId == null) return '';
  final cat = _categoryInList(cats, categoryId);
  return cat == null ? '' : _categoryPath(cats, cat);
}

String _ruleAccountName(RecurringRule rule, Map<int, Account> accountById) {
  final text = rule.account.trim();
  if (text.isNotEmpty) return text;
  final id = rule.accountId;
  return id == null ? '' : (accountById[id]?.name ?? '');
}

String _nextOccurrenceKey(RecurringRule rule, DateTime today) {
  final start = dateOnly(rule.startDate);
  final end = rule.endDate == null ? null : dateOnly(rule.endDate!);
  if (end != null && today.isAfter(end)) return '';
  final lastGenerated = rule.lastOccurrence?.trim() ?? '';
  const maxSteps = 200000;
  final everyN = rule.everyN < 1 ? 1 : rule.everyN;
  for (var index = 0; index < maxSteps; index++) {
    final occ = recurringOccurrenceAt(
      frequency: rule.frequency,
      everyN: everyN,
      startDate: start,
      index: index,
    );
    if (occ.isBefore(today)) continue;
    if (end != null && occ.isAfter(end)) return '';
    final key = occurrenceDateKey(occ);
    if (lastGenerated.isNotEmpty && key.compareTo(lastGenerated) <= 0) continue;
    return key;
  }
  return '';
}

Future<RecurringRule> _findRuleByTitle(AppDatabase db, int ledgerId, String title) async {
  final rules = await _activeRules(db, ledgerId);
  final matches = [for (final r in rules) if (r.title == title) r];
  if (matches.isEmpty) throw AgentActionException('找不到周期记账「$title」');
  if (matches.length > 1) {
    throw AgentActionException('有 ${matches.length} 条叫「$title」的周期记账，请说清楚是哪一条');
  }
  return matches.single;
}

Future<SavingsGoal> _findSavingsGoalByName(AppDatabase db, int ledgerId, String name) async {
  final goals = await _activeGoals(db, ledgerId);
  final matches = [for (final g in goals) if (g.name == name) g];
  if (matches.isEmpty) throw AgentActionException('找不到存钱目标「$name」');
  if (matches.length > 1) {
    throw AgentActionException('有 ${matches.length} 个叫「$name」的存钱目标，请说清楚是哪一个');
  }
  return matches.single;
}

ItemType? _findItemType(List<ItemType> all, String name) {
  for (final t in all) {
    if (t.name == name) return t;
  }
  return null;
}

Future<Item> _findActiveItemByName(AppDatabase db, int ledgerId, String name) async {
  final items = await _activeItems(db, ledgerId);
  final matches = [for (final i in items) if (i.name == name) i];
  if (matches.isEmpty) throw AgentActionException('找不到物品「$name」');
  if (matches.length > 1) {
    throw AgentActionException('有 ${matches.length} 个叫「$name」的物品，请说清楚是哪一个');
  }
  return matches.single;
}

Category? _findCategoryForBillType(List<Category> all, BillType type, String raw) {
  final preferred = type == BillType.income ? CategoryKind.income : CategoryKind.expense;
  final other = preferred == CategoryKind.expense ? CategoryKind.income : CategoryKind.expense;
  return _findCategory(all, kind: preferred, raw: raw) ??
      _findCategory(all, kind: other, raw: raw);
}

Future<List<int>> _resolveTagIdsForChange(
  AppDatabase db,
  int ledgerId,
  List<String> raws,
) async {
  if (raws.isEmpty) return const [];
  final all = await _activeTags(db, ledgerId);
  final ids = <int>[];
  for (final raw in raws) {
    final tag = _findTag(all, raw);
    if (tag == null) throw AgentActionException('找不到标签「$raw」');
    if (!ids.contains(tag.id)) ids.add(tag.id);
  }
  return ids;
}

Future<List<int>> _tagIdsFromUuids(AppDatabase db, String raw) async {
  List<String> uuids;
  try {
    final decoded = jsonDecode(raw);
    if (decoded is! List) return const [];
    uuids = [for (final item in decoded) '${item ?? ''}'];
  } catch (_) {
    return const [];
  }
  uuids = [for (final u in uuids) if (u.isNotEmpty) u];
  if (uuids.isEmpty) return const [];
  final tags = await (db.select(db.tags)
        ..where((t) => t.uuid.isIn(uuids) & t.deletedAt.isNull()))
      .get();
  final byUuid = {for (final t in tags) t.uuid: t.id};
  return [
    for (final u in uuids)
      if (byUuid[u] != null) byUuid[u]!,
  ];
}

bool _sameIdSet(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  final set = a.toSet();
  for (final id in b) {
    if (!set.contains(id)) return false;
  }
  return true;
}

DateTime _parseStoredDate(Object? raw) => _parseDate(raw, '日期');

String _recurringFrequencyText(
  RecurringFrequency frequency,
  int everyN,
  DateTime startDate,
) {
  final start = dateOnly(startDate);
  switch (frequency) {
    case RecurringFrequency.daily:
      return everyN == 1 ? '每天' : '每 $everyN 天';
    case RecurringFrequency.weekly:
      const weekdays = ['一', '二', '三', '四', '五', '六', '日'];
      final weekday = weekdays[start.weekday - 1];
      return everyN == 1 ? '每周$weekday' : '每 $everyN 周（周$weekday）';
    case RecurringFrequency.monthly:
      final base = everyN == 1 ? '每月' : '每 $everyN 个月';
      return '$base ${start.day} 日';
    case RecurringFrequency.yearly:
      final base = everyN == 1 ? '每年' : '每 $everyN 年';
      return '$base ${start.month} 月 ${start.day} 日';
  }
}

String _recurringSummary(
  String title,
  RecurringFrequency frequency,
  int everyN,
  DateTime startDate,
  int amountCents,
) =>
    '$title · ${_recurringFrequencyText(frequency, everyN, startDate)} · '
    '${formatCents(amountCents, withSymbol: true)}';

String _savingsSummary(String name, int targetCents, DateTime? deadline) {
  final base = '$name ${formatCents(targetCents, withSymbol: true)}';
  if (deadline == null) return base;
  return '$base · 截止 ${occurrenceDateKey(dateOnly(deadline))}';
}
