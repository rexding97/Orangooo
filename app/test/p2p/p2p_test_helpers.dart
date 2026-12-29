import 'dart:async';
import 'dart:math';
import 'dart:typed_data';

import 'package:chengtuan_ledger/p2p/identity/device_identity.dart';
import 'package:chengtuan_ledger/p2p/identity/membership.dart';
import 'package:chengtuan_ledger/p2p/p2p_contracts.dart';
import 'package:chengtuan_ledger/p2p/session/message_channel.dart';
import 'package:chengtuan_ledger/p2p/session/p2p_session.dart';
import 'package:chengtuan_ledger/sync/sync_models.dart';
import 'package:chengtuan_ledger/sync/versions/version_contracts.dart';
import 'package:flutter_test/flutter_test.dart';

const String testLedger = '3f0c4c5e-0f5b-4b7e-9a53-1f6a5a0f0001';
const Set<String> testTables = {'bills', 'attachments', 'ledgers'};

/// 固定种子生成身份，测试可重复。
Future<DeviceIdentity> identity(int n) => DeviceIdentity.fromSeed(List.filled(32, n));

/// 等条件成立，不靠固定时长猜。
Future<void> until(bool Function() ready, [String? what]) async {
  final clock = Stopwatch()..start();
  while (!ready()) {
    if (clock.elapsed > const Duration(seconds: 5)) fail('等不到${what ?? '结果'}');
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

Matcher throwsP2p(P2pErrorCode code) =>
    throwsA(isA<P2pException>().having((e) => e.code, 'code', code));

class MemorySecretStore implements SecretStore {
  final Map<String, String> values = {};
  bool failReads = false, dropWrites = false;
  int writes = 0;

  @override
  Future<String?> read(String key) async =>
      failReads ? throw StateError('模拟系统安全存储出错') : values[key];
  @override
  Future<void> write(String key, String value) async {
    writes++;
    if (!dropWrites) values[key] = value;
  }

  @override
  Future<void> delete(String key) async => values.remove(key);
}

class MemoryMembershipStore implements MembershipStore {
  String? root;
  final List<Map<String, dynamic>> ops = [];
  bool failSaves = false;

  @override
  Future<({String? root, List<Map<String, dynamic>> ops})> load() async =>
      (root: root, ops: [...ops]);

  @override
  Future<void> save({
    required String root,
    required List<MemberOp> added,
    required DeviceRoster roster,
    bool replace = false,
  }) async {
    if (failSaves) throw StateError('模拟写入失败');
    if (replace) ops.clear();
    this.root = root;
    ops.addAll([for (final op in added) op.raw]);
  }
}

/// 内存里的一对直连，行为与真的一致：有序、可靠、单条有上限、断开后流结束。
class MemoryLink implements PeerLink {
  MemoryLink._(this.remoteDeviceId, this.remotePublicKey, this.fingerprints);

  static (MemoryLink, MemoryLink) pair(DeviceIdentity a, DeviceIdentity b, {String tag = '1'}) {
    final fa = 'FP-A-$tag', fb = 'FP-B-$tag';
    final left = MemoryLink._(b.deviceId, b.publicKey, (local: fa, remote: fb));
    final right = MemoryLink._(a.deviceId, a.publicKey, (local: fb, remote: fa));
    left._other = right;
    right._other = left;
    return (left, right);
  }

  late final MemoryLink _other;
  final _inbox = StreamController<Uint8List>();
  bool closed = false;
  final List<Uint8List> sent = [];

  /// 发出这么多条之后突然断线。
  int? cutAfter;
  int bytesSent = 0;

  /// 对方已经收到，但这边的发送过一会儿才返回：对方回得比发送返回还快。
  Duration? returnsLate;

  @override
  final String remoteDeviceId;
  @override
  final Uint8List remotePublicKey;
  @override
  final ({String local, String remote}) fingerprints;
  @override
  PathKind get path => PathKind.host;
  @override
  Stream<Uint8List> get messages => _inbox.stream;

  @override
  Future<void> send(Uint8List message) async {
    await Future<void>.delayed(Duration.zero);
    if (closed) throw const P2pException(P2pErrorCode.directUnavailable, 'link_closed');
    if (message.length > maxPeerMessageBytes) throw ArgumentError('过大');
    if (cutAfter case final limit? when sent.length >= limit) {
      await close();
      throw const P2pException(P2pErrorCode.directUnavailable, 'cut');
    }
    sent.add(message);
    bytesSent += message.length;
    _other._inbox.add(message);
    if (returnsLate case final late?) await Future<void>.delayed(late);
  }

  /// 绕过上限和分帧，直接塞给对方。
  void inject(Uint8List message) => _other._inbox.add(message);

  @override
  Future<void> close([String? reason]) async {
    if (closed) return;
    closed = true;
    _other.closed = true;
    unawaited(_inbox.close());
    unawaited(_other._inbox.close());
  }
}

String _replica(Random random) =>
    List.generate(32, (_) => random.nextInt(16).toRadixString(16)).join();

/// 规则与真实现一致的最小版本：先比 cl，再比 hlc；没有变化不记新序号。
class FakeVersionStore implements VersionStore {
  FakeVersionStore(int seed) : replica = _replica(Random(seed));

  String replica;
  int seq = 0;
  int _clock = 1000;
  final Map<String, (VersionedRecord, int)> rows = {};
  final Map<String, PeerCursor> cursors = {};
  final Map<String, int> acked = {};
  int applyCalls = 0, reconciles = 0;
  final List<int> appliedSizes = [];
  bool failApply = false;
  Duration applyDelay = Duration.zero;
  bool stopped = false;

  void edit(String uuid, String value, {String table = 'bills', bool delete = false}) {
    final old = rows['$table/$uuid']?.$1.version;
    seq++;
    final at = (++_clock).toString().padLeft(13, '0');
    var cl = old?.cl ?? 0;
    if (cl.isOdd != delete) cl++;
    rows['$table/$uuid'] = (
      VersionedRecord(
        table: table,
        uuid: uuid,
        version: RowVersion(cl: cl, hlc: '$at-000000-$replica', vv: {...?old?.vv, replica: seq}),
        record: SyncRecord(
          table: table,
          uuid: uuid,
          rev: 1,
          updatedAt: '',
          deviceId: replica,
          data: {'v': value},
        ),
      ),
      seq,
    );
  }

  String? value(String uuid, {String table = 'bills'}) {
    final row = rows['$table/$uuid']?.$1;
    return row == null || row.version.deleted ? null : row.record!.data['v'] as String;
  }

  Map<String, String> snapshot() => {
        for (final e in rows.entries)
          e.key: '${e.value.$1.version.cl}|${e.value.$1.version.hlc}|${e.value.$1.record!.data}',
      };

  @override
  Future<String> replicaId() async => replica;
  @override
  Future<int> currentSeq() async => seq;

  @override
  Future<ChangeBatch> changesSince(int from, {required int upTo, int limit = 256}) async {
    final all = rows.values.where((r) => r.$2 > from && r.$2 <= upTo).toList()
      ..sort((a, b) => a.$2.compareTo(b.$2));
    final page = all.take(limit).toList();
    final more = all.length > page.length;
    return ChangeBatch(
      records: [for (final r in page) r.$1],
      toSeq: more ? page.last.$2 : upTo,
      more: more,
    );
  }

  @override
  Future<ApplyReport> apply(
    List<VersionedRecord> records, {
    required String fromDevice,
    PeerCursor? advance,
  }) async {
    applyCalls++;
    await Future<void>.delayed(applyDelay);
    expect(stopped, isFalse, reason: '会话已停止，不应再写数据库');
    if (failApply) throw StateError('模拟数据库出错');
    appliedSizes.add(records.length);
    var applied = 0, conflicts = 0;
    for (final r in records) {
      final key = '${r.table}/${r.uuid}', local = rows[key]?.$1;
      if (local == null) {
        rows[key] = (r, ++seq);
        applied++;
        continue;
      }
      final a = local.version, b = r.version;
      final byCl = b.cl.compareTo(a.cl);
      final remoteWins = byCl != 0 ? byCl > 0 : b.hlc.compareTo(a.hlc) > 0;
      final vv = {...a.vv};
      b.vv.forEach((k, v) => vv[k] = max(vv[k] ?? 0, v));
      bool covers(Map<String, int> x, Map<String, int> y) =>
          y.entries.every((e) => (x[e.key] ?? 0) >= e.value);
      if (!covers(a.vv, b.vv) && !covers(b.vv, a.vv)) conflicts++;
      final winner = remoteWins ? r : local;
      if (!remoteWins && covers(a.vv, b.vv)) continue;
      rows[key] = (
        VersionedRecord(
          table: r.table,
          uuid: r.uuid,
          version: RowVersion(cl: winner.version.cl, hlc: winner.version.hlc, vv: vv),
          record: winner.record,
        ),
        ++seq,
      );
      applied++;
    }
    if (advance != null) cursors[advance.deviceId] = advance;
    return ApplyReport(applied: applied, conflicts: conflicts);
  }

  @override
  Future<PeerCursor?> cursorOf(String deviceId, {required String replicaId}) async {
    final cursor = cursors[deviceId];
    return cursor?.replicaId == replicaId ? cursor : null;
  }

  @override
  Future<void> saveAcked(String deviceId, {required String replicaId, required int seq}) async =>
      acked[deviceId] = seq;
  @override
  Future<int> pendingFor(Iterable<String> deviceIds) async => 0;
  @override
  Future<void> rebuildBaseline() async {}
  @override
  Future<void> reconcileDerived() async => reconciles++;
}

const SessionTimings fastSession = SessionTimings(
  hello: Duration(seconds: 2),
  ack: Duration(seconds: 5),
  blobStall: Duration(seconds: 2),
  // 全量检查时两片测试同时跑，CPU 占满后 250 毫秒内图片可能还没到，会话就当作传完了。
  idle: Duration(milliseconds: 800),
);

/// 一台测试设备：身份 + 名单 + 数据。
class TestDevice {
  TestDevice._(this.id, this.versions);

  static Future<TestDevice> create(int n) async =>
      TestDevice._(await identity(n), FakeVersionStore(n));

  final DeviceIdentity id;
  final FakeVersionStore versions;
  late MembershipBook members;
  DateTime Function() now = DateTime.now;

  SessionLedger ledger({int schema = 14}) => SessionLedger(
        ledgerUuid: testLedger,
        schemaVersion: schema,
        tables: testTables,
        versions: versions,
        members: members,
      );

  Future<void> openMembers() async =>
      members = await MembershipBook.open(MemoryMembershipStore(), testLedger);
}

/// 建好 [count] 台互相认识的设备，第一台是创建者。
Future<List<TestDevice>> family(int count) async {
  final devices = [for (var i = 1; i <= count; i++) await TestDevice.create(i)];
  await devices.first.openMembers();
  await devices.first.members.createRoot(devices.first.id, name: '设备1', memberUuid: 'm1');
  for (var i = 1; i < count; i++) {
    await devices.first.members.add(devices.first.id,
        publicKey: devices[i].id.publicKey, name: '设备${i + 1}', memberUuid: 'm${i + 1}');
  }
  for (final d in devices.skip(1)) {
    await d.openMembers();
    await d.members.bootstrap(
      root: devices.first.id.deviceId,
      remote: devices.first.members.export(),
      inviter: devices.first.id.deviceId,
      me: d.id,
    );
  }
  return devices;
}

P2pSession initiate(TestDevice me, MemoryLink link, {SessionLedger? ledger}) =>
    P2pSession.initiate(
      channel: MessageChannel(link),
      identity: me.id,
      ledger: ledger ?? me.ledger(),
      timings: fastSession,
      now: me.now,
    );

P2pSession respond(TestDevice me, MemoryLink link, {SessionLedger? ledger}) => P2pSession.respond(
      channel: MessageChannel(link),
      identity: me.id,
      resolve: (uuid) => uuid == testLedger ? ledger ?? me.ledger() : null,
      timings: fastSession,
      now: me.now,
    );

/// 两台设备完整同步一次，等空闲断开。
Future<(SessionResult, SessionResult)> syncPair(TestDevice a, TestDevice b) async {
  final (la, lb) = MemoryLink.pair(a.id, b.id);
  final results = await Future.wait([initiate(a, la).run(), respond(b, lb).run()]);
  return (results[0], results[1]);
}
