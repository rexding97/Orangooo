import 'dart:convert';
import 'dart:io';

import 'package:archive/archive_io.dart';
import 'package:crypto/crypto.dart';
import 'package:drift/drift.dart';
import 'package:path/path.dart' as p;

import '../../sync/sync_engine.dart';
import '../../sync/sync_models.dart';
import '../../sync/versions/record_schema.dart';
import '../database/app_database.dart';
import '../ledgers/ledger_contracts.dart';
import '../media/media_store.dart';

class LedgerBackupFormatException implements Exception {
  const LedgerBackupFormatException(this.message);
  final String message;
  @override
  String toString() => message;
}

class LedgerBackupExport {
  const LedgerBackupExport({
    required this.recordCount,
    required this.imageCount,
    required this.missingOriginals,
    required this.bytes,
  });

  final int recordCount;

  /// 备份了多少张图（账单图片和自定义图标）。
  final int imageCount;

  /// 其中多少张拿不到完好的原图，只有缩略图（图标则是没有）。
  final int missingOriginals;
  final int bytes;
}

class LedgerBackupImportResult {
  const LedgerBackupImportResult({
    required this.recordCount,
    required this.billCount,
    required this.imageCount,
    this.damagedImages = 0,
  });

  final int recordCount;
  final int billCount;
  final int imageCount;

  /// 备份里内容已损坏、没有恢复的图片。
  final int damagedImages;
}

typedef BackupProgress = void Function(int done, int total);

/// 恢复成一本新账本时，新账本的编号和名称。
///
/// 编号必须换新的：和原账本同号的话，会被当成同一本账，以后同步时会互相覆盖。
class RestoreAsNew {
  const RestoreAsNew({required this.ledgerUuid, required this.name});

  final String ledgerUuid;
  final String name;
}

/// 手机端整库备份：一个 zip，里面是 `backup.json`（全部业务记录）和图片文件。
///
/// 图片逐张读写，不管多少张都不会撑爆内存。恢复时先把整个备份检查、解开，
/// 再一次事务换掉账本数据，最后换图片目录；中途出错，原来的账本原样不动。
/// 恢复是覆盖式的，界面层要求先退出服务器同步，避免和服务器冲突。
class LedgerBackupService {
  LedgerBackupService({required this.db, required this.mediaStore});

  final AppDatabase db;
  final MediaStore mediaStore;

  /// 沿用改名前的标记，改了以前的备份文件会恢复不了。
  static const String format = 'tuantuan-ledger-backup';
  static const int version = 2;
  static const String _manifest = 'backup.json';
  static final RegExp _shaPattern = RegExp(r'^[0-9a-f]{64}$');

  SyncEngine get _engine => SyncEngine(db: db, mediaStore: mediaStore);

  // -------------------------------------------------------------------------
  // 导出
  // -------------------------------------------------------------------------

  /// 写到 [target]。手机上没有、或者已经损坏的原图用 [fetchOriginal] 临时取一份（取不到返回 null）。
  Future<LedgerBackupExport> exportTo(
    File target, {
    bool includeImages = true,
    Future<File?> Function(String sha256)? fetchOriginal,
    BackupProgress? onProgress,
  }) async {
    final (all: records, :images) = await read(includeImages: includeImages);
    final ledger = await (db.select(db.ledgers)
          ..where((l) => l.deletedAt.isNull())
          ..limit(1))
        .getSingleOrNull();

    final zip = ZipFileEncoder()..create(target.path);
    var missing = 0;
    try {
      zip.addArchiveFile(
        ArchiveFile.string(
          _manifest,
          jsonEncode({
            'format': format,
            'version': version,
            'exported_at': DateTime.now().toUtc().toIso8601String(),
            'ledger_name': ledger?.name ?? '',
            'include_images': includeImages,
            'records': [for (final r in records) r.toJson()],
          }),
        ),
      );
      for (final (i, image) in images.indexed) {
        onProgress?.call(i, images.length);
        if (image.thumb != null && await image.thumb!.exists()) {
          await zip.addFile(image.thumb!, 'thumbs/${image.sha}.jpg', ZipFileEncoder.store);
        }
        // 坏掉的当作本机没有：装进去的话，恢复时才发现用不了。
        final local = image.file;
        if (await MediaStore.hasDigest(local, image.sha)) {
          await zip.addFile(local, '${image.folder}/${image.sha}', ZipFileEncoder.store);
          continue;
        }
        final fetched = image.isIcon ? null : await fetchOriginal?.call(image.sha);
        try {
          if (fetched != null && await MediaStore.hasDigest(fetched, image.sha)) {
            await zip.addFile(fetched, '${image.folder}/${image.sha}', ZipFileEncoder.store);
          } else {
            missing++;
          }
        } finally {
          try {
            await fetched?.delete();
          } on FileSystemException {
            // 临时副本可能已被系统清理，不能让清理失败掩盖打包结果。
          }
        }
      }
      onProgress?.call(images.length, images.length);
      await zip.close();
    } catch (_) {
      try {
        await zip.close();
        await target.delete();
      } catch (_) {}
      rethrow;
    }
    return LedgerBackupExport(
      recordCount: records.length,
      imageCount: images.length,
      missingOriginals: missing,
      bytes: await target.length(),
    );
  }

  /// 要备份的记录和图片清单。两样在同一个事务里读：分两次读的话，中间删掉或新加的图
  /// 会让备份里的账单和图片对不上。读文件、传网络都放在事务外面。
  Future<({List<SyncRecord> all, List<BackupImage> images})> read({bool includeImages = true}) =>
      db.transaction(() async {
        final records = RecordSchema.dropDangling(await _engine.exportAllRecords());
        return (
          all: records,
          images: includeImages ? await _images({
            for (final r in records)
              if (r.table == 'attachments' || r.table == 'categories') (r.table, r.uuid),
          }) : <BackupImage>[],
        );
      });

  /// 这本账用到的全部图片（账单图片和自定义图标），同一张只列一次。
  Future<List<BackupImage>> images() => _images(null);

  // 导出时按已过滤的记录编号取图，再按内容去重。已删目标的图可能仍被别的账单使用。
  Future<List<BackupImage>> _images(Set<(String, String)>? included) async {
    final out = <String, BackupImage>{};
    final attachments =
        await (db.select(db.attachments)..where((a) => a.deletedAt.isNull())).get();
    for (final a in attachments) {
      if (included != null && !included.contains(('attachments', a.uuid))) continue;
      final sha = a.sha256.trim().toLowerCase();
      if (!_shaPattern.hasMatch(sha)) continue;
      out.putIfAbsent(
        sha,
        () => BackupImage(
          sha,
          'originals',
          mediaStore.originalFile(a.originalPath.trim()),
          thumb: mediaStore.thumbFile(a.thumbPath.trim()),
        ),
      );
    }
    final categories = await (db.select(db.categories)
          ..where((c) => c.deletedAt.isNull() & c.iconType.equals('custom')))
        .get();
    for (final c in categories) {
      if (included != null && !included.contains(('categories', c.uuid))) continue;
      final sha = p.basenameWithoutExtension(c.iconRef.trim()).toLowerCase();
      if (!_shaPattern.hasMatch(sha)) continue;
      final path = c.iconRef.contains('/') ? c.iconRef.trim() : 'media/icons/$sha.png';
      out.putIfAbsent('icon-$sha', () => BackupImage(sha, 'icons', mediaStore.iconFile(path)));
    }
    return out.values.toList();
  }

  // -------------------------------------------------------------------------
  // 恢复
  // -------------------------------------------------------------------------

  /// 恢复备份文件；也认得旧版的 `.json` 备份。
  ///
  /// 默认覆盖 [db] 里的账本；传了 [asNew] 就按新账本写入，此时 [db] 应是刚建好的空账本。
  Future<LedgerBackupImportResult> importFile(
    File file, {
    BackupProgress? onProgress,
    RestoreAsNew? asNew,
  }) async {
    // 直连账本没有别处可以找回，任何情况下都不能被覆盖。
    if (await _engine.metaGet(syncModeMetaKey) == LedgerMode.p2p.name) {
      throw const LedgerBackupFormatException('设备直连的账本不能被覆盖，请恢复为一本新账本');
    }
    final isZip = await _isZip(file);
    final staging = _Staging(Directory(p.join(mediaStore.rootDir.path, 'media-restoring')));
    try {
      await staging.reset();
      // 会失败的准备都要在换账本之前做完：换完才报错，用户会以为账本没变。
      await mediaStore.ensureDirectories();
      final records = isZip
          ? await _readZip(file, staging, onProgress)
          : await _readOldJson(await file.readAsString(), staging);
      // 先放图再换记录：中途被杀只会多出几张没用到的图，不会有账单指着不存在的图。
      await staging.mergeInto(Directory(p.join(mediaStore.rootDir.path, 'media')));
      mediaStore.forgetVerifiedThumbs();
      final billCount = await _replaceRecords(asNew == null ? records : _renumber(records, asNew));
      return LedgerBackupImportResult(
        billCount: billCount,
        recordCount: records.length,
        imageCount: staging.images.length,
        damagedImages: staging.damaged,
      );
    } finally {
      // 临时目录删不掉不要紧，下次恢复开头会再清；不能让它盖住原来的错误，或把恢复成功报成失败。
      try {
        await staging.discard();
      } catch (_) {}
    }
  }

  /// 备份里的账本名称，用来给新账本起默认名字。读不出来返回空串，真正恢复时再报错。
  static Future<String> readLedgerName(File file) async {
    try {
      final String raw;
      if (await _isZip(file)) {
        final input = InputFileStream(file.path);
        try {
          raw = utf8.decode(ZipDecoder().decodeStream(input).findFile(_manifest)!.readBytes()!);
        } finally {
          await input.close();
        }
      } else {
        raw = await file.readAsString();
      }
      return ((jsonDecode(raw) as Map)['ledger_name'] ?? '').toString().trim();
    } catch (_) {
      return '';
    }
  }

  static Future<bool> _isZip(File file) async {
    final head = await file.openRead(0, 2).expand((b) => b).toList();
    return head.length == 2 && head[0] == 0x50 && head[1] == 0x4b;
  }

  /// 换掉账本自己的编号和名称，其他记录的编号不变，以后并回原账本时还认得出重复的。
  static List<SyncRecord> _renumber(List<SyncRecord> records, RestoreAsNew asNew) {
    final old = records.where((r) => r.table == 'ledgers').firstOrNull?.uuid;
    if (old == null) throw const LedgerBackupFormatException('备份文件里没有账本记录');
    return [
      for (final r in records)
        SyncRecord(
          table: r.table,
          uuid: r.table == 'ledgers' && r.uuid == old ? asNew.ledgerUuid : r.uuid,
          rev: r.rev,
          updatedAt: r.updatedAt,
          deviceId: r.deviceId,
          data: {
            ...r.data,
            if (r.table == 'ledgers' && r.uuid == old) 'name': asNew.name,
            if (r.data['ledger_uuid'] == old) 'ledger_uuid': asNew.ledgerUuid,
          },
        ),
    ];
  }

  Future<List<SyncRecord>> _readZip(File file, _Staging staging, BackupProgress? onProgress) async {
    final input = InputFileStream(file.path);
    try {
      final Archive archive;
      try {
        archive = ZipDecoder().decodeStream(input);
      } catch (_) {
        throw const LedgerBackupFormatException('备份文件不完整或已损坏');
      }
      final manifest = archive.findFile(_manifest);
      if (manifest == null) throw const LedgerBackupFormatException('不是橙团记账的备份文件');
      final records = _parse(utf8.decode(manifest.readBytes()!), version).$2;
      final files = [for (final f in archive.files) if (f.isFile && f.name != _manifest) f];
      for (final (i, f) in files.indexed) {
        onProgress?.call(i, files.length);
        final parts = f.name.split('/');
        final sha = p.basenameWithoutExtension(parts.last);
        // 只认自己写的三种路径，别的一律不解压。
        if (parts.length != 2 || !_shaPattern.hasMatch(sha)) continue;
        Uint8List? bytes;
        try {
          bytes = f.readBytes();
        } catch (_) {}
        await staging.write(parts.first, sha, bytes);
        f.clear();
      }
      onProgress?.call(files.length, files.length);
      return records;
    } finally {
      await input.close();
    }
  }

  /// 旧版备份：图片用 base64 塞在同一个 JSON 里。
  Future<List<SyncRecord>> _readOldJson(String raw, _Staging staging) async {
    final (map, records) = _parse(raw, 1);
    final blobs = map['blobs'];
    if (blobs is Map) {
      for (final MapEntry(:key, :value) in blobs.entries) {
        final sha = '$key'.toLowerCase();
        if (!_shaPattern.hasMatch(sha) || value is! Map) continue;
        for (final (field, folder) in const [('original', 'originals'), ('thumb', 'thumbs'), ('icon', 'icons')]) {
          final text = value[field];
          if (text is! String || text.isEmpty) continue;
          Uint8List? bytes;
          try {
            bytes = base64Decode(text);
          } catch (_) {}
          await staging.write(folder, sha, bytes);
        }
      }
    }
    return records;
  }

  (Map<String, dynamic>, List<SyncRecord>) _parse(String raw, int wantVersion) {
    final Object? map;
    try {
      map = jsonDecode(raw);
    } on FormatException {
      throw const LedgerBackupFormatException('不是橙团记账的备份文件');
    }
    if (map is! Map<String, dynamic> || map['format'] != format) {
      throw const LedgerBackupFormatException('不是橙团记账的备份文件');
    }
    if (map['version'] != wantVersion) {
      throw const LedgerBackupFormatException('这份备份来自更新的版本，请先更新 App');
    }
    final allowed = SyncEngine.tableOrder.toSet();
    final records = <SyncRecord>[];
    for (final item in map['records'] is List ? map['records'] as List : const []) {
      if (item is! Map) continue;
      final r = SyncRecord.fromJson(Map<String, dynamic>.from(item));
      if (r.uuid.isNotEmpty && allowed.contains(r.table) && !r.isDeleted) records.add(r);
    }
    if (records.isEmpty) throw const LedgerBackupFormatException('备份文件里没有账本记录');
    // 旧版导出的备份里可能有指向已删除内容的记录，去掉它们，别让整份备份都恢复不了。
    return (map, RecordSchema.dropDangling(records));
  }

  /// 一次事务：要么全换成备份里的，要么保持原样。
  Future<int> _replaceRecords(List<SyncRecord> records) => db.transaction(() async {
    final engine = _engine;
    await engine.clearLocalBusinessData();
    for (final table in ['ai_rule_versions', 'ai_action_logs', 'ai_bill_drafts']) {
      await db.customStatement('DELETE FROM $table');
    }
    final deferred = await engine.applyRemoteRecords(records);
    if (deferred.isNotEmpty) {
      throw LedgerBackupFormatException('有 ${deferred.length} 条记录无法恢复，备份可能损坏；本机数据没有改动');
    }
    // 历史快照的笔数可能不同于网盘上最新的统计，按实际写入的有效账单计数。
    final count = db.bills.id.count();
    final row = await (db.selectOnly(db.bills)
          ..addColumns([count])
          ..where(db.bills.deletedAt.isNull()))
        .getSingle();
    return row.read(count)!;
  });
}

/// 备份里的一张图。
class BackupImage {
  BackupImage(this.sha, this.folder, this.file, {this.thumb});
  final String sha;

  /// 备份里放在哪个目录：originals / icons。
  final String folder;
  final File file;
  final File? thumb;
  bool get isIcon => folder == 'icons';
}

/// 恢复用的临时图片目录，全部就绪后再并进正式目录。
class _Staging {
  _Staging(this.dir);
  final Directory dir;
  final Set<String> images = {};
  int damaged = 0;

  Future<void> reset() async {
    await discard();
    await dir.create(recursive: true);
  }

  Future<void> discard() async {
    if (await dir.exists()) await dir.delete(recursive: true);
  }

  /// 原图和图标按内容命名，对不上就是坏了；坏的不写，缩略图还能看。
  Future<void> write(String folder, String sha, Uint8List? bytes) async {
    final path = switch (folder) {
      'originals' => 'originals/${sha.substring(0, 2)}/$sha.jpg',
      'thumbs' => 'thumbs/$sha.jpg',
      'icons' => 'icons/$sha.png',
      _ => null,
    };
    if (path == null) return;
    if (bytes == null || (folder != 'thumbs' && sha256.convert(bytes).toString() != sha)) {
      damaged++;
      return;
    }
    final file = File(p.join(dir.path, path));
    await file.parent.create(recursive: true);
    await file.writeAsBytes(bytes);
    images.add(sha);
  }

  /// 只添加和替换同名文件，不删原有的图：备份可能不带图片，或只带了一部分。
  Future<void> mergeInto(Directory target) async {
    await for (final entry in dir.list(recursive: true)) {
      if (entry is! File) continue;
      final to = File(p.join(target.path, p.relative(entry.path, from: dir.path)));
      await to.parent.create(recursive: true);
      await entry.rename(to.path);
    }
  }
}
