import 'dart:async';
import 'dart:collection';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_webrtc/flutter_webrtc.dart' as rtc;

import '../identity/device_identity.dart';
import '../identity/p2p_codec.dart';
import '../p2p_contracts.dart';
import 'path_check.dart';
import 'sdp_guard.dart';
import 'signal_channels.dart';
import 'webrtc_link.dart';

typedef RtcFactory = Future<rtc.RTCPeerConnection> Function(Map<String, dynamic> configuration);

/// 本机对某台设备的了解。[allowed] 为 false 表示认识但已被移除。
typedef KnownPeer = ({Uint8List publicKey, bool allowed});

class TransportTimings {
  const TransportTimings({
    this.gather = const Duration(seconds: 5),
    this.gatherTail = const Duration(milliseconds: 300),
    this.accept = const Duration(seconds: 20),
    this.pathRetries = 10,
    this.pathRetryDelay = const Duration(milliseconds: 200),
    this.disconnectGrace = const Duration(seconds: 10),
  });

  /// 收集本机地址最多等多久；到时用已有的，不让一个不通的 STUN 拖住局域网。
  final Duration gather;

  /// 拿到公网地址后再等多久。
  final Duration gatherTail;
  final Duration accept;
  final int pathRetries;
  final Duration pathRetryDelay;

  /// 短暂断开（切换基站等）先等一等，恢复不了再关。
  final Duration disconnectGrace;
}

const String _channelLabel = 'mikanoo';
const int _maxInbound = 8;
const int _maxInboundPerPeer = 2;

/// 对方在本机确认路径前就发来的内容上限：至多一条最大的 hello。
const int _maxEarlyBytes = 5 * 1024 * 1024;

/// 用 WebRTC 数据通道建立直连。
///
/// 严格直连由这里保证：只配置查询公网地址用的 STUN；收发的 SDP 都过白名单；
/// 连上后查实际路径，查不到就断开。三关都过才产生 [PeerLink]。
class WebRtcTransport implements PeerTransport {
  WebRtcTransport({
    required this._identity,
    required this._lookup,
    required this._stunServers,
    this._factory = _createConnection,
    this.timings = const TransportTimings(),
    this._now = DateTime.now,
    this._random,
  });

  static Future<rtc.RTCPeerConnection> _createConnection(Map<String, dynamic> configuration) =>
      rtc.createPeerConnection(configuration);

  final DeviceIdentity _identity;

  /// 按设备编号查公钥；不认识返回 null。
  final KnownPeer? Function(String deviceId) _lookup;
  final List<String> Function() _stunServers;
  final RtcFactory _factory;
  final TransportTimings timings;
  final DateTime Function() _now;
  final Random? _random;

  final _incoming = StreamController<PeerLink>.broadcast();
  final _updates = StreamController<String>.broadcast();
  final Map<SignalChannel, StreamSubscription<SignalEnvelope>> _attached = {};
  final Map<String, _Pending> _pending = {};
  final Map<String, int> _inbound = {};
  final Queue<String> _seenSids = Queue();
  final Set<WebRtcPeerLink> _links = {};
  bool _closed = false;

  @override
  Stream<PeerLink> get incoming => _incoming.stream;

  /// 对方说自己有新改动；内容是设备编号。
  Stream<String> get updateHints => _updates.stream;

  /// 开始接收这个通道上的连接请求。
  void attach(SignalChannel channel) {
    if (_closed || _attached.containsKey(channel)) return;
    _attached[channel] = channel.incoming.listen((e) => unawaited(_onEnvelope(e, channel)));
  }

  Future<void> detach(SignalChannel channel) async => _attached.remove(channel)?.cancel();

  Future<void> close() async {
    _closed = true;
    for (final subscription in _attached.values) {
      await subscription.cancel();
    }
    _attached.clear();
    for (final pending in _pending.values.toList()) {
      pending.fail(const P2pException(P2pErrorCode.directUnavailable, 'transport_closed'));
    }
    await Future.wait([for (final link in _links.toList()) link.close()]);
    await _incoming.close();
    await _updates.close();
  }

  /// 网络变化后立刻重查所有连接的路径，不等系统通知。
  void recheckAll() {
    for (final link in _links.toList()) {
      unawaited(_recheck(link));
    }
  }

  Future<void> notifyUpdates(String deviceId, SignalChannel via) async => via.send(
        await signEnvelope(_identity,
            to: deviceId, sid: _newSid(), ts: _nowMs, type: 'has_updates'),
      );

  int get _nowMs => _now().millisecondsSinceEpoch;
  String _newSid() => b64Encode(randomBytes(16, _random));

  /// 只接受 STUN。中转地址在这里就进不来，不留任何可配置的口子。
  Map<String, dynamic> _configuration() {
    final urls = _stunServers();
    if (urls.any((url) => !RegExp(r'^stun:[^?@\s]+$').hasMatch(url))) {
      throw ArgumentError('只允许 STUN 地址');
    }
    return {
      'iceServers': [
        for (final url in urls) {'urls': url},
      ],
      'iceTransportPolicy': 'all',
      'bundlePolicy': 'max-bundle',
      'sdpSemantics': 'unified-plan',
      'tcpCandidatePolicy': 'disabled',
      'continualGatheringPolicy': 'gather_once',
    };
  }

  /// 不要音视频：插件默认会要，SDP 会多出两段。
  static const Map<String, dynamic> _dataOnly = {
    'mandatory': {'OfferToReceiveAudio': false, 'OfferToReceiveVideo': false},
    'optional': <dynamic>[],
  };

  // ---- 主动连接 ----

  @override
  Future<PeerLink> connect(
    PeerDevice peer, {
    required SignalChannel via,
    Duration timeout = const Duration(seconds: 20),
  }) async {
    if (_closed) throw const P2pException(P2pErrorCode.directUnavailable, 'transport_closed');
    if (deviceIdOf(peer.publicKey) != peer.deviceId) {
      throw const P2pException(P2pErrorCode.badSignature, 'peer_key');
    }
    final sid = _newSid();
    final pending = _Pending(peer.deviceId, peer.publicKey);
    _pending[sid] = pending;
    // 配对时用的临时通道可能没有登记，自己听着应答；已登记的听两遍也无妨。
    final answers = via.incoming.listen((e) => unawaited(_onReply(e)));
    final attempt = _Attempt(pending);
    try {
      return await _dial(peer, sid, pending, via, attempt).timeout(timeout);
    } on TimeoutException {
      // 期间收到过签名不对的应答，多半是有人冒充，如实说明。
      throw P2pException(
        pending.sawForgery ? P2pErrorCode.badSignature : P2pErrorCode.directUnavailable,
        'timeout',
      );
    } on P2pException {
      rethrow;
    } on Error {
      rethrow;
    } catch (_) {
      // 插件抛的是文本，可能带着地址，不往外传。
      throw const P2pException(P2pErrorCode.directUnavailable, 'rtc');
    } finally {
      _pending.remove(sid);
      unawaited(answers.cancel());
      await attempt.abandon();
    }
  }

  Future<PeerLink> _dial(
    PeerDevice peer,
    String sid,
    _Pending pending,
    SignalChannel via,
    _Attempt attempt,
  ) async {
    final connection = await attempt.open(_factory(_configuration()));
    final channel = await connection.createDataChannel(_channelLabel, rtc.RTCDataChannelInit());
    attempt.bind(channel);
    final gathered = _whenGathered(connection);
    await connection.setLocalDescription(await connection.createOffer(_dataOnly));
    final (sdp, local) = await _localSdp(connection, gathered);
    await via.send(await signEnvelope(
      _identity,
      to: peer.deviceId,
      sid: sid,
      ts: _nowMs,
      type: 'offer',
      sdp: sdp,
      withPublicKey: via is KnockSignalChannel,
    ));
    final answer = await pending.answer.future;
    final remote = checkSdp(answer.sdp!);
    await connection.setRemoteDescription(rtc.RTCSessionDescription(answer.sdp, 'answer'));
    return _finish(attempt, peer.deviceId, peer.publicKey, (local: local, remote: remote));
  }

  Future<void> _onReply(SignalEnvelope envelope) async {
    final pending = _pending[envelope.sid];
    if (pending == null ||
        envelope.to != _identity.deviceId ||
        envelope.from != pending.deviceId ||
        (envelope.type != 'answer' && envelope.type != 'reject')) {
      return;
    }
    if (!await verifyEnvelope(envelope, pending.publicKey)) {
      // 忽略伪造的，继续等真的：否则谁都能用一条假应答打断连接。
      pending.sawForgery = true;
      return;
    }
    if (envelope.type == 'reject') {
      pending.fail(const P2pException(P2pErrorCode.notMember, 'rejected'));
    } else if (!pending.answer.isCompleted) {
      pending.answer.complete(envelope);
    }
  }

  // ---- 被动接受 ----

  Future<void> _onEnvelope(SignalEnvelope envelope, SignalChannel via) async {
    if (envelope.to != _identity.deviceId) return;
    if (envelope.type == 'answer' || envelope.type == 'reject') return _onReply(envelope);
    final known = _lookup(envelope.from);
    if (known == null || !await verifyEnvelope(envelope, known.publicKey)) return;
    if (_isReplay(envelope.sid)) return;
    if (!known.allowed) {
      // 已移除的设备：明确告诉它原因，不建立任何连接。
      if (envelope.type == 'offer') await _reject(envelope, via);
      return;
    }
    if (envelope.type == 'has_updates') {
      if (!_updates.isClosed) _updates.add(envelope.from);
      return;
    }
    try {
      final link = await _answer(envelope, known.publicKey, via, timings.accept);
      if (_incoming.isClosed || !_incoming.hasListener) {
        await link.close();
      } else {
        _incoming.add(link);
      }
    } on P2pException {
      // 对方那边会按打不通处理，这里不用再说。
    }
  }

  /// 接受一次配对敲门。公钥由对方自带，是谁要靠用户核对校验码。
  Future<PeerLink> acceptKnock(KnockEvent knock, SignalChannel via) async {
    final envelope = knock.envelope, publicKey = envelope.publicKey;
    if (envelope.to != _identity.deviceId ||
        envelope.type != 'offer' ||
        publicKey == null ||
        !await verifyEnvelope(envelope, publicKey)) {
      throw const P2pException(P2pErrorCode.badSignature, 'knock');
    }
    if (_isReplay(envelope.sid)) throw const P2pException(P2pErrorCode.badSignature, 'replay');
    return _answer(envelope, publicKey, via, timings.accept);
  }

  /// 同一条请求只处理一次。
  bool _isReplay(String sid) {
    if (_seenSids.contains(sid)) return true;
    _seenSids.add(sid);
    if (_seenSids.length > 512) _seenSids.removeFirst();
    return false;
  }

  Future<void> _reject(SignalEnvelope offer, SignalChannel via) async {
    try {
      await via.send(await signEnvelope(_identity,
          to: offer.from, sid: offer.sid, ts: _nowMs, type: 'reject'));
    } on P2pException {
      // 对方收不到就算了。
    }
  }

  Future<PeerLink> _answer(
    SignalEnvelope offer,
    Uint8List publicKey,
    SignalChannel via,
    Duration timeout,
  ) async {
    final from = offer.from;
    final running = _inbound[from] ?? 0;
    if (_closed ||
        running >= _maxInboundPerPeer ||
        _inbound.values.fold(0, (a, b) => a + b) >= _maxInbound) {
      throw const P2pException(P2pErrorCode.rateLimited, 'inbound');
    }
    _inbound[from] = running + 1;
    final attempt = _Attempt(null);
    try {
      return await () async {
        final remote = checkSdp(offer.sdp!);
        final connection = await attempt.open(_factory(_configuration()));
        connection.onDataChannel = (channel) {
          // 只认约定的那一条，多出来的关掉。
          if (channel.label == _channelLabel && !attempt.bound) {
            attempt.bind(channel);
          } else {
            unawaited(channel.close());
          }
        };
        await connection.setRemoteDescription(rtc.RTCSessionDescription(offer.sdp, 'offer'));
        final gathered = _whenGathered(connection);
        await connection.setLocalDescription(await connection.createAnswer(_dataOnly));
        final (sdp, local) = await _localSdp(connection, gathered);
        await via.send(await signEnvelope(_identity,
            to: from, sid: offer.sid, ts: _nowMs, type: 'answer', sdp: sdp));
        return _finish(attempt, from, publicKey, (local: local, remote: remote));
      }()
          .timeout(timeout);
    } on P2pException {
      rethrow;
    } on Error {
      rethrow;
    } catch (_) {
      throw const P2pException(P2pErrorCode.directUnavailable, 'rtc');
    } finally {
      final left = (_inbound[from] ?? 1) - 1;
      left == 0 ? _inbound.remove(from) : _inbound[from] = left;
      await attempt.abandon();
    }
  }

  // ---- 共用 ----

  Future<void> _whenGathered(rtc.RTCPeerConnection connection) {
    final done = Completer<void>();
    connection.onIceGatheringState = (state) {
      if (state == rtc.RTCIceGatheringState.RTCIceGatheringStateComplete && !done.isCompleted) {
        done.complete();
      }
    };
    // 问到公网地址后就够用了。系统往往还要在不通的网卡上等到超时，没必要陪着等；
    // 稍等一下，让差不多同时到的其他地址也赶上。
    connection.onIceCandidate = (candidate) {
      if (candidate.candidate?.contains(' typ srflx') ?? false) {
        Timer(timings.gatherTail, () {
          if (!done.isCompleted) done.complete();
        });
      }
    };
    return done.future;
  }

  /// 地址收集齐再一次发出，不逐条发。
  Future<(String, String)> _localSdp(rtc.RTCPeerConnection connection, Future<void> gathered) async {
    await gathered.timeout(timings.gather, onTimeout: () {});
    final sdp = (await connection.getLocalDescription())?.sdp;
    if (sdp == null) throw const P2pException(P2pErrorCode.directUnavailable, 'no_sdp');
    return (sdp, checkSdp(sdp));
  }

  Future<PeerLink> _finish(
    _Attempt attempt,
    String deviceId,
    Uint8List publicKey,
    ({String local, String remote}) fingerprints,
  ) async {
    final connection = attempt.connection!;
    await attempt.opened;
    final path = await _confirmPath(connection);
    late final WebRtcPeerLink link;
    link = WebRtcPeerLink(
      remoteDeviceId: deviceId,
      remotePublicKey: publicKey,
      fingerprints: fingerprints,
      path: path,
      connection: connection,
      channel: attempt.channel!,
      inbox: attempt.release(),
      onClosed: () => _links.remove(link),
    );
    if (_closed || attempt.lost) {
      await link.close();
      throw const P2pException(P2pErrorCode.directUnavailable, 'lost');
    }
    _links.add(link);
    _supervise(attempt, connection, link);
    return link;
  }

  /// 查实际路径。统计可能晚一点才有，稍等几次；始终查不到就不算直连。
  Future<PathKind> _confirmPath(rtc.RTCPeerConnection connection) async {
    for (var i = 0; i < timings.pathRetries; i++) {
      if (i > 0) await Future<void>.delayed(timings.pathRetryDelay);
      final path = resolvePath(await connection.getStats());
      if (path != null) return path;
    }
    throw const P2pException(P2pErrorCode.directUnavailable, 'path_unknown');
  }

  void _supervise(_Attempt attempt, rtc.RTCPeerConnection connection, WebRtcPeerLink link) {
    Timer? grace;
    attempt.onLost = () => unawaited(link.close('channel_closed'));
    connection.onSelectedCandidatePairChanged = (_) => unawaited(_recheck(link, connection));
    connection.onConnectionState = (state) {
      grace?.cancel();
      switch (state) {
        case rtc.RTCPeerConnectionState.RTCPeerConnectionStateFailed ||
              rtc.RTCPeerConnectionState.RTCPeerConnectionStateClosed:
          unawaited(link.close('failed'));
        case rtc.RTCPeerConnectionState.RTCPeerConnectionStateDisconnected:
          grace = Timer(timings.disconnectGrace, () => unawaited(link.close('disconnected')));
        default:
      }
    };
    _connections[link] = connection;
  }

  final Expando<rtc.RTCPeerConnection> _connections = Expando();

  /// 用着用着换了路径：新路径也必须是直连，否则立即断开。
  Future<void> _recheck(WebRtcPeerLink link, [rtc.RTCPeerConnection? connection]) async {
    final target = connection ?? _connections[link];
    if (target == null || link.isClosed) return;
    try {
      link.path = await _confirmPath(target);
    } catch (_) {
      await link.close('path_changed');
    }
  }
}

class _Pending {
  _Pending(this.deviceId, this.publicKey) {
    answer.future.ignore();
  }

  final String deviceId;
  final Uint8List publicKey;
  final Completer<SignalEnvelope> answer = Completer();
  bool sawForgery = false;

  void fail(P2pException e) {
    if (!answer.isCompleted) answer.completeError(e);
  }
}

/// 一次建连过程中的资源；没有成功交出去的，结束时全部释放。
class _Attempt {
  _Attempt(this._pending) {
    _opened.future.ignore();
  }

  final _Pending? _pending;
  rtc.RTCPeerConnection? connection;
  rtc.RTCDataChannel? channel;
  final Completer<void> _opened = Completer();

  /// 路径确认之前到的内容先存着，确认之后才交给上层。
  final StreamController<Uint8List> _inbox = StreamController();
  int _early = 0;
  bool _released = false, _abandoned = false, lost = false;
  void Function()? onLost;

  bool get bound => channel != null;
  Future<void> get opened => _opened.future;

  Future<rtc.RTCPeerConnection> open(Future<rtc.RTCPeerConnection> creating) async {
    final created = await creating;
    if (_abandoned) {
      // 创建期间已经超时，不能留下没人管的连接。
      await disposeConnection(created);
      throw const P2pException(P2pErrorCode.directUnavailable, 'abandoned');
    }
    connection = created;
    created.onConnectionState = (state) {
      if (state == rtc.RTCPeerConnectionState.RTCPeerConnectionStateFailed ||
          state == rtc.RTCPeerConnectionState.RTCPeerConnectionStateClosed) {
        _lose();
      }
    };
    return created;
  }

  void bind(rtc.RTCDataChannel opened) {
    channel = opened;
    opened.onMessage = (message) {
      if (_inbox.isClosed || lost) return;
      if (!message.isBinary || message.binary.length > maxPeerMessageBytes) {
        _lose();
        return;
      }
      if (!_released) {
        _early += message.binary.length;
        if (_early > _maxEarlyBytes) return _lose();
      }
      _inbox.add(message.binary);
    };
    opened.onDataChannelState = _onState;
    if (opened.state case final state?) _onState(state);
  }

  void _onState(rtc.RTCDataChannelState state) {
    if (state == rtc.RTCDataChannelState.RTCDataChannelOpen) {
      if (!_opened.isCompleted) _opened.complete();
    } else if (state == rtc.RTCDataChannelState.RTCDataChannelClosed) {
      _lose();
    }
  }

  void _lose() {
    if (lost) return;
    lost = true;
    const error = P2pException(P2pErrorCode.directUnavailable, 'lost');
    if (!_opened.isCompleted) _opened.completeError(error);
    _pending?.fail(error);
    onLost?.call();
  }

  StreamController<Uint8List> release() {
    _released = true;
    return _inbox;
  }

  Future<void> abandon() async {
    _abandoned = true;
    if (_released) return;
    lost = true;
    if (!_opened.isCompleted) {
      _opened.completeError(const P2pException(P2pErrorCode.directUnavailable, 'abandoned'));
    }
    // 没人监听的 StreamController，close 的结果永远不会完成，不能等。
    unawaited(_inbox.close());
    if (connection case final open?) await disposeConnection(open);
  }
}
