import 'dart:async';
import 'dart:io';

import '../identity/device_identity.dart';
import '../p2p_contracts.dart';
import 'message_channel.dart';
import 'p2p_session.dart';

/// 管理所有账本的会话：建立、复用、去重、停止。一条直连只服务一本账。
class SyncCoordinator {
  SyncCoordinator({
    required this.identity,
    required this._connect,
    required Stream<PeerLink> incoming,
    this.timings = const SessionTimings(),
    this._now = DateTime.now,
    this.onProgress,
    this.onSynced,
    this.onResult,
  }) {
    _incoming = incoming.listen(_accept);
  }

  final DeviceIdentity identity;
  final SessionTimings timings;
  final Future<PeerLink> Function(PeerDevice peer) _connect;
  final DateTime Function() _now;

  /// 传输进度；参数依次是账本编号、对方设备、进度。
  final void Function(String ledgerUuid, String deviceId, SessionProgress progress)? onProgress;

  /// 每次双方交换完整时回调，包括对方发起的。
  final void Function(String ledgerUuid, String deviceId)? onSynced;

  /// 每次会话结束时回调，包括对方发起的。握手没过、不知道是哪本账的不回调。
  final void Function(String deviceId, SessionResult result)? onResult;

  late final StreamSubscription<PeerLink> _incoming;
  final Map<String, SessionLedger> _ledgers = {};
  final Set<P2pSession> _all = {};
  final Map<(String, String), P2pSession> _active = {};
  final Map<(String, String), Future<void>> _connecting = {};
  bool _closed = false;

  /// 登记一本账，之后对方才能连进来。
  void attach(SessionLedger ledger) => _ledgers[ledger.ledgerUuid] = ledger;

  /// 停止这本账的全部会话。返回后不再写它的数据库。
  Future<void> detach(String ledgerUuid) async {
    _ledgers.remove(ledgerUuid);
    // 还在握手的会话不知道属于哪本账，一并停掉更稳妥；对方会重连。
    await Future.wait([
      for (final s in _all.toList())
        if (s.ledger == null || s.ledger!.ledgerUuid == ledgerUuid) s.stop(),
    ]);
  }

  Future<void> close() async {
    _closed = true;
    await _incoming.cancel();
    await Future.wait([for (final s in _all.toList()) s.stop()]);
    _ledgers.clear();
  }

  bool isActive(String ledgerUuid, String deviceId) =>
      _active.containsKey((ledgerUuid, deviceId));

  /// 与 [peer] 同步一次，等到双方都交换完整。失败抛 [P2pException]。
  /// 已经连着时只是把新改动推过去。
  Future<void> sync(String ledgerUuid, PeerDevice peer) async {
    final session = await _sessionWith(ledgerUuid, peer);
    session.poke();
    await untilSynced(ledgerUuid, session);
  }

  /// 等 [session] 交换完整。它要是因为和另一条重复而被让掉，就接着等留下的那条。
  Future<void> untilSynced(String ledgerUuid, P2pSession session) async {
    while (true) {
      try {
        return await session.synced;
      } on P2pException {
        // 双方同时发起时只留一条；被让掉的这条改等留下的那条。
        final other = await _replacement(ledgerUuid, session);
        if (other == null) rethrow;
        session = other..poke();
      }
    }
  }

  Future<P2pSession?> _replacement(String ledgerUuid, P2pSession lost) async {
    for (final candidate in _all.toList()) {
      if (identical(candidate, lost) || candidate.remoteDeviceId != lost.remoteDeviceId) continue;
      try {
        await candidate.ready;
      } on P2pException {
        continue;
      }
      if (candidate.ledger?.ledgerUuid == ledgerUuid) return candidate;
    }
    return null;
  }

  /// 本机有新改动：推给已经连着的设备。
  void poke(String ledgerUuid) {
    for (final entry in _active.entries) {
      if (entry.key.$1 == ledgerUuid) entry.value.poke();
    }
  }

  /// 向 [peer] 要一张原图；对方也没有时返回 null。
  Future<File?> fetchOriginal(String ledgerUuid, PeerDevice peer, String sha256) async =>
      (await _sessionWith(ledgerUuid, peer)).fetchOriginal(sha256);

  /// 确保和 [peer] 有一条握过手的连接。
  Future<void> connect(String ledgerUuid, PeerDevice peer) => _sessionWith(ledgerUuid, peer);

  Future<void> sendMoved(String ledgerUuid, PeerDevice peer, MovedNotice notice) async =>
      (await _sessionWith(ledgerUuid, peer)).sendMoved(notice);

  Future<P2pSession> _sessionWith(String ledgerUuid, PeerDevice peer) async {
    final key = (ledgerUuid, peer.deviceId);
    // 同一台设备、同一本账同时只建一次连接。
    while (_connecting[key] != null) {
      await _connecting[key];
    }
    if (_active[key] case final existing?) return existing;
    final done = Completer<void>();
    _connecting[key] = done.future;
    try {
      // 正在握手的（对方刚连进来，或正在配对）等它就好，不再另开一条。
      for (final session in _all.toList()) {
        if (session.remoteDeviceId != peer.deviceId) continue;
        try {
          await session.ready;
          if (session.ledger?.ledgerUuid == ledgerUuid) return _active[key] ?? session;
        } on P2pException {
          // 没成，按没有连接处理。
        }
      }
      final link = await _connect(peer);
      final ledger = _ledgers[ledgerUuid];
      if (ledger == null || _closed) {
        await link.close();
        throw const P2pException(P2pErrorCode.wrongLedger, 'detached');
      }
      if (link.remoteDeviceId != peer.deviceId) {
        await link.close();
        throw const P2pException(P2pErrorCode.badSignature, 'link');
      }
      final session = initiate(MessageChannel(link), ledger);
      await session.ready;
      return session;
    } finally {
      _connecting.remove(key);
      done.complete();
    }
  }

  /// 在现成的通道上由本机发起（配对的加入方用）。
  P2pSession initiate(MessageChannel channel, SessionLedger ledger) {
    late final P2pSession session;
    session = P2pSession.initiate(
      channel: channel,
      identity: identity,
      ledger: ledger,
      timings: timings,
      now: _now,
      onProgress: (p) => _progress(session, p),
    );
    _track(session);
    return session;
  }

  /// 在现成的通道上等对方发起（配对的邀请方用，[helloTimeout] 可放宽）。
  P2pSession respond(MessageChannel channel, {Duration? helloTimeout}) {
    late final P2pSession session;
    session = P2pSession.respond(
      channel: channel,
      identity: identity,
      resolve: (uuid) => _ledgers[uuid],
      timings: SessionTimings(
        hello: helloTimeout ?? timings.hello,
        ack: timings.ack,
        blobStall: timings.blobStall,
        idle: timings.idle,
      ),
      now: _now,
      onProgress: (p) => _progress(session, p),
    );
    _track(session);
    return session;
  }

  void _accept(PeerLink link) {
    if (_closed || _all.length >= _maxSessions) {
      unawaited(link.close());
      return;
    }
    respond(MessageChannel(link));
  }

  /// 双方几乎同时发起时，都留下编号较小的那台发起的，两边才会选中同一条。
  /// 其余情况以新的为准：旧的多半是对方重启后留下的死连接。
  bool _keepsPrevious(P2pSession previous, P2pSession next) {
    if (previous.age.elapsed > _simultaneous || previous.initiator == next.initiator) return false;
    final mineIsSmaller = identity.deviceId.compareTo(next.remoteDeviceId) < 0;
    return previous.initiator == mineIsSmaller;
  }

  static const Duration _simultaneous = Duration(seconds: 30);
  static const int _maxSessions = 32;

  void _progress(P2pSession session, SessionProgress progress) {
    if (session.ledger case final ledger?) {
      onProgress?.call(ledger.ledgerUuid, session.remoteDeviceId, progress);
    }
  }

  void _track(P2pSession session) {
    _all.add(session);
    session.onSynced = () =>
        onSynced?.call(session.ledger!.ledgerUuid, session.remoteDeviceId);
    session.ready.then((_) {
      final key = (session.ledger!.ledgerUuid, session.remoteDeviceId);
      final previous = _active[key];
      if (previous != null && _keepsPrevious(previous, session)) {
        unawaited(session.stop());
        return;
      }
      _active[key] = session;
      if (previous != null) unawaited(previous.stop());
    }, onError: (Object _) {});
    unawaited(session.run().then((result) {
      _all.remove(session);
      _active.removeWhere((_, s) => identical(s, session));
      if (result.ledgerUuid != null) onResult?.call(session.remoteDeviceId, result);
    }));
  }
}
