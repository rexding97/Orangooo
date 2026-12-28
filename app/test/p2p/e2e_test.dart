import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:chengtuan_ledger/data/backup/handoff.dart';
import 'package:flutter/services.dart';
import 'package:chengtuan_ledger/data/database/app_database.dart' hide RowVersion;
import 'package:chengtuan_ledger/data/ledgers/ledger_contracts.dart';
import 'package:chengtuan_ledger/data/ledgers/ledger_manager.dart';
import 'package:chengtuan_ledger/data/ledgers/ledger_storage.dart';
import 'package:chengtuan_ledger/data/ledgers/ledger_preferences.dart';
import 'package:chengtuan_ledger/p2p/net/lan_discovery.dart';
import 'package:chengtuan_ledger/p2p/net/p2p_platform.dart';
import 'package:chengtuan_ledger/p2p/net/webrtc_transport.dart';
import 'package:chengtuan_ledger/p2p/p2p_backend.dart';
import 'package:chengtuan_ledger/p2p/p2p_contracts.dart';
import 'package:chengtuan_ledger/p2p/p2p_convert_adapter.dart';
import 'package:chengtuan_ledger/p2p/p2p_node.dart';
import 'package:chengtuan_ledger/sync/convert/convert_contracts.dart';
import 'package:chengtuan_ledger/sync/convert/ledger_converter.dart';
import 'package:chengtuan_ledger/sync/convert/moved_ledger.dart';
import 'package:chengtuan_ledger/sync/server_backend.dart';
import 'package:chengtuan_ledger/sync/server_ledgers.dart';
import 'package:chengtuan_ledger/sync/sync_backend.dart';
import 'package:chengtuan_ledger/sync/sync_service.dart';
import 'package:drift/drift.dart' show QueryExecutor;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import '../convert_test_helpers.dart' show AttachForTest, ConvertServer;
import 'p2p_test_helpers.dart' show MemorySecretStore;
import 'webrtc_test.dart' show FakeRtc;

/// 从启动到同步全部走正式代码：真数据库、真图片目录、真局域网 TCP、真配对和会话。
/// 只有 WebRTC 原生连接、系统服务发现和安全存储是假的。
class _Storage implements LedgerStorage {
  _Storage(this.root);
  final Directory root;
  Directory get docs => Directory(p.join(root.path, 'docs'))..createSync(recursive: true);
  Directory get support => Directory(p.join(root.path, 'support'))..createSync(recursive: true);

  @override
  QueryExecutor openDatabase(String name) =>
      NativeDatabase(File(p.join(docs.path, '$name.sqlite')));
  @override
  Future<Directory> mediaParent(String mediaRoot) async =>
      Directory(p.join(support.path, mediaRoot));
  @override
  Future<void> deleteDatabase(String name) => deleteDatabaseFiles(docs, name);
  @override
  Future<void> deleteMedia(String mediaRoot) => deleteMediaFiles(support, mediaRoot);
}

/// 一个 Wi-Fi：谁注册了服务，其他人就能发现。
class _Wifi {
  final Map<_Platform, (String, int)> services = {};
  late List<String> hosts;

  void announce(_Platform from) {
    for (final other in services.keys) {
      if (other == from) continue;
      final (id, port) = services[from]!;
      other.lanEvents.add(LanServiceFound(id, hosts: hosts, port: port));
      final (otherId, otherPort) = services[other]!;
      from.lanEvents.add(LanServiceFound(otherId, hosts: hosts, port: otherPort));
    }
  }
}

class _Platform extends P2pPlatform {
  _Platform(this.wifi, this.name);
  final _Wifi wifi;
  final String name;
  final lanEvents = StreamController<LanServiceEvent>.broadcast();
  bool keepAlive = false;

  @override
  NetworkState get network => const NetworkState(connected: true, wifi: true, metered: false);
  @override
  Stream<LanServiceEvent> get events => lanEvents.stream;
  @override
  Future<void> attach() async {}
  @override
  Future<void> detach() async {}
  @override
  Future<String> deviceModel() async => name;
  @override
  Future<bool> notificationAllowed() async => true;
  @override
  Future<bool> batteryUnrestricted() async => true;
  @override
  Future<void> setStatus(KeepAliveStatus status) async {}
  @override
  Future<bool> setKeepAlive({required bool enabled, required bool startOnBoot}) async =>
      keepAlive = enabled;

  @override
  Future<void> start({required String serviceId, required int port}) async {
    wifi.services[this] = (serviceId, port);
    scheduleMicrotask(() => wifi.announce(this));
  }

  @override
  Future<void> stop() async {
    final service = wifi.services.remove(this);
    if (service == null) return;
    for (final other in wifi.services.keys) {
      other.lanEvents.add(LanServiceLost(service.$1));
    }
  }
}

class _Transport extends WebRtcTransport implements NodeTransport {
  _Transport({
    required super.identity,
    required super.lookup,
    required super.stunServers,
    required super.factory,
  });
}

late ConvertServer _server;
const _url = 'http://127.0.0.1:1';

class _Phone {
  _Phone(this.name, this.root, this.wifi, this.rtc, this.prefs);

  final String name;
  final Directory root;
  final _Wifi wifi;
  final FakeRtc rtc;
  final SharedPreferences prefs;
  final server = _server;
  final secrets = MemorySecretStore();
  late DriftLedgerConverter converter;
  late _Platform platform;
  late P2pNode node;
  late DriftLedgerManager manager;
  bool running = false;

  Future<void> start() async {
    platform = _Platform(wifi, name);
    node = P2pNode(
      prefs: prefs,
      secrets: secrets,
      platform: platform,
      lanHosts: () async => wifi.hosts,
      transportFactory: ({required identity, required lookup, required stunServers}) => _Transport(
        identity: identity,
        lookup: lookup,
        stunServers: stunServers,
        factory: rtc.create,
      ),
    );
    await node.loadSettings();
    manager = await bootstrapLedgers(
      prefs: prefs,
      storage: _Storage(root),
      onCreated: (m) => node.manager = m,
      backendFactory: (runtime, mode) => mode == LedgerMode.p2p
          ? P2pBackend(runtime: runtime, node: node, debounce: const Duration(milliseconds: 50))
          : ServerBackend(
              SyncService(
                db: runtime.db,
                mediaStore: runtime.mediaStore,
                prefs: LedgerPreferences.scope(prefs, runtime.localId),
                apiFactory: server,
                debounceDuration: const Duration(milliseconds: 50),
              ),
            ),
    );
    converter = DriftLedgerConverter(
      manager: manager,
      p2p: P2pConvertAdapter(manager),
      apiFactory: server,
    );
    node.prepareExisting = converter.prepareExisting;
    manager.startBackgroundTasks();
    running = true;
  }

  Future<void> stop() async {
    if (!running) return;
    running = false;
    await manager.close();
    node.dispose();
    await pumpEventQueue();
  }

  SyncService get service => (manager.active.backend as ServerBackend).service;
  Future<void> convert(LedgerMode to, {ServerTarget? target}) =>
      converter.convert(manager.active.localId, to, server: target).drain<void>();

  AppDatabase get db => manager.active.db;
  P2pBackend get backend => manager.active.backend as P2pBackend;

  Future<List<Object?>> column(String sql) async => [
    for (final r in await db.customSelect(sql).get()) r.data.values.first,
  ];

  Future<void> addBill(String uuid, int cents) => db
      .customStatement(
        'INSERT INTO bills (uuid, created_at, updated_at, ledger_id, member_id, type, amount, occurred_at) '
        "SELECT ?, 1700000000, 1700000000, l.id, (SELECT MIN(id) FROM members), 'expense', ?, 1700000000 "
        'FROM ledgers l LIMIT 1',
        [uuid, cents],
      )
      .then((_) => db.markTablesUpdated([db.bills]));

  Future<void> setAmount(String uuid, int cents) => db
      .customStatement(
        'UPDATE bills SET amount = ?, rev = rev + 1 WHERE uuid = ?',
        [cents, uuid],
      )
      .then((_) => db.markTablesUpdated([db.bills]));

  Future<String> bills() async =>
      '${await column("SELECT uuid || ':' || amount FROM bills WHERE deleted_at IS NULL ORDER BY uuid")}';
}

Future<void> eventually(FutureOr<bool> Function() check, String what) async {
  final clock = Stopwatch()..start();
  while (!await check()) {
    if (clock.elapsed > const Duration(seconds: 15)) fail('等不到：$what');
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
}

void main() {
  late Directory tmp;
  late _Wifi wifi;
  late FakeRtc rtc;
  final phones = <_Phone>[];

  /// 模拟库只有一份全局设置，三台手机各用一个前缀隔开。
  Future<_Phone> phone(String name) async {
    SharedPreferences.setMockInitialValues({});
    SharedPreferences.resetStatic();
    final result = _Phone(
      name,
      Directory(p.join(tmp.path, name))..createSync(),
      wifi,
      rtc,
      await SharedPreferences.getInstance(),
    );
    phones.add(result);
    await result.start();
    return result;
  }

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('p2p_e2e');
    wifi = _Wifi()..hosts = await localLanHosts();
    rtc = FakeRtc();
    _server = ConvertServer()
      ..account('demo')
      ..account('guest', book: '客人家');
  });

  tearDown(() async {
    for (final phone in phones) {
      await phone.stop();
    }
    phones.clear();
    await tmp.delete(recursive: true);
  });

  /// 新建一本直连账本并切换过去。
  Future<void> createShared(_Phone phone) async {
    final ledger = await phone.manager.create(name: '我们家', mode: LedgerMode.p2p);
    await phone.manager.activate(ledger.localId);
    await eventually(() => phone.backend.devices.isNotEmpty, '创建者进入名单');
  }

  Future<PairingSession> pair(_Phone host, _Phone guest, InviteAs who) async {
    final invite = await host.backend.invite(who);
    final join = await guest.node.join(invite.qrText!);
    await eventually(
      () =>
          (invite.status.step == PairingStep.confirmCode &&
              join.status.step == PairingStep.confirmCode) ||
          join.status.step == PairingStep.failed,
      '双方显示校验码',
    );
    expect(join.status.error, isNull);
    expect(join.status.code, invite.status.code);
    await invite.approve();
    await eventually(
      () => join.status.step == PairingStep.done || join.status.step == PairingStep.failed,
      '加入完成',
    );
    return join;
  }

  Future<void> joinOk(_Phone host, _Phone guest, InviteAs who) async {
    final join = await pair(host, guest, who);
    expect(join.status.error, isNull);
    await guest.manager.activate(join.joinedLedgerId!);
  }

  test('仅本机的账本：不启动任何直连，也不生成设备身份', () async {
    final a = await phone('甲');
    await pumpEventQueue();
    expect(a.manager.active.backend.mode, LedgerMode.local);
    expect(wifi.services, isEmpty);
    expect(a.secrets.values, isEmpty);
    expect(a.platform.keepAlive, isFalse);
  });

  test('同机交接直连账本，受信设备重新邀请原成员后续传双方离线修改', () async {
    TestWidgetsFlutterBinding.ensureInitialized();
    final old = await phone('旧版'), peer = await phone('家人');
    await createShared(old);
    await old.addBill('b1', 1200);
    await joinOk(old, peer, const InviteMyDevice());
    await eventually(() => old.backend.devices.length == 2, '旧端看到已配对的家人');
    final replica = (await old.db.select(old.db.p2pClock).getSingle()).replicaId;
    await peer.stop();
    await old.addBill('b2', 300);
    await old.stop();

    const native = MethodChannel('orangooo/handoff');
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    late HandoffTicket ticket;
    final archive = File(p.join(tmp.path, 'verified.zip'));
    messenger.setMockMethodCallHandler(native, (call) async {
      final args = call.arguments as Map;
      if (call.method == 'publish') {
        ticket = HandoffTicket(args['session'], args['digest']);
        await File(args['path']).copy(archive.path);
      } else if (call.method == 'receive') {
        await archive.copy(args['path']);
      } else {
        expect(call.method, 'commit');
      }
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(native, null));
    await HandoffChannel(storage: old.manager.storage).publish(old.prefs);
    final next = await phone('新版');
    final channel = HandoffChannel(storage: next.manager.storage);
    final preview = await next.manager.previewHandoff(channel, ticket);
    final books = await next.manager.acceptHandoff(channel, preview);
    await preview.dispose();
    final received = books.singleWhere((l) => l.mode == LedgerMode.p2p);
    expect(received.state, LedgerState.handoff);
    await next.manager.activate(received.localId);
    expect(next.secrets.values, isEmpty);
    expect(await next.bills(), '[b1:1200, b2:300]');
    await expectLater(next.addBill('blocked', 100), throwsA(anything));
    await peer.start();
    await eventually(() => peer.backend.devices.isNotEmpty, '受信端已启动');
    await peer.addBill('b3', 400);
    await joinOk(peer, next, const InviteMyDevice());
    expect(next.manager.current.localId, received.localId);
    expect((await next.db.select(next.db.p2pClock).getSingle()).replicaId, isNot(replica));
    await eventually(() async => await peer.bills() == '[b1:1200, b2:300, b3:400]', '旧端未发的修改已传给家人');
    expect(await next.bills(), await peer.bills());
    await next.addBill('b4', 500);
    await eventually(() async => await peer.bills() == await next.bills(), '新端恢复写入和同步');
    expect(_server.calls, isEmpty);
  });

  test('扫码加入后两边一致，之后的改动自动互传', () async {
    final a = await phone('甲'), b = await phone('乙');
    await createShared(a);
    await a.addBill('b1', 1200);
    await joinOk(a, b, const InviteNewMember('小雨'));

    expect(await b.bills(), '[b1:1200]');
    expect(b.manager.ledgers.last.state, LedgerState.ready);
    expect(b.manager.ledgers.last.name, '我们家');
    // 原来那本仅本机的账本不受影响。
    expect(b.manager.ledgers, hasLength(2));
    expect(b.manager.ledgers.first.mode, LedgerMode.local);
    // 「我」就是刚建的成员，两边都认得。
    expect(b.backend.identity.displayName, '小雨');
    expect(b.backend.identity.ownerKey, b.backend.identity.memberUuid);
    await eventually(() => a.backend.devices.length == 2, '甲看到乙');
    expect(b.platform.keepAlive, isTrue);

    await b.addBill('b2', 300);
    await eventually(() async => await a.bills() == '[b1:1200, b2:300]', '乙的新账单到甲');
    await a.setAmount('b1', 1500);
    await eventually(() async => await b.bills() == '[b1:1500, b2:300]', '甲的修改到乙');
    await eventually(
      () => a.backend.status.phase == SyncPhase.idle && a.backend.status.pendingCount == 0,
      '甲显示已同步',
    );
    expect(a.backend.devices.firstWhere((d) => !d.isSelf).lastSyncAt, isNotNull);
  });

  test('App 重启后自动找回对方，离线期间的改动补上，同时修改留下冲突可以换回', () async {
    final a = await phone('甲'), b = await phone('乙');
    await createShared(a);
    await a.addBill('b1', 100);
    await joinOk(a, b, const InviteMyDevice());
    expect(b.backend.identity.memberUuid, a.backend.identity.memberUuid);

    await b.stop();
    await eventually(() => !a.backend.devices.any((d) => !d.isSelf && d.online), '乙离线');
    await a.setAmount('b1', 200);
    await eventually(() => a.backend.status.pendingCount > 0, '甲有待同步的改动');
    expect(a.backend.status.phase, SyncPhase.waitingPeer);
    await a.stop();
    await b.start();
    await b.setAmount('b1', 300);
    await a.start();

    await eventually(() async {
      final left = await a.bills();
      return left == await b.bills() && left == '[b1:300]';
    }, '两边都是后改的 300');
    await eventually(
      () => a.backend.conflicts.length == 1 && b.backend.conflicts.length == 1,
      '两边都有冲突记录',
    );
    final conflict = a.backend.conflicts.single;
    expect(conflict.lost['amount'], 200);
    await a.backend.restoreConflict(conflict.id);
    await eventually(() async => await b.bills() == '[b1:200]', '换回的内容传到乙');
    expect(await a.bills(), '[b1:200]');
    expect(a.backend.conflicts.single.state, ConflictState.restored);
  });

  test('三台设备：甲乙不直接见面，经过丙也能收到', () async {
    final a = await phone('甲'), b = await phone('乙'), c = await phone('丙');
    await createShared(a);
    await joinOk(a, b, const InviteMyDevice());
    await joinOk(a, c, const InviteMyDevice());
    await eventually(() => b.backend.devices.length == 3, '乙也知道丙');
    await a.stop();
    await b.addBill('from-b', 1);
    await eventually(() async => await c.bills() == '[from-b:1]', '乙直接给丙');
    await b.stop();
    await a.start();
    await eventually(() async => await a.bills() == '[from-b:1]', '丙转给甲');
  });

  test('移除后不再同步，数据留在各自手机；重新扫码可以换新身份加回来', () async {
    final a = await phone('甲'), b = await phone('乙');
    await createShared(a);
    await a.addBill('b1', 1);
    await joinOk(a, b, const InviteMyDevice());
    final old = b.backend.devices.firstWhere((d) => d.isSelf).deviceId;
    await a.backend.removeDevice(old);
    expect(a.backend.devices, hasLength(1));
    await a.addBill('secret', 9);
    await b.backend.syncNow();
    await eventually(() => b.backend.status.phase == SyncPhase.error, '乙知道自己被移除');
    expect(b.backend.status.message, P2pErrorCode.notMember.text);
    expect(await b.bills(), '[b1:1]');

    var join = await pair(a, b, const InviteMyDevice());
    if (join.status.error == P2pErrorCode.notMember) {
      join = await pair(a, b, const InviteMyDevice());
    }
    expect(join.status.error, isNull);
    expect(await b.bills(), '[b1:1, secret:9]');
    await eventually(() => a.backend.devices.length == 2, '甲重新看到乙');
    expect(a.backend.devices.map((d) => d.deviceId), isNot(contains(old)));
  });

  test('对方不同意：不留下半本账', () async {
    final a = await phone('甲'), b = await phone('乙');
    await createShared(a);
    final invite = await a.backend.invite(const InviteNewMember('陌生人'));
    final join = await b.node.join(invite.qrText!);
    await eventually(() => invite.status.step == PairingStep.confirmCode, '等待核对');
    await invite.reject();
    await eventually(() => join.status.step == PairingStep.failed, '加入失败');
    expect(join.status.error, P2pErrorCode.codeRejected);
    expect(b.manager.ledgers, hasLength(1));
    expect(await a.column("SELECT name FROM members WHERE name = '陌生人'"), isEmpty);
  });

  test('加入途中断线：刚建的空账本会删掉，再扫一次能成功', () async {
    final a = await phone('甲'), b = await phone('乙');
    await createShared(a);
    await a.addBill('b1', 5);
    final invite = await a.backend.invite(const InviteMyDevice());
    final join = await b.node.join(invite.qrText!);
    await eventually(() => join.status.step == PairingStep.confirmCode, '等待核对');
    void cut() {
      if (join.status.step == PairingStep.syncing) {
        for (final c in rtc.all) {
          unawaited(c.close());
        }
      }
    }

    join.addListener(cut);
    await invite.approve();
    await eventually(() => join.status.step == PairingStep.failed, '加入失败');
    await eventually(() => b.manager.ledgers.length == 1, '清掉半本账');
    await joinOk(a, b, const InviteMyDevice());
    expect(await b.bills(), '[b1:5]');
  });

  test('仅本机 → 直连 → 服务器：另一台收到通知，加入后认领自己的账', () async {
    final a = await phone('甲'), b = await phone('乙');
    await a.addBill('b1', 100);
    await a.convert(LedgerMode.p2p);
    expect(a.manager.active.backend.mode, LedgerMode.p2p);
    await joinOk(a, b, const InviteNewMember('小雨'));
    final shared = b.manager.active.localId, xiaoyu = b.backend.identity.memberUuid!;
    await b.addBill('b2', 200);
    await b.db.customStatement(
      "UPDATE bills SET member_id = (SELECT id FROM members WHERE uuid = '$xiaoyu') WHERE uuid = 'b2'",
    );
    await a.convert(
      LedgerMode.server,
      target: _server.target('demo', url: _url),
    );
    await eventually(() => a.manager.active.backend.mode == LedgerMode.server, '甲换成服务器同步');
    // 转化前会先把两边同步完，刚记的也带上了。
    expect(await a.bills(), '[b1:100, b2:200]');
    await eventually(() => b.backend.moved != null, '乙收到通知');
    final moved = b.backend.moved!;
    expect((moved.serverUrl, moved.byDeviceName), (_url, '甲'));

    await b.manager.activate(AppDatabase.firstLedgerId);
    await b.service.login(serverUrl: _url, username: 'guest', password: 'pass');
    final joined = await ServerLedgers(manager: b.manager, remote: () => b.service.remoteForTest).join(moved.inviteCode);
    final claim = MovedLedger(manager: b.manager, apiFactory: _server);
    final plan = await claim.plan(oldId: shared, newId: joined.localId);
    expect(plan.suggested, xiaoyu);
    await claim.claim(oldId: shared, newId: joined.localId, memberUuid: xiaoyu);
    expect(await b.bills(), '[b1:100, b2:200]');
    expect(
      await b.column("SELECT m.uuid FROM bills b JOIN members m ON m.id = b.member_id WHERE b.uuid = 'b2'"),
      [b.service.memberUuid],
    );
    await a.service.syncNow();
    await a.addBill('b3', 300);
    await a.service.syncNow();
    await b.service.syncNow();
    expect(await b.bills(), '[b1:100, b2:200, b3:300]');
  });

  test('直连 → 仅本机：数据保留，另一台看到它已退出', () async {
    final a = await phone('甲'), b = await phone('乙');
    await createShared(a);
    await a.addBill('b1', 100);
    await joinOk(a, b, const InviteMyDevice());
    await b.convert(LedgerMode.local);
    expect(b.manager.active.backend.mode, LedgerMode.local);
    expect(await b.bills(), '[b1:100]');
    await eventually(() => a.backend.devices.length == 1, '甲看到乙退出');
    expect(a.backend.status.phase, SyncPhase.idle);
    await eventually(() => !b.platform.keepAlive, '乙不再需要后台常驻');
  });

  test('两台都在用的服务器账本改成直连：扫码后原地转换，各自没同步的都在', () async {
    final a = await phone('甲'), b = await phone('乙');
    await a.service.login(serverUrl: _url, username: 'demo', password: 'pass');
    await b.service.login(serverUrl: _url, username: 'demo', password: 'pass');
    await a.addBill('b1', 100);
    await a.service.syncNow();
    await b.service.syncNow();
    expect(await b.bills(), '[b1:100]');
    await a.convert(LedgerMode.p2p);
    await a.addBill('a2', 1);
    await b.addBill('b2', 2);

    // 第一次中途断线：乙退回服务器同步，什么都不少。
    final invite = await a.backend.invite(const InviteMyDevice());
    final join = await b.node.join(invite.qrText!);
    await eventually(() => join.status.step == PairingStep.confirmCode, '等待核对');
    join.addListener(() {
      if (join.status.step != PairingStep.syncing) return;
      for (final c in rtc.all) {
        unawaited(c.close());
      }
    });
    await invite.approve();
    await eventually(() => join.status.step == PairingStep.failed, '加入失败');
    await eventually(() => b.manager.ledgers.single.state == LedgerState.ready, '乙恢复');
    expect(b.manager.ledgers.single.mode, LedgerMode.server);
    expect(await b.bills(), '[b1:100, b2:2]');
    expect(b.service.loggedIn, isTrue);

    await joinOk(a, b, const InviteMyDevice());
    expect(b.manager.ledgers, hasLength(1));
    expect(b.manager.active.backend.mode, LedgerMode.p2p);
    expect(await b.bills(), '[a2:1, b1:100, b2:2]');
    await eventually(() async => await a.bills() == '[a2:1, b1:100, b2:2]', '乙没同步的到甲');
  });

  test('没在界面上的直连账本照样同步；全程不碰服务器', () async {
    final requests = <Uri>[];
    await HttpOverrides.runZoned(() async {
      final a = await phone('甲'), b = await phone('乙');
      await createShared(a);
      await joinOk(a, b, const InviteMyDevice());
      final shared = b.manager.active.localId;
      // 就算库里残留着旧的登录信息，也不会拿去用。
      await b.db.customStatement(
        "INSERT OR REPLACE INTO sync_meta (key, value) VALUES ('token', 'old'), ('server_url', 'http://old.invalid')",
      );
      await b.manager.activate(AppDatabase.firstLedgerId);
      await a.addBill('b1', 7);
      final runtime = await b.manager.open(shared);
      await eventually(
        () async => (await runtime.db.select(runtime.db.bills).get()).length == 1,
        '后台收到',
      );
      expect(jsonEncode(runtime.backend.mode.name), '"p2p"');
      await b.stop();
      await b.start();
      await pumpEventQueue();
    }, createHttpClient: (_) => _RecordingHttp(requests));
    expect(requests, isEmpty);
  });
}

class _RecordingHttp extends Fake implements HttpClient {
  _RecordingHttp(this.requests);
  final List<Uri> requests;
  @override
  Future<HttpClientRequest> openUrl(String method, Uri url) {
    requests.add(url);
    throw const SocketException('测试里不允许联网');
  }
}
