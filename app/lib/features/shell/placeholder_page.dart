import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/icons/category_icon.dart';
import '../../core/theme/app_colors.dart';
import '../../core/theme/app_themes.dart';
import '../../core/theme/theme_controller.dart';

/// 占位页：用于确认主题、图标与数据初始化可用，
/// 后续替换为正式页面。
class PlaceholderPage extends ConsumerWidget {
  const PlaceholderPage({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final colors = context.colors;
    final themeState = ref.watch(themeControllerProvider);
    final controller = ref.read(themeControllerProvider.notifier);

    return Scaffold(
      appBar: AppBar(
        backgroundColor: colors.bg,
        title: Text('橙团记账', style: TextStyle(color: colors.text)),
      ),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          Text('本地账本已就绪', style: TextStyle(color: colors.text, fontSize: 18)),
          const SizedBox(height: 12),
          Wrap(
            spacing: 10,
            children: const [
              CategoryIcon(iconRef: 'meal', size: 44),
              CategoryIcon(iconRef: 'milk-tea', size: 44),
              CategoryIcon(iconRef: 'refund', size: 44),
              CategoryIcon(iconRef: 'red-packet', size: 44),
            ],
          ),
          const SizedBox(height: 16),
          Text('切换主题（验证图标随主题变色）',
              style: TextStyle(color: colors.text2, fontSize: 13)),
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              for (final spec in appThemes)
                ChoiceChip(
                  label: Text(spec.name),
                  selected: themeState.themeId == spec.id,
                  onSelected: (_) => controller.setTheme(spec.id),
                ),
            ],
          ),
        ],
      ),
    );
  }
}
