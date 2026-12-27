import 'dart:async';
import 'dart:io';

import 'package:chengtuan_ledger/app.dart';
import 'package:chengtuan_ledger/core/router/app_router.dart';
import 'package:chengtuan_ledger/core/theme/theme_controller.dart';
import 'package:chengtuan_ledger/data/ledgers/ledger_contracts.dart';
import 'package:chengtuan_ledger/data/ledgers/ledger_manager.dart';
import 'package:chengtuan_ledger/data/ledgers/ledger_providers.dart';
import 'package:chengtuan_ledger/data/database/tables.dart';
import 'package:chengtuan_ledger/data/providers.dart';
import 'package:chengtuan_ledger/data/repositories/recurring_repository.dart';
import 'package:chengtuan_ledger/ledger_scope.dart';
import 'package:chengtuan_ledger/p2p/p2p_node.dart';
import 'package:chengtuan_ledger/sync/server_account.dart';
import 'package:chengtuan_ledger/sync/server_backend.dart';
import 'package:chengtuan_ledger/sync/sync_engine.dart';
import 'package:chengtuan_ledger/sync/sync_providers.dart';
import 'package:flutter/services.dart' show EventChannel;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'ledger_ui_fakes.dart' show key, settle, tapKey;
import 'ledger_manager_test.dart' show TestStorage;
import 'p2p/p2p_test_helpers.dart' show MemorySecretStore;
import 'test_fonts.dart';

void main() {
  testWidgets('切换账本后页面、设置和同步都换成新的那本，切回来还能用', (tester) async {
    const events = EventChannel('cn.rexding.chengtuan/p2p_events');
    tester.binding.defaultBinaryMessenger.setMockStreamHandler(
      events,
      MockStreamHandler.inline(onListen: (_, _) {}),
    );
    SharedPreferences.setMockInitialValues({'default_account_id_v1': 7});
    late Directory tmp;
    late DriftLedgerManager manager;
    late P2pNode node;
    late LocalLedger second;
    await tester.runAsync(() async {
      tmp = await Directory.systemTemp.createTemp('ledger_scope');
      final prefs = await SharedPreferences.getInstance();
      node = P2pNode(prefs: prefs, secrets: MemorySecretStore());
      manager = await bootstrapLedgers(
        prefs: prefs,
        storage: TestStorage(tmp),
        onCreated: (m) => node.manager = m,
        backendFactory: (r, mode) => createLedgerBackend(r, mode, prefs: prefs, node: node),
      );
      second = await manager.create(name: '旅行', mode: LedgerMode.local);
    });
    final first = manager.active.localId;
    late WidgetRef ref;
    await tester.pumpWidget(
      LedgerScope(
        manager: manager,
        node: node,
        child: Consumer(
          builder: (context, r, _) {
            ref = r;
            final mode = r.watch(syncBackendProvider).mode;
            return Text(
              '${r.watch(appDatabaseProvider).localId}/${mode.name}'
              '/${r.watch(sharedPreferencesProvider).getInt('default_account_id_v1')}'
              '/${r.watch(syncServiceProvider).loggedIn}/${r.watch(ledgerIdentityProvider).ownerKey}',
              textDirection: TextDirection.ltr,
            );
          },
        ),
      ),
    );
    expect(find.text('$first/local/7/false/'), findsOneWidget);

    Future<void> go(String id) async {
      await tester.runAsync(() => manager.activate(id));
      await tester.pump();
      await tester.pump();
    }

    await go(second.localId);
    expect(find.text('${second.localId}/local/null/false/'), findsOneWidget);
    expect(ref.read(appDatabaseProvider), same(manager.active.db));

    await go(first);
    expect(find.text('$first/local/7/false/'), findsOneWidget);
    final service = ref.read(syncServiceProvider);
    expect((manager.active.backend as ServerBackend).service, same(service));

    // 转成直连后只换后端：数据库不变，再也拿不到登录状态。
    await tester.runAsync(() async {
      await SyncEngine(db: manager.active.db, mediaStore: manager.active.mediaStore)
          .metaSet(syncModeMetaKey, LedgerMode.p2p.name);
      await manager.reloadBackend(first);
    });
    await tester.pump();
    expect(find.textContaining('$first/p2p/7/false/'), findsOneWidget);
    expect(ref.read(p2pLedgerServiceProvider), isNotNull);
    expect(ref.read(syncServiceProvider), isNot(same(service)));

    await tester.pumpWidget(const SizedBox());
    await tester.runAsync(() async {
      await manager.close();
      node.dispose();
      await pumpEventQueue();
      await tmp.delete(recursive: true);
    });
  });

  testWidgets('看别的账本的设置：整个界面临时换过去，返回后停在原来的页面；重启还是原来那本', (tester) async {
    const events = EventChannel('cn.rexding.chengtuan/p2p_events');
    tester.binding.defaultBinaryMessenger.setMockStreamHandler(
      events,
      MockStreamHandler.inline(onListen: (_, _) {}),
    );
    tester.view.physicalSize = const Size(400, 2400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    SharedPreferences.setMockInitialValues({});
    late Directory tmp;
    late DriftLedgerManager manager;
    late P2pNode node;
    late ServerAccount account;
    late SharedPreferences prefs;
    late String second;
    await tester.runAsync(() async {
      await loadTestFonts();
      tmp = await Directory.systemTemp.createTemp('ledger_visit');
      prefs = await SharedPreferences.getInstance();
      node = P2pNode(prefs: prefs, secrets: MemorySecretStore());
      account = ServerAccount(prefs: prefs, secrets: MemorySecretStore());
      manager = await bootstrapLedgers(
        prefs: prefs,
        storage: TestStorage(tmp),
        onCreated: (m) => node.manager = m,
        backendFactory: (r, mode) => createLedgerBackend(r, mode, prefs: prefs, node: node, account: account),
      );
      second = (await manager.create(name: '旅行', mode: LedgerMode.local)).localId;
    });
    final first = manager.active.localId;
    await tester.pumpWidget(
      LedgerScope(
        manager: manager,
        node: node,
        overrides: [
          serverAccountProvider.overrideWithValue(account),
          ...createConvertOverrides(manager, node),
        ],
        child: const ChengtuanApp(),
      ),
    );
    Future<void> work(bool Function() done) async {
      for (var i = 0; i < 100 && !done(); i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
        await tester.pump(const Duration(milliseconds: 50));
      }
      expect(done(), isTrue);
      await settle(tester);
    }

    bool shows(String id) => key(id).evaluate().isNotEmpty;
    GoRouter router() => ProviderScope.containerOf(tester.element(find.byType(ChengtuanApp))).read(appRouterProvider);

    await work(() => shows('home-sync-dot'));
    router().push(AppRoutes.settings);
    await settle(tester);
    await tapKey(tester, 'settings-current-ledger');
    expect(key('ledger-$second'), findsOneWidget);

    await tapKey(tester, 'ledger-$second');
    await work(() => shows('ledger-use'));
    expect((manager.active.localId, manager.current.localId), (second, first));
    expect(find.text('账本设置'), findsOneWidget);
    expect(find.text('旅行'), findsWidgets);

    // 从这里进的页面读写的都是「旅行」；回首页、回「我的」都只能回到它的设置。
    await tapKey(tester, 'settings-tags');
    expect(
      ProviderScope.containerOf(tester.element(find.byType(ChengtuanApp))).read(appDatabaseProvider),
      same(manager.active.db),
    );
    router().go(AppRoutes.home);
    await settle(tester);
    expect(key('ledger-use'), findsOneWidget);

    // 系统返回键：回到「我的账本」，不会退出 App。
    await tester.binding.handlePopRoute();
    await work(() => manager.active.localId == first);
    expect(key('ledger-$second'), findsOneWidget);
    expect(key('ledger-use-$second'), findsOneWidget);

    // 再进去，这次切换过去：到首页，原来那本退下。
    await tapKey(tester, 'ledger-$second');
    await work(() => shows('ledger-use'));
    await tapKey(tester, 'ledger-use');
    await work(() => shows('home-sync-dot'));
    expect((manager.active.localId, manager.current.localId), (second, second));

    // 又去看第一本的设置，然后被杀：下次打开还是「旅行」。
    unawaited(manager.visit(first));
    await work(() => shows('ledger-use'));
    expect(tester.takeException(), isNull);
    // 新建后直接带到某一页：按返回到首页，不会退出 App。
    late String third;
    var made = false;
    unawaited(
      manager.create(name: '第三本', mode: LedgerMode.local).then((l) {
        third = l.localId;
        made = true;
      }),
    );
    await work(() => made);
    ProviderScope.containerOf(tester.element(find.byType(ChengtuanApp))).read(openAfterSwitchProvider)(
      AppRoutes.ledgerSettings,
    );
    unawaited(manager.activate(third));
    await work(() => manager.current.localId == third && shows('ledger-rename'));
    expect(key('ledger-use'), findsNothing);
    expect(await tester.binding.handlePopRoute(), isTrue);
    await work(() => shows('home-sync-dot') && !shows('ledger-rename'));

    await tester.pumpWidget(const SizedBox());
    var done = false;
    String? reopened;
    Future<void> finish() async {
      await manager.close();
      manager = await bootstrapLedgers(
        prefs: prefs,
        storage: TestStorage(tmp),
        onCreated: (m) => node.manager = m,
        backendFactory: (r, mode) => createLedgerBackend(r, mode, prefs: prefs, node: node, account: account),
      );
      reopened = manager.current.localId;
      await manager.close();
      node.dispose();
      await tmp.delete(recursive: true);
      done = true;
    }

    unawaited(finish());
    await work(() => done);
    expect(reopened, third);
  });

  testWidgets('启动时周期账单没补上：当天回到前台再补一次', (tester) async {
    const events = EventChannel('cn.rexding.chengtuan/p2p_events');
    tester.binding.defaultBinaryMessenger.setMockStreamHandler(
      events,
      MockStreamHandler.inline(onListen: (_, _) {}),
    );
    SharedPreferences.setMockInitialValues({});
    late Directory tmp;
    late DriftLedgerManager manager;
    late P2pNode node;
    await tester.runAsync(() async {
      tmp = await Directory.systemTemp.createTemp('ledger_scope_due');
      final prefs = await SharedPreferences.getInstance();
      node = P2pNode(prefs: prefs, secrets: MemorySecretStore());
      Future<DriftLedgerManager> boot() => bootstrapLedgers(
        prefs: prefs,
        storage: TestStorage(tmp),
        onCreated: (m) => node.manager = m,
        backendFactory: (r, mode) => createLedgerBackend(r, mode, prefs: prefs, node: node),
      );
      final first = await boot();
      final db = first.active.db;
      await RecurringRepository(db).createRule(
        ledgerId: (await db.select(db.ledgers).get()).single.id,
        frequency: RecurringFrequency.daily,
        startDate: DateTime(2026, 1, 1),
        endDate: DateTime(2026, 1, 1),
        type: BillType.expense,
        amountCents: 100,
      );
      await db.customStatement("CREATE TRIGGER block_due BEFORE INSERT ON bills BEGIN SELECT RAISE(ABORT,'stop'); END");
      await first.close();
      manager = await boot();
      await manager.active.db.customStatement('DROP TRIGGER block_due');
    });
    await tester.pumpWidget(LedgerScope(manager: manager, node: node, child: const SizedBox()));
    for (final state in [AppLifecycleState.inactive, AppLifecycleState.paused, AppLifecycleState.resumed]) {
      tester.binding.handleAppLifecycleStateChanged(state);
      await tester.pump();
    }
    // 补账挂在界面的假时钟里，要一边放真实事件一边 pump 才走得完；走完之前不能查库，会互相等锁。
    for (var i = 0; i < 30; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 5)));
      await tester.pump();
    }
    await tester.runAsync(() async {
      final db = manager.active.db;
      expect(await db.select(db.bills).get(), hasLength(1));
    });
    await tester.pumpWidget(const SizedBox());
    await tester.runAsync(() async {
      await manager.close();
      node.dispose();
      await tmp.delete(recursive: true);
    });
  });
}
