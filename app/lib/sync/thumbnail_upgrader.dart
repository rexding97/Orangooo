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
    final regenerated = <String>{};
    for (final row in rows) {
      final sha = row.read<String>('sha256');
      final originalPath = row.read<String>('original_path');
      final thumbPath = row.read<String>('thumb_path');
      if (sha.isEmpty || originalPath.isEmpty || thumbPath.isEmpty) continue;
      final thumb = mediaStore.thumbFile(thumbPath);
      if (thumb.existsSync() && !await mediaStore.isThumbOutdated(thumb)) {
        continue;
      }
      // 坏掉的原图做不出缩略图，硬做会把服务器上好的那张盖掉。
      if (!await MediaStore.isIntact(mediaStore.originalFile(originalPath), sha)) continue;
      final ok = await mediaStore.regenerateThumbFromOriginal(
        originalPath,
        thumbPath,
      );
      if (ok) regenerated.add(sha);
    }

    final pending = <String>{
      ...await _readPending(engine),
      ...regenerated,
    };
    if (pending.isNotEmpty) {
      await engine.metaSet(pendingUploadKey, jsonEncode(pending.toList()));
    }
    await engine.metaSet(versionKey, '${MediaStore.thumbVersion}');
    if (regenerated.isNotEmpty) bumpMediaRevision();

    return ThumbnailUpgradeResult(
      regenerated: regenerated.length,
      pendingUpload: pending.length,
    );
  }

  Future<List<String>> _readPending(SyncEngine engine) async {
    final raw = await engine.metaGet(pendingUploadKey);
    if (raw == null || raw.isEmpty) return const [];
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! List) return const [];
      return [for (final item in decoded) item.toString()];
    } catch (_) {
      return const [];
    }
  }
}
