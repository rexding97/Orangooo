import 'dart:async';

import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:flutter_test/flutter_test.dart';
import 'package:chengtuan_ledger/data/database/ledger_lock.dart';
import 'package:chengtuan_ledger/data/ledgers/ledger_contracts.dart';
import 'package:chengtuan_ledger/data/ledgers/ledger_providers.dart';
import 'package:chengtuan_ledger/features/ledgers/ledger_import_page.dart';
import 'package:chengtuan_ledger/features/ledgers/ledger_widgets.dart';
import 'package:chengtuan_ledger/features/ledgers/my_ledgers_page.dart';
import 'package:chengtuan_ledger/features/ledgers/sync_mode_page.dart';
import 'package:chengtuan_ledger/p2p/p2p_contracts.dart';
import 'package:chengtuan_ledger/sync/convert/convert_contracts.dart';
import 'package:chengtuan_ledger/sync/server_account.dart';
import 'package:chengtuan_ledger/sync/server_ledgers.dart';
import 'package:chengtuan_ledger/sync/sync_backend.dart';
import 'package:chengtuan_ledger/sync/sync_models.dart';
import 'package:chengtuan_ledger/sync/sync_providers.dart';
import 'package:chengtuan_ledger/sync/sync_service.dart';
import 'package:material_ui/material_ui.dart';

import 'ledger_ui_fakes.dart';
import 'sync_test_helpers.dart';
import 'test_fonts.dart';

class _FlakyServer extends FakeSyncBackend {
  @override
  List<LedgerSummary> get ledgers =>
      online ? super.ledgers : throw const SyncOfflineException('家庭服务器不可用');
}

/// 只记下上传了哪本、叫什么。
class _Uploads extends ServerLedgers {
  _Uploads(LedgerManager manager) : super(manager: manager, remote: () => null);

  final List<String> calls = [];
  Object? error;

  @override
  Future<void> upload(String localId, {required String name}) async {
    calls.add('$localId $name');
    if (error != null) throw error!;
  }
}

void main() {
  setUpAll(() async {
    driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
    await loadTestFonts();
  });

  Future<ServerAccount> accountOf(WidgetTester tester, FakeSyncBackend server, {bool login = true}) async =>
      (await tester.runAsync(() => testAccount(FakeSyncApiFactory(server), user: login ? 'demo' : null)))!;

  group('我的账本', () {
    Future<FakeLedgerManager> open(
      WidgetTester tester,
      List<LocalLedger> ledgers, {
      FakeSyncBackend? server,
      FakeConverter? converter,
      bool login = false,
    }) async {
      final manager = FakeLedgerManager(ledgers);
      converter?.manager = manager;
      final account = await accountOf(tester, server ?? FakeSyncBackend(), login: login);
      await pumpLedgerPage(
        tester,
        const MyLedgersPage(),
        overrides: [
          ledgerManagerProvider.overrideWithValue(manager),
          serverAccountProvider.overrideWithValue(account),
          ledgerConverterProvider.overrideWithValue(converter ?? FakeConverter()),
        ],
      );
      await settle(tester);
      return manager;
    }

    testWidgets('列出每本账的方式和状态；点一本是进设置，点「切换」才换', (tester) async {
      final manager = await open(tester, [
        testLedger('a', '日常'),
        testLedger('b', '家庭', mode: LedgerMode.p2p),
        testLedger('c', '公司', mode: LedgerMode.server),
        testLedger('d', '新来的', mode: LedgerMode.p2p, state: LedgerState.joining),
      ]);
      expect(find.text('仅本机'), findsOneWidget);
      expect(find.text('设备直连'), findsNWidgets(2));
      expect(find.text('服务器同步'), findsOneWidget);
      expect(find.text('正在使用'), findsOneWidget);
      expect(find.text('正在加入'), findsOneWidget);

      expect(key('ledger-use-a'), findsNothing, reason: '正在用的不用切换');
      expect(key('ledger-use-d'), findsNothing, reason: '没传完的不能用');

      await tapKey(tester, 'ledger-b');
      expect(manager.calls, ['visit b']);
      expect(manager.current.localId, 'a', reason: '看设置不等于切换');
      manager.closeVisit();
      manager.calls.clear();

      await tapKey(tester, 'ledger-use-b');
      expect(manager.calls, ['activate b']);
      expect(find.textContaining('已切换到「家庭」'), findsOneWidget);

      await tapKey(tester, 'ledger-b');
      expect(find.text('→ /ledgers/settings'), findsOneWidget);
    });

    testWidgets('切换失败有说明，不露出原始异常', (tester) async {
      final manager = await open(tester, [testLedger('a', '日常'), testLedger('b', '家庭')]);
      manager.error = StateError('SqliteException(14)');
      await tapKey(tester, 'ledger-use-b');
      expect(find.textContaining('切换失败，请重试'), findsOneWidget);
      expect(find.textContaining('Sqlite'), findsNothing);
      expect(key('ledgers-busy'), findsNothing);
    });

    testWidgets('没有账本时有提示；新建去选类型；可以去扫码和输邀请码', (tester) async {
      await open(tester, []);
      expect(find.text('还没有账本'), findsOneWidget);
      expect(key('ledger-join-scan'), findsOneWidget);
      expect(key('ledger-join-code'), findsOneWidget);
      await tapKey(tester, 'ledger-create');
      expect(find.text('→ /ledgers/new'), findsOneWidget);
    });

    testWidgets('登录后列出服务器上还没下载的账本，本机已有的不重复列', (tester) async {
      LedgerSummary remote(String id, String name) => LedgerSummary(
        uuid: id,
        name: name,
        memberUuid: 'm',
        role: 'owner',
        memberCount: 2,
        active: false,
        billCount: 5,
      );
      final server = FakeSyncBackend()..ledgers.addAll([remote('home', '家'), remote('trip', '旅行')]);
      final manager = await open(
        tester,
        [testLedger('a', '家', mode: LedgerMode.server, uuid: 'home')],
        server: server,
        login: true,
      );
      expect(key('remote-trip'), findsOneWidget);
      expect(key('remote-home'), findsNothing, reason: '本机已经有了');
      expect(find.text('服务器同步 · 2 位成员 · 5 笔账单'), findsOneWidget);
      expect(manager.calls, isEmpty);
    });

    testWidgets('读不到服务器上的账本：本机账本照常显示，可以重试', (tester) async {
      final server = _FlakyServer();
      final account = await accountOf(tester, server);
      server.online = false;
      await pumpLedgerPage(
        tester,
        const MyLedgersPage(),
        overrides: [
          ledgerManagerProvider.overrideWithValue(FakeLedgerManager([testLedger('a', '日常')])),
          serverAccountProvider.overrideWithValue(account),
        ],
      );
      await settle(tester);
      expect(key('ledger-a'), findsOneWidget);
      expect(key('remote-retry'), findsOneWidget);
      server
        ..online = true
        ..ledgers.add(
          const LedgerSummary(uuid: 'trip', name: '旅行', memberUuid: 'm', role: 'owner', memberCount: 1, active: false),
        );
      await tapKey(tester, 'remote-retry');
      expect(key('remote-trip'), findsOneWidget);
    });
  });

  testWidgets('我的账本：深色、大字体、小屏不溢出', (tester) async {
    final server = FakeSyncBackend()
      ..ledgers.add(
        const LedgerSummary(
          uuid: 'trip',
          name: '一个名字特别特别长的旅行账本',
          memberUuid: 'm',
          role: 'owner',
          memberCount: 12,
          active: false,
          billCount: 12345,
        ),
      );
    final account = await accountOf(tester, server);
    await pumpLedgerPage(
      tester,
      const MyLedgersPage(),
      themeId: 'starlight-cocoa',
      textScale: 2,
      size: const Size(320, 568),
      overrides: [
        ledgerManagerProvider.overrideWithValue(
          FakeLedgerManager([
            testLedger('a', '一个名字特别特别长的家庭日常账本', mode: LedgerMode.server),
            testLedger('b', '旧账', mode: LedgerMode.p2p, state: LedgerState.converting),
            testLedger('c', '新来的', mode: LedgerMode.p2p, state: LedgerState.joining),
            testLedger('d', '一个名字特别特别长的旅行账本'),
          ]),
        ),
        serverAccountProvider.overrideWithValue(account),
      ],
    );
    await settle(tester);
    await expectScrollsClean(tester);
    await tapKey(tester, 'remote-trip');
    expect(key('remote-download'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  group('同步方式', () {
    late FakeLedgerManager manager;
    late FakeConverter converter;
    late _Uploads uploads;

    Future<void> open(
      WidgetTester tester, {
      LedgerMode mode = LedgerMode.local,
      LedgerState state = LedgerState.ready,
      FakeBackend? backend,
      FakeP2pLedger? p2p,
      ServerAccount? account,
      SyncService? sync,
      double textScale = 1,
      Size size = const Size(390, 1800),
      String? themeId,
    }) async {
      manager = FakeLedgerManager([testLedger('a', '日常', mode: mode, state: state)]);
      converter = FakeConverter()..manager = manager;
      addTearDown(() => unawaited(converter.steps.close()));
      await pumpLedgerPage(
        tester,
        const SyncModePage(),
        textScale: textScale,
        size: size,
        themeId: themeId ?? 'cream-strawberry',
        overrides: [
          ledgerManagerProvider.overrideWithValue(manager),
          syncBackendProvider.overrideWithValue(backend ?? FakeBackend(mode)),
          p2pLedgerServiceProvider.overrideWithValue(p2p),
          ledgerConverterProvider.overrideWithValue(converter),
          serverAccountProvider.overrideWithValue(account ?? signedOutAccount()),
          if (sync != null) syncServiceProvider.overrideWithValue(sync),
          serverLedgersProvider.overrideWithValue(uploads = _Uploads(manager)),
        ],
      );
    }

    testWidgets('仅本机转服务器：没登录先去登录；登录后上传整本，失败能重试', (tester) async {
      final server = FakeSyncBackend();
      final account = await accountOf(tester, server, login: false);
      await open(tester, account: account);
      converter.result = const ConvertPlan(from: LedgerMode.local, to: LedgerMode.server, recordCount: 12);
      expect(find.text('仅本机'), findsOneWidget);
      expect(key('mode-sync-now'), findsNothing);
      expect(key('convert-local'), findsNothing);
      await tapKey(tester, 'convert-server');
      expect(find.textContaining('以明文保存'), findsOneWidget);
      expect(find.textContaining('要先登录'), findsOneWidget);
      await tapKey(tester, 'convert-start');
      expect(key('confirm-ok'), findsNothing, reason: '没登录不能开始');

      await tester.runAsync(
        () => account.signIn(serverUrl: 'https://ledger.test', username: 'demo', password: 'demo-pass'),
      );
      await settle(tester);
      expect(find.textContaining('Demo（demo）'), findsOneWidget);
      await tester.enterText(key('convert-ledger-name'), '我们家');
      await tester.pump();
      uploads.error = const SyncException('服务器没有响应');
      await tapKey(tester, 'convert-start');
      await tapKey(tester, 'confirm-ok');
      expect(find.textContaining('服务器没有响应'), findsOneWidget);
      uploads.error = null;
      await tapKey(tester, 'convert-retry');
      await tapKey(tester, 'convert-start');
      await tapKey(tester, 'confirm-ok');
      expect(uploads.calls, ['a 我们家', 'a 我们家']);
      expect(find.text('已转成服务器同步'), findsOneWidget);
      expect(converter.calls.where((c) => c.startsWith('convert')), isEmpty, reason: '合并上传，不是另建一本');
    });

    testWidgets('服务器账本登录过期：说清是谁的账本，带去登录账号', (tester) async {
      final server = FakeSyncBackend();
      final device = (await tester.runAsync(() async {
        final d = await createTestDevice(server, 'mode');
        await d.service.login(serverUrl: 'https://ledger.test', username: 'demo', password: 'demo-pass');
        return d;
      }))!;
      addTearDown(device.dispose);
      final account = (await tester.runAsync(
        () => testAccount(FakeSyncApiFactory(server), user: 'xiaotuan', password: 'tt-pass'),
      ))!;
      await open(
        tester,
        mode: LedgerMode.server,
        backend: FakeBackend(LedgerMode.server, status: const SyncStatus(phase: SyncPhase.unauthorized)),
        account: account,
        sync: device.service,
      );
      expect(find.textContaining('这本账是账号「demo」的，手机现在登录的是「xiaotuan」'), findsOneWidget);
      await tapKey(tester, 'mode-sign-in');
      expect(find.text('→ /settings/account'), findsOneWidget);
    });

    testWidgets('状态随后端变化：等待对方、无法直连、同步中、出错', (tester) async {
      final backend = FakeBackend(
        LedgerMode.p2p,
        status: SyncStatus(phase: SyncPhase.waitingPeer, pendingCount: 3, message: P2pErrorCode.peerOffline.text),
      );
      await open(
        tester,
        mode: LedgerMode.p2p,
        backend: backend,
        p2p: FakeP2pLedger(devices: [testDevice('x', '我的', self: true)]),
      );
      expect(find.text('等待对方上线'), findsOneWidget);
      expect(find.textContaining('还有 3 条改动没同步'), findsOneWidget);
      expect(find.text(P2pErrorCode.peerOffline.text), findsOneWidget);
      expect(find.text('这本账只存在已配对的手机上，请定期备份。'), findsOneWidget);
      expect(find.text('还没有做过完整备份'), findsOneWidget);

      for (final (phase, label) in [
        (SyncPhase.directUnavailable, '无法直连'),
        (SyncPhase.offline, '离线'),
        (SyncPhase.unauthorized, '需要登录账号'),
        (SyncPhase.error, '同步出错'),
        (SyncPhase.idle, '已同步'),
      ]) {
        backend.emit(SyncStatus(phase: phase));
        await tester.pump();
        expect(find.text(label), findsOneWidget);
      }
      await tapKey(tester, 'mode-sync-now');
      expect(backend.syncCalls, 1);
      backend.syncError = StateError('raw');
      await tapKey(tester, 'mode-sync-now');
      expect(find.text('同步没有完成，请稍后再试。'), findsOneWidget);

      backend.emit(const SyncStatus(phase: SyncPhase.syncing));
      await tester.pump();
      await tapKey(tester, 'mode-sync-now');
      expect(backend.syncCalls, 2, reason: '同步中不能再点');
      await tapKey(tester, 'mode-p2p-settings');
      expect(find.text('→ /p2p/settings'), findsOneWidget);
    });

    testWidgets('转设备直连：检查 → 确认 → 进度 → 完成；转化中不能返回', (tester) async {
      await open(tester);
      converter
        ..planGate = Completer()
        ..result = const ConvertPlan(
          from: LedgerMode.local,
          to: LedgerMode.p2p,
          recordCount: 120,
          imageCount: 8,
        );
      await tapKey(tester, 'convert-p2p');
      expect(find.text('正在检查这本账…'), findsOneWidget);
      converter.planGate!.complete();
      await settle(tester);
      expect(find.text('检查结果：120 条记录，8 张图片'), findsOneWidget);
      expect(find.text('都同步好了。'), findsOneWidget);
      expect(find.textContaining('没有云端副本'), findsOneWidget);

      await tapKey(tester, 'convert-start');
      await tapKey(tester, 'confirm-cancel');
      expect(converter.calls, ['plan a p2p']);
      await tapKey(tester, 'convert-start');
      expect(find.textContaining('自动做一份完整备份'), findsOneWidget);
      await tapKey(tester, 'confirm-ok');
      expect(find.text('正在准备…'), findsOneWidget);

      converter.steps.add(const ConvertProgress(ConvertStep.prepare, done: 30, total: 120));
      await settle(tester);
      expect(find.text('正在整理数据…'), findsOneWidget);
      expect(find.text('30 / 120'), findsOneWidget);
      await tester.tap(find.byTooltip('返回'));
      await settle(tester);
      expect(find.text('正在整理数据…'), findsOneWidget);
      expect(find.text('正在转化，请等它做完'), findsOneWidget);

      converter.steps.add(const ConvertProgress(ConvertStep.done));
      unawaited(converter.steps.close());
      await settle(tester);
      expect(find.text('已转成设备直连'), findsOneWidget);
      await tapKey(tester, 'convert-next');
      expect(find.text('→ /p2p/invite'), findsOneWidget);
    });

    testWidgets('转化失败：说明原因和数据没变，不露出原始异常；没报完成也算失败', (tester) async {
      await open(tester, mode: LedgerMode.p2p);
      converter.result = const ConvertPlan(from: LedgerMode.p2p, to: LedgerMode.local);
      await tapKey(tester, 'convert-local');
      await tapKey(tester, 'convert-start');
      await tapKey(tester, 'confirm-ok');
      converter.steps.addError(const ConvertException('手机空间不够，备份没做成。'));
      await settle(tester);
      expect(find.textContaining('手机空间不够'), findsOneWidget);
      expect(find.textContaining('数据没有变'), findsOneWidget);

      for (final raw in [true, false]) {
        converter.steps = StreamController();
        await tapKey(tester, 'convert-retry');
        await tapKey(tester, 'convert-start');
        await tapKey(tester, 'confirm-ok');
        if (raw) {
          converter.steps.addError(StateError('SocketException 10.0.0.1'));
        } else {
          unawaited(converter.steps.close());
        }
        await settle(tester);
        expect(find.textContaining('转化没有完成，请重试'), findsOneWidget);
        expect(find.textContaining('10.0.0.1'), findsNothing);
      }
    });

    testWidgets('检查失败可以重试或不转；演示数据挡住转化', (tester) async {
      await open(tester);
      converter.planError = StateError('x');
      await tapKey(tester, 'convert-p2p');
      expect(find.text('没能完成检查'), findsOneWidget);
      converter
        ..planError = null
        ..result = const ConvertPlan(from: LedgerMode.local, to: LedgerMode.p2p, demoData: true);
      await tapKey(tester, 'convert-retry');
      expect(find.textContaining('还有演示数据'), findsOneWidget);
      await tapKey(tester, 'convert-start');
      expect(key('confirm-ok'), findsNothing);
      await tester.tap(find.byTooltip('返回'));
      await settle(tester);
      expect(find.text('换一种方式'), findsOneWidget);
    });

    testWidgets('直连转服务器：提示明文、用手机登录的账号、确认没同步完的设备', (tester) async {
      final account = await accountOf(tester, FakeSyncBackend());
      await open(tester, mode: LedgerMode.p2p, account: account);
      converter.result = const ConvertPlan(
        from: LedgerMode.p2p,
        to: LedgerMode.server,
        missingOriginals: 2,
        unsyncedDevices: ['妈妈的手机'],
      );
      await tapKey(tester, 'convert-server');
      expect(find.textContaining('以明文保存在你登录的服务器上'), findsOneWidget);
      expect(find.textContaining('妈妈的手机'), findsOneWidget);
      expect(find.textContaining('2 张图片本机没有原图'), findsOneWidget);

      await tapKey(tester, 'convert-start');
      expect(key('confirm-ok'), findsNothing, reason: '还没确认不等那台设备');
      await tapKey(tester, 'convert-accept');
      await tapKey(tester, 'convert-start');
      await tapKey(tester, 'confirm-ok');
      expect(converter.calls.last, 'convert a server');
      expect(converter.acceptMissing, isTrue);
      final target = converter.server!;
      expect((target.account.serverUrl, target.account.username, target.ledgerName), ('https://ledger.test', 'demo', '日常'));
    });

    testWidgets('估算查不出的坏图：转化停下后重新检查，能勾「只保留缩略图」再转', (tester) async {
      await open(tester, mode: LedgerMode.p2p, account: await accountOf(tester, FakeSyncBackend()));
      converter.result = const ConvertPlan(from: LedgerMode.p2p, to: LedgerMode.local);
      await tapKey(tester, 'convert-local');
      expect(key('convert-accept'), findsNothing);
      await tapKey(tester, 'convert-start');
      await tapKey(tester, 'confirm-ok');
      converter.steps.addError(const ConvertException('有 1 张图片的文件坏了', damagedImages: 1));
      await settle(tester);
      expect(find.textContaining('有 1 张图片的文件坏了'), findsOneWidget);

      converter.steps = StreamController();
      await tapKey(tester, 'convert-retry');
      expect(find.textContaining('发现 1 张图片的文件坏了'), findsOneWidget);
      expect(find.textContaining('只保留缩略图'), findsOneWidget);
      await tapKey(tester, 'convert-accept');
      await tapKey(tester, 'convert-start');
      await tapKey(tester, 'confirm-ok');
      expect(converter.acceptMissing, isTrue);
    });

    testWidgets('上次没转完：只能放弃，放弃后恢复可转；正在加入时不能转', (tester) async {
      await open(tester, state: LedgerState.converting);
      expect(find.text('上次转化没有完成'), findsOneWidget);
      expect(key('convert-p2p'), findsNothing);
      await tapKey(tester, 'mode-abandon');
      await tapKey(tester, 'confirm-ok');
      expect(converter.calls, ['abandon a']);
      expect(key('convert-p2p'), findsOneWidget);

      await manager.setState('a', LedgerState.joining);
      await tester.pump();
      expect(find.textContaining('这本账正在加入'), findsOneWidget);
      expect(key('convert-p2p'), findsNothing);
    });

    testWidgets('服务器转直连：说清其他人要先同步、旧账本不会自动删', (tester) async {
      final device = (await tester.runAsync(() => createTestDevice(FakeSyncBackend(), 'to-p2p')))!;
      addTearDown(device.dispose);
      await open(tester, mode: LedgerMode.server, sync: device.service);
      converter.result = const ConvertPlan(from: LedgerMode.server, to: LedgerMode.p2p, pendingCount: 4);
      await tapKey(tester, 'convert-p2p');
      expect(find.textContaining('停用旧账本'), findsOneWidget);
      expect(find.textContaining('旧账本不会自动删除'), findsOneWidget);
      expect(find.textContaining('4 条改动没同步，会先同步完再转'), findsOneWidget);
    });

    testWidgets('深色、大字体、小屏不溢出', (tester) async {
      final account = await accountOf(tester, FakeSyncBackend());
      await open(
        tester,
        mode: LedgerMode.p2p,
        p2p: FakeP2pLedger(devices: [testDevice('x', '我的', self: true)]),
        account: account,
        textScale: 2,
        size: const Size(320, 568),
        themeId: 'starlight-cocoa',
      );
      converter.result = const ConvertPlan(
        from: LedgerMode.p2p,
        to: LedgerMode.server,
        missingOriginals: 2,
        unsyncedDevices: ['一个名字特别特别特别长的手机'],
      );
      await tester.scrollUntilVisible(key('convert-server'), 200, scrollable: find.byType(Scrollable).first);
      await tapKey(tester, 'convert-server');
      await tester.drag(find.byType(ListView), const Offset(0, -900));
      await settle(tester);
      expect(tester.takeException(), isNull);
    });
  });

  group('并入另一本账', () {
    late FakeLedgerManager manager;
    late FakeImporter importer;

    Future<void> open(WidgetTester tester, List<LocalLedger> ledgers) async {
      manager = FakeLedgerManager(ledgers);
      importer = FakeImporter()
        ..result = const ImportPlan(
          newBills: 12,
          duplicateBills: 3,
          matchedCategories: 8,
          newCategories: 1,
          matchedTags: 2,
          newTags: 4,
          sourceMembers: {'s1': '我', 's2': '她'},
          targetMembers: {'t1': '小明', 't2': '小红'},
        );
      await pumpLedgerPage(
        tester,
        const LedgerImportPage(),
        overrides: [
          ledgerManagerProvider.overrideWithValue(manager),
          ledgerImporterProvider.overrideWithValue(importer),
        ],
      );
    }

    final two = [
      testLedger('home', '家庭', mode: LedgerMode.p2p),
      testLedger('old', '旧账'),
      testLedger('half', '没传完', state: LedgerState.joining),
    ];

    Future<void> preview(WidgetTester tester) async {
      await tapKey(tester, 'import-source');
      await tapKey(tester, 'pick-old');
      await tapKey(tester, 'import-preview');
    }

    testWidgets('只有一本账时说明不能并入', (tester) async {
      await open(tester, [testLedger('a', '日常')]);
      expect(find.text('本机只有一本账'), findsOneWidget);
    });

    testWidgets('预览 → 逐个指定成员 → 确认 → 并入 → 完成', (tester) async {
      await open(tester, two);
      await tapKey(tester, 'import-source');
      expect(key('pick-half'), findsNothing, reason: '没传完的不能当来源');
      expect(key('pick-home'), findsNothing, reason: '不能并给自己');
      await tapKey(tester, 'pick-old');
      await tapKey(tester, 'import-preview');
      expect(find.text('新增 12 笔账单'), findsOneWidget);
      expect(find.textContaining('3 笔已经有了，会跳过'), findsOneWidget);
      expect(find.text('请先选好每位成员'), findsOneWidget);

      await tapKey(tester, 'member-s1');
      await tapKey(tester, 'pick-t1');
      await tapKey(tester, 'member-s2');
      await tapKey(tester, 'pick-new');
      expect(find.text('新建成员「她」'), findsOneWidget);
      await tapKey(tester, 'import-run');
      expect(find.textContaining('一起用这本账的人也会看到'), findsOneWidget);
      importer.runGate = Completer();
      await tapKey(tester, 'confirm-ok');
      expect(find.text('正在并入…'), findsOneWidget);
      importer.runGate!.complete();
      await settle(tester);
      expect(importer.calls, ['plan old→home', 'run old→home']);
      expect(importer.members, {'s1': 't1', 's2': null});
      expect(find.text('已并入「家庭」'), findsOneWidget);
      expect(find.textContaining('「旧账」保留不动'), findsOneWidget);
      expect(manager.calls, isEmpty);
    });

    testWidgets('失败能重新开始；没有新账单时不能并入', (tester) async {
      await open(tester, two);
      importer.planError = const ConvertException('旧账打不开');
      await preview(tester);
      expect(find.text('旧账打不开'), findsOneWidget);
      importer
        ..planError = null
        ..result = const ImportPlan(
          newBills: 0,
          duplicateBills: 9,
          matchedCategories: 1,
          newCategories: 0,
          matchedTags: 0,
          newTags: 0,
          sourceMembers: {},
          targetMembers: {},
        );
      await tapKey(tester, 'import-retry');
      await tapKey(tester, 'import-preview');
      expect(find.text('没有新账单可以并入。'), findsOneWidget);
      await tapKey(tester, 'import-run');
      expect(importer.calls, ['plan old→home', 'plan old→home']);
    });
  });

  testWidgets('并入：深色、大字体、小屏不溢出', (tester) async {
    final importer = FakeImporter()
      ..result = const ImportPlan(
        newBills: 12345,
        duplicateBills: 678,
        matchedCategories: 8,
        newCategories: 1,
        matchedTags: 2,
        newTags: 4,
        sourceMembers: {'s1': '一个名字特别特别长的成员', 's2': '她'},
        targetMembers: {'t1': '另一个名字也特别长的成员'},
      );
    await pumpLedgerPage(
      tester,
      const LedgerImportPage(),
      themeId: 'starlight-cocoa',
      textScale: 2,
      size: const Size(320, 568),
      overrides: [
        ledgerManagerProvider.overrideWithValue(
          FakeLedgerManager([
            testLedger('home', '一个名字特别特别长的家庭日常账本', mode: LedgerMode.p2p),
            testLedger('old', '另一本名字也特别长的旧账本'),
          ]),
        ),
        ledgerImporterProvider.overrideWithValue(importer),
      ],
    );
    await expectScrollsClean(tester);
    final list = find.byType(Scrollable).first;
    await tester.drag(list, const Offset(0, 9000));
    await settle(tester);
    await tester.scrollUntilVisible(key('import-source'), 150, scrollable: list);
    await tapKey(tester, 'import-source');
    expect(tester.takeException(), isNull);
    await tapKey(tester, 'pick-old');
    await tester.scrollUntilVisible(key('import-preview'), 150, scrollable: list);
    await tapKey(tester, 'import-preview');
    await expectScrollsClean(tester);
    expect(importer.calls, ['plan old→home']);
  });

  test('三种方式的叫法固定', () {
    expect(LedgerMode.values.map(ledgerModeLabel), ['仅本机', '服务器同步', '设备直连']);
    expect(friendlyError(const P2pException(P2pErrorCode.tooLarge, '内部信息'), ''), isNot(contains('内部信息')));
    expect(
      friendlyError(const P2pException(P2pErrorCode.localPrepare, 'x', '本机这本账里还有演示数据'), ''),
      '本机这本账里还有演示数据',
    );
    expect(friendlyError(const LedgerReadOnlyException('这本账只能查看，不能修改。'), ''), '这本账只能查看，不能修改。');
    expect(friendlyError(StateError('x'), '请重试'), '请重试');
    expect(Icons.dns_outlined, ledgerModeIcon(LedgerMode.server));
  });
}
