import '../core/utils/dates.dart';
import '../core/utils/money.dart';
import '../data/database/app_database.dart';
import '../data/database/tables.dart';
import '../data/repositories/bill_repository.dart';
import '../data/repositories/models.dart';
import 'assistant_api.dart';

/// 查询条件写错了（比如没有这个分类），原因会告诉模型让它改。
class AssistantQueryException implements Exception {
  const AssistantQueryException(this.message);
  final String message;
  @override
  String toString() => message;
}

/// 一个时间段在手机本地的查询结果。
class AssistantRangeResult {
  AssistantRangeResult({
    required this.range,
    required this.items,
    required this.expenseNet,
    required this.income,
  });

  final AssistantRange range;

  /// 符合条件的账单，按时间倒序。
  final List<BillListItem> items;
  final int expenseNet;
  final int income;
}

class AssistantQueryResult {
  AssistantQueryResult({
    required this.query,
    required this.ranges,
    required this.filtersText,
    required this.payload,
  });

  final AssistantQuery query;
  final List<AssistantRangeResult> ranges;

  /// 人能看懂的筛选说明（「支出 · 分类 餐饮 · 关键词 奶茶」）。
  final String filtersText;

  /// 发给模型的数据。
  final Map<String, dynamic> payload;
}

/// 每个时间段最多发给模型的账单条数（汇总按全部账单计算）。
const int assistantMaxBillsPerRange = 200;

String _yuan(int cents) => formatCents(cents);

String _two(int n) => n.toString().padLeft(2, '0');
String _day(DateTime d) => '${d.year}-${_two(d.month)}-${_two(d.day)}';
String _dateTime(DateTime d) => '${_day(d)} ${_two(d.hour)}:${_two(d.minute)}';

/// 人能看懂的筛选说明，不含时间。
String describeAssistantQuery(AssistantQuery query) => [
  query.type == 'income' ? '收入' : (query.type == 'all' ? '收支' : '支出'),
  if (query.categories.isNotEmpty) '分类 ${query.categories.join('、')}',
  if (query.tags.isNotEmpty) '标签 ${query.tags.join('、')}',
  if (query.members.isNotEmpty) '成员 ${query.members.join('、')}',
  if (query.accounts.isNotEmpty) '账户 ${query.accounts.join('、')}',
  if (query.keywords.isNotEmpty) '关键词「${query.keywords.join('」或「')}」',
  if (query.excludeKeywords.isNotEmpty) '不含「${query.excludeKeywords.join('」「')}」',
  for (final f in query.flags) assistantFlagLabels[f]!,
  if (query.minCents != null) '至少 ${formatCents(query.minCents!, withSymbol: true)}',
  if (query.maxCents != null) '最多 ${formatCents(query.maxCents!, withSymbol: true)}',
].join(' · ');

/// 用分类 / 标签 / 账户名称判断一笔账单符不符合条件（不看时间）。
class AssistantBillMatcher {
  AssistantBillMatcher({
    required List<Category> categories,
    required List<Tag> tags,
    required List<Account> accounts,
  }) : _categories = categories,
       _tags = tags,
       _accounts = accounts,
       _catById = {for (final c in categories) c.id: c},
       _tagById = {for (final t in tags) t.id: t},
       _accById = {for (final a in accounts) a.id: a};

  static Future<AssistantBillMatcher> load(AppDatabase db) async {
    return AssistantBillMatcher(
      categories: await (db.select(db.categories)..where((c) => c.deletedAt.isNull())).get(),
      tags: await (db.select(db.tags)..where((t) => t.deletedAt.isNull())).get(),
      accounts: await (db.select(db.accounts)..where((a) => a.deletedAt.isNull())).get(),
    );
  }

  final List<Category> _categories;
  final List<Tag> _tags;
  final List<Account> _accounts;
  final Map<int, Category> _catById;
  final Map<int, Tag> _tagById;
  final Map<int, Account> _accById;

  Category? topOf(Category? c) =>
      c?.parentId == null ? c : (_catById[c!.parentId] ?? c);

  String catPath(Category? c) {
    if (c == null) return '未分类';
    final top = topOf(c)!;
    return top.id == c.id ? c.name : '${top.name}/${c.name}';
  }

  String accountName(Bill b) =>
      (b.accountId == null ? null : _accById[b.accountId]?.name) ?? b.account;

  static String _norm(String name) =>
      name.replaceAll('／', '/').split('/').map((s) => s.trim()).join('/');

  /// 名称必须真实存在：否则会静悄悄查出 0 笔，模型就以为没有账单。
  void checkNames(AssistantQuery q) {
    for (final want in q.categories.map(_norm)) {
      if (!_categories.any((c) => c.name == want || catPath(c) == want)) {
        throw AssistantQueryException('没有叫「$want」的分类；只能用上下文里的分类名，也可以改用 keywords 查');
      }
    }
    for (final want in q.tags) {
      if (!_tags.any((t) => t.name == want)) {
        throw AssistantQueryException('没有叫「$want」的标签；只能用上下文里的标签名，也可以改用 keywords 查');
      }
    }
    for (final want in q.accounts) {
      if (!_accounts.any((a) => a.name == want)) {
        throw AssistantQueryException('没有叫「$want」的账户；只能用上下文里的账户名');
      }
    }
  }

  /// 标了「不计入收支」的平时查不出来：查出来的合计要和首页、统计对得上；带了 excluded 才只查它们。
  /// [anyCounting] 不管这一条，用来数有几笔因此没算进去。
  bool matches(BillListItem it, AssistantQuery q, {bool anyCounting = false}) {
    final b = it.bill;
    if (!anyCounting && b.excluded != q.flags.contains('excluded')) return false;
    final typeOk = switch (q.type) {
      'income' => b.type == BillType.income,
      'all' => b.type != BillType.transfer,
      _ => b.type == BillType.expense,
    };
    if (!typeOk) return false;
    if (q.members.isNotEmpty && !q.members.contains(it.member?.name ?? '')) return false;
    final account = accountName(b);
    if (q.accounts.isNotEmpty && !q.accounts.contains(account)) return false;
    if (q.minCents != null && b.amount < q.minCents!) return false;
    if (q.maxCents != null && b.amount > q.maxCents!) return false;
    if (q.categories.isNotEmpty) {
      final c = it.category;
      if (c == null) return false;
      final names = {catPath(c), topOf(c)!.name, c.name};
      if (!q.categories.any((w) => names.contains(_norm(w)))) return false;
    }
    if (q.tags.isNotEmpty &&
        !it.tags.any(
          (t) => q.tags.contains(t.name) || q.tags.contains(_tagById[t.parentId]?.name),
        )) {
      return false;
    }
    for (final f in q.flags) {
      final ok = switch (f) {
        'no_category' => it.category == null,
        'no_tag' => it.tags.isEmpty,
        'no_account' => account.isEmpty,
        'refunded' => it.hasRefund,
        'discounted' => it.hasDiscount,
        'reimburse_pending' => it.isReimbursePending,
        'reimbursed' => it.hasReimbursement,
        _ => true,
      };
      if (!ok) return false;
    }
    if (q.keywords.isEmpty && q.excludeKeywords.isEmpty) return true;
    final hay = [
      b.title,
      b.note,
      b.merchant,
      catPath(it.category),
      account,
      it.member?.name ?? '',
      for (final t in it.tags) t.name,
    ].join(' ').toLowerCase();
    bool hit(String k) => hay.contains(k.toLowerCase());
    if (q.keywords.isNotEmpty && !q.keywords.any(hit)) return false;
    return !q.excludeKeywords.any(hit);
  }
}

/// 在本地账本里执行助手给出的查询，算好汇总，并组装发给模型的数据。
/// 给了 [setIdOf] 时，每个时间段的结果带上账单组编号，后续动作和回答里的链接都用它。
Future<AssistantQueryResult> runAssistantQuery(
  AppDatabase db,
  AssistantQuery query, {
  String Function(AssistantRangeResult range)? setIdOf,
}) async {
  final repo = BillRepository(db);
  final matcher = await AssistantBillMatcher.load(db)..checkNames(query);
  final catPath = matcher.catPath;

  final rangeResults = <AssistantRangeResult>[];
  final rangePayloads = <Map<String, dynamic>>[];
  for (final r in query.ranges) {
    final all = await repo.getBillList(
      start: r.start,
      end: nextDay(r.end),
    );
    final items = [for (final it in all) if (matcher.matches(it, query)) it];
    // 条件都对得上、只因为不计入收支才没算进来的，告诉助手有几笔，免得用户以为漏了。
    final left = query.flags.contains('excluded')
        ? 0
        : all.where((it) => !it.counted && matcher.matches(it, query, anyCounting: true)).length;

    var expense = 0, income = 0, refunded = 0, reimbursed = 0;
    final byCat = <String, List<int>>{}; // name -> [cents, count]
    final bySub = <String, List<int>>{};
    final byMember = <String, List<int>>{};
    final byTag = <String, List<int>>{};
    void add(Map<String, List<int>> m, String k, int v) {
      final e = m.putIfAbsent(k, () => [0, 0]);
      e[0] += v;
      e[1] += 1;
    }

    for (final it in items) {
      final b = it.bill;
      if (b.type == BillType.expense) {
        expense += it.netAmountCents;
      } else if (b.type == BillType.income) {
        income += it.netAmountCents;
      }
      refunded += it.refundedCents;
      reimbursed += it.reimbursedCents;
      final value = it.netAmountCents;
      final typePrefix = query.type == 'all'
          ? (b.type == BillType.income ? '收入·' : '支出·')
          : '';
      add(byCat, '$typePrefix${matcher.topOf(it.category)?.name ?? '未分类'}', value);
      if (it.category?.parentId != null) {
        add(bySub, '$typePrefix${catPath(it.category)}', value);
      }
      add(byMember, it.member?.name ?? '未知成员', value);
      for (final t in it.tags) {
        add(byTag, t.name, value);
      }
    }

    List<Map<String, dynamic>> ranked(Map<String, List<int>> m, [int? limit]) {
      final entries = m.entries.toList()
        ..sort((a, b) => b.value[0].compareTo(a.value[0]));
      return [
        for (final e in (limit == null ? entries : entries.take(limit)))
          {'name': e.key, 'amount': _yuan(e.value[0]), 'count': e.value[1]},
      ];
    }

    final days = calendarDaysBetween(r.start, r.end) + 1;
    final summary = <String, dynamic>{
      'count': items.length,
      if (!r.isAll) 'days': days,
      if (query.type != 'income') 'expense': _yuan(expense),
      if (query.type != 'expense') 'income': _yuan(income),
      if (query.type == 'all') 'balance': _yuan(income - expense),
      if (query.type != 'income' && days > 0 && !r.isAll)
        'expense_daily_avg': _yuan((expense / days).round()),
      if (refunded > 0) 'refunded': _yuan(refunded),
      if (reimbursed > 0) 'reimbursed': _yuan(reimbursed),
      if (left > 0) 'excluded_count': left,
      'by_category': ranked(byCat),
      if (bySub.isNotEmpty) 'by_subcategory': ranked(bySub, 15),
      'by_member': ranked(byMember),
      if (byTag.isNotEmpty) 'by_tag': ranked(byTag, 10),
    };

    final bills = [
      for (final it in items.take(assistantMaxBillsPerRange))
        {
          'id': it.bill.id,
          'date': _dateTime(it.bill.occurredAt),
          'type': it.bill.type == BillType.income ? 'income' : 'expense',
          'amount': _yuan(it.bill.amount),
          if (it.netAmountCents != it.bill.amount)
            'net': _yuan(it.netAmountCents),
          'category': catPath(it.category),
          if (it.bill.title.trim().isNotEmpty) 'title': it.bill.title.trim(),
          if (it.bill.note.trim().isNotEmpty) 'note': it.bill.note.trim(),
          if (it.bill.merchant.trim().isNotEmpty)
            'merchant': it.bill.merchant.trim(),
          if (it.member != null) 'member': it.member!.name,
          if (matcher.accountName(it.bill).isNotEmpty)
            'account': matcher.accountName(it.bill),
          if (it.tags.isNotEmpty) 'tags': [for (final t in it.tags) t.name],
          if (it.refundedCents > 0) 'refunded': _yuan(it.refundedCents),
          if (!it.counted) 'excluded': true,
          if (it.main case final main?) 'main_id': main.id,
          if (it.isMain) 'sub_count': it.subCount,
          if (it.overCents > 0) ...{
            'over': _yuan(it.overCents),
            'needs_check': '待核对',
          },
        },
    ];

    final result = AssistantRangeResult(
      range: r,
      items: items,
      expenseNet: expense,
      income: income,
    );
    rangeResults.add(result);
    rangePayloads.add({
      if (setIdOf != null) 'set': setIdOf(result),
      'label': r.label,
      if (!r.isAll) ...{'start': _day(r.start), 'end': _day(r.end)},
      'summary': summary,
      'bills': bills,
      'truncated': items.length > assistantMaxBillsPerRange,
    });
  }

  final filtersText = describeAssistantQuery(query);
  return AssistantQueryResult(
    query: query,
    ranges: rangeResults,
    filtersText: filtersText,
    payload: {'filters': filtersText, 'ranges': rangePayloads},
  );
}
