import 'dart:io';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../../../core/theme/app_colors.dart';
import '../../../core/theme/app_tints.dart';
import '../../../core/widgets/candy_widgets.dart';
import '../../../core/widgets/drag_effects.dart';
import '../../../data/database/app_database.dart';
import '../../../data/media/media_store.dart';
import '../../image_order/image_order_sheet.dart';
import '../../image_viewer/fullscreen_image_viewer.dart';
import '../../time/photo_sticker.dart';

/// 记一笔 / 退款页里的一张待保存图片：可能来自刚选的本地文件，也可能是编辑时已有的附件。
class DraftImage {
  DraftImage.picked(String path)
      : pickedPath = path,
        existing = null;

  DraftImage.existing(Attachment attachment)
      : existing = attachment,
        pickedPath = null;

  final String? pickedPath;
  final Attachment? existing;

  bool get isExisting => existing != null;
}

/// 打开「调整顺序」面板排草稿图片；返回新顺序，取消或未变返回 null。
Future<List<DraftImage>?> showDraftOrderSheet(
  BuildContext context, {
  required List<DraftImage> images,
  required MediaStore mediaStore,
}) async {
  final ids = await showImageOrderSheet(
    context,
    images: [
      for (var i = 0; i < images.length; i++)
        OrderableImage(
          id: i,
          file: images[i].existing != null
              ? mediaStore.thumbFile(images[i].existing!.thumbPath)
              : File(images[i].pickedPath!),
          seed: images[i].existing?.sha256 ?? images[i].pickedPath!,
        ),
    ],
  );
  if (ids == null) return null;
  return [for (final id in ids) images[id as int]];
}

/// 网格标题行里的「调整顺序」入口（2 张及以上才显示）。
class OrderLink extends StatelessWidget {
  const OrderLink({super.key, required this.onTap});

  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return GestureDetector(
      key: const ValueKey('open-image-order'),
      behavior: HitTestBehavior.opaque,
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.only(right: 12),
        child: Text(
          '⇅ 调整顺序',
          style: TextStyle(fontSize: 10.5, fontWeight: FontWeight.w800, color: c.pInk),
        ),
      ),
    );
  }
}

/// 可长按拖动排序的图片网格（每行 5 张），带序号、拖动手柄与删除按钮；点一下看大图。
class ImageReorderGrid extends StatefulWidget {
  const ImageReorderGrid({
    super.key,
    required this.images,
    required this.mediaStore,
    required this.onReorder,
    required this.onRemove,
    required this.onAdd,
    this.maxImages = 30,
    this.columns = 5,
    this.fixedTileWidth,
    this.onOpen,
    this.stickerOf,
    this.busyOf,
  });

  /// 点一张图做什么；不给就看大图。
  final void Function(int index)? onOpen;

  /// 这张图要显示成的贴纸；返回 null 就显示照片。
  final File? Function(DraftImage image)? stickerOf;

  /// 这张图还在识别，转个圈。
  final bool Function(DraftImage image)? busyOf;

  final List<DraftImage> images;
  final MediaStore mediaStore;
  final void Function(int oldIndex, int targetIndex) onReorder;
  final void Function(int index) onRemove;
  final VoidCallback onAdd;
  final int maxImages;
  final int columns;

  /// 非空时直接用固定列宽（不依赖 LayoutBuilder，可在 AlertDialog 等需要固有尺寸的地方使用）。
  final double? fixedTileWidth;

  @override
  State<ImageReorderGrid> createState() => _ImageReorderGridState();
}

class _ImageReorderGridState extends State<ImageReorderGrid> {
  int? _draggingIndex;

  Widget _buildGrid(double tileW) {
    final images = widget.images;
    const gap = 7.0;
    final tileH = tileW * 0.86;
    return Wrap(
      spacing: gap,
      runSpacing: gap,
      children: [
        for (var i = 0; i < images.length; i++)
          SizedBox(
            width: tileW,
            height: tileH,
            child: _DraggableTile(
              key: ValueKey(
                'img-tile-$i-${images[i].existing?.id ?? images[i].pickedPath}',
              ),
              index: i,
              image: images[i],
              mediaStore: widget.mediaStore,
              size: Size(tileW, tileH),
              anyOtherDragging: _draggingIndex != null && _draggingIndex != i,
              onDragStarted: () => HapticFeedback.selectionClick(),
              onDragStateChanged: (dragging) {
                if (mounted) {
                  setState(() => _draggingIndex = dragging ? i : null);
                }
              },
              onReorder: widget.onReorder,
              onRemove: () => widget.onRemove(i),
              sticker: widget.stickerOf?.call(images[i]),
              busy: widget.busyOf?.call(images[i]) ?? false,
              onView: widget.onOpen != null ? () => widget.onOpen!(i) : () => openViewerImages(
                context,
                images: [
                  for (final d in images)
                    d.isExisting
                        ? ViewerImage.attachment(d.existing!)
                        : ViewerImage.file(d.pickedPath!),
                ],
                mediaStore: widget.mediaStore,
                initialIndex: i,
              ),
            ),
          ),
        if (images.length < widget.maxImages)
          SizedBox(
            width: tileW,
            height: tileH,
            child: _AddTile(
              size: Size(tileW, tileH),
              onTap: widget.onAdd,
              anyDragging: _draggingIndex != null,
              onDropToEnd: images.isEmpty
                  ? null
                  : (oldIndex) => widget.onReorder(oldIndex, images.length),
            ),
          ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final fixed = widget.fixedTileWidth;
    if (fixed != null) return _buildGrid(fixed);
    final columns = widget.columns;
    return LayoutBuilder(
      builder: (context, constraints) {
        const gap = 7.0;
        final tileW = (constraints.maxWidth - gap * (columns - 1)) / columns;
        return _buildGrid(tileW);
      },
    );
  }
}

class _TileVisual extends StatelessWidget {
  const _TileVisual({
    required this.index,
    required this.image,
    required this.mediaStore,
    this.showRemove = false,
    this.onRemove,
    this.onView,
    this.sticker,
    this.busy = false,
  });

  final File? sticker;
  final bool busy;

  final int index;
  final DraftImage image;
  final MediaStore mediaStore;
  final bool showRemove;
  final VoidCallback? onRemove;
  final VoidCallback? onView;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final existing = image.existing;
    final file = existing != null
        ? mediaStore.thumbFile(existing.thumbPath)
        : File(image.pickedPath!);
    final seed = existing?.sha256 ?? image.pickedPath!;
    final sticker = this.sticker;
    return Stack(
      clipBehavior: Clip.none,
      children: [
        Positioned.fill(
          child: GestureDetector(
            key: const ValueKey('img-tile-view'),
            onTap: onView,
            child: sticker == null
                ? ThumbImage(
                    file: file,
                    seed: seed,
                    radius: 10,
                    iconSize: 18,
                  )
                : Container(
                    padding: const EdgeInsets.all(5),
                    decoration: BoxDecoration(
                      color: c.surface,
                      borderRadius: BorderRadius.circular(10),
                      border: Border.all(color: c.border),
                    ),
                    child: PhotoSticker(file: sticker),
                  ),
          ),
        ),
        if (busy)
          const Center(
            child: SizedBox(width: 22, height: 22, child: CircularProgressIndicator(strokeWidth: 2.5)),
          ),
        Positioned(
          left: 3,
          top: 3,
          child: Container(
            width: 16,
            height: 16,
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: c.glass,
              shape: BoxShape.circle,
              border: Border.all(color: c.border.withValues(alpha: 0.7)),
            ),
            child: Text(
              '${index + 1}',
              style: TextStyle(
                fontSize: 8.5,
                fontWeight: FontWeight.w800,
                color: c.text,
                height: 1,
              ),
            ),
          ),
        ),
        Positioned(
          right: 3,
          bottom: 3,
          child: Container(
            width: 17,
            height: 17,
            decoration: BoxDecoration(
              color: c.surface,
              shape: BoxShape.circle,
              border: Border.all(color: c.border),
              boxShadow: [
                BoxShadow(
                  color: c.text.withValues(alpha: 0.18),
                  blurRadius: 4,
                  offset: const Offset(0, 2),
                ),
              ],
            ),
            child: Icon(Icons.drag_indicator_rounded, size: 11, color: c.text2),
          ),
        ),
        if (showRemove)
          Positioned(
            // 视觉上仍是 18dp 的小圆钮，但点击区域放大到 30dp，减少点不中 / 误拖。
            right: -10,
            top: -10,
            child: GestureDetector(
              key: const ValueKey('img-tile-remove'),
              behavior: HitTestBehavior.opaque,
              onTap: onRemove,
              child: Padding(
                padding: const EdgeInsets.all(6),
                child: Container(
                width: 18,
                height: 18,
                decoration: BoxDecoration(
                  color: c.surface,
                  shape: BoxShape.circle,
                  border: Border.all(color: c.border),
                  boxShadow: [
                    BoxShadow(
                      color: c.text.withValues(alpha: 0.16),
                      blurRadius: 4,
                      offset: const Offset(0, 1),
                    ),
                  ],
                ),
                child: Icon(Icons.close_rounded, size: 12, color: c.text),
                ),
              ),
            ),
          ),
      ],
    );
  }
}

class _DraggableTile extends StatelessWidget {
  const _DraggableTile({
    super.key,
    required this.index,
    required this.image,
    required this.mediaStore,
    required this.size,
    required this.anyOtherDragging,
    required this.onDragStarted,
    required this.onDragStateChanged,
    required this.onReorder,
    required this.onRemove,
    required this.onView,
    required this.sticker,
    required this.busy,
  });

  final File? sticker;
  final bool busy;

  final int index;
  final DraftImage image;
  final MediaStore mediaStore;
  final Size size;
  final bool anyOtherDragging;
  final VoidCallback onDragStarted;
  final ValueChanged<bool> onDragStateChanged;
  final void Function(int oldIndex, int targetIndex) onReorder;
  final VoidCallback onRemove;
  final VoidCallback onView;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return DragTarget<int>(
      onWillAcceptWithDetails: (details) => details.data != index,
      onAcceptWithDetails: (details) => onReorder(details.data, index),
      builder: (context, candidates, rejected) {
        final hovering = candidates.isNotEmpty;
        final rejectedActive = rejected.isNotEmpty && !hovering;
        final tile = _TileVisual(
          index: index,
          image: image,
          mediaStore: mediaStore,
          showRemove: true,
          onRemove: onRemove,
          onView: onView,
          sticker: sticker,
          busy: busy,
        );
        return LongPressDraggable<int>(
          data: index,
          delay: const Duration(milliseconds: 220),
          onDragStarted: () {
            onDragStarted();
            onDragStateChanged(true);
          },
          onDragEnd: (_) => onDragStateChanged(false),
          feedback: Material(
            color: Colors.transparent,
            child: DragLiftFeedback(
              radius: 12,
              scale: 1.08,
              child: SizedBox(
                width: size.width,
                height: size.height,
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    borderRadius: BorderRadius.circular(12),
                    border: Border.all(color: c.primary, width: 2),
                  ),
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(10),
                    child: tile,
                  ),
                ),
              ),
            ),
          ),
          childWhenDragging: Opacity(opacity: 0.28, child: tile),
          child: DragTargetShell(
            hovering: hovering,
            rejected: rejectedActive,
            anyDragging: anyOtherDragging,
            radius: 12,
            padding: const EdgeInsets.all(1.5),
            hoverScale: 1.05,
            child: tile,
          ),
        );
      },
    );
  }
}

class _AddTile extends StatelessWidget {
  const _AddTile({
    required this.size,
    required this.onTap,
    this.onDropToEnd,
    this.anyDragging = false,
  });

  final Size size;
  final VoidCallback onTap;
  final void Function(int oldIndex)? onDropToEnd;
  final bool anyDragging;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final child = Material(
      color: c.surface,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(10),
        side: BorderSide(color: c.border, width: 1.5),
      ),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: SizedBox(
          width: size.width,
          height: size.height,
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(Icons.add_rounded, size: 20, color: c.text2),
              const SizedBox(height: 2),
              Text(
                '添加图片',
                style: TextStyle(
                  fontSize: 9,
                  fontWeight: FontWeight.w700,
                  color: c.text2,
                ),
              ),
            ],
          ),
        ),
      ),
    );
    if (onDropToEnd == null) return child;
    return DragTarget<int>(
      onWillAcceptWithDetails: (_) => true,
      onAcceptWithDetails: (details) => onDropToEnd!(details.data),
      builder: (context, candidates, _) {
        final hovering = candidates.isNotEmpty;
        return DragTargetShell(
          hovering: hovering,
          anyDragging: anyDragging,
          radius: 12,
          hoverScale: 1.04,
          child: Opacity(opacity: anyDragging && !hovering ? 0.7 : 1, child: child),
        );
      },
    );
  }
}
