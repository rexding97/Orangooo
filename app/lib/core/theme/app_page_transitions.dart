import 'package:material_ui/material_ui.dart';

/// 页面切换动画：新页面淡入并轻微上移，旧页面不动。
///
/// 系统默认的动画长 450ms，新旧两页同时位移、淡入淡出，每一帧都要把两整页重画一遍，
/// 返回时容易掉帧，中间还会露一下底色。这里只动最上面那一页，时间也缩短一半。
class AppPageTransitionsBuilder extends PageTransitionsBuilder {
  const AppPageTransitionsBuilder();

  static final _fade = CurveTween(curve: Curves.easeOut);
  static final _rise = Tween<Offset>(
    begin: const Offset(0, 0.04),
    end: Offset.zero,
  ).chain(CurveTween(curve: Curves.easeOutCubic));

  @override
  Duration get transitionDuration => const Duration(milliseconds: 220);

  @override
  Duration get reverseTransitionDuration => const Duration(milliseconds: 180);

  @override
  Widget buildTransitions<T>(
    PageRoute<T> route,
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
    Widget child,
  ) => FadeTransition(
    opacity: animation.drive(_fade),
    child: SlideTransition(position: animation.drive(_rise), child: child),
  );
}
