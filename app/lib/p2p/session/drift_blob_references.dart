import 'package:path/path.dart' as p;

import '../../data/database/app_database.dart';
import 'blob_store.dart';

final RegExp _iconRef = RegExp(r'^media/icons/([0-9a-f]{64})\.png$');

/// 从账本库里列出没删除的附件和自定义图标，给 [FileBlobStore] 用。
Future<BlobReferences> loadBlobReferences(AppDatabase db) async {
  final attachments = await db
      .customSelect('SELECT DISTINCT sha256, original_path FROM attachments '
          'WHERE deleted_at IS NULL')
      .get();
  final icons = await db
      .customSelect("SELECT DISTINCT icon_ref FROM categories "
          "WHERE deleted_at IS NULL AND icon_type = 'custom'")
      .get();
  return BlobReferences(
    attachments: {
      for (final row in attachments)
        if (isSha256Hex(row.data['sha256']))
          row.data['sha256'] as String: p.extension(row.data['original_path'] as String? ?? ''),
    },
    icons: {
      for (final row in icons) ?_iconRef.firstMatch(row.data['icon_ref'] as String? ?? '')?.group(1),
    },
  );
}
