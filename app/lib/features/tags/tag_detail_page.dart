import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/router/app_router.dart';
import '../../core/theme/app_colors.dart';
import '../../core/theme/app_tints.dart';
import '../../core/utils/tag_style.dart';
import '../../core/widgets/candy_widgets.dart';
import '../../core/widgets/load_failure.dart';
import '../../data/database/app_database.dart';
import '../../data/providers.dart';
import '../bills/bill_collection_view.dart';

/// 标签详情：概览（支出/收入/结余，净额口径与主页一致）+ 该标签下的账单。
/// 一级标签会包含它下面所有二级标签的账单。
class TagDetailPage extends ConsumerWidget {
  const TagDetailPage({super.key, required this.tagId});

  final int tagId;

  void _back(BuildContext context) {
    if (context.canPop()) {
      context.pop();
    } else {
      context.go(AppRoutes.settingsTags);
    }
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final c = context.colors;
    final tagsAsync = ref.watch(tagsProvider);
    final tags = tagsAsync.value ?? const <Tag>[];
    Tag? tag;
    for (final t in tags) {
      if (t.id == tagId) {
        tag = t;
        break;
      }
    }
    if (tag == null || tagsAsync.hasError) {
      return Scaffold(
        backgroundColor: c.bg,
        body: SafeArea(
          child: Column(
            children: [
              SizedBox(
                height: 46,
                child: Row(
                  children: [
                    const SizedBox(width: 14),
                    CandyIconButton(
                      icon: Icons.chevron_left_rounded,
                      tooltip: '返回',
                      onTap: () => _back(context),
                    ),
                  ],
                ),
              ),
              Expanded(
                child: Center(
                  child: tagsAsync.hasError
                      ? LoadFailure(
                          message: '标签加载失败',
                          onRetry: () => ref.invalidate(tagsProvider),
                        )
                      : tagsAsync.value == null
                      // 直接打开详情时标签列表还在加载，先别误报「不存在」。
                      ? SizedBox(
                          width: 24,
                          height: 24,
                          child: CircularProgressIndicator(
                            strokeWidth: 2.5,
                            color: c.primary,
                          ),
                        )
                      : Text(
                          '标签不存在或已删除',
                          style: TextStyle(fontSize: 13, color: c.text2),
                        ),
                ),
              ),
            ],
          ),
        ),
      );
    }
    Tag? parent;
    if (tag.parentId != null) {
      for (final t in tags) {
        if (t.id == tag.parentId) {
          parent = t;
          break;
        }
      }
    }
    final children = parent == null
        ? tags.where((t) => t.parentId == tag!.id).toList()
        : const <Tag>[];
    final subtitle = parent == null
        ? '一级标签${children.isEmpty ? '' : ' · 包含 ${children.length} 个二级标签'}'
        : '二级标签 · 挂在「${parent.name}」下';

    return Scaffold(
      backgroundColor: c.bg,
      body: SafeArea(
        bottom: false,
        child: Column(
          children: [
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 14),
              child: SizedBox(
                height: 46,
                child: Row(
                  children: [
                    CandyIconButton(
                      icon: Icons.chevron_left_rounded,
                      tooltip: '返回',
                      onTap: () => _back(context),
                    ),
                    Expanded(
                      child: Center(
                        child: Text(
                          tagLabel(tag.name, parentName: parent?.name, emoji: tag.emoji),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 17,
                            fontWeight: FontWeight.w800,
                            color: c.text,
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(width: 36),
                  ],
                ),
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 0, 20, 4),
              child: Row(
                children: [
                  Icon(Icons.sell_outlined, size: 14, color: c.pInk),
                  const SizedBox(width: 5),
                  Expanded(
                    child: Text(
                      subtitle,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 10.5,
                        fontWeight: FontWeight.w600,
                        color: c.text2,
                      ),
                    ),
                  ),
                ],
              ),
            ),
            Expanded(
              child: BillCollectionView(tagId: tag.id, emptyText: '这个标签下还没有账单'),
            ),
          ],
        ),
      ),
    );
  }
}
