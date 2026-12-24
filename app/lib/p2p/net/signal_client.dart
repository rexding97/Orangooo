import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';

import '../identity/device_identity.dart';
import '../identity/invite_code.dart';
import '../identity/p2p_codec.dart';
import '../p2p_contracts.dart';
import 'signal_channels.dart';

const int _maxWatch = 64;
const int _maxClientMessageBytes = 8 * 1024;

class SignalTimings {
  const SignalTimings({
    this.connect = const Duration(seconds: 15),
    this.request = const Duration(seconds: 10),
    this.foregroundPing = const Duration(seconds: 30),
    this.backgroundPing = const Duration(minutes: 4),
    this.pong = const Duration(seconds: 10),
    this.firstRetry = const Duration(seconds: 1),
    this.maxRetry = const Duration(minutes: 2),
    this.replacedRetry = const Duration(minutes: 1),
    this.unauthorizedRetry = const Duration(minutes: 10),
  });

  final Duration connect;
  final Duration request;
  final Duration foregroundPing;
  final Duration backgroundPing;
  final Duration pong;
  final Duration firstRetry;
  final Duration maxRetry;

  /// 被同一设备的新连接顶替后，过这么久再试：立刻重连会互相顶来顶去。
  final Duration replacedRetry;
  final Duration unauthorizedRetry;
}

enum SignalState {
  stopped,
  connecting,
  online,

  /// 等着重连。
  waiting,

  /// 访问口令不对。
  unauthorized,
}

/// 用户填的地址 → WebSocket 地址；不合格抛 [FormatException]。
Uri signalEndpoint(String input) {
  final text = input.trim();
  if (!isSignalUrl(text)) throw const FormatException('发现服务地址不正确');
  final uri = Uri.parse(text);
  final secure = uri.scheme == 'https' || uri.scheme == 'wss';
  final base = uri.path.replaceAll(RegExp(r'/+$'), '');
  return Uri(
    scheme: secure ? 'wss' : 'ws',
    host: uri.host,
    port: uri.hasPort ? uri.port : null,
    path: base.endsWith('/v1/ws') ? base : '$base/v1/ws',
  );
}

/// 发现服务的客户端：保持一条长连接，断了自动重连。
///
/// 发现服务不可信：它说谁在线、转来什么内容，都只当线索，身份由签名确认。
class SignalClient extends ChangeNotifier implements PairingSignal {
  SignalClient({
    required this._identity,
    required String url,
    this._accessKey = '',
    this._timings = const SignalTimings(),
    this._now = DateTime.now,
    Random? random,
  })  : _endpoint = signalEndpoint(url),
        _random = random ?? Random();

  final DeviceIdentity _identity;
  final Uri _endpoint;
  final String _accessKey;
  final SignalTimings _timings;
  final DateTime Function() _now;
  final Random _random;

  final _incoming = StreamController<SignalEnvelope>.broadcast();
  final _presence = StreamController<PresenceChange>.broadcast();
  final _knocks = StreamController<KnockEvent>.broadcast();

  SignalState _state = SignalState.stopped;
  WebSocket? _socket;
  Set<String> _watch = const {};
  final Set<String> _online = {};
  final Map<String, Completer<void>> _requests = {};
  final Map<String, (Uint8List, DateTime)> _invites = {};
  Completer<void>? _ready;
  Timer? _retryTimer, _pingTimer, _pongTimer;
  int _failures = 0, _requestId = 0, _generation = 0;
  bool _foreground = true;
  int? _stunPort;
  Duration _clockOffset = Duration.zero;

  SignalState get state => _state;
  bool get connected => _state == SignalState.online;
  Set<String> get online => Set.unmodifiable(_online);

  /// 发现服务的时间减本机时间，用来提示「手机时间不准」。
  Duration get clockOffset => _clockOffset;

  /// 查询本机公网地址用的 STUN；没连上时为空，只剩局域网地址。
  List<String> get stunServers {
    final port = _stunPort;
    if (!connected || port == null) return const [];
    final host = _endpoint.host;
    return ['stun:${host.contains(':') ? '[$host]' : host}:$port'];
  }

  @override
  Stream<SignalEnvelope> get incoming => _incoming.stream;
  @override
  Stream<PresenceChange> get presence => _presence.stream;
  @override
  Stream<KnockEvent> get knocks => _knocks.stream;

  void start() {
    if (_state == SignalState.stopped) _connect();
  }

  Future<void> stop() async {
    _generation++;
    _retryTimer?.cancel();
    _setState(SignalState.stopped);
    await _dropSocket(WebSocketStatus.normalClosure);
  }

  @override
  void dispose() {
    unawaited(stop());
    unawaited(_incoming.close());
    unawaited(_presence.close());
    unawaited(_knocks.close());
    super.dispose();
  }

  /// 网络变了：旧连接多半已经不通，马上重连。
  void onNetworkChanged() {
    if (_state == SignalState.stopped) return;
    _failures = 0;
    _reconnectNow();
  }

  void setForeground(bool foreground) {
    if (_foreground == foreground) return;
    _foreground = foreground;
    if (connected) {
      _schedulePing();
      if (foreground) ping();
    } else if (foreground && _state == SignalState.waiting) {
      _reconnectNow();
    }
  }

  /// 立即确认连接还活着；后台由系统闹钟唤醒时调用。
  void ping() {
    if (!connected || _pongTimer != null) return;
    _pongTimer = Timer(_timings.pong, () {
      _pongTimer = null;
      _reconnectNow();
    });
    _write({'type': 'ping'});
    _schedulePing();
  }

  /// 等到连上；[timeout] 内没连上抛 [P2pErrorCode.signalUnavailable]。
  Future<void> waitOnline({required Duration timeout}) async {
    if (connected) return;
    start();
    try {
      await (_ready ??= Completer<void>()).future.timeout(timeout);
    } on TimeoutException {
      throw const P2pException(P2pErrorCode.signalUnavailable, 'timeout');
    }
  }

  void _reconnectNow() {
    _generation++;
    _retryTimer?.cancel();
    unawaited(_dropSocket(WebSocketStatus.goingAway));
    _connect();
  }

  void _setState(SignalState next) {
    if (_state == next) return;
    _state = next;
    notifyListeners();
  }

  Future<void> _connect() async {
    final generation = ++_generation;
    _setState(SignalState.connecting);
    WebSocket? socket;
    try {
      final connecting = WebSocket.connect(
        _endpoint.toString(),
        headers: {if (_accessKey.isNotEmpty) 'Authorization': 'Bearer $_accessKey'},
      );
      // 超时后才连上的那条要关掉，不能留着占名额。
      unawaited(connecting.then<void>((late) {
        if (generation != _generation) unawaited(late.close());
      }, onError: (_) {}));
      socket = await connecting.timeout(_timings.connect);
    } catch (_) {
      if (generation == _generation) _retryLater(null);
      return;
    }
    if (generation != _generation) return;
    _socket = socket;
    // 握手后一直没走完认证，也算没连上。
    final guard = Timer(_timings.connect, () {
      if (generation == _generation && !connected) unawaited(socket!.close());
    });
    socket.listen(
      (data) {
        if (generation == _generation) unawaited(_onData(data, generation));
      },
      onError: (Object _) {},
      onDone: () {
        guard.cancel();
        if (generation == _generation) _onClosed(socket!.closeCode);
      },
      cancelOnError: false,
    );
  }

  void _onClosed(int? code) {
    _cleanUp();
    _retryLater(code);
  }

  void _retryLater(int? closeCode) {
    final Duration wait;
    switch (closeCode) {
      case 4401:
        _setState(SignalState.unauthorized);
        wait = _timings.unauthorizedRetry;
      case 4409:
        _setState(SignalState.waiting);
        wait = _timings.replacedRetry;
      default:
        _setState(SignalState.waiting);
        final doubled = _timings.firstRetry * pow(2, min(_failures, 10)).toInt();
        final capped = doubled < _timings.maxRetry ? doubled : _timings.maxRetry;
        // 加抖动：发现服务重启后，不要所有手机同一秒连回来。
        wait = capped * (0.5 + _random.nextDouble() / 2);
        _failures++;
    }
    _retryTimer?.cancel();
    _retryTimer = Timer(wait, _connect);
  }

  Future<void> _dropSocket(int code) async {
    final socket = _socket;
    _cleanUp();
    // 网络断了时关闭会等很久，不值得等。
    if (socket != null) {
      try {
        await socket.close(code).timeout(const Duration(seconds: 2));
      } catch (_) {}
    }
  }

  void _cleanUp() {
    _socket = null;
    _pingTimer?.cancel();
    _pongTimer?.cancel();
    _pongTimer = null;
    _stunPort = null;
    for (final request in _requests.values) {
      request.completeError(const P2pException(P2pErrorCode.signalUnavailable, 'closed'));
    }
    _requests.clear();
    final gone = _online.toList();
    _online.clear();
    for (final id in gone) {
      _presence.add(PresenceChange(id, false));
    }
  }

  void _write(Map<String, dynamic> message) => _socket?.add(jsonEncode(message));

  void _schedulePing() {
    _pingTimer?.cancel();
    _pingTimer = Timer(_foreground ? _timings.foregroundPing : _timings.backgroundPing, ping);
  }

  Future<void> _onData(Object? data, int generation) async {
    if (data is! String || data.length > maxSignalFrameBytes) return;
    try {
      final message = jsonDecode(data);
      if (message is! Map<String, dynamic>) return;
      switch (message['type']) {
        case 'challenge':
          await _authenticate(readText(message, 'nonce'), generation);
        case 'ready':
          _onReady(message);
        case 'pong':
          _pongTimer?.cancel();
          _pongTimer = null;
        case 'ping':
          _write({'type': 'pong'});
        case 'presence':
          final id = message['device_id'];
          if (isHashText(id) && message['online'] is bool) {
            _setOnline(id as String, message['online'] as bool);
          }
        case 'signal':
          _incoming.add(_envelope(message));
        case 'knock':
          if (!isHashText(message['token_hash'])) return;
          _knocks.add(KnockEvent(
            tokenHash: message['token_hash'] as String,
            envelope: _envelope(message),
          ));
        case 'result':
          _onResult(message);
      }
    } on FormatException {
      // 看不懂的内容直接丢掉，不影响连接。
    }
  }

  SignalEnvelope _envelope(Map<String, dynamic> message) {
    final envelope = envelopeFromJson(message['body']);
    if (envelope.from != message['from'] || envelope.to != _identity.deviceId) {
      throw const FormatException('来源不符');
    }
    return envelope;
  }

  Future<void> _authenticate(String nonce, int generation) async {
    b64Decode(nonce, length: 32);
    final auth = await _identity.sign(SignPurpose.auth, {
      'type': 'auth',
      'device_id': _identity.deviceId,
      'pubkey': b64Encode(_identity.publicKey),
      'nonce': nonce,
      'ts_ms': _now().millisecondsSinceEpoch,
      'watch': _watch.toList(),
    });
    if (generation == _generation) _write(auth);
  }

  void _onReady(Map<String, dynamic> message) {
    final port = message['stun_port'];
    _stunPort = port is int && port > 0 && port < 65536 ? port : null;
    if (message['server_time_ms'] case final int server) {
      _clockOffset = Duration(milliseconds: server - _now().millisecondsSinceEpoch);
    }
    _failures = 0;
    _setState(SignalState.online);
    _schedulePing();
    final ready = _ready;
    _ready = null;
    ready?.complete();
    if (message['online'] case final List<dynamic> online) {
      for (final id in online.take(_maxWatch)) {
        if (isHashText(id)) _setOnline(id as String, true);
      }
    }
    // 认证期间关注列表可能变过，再发一次以本机现在的为准。
    _write({'type': 'watch', 'watch': _watch.toList()});
    // 发现服务重启会忘掉邀请，重新登记还没过期的。
    final now = _now();
    _invites.removeWhere((_, invite) => !now.isBefore(invite.$2));
    for (final (token, expires) in _invites.values.toList()) {
      _request(_inviteMessage(token, expires.difference(now))).ignore();
    }
  }

  void _setOnline(String id, bool online) {
    // 只认自己关注的，别的设备与本机无关。
    if (online && !_watch.contains(id)) return;
    if (online ? _online.add(id) : _online.remove(id)) {
      _presence.add(PresenceChange(id, online));
    }
  }

  void _onResult(Map<String, dynamic> message) {
    final request = _requests.remove(message['id']);
    if (request == null) return;
    if (message['ok'] == true) {
      request.complete();
      return;
    }
    final error = message['error'];
    final code = P2pErrorCode.fromWire(error is String ? error : null);
    request.completeError(P2pException(code ?? P2pErrorCode.signalUnavailable, 'result'));
  }

  /// 发一条要答复的消息。只有「已转交」的意思，对方可能其实已经掉线。
  Future<void> _request(Map<String, dynamic> message) async {
    if (!connected) throw const P2pException(P2pErrorCode.signalUnavailable, 'offline');
    final id = '${++_requestId}';
    final text = jsonEncode({...message, 'id': id});
    if (utf8.encode(text).length > _maxClientMessageBytes) {
      throw const P2pException(P2pErrorCode.tooLarge, 'signal');
    }
    final waiter = _requests[id] = Completer<void>();
    _socket!.add(text);
    try {
      await waiter.future.timeout(_timings.request);
    } on TimeoutException {
      throw const P2pException(P2pErrorCode.signalUnavailable, 'timeout');
    } finally {
      _requests.remove(id);
    }
  }

  @override
  Future<void> send(SignalEnvelope envelope) =>
      _request({'type': 'signal', 'to': envelope.to, 'body': envelopeToJson(envelope)});

  @override
  Future<void> knock(Uint8List token, SignalEnvelope envelope) =>
      _request({'type': 'knock', 'token': b64Encode(token), 'body': envelopeToJson(envelope)});

  Map<String, dynamic> _inviteMessage(Uint8List token, Duration ttl) => {
        'type': 'invite_open',
        'token_hash': hashText(token),
        'ttl_ms': ttl.inMilliseconds.clamp(1, 600000),
      };

  @override
  Future<void> openInvite(Uint8List token, Duration ttl) async {
    await _request(_inviteMessage(token, ttl));
    _invites[hashText(token)] = (token, _now().add(ttl));
  }

  @override
  Future<void> closeInvite(Uint8List token) async {
    final hash = hashText(token);
    _invites.remove(hash);
    if (connected) await _request({'type': 'invite_close', 'token_hash': hash});
  }

  @override
  Future<void> watch(Set<String> deviceIds) async {
    _watch = Set.unmodifiable(
        deviceIds.where((id) => id != _identity.deviceId).take(_maxWatch).toSet());
    for (final id in _online.difference(_watch).toList()) {
      _setOnline(id, false);
    }
    if (connected) _write({'type': 'watch', 'watch': _watch.toList()});
  }
}
