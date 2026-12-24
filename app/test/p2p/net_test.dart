import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:chengtuan_ledger/p2p/identity/device_identity.dart';
import 'package:chengtuan_ledger/p2p/identity/p2p_codec.dart';
import 'package:chengtuan_ledger/p2p/net/lan_discovery.dart';
import 'package:chengtuan_ledger/p2p/net/lan_signal.dart';
import 'package:chengtuan_ledger/p2p/net/p2p_platform.dart';
import 'package:chengtuan_ledger/p2p/net/signal_channels.dart';
import 'package:chengtuan_ledger/p2p/net/signal_client.dart';
import 'package:chengtuan_ledger/p2p/p2p_contracts.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'p2p_test_helpers.dart';

const quick = SignalTimings(
  connect: Duration(seconds: 1),
  request: Duration(milliseconds: 700),
  foregroundPing: Duration(milliseconds: 60),
  backgroundPing: Duration(seconds: 30),
  pong: Duration(milliseconds: 700),
  firstRetry: Duration(milliseconds: 20),
  maxRetry: Duration(milliseconds: 80),
  replacedRetry: Duration(milliseconds: 1500),
  unauthorizedRetry: Duration(milliseconds: 1500),
);

/// 本地假发现服务：真的走 WebSocket，行为由测试控制。
class FakeSignald {
  FakeSignald._(this._http);

  static Future<FakeSignald> start() async {
    final s = FakeSignald._(await HttpServer.bind(InternetAddress.loopbackIPv4, 0));
    s._http.listen(s._onRequest);
    addTearDown(s.close);
    return s;
  }

  final HttpServer _http;
  final List<WebSocket> sockets = [];
  final List<Map<String, dynamic>> received = [];
  final List<String?> authorization = [];
  final List<DateTime> dials = [];

  /// 握手后立刻用这个代码关闭。
  int? closeWith;

  /// 不升级，直接回这个 HTTP 状态。
  int? httpStatus;
  bool answerPing = true, silent = false;
  List<String> online = [];

  /// 按消息类型决定答复；返回 null 表示不答。
  Map<String, dynamic>? Function(Map<String, dynamic> message) onRequest =
      (m) => {'ok': true};

  String get url => 'http://127.0.0.1:${_http.port}';
  WebSocket get last => sockets.last;
  List<Map<String, dynamic>> of(String type) =>
      received.where((m) => m['type'] == type).toList();

  Future<void> close() async {
    for (final s in sockets) {
      unawaited(s.close());
    }
    await _http.close(force: true);
  }

  Future<void> _onRequest(HttpRequest request) async {
    dials.add(DateTime.now());
    authorization.add(request.headers.value('authorization'));
    if (httpStatus case final status?) {
      request.response.statusCode = status;
      return request.response.close();
    }
    expect(request.uri.path, '/v1/ws');
    final socket = await WebSocketTransformer.upgrade(request);
    sockets.add(socket);
    if (closeWith case final code?) {
      unawaited(socket.close(code));
      return;
    }
    final nonce = b64Encode(Uint8List(32));
    socket.listen((data) async {
      final m = jsonDecode(data as String) as Map<String, dynamic>;
      received.add(m);
      switch (m['type']) {
        case 'auth':
          expect(m['nonce'], nonce);
          expect(
              await verifySigned(SignPurpose.auth, m,
                  publicKey: b64Decode(m['pubkey'] as String)),
              isTrue);
          if (silent) return;
          push({
            'type': 'ready',
            'server_time_ms': DateTime.now().millisecondsSinceEpoch + 5000,
            'stun_port': 3478,
            'online': online,
          });
        case 'ping':
          if (answerPing) push({'type': 'pong'});
        case 'watch':
          break;
        default:
          final reply = onRequest(m);
          if (reply != null) push({'type': 'result', 'id': m['id'], ...reply});
      }
    }, onError: (Object _) {});
    push({'type': 'challenge', 'nonce': nonce});
  }

  void push(Object message) => last.add(message is String ? message : jsonEncode(message));
}

Future<void> pause(int ms) => Future<void>.delayed(Duration(milliseconds: ms));

Future<SignalEnvelope> offer(DeviceIdentity from, DeviceIdentity to,
        {String sid = 's1', String sdp = 'v=0'}) =>
    signEnvelope(from, to: to.deviceId, sid: sid, ts: 1, type: 'offer', sdp: sdp);

void main() {
  group('连接信息', () {
    test('签名能验；改任何一处、换人、换公钥都不通过', () async {
      final a = await identity(1), b = await identity(2);
      final e = await signEnvelope(a,
          to: b.deviceId, sid: 's', ts: 5, type: 'offer', sdp: 'x', withPublicKey: true);
      final json = envelopeToJson(e);
      expect(await verifyEnvelope(envelopeFromJson(json), a.publicKey), isTrue);
      expect(await verifyEnvelope(e, b.publicKey), isFalse);
      for (final change in <Map<String, dynamic>>[
        {'sdp': 'y'},
        {'sid': 't'},
        {'ts': 6},
        {'to': a.deviceId},
        {'type': 'answer'},
      ]) {
        expect(await verifyEnvelope(envelopeFromJson({...json, ...change}), a.publicKey), isFalse,
            reason: '$change');
      }
      for (final change in <Map<String, dynamic>>[
        {'pubkey': b64Encode(b.publicKey)},
        {'type': 'evil'},
        {'v': 2},
        {'from': 'x'},
        {'sdp': 5},
        {'type': 'reject'},
      ]) {
        expect(() => envelopeFromJson({...json, ...change}), throwsFormatException,
            reason: '$change');
      }
      expect(() => envelopeFromJson('x'), throwsFormatException);
    });
  });

  group('发现服务', () {
    late FakeSignald server;
    late DeviceIdentity me, other;

    setUp(() async {
      server = await FakeSignald.start();
      me = await identity(1);
      other = await identity(2);
    });

    SignalClient client({String key = '', SignalTimings timings = quick}) {
      final c = SignalClient(
          identity: me, url: server.url, accessKey: key, timings: timings);
      addTearDown(c.dispose);
      return c;
    }

    Future<SignalClient> online({SignalTimings timings = quick}) async {
      final c = client(timings: timings);
      await c.waitOnline(timeout: const Duration(seconds: 3));
      return c;
    }

    test('地址换算；不合格的不收', () {
      expect('${signalEndpoint('https://a.example/')}', 'wss://a.example/v1/ws');
      expect('${signalEndpoint('http://10.0.0.2:8790/x')}', 'ws://10.0.0.2:8790/x/v1/ws');
      expect('${signalEndpoint('wss://a.example/v1/ws')}', 'wss://a.example/v1/ws');
      for (final bad in ['', 'a.example', 'ftp://a', 'https://u:p@a.example']) {
        expect(() => signalEndpoint(bad), throwsFormatException);
      }
    });

    test('认证、口令、在线状态、STUN 地址', () async {
      server.online = [other.deviceId, 'garbage'];
      final c = client(key: 'k1');
      final seen = <String>[];
      c.presence.listen((p) => seen.add('${p.deviceId == other.deviceId}${p.online}'));
      await c.watch({other.deviceId, me.deviceId});
      expect(c.stunServers, isEmpty);
      await c.waitOnline(timeout: const Duration(seconds: 3));
      expect(server.authorization.single, 'Bearer k1');
      expect(server.of('auth').single['watch'], [other.deviceId], reason: '不关注自己');
      expect(c.online, {other.deviceId});
      expect(c.stunServers, ['stun:127.0.0.1:3478']);
      expect(c.clockOffset.inSeconds, closeTo(5, 1));
      server.push({'type': 'presence', 'device_id': other.deviceId, 'online': false});
      server.push({'type': 'presence', 'device_id': (await identity(9)).deviceId, 'online': true});
      await until(() => seen.length == 2);
      await pause(20);
      expect(seen, ['truetrue', 'truefalse']);
      expect(c.online, isEmpty);
    });

    test('转发：错误码照实报；没答复当连不上', () async {
      final c = await online();
      final e = await offer(me, other);
      await c.send(e);
      expect(server.of('signal').single['to'], other.deviceId);
      expect(envelopeFromJson(server.of('signal').single['body']).sig, e.sig);
      for (final code in [P2pErrorCode.peerOffline, P2pErrorCode.rateLimited]) {
        server.onRequest = (_) => {'ok': false, 'error': code.wire};
        await expectLater(c.send(e), throwsP2p(code));
      }
      server.onRequest = (_) => {'ok': false, 'error': 7};
      await expectLater(c.send(e), throwsP2p(P2pErrorCode.signalUnavailable));
      server.onRequest = (_) => null;
      await expectLater(c.send(e), throwsP2p(P2pErrorCode.signalUnavailable));
      final before = server.received.length;
      await expectLater(c.send(await offer(me, other, sdp: 'x' * 9000)),
          throwsP2p(P2pErrorCode.tooLarge));
      expect(server.received.length, before, reason: '超限的不发出去');
    });

    test('收到的内容：来源对不上、收件人不是我、乱码都丢掉，连接不受影响', () async {
      final c = await online();
      final got = <SignalEnvelope>[];
      c.incoming.listen(got.add);
      final e = await offer(other, me);
      final body = envelopeToJson(e);
      server
        ..push('不是 JSON')
        ..push([1, 2])
        ..push({'type': 'result', 'id': '', 'ok': false, 'error': 'rate_limited'})
        ..push({'type': 'unknown'})
        ..push({'type': 'signal', 'from': me.deviceId, 'body': body})
        ..push({
          'type': 'signal',
          'from': other.deviceId,
          'body': envelopeToJson(await offer(other, other)),
        })
        ..push({'type': 'signal', 'from': other.deviceId, 'body': 'x' * 20000})
        ..push({'type': 'signal', 'from': other.deviceId, 'body': body});
      await until(() => got.isNotEmpty);
      expect(got.single.sig, e.sig);
      expect(c.connected, isTrue);
    });

    test('邀请：登记、敲门、关闭；重连后重新登记没过期的', () async {
      final c = await online();
      final token = Uint8List.fromList(List.filled(32, 7));
      final short = Uint8List.fromList(List.filled(32, 8));
      await c.openInvite(token, const Duration(minutes: 10));
      await c.openInvite(short, const Duration(milliseconds: 1));
      expect(server.of('invite_open').first['token_hash'], hashText(token));
      expect(jsonEncode(server.received), isNot(contains(b64Encode(token))),
          reason: '口令本身不给发现服务');
      final knocks = <KnockEvent>[];
      c.knocks.listen(knocks.add);
      server.push({
        'type': 'knock',
        'token_hash': hashText(token),
        'from': other.deviceId,
        'body': envelopeToJson(await offer(other, me)),
      });
      await until(() => knocks.isNotEmpty);
      expect(knocks.single.tokenHash, hashText(token));

      server.received.clear();
      await server.last.close();
      await until(() => server.of('invite_open').isNotEmpty);
      await pause(20);
      expect(server.of('invite_open').map((m) => m['token_hash']), [hashText(token)]);
      await c.closeInvite(token);
      server.received.clear();
      await server.last.close();
      await until(() => server.of('watch').isNotEmpty);
      await pause(20);
      expect(server.of('invite_open'), isEmpty);
    });

    test('断线自动重连，期间在线的设备都算离线', () async {
      server.online = [other.deviceId];
      final c = client();
      await c.watch({other.deviceId});
      await c.waitOnline(timeout: const Duration(seconds: 3));
      final states = <SignalState>[];
      c.addListener(() => states.add(c.state));
      final seen = <bool>[];
      c.presence.listen((p) => seen.add(p.online));
      await server.last.close();
      await until(() => server.sockets.length == 2 && c.connected);
      await pause(10);
      expect(states, [SignalState.waiting, SignalState.connecting, SignalState.online]);
      expect(seen, [false, true]);
    });

    test('心跳没回应：换一条连接', () async {
      server.answerPing = false;
      final c = await online();
      await until(() => server.sockets.length >= 2);
      server.answerPing = true;
      // 有回应之后就一直用同一条。
      await until(() => c.connected && server.of('ping').isNotEmpty);
      final socket = server.last;
      server.received.clear();
      await until(() => server.of('ping').length >= 3);
      expect(server.last, same(socket));
    });

    test('握手后迟迟不给结果：放弃重来', () async {
      server.silent = true;
      final c = client(
          timings: const SignalTimings(
              connect: Duration(milliseconds: 100), firstRetry: Duration(milliseconds: 10)));
      await expectLater(c.waitOnline(timeout: const Duration(milliseconds: 50)),
          throwsP2p(P2pErrorCode.signalUnavailable));
      await until(() => server.sockets.length >= 2);
      expect(c.connected, isFalse);
    });

    test('4401 口令不对、4409 被顶替：都不立刻重连', () async {
      for (final (code, state) in [
        (4401, SignalState.unauthorized),
        (4409, SignalState.waiting),
      ]) {
        server
          ..closeWith = code
          ..dials.clear();
        final c = client()..start();
        await until(() => c.state == state);
        await pause(200);
        expect(server.dials, hasLength(1), reason: '$code');
        await until(() => server.dials.length == 2);
        await c.stop();
      }
    });

    test('HTTP 429：逐次加长间隔', () async {
      server.httpStatus = 429;
      final c = client(
          timings: const SignalTimings(
              firstRetry: Duration(milliseconds: 40), maxRetry: Duration(milliseconds: 160)))
        ..start();
      await until(() => server.dials.length >= 9);
      final gaps = [
        for (var i = 1; i < 9; i++) server.dials[i].difference(server.dials[i - 1]).inMilliseconds,
      ];
      expect(gaps[0], greaterThanOrEqualTo(18));
      expect(gaps[2], greaterThanOrEqualTo(75));
      // 不封顶的话，这一次至少要等 2.5 秒。
      expect(gaps[7], inInclusiveRange(75, 2400), reason: '有上限');
      server.httpStatus = null;
      await until(() => c.connected);
    });

    test('网络变化立刻重连；停止后不再连', () async {
      final c = await online();
      c.onNetworkChanged();
      await until(() => server.sockets.length == 2 && c.connected);
      await c.stop();
      final dials = server.dials.length;
      c.onNetworkChanged();
      await pause(100);
      expect(server.dials.length, dials);
      await expectLater(
          c.send(await offer(me, other)), throwsP2p(P2pErrorCode.signalUnavailable));
    });

    test('进后台后心跳放慢', () async {
      final c = await online();
      c.setForeground(false);
      await pause(80);
      server.received.clear();
      await pause(200);
      expect(server.of('ping'), isEmpty);
      c.ping();
      await until(() => server.of('ping').isNotEmpty);
    });
  });

  group('局域网', () {
    Future<LanSignalChannel> lan(DeviceIdentity id, FakeLan network,
        {DateTime Function() now = DateTime.now}) async {
      final c = LanSignalChannel(
        deviceId: id.deviceId,
        discovery: network.join(),
        allowHost: (h) => h == '127.0.0.1',
        timeout: const Duration(milliseconds: 500),
        now: now,
      );
      addTearDown(c.stop);
      return c;
    }

    Future<Map<String, dynamic>?> ask(int port, Object message) async {
      final socket = await Socket.connect('127.0.0.1', port);
      socket.done.ignore();
      socket.add(utf8.encode(message is String ? message : '${jsonEncode(message)}\n'));
      try {
        final text = await utf8.decoder.bind(socket).join().timeout(const Duration(seconds: 2));
        return text.isEmpty ? null : jsonDecode(text) as Map<String, dynamic>;
      } on SocketException {
        return null;
      } finally {
        socket.destroy();
      }
    }

    test('互相关注才认得出，能互发；离开后显示离线', () async {
      final a = await identity(1), b = await identity(2), c = await identity(3);
      final network = FakeLan();
      final la = await lan(a, network), lb = await lan(b, network), lc = await lan(c, network);
      await la.watch({b.deviceId});
      await lb.watch({a.deviceId});
      await lc.watch({a.deviceId}); // 单方面关注 A
      for (final l in [la, lb, lc]) {
        await l.start();
      }
      await until(() => la.online.isNotEmpty && lb.online.isNotEmpty);
      await pause(50);
      expect(la.online, {b.deviceId});
      expect(lc.online, isEmpty, reason: 'A 没关注 C，就不向它表明身份');

      final got = <SignalEnvelope>[];
      lb.incoming.listen(got.add);
      final e = await offer(a, b);
      await la.send(e);
      await until(() => got.isNotEmpty);
      expect(got.single.sig, e.sig);
      await expectLater(la.send(await offer(a, c)), throwsP2p(P2pErrorCode.peerOffline));

      final seen = <bool>[];
      la.presence.listen((p) => seen.add(p.online));
      await lb.stop();
      await until(() => seen.isNotEmpty);
      expect(seen, [false]);
      expect(la.online, isEmpty);
    });

    test('敲门：口令对才通知；应答按原路回来；关掉或过期后无效', () async {
      final a = await identity(1), b = await identity(2);
      final network = FakeLan();
      var now = DateTime.now();
      final la = await lan(a, network, now: () => now), lb = await lan(b, network);
      await la.start();
      await lb.start();
      final token = Uint8List.fromList(List.filled(32, 7));
      await la.openInvite(token, const Duration(minutes: 10));
      final inviter = lb.toInviter(['8.8.8.8:1', '127.0.0.1:${la.port}']);
      final knocks = <KnockEvent>[];
      la.knocks.listen(knocks.add);
      await expectLater(inviter.knock(Uint8List(32), await offer(b, a)),
          throwsP2p(P2pErrorCode.inviteExpired));
      expect(knocks, isEmpty);
      await inviter.knock(token, await offer(b, a));
      expect(knocks.single.tokenHash, hashText(token));

      final answers = <SignalEnvelope>[];
      inviter.incoming.listen(answers.add);
      await la.send(await signEnvelope(a,
          to: b.deviceId, sid: 's1', ts: 1, type: 'answer', sdp: 'x'));
      await until(() => answers.isNotEmpty);

      now = now.add(const Duration(minutes: 11));
      await expectLater(
          inviter.knock(token, await offer(b, a)), throwsP2p(P2pErrorCode.inviteExpired));
      await expectLater(lb.toInviter([]).knock(token, await offer(b, a)),
          throwsP2p(P2pErrorCode.peerOffline));
    });

    test('畸形、超长、外来请求：不答复或拒绝，服务照常', () async {
      final a = await identity(1), b = await identity(2);
      final la = await lan(a, FakeLan());
      await la.watch({b.deviceId});
      await la.start();
      final got = <SignalEnvelope>[];
      la.incoming.listen(got.add);
      final port = la.port!;
      expect(await ask(port, 'GET / HTTP/1.1\r\n\r\n'), isNull);
      expect(await ask(port, '${'x' * 40000}\n'), isNull);
      expect(await ask(port, [1]), isNull);
      expect((await ask(port, {'op': 'evil', 'port': 1}))!['ok'], false);
      expect((await ask(port, {'op': 'probe', 'nonce': 'n', 'to': [], 'from': 'x', 'port': 1}))!,
          isNot(contains('proof')));
      expect(
          (await ask(port,
              {'op': 'signal', 'port': 1, 'body': envelopeToJson(await offer(a, b))}))!['ok'],
          false,
          reason: '收件人不是我');
      expect(await ask(port, {'op': 'signal', 'port': 1, 'body': {}}), isNull);
      expect(got, isEmpty);
      expect(
          (await ask(port,
              {'op': 'signal', 'port': 1, 'body': envelopeToJson(await offer(b, a))}))!['ok'],
          true);
    });

    test('同一来源太频繁会被挡', () async {
      final a = await identity(1);
      final la = await lan(a, FakeLan());
      await la.start();
      var refused = 0;
      for (var i = 0; i < 70; i++) {
        if (await ask(la.port!, {'op': 'x', 'port': 1}) == null) refused++;
      }
      expect(refused, inInclusiveRange(9, 11));
    });

    test('对方一连上就重置：当作不在线，不留未处理的异常', () async {
      final a = await identity(1), b = await identity(2);
      final rude = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(rude.close);
      rude.listen((s) => s.destroy());
      final la = await lan(a, FakeLan());
      await la.start();
      for (var i = 0; i < 20; i++) {
        await expectLater(
            la.toInviter(['127.0.0.1:${rude.port}']).knock(Uint8List(32), await offer(a, b)),
            throwsP2p(P2pErrorCode.peerOffline));
      }
    });

    test('外网地址的来源不理会；系统不支持发现时不报错', () async {
      final a = await identity(1);
      final strict = LanSignalChannel(deviceId: a.deviceId, discovery: BrokenDiscovery());
      addTearDown(strict.stop);
      await strict.start();
      expect(await ask(strict.port!, {'op': 'x', 'port': 1}), isNull);
      await strict.onNetworkChanged();
    });

    test('换网络后旧地址作废并重新发现；重复启动停止没有影响', () async {
      final a = await identity(1), b = await identity(2);
      final network = FakeLan();
      final la = await lan(a, network), lb = await lan(b, network);
      await la.watch({b.deviceId});
      await lb.watch({a.deviceId});
      await la.start();
      await la.start();
      await lb.start();
      await until(() => la.online.isNotEmpty);
      final changes = <bool>[];
      la.presence.listen((p) => changes.add(p.online));
      await la.onNetworkChanged();
      await until(() => changes.length >= 2);
      expect(changes.take(2), [false, true]);
      await la.stop();
      await la.stop();
      expect(la.port, isNull);
      await expectLater(
          la.openInvite(Uint8List(32), const Duration(minutes: 1)),
          throwsP2p(P2pErrorCode.signalUnavailable));
    });
  });

  group('安卓通道', () {
    TestWidgetsFlutterBinding.ensureInitialized();
    // 测试绑定会拦掉所有网络请求，这里要连本机的假服务。
    HttpOverrides.global = null;
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    const methods = MethodChannel('t/methods'), events = EventChannel('t/events');

    test('没有原生实现时全部安静地返回不可用', () async {
      final p = P2pPlatform(methods: methods, events: events);
      expect(await p.setKeepAlive(enabled: true, startOnBoot: true), isFalse);
      expect(await p.notificationAllowed(), isFalse);
      expect(await p.deviceModel(), '我的手机');
      await p.setStatus(KeepAliveStatus.online);
      await p.start(serviceId: 'x', port: 1);
      expect(p.network, NetworkState.none);
    });

    test('参数和事件的对应；不认识的事件忽略', () async {
      final calls = <MethodCall>[];
      messenger.setMockMethodCallHandler(methods, (call) async {
        calls.add(call);
        return switch (call.method) {
          'networkState' => {'connected': true, 'wifi': true, 'metered': false},
          'setKeepAlive' => true,
          'openBatterySettings' => throw PlatformException(code: 'x'),
          _ => null,
        };
      });
      late MockStreamHandlerEventSink sink;
      messenger.setMockStreamHandler(
          events, MockStreamHandler.inline(onListen: (_, s) => sink = s));
      addTearDown(() {
        messenger.setMockMethodCallHandler(methods, null);
        messenger.setMockStreamHandler(events, null);
      });
      final p = P2pPlatform(methods: methods, events: events);
      addTearDown(p.detach);
      await p.attach();
      await p.attach();
      expect(p.network.allowsOriginals, isTrue);
      expect(await p.setKeepAlive(enabled: true, startOnBoot: false), isTrue);
      expect(calls.last.arguments, {'enabled': true, 'startOnBoot': false});
      await p.openBatterySettings();
      final network = <NetworkState>[], lan = <LanServiceEvent>[];
      var beats = 0;
      p.networkChanges.listen(network.add);
      p.events.listen(lan.add);
      p.heartbeats.listen((_) => beats++);
      sink
        ..success({'type': 'network', 'connected': true, 'wifi': true})
        ..success({'type': 'heartbeat'})
        ..success({'type': 'lan_found', 'id': 'a', 'hosts': ['192.168.1.2', 5], 'port': 9})
        ..success({'type': 'lan_found', 'id': 'a', 'hosts': 'x', 'port': 9})
        ..success({'type': 'lan_lost', 'id': 'a'})
        ..success('?')
        ..success({'type': '?'});
      await pause(20);
      expect(network.single.allowsOriginals, isFalse, reason: '没说是否计费时按计费处理');
      expect(beats, 1);
      expect((lan.first as LanServiceFound).hosts, ['192.168.1.2']);
      expect(lan, hasLength(2));
    });
  });
}

/// 假的局域网：谁启动了，其他人都能看到。
class FakeLan {
  final List<_LanMember> _members = [];
  LanDiscovery join() => _LanMember(this);
}

class _LanMember implements LanDiscovery {
  _LanMember(this._lan);
  final FakeLan _lan;
  final _events = StreamController<LanServiceEvent>.broadcast();
  LanServiceFound? _mine;

  @override
  Stream<LanServiceEvent> get events => _events.stream;
  @override
  Future<void> start({required String serviceId, required int port}) async {
    final mine = _mine = LanServiceFound(serviceId, hosts: const ['127.0.0.1'], port: port);
    for (final m in _lan._members) {
      m._events.add(mine);
      _events.add(m._mine!);
    }
    _lan._members.add(this);
  }

  @override
  Future<void> stop() async {
    _lan._members.remove(this);
    for (final m in _lan._members) {
      m._events.add(LanServiceLost(_mine!.serviceId));
    }
  }
}

class BrokenDiscovery implements LanDiscovery {
  @override
  Stream<LanServiceEvent> get events => const Stream.empty();
  @override
  Future<void> start({required String serviceId, required int port}) async =>
      throw StateError('没有 Wi-Fi');
  @override
  Future<void> stop() async {}
}
