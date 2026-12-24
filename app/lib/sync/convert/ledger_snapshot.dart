import 'dart:io';

import 'package:path/path.dart' as p;

import '../../data/database/write_marks.dart';
import '../../data/ledgers/ledger_contracts.dart';
import '../sync_engine.dart';
import 'auto_backup.dart';

/// 整个账本库的快照，逐行原样还原，包括同步队列和登录信息。
///
/// 只用在扫码加入：对方的数据会一批批写进来，加入失败时要能完全退回去。
/// 库里记着快照的文件名，只有对得上才会还原，旧文件没删掉也不会误用。
class LedgerSnapshot {
  LedgerSnapshot(this.runtime)
    : _engine = SyncEngine(db: runtime.db, mediaStore: runtime.mediaStore);

  static const String metaKey = 'convert_snapshot';
  static final _name = RegExp(r'^join-\d{13}\.sqlite$');

  final LedgerRuntime runtime;
  final SyncEngine _engine;

  File _file(String name) => File(p.join(AutoBackup.directory(runtime).path, name));

  /// 返回文件名；调用方把它写进 [metaKey]，并和切换放在同一个事务里。
  Future<String> take() async {
    final name = 'join-${DateTime.now().millisecondsSinceEpoch.toString().padLeft(13, '0')}.sqlite';
    final file = _file(name);
    await file.parent.create(recursive: true);
    if (await file.exists()) await file.delete();
    await runtime.db.customStatement('VACUUM INTO ?', [file.path]);
    return name;
  }

  /// 有没有可还原的快照。
  Future<bool> exists() async {
    final name = await _engine.metaGet(metaKey);
    return name != null && _name.hasMatch(name) && await _file(name).exists();
  }

  Future<void> restore() async {
    final db = runtime.db;
    final name = (await _engine.metaGet(metaKey))!;
    if (!_name.hasMatch(name)) throw StateError('快照名称不正确');
    await db.customStatement('ATTACH DATABASE ? AS snap', [_file(name).path]);
    try {
      final tables = [
        for (final r in await db
            .customSelect(
              "SELECT name FROM snap.sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite_%'",
            )
            .get())
          r.read<String>('name'),
      ]..sort((a, b) => a == 'sync_meta' ? 1 : b == 'sync_meta' ? -1 : a.compareTo(b));
      await db.applyingRemote(() async {
        await db.customStatement('PRAGMA defer_foreign_keys = ON');
        // sync_meta 放最后：写入标记就在里面，换掉之后触发器会重新生效。
        for (final table in tables) {
          await db.customStatement('DELETE FROM main."$table"');
          await db.customStatement('INSERT INTO main."$table" SELECT * FROM snap."$table"');
        }
      });
    } finally {
      await db.customStatement('DETACH DATABASE snap');
    }
    db.markTablesUpdated(db.allTables);
    await _deleteFiles();
  }

  /// 不再需要：先让库里的记录失效，再删文件。
  Future<void> discard() async {
    await _engine.metaDelete(metaKey);
    await _deleteFiles();
  }

  Future<void> _deleteFiles() async {
    try {
      final dir = AutoBackup.directory(runtime);
      if (!await dir.exists()) return;
      await for (final e in dir.list(followLinks: false)) {
        if (e is File && _name.hasMatch(p.basename(e.path))) await e.delete();
      }
    } catch (_) {
      // 文件名对不上就不会再用到，下次再删。
    }
  }
}
