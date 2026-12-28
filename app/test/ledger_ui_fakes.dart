import 'dart:async';
import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';
import 'package:chengtuan_ledger/core/router/app_router.dart';
import 'package:chengtuan_ledger/core/theme/app_themes.dart';
import 'package:chengtuan_ledger/data/backup/backup_time.dart';
import 'package:chengtuan_ledger/data/database/app_database.dart';
import 'package:chengtuan_ledger/data/ledgers/ledger_contracts.dart';
import 'package:chengtuan_ledger/data/ledgers/ledger_providers.dart';
import 'package:chengtuan_ledger/data/media/media_store.dart';
import 'package:chengtuan_ledger/data/providers.dart';
import 'package:chengtuan_ledger/p2p/p2p_contracts.dart';
import 'package:chengtuan_ledger/sync/convert/convert_contracts.dart';
import 'package:chengtuan_ledger/sync/server_account.dart';
import 'package:chengtuan_ledger/sync/sync_backend.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'p2p/p2p_test_helpers.dart' show MemorySecretStore;

// 「我的账本」「同步方式」和设备直连页面测试用的假后端。

LocalLedger testLedger(
  String id,
  String name, {
  LedgerMode mode = LedgerMode.local,
  LedgerState state = LedgerState.ready,
  String? uuid,
}) => LocalLedger(
  localId: id,
  name: name,
  mode: mode,
  state: state,
  createdAt: DateTime(2026, 12, 1),
  ledgerUuid: uuid,
);

Member testMember(int id, String uuid, String name) => Member(
  id: id,
  uuid: uuid,
  createdAt: DateTime(2026, 12, 1),
  updatedAt: DateTime(2026, 12, 1),
  deviceId: 'd',
  rev: 1,
  ledgerId: 1,
  name: name,
  colorSlot: id,
  sortOrder: id,
  isDefault: id == 1,
);

class FakeBackend extends ChangeNotifier implements SyncBackend {
  FakeBackend(this.mode, {this.status = SyncStatus.off, this.identity = LedgerIdentity.local});

  @override
  LedgerMode mode;
  @override
  SyncStatus status;
  @override
  LedgerIdentity identity;

  int syncCalls = 0;
  Object? syncError;
  File? original;
  final List<String> fetched = [];

  void emit(SyncStatus next) {
    status = next;
    notifyListeners();
  }

  @override
  Future<void> syncNow() async {
    syncCalls++;
    if (syncError != null) throw syncError!;
  }

  @override
  Future<File?> fetchOriginal(String sha256, Directory into) async {
    fetched.add(sha256);
    return original;
  }

  @override
  Future<void> start() async {}
  @override
  void onForeground() {}
  @override
  void onBackground() {}
  @override
  Future<void> stop() async {}
}

class FakeLedgerManager extends ChangeNotifier implements LedgerManager {
  FakeLedgerManager(this.ledgers, {String? activeId}) : _activeId = activeId ?? ledgers.firstOrNull?.localId;

  @override
  List<LocalLedger> ledgers;
  String? _activeId;

  final List<String> calls = [];
  Object? error;

  /// 需要真的写数据库的测试自己放进来。
  final Map<String, LedgerRuntime> runtimes = {};
  MediaStore? store;

  LedgerRuntime _runtime(String id) => runtimes.putIfAbsent(
    id,
    () => LedgerRuntime(
      localId: id,
      db: AppDatabase(NativeDatabase.memory(), deviceId: 'test'),
      mediaStore: store ?? MediaStore(Directory('/unused')),
      backendFactory: (_) => LocalBackend(),
    ),
  );

  Future<void> _do(String call) async {
    calls.add(call);
    if (error != null) throw error!;
  }

  void _replace(String id, LocalLedger Function(LocalLedger) change) {
    ledgers = [for (final l in ledgers) l.localId == id ? change(l) : l];
    notifyListeners();
  }

  String? _visitId;

  @override
  LedgerRuntime get active => _runtime(_visitId ?? _activeId!);

  @override
  LedgerRuntime get current => _runtime(_activeId!);

  @override
  Future<void> visit(String localId) async {
    await _do('visit $localId');
    _visitId = localId == _activeId ? null : localId;
    notifyListeners();
  }

  @override
  Future<void> closeVisit() async {
    await _do('closeVisit');
    _visitId = null;
    notifyListeners();
  }

  @override
  Future<LedgerRuntime> open(String localId) async => _runtime(localId);

  @override
  Future<void> activate(String localId) async {
    await _do('activate $localId');
    _activeId = localId;
    _visitId = null;
    notifyListeners();
  }

  @override
  Future<LocalLedger> create({
    required String name,
    required LedgerMode mode,
    String? ledgerUuid,
    LedgerState state = LedgerState.ready,
    bool seed = true,
  }) async {
    await _do('create $name ${mode.name} ${state.name} seed=$seed');
    final ledger = testLedger('new', name, mode: mode, state: state, uuid: ledgerUuid);
    ledgers = [...ledgers, ledger];
    notifyListeners();
    return ledger;
  }

  @override
  Future<void> rename(String localId, String name) async {
    await _do('rename $localId $name');
    _replace(localId, (l) => testLedger(l.localId, name, mode: l.mode, state: l.state, uuid: l.ledgerUuid));
  }

  @override
  Future<void> setState(String localId, LedgerState state) async {
    await _do('state $localId ${state.name}');
    _replace(localId, (l) => testLedger(l.localId, l.name, mode: l.mode, state: state, uuid: l.ledgerUuid));
  }

  @override
  Future<void> reloadBackend(String localId) => _do('reload $localId');

  @override
  Future<void> deleteLocal(String localId) async {
    await _do('delete $localId');
    ledgers = [for (final l in ledgers) if (l.localId != localId) l];
    notifyListeners();
  }
}

class FakeConverter implements LedgerConverter {
  ConvertPlan? result;
  Object? planError;
  Completer<void>? planGate;
  StreamController<ConvertProgress> steps = StreamController();

  final List<String> calls = [];
  ServerTarget? server;
  bool? acceptMissing;
  FakeLedgerManager? manager;

  /// 账本恢复之后仍要告诉用户的话。
  String? abandonNote;

  @override
  Future<ConvertPlan> plan(String localId, LedgerMode to) async {
    calls.add('plan $localId ${to.name}');
    await planGate?.future;
    if (planError != null) throw planError!;
    return result!;
  }

  @override
  Stream<ConvertProgress> convert(
    String localId,
    LedgerMode to, {
    ServerTarget? server,
    bool acceptMissing = false,
  }) {
    calls.add('convert $localId ${to.name}');
    this.server = server;
    this.acceptMissing = acceptMissing;
    return steps.stream;
  }

  @override
  Future<void> abandon(String localId) async {
    calls.add('abandon $localId');
    await manager?.setState(localId, LedgerState.ready);
    if (abandonNote case final note?) throw ConvertException(note);
  }

  @override
  Future<void> releaseHandoff(String localId) async {
    calls.add('release $localId');
    await manager?.setState(localId, LedgerState.ready);
  }
}

class FakeImporter implements LedgerImporter {
  ImportPlan? result;
  Object? planError;
  Object? runError;
  Completer<void>? runGate;
  final List<String> calls = [];
  Map<String, String?>? members;

  @override
  Future<ImportPlan> plan({required String sourceId, required String targetId}) async {
    calls.add('plan $sourceId→$targetId');
    if (planError != null) throw planError!;
    return result!;
  }

  @override
  Future<void> run({
    required String sourceId,
    required String targetId,
    required Map<String, String?> members,
  }) async {
    calls.add('run $sourceId→$targetId');
    this.members = members;
    await runGate?.future;
    if (runError != null) throw runError!;
  }
}

class FakePairing extends ChangeNotifier implements PairingSession {
  FakePairing(this.status, {this.qrText, this.expiresAt, this.joinedLedgerId});

  @override
  PairingStatus status;
  @override
  String? qrText;
  @override
  DateTime? expiresAt;
  @override
  String? joinedLedgerId;

  final List<String> calls = [];
  Object? error;

  void emit(PairingStatus next) {
    status = next;
    notifyListeners();
  }

  Future<void> _do(String call) async {
    calls.add(call);
    if (error != null) throw error!;
  }

  @override
  Future<void> approve() => _do('approve');
  @override
  Future<void> reject() => _do('reject');
  @override
  Future<void> cancel() => _do('cancel');
}

PeerDevice testDevice(
  String id,
  String name, {
  String member = 'm-me',
  bool self = false,
  bool online = false,
  DateTime? last,
  P2pErrorCode? error,
}) => PeerDevice(
  deviceId: id,
  publicKey: Uint8List(32),
  name: name,
  memberUuid: member,
  isSelf: self,
  online: online,
  lastSyncAt: last,
  lastError: error,
);

class FakeP2pLedger extends ChangeNotifier implements P2pLedgerService {
  FakeP2pLedger({this.devices = const [], this.conflicts = const [], this.attempts = const []});

  @override
  LedgerMoved? moved;
  @override
  List<PeerDevice> devices;
  @override
  Future<void> get ready async {}
  @override
  List<ConflictEntry> conflicts;
  @override
  List<ConnectAttempt> attempts;

  final List<String> calls = [];
  final List<InviteAs> invited = [];
  final List<FakePairing> sessions = [];
  Object? error;
  Completer<void>? gate;

  Future<void> _do(String call) async {
    calls.add(call);
    await gate?.future;
    if (error != null) throw error!;
  }

  @override
  Future<PairingSession> invite(InviteAs who) async {
    invited.add(who);
    await _do('invite');
    return sessions.removeAt(0);
  }

  @override
  Future<void> removeDevice(String deviceId) async {
    await _do('remove $deviceId');
    devices = [for (final d in devices) if (d.deviceId != deviceId) d];
    notifyListeners();
  }

  @override
  Future<void> renameThisDevice(String name) => _do('rename $name');

  @override
  Future<void> restoreConflict(int id) => _do('restore $id');

  @override
  Future<void> markConflictsSeen() async {
    calls.add('seen');
    conflicts = [
      for (final e in conflicts)
        ConflictEntry(
          id: e.id,
          table: e.table,
          rowUuid: e.rowUuid,
          lost: e.lost,
          kept: e.kept,
          lostDeviceName: e.lostDeviceName,
          createdAt: e.createdAt,
          state: e.state == ConflictState.fresh ? ConflictState.seen : e.state,
          keptDeleted: e.keptDeleted,
        ),
    ];
    notifyListeners();
  }
}

class FakeNode extends ChangeNotifier implements P2pNodeService {
  FakeNode({
    this.settings = const P2pSettings(),
    this.builtInSignalUrl = '',
    this.running = true,
    this.signalConnected = false,
    this.notificationAllowed = false,
    this.batteryUnrestricted = false,
  });

  @override
  P2pSettings settings;
  @override
  String builtInSignalUrl;
  @override
  bool running;
  @override
  bool signalConnected;
  @override
  bool notificationAllowed;
  @override
  bool batteryUnrestricted;

  Object? error;
  final List<String> calls = [];
  final List<FakePairing> sessions = [];

  @override
  Future<void> updateSettings(P2pSettings next) async {
    calls.add('update');
    if (error != null) throw error!;
    settings = next;
    notifyListeners();
  }

  @override
  Future<void> requestNotification() async {
    calls.add('notification');
    notificationAllowed = true;
    notifyListeners();
  }

  @override
  Future<void> openBatterySettings() async => calls.add('battery');

  @override
  Future<PairingSession> join(String qrText) async {
    calls.add('join $qrText');
    if (error != null) throw error!;
    return sessions.removeAt(0);
  }
}

class _NoPrefs extends Fake implements SharedPreferences {}

/// 没登录的账号。
ServerAccount signedOutAccount() => ServerAccount(prefs: _NoPrefs(), secrets: MemorySecretStore());

/// 打开 [page]；跳去别的页面时显示「→ 路径」，方便断言。
Future<GoRouter> pumpLedgerPage(
  WidgetTester tester,
  Widget page, {
  List<Override> overrides = const [],
  List<Member> members = const [],
  LedgerIdentity identity = const LedgerIdentity(memberUuid: 'm-me', ownerKey: 'm-me', displayName: '小明'),
  DateTime? lastBackup,
  String themeId = defaultThemeId,
  double textScale = 1,
  Size size = const Size(390, 1600),
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  final router = GoRouter(
    initialLocation: '/page',
    routes: [
      GoRoute(path: '/page', builder: (_, _) => page),
      for (final path in [
        AppRoutes.home,
        AppRoutes.settings,
        AppRoutes.account,
        AppRoutes.accountSecurity,
        AppRoutes.settingsAiChannel,
        AppRoutes.settingsBackup,
        AppRoutes.settingsAi,
        AppRoutes.settingsCategories,
        AppRoutes.settingsAccounts,
        AppRoutes.ledgersMine,
        AppRoutes.ledgerNew,
        AppRoutes.ledgerSettings,
        AppRoutes.ledgerSyncMode,
        AppRoutes.ledgerImport,
        AppRoutes.ledgerMoved,
        AppRoutes.p2pDevices,
        AppRoutes.p2pInvite,
        AppRoutes.p2pJoin,
        AppRoutes.p2pConflicts,
        AppRoutes.p2pSettings,
        AppRoutes.p2pDiagnostics,
      ])
        GoRoute(path: path, builder: (_, _) => Scaffold(body: Text('→ $path'))),
    ],
  );
  addTearDown(router.dispose);
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        ledgerIdentityProvider.overrideWithValue(identity),
        membersProvider.overrideWith((ref) => Stream.value(members)),
        categoriesProvider.overrideWith((ref) => Stream.value(const [])),
        tagsProvider.overrideWith((ref) => Stream.value(const [])),
        itemTypesProvider.overrideWith((ref) => Stream.value(const [])),
        lastFullBackupProvider.overrideWith((ref) async => lastBackup),
        ...overrides,
      ],
      child: MaterialApp.router(
        theme: buildAppTheme(themeSpecById(themeId)),
        routerConfig: router,
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context).copyWith(textScaler: TextScaler.linear(textScale)),
          child: child!,
        ),
      ),
    ),
  );
  // 有进度条的页面不会静止，不能用 pumpAndSettle。
  await tester.pump();
  await tester.pump();
  return router;
}

Finder key(String value) => find.byKey(ValueKey(value));

Future<void> tapKey(WidgetTester tester, String value) async {
  await tester.ensureVisible(key(value));
  await tester.pump();
  await tester.tap(key(value));
  await settle(tester);
}

/// 走完弹窗和跳转动画；页面上有转圈时也能用。
Future<void> settle(WidgetTester tester) async {
  for (var i = 0; i < 6; i++) {
    await tester.pump(const Duration(milliseconds: 120));
  }
}

/// 把整页滚一遍，途中有溢出就失败。
Future<void> expectScrollsClean(WidgetTester tester) async {
  expect(tester.takeException(), isNull);
  final position = tester.state<ScrollableState>(find.byType(Scrollable).first).position;
  while (position.pixels < position.maxScrollExtent) {
    position.jumpTo((position.pixels + 300).clamp(0, position.maxScrollExtent));
    await tester.pump(const Duration(milliseconds: 50));
    expect(tester.takeException(), isNull, reason: '滚到 ${position.pixels}');
  }
}
