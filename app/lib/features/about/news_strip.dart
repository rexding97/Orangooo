import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/router/app_router.dart';
import '../../core/services/app_news.dart';
import '../../core/theme/app_colors.dart';
import '../../core/theme/app_tints.dart';

/// 首页顶上的一行：有新版本、刚更新完、有没看过的公告。一次只说一件，没有就不占地方。
class NewsStrip extends ConsumerWidget {
  const NewsStrip({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final news = ref.watch(appNewsProvider);
    return ListenableBuilder(
      listenable: news,
      builder: (context, _) {
        final update = news.toAnnounce;
        final updated = news.updatedTo;
        final notice = news.unread.firstOrNull;
        if (update != null) {
          return _Strip(
            icon: Icons.system_update_rounded,
            text: switch (news.step) {
              UpdateStep.downloading =>
                '正在下载 v${update.version}，${(news.progress * 100).floor()}%',
              UpdateStep.newAppInstalled => '新版 v${update.version} 已安装，点这里迁移账本',
              UpdateStep.ready || UpdateStep.waitingPermission =>
                news.isCrossPackage
                    ? 'v${update.version} 是独立新版，点这里安装'
                    : 'v${update.version} 下好了，点这里安装',
              _ => '有新版本 v${update.version}，看看改了什么',
            },
            onTap: () => context.push(AppRoutes.settingsUpdate),
            onClose:
                news.step == UpdateStep.downloading ||
                    news.step == UpdateStep.newAppInstalled
                ? null
                : news.skipNewer,
          );
        }
        if (updated != null) {
          return _Strip(
            icon: Icons.celebration_outlined,
            text: '已更新到 v$updated，看看多了什么',
            onTap: () => context.push(AppRoutes.settingsUpdate),
            onClose: news.markUpdateSeen,
          );
        }
        if (notice != null) {
          return _Strip(
            icon: Icons.campaign_outlined,
            text: notice.title,
            onTap: () => context.push(AppRoutes.settingsNotices),
            onClose: news.markNoticesRead,
          );
        }
        return const SizedBox.shrink();
      },
    );
  }
}

class _Strip extends StatelessWidget {
  const _Strip({required this.icon, required this.text, required this.onTap, required this.onClose})
    : super(key: const ValueKey('news-strip'));

  final IconData icon;
  final String text;
  final VoidCallback onTap;
  final VoidCallback? onClose;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
      child: Material(
        color: c.surface,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(16),
          side: BorderSide(color: c.primary, width: 1.5),
        ),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onTap,
          child: ConstrainedBox(
            constraints: const BoxConstraints(minHeight: 46),
            child: Row(
              children: [
                const SizedBox(width: 12),
                Icon(icon, size: 19, color: c.pInk),
                const SizedBox(width: 9),
                Expanded(
                  child: Padding(
                    padding: const EdgeInsets.symmetric(vertical: 8),
                    child: Text(
                      text,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w800, color: c.text),
                    ),
                  ),
                ),
                if (onClose != null)
                  IconButton(
                    key: const ValueKey('news-strip-close'),
                    tooltip: '不再提醒',
                    icon: Icon(Icons.close_rounded, size: 18, color: c.text2),
                    onPressed: onClose,
                  )
                else
                  const SizedBox(width: 12),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
