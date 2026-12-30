import 'dart:convert';
import 'dart:io';

import 'package:archive/archive_io.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import '../ledgers/ledger_contracts.dart';
import 'ledger_backup.dart';

/// 打包给独立新版本的全部数据。外层还是 zip：
///   manifest.json       这份迁移包的版本、来源和每本账的摘要
///   prefs.json          部分全局设置（不含登录令牌和设备编号）
///   ledgers/0.zip ...   每本账一份 [LedgerBackupService] 的完整备份
///
/// 新版本收到后把每个 `ledgers/*.zip` 按「恢复为一本新账本」导入即可。
class LedgerMigrationService {
  LedgerMigrationService({
    required this.manager,
    required this.prefs,
    this.sourcePackage = '',
    this.sourceVersion = '',
  });

  static const String format = 'orangooo-migration';
  static const int version = 1;

  static const String _prefsEntry = 'prefs.json';
  static const String _manifestEntry = 'manifest.json';

  /// 这些全局设置不跟着迁移，其余设置（主题、AI 渠道等）都放进 prefs.json。
  static const Set<String> _excludedPrefs = {
    'device.id',
    'server_account_token',
    // 生理期记录（PeriodStore.prefsKey）是私人的，只留在这部手机上，不进任何能带走的文件。
    'period_log_v1',
  };
  static const List<String> _excludedPrefixes = ['app_news_'];

  final LedgerManager manager;
  final SharedPreferences prefs;
  final String sourcePackage;
  final String sourceVersion;

  /// 打包全部可读取的账本；还没传完、正在转换的账本不打包，名字放在结果里。
  Future<LedgerMigrationExport> exportTo(
    File target, {
    MigrationProgress? onProgress,
  }) async {
    final fetchedAt = DateTime.now().toUtc();
    await target.parent.create(recursive: true);
    final work = await Directory(target.parent.path).createTemp('.migration-');
    final ledgers = [
      for (final l in manager.ledgers)
        if (l.state == LedgerState.ready || l.state == LedgerState.archived) l,
    ];
    final skipped = [
      for (final l in manager.ledgers)
        if (l.state != LedgerState.ready && l.state != LedgerState.archived)
          l.name,
    ];
    final entries = <Map<String, Object?>>[];
    final backupFiles = <File>[];
    var recordCount = 0;
    var imageCount = 0;
    var missingOriginals = 0;
    try {
      for (final (i, ledger) in ledgers.indexed) {
        final runtime = await manager.open(ledger.localId);
        final row =
            await (runtime.db.select(runtime.db.ledgers)
                  ..where((l) => l.deletedAt.isNull())
                  ..limit(1))
                .getSingleOrNull();
        final name = (row?.name ?? ledger.name).trim();
        final uuid = row?.uuid ?? ledger.ledgerUuid ?? '';
        onProgress?.call(i, ledgers.length, name, 0, 0);
        final backupFile = File(p.join(work.path, 'ledger-$i.zip'));
        final fetchDir = Directory(p.join(work.path, 'fetch-$i'))
          ..createSync(recursive: true);
        final exported =
            await LedgerBackupService(
              db: runtime.db,
              mediaStore: runtime.mediaStore,
            ).exportTo(
              backupFile,
              includeImages: true,
              fetchOriginal: (sha) async {
                try {
                  return await runtime.backend.fetchOriginal(sha, fetchDir);
                } catch (_) {
                  return null;
                }
              },
              onProgress: (done, total) =>
                  onProgress?.call(i, ledgers.length, name, done, total),
            );
        backupFiles.add(backupFile);
        recordCount += exported.recordCount;
        imageCount += exported.imageCount;
        missingOriginals += exported.missingOriginals;
        entries.add({
          'name': name.isEmpty ? '我的账本' : name,
          'ledger_uuid': uuid,
          'mode': ledger.mode.name,
          'state': ledger.state.name,
          'backup': 'ledgers/$i.zip',
          'record_count': exported.recordCount,
          'image_count': exported.imageCount,
          'missing_originals': exported.missingOriginals,
        });
      }

      final prefsJson = <String, Object?>{};
      for (final key in prefs.getKeys()) {
        if (_excludedPrefs.contains(key)) continue;
        if (_excludedPrefixes.any(key.startsWith)) continue;
        final value = prefs.get(key);
        if (value == null) continue;
        prefsJson[key] = value is Set ? value.toList() : value;
      }
      final manifest = {
        'format': format,
        'version': version,
        'exported_at': fetchedAt.toIso8601String(),
        'source_package': sourcePackage,
        'source_version': sourceVersion,
        'preferences': _prefsEntry,
        'ledgers': entries,
        'skipped': skipped,
      };

      final zip = ZipFileEncoder()..create(target.path);
      try {
        zip.addArchiveFile(
          ArchiveFile.string(
            _manifestEntry,
            const JsonEncoder.withIndent('  ').convert(manifest),
          ),
        );
        zip.addArchiveFile(
          ArchiveFile.string(_prefsEntry, jsonEncode(prefsJson)),
        );
        for (var i = 0; i < backupFiles.length; i++) {
          await zip.addFile(
            backupFiles[i],
            'ledgers/$i.zip',
            ZipFileEncoder.store,
          );
        }
        await zip.close();
      } catch (_) {
        try {
          await zip.close();
        } catch (_) {}
        if (await target.exists()) await target.delete();
        rethrow;
      }

      return LedgerMigrationExport(
        ledgerCount: ledgers.length,
        skippedLedgers: skipped,
        recordCount: recordCount,
        imageCount: imageCount,
        missingOriginals: missingOriginals,
        bytes: await target.length(),
        ledgerNames: [for (final e in entries) e['name']! as String],
      );
    } finally {
      try {
        await work.delete(recursive: true);
      } catch (_) {}
    }
  }
}

class LedgerMigrationExport {
  const LedgerMigrationExport({
    required this.ledgerCount,
    required this.skippedLedgers,
    required this.recordCount,
    required this.imageCount,
    required this.missingOriginals,
    required this.bytes,
    required this.ledgerNames,
  });

  final int ledgerCount;
  final List<String> skippedLedgers;
  final int recordCount;
  final int imageCount;
  final int missingOriginals;
  final int bytes;
  final List<String> ledgerNames;
}

typedef MigrationProgress = void Function(
  int ledgerDone,
  int ledgerTotal,
  String ledgerName,
  int imageDone,
  int imageTotal,
);
