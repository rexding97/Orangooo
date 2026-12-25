import 'dart:async';

import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import 'data/cloud_backup/cloud_backup_controller.dart';
import 'ai/ai_reflection.dart';
import 'core/router/app_router.dart';
import 'core/theme/app_themes.dart';
import 'core/theme/theme_controller.dart';

class ChengtuanApp extends ConsumerStatefulWidget {
  const ChengtuanApp({super.key});

  @override
  ConsumerState<ChengtuanApp> createState() => _ChengtuanAppState();
}

class _ChengtuanAppState extends ConsumerState<ChengtuanApp>
    with WidgetsBindingObserver {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    WidgetsBinding.instance.addPostFrameCallback((_) => _reflectDaily());
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    super.didChangeAppLifecycleState(state);
    // 同步的前后台切换在 LedgerScope 里，那里管着所有账本。
    if (state == AppLifecycleState.resumed) {
      _restoreSystemBars();
      _reflectDaily();
    }
  }

  /// 关掉界面后引擎还在，重新打开的是新窗口，系统栏颜色要再设一次；
  /// 框架以为已经设过会跳过，所以先清掉它的记录。
  void _restoreSystemBars() {
    SystemChrome.handleAppLifecycleStateChanged(AppLifecycleState.detached);
    for (final view in RendererBinding.instance.renderViews) {
      view.markNeedsPaint();
    }
  }

  /// 每天第一次用 App 时在后台总结昨天对 AI 账单的修改；没有改动就不会请求 AI。
  void _reflectDaily() {
    if (!mounted) return;
    unawaited(ref.read(aiReflectionProvider.notifier).runDaily());
    // 顺便看看该不该备份到网盘。
    unawaited(ref.read(cloudBackupProvider.notifier).runIfDue());
  }

  @override
  Widget build(BuildContext context) {
    final router = ref.watch(appRouterProvider);
    final themeState = ref.watch(themeControllerProvider);
    final selected = themeSpecById(themeState.themeId);
    final darkSpec = appThemeSpecs[darkThemeId]!;

    return MaterialApp.router(
      title: '橙团记账',
      locale: const Locale('zh', 'CN'),
      supportedLocales: const [Locale('zh', 'CN')],
      localizationsDelegates: GlobalMaterialLocalizations.delegates,
      debugShowCheckedModeBanner: false,
      theme: buildAppTheme(selected),
      darkTheme: buildAppTheme(
        themeState.followSystem ? darkSpec : (selected.isDark ? selected : darkSpec),
      ),
      themeMode: themeState.followSystem
          ? ThemeMode.system
          : (selected.isDark ? ThemeMode.dark : ThemeMode.light),
      routerConfig: router,
      // 不少页面没有 AppBar，不明确设置的话系统栏图标颜色由窗口默认值决定，可能看不清。
      builder: (context, child) => AnnotatedRegion<SystemUiOverlayStyle>(
        value: Theme.of(context).brightness == Brightness.dark
            ? SystemUiOverlayStyle.light.copyWith(
                statusBarColor: Colors.transparent,
                systemNavigationBarColor: Colors.transparent,
              )
            : SystemUiOverlayStyle.dark.copyWith(
                statusBarColor: Colors.transparent,
                systemNavigationBarColor: Colors.transparent,
              ),
        child: child ?? const SizedBox.shrink(),
      ),
    );
  }
}
