import 'package:drift/drift.dart';
import 'package:uuid/uuid.dart';

import '../database/app_database.dart';
import '../database/tables.dart';
import '../database/write_marks.dart';

/// 资产账户的确定性 uuid 命名空间（与周期账单同一个 URL 命名空间，名字前缀不同）。
///
/// 预置账户和从老账单迁移出来的账户都用 `UUIDv5(ns, "account|<名称>")`，
/// 这样两台手机各自升级到 v5 后得到**同一个** uuid，同步时自然合并，不会出现两份「微信支付」。
const String accountUuidNamespace = '6ba7b811-9dad-11d1-80b4-00c04fd430c8';

const _uuid = Uuid();

String accountUuidForName(String name) =>
    _uuid.v5(accountUuidNamespace, 'account|${name.trim()}');

/// 预置账户：名称与 v4 之前写死的四个选项一致，老账单能直接对上。
const List<(String, AccountKind)> defaultAccounts = [
  ('微信支付', AccountKind.wechat),
  ('支付宝', AccountKind.alipay),
  ('银行卡', AccountKind.debit),
  ('现金', AccountKind.cash),
];

AccountKind guessAccountKind(String name) {
  final n = name.toLowerCase();
  if (n.contains('微信')) return AccountKind.wechat;
  if (n.contains('支付宝') || n.contains('花呗')) return AccountKind.alipay;
  if (n.contains('信用')) return AccountKind.credit;
  if (n.contains('现金')) return AccountKind.cash;
  if (n.contains('卡') || n.contains('银行')) return AccountKind.debit;
  return AccountKind.other;
}

/// 为每个账本补齐账户：预置四个 + 老账单 / 周期规则里出现过的账户名；
/// 再把 `account_id` 为空的账单、周期规则按名称关联上。幂等，可重复执行。
///
/// 账单的关联更新在 `applying_remote` 下进行，不进同步队列：
/// 另一台设备会自己做同样的迁移，老客户端发来的账单也会在解码时按名称关联。
Future<void> backfillAccounts(AppDatabase db, {DateTime? now}) async {
  final nowSec = (now ?? DateTime.now()).millisecondsSinceEpoch ~/ 1000;
  final ledgers = await db
      .customSelect('SELECT id FROM ledgers WHERE deleted_at IS NULL ORDER BY id')
      .get();
  for (final l in ledgers) {
    final ledgerId = l.read<int>('id');
    final names = <String>[for (final d in defaultAccounts) d.$1];
    final used = await db.customSelect(
      "SELECT DISTINCT account AS name FROM bills WHERE ledger_id = ? AND account <> '' "
      "UNION SELECT DISTINCT account AS name FROM recurring_rules WHERE ledger_id = ? AND account <> ''",
      variables: [Variable.withInt(ledgerId), Variable.withInt(ledgerId)],
    ).get();
    for (final r in used) {
      final name = r.read<String>('name').trim();
      if (name.isNotEmpty && !names.contains(name)) names.add(name);
    }
    for (var i = 0; i < names.length; i++) {
      final name = names[i];
      final exists = await db.customSelect(
        'SELECT 1 FROM accounts WHERE ledger_id = ? AND name = ? AND deleted_at IS NULL LIMIT 1',
        variables: [Variable.withInt(ledgerId), Variable.withString(name)],
      ).get();
      if (exists.isNotEmpty) continue;
      var kind = guessAccountKind(name);
      for (final d in defaultAccounts) {
        if (d.$1 == name) kind = d.$2;
      }
      await db.customStatement(
        'INSERT OR IGNORE INTO accounts (uuid, ledger_id, name, kind, sort, color_slot, '
        'created_at, updated_at, device_id) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)',
        [accountUuidForName(name), ledgerId, name, kind.name, i, i % 6, nowSec, nowSec, db.deviceId],
      );
    }
  }

  await db.applyingRemote(() async {
    for (final table in ['bills', 'recurring_rules']) {
      await db.customStatement(
        'UPDATE $table SET account_id = (SELECT a.id FROM accounts a '
        'WHERE a.ledger_id = $table.ledger_id AND a.name = $table.account AND a.deleted_at IS NULL '
        "ORDER BY a.id LIMIT 1) WHERE account_id IS NULL AND account <> ''",
      );
    }
  });
}
