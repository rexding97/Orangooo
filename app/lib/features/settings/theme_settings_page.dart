import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';

import '../../ai/assistant_controller.dart';
import '../../core/icons/category_icon.dart';
import '../../core/router/app_router.dart';
import '../../core/services/app_info_service.dart';
import '../../core/services/screenshot_capture_service.dart';
import '../../core/theme/app_colors.dart';
import '../../core/theme/app_themes.dart';
import '../../core/theme/app_tints.dart';
import '../../core/theme/custom_theme.dart';
import '../../core/theme/home_layout.dart';
import '../../core/theme/theme_controller.dart';
import '../../core/widgets/candy_widgets.dart';
import '../../core/widgets/themed_svg.dart';

/// 设置 → 主题与外观：自带的和自己配的主题、跟随系统深色模式开关。
class ThemeSettingsPage extends ConsumerWidget {
  const ThemeSettingsPage({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final c = context.colors;
    final state = ref.watch(themeControllerProvider);
    final controller = ref.read(themeControllerProvider.notifier);
    final systemDark = MediaQuery.platformBrightnessOf(context) == Brightness.dark;
    final effectiveId = (state.followSystem && systemDark) ? darkThemeId : state.themeId;

    void choose(AppThemeSpec spec) {
      controller.setTheme(spec.id);
      if (state.followSystem && systemDark && spec.id != darkThemeId) {
        showAppSnack(context, '已选「${spec.name}」；系统现在是深色模式，关掉「跟随系统深色模式」或系统切回浅色后生效');
      }
    }

    Future<void> drop(CustomTheme theme) async {
      final wearing = state.themeId == theme.id;
      await controller.deleteMine(theme.id);
      if (!context.mounted) return;
      showAppSnack(
        context,
        '已删除「${theme.name}」',
        actionLabel: '撤销',
        onAction: () async {
          await controller.saveMine(theme);
          if (wearing) await controller.setTheme(theme.id);
        },
      );
    }

    void ask(String draft) {
      final chat = ref.read(assistantProvider.notifier);
      if (chat.inputDraft.trim().isEmpty) chat.inputDraft = draft;
      context.push(AppRoutes.assistant);
    }

    Future<void> changeIcon(LauncherIcon icon, LauncherIcon now) async {
      if (icon == now) return;
      final done = await ref.read(appInfoServiceProvider).setLauncherIcon(icon);
      ref.invalidate(launcherIconProvider);
      if (!context.mounted) return;
      showAppSnack(
        context,
        done == icon ? '换成「${icon.label}」了，桌面上过几秒会变；有的手机要到桌面重新摆一下图标' : '手机没有换成',
      );
    }

    Future<void> resetLook() async {
      final layout = ref.read(homeLayoutProvider);
      final capture = ref.read(screenshotCaptureServiceProvider);
      final bubble = await capture.getBubbleLook();
      Future<void> put(HomeLayout home, BubbleLook? look) async {
        await ref.read(homeLayoutProvider.notifier).setLayout(home);
        if (look != null) await capture.setBubbleLook(look);
        ref.invalidate(bubbleLookProvider);
      }

      // 拖到哪儿是用户自己摆的，留着。
      await put(const HomeLayout(), bubble == null ? null : BubbleLook(x: bubble.x, y: bubble.y));
      if (!context.mounted) return;
      showAppSnack(context, '已恢复原样', actionLabel: '撤销', onAction: () => put(layout, bubble));
    }

    // 两列手排：卡片高度随字号自适应，不用固定宽高比（大字号下会溢出）。
    Widget grid(List<AppThemeSpec> specs) => Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16),
      child: Column(
        children: [
          for (var i = 0; i < specs.length; i += 2) ...[
            if (i > 0) const SizedBox(height: 10),
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                for (var j = i; j < i + 2; j++) ...[
                  if (j > i) const SizedBox(width: 10),
                  Expanded(
                    child: j >= specs.length
                        ? const SizedBox.shrink()
                        : _ThemePreviewCard(
                            spec: specs[j],
                            selected: specs[j].id == effectiveId,
                            onTap: () => choose(specs[j]),
                            onDelete: switch (state.mine.where((t) => t.id == specs[j].id).firstOrNull) {
                              final mine? => () => drop(mine),
                              null => null,
                            },
                          ),
                  ),
                ],
              ],
            ),
          ],
        ],
      ),
    );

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
                      onTap: () {
                        if (context.canPop()) {
                          context.pop();
                        } else {
                          context.go(AppRoutes.settings);
                        }
                      },
                    ),
                    Expanded(
                      child: Center(
                        child: Text(
                          '主题与外观',
                          style: TextStyle(fontSize: 17, fontWeight: FontWeight.w800, color: c.text),
                        ),
                      ),
                    ),
                    CandyPillButton(
                      label: '完成',
                      height: 30,
                      onTap: () {
                        if (context.canPop()) {
                          context.pop();
                        } else {
                          context.go(AppRoutes.settings);
                        }
                      },
                    ),
                  ],
                ),
              ),
            ),
            Expanded(
              child: ListView(
                padding: const EdgeInsets.only(bottom: 18),
                children: [
                  Padding(
                    padding: const EdgeInsets.fromLTRB(18, 2, 18, 8),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          '选一套喜欢的颜色',
                          style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w800, color: c.text),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          '图标、卡片和按钮都会一起换装，点击即可预览',
                          style: TextStyle(fontSize: 10, fontWeight: FontWeight.w600, color: c.text2),
                        ),
                      ],
                    ),
                  ),
                  grid(appThemes),
                  Padding(
                    padding: const EdgeInsets.fromLTRB(18, 16, 18, 8),
                    child: Text(
                      '自己配的',
                      style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w800, color: c.text),
                    ),
                  ),
                  if (state.mine.isNotEmpty) ...[
                    grid([for (final t in state.mine) t.toSpec()]),
                    const SizedBox(height: 10),
                  ],
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 16),
                    child: _AskAssistant(
                      key: const ValueKey('theme-ask-assistant'),
                      title: '让助手配一套颜色',
                      hint: '说说想要的感觉，比如「海边的早晨」「再淡一点」，也能照着一张照片配',
                      onTap: () => ask('帮我配一套颜色：'),
                    ),
                  ),
                  Container(
                    margin: const EdgeInsets.fromLTRB(16, 11, 16, 0),
                    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                    decoration: BoxDecoration(
                      color: c.surface,
                      borderRadius: BorderRadius.circular(16),
                      border: Border.all(color: c.border),
                      boxShadow: c.shadow1,
                    ),
                    child: Row(
                      children: [
                        Container(
                          width: 34,
                          height: 34,
                          decoration: BoxDecoration(
                            color: c.surface2,
                            borderRadius: BorderRadius.circular(12),
                          ),
                          child: Icon(Icons.dark_mode_outlined, size: 18, color: c.text),
                        ),
                        const SizedBox(width: 9),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                '跟随系统深色模式',
                                style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w800, color: c.text),
                              ),
                              const SizedBox(height: 2),
                              Text(
                                '开启后，系统切到深色时自动使用「${themeSpecById(darkThemeId).name}」',
                                style: TextStyle(fontSize: 9.5, fontWeight: FontWeight.w600, color: c.text2),
                              ),
                            ],
                          ),
                        ),
                        CandySwitch(
                          value: state.followSystem,
                          label: '跟随系统深色模式',
                          onChanged: (v) => controller.setFollowSystem(v),
                        ),
                      ],
                    ),
                  ),
                  Container(
                    margin: const EdgeInsets.fromLTRB(16, 10, 16, 0),
                    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                    decoration: BoxDecoration(
                      color: c.surface,
                      borderRadius: BorderRadius.circular(16),
                      border: Border.all(color: c.border),
                      boxShadow: c.shadow1,
                    ),
                    child: Row(
                      children: [
                        Row(
                          mainAxisSize: MainAxisSize.min,
                          children: const [
                            CategoryIcon(iconRef: 'meal', size: 24),
                            CategoryIcon(iconRef: 'milk-tea', size: 24),
                            CategoryIcon(iconRef: 'coffee', size: 24),
                            CategoryIcon(iconRef: 'snack', size: 24),
                            CategoryIcon(iconRef: 'refund', size: 24),
                          ],
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                '图标也会跟着换装',
                                style: TextStyle(fontSize: 10, fontWeight: FontWeight.w800, color: c.text),
                              ),
                              const SizedBox(height: 1),
                              Text(
                                '圆底用糖果色，描边用主题描边色',
                                style: TextStyle(fontSize: 9.5, fontWeight: FontWeight.w600, color: c.text2),
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                  if (ref.watch(launcherIconProvider).value case final now?) ...[
                    Padding(
                      padding: const EdgeInsets.fromLTRB(18, 16, 18, 8),
                      child: Text(
                        '桌面图标',
                        style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w800, color: c.text),
                      ),
                    ),
                    Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 16),
                      child: Row(
                        children: [
                          for (final icon in LauncherIcon.values)
                            Expanded(
                              child: _LauncherIconCell(icon: icon, selected: icon == now, onTap: () => changeIcon(icon, now)),
                            ),
                        ],
                      ),
                    ),
                  ],
                  Padding(
                    padding: const EdgeInsets.fromLTRB(18, 16, 18, 8),
                    child: Text(
                      '界面',
                      style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w800, color: c.text),
                    ),
                  ),
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 16),
                    child: _AskAssistant(
                      key: const ValueKey('look-ask-assistant'),
                      title: '让助手改界面',
                      hint: '首页放什么、怎么排，悬浮团子多大、多透明，说一声就改；还能给分类画图标',
                      onTap: () => ask('首页'),
                    ),
                  ),
                  if (ref.watch(homeLayoutProvider) != const HomeLayout() || !(ref.watch(bubbleLookProvider).value?.plain ?? true))
                    Align(
                      alignment: Alignment.centerLeft,
                      child: Padding(
                        padding: const EdgeInsets.fromLTRB(16, 4, 16, 0),
                        child: TextButton.icon(
                          key: const ValueKey('look-reset'),
                          onPressed: resetLook,
                          icon: const Icon(Icons.restart_alt_rounded, size: 18),
                          label: const Text('首页和悬浮团子恢复原样'),
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _LauncherIconCell extends StatelessWidget {
  const _LauncherIconCell({required this.icon, required this.selected, required this.onTap});

  final LauncherIcon icon;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Semantics(
      button: true,
      selected: selected,
      label: '桌面图标：${icon.label}',
      excludeSemantics: true,
      child: InkWell(
        key: ValueKey('launcher-icon-${icon.id}'),
        borderRadius: BorderRadius.circular(16),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 6),
          child: Column(
            children: [
              Container(
                padding: const EdgeInsets.all(3),
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(19),
                  border: Border.all(color: selected ? c.primary : Colors.transparent, width: 2.5),
                ),
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(14),
                  child: Image.asset(icon.asset, width: 54, height: 54, cacheWidth: 192),
                ),
              ),
              const SizedBox(height: 4),
              Text(
                icon.label,
                style: TextStyle(fontSize: 11, fontWeight: FontWeight.w800, color: selected ? c.pInk : c.text2),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _ThemePreviewCard extends StatelessWidget {
  const _ThemePreviewCard({
    required this.spec,
    required this.selected,
    required this.onTap,
    this.onDelete,
  });

  final AppThemeSpec spec;
  final bool selected;
  final VoidCallback onTap;

  /// 自己配的才能删。
  final VoidCallback? onDelete;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final subtitle = spec.isDark
        ? '深色 · 夜间'
        : (spec.id == defaultThemeId ? '浅色 · 默认' : '浅色');
    return GestureDetector(
      key: ValueKey('theme-card-${spec.id}'),
      behavior: HitTestBehavior.opaque,
      onTap: onTap,
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 160),
        padding: const EdgeInsets.fromLTRB(7, 7, 7, 8),
        decoration: BoxDecoration(
          color: c.surface,
          borderRadius: BorderRadius.circular(16),
          border: Border.all(color: selected ? c.primary : c.border, width: selected ? 2 : 1),
          boxShadow: selected
              ? [
                  BoxShadow(color: c.primary.withValues(alpha: 0.95), spreadRadius: 1.5, blurRadius: 0),
                  ...c.shadow1,
                ]
              : c.shadow1,
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            SizedBox(
              height: 120,
              // 迷你主页是示意图，不跟随系统字号放大，否则会挤爆。
              child: MediaQuery.withNoTextScaling(child: _MiniHome(spec: spec)),
            ),
            const SizedBox(height: 6),
            Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        spec.name,
                        style: TextStyle(fontSize: 11, fontWeight: FontWeight.w800, color: c.text, height: 1.2),
                      ),
                      const SizedBox(height: 1),
                      Text(
                        subtitle,
                        style: TextStyle(fontSize: 9, fontWeight: FontWeight.w600, color: c.text2),
                      ),
                    ],
                  ),
                ),
                if (selected) ...[
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                    decoration: BoxDecoration(color: c.primary, borderRadius: BorderRadius.circular(999)),
                    child: Text(
                      '使用中',
                      style: TextStyle(fontSize: 7.5, fontWeight: FontWeight.w800, color: c.onPrimary, height: 1.2),
                    ),
                  ),
                  const SizedBox(width: 4),
                  Container(
                    width: 18,
                    height: 18,
                    decoration: BoxDecoration(color: c.primary, shape: BoxShape.circle),
                    child: Icon(Icons.check_rounded, size: 11, color: c.onPrimary),
                  ),
                ],
                if (onDelete != null)
                  Semantics(
                    button: true,
                    label: '删除「${spec.name}」',
                    child: GestureDetector(
                      key: ValueKey('theme-delete-${spec.id}'),
                      behavior: HitTestBehavior.opaque,
                      onTap: onDelete,
                      child: SizedBox(
                        width: 32,
                        height: 32,
                        child: Icon(Icons.delete_outline_rounded, size: 17, color: c.text2),
                      ),
                    ),
                  ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

/// 点一下带着开头的话去找助手。
class _AskAssistant extends StatelessWidget {
  const _AskAssistant({super.key, required this.title, required this.hint, required this.onTap});

  final String title;
  final String hint;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Semantics(
      button: true,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: onTap,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 12),
          decoration: BoxDecoration(
            color: c.pTint,
            borderRadius: BorderRadius.circular(16),
            border: Border.all(color: c.pLine),
          ),
          child: Row(
            children: [
              Icon(Icons.auto_awesome_rounded, size: 20, color: c.pInk),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(title, style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w800, color: c.text)),
                    const SizedBox(height: 2),
                    Text(hint, style: TextStyle(fontSize: 10.5, fontWeight: FontWeight.w600, color: c.text2)),
                  ],
                ),
              ),
              Icon(Icons.chevron_right_rounded, size: 18, color: c.text2),
            ],
          ),
        ),
      ),
    );
  }
}

/// 主题卡内的迷你主页：用该主题自己的色板绘制（不依赖当前全局主题）。
class _MiniHome extends StatelessWidget {
  const _MiniHome({required this.spec});

  final AppThemeSpec spec;

  @override
  Widget build(BuildContext context) {
    final m = spec.colors;
    return Theme(
      data: buildAppTheme(spec),
      child: Container(
      decoration: BoxDecoration(
        color: m.bg,
        borderRadius: BorderRadius.circular(11),
        border: Border.all(color: m.border),
      ),
      clipBehavior: Clip.antiAlias,
      padding: const EdgeInsets.fromLTRB(7, 6, 7, 6),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              const ThemedSvg('assets/brand/logo_chengtuan.svg', size: 12),
              const SizedBox(width: 3),
              Expanded(
                child: Text(
                  '橙团记账',
                  maxLines: 1,
                  overflow: TextOverflow.clip,
                  style: TextStyle(fontSize: 7.5, fontWeight: FontWeight.w800, color: m.text, height: 1.1),
                ),
              ),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 1),
                decoration: BoxDecoration(
                  color: m.surface,
                  borderRadius: BorderRadius.circular(999),
                  border: Border.all(color: m.pLine),
                ),
                child: Text(
                  '图记',
                  style: TextStyle(fontSize: 6, fontWeight: FontWeight.w800, color: m.pInk, height: 1.2),
                ),
              ),
            ],
          ),
          const SizedBox(height: 4),
          Container(
            padding: const EdgeInsets.fromLTRB(6, 4, 6, 4),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(7),
              border: Border.all(color: m.pLine),
              gradient: LinearGradient(
                begin: Alignment.topLeft,
                end: Alignment.bottomRight,
                colors: [m.pTint, m.pTint2],
              ),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text('12月支出', style: TextStyle(fontSize: 5.5, fontWeight: FontWeight.w700, color: m.text2, height: 1.1)),
                Text(
                  '¥2,380.50',
                  style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w800, color: m.text, height: 1.2),
                ),
                const SizedBox(height: 3),
                ClipRRect(
                  borderRadius: BorderRadius.circular(9),
                  child: LinearProgressIndicator(
                    value: 0.6,
                    minHeight: 3,
                    backgroundColor: m.surface.withValues(alpha: 0.78),
                    valueColor: AlwaysStoppedAnimation<Color>(m.primary),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 4),
          Container(
            padding: const EdgeInsets.fromLTRB(4, 3, 4, 3),
            decoration: BoxDecoration(
              color: m.surface,
              borderRadius: BorderRadius.circular(7),
              border: Border.all(color: m.border),
            ),
            child: Row(
              children: [
                const CategoryIcon(iconRef: 'milk-tea', size: 14),
                const SizedBox(width: 3),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      FractionallySizedBox(
                        widthFactor: 0.58,
                        child: Container(
                          height: 3,
                          decoration: BoxDecoration(
                            color: m.text.withValues(alpha: 0.75),
                            borderRadius: BorderRadius.circular(9),
                          ),
                        ),
                      ),
                      const SizedBox(height: 2),
                      FractionallySizedBox(
                        widthFactor: 0.38,
                        child: Container(
                          height: 2.5,
                          decoration: BoxDecoration(
                            color: m.text2.withValues(alpha: 0.55),
                            borderRadius: BorderRadius.circular(9),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
                Text('-¥13', style: TextStyle(fontSize: 7, fontWeight: FontWeight.w800, color: m.text)),
              ],
            ),
          ),
          const SizedBox(height: 4),
          Row(
            children: [
              Expanded(child: _thumbBlock(m.candy1)),
              const SizedBox(width: 3),
              Expanded(child: _thumbBlock(m.candy2)),
              const SizedBox(width: 3),
              Expanded(child: _thumbBlock(m.candy3)),
            ],
          ),
          const SizedBox(height: 4),
          Container(
            height: 8,
            decoration: BoxDecoration(
              color: m.surface,
              borderRadius: BorderRadius.circular(999),
              border: Border.all(color: m.border),
            ),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.spaceEvenly,
              children: [
                _dot(m.text2.withValues(alpha: 0.5)),
                Container(
                  width: 7,
                  height: 7,
                  decoration: BoxDecoration(color: m.primary, shape: BoxShape.circle),
                ),
                _dot(m.text2.withValues(alpha: 0.5)),
              ],
            ),
          ),
        ],
      ),
      ),
    );
  }

  Widget _thumbBlock(Color color) => Container(
        height: 12,
        decoration: BoxDecoration(color: color, borderRadius: BorderRadius.circular(4)),
      );

  Widget _dot(Color color) => Container(
        width: 3.5,
        height: 3.5,
        decoration: BoxDecoration(color: color, shape: BoxShape.circle),
      );
}
