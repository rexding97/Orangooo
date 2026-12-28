import 'package:chengtuan_ledger/core/services/app_info_service.dart';
import 'package:chengtuan_ledger/core/router/app_router.dart';
import 'package:chengtuan_ledger/core/theme/theme_controller.dart';
import 'package:chengtuan_ledger/data/ledgers/ledger_contracts.dart';
import 'package:chengtuan_ledger/data/ledgers/ledger_providers.dart';
import 'package:chengtuan_ledger/features/ledgers/ledger_settings_page.dart';
import 'package:chengtuan_ledger/features/ledgers/ledger_widgets.dart' show BodyText;
import 'package:chengtuan_ledger/features/ledgers/new_ledger_page.dart';
import 'package:chengtuan_ledger/features/settings/account_page.dart';
import 'package:chengtuan_ledger/features/settings/settings_page.dart';
import 'package:chengtuan_ledger/p2p/p2p_contracts.dart';
import 'package:chengtuan_ledger/sync/server_account.dart';
import 'package:chengtuan_ledger/sync/server_ledgers.dart';
import 'package:chengtuan_ledger/sync/sync_backend.dart';
import 'package:chengtuan_ledger/sync/sync_models.dart';
import 'package:chengtuan_ledger/sync/sync_service.dart';
import 'package:chengtuan_ledger/sync/sync_providers.dart';
import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'ledger_ui_fakes.dart';
import 'sync_test_helpers.dart';
import 'test_fonts.dart';

class _Remote extends ServerLedgers {
  _Remote(this.fake, this.account) : super(manager: fake, remote: () => account.remote);

  final FakeLedgerManager fake;
  final ServerAccount account;
  final List<String> calls = [];
  int members = 1;
  Object? error;

  @override
  Future<LocalLedger> create(String name, {bool activate = true}) async {
    calls.add('create $name');
    if (error != null) throw error!;
    return fake.create(name: name, mode: LedgerMode.server);
  }

  @override
  Future<LedgerSummary> find(String ledgerUuid) async => LedgerSummary(
    uuid: ledgerUuid,
    name: '公司',
    memberUuid: 'm',
    role: 'owner',
    memberCount: members,
    active: false,
  );

  @override
  Future<void> remove(LedgerSummary ledger) async {
    calls.add('remove ${ledger.uuid}');
    if (error != null) throw error!;
  }
}

/// 服务器恢复过，同意之后有两条采用了服务器的版本。
class _HandoffSync extends ChangeNotifier implements SyncService {
  final List<String> calls = [];

  @override
  Future<int> resumeHandoff({bool acceptRestored = false}) async {
    calls.add('resume $acceptRestored');
    if (!acceptRestored) throw const HandoffRestoredException();
    return 2;
  }

  @override
  Future<void> syncNow() async => calls.add('sync');

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  setUpAll(() async {
    driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
    await loadTestFonts();
  });

  late FakeSyncBackend server;
  late FakeLedgerManager manager;
  late ServerAccount account;
  late _Remote remote;
  late FakeConverter converter;
  setUp(() => server = FakeSyncBackend());

  Future<void> signIn(WidgetTester tester, {bool login = true}) async => account = (await tester.runAsync(
    () => testAccount(FakeSyncApiFactory(server), user: login ? 'demo' : null),
  ))!;

  group('账本设置', () {
    Future<void> open(
      WidgetTester tester,
      List<LocalLedger> ledgers, {
      String? visit,
      FakeP2pLedger? p2p,
      FakeP2pLedger? conflicts,
      SyncService? sync,
      double textScale = 1,
      Size size = const Size(390, 2400),
      String theme = 'cream-strawberry',
    }) async {
      await signIn(tester);
      manager = FakeLedgerManager(ledgers);
      if (visit != null) await manager.visit(visit);
      manager.calls.clear();
      remote = _Remote(manager, account);
      final mode = ledgers.firstWhere((l) => l.localId == (visit ?? ledgers.first.localId)).mode;
      await pumpLedgerPage(
        tester,
        const LedgerSettingsPage(),
        textScale: textScale,
        size: size,
        themeId: theme,
        overrides: [
          ledgerManagerProvider.overrideWithValue(manager),
          syncBackendProvider.overrideWithValue(
            FakeBackend(mode, status: const SyncStatus(phase: SyncPhase.idle)),
          ),
          p2pLedgerServiceProvider.overrideWithValue(p2p),
          conflictSourceProvider.overrideWithValue(conflicts ?? p2p ?? FakeP2pLedger()),
          serverAccountProvider.overrideWithValue(account),
          serverLedgersProvider.overrideWithValue(remote),
          ledgerConverterProvider.overrideWithValue(converter = FakeConverter()..manager = manager),
          syncServiceProvider.overrideWithValue(sync ?? _HandoffSync()),
        ],
      );
    }

    testWidgets('正在用的仅本机账本：没有设备和邀请；不能删；配置宫格在「我的」页上，这里不重复', (tester) async {
      await open(tester, [testLedger('a', '日常')]);
      expect(find.text('同步与更多'), findsOneWidget);
      for (final id in ['settings-sync-mode', 'mode-import', 'settings-clear-demo', 'ledger-rename']) {
        expect(key(id), findsOneWidget, reason: id);
      }
      for (final id in [
        'ledger-use', 'mode-devices', 'mode-conflicts', 'ledger-share-button', 'ledger-remove-remote',
        'settings-categories', 'settings-accounts', 'settings-backup',
      ]) {
        expect(key(id), findsNothing, reason: id);
      }
      await tapKey(tester, 'ledger-delete');
      expect(find.textContaining('先到「我的账本」切换到别的账本'), findsOneWidget);
      await tapKey(tester, 'ledger-rename');
      await tester.enterText(key('name-field'), '每天');
      await tester.pump();
      await tapKey(tester, 'name-ok');
      expect(manager.calls, ['rename a 每天']);
      expect(find.text('每天'), findsWidgets);
    });

    testWidgets('直连账本才有设备和冲突记录', (tester) async {
      await open(
        tester,
        [testLedger('a', '家', mode: LedgerMode.p2p)],
        p2p: FakeP2pLedger(devices: [testDevice('x', '我的', self: true)]),
      );
      expect(key('mode-devices'), findsOneWidget);
      expect(key('ledger-share-button'), findsNothing);
      await tapKey(tester, 'mode-conflicts');
      expect(find.text('→ ${AppRoutes.p2pConflicts}'), findsOneWidget);
    });

    testWidgets('服务器账本平时没有冲突记录这一行，有了才显示', (tester) async {
      final ledger = [testLedger('a', '家', mode: LedgerMode.server, uuid: 'home')];
      await open(tester, ledger);
      expect(key('mode-conflicts'), findsNothing);
      await open(
        tester,
        ledger,
        conflicts: FakeP2pLedger(conflicts: [
          ConflictEntry(
            id: 1, table: 'bills', rowUuid: 'b', lost: const {'amount': 1}, kept: const {'amount': 2},
            lostDeviceName: '本机', createdAt: DateTime(2026, 12, 1), state: ConflictState.fresh,
          ),
        ]),
      );
      expect(find.textContaining('有 1 条新的'), findsOneWidget);
    });

    testWidgets('等待核对：服务器恢复过要先问；接不回去可以改成仅本机', (tester) async {
      final waiting = [
        testLedger('a', '日常'),
        testLedger('b', '家', mode: LedgerMode.server, uuid: 'home', state: LedgerState.handoff),
      ];
      final sync = _HandoffSync();
      await open(tester, waiting, visit: 'b', sync: sync);
      expect(key('ledger-delete'), findsNothing);
      await tester.tap(find.text('核对并恢复同步'));
      await settle(tester);
      expect(find.text('服务器上的数据恢复过'), findsOneWidget);
      await tapKey(tester, 'confirm-cancel');
      expect(sync.calls, ['resume false']);
      expect(manager.calls, isEmpty, reason: '没同意就保持只读');
      await tester.tap(find.text('核对并恢复同步'));
      await settle(tester);
      await tapKey(tester, 'confirm-ok');
      expect(sync.calls.sublist(1), ['resume false', 'resume true', 'sync']);
      expect(find.textContaining('有 2 条在别的手机上改得更晚'), findsOneWidget);

      for (final (mode, text) in [
        (LedgerMode.server, '服务器上原来的账本不受影响'),
        (LedgerMode.p2p, '其他设备上的账本不受影响'),
      ]) {
        await open(tester, [
          testLedger('a', '日常'),
          testLedger('b', '家', mode: mode, state: LedgerState.handoff),
        ], visit: 'b');
        await tapKey(tester, 'ledger-release');
        expect(find.textContaining(text), findsOneWidget);
        await tapKey(tester, 'confirm-ok');
        expect(converter.calls, ['release b']);
      }
    });

    testWidgets('从别的账本进来：说明不影响正在用的；切换、返回、删除', (tester) async {
      final both = [testLedger('a', '日常'), testLedger('b', '旧账')];
      await open(tester, both, visit: 'b');
      expect(find.textContaining('平时记账用的还是原来那本'), findsOneWidget);
      await tapKey(tester, 'ledger-delete');
      expect(find.textContaining('都找不回来'), findsOneWidget);
      await tapKey(tester, 'confirm-cancel');
      expect(manager.calls, isEmpty);
      await tester.tap(find.byTooltip('返回'));
      await settle(tester);
      expect(manager.calls, ['closeVisit']);

      await open(tester, both, visit: 'b');
      manager.error = StateError('SqliteException(14)');
      await tapKey(tester, 'ledger-use');
      expect(find.textContaining('切换失败，请重试'), findsOneWidget);
      expect(find.textContaining('Sqlite'), findsNothing);
      manager.error = null;
      await tapKey(tester, 'ledger-use');
      expect(manager.calls.last, 'activate b');
      expect(manager.current.localId, 'b');
    });

    testWidgets('删除本机账本：先回到平时用的，再删；各种方式说清后果', (tester) async {
      final all = [
        testLedger('a', '日常'),
        testLedger('b', '旧账'),
        testLedger('c', '家庭', mode: LedgerMode.p2p),
        testLedger('d', '公司', mode: LedgerMode.server, uuid: 'work'),
      ];
      for (final (id, text) in [('c', '其他手机上的不受影响'), ('d', '服务器上的账本还在'), ('b', '都找不回来')]) {
        await open(tester, all, visit: id);
        await tapKey(tester, 'ledger-delete');
        expect(find.textContaining(text), findsOneWidget);
        await tapKey(tester, 'confirm-ok');
        expect(manager.calls, ['closeVisit', 'delete $id']);
        expect(remote.calls, isEmpty, reason: '不动服务器上的');
      }
    });

    testWidgets('从服务器删除或退出：按人数说清；失败时本机这份还在', (tester) async {
      final all = [testLedger('a', '日常'), testLedger('d', '公司', mode: LedgerMode.server, uuid: 'work')];
      await open(tester, all, visit: 'd');
      await tapKey(tester, 'ledger-remove-remote');
      expect(find.textContaining('只有你在用'), findsOneWidget);
      expect(find.textContaining('保留 14 天'), findsOneWidget);
      await tapKey(tester, 'confirm-cancel');
      remote
        ..members = 3
        ..error = const SyncException('网络断了');
      await tapKey(tester, 'ledger-remove-remote');
      expect(find.textContaining('其他 2 位成员照常使用'), findsOneWidget);
      await tapKey(tester, 'confirm-ok');
      expect(manager.calls, isEmpty, reason: '服务器上没成功，本机不能删');
      remote.error = null;
      await tapKey(tester, 'ledger-remove-remote');
      await tapKey(tester, 'confirm-ok');
      expect(remote.calls.last, 'remove work');
      expect(manager.calls, ['closeVisit', 'delete d']);
    });

    testWidgets('没传完、没转完的不能改名；转化没完成可以放弃', (tester) async {
      await open(tester, [
        testLedger('a', '日常'),
        testLedger('b', '加入中', mode: LedgerMode.p2p, state: LedgerState.joining),
      ], visit: 'b');
      expect(key('ledger-rename'), findsNothing);
      expect(key('ledger-use'), findsNothing);
      expect(key('settings-categories'), findsNothing);
      expect(key('ledger-delete'), findsOneWidget);

      await open(tester, [testLedger('a', '日常'), testLedger('b', '家', state: LedgerState.converting)], visit: 'b');
      expect(key('ledger-rename'), findsNothing);
      expect(key('ledger-delete'), findsNothing, reason: '先放弃转化');
      await tapKey(tester, 'ledger-abandon');
      await tapKey(tester, 'confirm-ok');
      expect(find.text('上次转化没有完成'), findsNothing);
      expect(key('ledger-rename'), findsOneWidget);
    });

    testWidgets('深色、大字体、小屏不溢出', (tester) async {
      await open(
        tester,
        [testLedger('a', '日常'), testLedger('b', '一个名字特别特别长的家庭日常账本', mode: LedgerMode.p2p)],
        visit: 'b',
        p2p: FakeP2pLedger(devices: [testDevice('x', '我的', self: true)]),
        textScale: 2,
        size: const Size(320, 568),
        theme: 'starlight-cocoa',
      );
      await expectScrollsClean(tester);
    });
  });

  group('新建账本', () {
    late FakeNode node;
    late List<String?> next;

    Future<void> open(
      WidgetTester tester, {
      bool login = false,
      double textScale = 1,
      Size size = const Size(390, 1800),
      String theme = 'cream-strawberry',
    }) async {
      await signIn(tester, login: login);
      manager = FakeLedgerManager([testLedger('a', '日常')]);
      remote = _Remote(manager, account);
      next = [];
      await pumpLedgerPage(
        tester,
        const NewLedgerPage(),
        textScale: textScale,
        size: size,
        themeId: theme,
        overrides: [
          ledgerManagerProvider.overrideWithValue(manager),
          serverAccountProvider.overrideWithValue(account),
          serverLedgersProvider.overrideWithValue(remote),
          p2pNodeServiceProvider.overrideWithValue(node),
          openAfterSwitchProvider.overrideWithValue(next.add),
        ],
      );
    }

    setUp(() => node = FakeNode());

    testWidgets('仅本机：填名字就能建，建好切换过去', (tester) async {
      await open(tester);
      expect(find.text('不需要账号，也不用联网'), findsOneWidget);
      await tapKey(tester, 'new-ledger-create');
      expect(manager.calls, isEmpty, reason: '还没填名字');
      await tester.enterText(key('new-ledger-name'), ' 旅行 ');
      await tester.pump();
      await tapKey(tester, 'new-ledger-create');
      expect(manager.calls, ['create 旅行 local ready seed=true', 'activate new']);
      expect(next, [null]);
    });

    testWidgets('服务器同步：没登录不能建；登录了但连不上也不能建，恢复后可以', (tester) async {
      await open(tester);
      await tester.enterText(key('new-ledger-name'), '家');
      await tapKey(tester, 'new-ledger-server');
      expect(find.textContaining('要先登录'), findsOneWidget);
      await tapKey(tester, 'new-ledger-create');
      expect(manager.calls, isEmpty);
      await tapKey(tester, 'new-ledger-login');
      expect(find.text('→ ${AppRoutes.account}'), findsOneWidget);

      await tester.pumpWidget(const SizedBox());
      await open(tester, login: true);
      server.online = false;
      server.listError = const SyncOfflineException('连不上');
      await tester.enterText(key('new-ledger-name'), '家');
      await tapKey(tester, 'new-ledger-server');
      expect(key('new-ledger-recheck'), findsOneWidget);
      await tapKey(tester, 'new-ledger-create');
      expect(remote.calls, isEmpty);
      server.listError = null;
      await tapKey(tester, 'new-ledger-recheck');
      expect(find.text('服务器连得上'), findsOneWidget);
      remote.error = const SyncException('名字太长');
      await tapKey(tester, 'new-ledger-create');
      expect(find.textContaining('名字太长'), findsOneWidget);
      expect(manager.calls, isEmpty);
      remote.error = null;
      await tapKey(tester, 'new-ledger-create');
      expect(remote.calls.last, 'create 家');
      expect(manager.calls.last, 'activate new');
      expect(next, [AppRoutes.ledgerSettings]);
    });

    testWidgets('设备直连：缺发现服务、后台没设好只提醒，不拦着；设好了就不提', (tester) async {
      await open(tester);
      await tester.enterText(key('new-ledger-name'), '家');
      await tapKey(tester, 'new-ledger-p2p');
      expect(find.textContaining('没填发现服务'), findsOneWidget);
      expect(key('new-ledger-p2p-settings'), findsOneWidget);
      await tapKey(tester, 'new-ledger-create');
      expect(manager.calls, ['create 家 p2p ready seed=true', 'activate new']);
      expect(next, [AppRoutes.p2pDevices]);

      node = FakeNode(
        settings: const P2pSettings(signalUrl: 'https://signal.example.com', keepAlive: true),
        notificationAllowed: true,
        batteryUnrestricted: true,
      );
      await tester.pumpWidget(const SizedBox());
      await open(tester);
      await tapKey(tester, 'new-ledger-p2p');
      expect(find.text('后台同步已设好'), findsOneWidget);
      expect(key('new-ledger-p2p-settings'), findsNothing);
    });

    testWidgets('深色、大字体、小屏不溢出', (tester) async {
      await open(tester, textScale: 2, size: const Size(320, 568), theme: 'starlight-cocoa');
      await tapKey(tester, 'new-ledger-p2p');
      await expectScrollsClean(tester);
    });
  });

  group('「我的」页', () {
    Future<void> open(
      WidgetTester tester,
      LocalLedger ledger, {
      FakeP2pLedger? p2p,
      double textScale = 1,
      Size size = const Size(390, 2400),
      String theme = 'cream-strawberry',
      bool newAppInstalled = false,
    }) async {
      await signIn(tester);
      SharedPreferences.setMockInitialValues({});
      final prefs = (await tester.runAsync(SharedPreferences.getInstance))!;
      await pumpLedgerPage(
        tester,
        const SettingsPage(),
        textScale: textScale,
        size: size,
        themeId: theme,
        overrides: [
          sharedPreferencesProvider.overrideWithValue(prefs),
          ledgerManagerProvider.overrideWithValue(FakeLedgerManager([ledger])),
          syncBackendProvider.overrideWithValue(
            FakeBackend(ledger.mode, status: const SyncStatus(phase: SyncPhase.idle)),
          ),
          p2pLedgerServiceProvider.overrideWithValue(p2p),
          serverAccountProvider.overrideWithValue(account),
          migrationReadyProvider.overrideWith((ref) async => newAppInstalled),
        ],
      );
    }

    testWidgets('「迁移到新版」平时不显示，手机上装了独立新版才出现', (tester) async {
      await open(tester, testLedger('a', '日常'));
      expect(key('settings-migrate'), findsNothing);
      await tester.pumpWidget(const SizedBox());
      await open(tester, testLedger('a', '日常'), newAppInstalled: true);
      expect(key('settings-migrate'), findsOneWidget);
    });

    testWidgets('这本账的配置直接摆在页面上，不用点进账本；通用配置另成一块', (tester) async {
      await open(tester, testLedger('a', '日常'));
      expect(find.text('账本配置'), findsOneWidget);
      expect(find.text('只对「日常」生效'), findsOneWidget);
      expect(find.text('通用配置'), findsOneWidget);
      for (final id in [
        'settings-current-ledger', 'settings-categories', 'settings-accounts',
        'settings-tags', 'settings-budget', 'settings-recurring', 'settings-reimbursement', 'settings-savings',
        'settings-items', 'settings-ai', 'settings-import-file', 'settings-backup', 'settings-ledger-more',
        'settings-account', 'settings-p2p', 'settings-screenshot-capture',
        'settings-ai-channel', 'settings-about',
      ]) {
        expect(key(id), findsOneWidget, reason: id);
      }
      // 账本配置排在通用配置上面。
      expect(
        tester.getTopLeft(key('settings-backup')).dy,
        lessThan(tester.getTopLeft(key('settings-account')).dy),
      );
      await tapKey(tester, 'settings-accounts');
      expect(find.text('→ ${AppRoutes.settingsAccounts}'), findsOneWidget);
    });

    testWidgets('「我的账本」只有最上面的卡片一个入口', (tester) async {
      await open(tester, testLedger('a', '日常'));
      expect(key('settings-my-ledgers'), findsNothing);
      expect(find.text('我的账本'), findsOneWidget);
      await tapKey(tester, 'settings-current-ledger');
      expect(find.text('→ ${AppRoutes.ledgersMine}'), findsOneWidget);
    });

    testWidgets('同步方式、邀请、冲突记录不占「我的」页，收在「同步与更多」里；直连账本多一个设备', (tester) async {
      await open(tester, testLedger('a', '家', mode: LedgerMode.p2p), p2p: FakeP2pLedger());
      for (final id in ['settings-sync-mode', 'mode-conflicts', 'ledger-share-button']) {
        expect(key(id), findsNothing, reason: id);
      }
      expect(key('mode-devices'), findsOneWidget, reason: '直连账本加设备常用，直接放在宫格里');
      expect(find.textContaining('设备直连 · 已同步'), findsOneWidget, reason: '同步状态在头部看得到');
      await tapKey(tester, 'settings-ledger-more');
      expect(find.text('→ ${AppRoutes.ledgerSettings}'), findsOneWidget);
    });

    double top(WidgetTester tester, String id) => tester.getTopLeft(key(id)).dy;

    testWidgets('宫格平时一行 4 个', (tester) async {
      await open(tester, testLedger('a', '日常'));
      expect(top(tester, 'settings-categories'), top(tester, 'settings-budget'));
      expect(top(tester, 'settings-recurring'), greaterThan(top(tester, 'settings-budget')));
    });

    testWidgets('深色、小屏、大字体：宫格自动变成一行 2 个，整页不溢出', (tester) async {
      await open(
        tester,
        testLedger('a', '名字特别特别长的一本家庭共同账本', mode: LedgerMode.p2p),
        p2p: FakeP2pLedger(),
        textScale: 2,
        size: const Size(320, 568),
        theme: 'starlight-cocoa',
      );
      expect(top(tester, 'settings-categories'), top(tester, 'settings-accounts'));
      expect(top(tester, 'settings-tags'), greaterThan(top(tester, 'settings-accounts')));
      await expectScrollsClean(tester);
    });
  });

  testWidgets('账号页：过期有提示并填好用户名；注册多一栏；大字体小屏不溢出', (tester) async {
    await signIn(tester);
    server.tokens.clear();
    account.reportExpired(account.credentials!.token);
    await pumpLedgerPage(
      tester,
      const AccountPage(),
      textScale: 2,
      size: const Size(320, 568),
      themeId: 'starlight-cocoa',
      overrides: [serverAccountProvider.overrideWithValue(account)],
    );
    expect(find.textContaining('登录已过期'), findsOneWidget);
    expect(find.text('demo'), findsOneWidget);
    await expectScrollsClean(tester);
    await tester.scrollUntilVisible(key('sync-register-button'), -100, scrollable: find.byType(Scrollable).first);
    await tapKey(tester, 'sync-register-button');
    await tester.scrollUntilVisible(key('register-display-field'), -100, scrollable: find.byType(Scrollable).first);
    expect(tester.takeException(), isNull);
  });

  group('作者的同步服务', () {
    const builtIn = 'https://ledger.test';
    Future<void> open(WidgetTester tester, {String url = builtIn}) => pumpLedgerPage(
      tester,
      const AccountPage(),
      overrides: [
        serverAccountProvider.overrideWithValue(account),
        syncApiFactoryProvider.overrideWithValue(FakeSyncApiFactory(server)),
        builtInServerUrlProvider.overrideWithValue(url),
      ],
    );
    Future<void> settle(WidgetTester tester) async {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 30)));
      await tester.pumpAndSettle();
    }

    testWidgets('没登录：不显示地址，说明是作者自费、主要供试用，给联系和捐赠入口；直接登录到作者的服务', (tester) async {
      await signIn(tester, login: false);
      await open(tester);
      await settle(tester);
      expect(key('sync-server-field'), findsNothing);
      expect(find.textContaining('ledger.test'), findsNothing);
      expect(key('account-built-in'), findsOneWidget);
      expect(find.textContaining('作者自费'), findsOneWidget);
      expect(find.textContaining('会存在作者的服务器上'), findsOneWidget);
      expect(find.textContaining('主要供试用'), findsOneWidget);
      expect(find.textContaining('请自己部署服务，或者联系作者'), findsOneWidget);
      expect(key('account-contact'), findsOneWidget);
      expect(key('account-plan'), findsNothing, reason: '没登录时没有自己的用量');
      await tester.scrollUntilVisible(key('account-donate'), 150, scrollable: find.byType(Scrollable).first);
      await tapKey(tester, 'account-donate');
      expect(find.text('请作者喝杯奶茶'), findsWidgets);
      await tester.tapAt(const Offset(10, 10));
      await tester.pumpAndSettle();

      await tester.scrollUntilVisible(key('sync-username-field'), -150, scrollable: find.byType(Scrollable).first);
      await tester.enterText(key('sync-username-field'), 'demo');
      await tester.enterText(key('sync-password-field'), 'demo-pass');
      await tester.pump();
      await tapKey(tester, 'sync-login-button');
      await settle(tester);
      expect(account.credentials?.serverUrl, builtIn);
    });

    testWidgets('要邀请码的服务：注册多一栏，不填不能注册，填错有提示，填对注册成功', (tester) async {
      server.plan = const ServerPlan(hosted: true, inviteRequired: true);
      server.registerInvite = 'ABCDE23456';
      await signIn(tester, login: false);
      await open(tester);
      await settle(tester);
      expect(find.textContaining('现在注册需要邀请码'), findsOneWidget);
      expect(key('register-invite-field'), findsNothing, reason: '登录不用邀请码');
      await tapKey(tester, 'sync-register-button');
      expect(key('register-invite-field'), findsOneWidget);
      await tester.enterText(key('sync-username-field'), 'newbie');
      await tester.enterText(key('sync-password-field'), 'pw-123456');
      await tester.pump();
      await tapKey(tester, 'sync-login-button');
      await settle(tester);
      expect(account.credentials, isNull, reason: '没填邀请码时按钮不可用');

      await tester.enterText(key('register-invite-field'), 'WRONG');
      await tester.pump();
      await tapKey(tester, 'sync-login-button');
      await settle(tester);
      expect(find.textContaining('邀请码不对'), findsOneWidget);

      await tester.enterText(key('register-invite-field'), 'ABCDE23456');
      await tester.pump();
      await tapKey(tester, 'sync-login-button');
      await settle(tester);
      expect(account.credentials?.username, 'newbie');
    });

    testWidgets('登录后：服务器写「作者的同步服务」，显示等级和今天的额度', (tester) async {
      server.plan = const ServerPlan(
        hosted: true,
        notice: '这个服务由开发者自费维持。',
        tierName: '普通',
        aiUsed: 123000,
        aiLimit: 200000,
        aiShared: true,
        storageUsed: 5 << 20,
        storageLimit: 200 << 20,
      );
      await signIn(tester);
      await open(tester);
      await settle(tester);
      expect(find.textContaining('ledger.test'), findsNothing);
      expect(find.textContaining('服务器：作者的同步服务'), findsOneWidget);
      final plan = tester.widget<BodyText>(key('account-plan')).text;
      expect(plan, contains('等级：普通'));
      expect(plan, contains('已用 12.3 万 / 20 万（同等级的所有人合用）'));
      expect(plan, contains('图片空间：已用 5.0 MB / 200 MB'));
      expect(find.textContaining('这个服务由开发者自费维持。'), findsOneWidget);
      expect(key('account-donate'), findsOneWidget);
    });

    testWidgets('可以改用自己的服务器，再换回来；上次登录的是别的服务器就直接显示地址', (tester) async {
      await signIn(tester, login: false);
      await open(tester);
      await settle(tester);
      await tester.scrollUntilVisible(key('account-switch-server'), 150, scrollable: find.byType(Scrollable).first);
      await tapKey(tester, 'account-switch-server');
      expect(key('sync-server-field'), findsOneWidget);
      expect(find.textContaining('作者自费'), findsNothing);
      await tester.scrollUntilVisible(key('account-switch-server'), 150, scrollable: find.byType(Scrollable).first);
      await tapKey(tester, 'account-switch-server');
      expect(key('sync-server-field'), findsNothing);

      // 上次登录的是自己的服务器。
      await signIn(tester);
      await tester.runAsync(account.signOut);
      await open(tester, url: 'https://other.test');
      await settle(tester);
      expect(key('sync-server-field'), findsOneWidget);
      expect(find.text('https://ledger.test'), findsOneWidget);
    });

    testWidgets('别人公开的服务器：显示它的说明和支持链接，不冒充自带的', (tester) async {
      server.plan = const ServerPlan(hosted: true, notice: '小区互助服务器', donateUrl: 'https://example.com/d', tierName: '成员');
      await signIn(tester);
      await open(tester, url: '');
      await settle(tester);
      expect(find.textContaining('服务器：https://ledger.test'), findsOneWidget);
      expect(find.text('小区互助服务器'), findsOneWidget);
      expect(find.text('支持这台服务器'), findsOneWidget);
      expect(find.text('请作者喝杯奶茶'), findsNothing);
      expect(tester.widget<BodyText>(key('account-plan')).text, contains('AI 额度：不限'));
    });

    testWidgets('深色、小屏、大字体不溢出', (tester) async {
      server.plan = const ServerPlan(hosted: true, tierName: '普通', aiLimit: 200000, aiShared: true, storageLimit: 1 << 30);
      await signIn(tester);
      await pumpLedgerPage(
        tester,
        const AccountPage(),
        textScale: 2,
        size: const Size(320, 568),
        themeId: 'starlight-cocoa',
        overrides: [
          serverAccountProvider.overrideWithValue(account),
          syncApiFactoryProvider.overrideWithValue(FakeSyncApiFactory(server)),
          builtInServerUrlProvider.overrideWithValue(builtIn),
        ],
      );
      await settle(tester);
      await expectScrollsClean(tester);
    });
  });
}
