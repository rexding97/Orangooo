import 'dart:io';

import 'package:drift/drift.dart' show OrderingTerm;
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import '../database/app_database.dart';
import '../ledgers/ledger_registry.dart';
import '../ledgers/ledger_storage.dart';
import '../media/media_store.dart';
import 'ledger_backup.dart';

typedef RescueBook = ({String localId, String name, bool archived});
typedef RescueResult = ({bool saved, LedgerBackupExport export, int drafts});

/// 移交后新版被卸载或清了数据时，从旧版逐本取出普通的完整备份。
/// 只读旧数据：不改交接记录，也不恢复旧版记账。
class HandoffRescue {
  const HandoffRescue(this.prefs, {this.storage = const DeviceLedgerStorage()});
  final SharedPreferences prefs;
  final LedgerStorage storage;

  Future<List<RescueBook>> books() => _registry((registry) async => [
        for (final row in await _rows(registry))
          (localId: row.localId, name: row.name, archived: row.state == 'archived'),
      ]);

  /// 先在应用私有目录打包，再由 [save] 存到用户选的位置，临时文件随即删掉。
  Future<RescueResult> export(
    RescueBook book, {
    required Future<bool> Function(File file) save,
    BackupProgress? onProgress,
  }) async {
    final row = await _registry(
      (registry) async => (await _rows(registry)).firstWhere((r) => r.localId == book.localId),
    );
    final parent = await storage.mediaParent(row.mediaRoot);
    final temp = await (await storage.mediaParent('handoff')).create(recursive: true);
    // 用 transfer- 开头，被系统中断时由下次启动的 clearTemp 清掉。
    final dir = await temp.createTemp('transfer-');
    final db = AppDatabase(
      storage.openDatabase(row.dbName),
      deviceId: prefs.getString('device.id') ?? '',
      localId: row.localId,
    );
    try {
      final file = File(p.join(dir.path, 'rescue.zip'));
      final export = await LedgerBackupService(db: db, mediaStore: MediaStore(parent))
          .exportTo(file, onProgress: onProgress);
      return (saved: await save(file), export: export, drafts: await _drafts(parent));
    } finally {
      await db.close();
      await dir.delete(recursive: true);
    }
  }

  Future<List<LocalLedgerRow>> _rows(LedgerRegistry registry) => (registry.select(registry.localLedgers)
        ..where((t) => t.state.isIn(['ready', 'archived']))
        ..orderBy([(t) => OrderingTerm.asc(t.sort), (t) => OrderingTerm.asc(t.createdAt)]))
      .get();

  Future<T> _registry<T>(Future<T> Function(LedgerRegistry registry) read) async {
    final registry = LedgerRegistry(storage.openDatabase(LedgerRegistry.databaseName));
    try {
      return await read(registry);
    } finally {
      await registry.close();
    }
  }

  static Future<int> _drafts(Directory parent) async {
    final dir = Directory(p.join(parent.path, aiDraftsFolder));
    if (!await dir.exists()) return 0;
    return dir
        .list(recursive: true, followLinks: false)
        .where((e) => e is File && p.basename(e.path) == 'draft.json')
        .length;
  }
}
