import 'dart:async';

import 'package:chengtuan_ledger/core/theme/theme_controller.dart';
import 'package:chengtuan_ledger/data/ledgers/ledger_contracts.dart';
import 'package:chengtuan_ledger/data/ledgers/ledger_providers.dart';
import 'package:chengtuan_ledger/features/ledgers/moved_ledger_page.dart';
import 'package:chengtuan_ledger/features/ledgers/sync_mode_page.dart';
import 'package:chengtuan_ledger/features/p2p/devices_page.dart';
import 'package:chengtuan_ledger/p2p/p2p_contracts.dart';
import 'package:chengtuan_ledger/sync/convert/ledger_converter.dart';
import 'package:chengtuan_ledger/sync/convert/moved_ledger.dart';
import 'package:chengtuan_ledger/sync/server_account.dart';
import 'package:chengtuan_ledger/sync/sync_models.dart';
import 'package:chengtuan_ledger/sync/sync_providers.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'convert_test_helpers.dart';
import 'p2p/p2p_test_helpers.dart' show MemorySecretStore;
import 'ledger_ui_fakes.dart';
import 'test_fonts.dart';

const _url = 'http://127.0.0.1:1';

/// 真的账本管理、数据库和认领流程，只有服务器和直连是假的。
void main() {
  setUpAll(loadTestFonts);

  late ConvertServer server;
  late Phone a, b;
  late ServerBook book;
  late String other, otherName;
  late FakeP2pLedger p2p;

  /// 甲、乙同一本直连账本；甲转到了服务器，乙收到通知。
  Future<void> prepare() async {
    server = ConvertServer()
      ..account('demo')
      ..account('guest', book: '客人家');
    a = await Phone.boot(server);
    await fillLedger(a);
    final converter = DriftLedgerConverter(manager: a.manager, p2p: FakeP2pPort(), apiFactory: server);
    await converter.convert('main', LedgerMode.p2p).drain<void>();
    final second = (await a.db.select(a.db.members).get()).firstWhere((m) => !m.isDefault);
    other = second.uuid;
    otherName = second.name;
    b = await Phone.boot(server, root: a.freeze());
    await b.db.customStatement("UPDATE members SET is_default = (uuid = '$other')");
    await b.db.customStatement("UPDATE sync_meta SET value = '$other' WHERE key = 'p2p_member_uuid'");
    await b.db.customStatement("UPDATE p2p_clock SET replica_id = 'replica-b'");
    await converter
        .convert(
          'main',
          LedgerMode.server,
          server: server.target('demo', url: _url),
        )
        .drain<void>();
    await a.ready();
    book = server.books.values.last;
    server.calls.clear();
    p2p = FakeP2pLedger(devices: [testDevice('self', '乙', self: true)])
      ..moved = LedgerMoved(
        serverUrl: _url,
        ledgerUuid: book.ledgerUuid,
        inviteCode: 'CODE-${book.ledgerUuid}',
        byDeviceName: '小明的手机',
      );
  }

  Future<void> pump(
    WidgetTester tester, {
    Widget page = const MovedLedgerPage(),
    bool tough = false,
    ServerAccount? account,
  }) async {
    await tester.pumpWidget(const SizedBox());
    await pumpLedgerPage(
      tester,
      page,
      themeId: tough ? 'starlight-cocoa' : 'cream-strawberry',
      textScale: tough ? 2 : 1,
      size: tough ? const Size(320, 568) : const Size(390, 1600),
      overrides: [
        ledgerManagerProvider.overrideWithValue(b.manager),
        sharedPreferencesProvider.overrideWithValue(b.prefs),
        syncApiFactoryProvider.overrideWithValue(server),
        if (account != null) serverAccountProvider.overrideWithValue(account),
        syncBackendProvider.overrideWithValue(FakeBackend(LedgerMode.p2p)),
        p2pLedgerServiceProvider.overrideWithValue(p2p),
        movedLedgerProvider.overrideWithValue(MovedLedger(manager: b.manager, apiFactory: server)),
        ledgerConverterProvider.overrideWithValue(FakeConverter()),
      ],
    );
  }

  /// 页面里打开过的数据库，收尾时既要真的读写文件，也要测试时钟往前走。
  Future<void> both(WidgetTester tester, Future<void> Function() body) async {
    var done = false;
    unawaited(body().whenComplete(() => done = true));
    for (var i = 0; i < 500 && !done; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 5)));
      await tester.pump(const Duration(milliseconds: 5));
    }
    expect(done, isTrue);
  }

  Future<void> open(WidgetTester tester, {Widget page = const MovedLedgerPage(), bool tough = false}) async {
    await tester.runAsync(prepare);
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox());
      await both(tester, () async {
        await a.dispose();
        await b.dispose();
      });
    });
    await pump(tester, page: page, tough: tough);
  }

  Future<void> until(WidgetTester tester, String id) async {
    for (var i = 0; i < 200 && key(id).evaluate().isEmpty; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      await tester.pump(const Duration(milliseconds: 20));
    }
    expect(key(id), findsOneWidget);
    await settle(tester);
  }

  Future<void> login(WidgetTester tester, {String user = 'guest', String password = 'pass'}) async {
    await tester.enterText(key('moved-user'), user);
    await tester.enterText(key('moved-password'), password);
    await tester.pump();
    await tapKey(tester, 'moved-submit');
  }

  List<(String, LedgerMode, LedgerState)> ledgers() => [
    for (final l in b.manager.ledgers) (l.name, l.mode, l.state),
  ];

  Future<List<Object?>> bills(WidgetTester tester, String member) async => (await tester.runAsync(
    () async => [
      for (final r in book.recordsForTable('bills'))
        if (!r.isDeleted && r.data['member_uuid'] == member) r.uuid,
    ],
  ))!;

  testWidgets('确认地址 → 登录 → 下载 → 选成员 → 打开；不多建账本，旧的只能查看', (tester) async {
    await open(tester);
    await until(tester, 'moved-login');
    expect(find.text(_url), findsOneWidget);
    expect(find.textContaining('「小明的手机」把这本账转到了服务器'), findsOneWidget);
    expect(find.textContaining('这个地址没有加密'), findsOneWidget);
    expect(server.calls, isEmpty, reason: '确认地址之前不能连过去');

    await tapKey(tester, 'moved-login');
    await login(tester);
    await until(tester, 'moved-claim');
    expect(ledgers(), [
      (b.manager.ledgers.first.name, LedgerMode.p2p, LedgerState.ready),
      ('新家', LedgerMode.server, LedgerState.ready),
    ]);
    expect(b.manager.active.localId, 'main', reason: '没选成员之前不切走');
    expect(find.text('$otherName（原来的你）'), findsOneWidget);

    await tapKey(tester, 'moved-claim');
    expect(find.text('你是「$otherName」？'), findsOneWidget);
    await tapKey(tester, 'confirm-ok');
    await until(tester, 'moved-open');
    expect(find.textContaining('只能查看'), findsOneWidget);
    expect(b.manager.ledgers.first.state, LedgerState.archived);
    expect(await bills(tester, book.members['guest']!), isNotEmpty);
    expect(await bills(tester, other), isEmpty);

    final joined = b.manager.ledgers.last.localId;
    await tapKey(tester, 'moved-open');
    for (var i = 0; i < 100 && b.manager.active.localId != joined; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      await tester.pump();
    }
    expect(b.manager.active.localId, joined);
    expect(b.ledger.name, '新家');
  });

  testWidgets('密码不对：说明原因，可以改了再来；什么都没多出来', (tester) async {
    await open(tester);
    await until(tester, 'moved-login');
    await tapKey(tester, 'moved-login');
    await login(tester, password: 'wrong');
    await until(tester, 'moved-error');
    expect(find.textContaining('用户名或密码不正确'), findsOneWidget);
    expect(b.manager.ledgers, hasLength(1));
    await login(tester);
    await until(tester, 'moved-claim');
  });

  testWidgets('没有账号：注册后接着做', (tester) async {
    await open(tester);
    await until(tester, 'moved-login');
    await tapKey(tester, 'moved-login');
    await tapKey(tester, 'moved-register-toggle');
    await tester.enterText(key('moved-display'), '小红');
    await login(tester, user: 'guest');
    await until(tester, 'moved-error');
    expect(find.textContaining('已经被注册'), findsOneWidget);
    await login(tester, user: 'xiaohong');
    await until(tester, 'moved-claim');
    expect(book.members.keys, contains('xiaohong'));
  });

  testWidgets('下载时断网：说明没变化，不用重新登录就能重试', (tester) async {
    await open(tester);
    await until(tester, 'moved-login');
    server.onCall = (call) async {
      if (call == 'pull') throw const SyncOfflineException();
    };
    await tapKey(tester, 'moved-login');
    await login(tester);
    await until(tester, 'moved-retry-join');
    expect(find.textContaining('连不上服务器'), findsOneWidget);
    expect(b.manager.ledgers, hasLength(1));
    server.onCall = null;
    await tapKey(tester, 'moved-retry-join');
    await until(tester, 'moved-claim');
    expect(server.calls.where((c) => c == 'login'), hasLength(1));
    expect(b.manager.ledgers, hasLength(2));
  });

  testWidgets('认领时断网：原来的账本不归档，重试后接上', (tester) async {
    await open(tester);
    await until(tester, 'moved-login');
    await tapKey(tester, 'moved-login');
    await login(tester);
    await until(tester, 'moved-claim');
    server.onCall = (call) async {
      if (call == 'push') throw const SyncOfflineException();
    };
    await tapKey(tester, 'moved-claim');
    await tapKey(tester, 'confirm-ok');
    await until(tester, 'moved-error');
    expect(b.manager.ledgers.first.state, LedgerState.ready);
    server.onCall = null;
    await tapKey(tester, 'moved-claim');
    await tapKey(tester, 'confirm-ok');
    await until(tester, 'moved-open');
  });

  testWidgets('下载完就退出、重启：直接从选成员接着做，不重复建账本；选「都不是我」', (tester) async {
    await open(tester);
    await until(tester, 'moved-login');
    await tapKey(tester, 'moved-login');
    await login(tester);
    await until(tester, 'moved-claim');
    await tester.tap(find.byTooltip('返回'));
    await settle(tester);
    await tester.pumpWidget(const SizedBox());
    await both(tester, b.restart);
    server.calls.clear();

    await pump(tester);
    await until(tester, 'moved-claim');
    expect(server.calls, isNot(contains('login')));
    expect(server.calls, isNot(contains('join')));
    expect(b.manager.ledgers, hasLength(2));

    final before = (await bills(tester, other)).length;
    expect(before, isPositive);
    await tapKey(tester, 'moved-member-none');
    await tapKey(tester, 'moved-claim');
    expect(find.textContaining('不会归到你名下'), findsOneWidget);
    await tapKey(tester, 'confirm-ok');
    await until(tester, 'moved-open');
    expect(await bills(tester, other), hasLength(before));
    expect(b.manager.ledgers.first.state, LedgerState.archived);
  });

  testWidgets('下载到一半被杀：半本的删掉重下；本机登录过同一台服务器就直接用那个账号', (tester) async {
    await open(tester);
    late ServerAccount account;
    await tester.runAsync(() async {
      account = ServerAccount(prefs: b.prefs, secrets: MemorySecretStore(), apiFactory: server);
      await account.signIn(serverUrl: '$_url/', username: 'guest', password: 'pass');
      await b.manager.create(
        name: '新家',
        mode: LedgerMode.server,
        ledgerUuid: book.ledgerUuid,
        state: LedgerState.joining,
        seed: false,
      );
    });
    server.calls.clear();
    await pump(tester, account: account);
    await until(tester, 'moved-use-account');
    expect(find.textContaining('用账号「guest」继续'), findsOneWidget);
    await tapKey(tester, 'moved-use-account');
    await until(tester, 'moved-claim');
    expect(server.calls, isNot(contains('login')));
    expect(b.manager.ledgers.where((l) => l.ledgerUuid == book.ledgerUuid), hasLength(1));
    expect(b.manager.ledgers, hasLength(2));
  });

  testWidgets('邀请码过期：可以填新的；登录过期：回到登录', (tester) async {
    await open(tester);
    await tester.runAsync(() async => server.invites.clear());
    await until(tester, 'moved-login');
    await tapKey(tester, 'moved-login');
    await login(tester);
    await until(tester, 'moved-code');
    expect(find.textContaining('邀请码已经失效'), findsOneWidget);
    server.tokens.clear();
    await tapKey(tester, 'moved-retry-join');
    await until(tester, 'moved-submit');
    expect(find.textContaining('登录已过期'), findsOneWidget);
    server.invites['NEW'] = book.ledgerUuid;
    await login(tester);
    await until(tester, 'moved-code');
    await tester.enterText(key('moved-code'), 'NEW');
    await tapKey(tester, 'moved-retry-join');
    await until(tester, 'moved-claim');
  });

  testWidgets('地址不是网址：不让继续', (tester) async {
    await open(tester);
    p2p.moved = const LedgerMoved(serverUrl: 'javascript:x', ledgerUuid: 'u', inviteCode: 'c', byDeviceName: '');
    await pump(tester);
    await settle(tester);
    expect(find.textContaining('这个地址不对'), findsOneWidget);
    expect(key('moved-login'), findsNothing);
  });

  testWidgets('同步方式、设备页有提示，点了去引导页；没有通知或已经归档就不显示', (tester) async {
    for (final page in const [SyncModePage(), DevicesPage()]) {
      final manager = FakeLedgerManager([testLedger('a', '家', mode: LedgerMode.p2p)]);
      final service = FakeP2pLedger(devices: [testDevice('self', '乙', self: true)]);
      await tester.pumpWidget(const SizedBox());
      await pumpLedgerPage(
        tester,
        page,
        themeId: 'starlight-cocoa',
        textScale: 2,
        size: const Size(320, 568),
        overrides: [
          ledgerManagerProvider.overrideWithValue(manager),
          serverAccountProvider.overrideWithValue(signedOutAccount()),
          syncBackendProvider.overrideWithValue(FakeBackend(LedgerMode.p2p)),
          p2pLedgerServiceProvider.overrideWithValue(service),
          ledgerConverterProvider.overrideWithValue(FakeConverter()),
        ],
      );
      expect(key('moved-banner'), findsNothing);
      service
        ..moved = const LedgerMoved(serverUrl: _url, ledgerUuid: 'u', inviteCode: 'c', byDeviceName: '小明的手机')
        ..notifyListeners();
      await tester.pump();
      await tester.pump();
      expect(find.textContaining('是「小明的手机」转的'), findsOneWidget);
      expect(find.textContaining('不会再和对方同步'), findsOneWidget);
      expect(tester.takeException(), isNull);
      await manager.setState('a', LedgerState.archived);
      await tester.pump();
      await tester.pump();
      expect(key('moved-banner'), findsNothing);
      await manager.setState('a', LedgerState.ready);
      await tester.pump();
      await tester.pump();
      await tapKey(tester, 'moved-start');
      expect(find.text('→ /ledgers/moved'), findsOneWidget);
    }
  });

  testWidgets('深色、大字体、小屏：每一步都不溢出', (tester) async {
    await open(tester, tough: true);
    // 屏幕小，要滚到了才有。
    Future<void> reach(String id) async {
      for (var i = 0; i < 200 && key(id).evaluate().isEmpty; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
        await tester.pump(const Duration(milliseconds: 20));
        final position = tester.state<ScrollableState>(find.byType(Scrollable).first).position;
        position.jumpTo(position.pixels >= position.maxScrollExtent ? 0 : position.maxScrollExtent.clamp(0, position.pixels + 200));
        await tester.pump();
        expect(tester.takeException(), isNull);
      }
      expect(key(id), findsOneWidget);
      await tester.ensureVisible(key(id));
      await tester.pump();
    }

    Future<void> type(String id, String text) async {
      await reach(id);
      await tester.enterText(key(id), text);
      await tester.pump();
    }

    Future<void> tap(String id) async {
      await reach(id);
      await tapKey(tester, id);
    }

    await tap('moved-login');
    await expectScrollsClean(tester);
    server.invites.clear();
    await type('moved-user', 'guest');
    await type('moved-password', 'pass');
    await tap('moved-submit');
    await reach('moved-code');
    expect(tester.takeException(), isNull);
    await expectScrollsClean(tester);
    server.invites['CODE'] = book.ledgerUuid;
    await type('moved-code', 'CODE');
    await tap('moved-retry-join');
    await tap('moved-member-none');
    await expectScrollsClean(tester);
    await tap('moved-claim');
    expect(tester.takeException(), isNull);
    await tapKey(tester, 'confirm-ok');
    await reach('moved-open');
    await expectScrollsClean(tester);
  });
}
