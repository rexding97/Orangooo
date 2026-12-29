import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';

import '../../sync/versions/version_contracts.dart';
import '../identity/device_identity.dart';
import '../identity/membership.dart';
import '../identity/p2p_codec.dart';
import '../p2p_contracts.dart';
import 'blob_exchange.dart';
import 'blob_store.dart';
import 'message_channel.dart';

const int p2pProtocolVersion = 1;

/// 每批变更的上限。
const int maxBatchRecords = 256;
const int maxBatchBytes = 1024 * 1024;

const Duration clockWarnLimit = Duration(minutes: 5);
const Duration clockRejectLimit = Duration(hours: 24);

/// 一本账参与同步所需的东西。
class SessionLedger {
  const SessionLedger({
    required this.ledgerUuid,
    required this.schemaVersion,
    required this.tables,
    required this.versions,
    required this.members,
    this.blobs,
    this.allowOriginals = _never,
    this.onMoved,
  });

  final String ledgerUuid;

  /// 数据库结构版本；两边不同就不同步。
  final int schemaVersion;

  /// 允许同步的表。
  final Set<String> tables;
  final VersionStore versions;
  final MembershipBook members;
  final BlobStore? blobs;

  /// 现在能不能自动传原图（取决于设置和当前网络）。
  final Future<bool> Function() allowOriginals;

  /// 对方通知这本账已转到服务器。
  final void Function(MovedNotice notice, String fromDevice)? onMoved;

  static Future<bool> _never() async => false;
}

@immutable
class MovedNotice {
  const MovedNotice({
    required this.serverUrl,
    required this.ledgerUuid,
    required this.inviteCode,
  });

  final String serverUrl;
  final String ledgerUuid;
  final String inviteCode;

  factory MovedNotice.fromJson(Map<String, dynamic> json) {
    final url = readText(json, 'server_url', max: 300);
    final uri = Uri.tryParse(url);
    if (uri == null || uri.host.isEmpty || !const {'http', 'https'}.contains(uri.scheme)) {
      throw const FormatException('服务器地址不正确');
    }
    return MovedNotice(
      serverUrl: url,
      ledgerUuid: readLedgerUuid(json, 'ledger_uuid'),
      inviteCode: readText(json, 'invite_code', max: 64),
    );
  }

  Map<String, dynamic> toJson() => {
        'type': 'moved',
        'server_url': serverUrl,
        'ledger_uuid': ledgerUuid,
        'invite_code': inviteCode,
      };
}

class SessionTimings {
  const SessionTimings({
    this.hello = const Duration(seconds: 15),
    this.ack = const Duration(seconds: 60),
    this.blobStall = const Duration(seconds: 30),
    this.idle = const Duration(seconds: 60),
  });

  final Duration hello;
  final Duration ack;
  final Duration blobStall;

  /// 都传完后再等这么久，没有新改动就断开。
  final Duration idle;
}

@immutable
class SessionProgress {
  const SessionProgress({
    this.receivedSeq = 0,
    this.receiveTarget = 0,
    this.blobsDone = 0,
    this.blobsTotal = 0,
  });

  /// 已收到对方的哪个序号 / 对方本轮最后的序号。
  final int receivedSeq;
  final int receiveTarget;
  final int blobsDone;
  final int blobsTotal;
}

@immutable
class SessionResult {
  const SessionResult({
    required this.synced,
    this.ledgerUuid,
    this.error,
    this.applied = 0,
    this.conflicts = 0,
    this.sent = 0,
    this.clockWarning = false,
    this.localFailure = false,
  });

  /// 双方的改动都至少完整交换过一次。
  final bool synced;
  final String? ledgerUuid;
  final P2pErrorCode? error;
  final int applied;
  final int conflicts;
  final int sent;

  /// 两台手机时间相差超过 5 分钟。
  final bool clockWarning;

  /// 失败原因在本机（数据库或磁盘），不是网络问题；界面不要提示换网络。
  final bool localFailure;
}

/// 一条直连上、一本账的一次同步。
///
/// 发起方先发 hello；应答方据此找到账本、确认对方在名单里，才回自己的 hello。
/// 在此之前不发送任何账本内容。
class P2pSession {
  P2pSession.initiate({
    required MessageChannel channel,
    required DeviceIdentity identity,
    required SessionLedger ledger,
    SessionTimings timings = const SessionTimings(),
    DateTime Function() now = DateTime.now,
    void Function(SessionProgress progress)? onProgress,
  }) : this._(channel, identity, (_) => ledger, ledger, timings, now, onProgress);

  /// [resolve] 按账本编号找到本机的账本，没有返回 null。
  P2pSession.respond({
    required MessageChannel channel,
    required DeviceIdentity identity,
    required SessionLedger? Function(String ledgerUuid) resolve,
    SessionTimings timings = const SessionTimings(),
    DateTime Function() now = DateTime.now,
    void Function(SessionProgress progress)? onProgress,
  }) : this._(channel, identity, resolve, null, timings, now, onProgress);

  P2pSession._(
    this._channel,
    this._me,
    this._resolve,
    this._ledger,
    this._timings,
    this._now,
    this.onProgress,
  ) : _initiator = _ledger != null;

  final MessageChannel _channel;
  final DeviceIdentity _me;
  final SessionLedger? Function(String) _resolve;
  final SessionTimings _timings;
  final DateTime Function() _now;
  final bool _initiator;
  bool get initiator => _initiator;

  /// 会话已经存在多久。
  final Stopwatch age = Stopwatch()..start();
  void Function(SessionProgress progress)? onProgress;

  /// 每次双方都交换完整时回调；连着的时候会有很多次。
  void Function()? onSynced;

  SessionLedger? _ledger;
  late String _remoteReplica;
  late int _receivedSeq;
  BlobExchange? _blobs;

  final Completer<int> _peerCursor = Completer();
  final Completer<void> _ready = Completer();
  final Completer<void> _synced = Completer();
  Future<SessionResult>? _running;

  bool _stopping = false;
  P2pException? _failure;
  bool _peerDone = false, _selfDone = false;
  Completer<int>? _ackWaiter;
  int _ackExpected = -1;
  Completer<void> _poke = Completer();
  final Completer<void> _halted = Completer();
  Timer? _idleTimer;
  int _busyBlobs = 0;
  bool _blobsStarted = false, _blobsAgain = false;
  Future<void> _blobTask = Future.value();
  int _applied = 0, _appliedSinceReconcile = 0, _conflicts = 0, _sent = 0;
  bool _clockWarning = false, _localFailure = false;
  SessionProgress _progress = const SessionProgress();

  /// 刚从对方收到、原样落库的版本：再发回去没有意义，跳过。
  /// 只是省流量，记满就不再记，多发的那些对方会认出是一样的。
  final Map<String, String> _echo = {};
  static const int _maxEcho = 50000;

  String get remoteDeviceId => _channel.link.remoteDeviceId;
  SessionLedger? get ledger => _ledger;

  /// 握手通过（身份、账本、版本都对上）。会话失败时以错误结束。
  Future<void> get ready => _ready.future;

  /// 双方第一次交换完整。会话失败时以错误结束。
  Future<void> get synced => _synced.future;

  /// 跑到会话结束。返回后不再写数据库和图片。
  Future<SessionResult> run() => _running ??= _run();

  Future<SessionResult> _run() async {
    // 没人等这两个结果时，不要变成未处理的异常。
    _ready.future.ignore();
    _synced.future.ignore();
    _peerCursor.future.ignore();
    try {
      await _handshake();
      _ready.complete();
      _ledger!.members.addListener(_onMembers);
      _onMembers();
      final sender = _sendLoop();
      try {
        await _readLoop();
      } finally {
        _ledger!.members.removeListener(_onMembers);
        _halt();
        await sender;
      }
    } on P2pException catch (e) {
      _fail(e);
    } on FormatException {
      _fail(const P2pException(P2pErrorCode.protoMismatch, 'malformed'));
    } on ClockSkewException {
      _fail(const P2pException(P2pErrorCode.clockSkew, 'record'));
    } catch (_) {
      // 本机的问题（数据库、磁盘）。不把细节带出去，只结束这次会话。
      _failLocal();
    }
    _idleTimer?.cancel();
    await _blobs?.close();
    await _blobTask;
    final failure = _failure;
    if (!_channel.ended) {
      // 对方已经说明原因时不必再回。
      failure == null || failure.debug == 'remote_bye'
          ? await _channel.close()
          : await _channel.bye(failure.code.wire);
    } else {
      await _channel.close();
    }
    if (_appliedSinceReconcile > 0) {
      try {
        await _reconcile();
      } catch (_) {
        _failLocal();
      }
    }
    final end = failure ?? const P2pException(P2pErrorCode.directUnavailable, 'ended');
    if (!_ready.isCompleted) _ready.completeError(end);
    if (!_synced.isCompleted) _synced.completeError(end);
    return SessionResult(
      synced: _peerDone && _selfDone,
      ledgerUuid: _ledger?.ledgerUuid,
      error: failure?.code ??
          (_peerDone && _selfDone ? null : P2pErrorCode.directUnavailable),
      applied: _applied,
      conflicts: _conflicts,
      sent: _sent,
      clockWarning: _clockWarning,
      localFailure: _localFailure,
    );
  }

  void _fail(P2pException e) => _failure ??= e;

  void _failLocal() {
    _localFailure = true;
    _fail(const P2pException(P2pErrorCode.directUnavailable, 'local_error'));
  }

  void _halt() {
    _stopping = true;
    _wakeSender();
    if (!_halted.isCompleted) _halted.complete();
  }

  /// 主动结束。返回后不再写数据库。
  Future<void> stop() async {
    _halt();
    if (!_channel.ended) await _channel.bye('done');
    await _running;
  }

  /// 本机有新改动。
  void poke() => _wakeSender();

  void _wakeSender() {
    if (!_poke.isCompleted) _poke.complete();
  }

  // ---- 握手 ----

  Future<Map<String, dynamic>> _hello(SessionLedger ledger, int receivedSeq) async =>
      _me.sign(SignPurpose.hello, {
        'type': 'hello',
        'proto': p2pProtocolVersion,
        'schema': ledger.schemaVersion,
        'ledger_uuid': ledger.ledgerUuid,
        'replica_id': await ledger.versions.replicaId(),
        'now_ms': _now().millisecondsSinceEpoch,
        'members': _shareMembers(ledger),
        // 发起方此时还不知道对方的副本编号，填 -1，收到对方 hello 后用 ack 补上。
        'received_seq': receivedSeq,
        // 绑定到这条连接：截下来的 hello 换个连接、换个对象都用不了。
        'to': remoteDeviceId,
        'fingerprint': _channel.link.fingerprints.local,
      });

  List<Map<String, dynamic>> _shareMembers(SessionLedger ledger) {
    final list = ledger.members.export();
    _sharedOps = list.length;
    return list;
  }

  Future<void> _handshake() async {
    if (_initiator) await _channel.sendJson(await _hello(_ledger!, -1));
    final hello = await _channel.expect(const {'hello'}, timeout: _timings.hello);
    final ledger = _ledger = await _checkHello(hello);
    final replica = _remoteReplica;
    final cursor = await ledger.versions.cursorOf(remoteDeviceId, replicaId: replica);
    _receivedSeq = cursor?.receivedSeq ?? 0;
    if (_initiator) {
      await _channel.sendJson({'type': 'ack', 'to_seq': _receivedSeq});
    } else {
      await _channel.sendJson(await _hello(ledger, _receivedSeq));
    }
    final theirs = readInt(hello, 'received_seq', min: -1);
    if (theirs >= 0) _peerCursor.complete(theirs);
    if (ledger.blobs case final store?) {
      _blobs = BlobExchange(
        _channel,
        store,
        stallTimeout: _timings.blobStall,
        onServeDone: _touch,
        onProgress: (done, total) => _report(blobsDone: done, blobsTotal: total),
      );
    }
  }

  Future<SessionLedger> _checkHello(Map<String, dynamic> hello) async {
    // 版本不同，后面的字段含义就可能不同，最先判断。
    if (hello['proto'] != p2pProtocolVersion) {
      throw const P2pException(P2pErrorCode.protoMismatch, 'proto');
    }
    if (hello['to'] != _me.deviceId ||
        hello['fingerprint'] != _channel.link.fingerprints.remote ||
        !await verifySigned(SignPurpose.hello, hello,
            publicKey: _channel.link.remotePublicKey)) {
      throw const P2pException(P2pErrorCode.badSignature, 'hello');
    }
    final uuid = readLedgerUuid(hello, 'ledger_uuid');
    final ledger = _resolve(uuid);
    if (ledger == null || ledger.ledgerUuid != uuid) {
      throw const P2pException(P2pErrorCode.wrongLedger);
    }
    if (readInt(hello, 'schema') != ledger.schemaVersion) {
      throw const P2pException(P2pErrorCode.schemaMismatch);
    }
    final skew = (readInt(hello, 'now_ms') - _now().millisecondsSinceEpoch).abs();
    if (skew > clockRejectLimit.inMilliseconds) throw const P2pException(P2pErrorCode.clockSkew);
    _clockWarning = skew > clockWarnLimit.inMilliseconds;
    final replica = readText(hello, 'replica_id', max: 32);
    if (!RegExp(r'^[0-9a-f]{32}$').hasMatch(replica)) {
      throw const FormatException('副本编号不正确');
    }
    if (replica == await ledger.versions.replicaId()) {
      // 两边是同一份数据库的拷贝，序号会互相冲突，同步下去会漏数据。
      throw const P2pException(P2pErrorCode.wrongLedger, 'replica_clone');
    }
    _remoteReplica = replica;
    final members = hello['members'];
    if (members is! List || members.length > maxMemberOps) {
      throw const FormatException('名单不正确');
    }
    // 先并入名单再判断：对方可能是别的设备新加的，也可能带来了移除记录。
    await ledger.members.merge(members);
    final roster = ledger.members.roster;
    if (!roster.isActive(remoteDeviceId) || !roster.isActive(_me.deviceId)) {
      throw const P2pException(P2pErrorCode.notMember);
    }
    return ledger;
  }

  /// 连着的时候名单变了：新设备马上告诉对方；对方或本机被移除就立刻断开，不再传任何内容。
  void _onMembers() {
    if (_stopping) return;
    final members = _ledger!.members;
    if (!members.roster.isActive(remoteDeviceId)) {
      return _abort(const P2pException(P2pErrorCode.notMember, 'removed'));
    }
    final list = members.export();
    if (list.length != _sharedOps) {
      _sharedOps = list.length;
      unawaited(
        _channel
            .sendJson({'type': 'members', 'members': list})
            .catchError((_) {}, test: (e) => e is P2pException),
      );
    }
    // 本机自己退出的，要先把这条名单告诉对方再断开。
    if (!members.roster.isActive(_me.deviceId)) {
      _abort(const P2pException(P2pErrorCode.notMember, 'removed'));
    }
  }

  /// 对方已经知道的条数；名单只增不减，条数没变就是没有新内容。
  int _sharedOps = 0;

  // ---- 接收 ----

  Future<void> _readLoop() async {
    while (!_stopping) {
      final event = await _channel.next();
      _touch();
      switch (event) {
        case null:
          return;
        case BlobChunk():
          final blobs = _blobs;
          if (blobs == null) throw const FormatException('没有请求过图片');
          await blobs.onChunk(event);
        case JsonMessage(:final type, :final body):
          switch (type) {
            case 'changes':
              await _onChanges(body);
            case 'ack':
              await _onAck(readInt(body, 'to_seq'));
            case 'blob_get':
              _blobs?.onGet(body);
            case 'blob_head':
              await _blobs?.onHead(body);
            case 'members':
              final list = body['members'];
              if (list is! List || list.length > maxMemberOps) {
                throw const FormatException('名单不正确');
              }
              await _ledger!.members.merge(list);
            case 'moved':
              _ledger!.onMoved?.call(MovedNotice.fromJson(body), remoteDeviceId);
            case 'bye':
              final wire = body['code'];
              final code = P2pErrorCode.fromWire(wire is String ? wire : null);
              if (code != null) throw P2pException(code, 'remote_bye');
              return;
            // 不认识的类型忽略，给以后的版本留余地。
          }
      }
    }
  }

  Future<void> _onChanges(Map<String, dynamic> body) async {
    final from = readInt(body, 'from_seq'), to = readInt(body, 'to_seq');
    final target = readInt(body, 'last_seq');
    final more = body['more'], records = body['records'];
    // 中间缺了一段还往前推游标，会永远漏掉那一段。
    if (from > _receivedSeq || to < from || target < to || more is! bool) {
      throw const FormatException('变更范围不正确');
    }
    if (records is! List || records.length > maxBatchRecords) {
      throw const FormatException('变更条数不正确');
    }
    final parsed = <VersionedRecord>[];
    for (final json in records) {
      if (json is! Map) throw const FormatException('记录格式不正确');
      final record = VersionedRecord.fromJson(Map<String, dynamic>.from(json));
      if (!_ledger!.tables.contains(record.table)) throw const FormatException('不允许的表');
      parsed.add(record);
    }
    // 对方现在的序号比本机记得的还小：它的数据库被换成了旧的，游标要跟着退回去，
    // 否则它以后的改动会被当成「已经收过」。
    final rolledBack = target < _receivedSeq;
    if (parsed.isNotEmpty || to > _receivedSeq || rolledBack) {
      final advanced = to > _receivedSeq || rolledBack ? to : _receivedSeq;
      final report = await _ledger!.versions.apply(
        parsed,
        fromDevice: remoteDeviceId,
        advance: PeerCursor(
          deviceId: remoteDeviceId,
          replicaId: _remoteReplica,
          receivedSeq: advanced,
        ),
      );
      _receivedSeq = advanced;
      _applied += report.applied;
      _appliedSinceReconcile += report.applied;
      _conflicts += report.conflicts;
      for (final record in parsed) {
        if (_echo.length >= _maxEcho) break;
        _echo['${record.table}/${record.uuid}'] = _versionKey(record.version);
      }
    }
    _report(receivedSeq: to, receiveTarget: target);
    // 落库之后才确认；没确认的下次会重发。
    await _channel.sendJson({'type': 'ack', 'to_seq': to});
    if (more) return;
    _peerDone = true;
    if (_appliedSinceReconcile > 0) await _reconcile();
    _checkSynced();
    _startBlobs();
  }

  Future<void> _reconcile() async {
    _appliedSinceReconcile = 0;
    await _ledger!.versions.reconcileDerived();
    // 重算库存可能产生新的改动。
    _wakeSender();
  }

  static String _versionKey(RowVersion v) {
    final keys = v.vv.keys.toList()..sort();
    return '${v.cl}|${v.hlc}|${[for (final k in keys) '$k:${v.vv[k]}'].join(',')}';
  }

  Future<void> _onAck(int toSeq) async {
    if (!_peerCursor.isCompleted) {
      _peerCursor.complete(toSeq);
      return;
    }
    final waiter = _ackWaiter;
    if (waiter == null || toSeq != _ackExpected) throw const FormatException('多余的确认');
    _ackWaiter = null;
    await _ledger!.versions.saveAcked(remoteDeviceId, replicaId: _remoteReplica, seq: toSeq);
    waiter.complete(toSeq);
  }

  // ---- 发送 ----

  /// 一批一确认：对方落库慢时自然放慢，不会把内存堆满。
  Future<void> _sendLoop() async {
    try {
      final versions = _ledger!.versions;
      var from = await _untilStopped(_peerCursor.future.timeout(_timings.ack));
      if (from == null) return;
      // 对方记得的比本机还多：本机数据库被换成了旧的，从头再对一遍最稳妥。
      if (from > await versions.currentSeq()) from = 0;
      for (var first = true; !_stopping;) {
        _poke = Completer();
        final target = await versions.currentSeq();
        // 第一轮即使没有内容也要发一条，对方才知道「就这些了」。
        if (first || target > from!) {
          from = await _sendUpTo(from!, target);
          if (from == null) return;
          first = false;
          _selfDone = true;
          _checkSynced();
        } else {
          await _poke.future;
        }
      }
    } on P2pException catch (e) {
      _abort(e);
    } on TimeoutException {
      _abort(const P2pException(P2pErrorCode.directUnavailable, 'ack_timeout'));
    } catch (_) {
      _localFailure = true;
      _abort(const P2pException(P2pErrorCode.directUnavailable, 'local_error'));
    }
  }

  /// 发送端出错：关掉连接，让读取循环也退出。
  void _abort(P2pException e) {
    if (_stopping) return;
    _fail(e);
    _halt();
    unawaited(_channel.bye(e.code.wire));
  }

  Future<T?> _untilStopped<T>(Future<T> work) =>
      Future.any<T?>([work, _halted.future.then((_) => null)]);

  Future<int?> _sendUpTo(int from, int target) async {
    var at = from;
    var limit = maxBatchRecords;
    while (true) {
      final batch = at >= target
          ? ChangeBatch(records: const [], toSeq: at, more: false)
          : await _ledger!.versions.changesSince(at, upTo: target, limit: limit);
      final records = [
        for (final r in batch.records)
          if (_echo['${r.table}/${r.uuid}'] != _versionKey(r.version)) r.toJson(),
      ];
      final to = batch.more ? batch.toSeq : (batch.toSeq > at ? batch.toSeq : at);
      final message = {
        'type': 'changes',
        'from_seq': at,
        'to_seq': to,
        'last_seq': target > to ? target : to,
        'more': batch.more,
        'records': records,
      };
      if (batch.records.length > 1 && _tooBig(records)) {
        // 按条数减半重取：批次的终点只有数据层知道，不能自己截断。
        limit = batch.records.length ~/ 2;
        continue;
      }
      if (batch.more && to <= at) throw StateError('变更没有前进');
      final waiter = _ackWaiter = Completer<int>();
      _ackExpected = to;
      await _channel.sendJson(message);
      final acked = await _untilStopped(waiter.future.timeout(_timings.ack));
      if (acked == null) return null;
      _sent += records.length;
      at = to;
      limit = maxBatchRecords;
      if (!batch.more) return at;
    }
  }

  static bool _tooBig(List<Map<String, dynamic>> records) {
    // 只估算文本长度，避免为了量大小先完整编码一遍；上限本身留了 4 倍余量。
    var size = 0;
    for (final record in records) {
      size += _roughSize(record);
      if (size > maxBatchBytes) return true;
    }
    return false;
  }

  static int _roughSize(Object? value) => switch (value) {
        String() => value.length + 3,
        Map() => value.entries
            .fold(2, (sum, e) => sum + _roughSize(e.key) + _roughSize(e.value)),
        List() => value.fold(2, (sum, e) => sum + _roughSize(e)),
        _ => 8,
      };

  void _checkSynced() {
    if (!_peerDone || !_selfDone) return;
    if (!_synced.isCompleted) _synced.complete();
    onSynced?.call();
  }

  // ---- 图片 ----

  void _startBlobs() {
    final blobs = _blobs;
    if (blobs == null) return;
    if (_blobsStarted) {
      _blobsAgain = true;
      return;
    }
    _blobsStarted = true;
    _busyBlobs++;
    _blobTask = () async {
      try {
        do {
          _blobsAgain = false;
          final store = _ledger!.blobs!;
          final keys = await store.missing(originals: await _ledger!.allowOriginals());
          if (_stopping || keys.isEmpty) continue;
          await blobs.fetchAll(keys);
        } while (_blobsAgain && !_stopping);
      } catch (_) {
        // 图片补不齐不影响账单，下次会话再补。
      } finally {
        _blobsStarted = false;
        _busyBlobs--;
        _touch();
      }
    }();
  }

  /// 用户点开一张本机没有的图。对方也没有时返回 false。
  Future<bool> fetchBlob(BlobKey key) async {
    await ready;
    final blobs = _blobs;
    if (blobs == null || _stopping) return false;
    _busyBlobs++;
    try {
      return await blobs.fetch(key);
    } finally {
      _busyBlobs--;
      _touch();
    }
  }

  /// 取原图；拿到后返回本机文件。
  Future<File?> fetchOriginal(String sha256) async {
    final key = BlobKey(sha256, BlobPart.original);
    return await fetchBlob(key) ? _ledger!.blobs!.open(key) : null;
  }

  /// 告诉对方这本账已转到服务器。
  Future<void> sendMoved(MovedNotice notice) async {
    await ready;
    await _channel.sendJson(notice.toJson());
  }

  // ---- 其他 ----

  void _touch() {
    _idleTimer?.cancel();
    if (_stopping) return;
    _idleTimer = Timer(_timings.idle, () {
      if (_busyBlobs > 0 || _ackWaiter != null || (_blobs?.serving ?? false)) return _touch();
      unawaited(stop());
    });
  }

  void _report({int? receivedSeq, int? receiveTarget, int? blobsDone, int? blobsTotal}) {
    _progress = SessionProgress(
      receivedSeq: receivedSeq ?? _progress.receivedSeq,
      receiveTarget: receiveTarget ?? _progress.receiveTarget,
      blobsDone: blobsDone ?? _progress.blobsDone,
      blobsTotal: blobsTotal ?? _progress.blobsTotal,
    );
    onProgress?.call(_progress);
  }
}
