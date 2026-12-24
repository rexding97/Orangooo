import 'package:drift/drift.dart';

import 'app_database.dart';

/// 触发器要看的写入标记。
///
/// 标记和数据在同一个事务里：App 在任何一步被杀都会一起回滚，
/// 不会留在库里让之后的本地修改漏同步。
extension WriteMarks on AppDatabase {
  /// 写入别处来的数据：不进服务器同步队列，也不生成直连版本。
  Future<T> applyingRemote<T>(Future<T> Function() body) => _marked('applying_remote', body);

  /// 写入 App 自动生成的数据：直连版本的时间记为 0，人工改过的总是优先。
  Future<T> stampingOrigin<T>(Future<T> Function() body) => _marked('stamp_origin', body);

  Future<T> _marked<T>(String key, Future<T> Function() body) => transaction(() async {
    await customStatement("INSERT OR REPLACE INTO sync_meta (key, value) VALUES ('$key', '1')");
    final result = await body();
    await customStatement("DELETE FROM sync_meta WHERE key = '$key'");
    return result;
  });

  /// 直连账本里已经被删掉的行。本机可能只有删除记录、没有内容，
  /// 自动补数据前要先查，否则会把别的设备删掉的又带回来。
  Future<Set<String>> deletedInVersions(String table, Iterable<String> uuids) async {
    final result = <String>{};
    final all = uuids.toList();
    for (var i = 0; i < all.length; i += 300) {
      final chunk = all.sublist(i, i + 300 > all.length ? all.length : i + 300);
      final rows = await customSelect(
        'SELECT row_uuid FROM row_versions WHERE table_name = ? AND cl % 2 = 1 '
        "AND (SELECT value FROM sync_meta WHERE key = 'sync_mode') IS 'p2p' "
        'AND row_uuid IN (${List.filled(chunk.length, '?').join(', ')})',
        variables: [Variable.withString(table), for (final u in chunk) Variable.withString(u)],
      ).get();
      result.addAll([for (final r in rows) r.read<String>('row_uuid')]);
    }
    return result;
  }
}
