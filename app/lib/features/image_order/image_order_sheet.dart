import 'dart:io';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/theme/app_colors.dart';
import '../../core/theme/app_tints.dart';
import '../../core/widgets/drag_effects.dart';
import '../../core/widgets/candy_widgets.dart';

/// 「调整顺序」面板里的一张图。[id] 由调用方决定（附件 id 或草稿下标）。
class OrderableImage {
  const OrderableImage({required this.id, required this.file, required this.seed});

  final Object id;
  final File? file;
  final String seed;
}

/// 弹出「调整图片顺序」面板，返回新的 id 顺序；用户取消或顺序没变返回 null。
///
/// 两种调整方式并存，保证任何手机上都能用：
/// - 按住右侧把手立即拖动（不需要长按等待，不会和页面滚动抢手势）；
/// - 每行的 ↑ ↓ 按钮，点一下移动一格。
Future<List<Object>?> showImageOrderSheet(
  BuildContext context, {
  required List<OrderableImage> images,
  String title = '调整图片顺序',
}) {
  return showCandySheet<List<Object>>(
    context,
    builder: (ctx) => _ImageOrderSheet(images: images, title: title),
  );
}

class _ImageOrderSheet extends StatefulWidget {
  const _ImageOrderSheet({required this.images, required this.title});

  final List<OrderableImage> images;
  final String title;

  @override
  State<_ImageOrderSheet> createState() => _ImageOrderSheetState();
}

class _ImageOrderSheetState extends State<_ImageOrderSheet> {
  late final List<OrderableImage> _items = [...widget.images];

  bool get _changed {
    for (var i = 0; i < _items.length; i++) {
      if (_items[i].id != widget.images[i].id) return true;
    }
    return false;
  }

  void _move(int from, int to) {
    if (to < 0 || to >= _items.length || from == to) return;
    HapticFeedback.selectionClick();
    setState(() => _items.insert(to, _items.removeAt(from)));
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final maxH = MediaQuery.of(context).size.height * 0.72;
    return ConstrainedBox(
      constraints: BoxConstraints(maxHeight: maxH),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // 说明文字单独一行可换行：大字号下挤在标题右边会被截成「或点 ↑ ↓ …」。
          Wrap(
            spacing: 8,
            runSpacing: 2,
            crossAxisAlignment: WrapCrossAlignment.end,
            children: [
              Text(widget.title,
                  style: TextStyle(fontSize: 15, fontWeight: FontWeight.w800, color: c.text)),
              Text(
                '按住右侧把手拖动，或点 ↑ ↓ 移动',
                style: TextStyle(fontSize: 10, fontWeight: FontWeight.w600, color: c.text2),
              ),
            ],
          ),
          const SizedBox(height: 10),
          Flexible(
            child: ReorderableListView.builder(
              shrinkWrap: true,
              buildDefaultDragHandles: false,
              itemCount: _items.length,
              // onReorderItem 的 newIndex 已按"先移除再插入"修正过。
              onReorderItem: _move,
              onReorderStart: (_) => HapticFeedback.selectionClick(),
              proxyDecorator: (child, index, animation) =>
                  animatedReorderProxy(context, child, index, animation, radius: 14),
              itemBuilder: (context, i) => _row(c, i),
            ),
          ),
          const SizedBox(height: 12),
          Row(
            children: [
              Expanded(
                child: OutlinedButton(
                  onPressed: () => Navigator.of(context).pop(),
                  child: const Text('取消'),
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: FilledButton(
                  key: const ValueKey('image-order-done'),
                  style: FilledButton.styleFrom(
                    backgroundColor: c.primary,
                    foregroundColor: c.onPrimary,
                  ),
                  onPressed: () => Navigator.of(context)
                      .pop(_changed ? [for (final it in _items) it.id] : null),
                  child: const Text('完成'),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _row(AppColors c, int i) {
    final it = _items[i];
    return Container(
      key: ValueKey(it.id),
      margin: const EdgeInsets.only(bottom: 6),
      padding: const EdgeInsets.all(6),
      decoration: BoxDecoration(
        color: c.surface2,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: c.border),
      ),
      child: Row(
        children: [
          ThumbImage(file: it.file, seed: it.seed, width: 56, height: 48, radius: 10),
          const SizedBox(width: 10),
          Text('第 ${i + 1} 张',
              style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w800, color: c.text)),
          if (i == 0) ...[
            const SizedBox(width: 6),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
              decoration: BoxDecoration(
                color: c.primary.withValues(alpha: 0.18),
                borderRadius: BorderRadius.circular(999),
              ),
              child: Text('封面',
                  style: TextStyle(fontSize: 9.5, fontWeight: FontWeight.w800, color: c.pInk)),
            ),
          ],
          const Spacer(),
          IconButton(
            key: ValueKey('order-up-$i'),
            tooltip: '上移',
            visualDensity: VisualDensity.compact,
            onPressed: i == 0 ? null : () => _move(i, i - 1),
            icon: const Icon(Icons.arrow_upward_rounded, size: 20),
          ),
          IconButton(
            key: ValueKey('order-down-$i'),
            tooltip: '下移',
            visualDensity: VisualDensity.compact,
            onPressed: i == _items.length - 1 ? null : () => _move(i, i + 1),
            icon: const Icon(Icons.arrow_downward_rounded, size: 20),
          ),
          ReorderableDragStartListener(
            index: i,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 10),
              child: Icon(Icons.drag_handle_rounded, color: c.text2, key: ValueKey('order-handle-$i')),
            ),
          ),
        ],
      ),
    );
  }
}
