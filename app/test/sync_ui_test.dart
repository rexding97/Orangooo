import 'dart:async';
import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:chengtuan_ledger/app.dart';
import 'package:chengtuan_ledger/core/router/app_router.dart';
import 'package:chengtuan_ledger/core/theme/theme_controller.dart';
import 'package:chengtuan_ledger/core/widgets/svg_asset_cache.dart';
import 'package:chengtuan_ledger/data/database/app_database.dart';
import 'package:chengtuan_ledger/data/database/tables.dart';
import 'package:chengtuan_ledger/data/media/media_store.dart';
import 'package:chengtuan_ledger/data/providers.dart';
import 'package:chengtuan_ledger/data/repositories/bill_repository.dart';
import 'package:chengtuan_ledger/data/repositories/member_repository.dart';
import 'package:chengtuan_ledger/data/seed/seed_data.dart';
import 'package:chengtuan_ledger/features/settings/account_page.dart';
import 'package:chengtuan_ledger/sync/server_account.dart';
import 'package:chengtuan_ledger/sync/sync_providers.dart';
import 'package:chengtuan_ledger/sync/sync_service.dart';

import 'ledger_ui_fakes.dart' show key, tapKey;
import 'p2p/p2p_test_helpers.dart' show MemorySecretStore;
import 'sync_test_helpers.dart';
import 'test_fonts.dart';

Future<void> _pumpUntil(
  WidgetTester tester,
  bool Function() condition, {
  Duration timeout = const Duration(seconds: 6),
}) async {
  final deadline = DateTime.now().add(timeout);
  while (!condition()) {
    if (DateTime.now().isAfter(deadline)) {
      fail('等待 UI 状态超时');
    }
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
    await tester.pump();
  }
  await tester.pumpAndSettle();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    await loadTestFonts();
    await SvgAssetCache.preload();
  });

  testWidgets('账号：登录不动账本；接上服务器后显示我/对方记；退出后停下来，本地数据保留', (tester) async {
    tester.view.physicalSize = const Size(780, 1688);
    tester.view.devicePixelRatio = 2.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final backend = FakeSyncBackend();
    final factory = FakeSyncApiFactory(backend);
    late SharedPreferences prefs;
    late Directory tmpDir;
    late MediaStore store;
    late AppDatabase db;

    await tester.runAsync(() async {
      SharedPreferences.setMockInitialValues({});
      prefs = await SharedPreferences.getInstance();
      tmpDir = await Directory.systemTemp.createTemp('chengtuan_sync_ui_');
      store = MediaStore(Directory('${tmpDir.path}/support'));
      await store.ensureDirectories();
      db = AppDatabase(NativeDatabase.memory(), deviceId: 'test-device-ui');
      await seedIfNeeded(db, now: DateTime(2026, 12, 1));

      // 登录前的本机两笔账：一笔挂在「我」，一笔挂在「她」。
      final ledger = (await db.select(db.ledgers).get()).first;
      final cats = await db.select(db.categories).get();
      final milkTea = cats.firstWhere((c) => c.name == '奶茶' && c.kind == CategoryKind.expense);
      final members = await MemberRepository(db).getMembers();
      final me = members.firstWhere((m) => m.isDefault);
      final her = members.firstWhere((m) => !m.isDefault);
      final now = DateTime.now();
      final occurred = DateTime(now.year, now.month, 15, 12);
      final billRepo = BillRepository(db);
      await billRepo.createBill(
        ledgerId: ledger.id,
        type: BillType.expense,
        amountCents: 1200,
        categoryId: milkTea.id,
        account: '微信支付',
        occurredAt: occurred,
        merchant: '我记的账',
        title: '我记的账',
        memberId: me.id,
      );
      await billRepo.createBill(
        ledgerId: ledger.id,
        type: BillType.expense,
        amountCents: 3400,
        categoryId: milkTea.id,
        account: '微信支付',
        occurredAt: occurred,
        merchant: '她记的账',
        title: '她记的账',
        memberId: her.id,
      );
    });

    final container = ProviderContainer(
      overrides: [
        sharedPreferencesProvider.overrideWithValue(prefs),
        appDatabaseProvider.overrideWithValue(db),
        mediaStoreProvider.overrideWithValue(store),
        syncApiFactoryProvider.overrideWithValue(factory),
        serverAccountProvider.overrideWithValue(
          ServerAccount(prefs: prefs, secrets: MemorySecretStore(), apiFactory: factory),
        ),
      ],
    );
    addTearDown(() async {
      container.dispose();
      await db.close();
      if (tmpDir.existsSync()) {
        try {
          tmpDir.deleteSync(recursive: true);
        } catch (_) {}
      }
    });

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const ChengtuanApp(),
      ),
    );
    await tester.pumpAndSettle(const Duration(milliseconds: 100));
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 120)));
    await tester.pumpAndSettle(const Duration(milliseconds: 100));

    final service = container.read(syncServiceProvider);
    await service.init();
    final router = container.read(appRouterProvider);

    // 未登录：主页有同步状态点，卡片按本机成员名显示「我记 / 她记」。
    expect(find.byKey(const ValueKey('home-sync-dot')), findsOneWidget);
    expect(find.text('我记的账'), findsOneWidget);
    expect(find.text('她记的账'), findsOneWidget);
    expect(find.text('我记'), findsOneWidget);
    expect(find.text('她记'), findsOneWidget);

    // 进入「服务器同步」：表单齐全；开源版不预置个人服务器地址，需要用户填写。
    router.push(AppRoutes.account);
    await tester.pumpAndSettle();
    expect(find.byType(AccountPage), findsOneWidget);
    expect(find.byKey(const ValueKey('sync-server-field')), findsOneWidget);
    expect(find.byKey(const ValueKey('sync-username-field')), findsOneWidget);
    expect(find.byKey(const ValueKey('sync-password-field')), findsOneWidget);
    expect(find.byKey(const ValueKey('sync-login-button')), findsOneWidget);

    await tester.enterText(find.byKey(const ValueKey('sync-server-field')), 'https://ledger.test');
    await tester.enterText(find.byKey(const ValueKey('sync-username-field')), 'demo');
    await tester.enterText(find.byKey(const ValueKey('sync-password-field')), 'wrong-pass');
    await tester.pump();
    await tapKey(tester, 'sync-login-button');
    await _pumpUntil(tester, () => find.text('用户名或密码不正确').evaluate().isNotEmpty);
    expect(service.loggedIn, isFalse);

    await tester.enterText(find.byKey(const ValueKey('sync-password-field')), 'demo-pass');
    await tester.pump();
    await tapKey(tester, 'sync-login-button');
    final account = container.read(serverAccountProvider);
    await _pumpUntil(tester, () => account.signedIn);
    expect(service.loggedIn, isFalse, reason: '登录账号不会让这本账开始上传');
    expect(backend.pushCalls, 0);
    router.push(AppRoutes.account);
    await tester.pumpAndSettle();
    expect(find.text('Demo'), findsOneWidget);
    expect(key('sync-logout-button'), findsOneWidget);

    unawaited(service.login(serverUrl: 'https://ledger.test', username: 'demo', password: 'demo-pass'));
    await _pumpUntil(tester, () => service.loggedIn && !service.syncing && service.state == SyncState.idle);
    expect(service.memberUuid, 'member-demo');
    expect(service.pendingCount, 0);

    // 回主页：本机两笔账仍在；「我」显示为我记，「她」显示为对方的显示名「小团记」。
    router.go(AppRoutes.home);
    await tester.pumpAndSettle();
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 150)));
    await tester.pumpAndSettle();
    expect(find.text('我记的账'), findsOneWidget);
    expect(find.text('她记的账'), findsOneWidget);
    expect(find.text('我记'), findsOneWidget);
    expect(find.text('小团记'), findsOneWidget);
    expect(find.text('她记'), findsNothing);
    expect(find.byKey(const ValueKey('home-sync-dot')), findsOneWidget);

    // 退出登录：本地账单与成员都保留。
    router.push(AppRoutes.account);
    await tester.pumpAndSettle();
    await tapKey(tester, 'sync-logout-button');
    expect(find.textContaining('本机的账单和图片都还在'), findsOneWidget);
    await tapKey(tester, 'confirm-ok');
    await _pumpUntil(tester, () => !service.loggedIn);
    expect(service.state, SyncState.unauthorized);
    expect(service.isServerLedger, isTrue, reason: '还是服务器的账本，重新登录就接着同步');
    expect(key('sync-login-button'), findsOneWidget);
    final bills = (await db.select(db.bills).get()).where((b) => b.deletedAt == null).toList();
    expect(bills.length, 2);
    final members = await MemberRepository(db).getMembers();
    expect(members.map((m) => m.uuid).toSet(), {'member-demo', 'member-xiaotuan'});
  });
}
