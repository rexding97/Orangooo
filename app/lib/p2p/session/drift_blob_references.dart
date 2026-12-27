import 'package:drift/drift.dart' show Variable;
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


/// 打开单张图片时也必须核对有效引用，不可仅凭文件存在就发送。
Future<BlobReferences> lookupBlobReference(AppDatabase db, BlobKey key) async {
  if (!isSha256Hex(key.sha256)) return const BlobReferences();
  if (key.part == BlobPart.icon) {
    final row = await db.customSelect(
      "SELECT 1 FROM categories WHERE deleted_at IS NULL AND icon_type = 'custom' AND icon_ref = ? LIMIT 1",
      variables: [Variable.withString('media/icons/${key.sha256}.png')],
    ).getSingleOrNull();
    return BlobReferences(icons: {if (row != null) key.sha256});
  }
  final rows = await db.customSelect(
    'SELECT DISTINCT original_path FROM attachments WHERE deleted_at IS NULL AND sha256 = ?',
    variables: [Variable.withString(key.sha256)],
  ).get();
  return BlobReferences(attachments: {
    for (final row in rows) key.sha256: p.extension(row.data['original_path'] as String? ?? ''),
  });
}
