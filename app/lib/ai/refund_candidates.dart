import '../data/database/tables.dart';
import '../data/repositories/models.dart';

/// 退款要挂到哪笔账单：把最可能的几笔挑出来放前面，其余照原来的先后。
///
/// 只看退得下这么多钱、日期不晚于退款的支出；金额一样或名字对得上的算可能，两样都对上的最靠前。
({List<BillListItem> likely, List<BillListItem> others}) rankRefundTargets(
  List<BillListItem> items, {
  required int amountCents,
  required List<String> names,
  DateTime? at,
}) {
  final latest = at == null ? null : DateTime(at.year, at.month, at.day + 1);
  final scored = <(int, int, BillListItem)>[];
  final others = <BillListItem>[];
  for (final (i, it) in items.indexed) {
    final b = it.bill;
    if (b.type != BillType.expense || it.netAmountCents < amountCents) continue;
    if (latest != null && !b.occurredAt.isBefore(latest)) continue;
    final score =
        (b.amount == amountCents ? 1 : 0) +
        (sharesName(names, '${b.title}\n${b.merchant}\n${b.note}') ? 2 : 0);
    score == 0 ? others.add(it) : scored.add((score, i, it));
  }
  scored.sort((a, b) => a.$1 == b.$1 ? a.$2.compareTo(b.$2) : b.$1.compareTo(a.$1));
  final likely = scored.take(5).toList();
  final rest = scored.skip(5).toList();
  return (
    likely: [for (final s in likely) s.$3],
    others: rest.isEmpty ? others : ([for (final s in rest) s.$3, ...others]..sort((a, b) => b.bill.occurredAt.compareTo(a.bill.occurredAt))),
  );
}

/// [names] 里有没有哪一段出现在 [text] 里。
bool sharesName(List<String> names, String text) {
  final plain = _plain(text);
  return {for (final n in names) ..._pieces(n)}.any(plain.contains);
}

String _plain(String s) => s.toLowerCase().replaceAll(RegExp(r'[ ·・()（）【】\[\]]'), '');

/// 名字拆成连着的三个字，有一段对得上就算；本来就短的整个比。
Iterable<String> _pieces(String name) sync* {
  final s = _plain(name).replaceAll(RegExp(r'已?全?额?退款(成功)?'), '');
  if (s.length < 2) return;
  if (s.length <= 3) {
    yield s;
    return;
  }
  for (var i = 0; i + 3 <= s.length; i++) {
    yield s.substring(i, i + 3);
  }
}
