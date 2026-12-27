import 'dart:convert';
import 'dart:math' as math;

import 'package:drift/drift.dart';

import '../data/database/app_database.dart';

/// 花费对不上时，最多拿最近的这么多条别人的流水去凑差额。
const _costCandidates = 16;

/// 按流水重算物品的库存、使用次数和累计花费，服务器同步和设备直连共用。返回有没有改动。
///
/// 同步是整行后写者赢：两人各补一次货，流水是两条，库存和花费只剩一边的。
/// 结果只由行和流水决定，每台设备算出来都一样、重放也不变，因此不算一次修改：
/// 调用方要在 applying_remote 标记里跑，不改版本号和时间，也就不会盖掉别人改的名字。
/// 没有「创建」流水的物品无从算起，保持原样。[uuids] 为 null 表示全部物品。
Future<bool> recountItems(AppDatabase db, Set<String>? uuids) async {
  if (uuids != null && uuids.isEmpty) return false;
  final rows = await db.customSelect(
    'SELECT i.id, i.quantity, i.used_count, i.total_cost, i.device_id AS writer, '
    'l.uuid, l.kind, l.delta_quantity, l.amount, l.device_id, l.created_at, '
    'l.deleted_at IS NOT NULL AS gone '
    'FROM items i JOIN item_logs l ON l.item_id = i.id '
    'WHERE i.deleted_at IS NULL '
    '${uuids == null ? '' : 'AND i.uuid IN (SELECT value FROM json_each(?)) '}'
    // 时间只到秒：同一秒里先加后减，避免库存被错误地压到 0。
    "ORDER BY i.id, l.kind <> 'create', l.created_at, l.delta_quantity < 0, l.uuid",
    variables: [if (uuids != null) Variable.withString(jsonEncode(uuids.toList()))],
  ).get();
  var changed = false;
  for (var i = 0; i < rows.length;) {
    final item = rows[i].data;
    var quantity = 0, used = 0, cost = 0;
    var counted = false;
    final others = <Map<String, dynamic>>[];
    for (; i < rows.length && rows[i].data['id'] == item['id']; i++) {
      final log = rows[i].data;
      final gone = log['gone'] == 1;
      final amount = log['amount'] as int;
      if (log['kind'] != 'create' && amount != 0 && log['device_id'] != item['writer']) {
        others.add(log);
      }
      if (gone) continue;
      final delta = log['delta_quantity'] as int;
      // 和记录使用时一样，库存不会小于 0。
      quantity = math.max(0, quantity + delta);
      cost += amount;
      if (log['kind'] == 'use') used -= delta;
      if (log['kind'] == 'create') counted = true;
    }
    if (!counted) continue;
    var total = item['total_cost'] as int;
    if (cost != total && _explains(others, cost - total)) total = math.max(0, cost);
    if (quantity == item['quantity'] && used == item['used_count'] && total == item['total_cost']) {
      continue;
    }
    await db.customStatement(
      'UPDATE items SET quantity = ?, used_count = ?, total_cost = ? WHERE id = ?',
      [quantity, used, total, item['id']],
    );
    changed = true;
  }
  return changed;
}

/// 这些没删的流水加起来该剩多少，顺序和算法同 [recountItems]。
int replayQuantity(Iterable<ItemLog> logs) {
  int rank(bool later) => later ? 1 : 0;
  final sorted = logs.toList()
    ..sort((a, b) {
      var order = rank(a.kind != 'create') - rank(b.kind != 'create');
      if (order == 0) order = a.createdAt.compareTo(b.createdAt);
      if (order == 0) order = rank(a.deltaQuantity < 0) - rank(b.deltaQuantity < 0);
      return order != 0 ? order : a.uuid.compareTo(b.uuid);
    });
  return sorted.fold(0, (n, l) => math.max(0, n + l.deltaQuantity));
}

/// 差额能不能由写这一行的设备没看到的别人的流水解释：多记的取正，删掉的取负，凑某几条之和。
///
/// 解释不了的当作手动改过的花费（旧版手动改不留流水），保持原值。
/// 手动值恰好等于少算了别人某几笔时分不出来，会被改正成流水之和。
bool _explains(List<Map<String, dynamic>> logs, int diff) {
  logs.sort((a, b) {
    final time = (b['created_at'] as int).compareTo(a['created_at'] as int);
    return time != 0 ? time : (b['uuid'] as String).compareTo(a['uuid'] as String);
  });
  final sums = <int>{};
  for (final log in logs.take(_costCandidates)) {
    final value = log['gone'] == 1 ? -(log['amount'] as int) : log['amount'] as int;
    sums.addAll([value, for (final s in sums) s + value]);
  }
  return sums.contains(diff);
}
