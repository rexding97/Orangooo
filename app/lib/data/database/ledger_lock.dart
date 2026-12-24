import 'package:drift/drift.dart';

import 'app_database.dart';

/// 账本暂时不能改（正在加入、正在转化、已归档）时，本地写入抛的异常。
class LedgerReadOnlyException implements Exception {
  const LedgerReadOnlyException(this.message);

  /// 给用户看的中文。
  final String message;

  @override
  String toString() => message;
}

const _tag = 'ledger_read_only:';

/// 只读拦截：给只读的账本装上临时触发器，业务表的本地写入一律失败。
///
/// 临时触发器只属于这一条连接，不写进数据库文件：能写的账本里根本没有它，
/// 不多花一点时间；要不要锁以登记库为准，每次打开重新装，不会残留。
/// 远端数据（applying_remote）和 [LedgerLock.whileLocked] 里的写入照常放行。
extension LedgerLock on AppDatabase {
  Future<void> lock(String message) => transaction(() async {
    await unlock();
    final text = message.replaceAll("'", "''");
    for (final table in AppDatabase.syncTables) {
      for (final op in _operations) {
        await customStatement('''
CREATE TEMP TRIGGER lock_${table}_$op BEFORE $op ON main.$table
WHEN (SELECT value FROM sync_meta WHERE key = 'applying_remote') IS NOT '1'
 AND (SELECT value FROM sync_meta WHERE key = '$_bypassKey') IS NOT '1'
BEGIN
  SELECT RAISE(ABORT, '$_tag$text');
END
''');
      }
    }
  });

  Future<void> unlock() => transaction(() async {
    for (final table in AppDatabase.syncTables) {
      for (final op in _operations) {
        await customStatement('DROP TRIGGER IF EXISTS temp.lock_${table}_$op');
      }
    }
  });

  /// 用户明确要求、又不算记账的修改（给归档的账本改名）。照常进同步队列、生成版本。
  Future<T> whileLocked<T>(Future<T> Function() body) => transaction(() async {
    await customStatement(
      "INSERT OR REPLACE INTO sync_meta (key, value) VALUES ('$_bypassKey', '1')",
    );
    final result = await body();
    await customStatement("DELETE FROM sync_meta WHERE key = '$_bypassKey'");
    return result;
  });
}

const _bypassKey = 'lock_bypass';
const _operations = ['INSERT', 'UPDATE', 'DELETE'];

/// 把触发器的报错换成用户能看懂的 [LedgerReadOnlyException]。
class ReadOnlyErrors extends QueryInterceptor {
  static final _pattern = RegExp('$_tag([^\\n,]*)');

  Future<T> _translate<T>(Future<T> Function() run) async {
    try {
      return await run();
    } catch (e, stack) {
      // 数据库可能在后台 isolate 里，原来的异常类型传不过来，只能看文字。
      final match = _pattern.firstMatch('$e');
      if (match == null) rethrow;
      Error.throwWithStackTrace(LedgerReadOnlyException(match.group(1)!.trim()), stack);
    }
  }

  @override
  Future<void> runCustom(QueryExecutor executor, String statement, List<Object?> args) =>
      _translate(() => executor.runCustom(statement, args));

  @override
  Future<int> runInsert(QueryExecutor executor, String statement, List<Object?> args) =>
      _translate(() => executor.runInsert(statement, args));

  @override
  Future<int> runUpdate(QueryExecutor executor, String statement, List<Object?> args) =>
      _translate(() => executor.runUpdate(statement, args));

  @override
  Future<int> runDelete(QueryExecutor executor, String statement, List<Object?> args) =>
      _translate(() => executor.runDelete(statement, args));

  @override
  Future<void> runBatched(QueryExecutor executor, BatchedStatements statements) =>
      _translate(() => executor.runBatched(statements));

  /// `RETURNING` 的写入走的是查询。
  @override
  Future<List<Map<String, Object?>>> runSelect(
    QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) => _translate(() => executor.runSelect(statement, args));
}
