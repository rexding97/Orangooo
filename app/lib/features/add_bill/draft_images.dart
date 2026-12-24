import 'dart:io';

import 'package:path/path.dart' as p;

import '../../data/database/app_database.dart';
import '../../data/database/tables.dart';
import '../../data/media/media_store.dart';
import '../../data/repositories/attachment_repository.dart';
import 'widgets/image_order_grid.dart';

/// 把刚选的图片存进本机图库；已有的附件跳过。
Future<List<NewAttachment>> importPickedImages(
  MediaStore mediaStore,
  Iterable<DraftImage> drafts, {
  required String kind,
}) async {
  final items = <NewAttachment>[];
  for (final d in drafts) {
    if (d.isExisting) continue;
    final path = d.pickedPath!;
    final bytes = await File(path).readAsBytes();
    var ext = p.extension(path).toLowerCase();
    if (ext.isEmpty || ext.length > 5) ext = '.jpg';
    final stored = await mediaStore.importBytes(bytes, extension: ext, kind: kind);
    items.add(
      NewAttachment(
        sha256: stored.sha256,
        originalPath: stored.originalPath,
        thumbPath: stored.thumbPath,
        width: stored.width,
        height: stored.height,
        kind: kind,
      ),
    );
  }
  return items;
}

/// 编辑后保存图片：删掉去掉的、存入新加的，再按 [images] 的顺序排好。
Future<void> saveEditedImages({
  required AttachmentRepository attachments,
  required MediaStore mediaStore,
  required AttachmentOwnerType ownerType,
  required int ownerId,
  required List<Attachment> originals,
  required List<DraftImage> images,
  required String kind,
}) async {
  final keepIds = {for (final d in images) if (d.isExisting) d.existing!.id};
  for (final old in originals) {
    if (!keepIds.contains(old.id)) await attachments.removeAttachment(old.id);
  }
  final newItems = await importPickedImages(mediaStore, images, kind: kind);
  final newIds = newItems.isEmpty
      ? const <int>[]
      : await attachments.addAttachments(ownerType: ownerType, ownerId: ownerId, items: newItems);
  var next = 0;
  final orderedIds = [for (final d in images) d.isExisting ? d.existing!.id : newIds[next++]];
  final current = await attachments.getAttachments(ownerType, ownerId);
  if (orderedIds.isNotEmpty && orderedIds.length == current.length) {
    await attachments.reorderAttachments(
      ownerType: ownerType,
      ownerId: ownerId,
      orderedIds: orderedIds,
    );
  }
}
