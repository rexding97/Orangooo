import 'dart:convert';
import 'dart:io';

import 'package:archive/archive_io.dart';
import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import '../ledgers/ledger_contracts.dart';
import '../ledgers/ledger_manager.dart';
import 'ledger_backup.dart';
import 'ledger_migration.dart';

typedef LegacyEntry = ({
  String name, bool archived, String mode, int records, int images, int missing,
});

/// 只接受旧版生成的外层格式，内层账本复用普通备份的校验和恢复逻辑。
class LegacyImport {
  LegacyImport._(this.file, this.digest, this.entries, this.skipped, this.theme, this.followSystem);

  final File file;
  final String digest;
  final List<LegacyEntry> entries;
  final List<String> skipped;
  final String? theme;
  final bool? followSystem;

  static const _invalid = LedgerBackupFormatException('迁移文件不完整或版本不支持，请用旧版重新导出');
  static Future<String> _digest(File file) async => (await sha256.bind(file.openRead()).single).toString();

  static Future<LegacyImport> preview(File file, {Iterable<String> existingNames = const []}) async {
    final digest = await _digest(file);
    final input = InputFileStream(file.path);
    try {
      final zip = ZipDecoder().decodeStream(input);
      Map<String, dynamic> json(String name) {
        final item = zip.findFile(name);
        if (item == null || !item.isFile || item.size > 4 * 1024 * 1024) throw _invalid;
        return jsonDecode(utf8.decode(item.readBytes()!)) as Map<String, dynamic>;
      }

      final manifest = json('manifest.json');
      if (manifest['format'] != LedgerMigrationService.format ||
          manifest['version'] != 1 || manifest['source_package'] != 'cn.rexding.tuantuan' ||
          manifest['preferences'] != 'prefs.json') {
        throw _invalid;
      }
      final entries = <LegacyEntry>[];
      final names = existingNames.toSet();
      for (final (i, item) in (manifest['ledgers'] as List).indexed) {
        final original = (item['name'] as String).trim();
        if (original.isEmpty) throw _invalid;
        var name = original;
        for (var n = 1; !names.add(name); n++) {
          name = n == 1 ? '$original（旧版）' : '$original（旧版 $n）';
        }
        final entry = (
          name: name,
          archived: item['state'] == 'archived',
          mode: item['mode'] as String,
          records: item['record_count'] as int,
          images: item['image_count'] as int,
          missing: item['missing_originals'] as int,
        );
        final path = 'ledgers/$i.zip';
        if (item['backup'] != path || zip.findFile(path)?.isFile != true ||
            !const ['ready', 'archived'].contains(item['state']) ||
            !const ['local', 'server', 'p2p'].contains(entry.mode) ||
            entry.records <= 0 || entry.missing < 0 || entry.missing > entry.images) {
          throw _invalid;
        }
        entries.add(entry);
      }
      if (entries.isEmpty) throw const LedgerBackupFormatException('没有可导入的账本，请先在旧版完成同步');
      // 只取外观偏好，绝不整体写回旧版的设备、登录或 AI 渠道设置。
      final prefs = json('prefs.json');
      return LegacyImport._(
        file, digest, List.unmodifiable(entries), List<String>.from(manifest['skipped'] as List),
        prefs['appearance.themeId'] as String?, prefs['appearance.followSystem'] as bool?,
      );
    } on LedgerBackupFormatException {
      rethrow;
    } catch (_) {
      throw _invalid;
    } finally {
      await input.close();
    }
  }

  Future<({int bills, List<LocalLedger> imported})> restore(DriftLedgerManager manager) async {
    if (await _digest(file) != digest) throw _invalid;
    final input = InputFileStream(file.path);
    var bills = 0;
    try {
      final zip = ZipDecoder().decodeStream(input);
      final imported = await manager.restoreLocalBatch(
        digest: digest,
        entries: [for (final e in entries) (name: e.name, archived: e.archived)],
        restore: (i, db, media, uuid) async {
          final entry = entries[i];
          final tmp = File(p.join(media.rootDir.path, 'old-ledger.zip'));
          await tmp.parent.create(recursive: true);
          try {
            final out = OutputFileStream(tmp.path);
            try {
              zip.findFile('ledgers/$i.zip')!.writeContent(out);
            } finally {
              await out.close();
            }
            final result = await LedgerBackupService(db: db, mediaStore: media).importFile(
              tmp, asNew: RestoreAsNew(ledgerUuid: uuid, name: entry.name),
            );
            if (result.recordCount != entry.records || result.damagedImages > 0 ||
                result.imageCount < entry.images - entry.missing) {
              throw LedgerBackupFormatException('「${entry.name}」的记录或图片不完整，请重新导出');
            }
            bills += result.billCount;
          } finally {
            if (await tmp.exists()) await tmp.delete();
          }
        },
      );
      return (bills: bills, imported: imported);
    } finally {
      await input.close();
    }
  }
}
