import '../data/database/app_database.dart';
import '../data/database/tables.dart';
import '../data/repositories/bill_repository.dart';
import 'assistant_api.dart';
import 'assistant_query_runner.dart';

/// 助手查到的「一组账单」：回答里的链接、批量修改、之后说的「这些」都指向它。
class AssistantBillSet {
  const AssistantBillSet({
    required this.id,
    required this.query,
    required this.billIds,
    required this.expenseNet,
    required this.income,
  });

  /// 对话内唯一，如 `s3`。
  final String id;

  /// 只有一个时间段。
  final AssistantQuery query;

  /// 查的那一刻符合条件的账单，按时间倒序。
  final List<int> billIds;
  final int expenseNet;
  final int income;

  String get label => query.ranges.first.label;
  String get filtersText => describeAssistantQuery(query);

  Map<String, dynamic> toJson() => {
    'id': id,
    'query': query.toJson(),
    'bill_ids': billIds,
    'expense': expenseNet,
    'income': income,
  };

  factory AssistantBillSet.fromJson(Map<String, dynamic> json) => AssistantBillSet(
    id: json['id'] as String,
    query: AssistantQuery.fromJson(Map<String, dynamic>.from(json['query'] as Map)),
    billIds: [for (final v in json['bill_ids'] as List) (v as num).toInt()],
    expenseNet: (json['expense'] as num).toInt(),
    income: (json['income'] as num).toInt(),
  );
}

/// 回答里一段可以点的文字。
class AssistantLink {
  const AssistantLink({
    required this.start,
    required this.end,
    this.billId,
    this.query,
    this.billIds = const [],
  });

  /// 在 [AssistantMessage.text] 里的位置。
  final int start;
  final int end;

  /// 指向一笔账单时不为空。
  final int? billId;

  /// 指向一组账单时：条件和当时符合的账单。
  final AssistantQuery? query;
  final List<int> billIds;

  Map<String, dynamic> toJson() => {
    'start': start,
    'end': end,
    if (billId != null) 'bill': billId,
    if (query != null) 'query': query!.toJson(),
    if (billIds.isNotEmpty) 'bill_ids': billIds,
  };

  factory AssistantLink.fromJson(Map<String, dynamic> json) => AssistantLink(
    start: (json['start'] as num).toInt(),
    end: (json['end'] as num).toInt(),
    billId: (json['bill'] as num?)?.toInt(),
    query: json['query'] is Map
        ? AssistantQuery.fromJson(Map<String, dynamic>.from(json['query'] as Map))
        : null,
    billIds: [
      for (final v in (json['bill_ids'] as List? ?? const [])) (v as num).toInt(),
    ],
  );
}

final _linkRe = RegExp(r'\[\[([^\[\]|]+)\|([^\[\]]+)\]\]');
final _numberRe = RegExp(r'([\d,]+(?:\.\d+)?)\s*([笔元])?');

/// 去掉链接标记，只留给人看的文字。
String stripAssistantLinks(String raw) =>
    raw.replaceAllMapped(_linkRe, (m) => m.group(1)!);

/// 把模型回答里的 `[[文字|s1|tag=下午茶]]` / `[[文字|bill:12]]` 变成可点的链接。
///
/// 链接由手机重新算一遍：组不存在、筛出来是空的、或者文字里写的金额 / 笔数和算出来的
/// 对不上，就只留文字不给点，免得点开看到的和说的不是一回事。
Future<({String text, List<AssistantLink> links})> resolveAssistantLinks(
  AppDatabase db,
  String raw,
  AssistantBillSet? Function(String id) setOf,
) async {
  final matches = _linkRe.allMatches(raw).toList();
  if (matches.isEmpty) return (text: raw, links: const <AssistantLink>[]);
  final repo = BillRepository(db);
  final matcher = await AssistantBillMatcher.load(db);
  final byId = {
    for (final it in await repo.getBillList(start: DateTime(2000), end: DateTime(2101)))
      it.bill.id: it,
  };
  final out = StringBuffer();
  final links = <AssistantLink>[];
  var last = 0;
  for (final m in matches) {
    out.write(raw.substring(last, m.start));
    last = m.end;
    final label = m.group(1)!;
    final start = out.length;
    out.write(label);
    final parts = m.group(2)!.split('|').map((p) => p.trim()).toList();
    final target = parts.first;
    if (target.startsWith('bill:')) {
      final item = byId[int.tryParse(target.substring(5).trim())];
      if (item != null && _numbersMatch(label, 1, [item.bill.amount, item.netAmountCents])) {
        links.add(AssistantLink(start: start, end: out.length, billId: item.bill.id));
      }
      continue;
    }
    final set = setOf(target);
    if (set == null) continue;
    final query = _narrow(set.query, parts.skip(1));
    if (query == null) continue;
    final items = [
      for (final id in set.billIds)
        if (byId[id] != null && (query == set.query || matcher.matches(byId[id]!, query)))
          byId[id]!,
    ];
    if (items.isEmpty) continue;
    var expense = 0, income = 0;
    for (final it in items) {
      if (it.bill.type == BillType.income) {
        income += it.netAmountCents;
      } else if (it.bill.type == BillType.expense) {
        expense += it.netAmountCents;
      }
    }
    if (!_numbersMatch(label, items.length, [expense, income, (income - expense).abs()])) continue;
    links.add(
      AssistantLink(
        start: start,
        end: out.length,
        query: query,
        billIds: [for (final it in items) it.bill.id],
      ),
    );
  }
  out.write(raw.substring(last));
  return (text: out.toString(), links: links);
}

/// 在原来的条件上再加几个；写了不认识的条件返回 null。
AssistantQuery? _narrow(AssistantQuery base, Iterable<String> conditions) {
  var q = base;
  for (final part in conditions.expand((p) => p.split(';'))) {
    if (part.trim().isEmpty) continue;
    final eq = part.indexOf('=');
    if (eq < 0) return null;
    final value = part.substring(eq + 1).trim();
    if (value.isEmpty) return null;
    switch (part.substring(0, eq).trim()) {
      case 'category' when value == '未分类':
        q = q.copyWith(flags: [...q.flags, 'no_category']);
      case 'category':
        q = q.copyWith(categories: [value]);
      case 'tag':
        q = q.copyWith(tags: [value]);
      case 'member':
        q = q.copyWith(members: [value]);
      case 'account':
        q = q.copyWith(accounts: [value]);
      case 'keyword':
        q = q.copyWith(keywords: [value]);
      case 'type' when const ['expense', 'income'].contains(value):
        q = q.copyWith(type: value);
      default:
        return null;
    }
  }
  return q;
}

/// 文字里带单位（¥ / 元 / 笔）的数字要和真实的一致；没写数字的直接通过。
bool _numbersMatch(String label, int count, List<int> amounts) {
  for (final m in _numberRe.allMatches(label)) {
    final unit = m.group(2);
    final text = m.group(1)!.replaceAll(',', '');
    final value = double.tryParse(text);
    if (value == null) continue;
    if (unit == '笔') {
      if (value != count) return false;
      continue;
    }
    final money = unit == '元' || (m.start > 0 && label[m.start - 1] == '¥');
    if (!money) continue;
    final cents = (value * 100).round();
    final tolerance = text.contains('.') ? 0 : 100;
    if (!amounts.any((a) => a == cents || (a - cents).abs() < tolerance)) return false;
  }
  return true;
}
