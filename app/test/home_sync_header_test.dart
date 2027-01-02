import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:chengtuan_ledger/core/router/app_router.dart';
import 'package:chengtuan_ledger/core/theme/app_themes.dart';
import 'package:chengtuan_ledger/core/theme/theme_controller.dart';
import 'package:chengtuan_ledger/core/utils/format.dart';
import 'package:chengtuan_ledger/core/widgets/svg_asset_cache.dart';
import 'package:chengtuan_ledger/data/database/app_database.dart';
import 'package:chengtuan_ledger/data/ledgers/ledger_contracts.dart';
import 'package:chengtuan_ledger/data/ledgers/ledger_providers.dart';
import 'package:chengtuan_ledger/data/media/media_store.dart';
import 'package:chengtuan_ledger/data/providers.dart';
import 'package:chengtuan_ledger/features/home/widgets/home_sync_header.dart';
import 'package:chengtuan_ledger/sync/sync_backend.dart';
import 'package:chengtuan_ledger/sync/sync_providers.dart';
import 'package:chengtuan_ledger/sync/sync_service.dart';

import 'ledger_ui_fakes.dart';
import 'test_fonts.dart';

class _FakeSyncService extends SyncService {
  _FakeSyncService({
    required super.db,
    required super.mediaStore,
    required super.prefs,
  }) : super(enableAutoTriggers: false);

  SyncState _state = SyncState.notLoggedIn;
  bool _isServer = false;
  bool _loggedIn = false;
  int _pending = 0;
  int syncNowCalls = 0;

  @override
  Future<void> syncNow() async {
    syncNowCalls++;
  }

  void set({
    SyncState? state,
    bool? isServer,
    bool? loggedIn,
    int? pending,
  }) {
    _state = state ?? _state;
    _isServer = isServer ?? _isServer;
    _loggedIn = loggedIn ?? _loggedIn;
    _pending = pending ?? _pending;
    notifyListeners();
  }

  @override
  SyncState get state => _state;
  @override
  bool get isServerLedger => _isServer;
  @override
  bool get loggedIn => _loggedIn;
  @override
  int get pendingCount => _pending;

  @override
  String get stateLabel => switch (_state) {
        SyncState.notLoggedIn => '未开启服务器同步',
        SyncState.syncing => '同步中…',
        SyncState.idle => '已同步',
        SyncState.offline => '离线',
        SyncState.error => '同步出错',
        SyncState.unauthorized => '需要登录账号',
      };
}

class _HeaderHarness {
  _HeaderHarness(this.service, this.backend, this.scrolledDown, this.readScrollTopCalls);
  final _FakeSyncService service;
  final FakeBackend backend;
  final ValueNotifier<bool> scrolledDown;
  final int Function() readScrollTopCalls;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() async {
    await loadTestFonts();
    await SvgAssetCache.preload();
  });

  String statusText(WidgetTester tester) =>
      tester.widget<Text>(find.byKey(const ValueKey('home-sync-status-text'))).data!;

  /// 已同步只靠绿勾表达：副标题是日期，读屏和长按提示仍说得出「已同步」。
  void expectQuietSynced(WidgetTester tester) {
    expect(find.text('已同步'), findsNothing);
    expect(statusText(tester), startsWith(friendlyDate(DateTime(2026, 12, 31, 9))));
    expect(find.byKey(const ValueKey('home-sync-badge-idle')), findsOneWidget);
    expect(find.byTooltip('服务器同步：已同步'), findsOneWidget);
  }

  String transformsSignature(WidgetTester tester) => tester
      .widgetList<Transform>(
        find.descendant(of: find.byType(HomeSyncHeader), matching: find.byType(Transform)),
      )
      .map((t) => t.transform.toString())
      .join('|');

  Future<_HeaderHarness> pumpHeader(
    WidgetTester tester, {
    double width = 390,
    double scale = 1,
    bool p2p = false,
    bool reduceMotion = false,
    SyncPhase p2pPhase = SyncPhase.idle,
  }) async {
    tester.view.physicalSize = Size(width * 2, 800 * 2);
    tester.view.devicePixelRatio = 2;
    tester.platformDispatcher.textScaleFactorTestValue = scale;
    addTearDown(tester.view.reset);
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);

    late SharedPreferences prefs;
    late AppDatabase db;
    late MediaStore store;
    late Directory tmp;
    await tester.runAsync(() async {
      SharedPreferences.setMockInitialValues({});
      prefs = await SharedPreferences.getInstance();
      tmp = await Directory.systemTemp.createTemp('home_sync_header_');
      store = MediaStore(Directory('${tmp.path}/support'));
      db = AppDatabase(NativeDatabase.memory(), deviceId: 'hdr');
    });
    final service = _FakeSyncService(db: db, mediaStore: store, prefs: prefs);
    final backend = FakeBackend(
      p2p ? LedgerMode.p2p : LedgerMode.local,
      status: SyncStatus(phase: p2pPhase, pendingCount: p2pPhase == SyncPhase.waitingPeer ? 2 : 0),
    );
    final fakeP2p = p2p ? FakeP2pLedger() : null;
    final scrolledDown = ValueNotifier(false);
    var scrollTopCalls = 0;
    addTearDown(() async {
      scrolledDown.dispose();
      service.dispose();
      backend.dispose();
      fakeP2p?.dispose();
      await db.close();
      if (tmp.existsSync()) tmp.deleteSync(recursive: true);
    });

    final router = GoRouter(
      routes: [
        GoRoute(
          path: '/',
          builder: (context, _) => Scaffold(
            body: SafeArea(
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16),
                child: Row(
                  children: [
                    Expanded(
                      child: HomeSyncHeader(
                        now: DateTime(2026, 12, 31, 9, 0),
                        scrolledDown: scrolledDown,
                        onScrollTop: () => scrollTopCalls++,
                      ),
                    ),
                    const SizedBox(width: 100, height: 32),
                  ],
                ),
              ),
            ),
          ),
        ),
        GoRoute(
          path: AppRoutes.ledgerSyncMode,
          builder: (_, _) => const Scaffold(body: Text('同步方式页')),
        ),
      ],
    );
    addTearDown(router.dispose);

    final app = MaterialApp.router(
      theme: buildAppTheme(themeSpecById('cream-strawberry')),
      routerConfig: router,
      builder: reduceMotion
          ? (context, child) => MediaQuery(
                data: MediaQuery.of(context).copyWith(disableAnimations: true),
                child: child!,
              )
          : null,
    );

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          sharedPreferencesProvider.overrideWithValue(prefs),
          appDatabaseProvider.overrideWithValue(db),
          mediaStoreProvider.overrideWithValue(store),
          syncServiceProvider.overrideWithValue(service),
          if (p2p) ...[
            p2pLedgerServiceProvider.overrideWithValue(fakeP2p),
            syncBackendProvider.overrideWithValue(backend),
          ],
        ],
        child: app,
      ),
    );
    await tester.pumpAndSettle();
    return _HeaderHarness(service, backend, scrolledDown, () => scrollTopCalls);
  }

  testWidgets('仅本机显示安静的「仅本机」，不冒充已同步，点状态去同步设置、点标题回顶', (tester) async {
    final h = await pumpHeader(tester);
    expect(statusText(tester), '仅本机');
    expect(find.text('已同步'), findsNothing);
    expect(find.byKey(const ValueKey('home-sync-badge-idle')), findsNothing);

    await tester.tap(find.byKey(const ValueKey('home-sync-logo')));
    await tester.pumpAndSettle();
    expect(h.readScrollTopCalls(), 1);
    expect(h.service.syncNowCalls, 0);

    await tester.tap(find.byKey(const ValueKey('home-sync-dot')));
    await tester.pumpAndSettle();
    expect(find.text('同步方式页'), findsOneWidget);
    expect(h.readScrollTopCalls(), 1);

    // 返回首页后点标题：回到最上面，不去同步设置。
    tester.state<NavigatorState>(find.byType(Navigator).first).pop();
    await tester.pumpAndSettle();
    await tester.tap(find.text('橙团记账'));
    await tester.pumpAndSettle();
    expect(h.readScrollTopCalls(), 2);
    expect(find.text('同步方式页'), findsNothing);

    // 往下翻时副标题变回「回到最上面」，整行点按都回顶。
    h.scrolledDown.value = true;
    await tester.pumpAndSettle();
    expect(find.textContaining('回到最上面'), findsOneWidget);
    expect(find.byKey(const ValueKey('home-sync-dot')), findsNothing);
    await tester.tap(find.byKey(const ValueKey('home-scroll-top')));
    await tester.pumpAndSettle();
    expect(h.readScrollTopCalls(), 3);
  });

  testWidgets('服务器同步：同步中、同步完成、同步失败文案、角标和动效都不同', (tester) async {
    final h = await pumpHeader(tester);
    h.service.set(isServer: true, loggedIn: true, state: SyncState.idle, pending: 0);
    await tester.pumpAndSettle();
    expectQuietSynced(tester);
    expect(find.byKey(const ValueKey('home-sync-badge-idle')), findsOneWidget);

    h.service.set(state: SyncState.syncing);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 120));
    await tester.pump(const Duration(milliseconds: 120));
    expect(find.text('同步中…'), findsNothing);
    expect(statusText(tester), isNot('同步中…'));
    expect(find.byKey(const ValueKey('home-sync-badge-syncing')), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('home-sync-logo')));
    await tester.pump(const Duration(milliseconds: 50));
    expect(h.service.syncNowCalls, 1);
    expect(h.readScrollTopCalls(), 0);
    final movingA = transformsSignature(tester);
    await tester.pump(const Duration(milliseconds: 240));
    expect(transformsSignature(tester), isNot(movingA), reason: '同步中团子和角标在动');

    h.service.set(state: SyncState.idle, pending: 0);
    await tester.pumpAndSettle();
    expectQuietSynced(tester);
    expect(find.byKey(const ValueKey('home-sync-badge-idle')), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('home-sync-logo')));
    await tester.pumpAndSettle();
    expect(h.service.syncNowCalls, 2);
    final stillA = transformsSignature(tester);
    await tester.pump(const Duration(milliseconds: 300));
    expect(transformsSignature(tester), stillA, reason: '同步完成后停下来');

    h.service.set(state: SyncState.error, pending: 2);
    await tester.pumpAndSettle();
    expect(statusText(tester), '同步失败');
    expect(find.byKey(const ValueKey('home-sync-badge-error')), findsOneWidget);
    expect(find.byTooltip('服务器同步：同步出错 · 待推送 2 条'), findsOneWidget);

    h.service.set(state: SyncState.unauthorized);
    await tester.pumpAndSettle();
    expect(statusText(tester), '需要登录账号');

    h.service.set(state: SyncState.offline);
    await tester.pumpAndSettle();
    expect(statusText(tester), '离线');

    // 同步好了但还有没推完的，要写出还剩几条。
    h.service.set(state: SyncState.idle, pending: 3);
    await tester.pumpAndSettle();
    expect(statusText(tester), '3 条待同步');
  });

  testWidgets('减弱动态效果时循环和摇头都停住，三种状态照样分得清，pumpAndSettle 直接结束', (tester) async {
    final h = await pumpHeader(tester, reduceMotion: true);
    h.service.set(isServer: true, loggedIn: true, state: SyncState.syncing);
    await tester.pumpAndSettle();
    expect(find.text('同步中…'), findsNothing);
    expect(find.byKey(const ValueKey('home-sync-badge-syncing')), findsOneWidget);
    final a = transformsSignature(tester);
    await tester.pump(const Duration(milliseconds: 400));
    expect(transformsSignature(tester), a);

    h.service.set(state: SyncState.error);
    await tester.pumpAndSettle();
    expect(statusText(tester), '同步失败');
    expect(find.byKey(const ValueKey('home-sync-badge-error')), findsOneWidget);

    h.service.set(state: SyncState.idle, pending: 0);
    await tester.pumpAndSettle();
    expectQuietSynced(tester);
    expect(find.byKey(const ValueKey('home-sync-badge-idle')), findsOneWidget);
  });

  testWidgets('设备直连：读直连后端、文案和数量保持直连说法', (tester) async {
    final h = await pumpHeader(tester, p2p: true, p2pPhase: SyncPhase.waitingPeer);
    expect(statusText(tester), '等待对方上线');
    expect(find.byTooltip('设备直连：等待对方上线 · 还有 2 条没同步'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('home-sync-logo')));
    await tester.pumpAndSettle();
    expect(h.backend.syncCalls, 1);

    h.backend.status = const SyncStatus(phase: SyncPhase.directUnavailable, pendingCount: 1);
    h.backend.notifyListeners();
    await tester.pumpAndSettle();
    expect(statusText(tester), '无法直连');
    expect(find.byTooltip('设备直连：无法直连 · 还有 1 条没同步'), findsOneWidget);
  });

  testWidgets('320 宽 + 2 倍字体下，三种状态都不溢出', (tester) async {
    final h = await pumpHeader(tester, width: 320, scale: 2);
    expect(tester.takeException(), isNull);
    h.service.set(isServer: true, loggedIn: true, state: SyncState.syncing);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(tester.takeException(), isNull);
    expect(find.text('同步中…'), findsNothing);
    expect(find.byKey(const ValueKey('home-sync-badge-syncing')), findsOneWidget);

    h.service.set(state: SyncState.error);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(statusText(tester), '同步失败');
  });
}
