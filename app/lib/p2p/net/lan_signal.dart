import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show visibleForTesting;

import '../identity/invite_code.dart';
import '../identity/p2p_codec.dart';
import '../p2p_contracts.dart';
import 'lan_discovery.dart';
import 'signal_channels.dart';

const int _maxWatch = 64;
const int _maxConnections = 16;
const int _maxRequestsPerMinute = 60;
const int _maxKnownServices = 64;

/// 同一 Wi-Fi 里交换连接信息，不需要公网。
///
/// 每次操作开一条短 TCP：发一行 JSON，收一行 JSON，关闭。
/// - `probe`：互相认出对方。只发带随机数的摘要，不认识的设备看不出是谁。
/// - `signal`：转交一条连接信息；身份由签名确认，这一层不判断真假。
/// - `knock`：配对时凭口令敲门。
class LanSignalChannel implements PairingSignal {
  LanSignalChannel({
    required this.deviceId,
    required this._discovery,
    this._timeout = const Duration(seconds: 3),
    this._now = DateTime.now,
    this._random,
    @visibleForTesting this.allowHost = isPrivateIpv4,
  });

  final String deviceId;
  final LanDiscovery _discovery;
  final Duration _timeout;
  final DateTime Function() _now;
  final Random? _random;

  /// 只和内网地址打交道。
  final bool Function(String host) allowHost;

  final _incoming = StreamController<SignalEnvelope>.broadcast();
  final _presence = StreamController<PresenceChange>.broadcast();
  final _knocks = StreamController<KnockEvent>.broadcast();

  ServerSocket? _server;
  StreamSubscription<LanServiceEvent>? _events;
  Set<String> _watch = const {};
  final Map<String, LanServiceFound> _services = {};
  final Map<String, _LanPeer> _peers = {};

  /// 收到 offer 时记下来路，应答按原路回去；对方可能还没被发现到。
  final Map<String, _Address> _replyTo = {};
  final Map<String, DateTime> _invites = {};
  final Map<String, List<DateTime>> _hits = {};
  int _connections = 0;
  bool _discovering = false;

  int? get port => _server?.port;
  Set<String> get online => Set.unmodifiable(_peers.keys);

  @override
  Stream<SignalEnvelope> get incoming => _incoming.stream;
  @override
  Stream<PresenceChange> get presence => _presence.stream;
  @override
  Stream<KnockEvent> get knocks => _knocks.stream;

  Future<void> start() async {
    if (_server != null) return;
    final server = _server = await ServerSocket.bind(InternetAddress.anyIPv4, 0);
    server.listen((socket) => unawaited(_serve(socket)), onError: (Object _) {});
    _events = _discovery.events.listen(_onService);
    await _startDiscovery();
  }

  Future<void> _startDiscovery() async {
    final port = this.port;
    if (port == null) return;
    _discovering = true;
    try {
      await _discovery.start(serviceId: b64Encode(randomBytes(12, _random)), port: port);
    } catch (_) {
      // 系统不支持或没有 Wi-Fi：跨网络那条路还能用。
      _discovering = false;
    }
  }

  Future<void> stop() async {
    await _events?.cancel();
    _events = null;
    final server = _server;
    _server = null;
    if (_discovering) {
      _discovering = false;
      try {
        await _discovery.stop();
      } catch (_) {}
    }
    await server?.close();
    _forgetAll();
  }

  /// 换了网络：旧地址都作废，重新发现。
  Future<void> onNetworkChanged() async {
    if (_server == null) return;
    _forgetAll();
    if (_discovering) {
      try {
        await _discovery.stop();
      } catch (_) {}
    }
    await _startDiscovery();
  }

  /// 重新确认已发现的设备是否还在；回到前台、定时同步前调用。
  Future<void> refresh() async {
    await Future.wait([
      for (final service in _services.values.toList()) _probeService(service),
    ]);
  }

  void _forgetAll() {
    _services.clear();
    _replyTo.clear();
    for (final id in _peers.keys.toList()) {
      _offline(id);
    }
  }

  @override
  Future<void> watch(Set<String> deviceIds) async {
    _watch = Set.unmodifiable(deviceIds.where((id) => id != deviceId).take(_maxWatch).toSet());
    for (final id in _peers.keys.toList()) {
      if (!_watch.contains(id)) _offline(id);
    }
    if (_server != null) unawaited(refresh());
  }

  void _onService(LanServiceEvent event) {
    switch (event) {
      case LanServiceFound():
        if (event.port < 1 || event.port > 65535) return;
        if (_services.length >= _maxKnownServices && !_services.containsKey(event.serviceId)) return;
        _services[event.serviceId] = event;
        unawaited(_probeService(event));
      case LanServiceLost():
        _services.remove(event.serviceId);
        for (final entry in _peers.entries.toList()) {
          if (entry.value.serviceId == event.serviceId) _offline(entry.key);
        }
    }
  }

  void _found(String id, _Address address, {String? serviceId}) {
    final known = _peers[id];
    _peers[id] = _LanPeer(address, serviceId ?? known?.serviceId);
    if (known == null) _presence.add(PresenceChange(id, true));
  }

  void _offline(String id) {
    if (_peers.remove(id) != null) _presence.add(PresenceChange(id, false));
  }

  // ---- 发起 ----

  static String _tag(String label, String nonce, String id) =>
      hashText(utf8.encode('mikanoo/lan-$label/v1\n$nonce\n$id'));

  Future<void> _probeService(LanServiceFound service) async {
    if (_watch.isEmpty) return;
    for (final host in service.hosts.where(allowHost).take(4)) {
      final nonce = b64Encode(randomBytes(16, _random));
      final watched = _watch.toList();
      final Map<String, dynamic> reply;
      try {
        reply = await _exchange(_Address(host, service.port), {
          'op': 'probe',
          'nonce': nonce,
          'from': _tag('from', nonce, deviceId),
          'to': [for (final id in watched) _tag('to', nonce, id)],
          'port': port,
        });
      } on P2pException {
        continue;
      }
      for (final id in watched) {
        if (reply['proof'] == _tag('proof', nonce, id)) {
          if (_watch.contains(id)) {
            _found(id, _Address(host, service.port), serviceId: service.serviceId);
          }
          return;
        }
      }
      return; // 连得上但不认识，不必再试它的其他地址。
    }
    for (final entry in _peers.entries.toList()) {
      if (entry.value.serviceId == service.serviceId) _offline(entry.key);
    }
  }

  @override
  Future<void> send(SignalEnvelope envelope) async {
    final id = envelope.to;
    final address = _replyTo.remove(envelope.sid) ?? _peers[id]?.address;
    if (address == null) throw const P2pException(P2pErrorCode.peerOffline, 'lan');
    try {
      await _deliver(address, {'op': 'signal', 'body': envelopeToJson(envelope)});
    } on P2pException catch (e) {
      if (e.code == P2pErrorCode.peerOffline) _offline(id);
      rethrow;
    }
  }

  Future<void> _deliver(_Address address, Map<String, dynamic> message) async {
    final reply = await _exchange(address, {...message, 'port': port});
    if (reply['ok'] == true) return;
    throw P2pException(
      P2pErrorCode.fromWire(reply['error'] is String ? reply['error'] as String : null) ??
          P2pErrorCode.peerOffline,
      'lan_reply',
    );
  }

  /// 一问一答。连不上、超时、内容不对都按对方不在线处理。
  Future<Map<String, dynamic>> _exchange(_Address address, Map<String, dynamic> message) async {
    final line = utf8.encode('${jsonEncode(message)}\n');
    if (line.length > maxSignalFrameBytes) {
      throw const P2pException(P2pErrorCode.tooLarge, 'lan');
    }
    Socket? socket;
    try {
      socket = await Socket.connect(address.host, address.port, timeout: _timeout);
      _ignoreWriteErrors(socket);
      socket.add(line);
      final reply = jsonDecode(await _readLine(socket).timeout(_timeout));
      if (reply is Map<String, dynamic>) return reply;
    } on FormatException {
      // 对面不是我们的服务。
    } on IOException {
      // 连不上。
    } on TimeoutException {
      // 没有答复。
    } finally {
      socket?.destroy();
    }
    throw const P2pException(P2pErrorCode.peerOffline, 'lan_exchange');
  }

  /// 对方中途断开时写入会报错，不处理会变成未捕获的异常；读的那一侧自会发现断开。
  static void _ignoreWriteErrors(Socket socket) =>
      unawaited(socket.done.then<void>((_) {}, onError: (Object _) {}));

  static Future<String> _readLine(Socket socket) async {
    final buffer = BytesBuilder(copy: false);
    await for (final chunk in socket) {
      final end = chunk.indexOf(10);
      buffer.add(end < 0 ? chunk : Uint8List.sublistView(chunk, 0, end));
      if (buffer.length > maxSignalFrameBytes) break;
      if (end >= 0) return utf8.decode(buffer.takeBytes());
    }
    throw const FormatException('没有完整的一行');
  }

  // ---- 应答 ----

  Future<void> _serve(Socket socket) async {
    final host = socket.remoteAddress.address;
    _ignoreWriteErrors(socket);
    if (_connections >= _maxConnections || !allowHost(host) || !_allow(host)) {
      socket.destroy();
      return;
    }
    _connections++;
    try {
      final request = jsonDecode(await _readLine(socket).timeout(_timeout));
      if (request is! Map<String, dynamic>) return;
      final reply = _handle(request, host);
      socket.add(utf8.encode('${jsonEncode(reply)}\n'));
      await socket.flush().timeout(_timeout);
    } on FormatException {
      // 看不懂就直接断开，不透露这里是什么。
    } on IOException {
      // 对方断开了。
    } on TimeoutException {
      // 太慢，不等。
    } finally {
      _connections--;
      socket.destroy();
    }
  }

  bool _allow(String host) {
    final now = _now();
    _hits.removeWhere((_, times) => now.difference(times.last) > const Duration(minutes: 1));
    final times = _hits.putIfAbsent(host, () => [])
      ..removeWhere((t) => now.difference(t) > const Duration(minutes: 1));
    times.add(now);
    if (times.length <= _maxRequestsPerMinute) return true;
    times.removeAt(0);
    return false;
  }

  static const _refused = {'ok': false, 'error': 'peer_offline'};

  Map<String, dynamic> _handle(Map<String, dynamic> request, String host) {
    final from = _Address(host, readInt(request, 'port', min: 1, max: 65535));
    switch (request['op']) {
      case 'probe':
        final nonce = readText(request, 'nonce', max: 64);
        final to = request['to'];
        if (to is! List || to.length > _maxWatch || !to.contains(_tag('to', nonce, deviceId))) {
          return _refused;
        }
        // 只有互相认识才表明身份，不让人拿着设备编号来探测。
        for (final id in _watch) {
          if (request['from'] == _tag('from', nonce, id)) {
            _found(id, from);
            return {'ok': true, 'proof': _tag('proof', nonce, deviceId)};
          }
        }
        return _refused;
      case 'signal':
        final envelope = envelopeFromJson(request['body']);
        if (envelope.to != deviceId) return _refused;
        _remember(envelope, from);
        _incoming.add(envelope);
        return const {'ok': true};
      case 'knock':
        final token = b64Decode(readText(request, 'token'), length: 32);
        final envelope = envelopeFromJson(request['body']);
        final hash = hashText(token);
        final expires = _invites[hash];
        if (expires == null || !_now().isBefore(expires)) {
          _invites.remove(hash);
          return const {'ok': false, 'error': 'invite_expired'};
        }
        if (envelope.to != deviceId) return _refused;
        _remember(envelope, from);
        _knocks.add(KnockEvent(tokenHash: hash, envelope: envelope));
        return const {'ok': true};
      default:
        return _refused;
    }
  }

  void _remember(SignalEnvelope envelope, _Address from) {
    if (envelope.type != 'offer') return;
    if (_replyTo.length >= 32) _replyTo.remove(_replyTo.keys.first);
    _replyTo[envelope.sid] = from;
  }

  // ---- 配对 ----

  @override
  Future<void> openInvite(Uint8List token, Duration ttl) async {
    if (_server == null) throw const P2pException(P2pErrorCode.signalUnavailable, 'lan_stopped');
    _invites[hashText(token)] = _now().add(ttl);
  }

  @override
  Future<void> closeInvite(Uint8List token) async => _invites.remove(hashText(token));

  @override
  Future<void> knock(Uint8List token, SignalEnvelope envelope) =>
      throw UnsupportedError('局域网敲门要用 toInviter 指定地址');

  /// 加入方：按二维码里的地址敲门。
  PairingSignal toInviter(List<String> addresses) => _LanKnocker(this, addresses);
}

class _LanKnocker implements PairingSignal {
  _LanKnocker(this._lan, this._addresses);

  final LanSignalChannel _lan;
  final List<String> _addresses;

  @override
  Stream<SignalEnvelope> get incoming => _lan.incoming;
  @override
  Stream<PresenceChange> get presence => _lan.presence;
  @override
  Stream<KnockEvent> get knocks => _lan.knocks;
  @override
  Future<void> send(SignalEnvelope envelope) => _lan.send(envelope);
  @override
  Future<void> watch(Set<String> deviceIds) => _lan.watch(deviceIds);
  @override
  Future<void> openInvite(Uint8List token, Duration ttl) => _lan.openInvite(token, ttl);
  @override
  Future<void> closeInvite(Uint8List token) => _lan.closeInvite(token);

  @override
  Future<void> knock(Uint8List token, SignalEnvelope envelope) async {
    var failure = const P2pException(P2pErrorCode.peerOffline, 'no_lan_address');
    for (final text in _addresses) {
      final [host, port] = text.split(':');
      if (!_lan.allowHost(host)) continue;
      try {
        return await _lan._deliver(_Address(host, int.parse(port)), {
          'op': 'knock',
          'token': b64Encode(token),
          'body': envelopeToJson(envelope),
        });
      } on P2pException catch (e) {
        failure = e;
        // 找对了人但口令无效，换地址也没用。
        if (e.code != P2pErrorCode.peerOffline) break;
      }
    }
    throw failure;
  }
}

class _Address {
  const _Address(this.host, this.port);
  final String host;
  final int port;
}

class _LanPeer {
  const _LanPeer(this.address, this.serviceId);
  final _Address address;
  final String? serviceId;
}
