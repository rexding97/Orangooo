import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';

import '../../../core/router/app_router.dart';
import '../../../core/theme/app_colors.dart';
import '../../../core/theme/app_tints.dart';
import '../../../core/theme/home_layout.dart';
import '../../../core/utils/format.dart';
import '../../../core/widgets/themed_svg.dart';
import '../../../data/ledgers/ledger_contracts.dart';
import '../../../data/ledgers/ledger_providers.dart';
import '../../../sync/sync_backend.dart';
import '../../../sync/sync_providers.dart';
import '../../../sync/sync_service.dart';

/// 账单页左上角的标题块：同步状态融进团子 logo 和副标题里。
///
/// 同步中只让团子轻轻呼吸、右下角转同步标，不写字；点团子 logo 就是手动同步一次。
/// 同步好团子轻轻一顿、角标变绿勾，下面写「已同步」；失败摇头、红叹号，写「同步失败」。
/// 点副标题进同步设置，点标题或往下翻后点顶部仍回到最上面；仅本机点团子也回顶。
class HomeSyncHeader extends ConsumerStatefulWidget {
  const HomeSyncHeader({
    super.key,
    required this.now,
    required this.scrolledDown,
    required this.onScrollTop,
  });

  final DateTime now;
  final ValueListenable<bool> scrolledDown;
  final VoidCallback onScrollTop;

  @override
  ConsumerState<HomeSyncHeader> createState() => _HomeSyncHeaderState();
}

class _HomeSyncHeaderState extends ConsumerState<HomeSyncHeader>
    with TickerProviderStateMixin {
  late final AnimationController _loop = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1400),
  );
  late final AnimationController _once = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 460),
  );

  SyncPhase? _targetPhase;
  bool _targetReduce = false;
  SyncPhase? _appliedPhase;
  bool _appliedReduce = false;
  bool _shakeOnce = false;
  bool _motionQueued = false;

  @override
  void dispose() {
    _loop.dispose();
    _once.dispose();
    super.dispose();
  }

  void _wantMotion(SyncPhase phase, bool reduce) {
    _targetPhase = phase;
    _targetReduce = reduce;
    if (_motionQueued) return;
    _motionQueued = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _motionQueued = false;
      if (mounted) _syncMotion();
    });
  }

  void _syncMotion() {
    final phase = _targetPhase;
    final reduce = _targetReduce;
    final prev = _appliedPhase;
    if (phase == prev &&
        reduce == _appliedReduce &&
        (phase != SyncPhase.syncing || reduce || _loop.isAnimating)) {
      return;
    }
    final wasAnimating = _loop.isAnimating;
    _appliedPhase = phase;
    _appliedReduce = reduce;
    _shakeOnce = false;

    if (phase == SyncPhase.syncing && !reduce) {
      if (!wasAnimating) _loop.repeat();
    } else {
      _loop.value = 0;
    }

    if (!reduce && phase != prev) {
      final enteringTrouble = (phase == SyncPhase.error || phase == SyncPhase.unauthorized) &&
          (prev != SyncPhase.error && prev != SyncPhase.unauthorized);
      if (enteringTrouble) {
        _shakeOnce = true;
        _once.forward(from: 0);
      } else if (phase == SyncPhase.idle && prev == SyncPhase.syncing) {
        _once.forward(from: 0);
      }
    } else if (phase != prev) {
      _once.value = 0;
    }
  }

  @override
  Widget build(BuildContext context) {
    if (ref.watch(p2pLedgerServiceProvider) != null) {
      final backend = ref.watch(syncBackendProvider);
      return ListenableBuilder(
        listenable: backend,
        builder: (context, _) {
          final status = backend.status;
          final pending = status.pendingCount;
          return _buildContent(
            context,
            phase: status.phase,
            mode: backend.mode,
            pendingCount: pending,
            fullLabel:
                '设备直连：${syncPhaseLabel(status.phase)}${pending > 0 ? ' · 还有 $pending 条没同步' : ''}',
            route: AppRoutes.ledgerSyncMode,
            onSyncNow: () => backend.syncNow(),
          );
        },
      );
    }
    final service = ref.watch(syncServiceProvider);
    return ListenableBuilder(
      listenable: service,
      builder: (context, _) {
        final localOnly = !service.isServerLedger && !service.loggedIn;
        final phase = localOnly ? SyncPhase.off : _phaseOf(service.state);
        final pending = service.pendingCount;
        return _buildContent(
          context,
          phase: phase,
          mode: localOnly ? LedgerMode.local : LedgerMode.server,
          pendingCount: pending,
          fullLabel:
              '服务器同步：${service.stateLabel}${pending > 0 ? ' · 待推送 $pending 条' : ''}',
          route: AppRoutes.ledgerSyncMode,
          onSyncNow: () => service.syncNow(),
        );
      },
    );
  }

  static SyncPhase _phaseOf(SyncState state) => switch (state) {
        SyncState.notLoggedIn => SyncPhase.off,
        SyncState.syncing => SyncPhase.syncing,
        SyncState.idle => SyncPhase.idle,
        SyncState.offline => SyncPhase.offline,
        SyncState.error => SyncPhase.error,
        SyncState.unauthorized => SyncPhase.unauthorized,
      };

  Widget _buildContent(
    BuildContext context, {
    required SyncPhase phase,
    required LedgerMode mode,
    required int pendingCount,
    required String fullLabel,
    required String route,
    required Future<void> Function() onSyncNow,
  }) {
    final c = context.colors;
    final layout = ref.watch(homeLayoutProvider);
    final reduce = MediaQuery.disableAnimationsOf(context);
    _wantMotion(phase, reduce);

    final sub = _subtitle(c, phase, mode, pendingCount, layout.greeting);
    final localOnly = phase == SyncPhase.off && mode == LedgerMode.local;
    return GestureDetector(
      key: const ValueKey('home-scroll-top'),
      behavior: HitTestBehavior.opaque,
      onTap: widget.onScrollTop,
      child: Row(
        children: [
          GestureDetector(
            key: const ValueKey('home-sync-logo'),
            behavior: HitTestBehavior.opaque,
            onTap: localOnly
                ? widget.onScrollTop
                : () => unawaited(onSyncNow().catchError((Object _) {})),
            child: _logoBadge(c, phase, pendingCount, reduce),
          ),
          const SizedBox(width: 9),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                FittedBox(
                  fit: BoxFit.scaleDown,
                  alignment: Alignment.centerLeft,
                  child: Text(
                    layout.title,
                    maxLines: 1,
                    style: TextStyle(
                      fontSize: 18,
                      fontWeight: FontWeight.w800,
                      color: c.text,
                      height: 1.1,
                      letterSpacing: 0.4,
                    ),
                  ),
                ),
                const SizedBox(height: 3),
                SizedBox(
                  height: 16,
                  child: ValueListenableBuilder<bool>(
                    valueListenable: widget.scrolledDown,
                    builder: (context, down, _) {
                      if (down) {
                        return Align(
                          alignment: Alignment.centerLeft,
                          child: Text(
                            '点这里回到最上面 ↑',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 10,
                              height: 1.2,
                              fontWeight: FontWeight.w800,
                              color: c.pInk,
                            ),
                          ),
                        );
                      }
                      return Align(
                        alignment: Alignment.centerLeft,
                        child: Tooltip(
                          message: fullLabel,
                          child: Semantics(
                            label: fullLabel,
                            button: true,
                            excludeSemantics: true,
                            child: GestureDetector(
                              // 沿用原来同步状态入口的 key，老调用和测试按它找。
                              key: const ValueKey('home-sync-dot'),
                              behavior: HitTestBehavior.opaque,
                              onTap: () => context.push(route),
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  if (sub.dot != null) ...[
                                    Container(
                                      width: 6,
                                      height: 6,
                                      decoration: BoxDecoration(
                                        shape: BoxShape.circle,
                                        color: sub.dot,
                                      ),
                                    ),
                                    const SizedBox(width: 4),
                                  ],
                                  Flexible(
                                    child: Text(
                                      sub.text,
                                      key: const ValueKey('home-sync-status-text'),
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        fontSize: 10,
                                        height: 1.2,
                                        fontWeight: sub.bold ? FontWeight.w800 : FontWeight.w600,
                                        color: sub.ink,
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                        ),
                      );
                    },
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _logoBadge(AppColors c, SyncPhase phase, int pendingCount, bool reduce) {
    final badge = _badge(c, phase, pendingCount);
    return SizedBox(
      width: 36,
      height: 36,
      child: Stack(
        clipBehavior: Clip.none,
        alignment: Alignment.center,
        children: [
          RepaintBoundary(
            child: AnimatedBuilder(
              animation: _loop,
              builder: (context, child) => AnimatedBuilder(
                animation: _once,
                builder: (context, logo) {
                  var scale = 1.0;
                  var angle = 0.0;
                  var dx = 0.0;
                  if (_loop.isAnimating || _loop.value != 0) {
                    final wave = math.sin(_loop.value * 2 * math.pi);
                    scale *= 1 + 0.06 * wave;
                    angle += 0.05 * wave;
                  }
                  if (_once.value != 0 && _once.value < 1) {
                    final t = _once.value;
                    if (_shakeOnce) {
                      dx += 3.5 * (1 - t) * math.sin(6 * math.pi * t);
                    } else {
                      scale *= 1 + 0.16 * math.sin(math.pi * t);
                    }
                  }
                  return Transform.translate(
                    offset: Offset(dx, 0),
                    child: Transform.rotate(
                      angle: angle,
                      child: Transform.scale(scale: scale, child: logo),
                    ),
                  );
                },
                child: child,
              ),
              child: const ChengtuanLogo(size: 36),
            ),
          ),
          Positioned(
            right: -2,
            bottom: -2,
            child: SizedBox(
              width: 18,
              height: 18,
              child: badge == null
                  ? const SizedBox.shrink()
                  : AnimatedSwitcher(
                      duration: reduce ? Duration.zero : const Duration(milliseconds: 180),
                      child: badge,
                    ),
            ),
          ),
        ],
      ),
    );
  }

  Widget? _badge(AppColors c, SyncPhase phase, int pendingCount) {
    final keySuffix = switch (phase) {
      SyncPhase.off => null,
      SyncPhase.syncing => 'syncing',
      SyncPhase.idle => pendingCount > 0 ? 'pending' : 'idle',
      SyncPhase.offline || SyncPhase.waitingPeer => 'offline',
      SyncPhase.directUnavailable => 'offline',
      SyncPhase.error || SyncPhase.unauthorized => 'error',
    };
    if (keySuffix == null) return null;

    final (Color bg, IconData icon, double size) = switch (keySuffix) {
      'syncing' => (c.primary, Icons.sync_rounded, 12.0),
      'idle' => (c.success, Icons.check_rounded, 12.0),
      'pending' => (c.text2, Icons.schedule_rounded, 11.0),
      'error' => (c.danger, Icons.priority_high_rounded, 12.0),
      _ when phase == SyncPhase.directUnavailable => (c.warning, Icons.cloud_off_rounded, 10.5),
      _ => (c.text2, Icons.cloud_off_rounded, 10.5),
    };
    final iconWidget = Icon(icon, size: size, color: Colors.white);
    return Container(
      key: ValueKey('home-sync-badge-$keySuffix'),
      width: 18,
      height: 18,
      decoration: BoxDecoration(
        color: bg,
        shape: BoxShape.circle,
        border: Border.all(color: c.surface, width: 1.5),
      ),
      alignment: Alignment.center,
      child: keySuffix == 'syncing'
          ? AnimatedBuilder(
              animation: _loop,
              builder: (context, child) => Transform.rotate(
                angle: _loop.value * 2 * math.pi,
                child: child,
              ),
              child: iconWidget,
            )
          : iconWidget,
    );
  }

  ({String text, Color ink, Color? dot, bool bold}) _subtitle(
    AppColors c,
    SyncPhase phase,
    LedgerMode mode,
    int pendingCount,
    String greeting,
  ) {
    final greetingLabel = [
      friendlyDate(widget.now),
      if (greeting.isNotEmpty) greeting,
    ].join(' · ');
    return
      switch (phase) {
        SyncPhase.off => (
            text: mode == LedgerMode.local ? '仅本机' : '未开启同步',
            ink: c.text2,
            dot: c.text2.withValues(alpha: 0.35),
            bold: false,
          ),
        SyncPhase.syncing => (text: greetingLabel, ink: c.text2, dot: null, bold: false),
        SyncPhase.idle when pendingCount > 0 => (
            text: '$pendingCount 条待同步',
            ink: c.text2,
            dot: null,
            bold: false,
          ),
        SyncPhase.idle => (text: '已同步', ink: c.successInk, dot: null, bold: true),
        SyncPhase.error => (text: '同步失败', ink: c.dangerInk, dot: null, bold: true),
        SyncPhase.unauthorized => (text: '需要登录账号', ink: c.dangerInk, dot: null, bold: true),
        SyncPhase.offline => (text: '离线', ink: c.text2, dot: null, bold: false),
        SyncPhase.waitingPeer => (text: '等待对方上线', ink: c.text2, dot: null, bold: false),
        SyncPhase.directUnavailable => (text: '无法直连', ink: c.warningInk, dot: null, bold: true),
      };
  }
}
