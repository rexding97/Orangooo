import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:material_ui/material_ui.dart' show DateUtils;
import 'package:flutter_riverpod/flutter_riverpod.dart';
// ignore: depend_on_referenced_packages
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:go_router/go_router.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'ai/ai_import_job.dart';
import 'features/ai_import/background_capture.dart';
import 'core/router/app_router.dart';
import 'core/services/app_info_service.dart';
import 'core/services/app_news.dart';
import 'core/theme/theme_controller.dart';
import 'data/ledgers/ledger_contracts.dart';
import 'data/ledgers/ledger_manager.dart';
import 'data/ledgers/ledger_preferences.dart';
import 'data/ledgers/ledger_providers.dart';
import 'data/providers.dart';
import 'p2p/p2p_backend.dart';
import 'p2p/p2p_convert_adapter.dart';
import 'p2p/p2p_node.dart';
import 'sync/convert/ledger_converter.dart';
import 'sync/convert/ledger_importer.dart';
import 'sync/convert/moved_ledger.dart';
import 'sync/server_account.dart';
import 'sync/server_backend.dart';
import 'sync/sync_backend.dart';
import 'sync/sync_providers.dart';
import 'sync/sync_service.dart';

/// 某本账的后端；没有启动网络，由账本管理决定什么时候启动。
SyncBackend createLedgerBackend(
  LedgerRuntime runtime,
  LedgerMode mode, {
  required SharedPreferences prefs,
  required P2pNode node,
  ServerAccount? account,
}) => mode == LedgerMode.p2p
    ? P2pBackend(runtime: runtime, node: node)
    : ServerBackend(
        SyncService(
          db: runtime.db,
          mediaStore: runtime.mediaStore,
          prefs: LedgerPreferences.scope(prefs, runtime.localId),
          account: account,
        ),
      );

/// 转化、并入等全 App 只建一份：防止同一本账同时转化的记录在对象里。
List<Override> createConvertOverrides(DriftLedgerManager manager, P2pNode node) {
  final converter = DriftLedgerConverter(manager: manager, p2p: P2pConvertAdapter(manager));
  node.prepareExisting = converter.prepareExisting;
  return [
    ledgerConverterProvider.overrideWithValue(converter),
    ledgerImporterProvider.overrideWithValue(DriftLedgerImporter(manager: manager)),
    movedLedgerProvider.overrideWithValue(MovedLedger(manager: manager)),
  ];
}

/// 让界面始终对着当前账本：每本账一套独立的 provider，切换账本就整套换掉。
///
/// 不能用嵌套的 ProviderScope：没有声明依赖的 provider 会继续读到上一本账的数据库。
class LedgerScope extends StatefulWidget {
  const LedgerScope({
    required this.manager,
    required this.node,
    required this.child,
    this.overrides = const [],
    super.key,
  });

  final DriftLedgerManager manager;
  final P2pNode node;
  final Widget child;
  final List<Override> overrides;

  @override
  State<LedgerScope> createState() => _LedgerScopeState();
}

class _LedgerScopeState extends State<LedgerScope> with WidgetsBindingObserver {
  final Map<String, ProviderContainer> _containers = {};
  late String _activeId;
  late String _currentId;
  String? _openNext;
  DateTime _day = DateTime.now();
  late final _capture = BackgroundCapture(ledger: () => (id: _currentId, container: _containers[_currentId]!));

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _activeId = _currentId = widget.manager.active.localId;
    _containers[_activeId] = _create(widget.manager.active);
    widget.manager.addListener(_onLedgers);
    _capture.start();
    if (WidgetsBinding.instance.lifecycleState case final state?) didChangeAppLifecycleState(state);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    widget.manager.removeListener(_onLedgers);
    _capture.dispose();
    for (final container in _containers.values) {
      container.dispose();
    }
    super.dispose();
  }

  void _onLedgers() {
    if (!mounted) return;
    final manager = widget.manager;
    final id = manager.active.localId;
    final currentId = manager.current.localId;
    if (id != _activeId || currentId != _currentId) {
      final switched = currentId != _currentId;
      setState(() {
        _activeId = id;
        _currentId = currentId;
        final container = _containers[id] ??= _create(manager.active);
        final router = container.read(appRouterProvider);
        if (id != currentId) {
          router.go(AppRoutes.ledgerSettings);
        } else if (switched) {
          router.go(AppRoutes.home);
          final next = _openNext;
          if (next != null) _pushWhenReady(router, id, next);
        }
        // 设置完别的账本回来：原来那本的界面留着，还停在刚才的页面。
      });
      if (switched) _openNext = null;
    }
    // 旧界面这一帧还在用，等它拆掉再清理。
    WidgetsBinding.instance.addPostFrameCallback((_) => _cleanUp());
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  /// 新账本的界面搭好、首页在底下了再打开 [location]，否则按返回会直接退出 App。
  void _pushWhenReady(GoRouter router, String id, String location) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _activeId != id) return;
      if (router.routerDelegate.currentConfiguration.isEmpty) {
        _pushWhenReady(router, id, location);
        WidgetsBinding.instance.ensureVisualUpdate();
        return;
      }
      unawaited(router.push(location));
    });
  }

  void _cleanUp() {
    if (!mounted) return;
    final existing = {for (final l in widget.manager.ledgers) l.localId};
    for (final id in _containers.keys.toList()) {
      if (id == _activeId || id == _currentId) continue;
      // 还有识别中的，或没能存到本机的 AI 账单，留着，切回来时还在。
      if (existing.contains(id) && _containers[id]!.read(aiJobsProvider).any((j) => j.active || !j.stored)) continue;
      _containers.remove(id)!.dispose();
    }
  }

  ProviderContainer _create(LedgerRuntime runtime) {
    final manager = widget.manager;
    return ProviderContainer(
      overrides: [
        appDatabaseProvider.overrideWithValue(runtime.db),
        mediaStoreProvider.overrideWithValue(runtime.mediaStore),
        sharedPreferencesProvider.overrideWithValue(
          LedgerPreferences.scope(manager.prefs, runtime.localId),
        ),
        ledgerManagerProvider.overrideWithValue(manager),
        p2pNodeServiceProvider.overrideWithValue(widget.node),
        visitingLedgerProvider.overrideWithValue(
          () => manager.active.localId != manager.current.localId,
        ),
        openAfterSwitchProvider.overrideWithValue((location) => _openNext = location),
        // 转化后换了新后端，只刷新用到它的地方，不重建整个界面。
        syncBackendProvider.overrideWith((ref) {
          final backend = runtime.backend;
          void check() {
            if (!identical(runtime.backend, backend)) ref.invalidateSelf();
          }

          manager.addListener(check);
          ref.onDispose(() => manager.removeListener(check));
          return backend;
        }),
        syncServiceProvider.overrideWith((ref) {
          final backend = ref.watch(syncBackendProvider);
          if (backend is ServerBackend) return backend.service;
          // 直连账本不连服务器；页面仍会来问「登录了没有」，给一个永远没登录的。
          final idle = SyncService(
            db: runtime.db,
            mediaStore: runtime.mediaStore,
            prefs: manager.prefs,
            enableAutoTriggers: false,
          );
          unawaited(idle.init());
          ref.onDispose(idle.dispose);
          return idle;
        }),
        p2pLedgerServiceProvider.overrideWith((ref) {
          final backend = ref.watch(syncBackendProvider);
          return backend is P2pBackend ? backend : null;
        }),
        ledgerIdentityProvider.overrideWith((ref) {
          final backend = ref.watch(syncBackendProvider);
          final identity = backend.identity;
          void check() {
            if (backend.identity != identity) ref.invalidateSelf();
          }

          backend.addListener(check);
          ref.onDispose(() => backend.removeListener(check));
          return identity;
        }),
        ...widget.overrides,
      ],
    );
  }

  /// 装好的独立新版叫过我们，就打开迁移页；平时什么也不做。
  Future<void> _openMigrationIfAsked() async {
    if (!await _containers[_currentId]!.read(appInfoServiceProvider).takeMigrationRequest()) return;
    // 刚启动时等第一屏出来再打开。
    await WidgetsBinding.instance.endOfFrame;
    if (!mounted) return;
    final router = _containers[_currentId]!.read(appRouterProvider);
    if (router.state.matchedLocation != AppRoutes.settingsMigrate) unawaited(router.push(AppRoutes.settingsMigrate));
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final manager = widget.manager;
    final backends = {manager.active.backend, manager.current.backend};
    switch (state) {
      case AppLifecycleState.resumed:
        widget.node.setForeground(true);
        unawaited(_containers[_activeId]!.read(appNewsProvider).onResumed());
        unawaited(_openMigrationIfAsked());
        for (final b in backends) {
          if (b is! P2pBackend) b.onForeground();
        }
        final now = DateTime.now();
        if (!DateUtils.isSameDay(now, _day)) {
          _day = now;
          unawaited(manager.generateDue());
        }
      case AppLifecycleState.paused || AppLifecycleState.hidden || AppLifecycleState.detached:
        widget.node.setForeground(false);
        for (final b in backends) {
          b.onBackground();
        }
      case AppLifecycleState.inactive:
        break;
    }
  }

  @override
  Widget build(BuildContext context) => UncontrolledProviderScope(
    key: ValueKey(_activeId),
    container: _containers[_activeId]!,
    child: widget.child,
  );
}
