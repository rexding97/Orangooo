import 'dart:io';

import 'package:flutter/foundation.dart' show immutable;
import 'package:path/path.dart' as p;

import '../../data/backup/ledger_backup.dart';
import '../../data/ledgers/ledger_contracts.dart';
import '../../data/ledgers/ledger_storage.dart';
import 'convert_contracts.dart';

/// 一份已经做好的自动备份。
@immutable
class AutoBackupFile {
  const AutoBackupFile({required this.file, required this.createdAt, required this.bytes});

  final File file;
  final DateTime createdAt;
  final int bytes;
}

/// 转化、并入前自动做的完整备份，放在这本账自己的私有目录里，只留最近几份。
abstract final class AutoBackup {
  static const int keep = 2;

  /// 只认自己起的名字，轮换时别的文件一律不碰。
  static final _own = RegExp(r'^auto-\d{13}\.zip(\.part)?$');

  static Directory directory(LedgerRuntime runtime) =>
      Directory(p.join(runtime.mediaStore.rootDir.path, autoBackupFolder));

  /// 失败时抛 [ConvertException]，不留半个文件。
  static Future<File> create(
    LedgerRuntime runtime, {
    void Function(int done, int total)? onProgress,
  }) async {
    final dir = directory(runtime);
    final stamp = DateTime.now().millisecondsSinceEpoch.toString().padLeft(13, '0');
    final target = File(p.join(dir.path, 'auto-$stamp.zip'));
    final part = File('${target.path}.part');
    try {
      await dir.create(recursive: true);
      await LedgerBackupService(
        db: runtime.db,
        mediaStore: runtime.mediaStore,
      ).exportTo(part, onProgress: onProgress);
      // 写完再读一遍开头的清单，读不出来就不算备份成功。
      final ledger = await (runtime.db.select(
        runtime.db.ledgers,
      )..limit(1)).getSingle();
      if (await LedgerBackupService.readLedgerName(part) != ledger.name.trim()) {
        throw const FormatException('备份读不出来');
      }
      await part.rename(target.path);
    } catch (_) {
      try {
        if (await part.exists()) await part.delete();
      } catch (_) {}
      throw const ConvertException('自动备份没有做成，可能是手机空间不够。还没有开始，账本没有变化。');
    }
    await _rotate(dir, target);
    return target;
  }

  /// 这本账现有的自动备份，新的在前；没做完的不算，读不了时当作没有。
  static Future<List<AutoBackupFile>> list(LedgerRuntime runtime) async {
    final found = <AutoBackupFile>[];
    try {
      final dir = directory(runtime);
      if (!await dir.exists()) return const [];
      await for (final e in dir.list(followLinks: false)) {
        final name = p.basename(e.path);
        if (e is! File || !_own.hasMatch(name) || !name.endsWith('.zip')) continue;
        found.add(
          AutoBackupFile(
            file: e,
            createdAt: DateTime.fromMillisecondsSinceEpoch(int.parse(name.substring(5, 18))),
            bytes: await e.length(),
          ),
        );
      }
    } on FileSystemException {
      // 可能正好在清理旧的。
    }
    return found..sort((a, b) => b.createdAt.compareTo(a.createdAt));
  }

  static Future<void> _rotate(Directory dir, File latest) async {
    try {
      final files = [
        await for (final e in dir.list(followLinks: false))
          if (e is File && _own.hasMatch(p.basename(e.path))) e,
      ]..sort((a, b) => p.basename(b.path).compareTo(p.basename(a.path)));
      var kept = 0;
      for (final f in files) {
        final finished = f.path.endsWith('.zip');
        if (finished && (p.equals(f.path, latest.path) || kept < keep)) {
          kept++;
          continue;
        }
        await f.delete();
      }
    } catch (_) {
      // 旧备份没清掉只是多占点空间，下次再清。
    }
  }
}
