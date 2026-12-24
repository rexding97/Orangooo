import 'package:drift/drift.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../database/app_database.dart';
import '../providers.dart';

/// 记在账本库里，这样每本账各有各的备份时间。
const String _lastFullBackupKey = 'last_full_backup_at';

/// 这本账上次导出完整备份（含图片）的时间；没做过为 null。
final lastFullBackupProvider = FutureProvider<DateTime?>(
  (ref) => readLastFullBackup(ref.watch(appDatabaseProvider)),
);

Future<DateTime?> readLastFullBackup(AppDatabase db) async {
  final row = await db
      .customSelect(
        'SELECT value FROM sync_meta WHERE key = ?',
        variables: [Variable.withString(_lastFullBackupKey)],
      )
      .getSingleOrNull();
  final ms = int.tryParse(row?.read<String?>('value') ?? '');
  return ms == null ? null : DateTime.fromMillisecondsSinceEpoch(ms);
}

Future<void> saveLastFullBackup(AppDatabase db, DateTime at) => db.customStatement(
  'INSERT OR REPLACE INTO sync_meta (key, value) VALUES (?, ?)',
  [_lastFullBackupKey, '${at.millisecondsSinceEpoch}'],
);
