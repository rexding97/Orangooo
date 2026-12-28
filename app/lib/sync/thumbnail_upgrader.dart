import 'dart:convert';

import '../core/widgets/media_revision.dart';
import '../data/database/app_database.dart';
import '../data/media/media_store.dart';
import 'sync_engine.dart';

class ThumbnailUpgradeResult {
  const ThumbnailUpgradeResult({
    required this.regenerated,
    required this.pendingUpload,
  });

  final int regenerated;
  final int pendingUpload;

  bool get didWork => regenerated > 0;
}

/// 旧版（256px）缩略图一次性升级为 720px 顶部裁剪版。
///
/// - 有原图的附件：本地重新生成缩略图，并登记到 [pendingUploadKey]，等同步时
///   强制 PUT 覆盖服务端的旧缩略图；
/// - 没有原图的附件（对方手机传来的）：等对方上传后，同步时按"缩略图宽度不足
///   720px"自动重新下载；
/// - [versionKey] 记录已升级到哪一代，保证每台手机只重建一次。
class ThumbnailUpgrader {
  ThumbnailUpgrader({required this.db, required this.mediaStore});

  final AppDatabase db;
  final MediaStore mediaStore;

  static const String versionKey = 'thumb_version';
  static const String _rebuildingKey = 'thumb_rebuilding';
  static const String pendingUploadKey = 'thumb_upload_pending';

  Future<ThumbnailUpgradeResult> run() async {
    final engine = SyncEngine(db: db, mediaStore: mediaStore);
    final current = int.tryParse(await engine.metaGet(versionKey) ?? '') ?? 0;
    if (current >= MediaStore.thumbVersion) {
      return const ThumbnailUpgradeResult(regenerated: 0, pendingUpload: 0);
    }

    final rows = await db.customSelect(
      'SELECT DISTINCT sha256, original_path, thumb_path FROM attachments '
      'WHERE deleted_at IS NULL',
    ).get();
    // 文件替换和数据库提交不能共用事务。先记下待重建的图，中断后即使
    // 文件已经变成新规格，也会重新核对原图并补上上传任务。
    final interrupted = await _readSet(engine, _rebuildingKey);
    final planned = <String, ({String original, String thumb})>{};
    for (final row in rows) {
      final sha = row.read<String>('sha256');
      final originalPath = row.read<String>('original_path');
      final thumbPath = row.read<String>('thumb_path');
      if (sha.isEmpty || originalPath.isEmpty || thumbPath.isEmpty) continue;
      final thumb = mediaStore.thumbFile(thumbPath);
      if (!interrupted.contains(sha) && thumb.existsSync() && !await mediaStore.isThumbOutdated(thumb)) {
        continue;
      }
      planned[sha] = (original: originalPath, thumb: thumbPath);
    }
    if (planned.isNotEmpty) {
      await engine.metaSet(_rebuildingKey, jsonEncode(planned.keys.toList()));
    }
    final regenerated = <String>{};
    for (final MapEntry(key: sha, value: paths) in planned.entries) {
      if (!await MediaStore.isIntact(mediaStore.originalFile(paths.original), sha)) continue;
      if (await mediaStore.regenerateThumbFromOriginal(paths.original, paths.thumb)) {
        regenerated.add(sha);
      }
    }

    final count = await db.transaction(() async {
      final pending = (await pendingUploads(engine))..addAll(regenerated);
      if (pending.isNotEmpty) {
        await engine.metaSet(pendingUploadKey, jsonEncode(pending.toList()));
      }
      await engine.metaSet(versionKey, '${MediaStore.thumbVersion}');
      await engine.metaDelete(_rebuildingKey);
      return pending.length;
    });
    if (regenerated.isNotEmpty) bumpMediaRevision();

    return ThumbnailUpgradeResult(
      regenerated: regenerated.length,
      pendingUpload: count,
    );
  }

  static Future<Set<String>> pendingUploads(SyncEngine engine) => _readSet(engine, pendingUploadKey);

  static Future<Set<String>> _readSet(SyncEngine engine, String key) async {
    final raw = await engine.metaGet(key);
    if (raw == null || raw.isEmpty) return {};
    try {
      final decoded = jsonDecode(raw);
      if (decoded is List) return decoded.whereType<String>().toSet();
    } on FormatException {
      // 旧清单无法解析时从当前附件重新建立。
    }
    return {};
  }
}
