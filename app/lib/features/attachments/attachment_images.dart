import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/services/image_picker_service.dart';
import '../../core/theme/app_colors.dart';
import '../../core/theme/app_tints.dart';
import '../../core/widgets/candy_widgets.dart';
import '../../data/database/app_database.dart';
import '../../data/database/tables.dart';
import '../../data/media/media_store.dart';
import '../../data/providers.dart';
import '../../data/repositories/attachment_repository.dart';
import '../add_bill/widgets/image_order_grid.dart';
import '../image_viewer/fullscreen_image_viewer.dart';

/// 物品 / 存钱目标编辑时的图片附件编辑器（选图、删除、拖动排序）。
class PendingImagesEditor extends ConsumerStatefulWidget {
  const PendingImagesEditor({
    super.key,
    required this.images,
    required this.onChanged,
    this.maxImages = 10,
    this.title = '图片附件',
    this.keyPrefix = 'pending-img',
    this.fixedTileWidth,
  });

  final List<DraftImage> images;
  final ValueChanged<List<DraftImage>> onChanged;
  final int maxImages;
  final String title;
  final String keyPrefix;
  final double? fixedTileWidth;

  @override
  ConsumerState<PendingImagesEditor> createState() => _PendingImagesEditorState();
}

class _PendingImagesEditorState extends ConsumerState<PendingImagesEditor> {
  Future<void> _add() async {
    final remaining = widget.maxImages - widget.images.length;
    if (remaining <= 0) {
      showAppSnack(context, '最多添加 ${widget.maxImages} 张图片');
      return;
    }
    try {
      final files = await ref
          .read(imagePickerServiceProvider)
          .pickMultiple(limit: remaining);
      if (!mounted || files.isEmpty) return;
      widget.onChanged([
        ...widget.images,
        ...files.take(remaining).map((f) => DraftImage.picked(f.path)),
      ]);
    } catch (e) {
      if (mounted) showAppSnack(context, '选择图片失败：$e');
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final mediaStore = ref.watch(mediaStoreProvider);
    return Container(
      padding: const EdgeInsets.fromLTRB(12, 10, 12, 12),
      decoration: BoxDecoration(
        color: c.surface,
        borderRadius: BorderRadius.circular(18),
        border: Border.all(color: c.border),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Icon(Icons.photo_library_outlined, size: 16, color: c.pInk),
              const SizedBox(width: 5),
              Expanded(
                child: Text(
                  '${widget.title} · ${widget.images.length} 张',
                  style: TextStyle(fontSize: 12, fontWeight: FontWeight.w800, color: c.text),
                ),
              ),
              Text(
                widget.images.isEmpty ? '点＋添加' : '长按拖动排序',
                style: TextStyle(fontSize: 9.5, fontWeight: FontWeight.w600, color: c.text2),
              ),
            ],
          ),
          const SizedBox(height: 8),
          ImageReorderGrid(
            key: ValueKey('${widget.keyPrefix}-grid'),
            images: widget.images,
            mediaStore: mediaStore,
            maxImages: widget.maxImages,
            fixedTileWidth: widget.fixedTileWidth,
            onReorder: (oldIndex, targetIndex) {
              final next = List<DraftImage>.of(widget.images);
              if (oldIndex < 0 || oldIndex >= next.length) return;
              final item = next.removeAt(oldIndex);
              next.insert(targetIndex.clamp(0, next.length), item);
              widget.onChanged(next);
            },
            onRemove: (i) {
              final next = List<DraftImage>.of(widget.images)..removeAt(i);
              widget.onChanged(next);
            },
            onAdd: _add,
          ),
          if (widget.images.isEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Text(
                '可以添加商品截图、实物照片等，最多 ${widget.maxImages} 张；保存后会一起同步。',
                style: TextStyle(fontSize: 9.5, fontWeight: FontWeight.w600, color: c.text2, height: 1.4),
              ),
            ),
        ],
      ),
    );
  }
}

/// 只读图片缩略图条：物品详情、存钱目标卡片展示，点开看大图。
class AttachmentImageStrip extends ConsumerWidget {
  const AttachmentImageStrip({
    super.key,
    required this.attachments,
    this.height = 64,
    this.thumbWidth = 80,
    this.emptyText = '',
  });

  final List<Attachment> attachments;
  final double height;
  final double thumbWidth;
  final String emptyText;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final c = context.colors;
    final mediaStore = ref.watch(mediaStoreProvider);
    if (attachments.isEmpty) {
      if (emptyText.isEmpty) return const SizedBox.shrink();
      return Text(
        emptyText,
        style: TextStyle(fontSize: 10.5, fontWeight: FontWeight.w600, color: c.text2),
      );
    }
    return SizedBox(
      height: height,
      child: ListView.separated(
        scrollDirection: Axis.horizontal,
        itemCount: attachments.length,
        separatorBuilder: (_, _) => const SizedBox(width: 7),
        itemBuilder: (context, i) {
          final a = attachments[i];
          return GestureDetector(
            key: ValueKey('attachment-thumb-$i'),
            behavior: HitTestBehavior.opaque,
            onTap: () => openImageViewer(
              context,
              attachments: attachments,
              mediaStore: mediaStore,
              initialIndex: i,
            ),
            child: ThumbImage(
              file: mediaStore.thumbFile(a.thumbPath),
              seed: a.sha256,
              width: thumbWidth,
              height: height,
              radius: 10,
            ),
          );
        },
      ),
    );
  }
}

/// 把草稿里新选的图片先存进本机图库；已有的附件跳过。
/// 单独拆出来是为了让调用方能在事务外先写文件，再在一个事务里写记录和附件关联。
Future<List<NewAttachment>> importDraftImages({
  required MediaStore mediaStore,
  required List<DraftImage> drafts,
  String kind = 'item',
}) async {
  final newItems = <NewAttachment>[];
  for (final d in drafts) {
    if (d.isExisting) continue;
    final stored = await mediaStore.importFile(File(d.pickedPath!), kind: kind);
    newItems.add(NewAttachment(
      sha256: stored.sha256,
      originalPath: stored.originalPath,
      thumbPath: stored.thumbPath,
      width: stored.width,
      height: stored.height,
      kind: kind,
    ));
  }
  return newItems;
}

/// 把编辑好的图片草稿同步到附件表：删掉被移除的、导入新选的、按当前顺序重排。
/// 供物品与存钱目标保存时共用。
/// [imported]：新图片已经先存进图库时传进来，事务里就不再读文件。
Future<void> syncDraftAttachments({
  required AttachmentRepository repo,
  required MediaStore mediaStore,
  required AttachmentOwnerType ownerType,
  required int ownerId,
  required List<Attachment> originals,
  required List<DraftImage> drafts,
  String kind = 'item',
  List<NewAttachment>? imported,
}) async {
  await repo.checkEditSource(ownerType, ownerId, originals);
  final keepIds = <int>{
    for (final d in drafts)
      if (d.isExisting) d.existing!.id,
  };
  for (final old in originals) {
    if (!keepIds.contains(old.id)) {
      await repo.removeAttachment(old.id);
    }
  }
  final newItems = imported ??
      await importDraftImages(mediaStore: mediaStore, drafts: drafts, kind: kind);
  var newIds = const <int>[];
  if (newItems.isNotEmpty) {
    newIds = await repo.addAttachments(
      ownerType: ownerType,
      ownerId: ownerId,
      items: newItems,
    );
  }
  var nextNew = 0;
  final orderedIds = <int>[];
  for (final d in drafts) {
    if (d.isExisting) {
      orderedIds.add(d.existing!.id);
    } else {
      orderedIds.add(newIds[nextNew++]);
    }
  }
  final current = await repo.getAttachments(ownerType, ownerId);
  if (orderedIds.isNotEmpty && orderedIds.length == current.length) {
    await repo.reorderAttachments(
      ownerType: ownerType,
      ownerId: ownerId,
      orderedIds: orderedIds,
    );
  }
}
