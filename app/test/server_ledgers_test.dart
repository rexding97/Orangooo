import 'dart:io';

import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:chengtuan_ledger/data/database/app_database.dart';
import 'package:chengtuan_ledger/data/ledgers/ledger_contracts.dart';
import 'package:chengtuan_ledger/data/ledgers/ledger_providers.dart';
import 'package:chengtuan_ledger/data/media/media_store.dart';
import 'package:chengtuan_ledger/data/seed/seed_data.dart';
import 'package:chengtuan_ledger/features/ledgers/invite_code_dialog.dart';
import 'package:chengtuan_ledger/features/ledgers/my_ledgers_page.dart';
import 'package:chengtuan_ledger/sync/server_account.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:chengtuan_ledger/sync/server_backend.dart';
import 'package:chengtuan_ledger/sync/server_ledgers.dart';
import 'package:chengtuan_ledger/sync/sync_api.dart';
import 'package:chengtuan_ledger/sync/sync_models.dart';
import 'package:chengtuan_ledger/sync/sync_providers.dart';
import 'package:chengtuan_ledger/sync/sync_service.dart';
import 'package:material_ui/material_ui.dart';

import 'ledger_ui_fakes.dart';
import 'sync_test_helpers.dart';
import 'test_fonts.dart';

/// 服务器上的一本账。每页只给两条，好让下载分成多次请求。
class _Book extends FakeSyncBackend {
  _Book(String uuid, String name) : super(ledgerUuid: uuid, ledgerName: name);

  /// 第几次拉取时断网；null 表示不断。
  int? failAtPull;

  @override
  PullResult pull({required int since, int limit = 500}) {
    final failAt = failAtPull;
    if (failAt != null && pullCalls + 1 >= failAt) {
      pullCalls++;
      throw const SyncOfflineException('网络断了');
    }
    return super.pull(since: since, limit: limit < 2 ? limit : 2);
  }
}

/// 一个账号下有多本账的服务器，按请求里的账本编号分开存。
class _Server implements SyncApiFactory {
  final Map<String, _Book> books = {'home': _Book('home', '家')};
  final Map<String, String> invites = {};
  final List<String> calls = [];
  String active = 'home';

  /// 旧服务端：分享的总是账号的当前账本。
  bool old = false;

  _Book get home => books['home']!;

  _Book add(String uuid, String name) => books[uuid] = _Book(uuid, name);

  List<LedgerSummary> get list => [
    for (final b in books.values)
      LedgerSummary(
        uuid: b.ledgerUuid,
        name: b.ledgerName,
        memberUuid: 'member-demo',
        role: 'owner',
        memberCount: 1,
        active: b.ledgerUuid == active,
      ),
  ];

  @override
  SyncApiClient create({required String baseUrl, String? token}) => _Client(this, baseUrl, token);
}

class _Client extends FakeSyncApiClient implements LedgerScopedApi {
  _Client(this.server, String baseUrl, String? token) : super(backend: server.home, baseUrl: baseUrl, token: token);

  final _Server server;

  @override
  String? ledgerUuid;
  @override
  bool get ledgerConfirmed => true;

  @override
  FakeSyncBackend get backend => (server.books[ledgerUuid] ?? server.home)..tokens.addAll(server.home.tokens);

  LedgerSession _session(String uuid) {
    server.active = uuid;
    final book = server.books[uuid]!;
    return LedgerSession(
      username: 'demo',
      display: 'Demo',
      memberUuid: 'member-demo',
      ledgerUuid: uuid,
      ledgerName: book.ledgerName,
    );
  }

  @override
  Future<List<LedgerSummary>> listLedgers() async => server.list;

  @override
  Future<LedgerSession> createLedger(String name) async {
    server.calls.add('create $name');
    server.add('created', name);
    return _session('created');
  }

  @override
  Future<LedgerSession> switchLedger(String uuid) async {
    server.calls.add('switch $uuid');
    return _session(uuid);
  }

  @override
  Future<LedgerSession> joinLedger(String code) async {
    server.calls.add('join $code');
    final uuid = server.invites[code];
    if (uuid == null) throw const SyncException('invalid_invite', statusCode: 404);
    return _session(uuid);
  }

  @override
  Future<ShareLedgerResult> shareLedger() async =>
      ShareLedgerResult(code: 'ABCD-1234', ledgerUuid: server.old ? server.active : ledgerUuid!);

  @override
  Future<void> removeLedger(String uuid, {required bool leave}) async {
    if (uuid == server.active) throw const SyncException('ledger_active', statusCode: 409);
    server.calls.add('remove $uuid');
    server.books.remove(uuid);
  }
}

/// 新建的账本有真的数据库和真的同步服务，其余沿用假的。
class _Manager extends FakeLedgerManager {
  _Manager(this.home, this.server) : super([testLedger('a', '家', mode: LedgerMode.server, uuid: 'home')]) {
    runtimes['a'] = LedgerRuntime(
      localId: 'a',
      db: home.db,
      mediaStore: home.store,
      backendFactory: (_) => ServerBackend(home.service),
    );
  }

  final TestDevice home;
  final _Server server;
  final List<LedgerRuntime> made = [];

  @override
  Future<LocalLedger> create({
    required String name,
    required LedgerMode mode,
    String? ledgerUuid,
    LedgerState state = LedgerState.ready,
    bool seed = true,
  }) async {
    final ledger = await super.create(name: name, mode: mode, ledgerUuid: ledgerUuid, state: state, seed: seed);
    final db = AppDatabase(NativeDatabase.memory(), deviceId: 'device-new');
    if (seed) await seedIfNeeded(db, now: DateTime(2026, 12, 1));
    final store = MediaStore(Directory('${home.dir.path}/new${made.length}'));
    await store.ensureDirectories();
    final service = SyncService(
      db: db,
      mediaStore: store,
      prefs: home.service.prefs,
      apiFactory: server,
      enableAutoTriggers: false,
    );
    await service.init();
    made.add(
      runtimes[ledger.localId] = LedgerRuntime(
        localId: ledger.localId,
        db: db,
        mediaStore: store,
        backendFactory: (_) => ServerBackend(service),
      ),
    );
    return ledger;
  }

  Future<void> dispose_() async {
    for (final r in made) {
      await r.backend.stop();
      await r.db.close();
    }
  }
}

void main() {
  setUpAll(() async {
    // 两本账就是两个库，各开各的。
    driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
    await loadTestFonts();
  });

  late _Server server;
  late TestDevice home;
  late _Manager manager;
  late ServerAccount account;

  Future<void> prepare({bool login = true}) async {
    server = _Server();
    final base = await createTestDevice(server.home, 'home');
    final service = SyncService(
      db: base.db,
      mediaStore: base.store,
      prefs: base.service.prefs,
      apiFactory: server,
      enableAutoTriggers: false,
    );
    await service.init();
    home = TestDevice(name: 'home', dir: base.dir, store: base.store, db: base.db, service: service, factory: base.factory);
    account = await testAccount(server, user: login ? 'demo' : null, prefs: base.service.prefs);
    if (login) {
      await service.login(serverUrl: 'https://ledger.test', username: 'demo', password: 'demo-pass');
      await addTestBill(home, merchant: '家里的账', amountCents: 100, attachmentCount: 0);
      await service.syncNow();
    }
    manager = _Manager(home, server);
  }

  Future<void> cleanUp() async {
    await manager.dispose_();
    await home.dispose();
  }

  Future<List<String?>> bills(AppDatabase db) async =>
      [for (final b in await db.select(db.bills).get()) if (b.deletedAt == null) b.merchant];

  /// 服务器上已经有内容的一本账。
  _Book remoteTrip() {
    final trip = server.add('trip', '旅行');
    for (var i = 0; i < 5; i++) {
      trip.push([
        SyncRecord(
          table: 'tags',
          uuid: 'tag-$i',
          rev: 1,
          updatedAt: '2026-12-02T00:00:00.000Z',
          deviceId: 'other',
          data: {
            'created_at': '2026-12-02T00:00:00.000Z',
            'ledger_uuid': 'trip',
            'name': '标签$i',
            'color_slot': 0,
          },
        ),
      ]);
    }
    return trip;
  }

  Future<List<String>> tagNames(AppDatabase db) async => [for (final t in await db.select(db.tags).get()) t.name]..sort();

  group('ServerLedgers', () {
    setUp(prepare);
    tearDown(cleanUp);

    ServerLedgers ledgers() => ServerLedgers(manager: manager, remote: () => home.service.remoteForTest);

    Future<void> expectHomeUntouched() async {
      expect(await bills(home.db), ['家里的账']);
      expect(home.service.loggedIn, isTrue);
      expect(home.service.ledgerUuid, 'home');
    }

    test('新建：带默认分类传上去，接好以后才切换；原账本不变', () async {
      final ledger = await ledgers().create(' 宝宝 ');
      expect((ledger.name, ledger.ledgerUuid, ledger.state), ('宝宝', 'created', LedgerState.ready));
      expect(server.calls, ['create 宝宝']);
      expect(manager.calls, ['create 宝宝 server joining seed=true', 'state new ready', 'activate new']);
      expect(server.books['created']!.recordsForTable('categories'), isNotEmpty);
      final service = (manager.made.single.backend as ServerBackend).service;
      expect((service.ledgerUuid, service.username, service.pendingCount), ('created', 'demo', 0));
      expect(await bills(manager.made.single.db), isEmpty, reason: '不能带上别的账本的账单');
      expect(server.books['created']!.recordsForTable('bills'), isEmpty);
      await expectHomeUntouched();
    });

    test('加入：下载对方的数据，不往里塞默认分类；邀请码去掉空格', () async {
      final trip = remoteTrip();
      server.invites['CODE'] = 'trip';
      final ledger = await ledgers().join(' CODE ');
      expect(ledger.ledgerUuid, 'trip');
      expect(server.calls, ['join CODE']);
      expect(manager.calls, ['create 旅行 server joining seed=false', 'state new ready', 'activate new']);
      expect(await tagNames(manager.made.single.db), ['标签0', '标签1', '标签2', '标签3', '标签4']);
      expect(trip.recordsForTable('categories'), isEmpty);
      await expectHomeUntouched();
    });

    test('邀请码不对：什么都不建', () async {
      await expectLater(
        ledgers().join('BAD'),
        throwsA(isA<SyncException>().having((e) => e.message, 'message', contains('邀请码无效'))),
      );
      expect(manager.calls, isEmpty);
      await expectHomeUntouched();
    });

    test('打开本机已有的：直接切换，不再下载', () async {
      final trip = remoteTrip();
      manager.ledgers = [...manager.ledgers, testLedger('b', '旅行', mode: LedgerMode.server, uuid: 'trip')];
      final ledger = await ledgers().open(server.list.last);
      expect(ledger.localId, 'b');
      expect(manager.calls, ['activate b']);
      expect(trip.pullCalls, 0);

      server.invites['CODE'] = 'trip';
      manager.calls.clear();
      expect((await ledgers().join('CODE')).localId, 'b', reason: '加入已经有的也一样');
      expect(manager.calls, ['activate b']);
    });

    test('打开本机没有的：下载后切换；没下载完的和直连的同编号账本不算已有', () async {
      remoteTrip();
      manager.ledgers = [
        ...manager.ledgers,
        testLedger('half', '旅行', mode: LedgerMode.server, state: LedgerState.joining, uuid: 'trip'),
        testLedger('p2p', '旅行', mode: LedgerMode.p2p, uuid: 'trip'),
      ];
      final ledger = await ledgers().open(server.list.last);
      expect(ledger.localId, 'new');
      expect(server.calls, ['switch trip']);
      expect(manager.ledgers.map((l) => l.localId), isNot(contains('half')), reason: '残留的空账本先清掉');
      expect(manager.ledgers.map((l) => l.localId), contains('p2p'));
      expect(await tagNames(manager.made.single.db), hasLength(5));
      await expectHomeUntouched();
    });

    test('下载到一半断网：只删刚建的空库，不切换，原账本不变；之后能重下', () async {
      final trip = remoteTrip()..failAtPull = 3;
      await expectLater(ledgers().open(server.list.last), throwsA(isA<SyncException>()));
      expect(trip.pullCalls, 3, reason: '确实已经下载了一部分');
      expect(manager.calls, ['create 旅行 server joining seed=false', 'delete new']);
      expect([for (final l in manager.ledgers) l.localId], ['a']);
      expect(manager.active.localId, 'a');
      await expectHomeUntouched();

      trip.failAtPull = null;
      expect((await ledgers().open(server.list.last)).state, LedgerState.ready);
      expect(manager.active.localId, 'new');
    });
  });

  test('没登录：直接说明，不碰本机账本', () async {
    await prepare(login: false);
    addTearDown(cleanUp);
    final ledgers = ServerLedgers(manager: manager, remote: () => home.service.remoteForTest);
    for (final action in [() => ledgers.create('x'), () => ledgers.join('x')]) {
      await expectLater(
        action(),
        throwsA(isA<SyncException>().having((e) => e.message, 'message', contains('请先登录'))),
      );
    }
    expect(manager.calls, isEmpty);
    expect(server.calls, isEmpty);
  });

  group('页面', () {
    Future<void> open(WidgetTester tester, Widget page, {bool login = true, void Function()? before}) async {
      await tester.runAsync(() => prepare(login: login));
      addTearDown(() => tester.runAsync(cleanUp));
      before?.call();
      await pumpLedgerPage(
        tester,
        page,
        overrides: [
          ledgerManagerProvider.overrideWithValue(manager),
          serverAccountProvider.overrideWithValue(account),
          syncServiceProvider.overrideWithValue(home.service),
        ],
      );
      await settle(tester);
    }

    /// 下载要真的读写数据库，等它做完。平时十几轮，机器忙时见过五十多轮，上限留足。
    Future<void> work(WidgetTester tester, bool Function() done) async {
      for (var i = 0; i < 500 && !done(); i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
        await tester.pump();
      }
      expect(done(), isTrue, reason: '${manager.calls}');
      await settle(tester);
    }

    bool activated() => manager.calls.lastOrNull?.startsWith('activate') ?? false;

    bool asked() => key('confirm-ok').evaluate().isNotEmpty;

    testWidgets('我的账本：点没下载的先问做什么，下载完再问要不要切换', (tester) async {
      await open(tester, const MyLedgersPage(), before: remoteTrip);
      await tapKey(tester, 'remote-trip');
      await tapKey(tester, 'remote-download');
      expect(key('ledgers-busy'), findsOneWidget);
      expect(find.textContaining('请不要关闭 App'), findsOneWidget);
      await work(tester, asked);
      expect(manager.active.localId, 'a', reason: '还没同意切换');
      await tapKey(tester, 'confirm-ok');
      expect(manager.active.localId, 'new');
      expect(find.textContaining('已切换到「旅行」'), findsOneWidget);
      expect(key('remote-trip'), findsNothing);
      expect(key('ledgers-busy'), findsNothing);
    });

    testWidgets('我的账本：下载失败有说明，还能再点；没下载完的旧库不挡重新下载', (tester) async {
      late _Book trip;
      await open(
        tester,
        const MyLedgersPage(),
        before: () {
          trip = remoteTrip()..failAtPull = 2;
          manager.ledgers = [
            ...manager.ledgers,
            testLedger('half', '旅行', mode: LedgerMode.server, state: LedgerState.joining, uuid: 'trip'),
          ];
        },
      );
      expect(find.text('正在加入'), findsOneWidget);
      await tapKey(tester, 'remote-trip');
      await tapKey(tester, 'remote-download');
      await work(tester, () => manager.calls.contains('delete new'));
      expect(manager.active.localId, 'a');
      trip.failAtPull = null;
      await tapKey(tester, 'remote-trip');
      await tapKey(tester, 'remote-download');
      await work(tester, asked);
      await tapKey(tester, 'confirm-cancel');
      expect(manager.active.localId, 'a');
      expect(manager.ledgers.map((l) => l.localId), ['a', 'new']);
    });

    testWidgets('我的账本：已登录时直接输邀请码', (tester) async {
      await open(
        tester,
        const MyLedgersPage(),
        before: () {
          remoteTrip();
          server.invites['ABCD'] = 'trip';
        },
      );
      await tapKey(tester, 'ledger-join-code');
      await tester.enterText(key('name-field'), 'abcd');
      await tester.pump();
      await tapKey(tester, 'name-ok');
      await work(tester, activated);
      expect(server.calls, ['join ABCD']);
      expect(find.textContaining('已加入「旅行」'), findsOneWidget);
    });

    testWidgets('我的账本：没登录先说明再去登录', (tester) async {
      await open(tester, const MyLedgersPage(), login: false);
      await tapKey(tester, 'ledger-join-code');
      expect(find.textContaining('登录不会改动现有账本'), findsOneWidget);
      expect(key('name-field'), findsNothing);
      await tapKey(tester, 'confirm-ok');
      expect(find.text('→ /settings/account'), findsOneWidget);
      expect(server.calls, isEmpty);
    });

    testWidgets('下载时页面已经被换掉：不报错，下载照样做完', (tester) async {
      await open(tester, const MyLedgersPage(), before: remoteTrip);
      await tapKey(tester, 'remote-trip');
      await tapKey(tester, 'remote-download');
      await tester.pumpWidget(const SizedBox());
      await work(tester, () => manager.calls.contains('state new ready'));
      expect(tester.takeException(), isNull);
      expect(manager.active.localId, 'a');
    });

    testWidgets('处理中不能返回', (tester) async {
      await open(tester, const MyLedgersPage(), before: remoteTrip);
      await tapKey(tester, 'remote-trip');
      await tapKey(tester, 'remote-download');
      await tester.tap(find.byTooltip('返回'));
      await tester.pump();
      expect(find.textContaining('请稍等'), findsOneWidget);
      expect(key('ledgers-busy'), findsOneWidget);
      await work(tester, asked);
    });

    testWidgets('删除服务器上的账本：要确认；是账号当前那本时先指到别的', (tester) async {
      await open(
        tester,
        const MyLedgersPage(),
        before: () {
          remoteTrip();
          server.active = 'trip';
        },
      );
      await tapKey(tester, 'remote-trip');
      await tapKey(tester, 'remote-remove');
      expect(find.textContaining('保留 14 天'), findsOneWidget);
      await tapKey(tester, 'confirm-cancel');
      expect(server.calls, isEmpty);
      await tapKey(tester, 'remote-trip');
      await tapKey(tester, 'remote-remove');
      await tapKey(tester, 'confirm-ok');
      await work(tester, () => server.calls.contains('remove trip'));
      expect(server.calls, ['switch home', 'remove trip']);
      expect(manager.calls, isEmpty);
      expect(key('remote-trip'), findsNothing);
    });

    testWidgets('邀请码属于另一本账时不展示', (tester) async {
      await open(
        tester,
        Consumer(
          builder: (context, ref, _) => Scaffold(
            body: TextButton(
              key: const ValueKey('share'),
              onPressed: () => showInviteCode(context, ref),
              child: const Text('邀请'),
            ),
          ),
        ),
        before: () {
          remoteTrip();
          server
            ..old = true
            ..active = 'trip';
        },
      );
      await tapKey(tester, 'share');
      expect(find.textContaining('ABCD-1234'), findsNothing);
      expect(find.textContaining('已拦下'), findsOneWidget);
      server.old = false;
      await tapKey(tester, 'share');
      expect(find.text('ABCD-1234'), findsOneWidget);
    });
  });
}
