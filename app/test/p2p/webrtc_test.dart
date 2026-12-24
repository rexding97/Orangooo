import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:chengtuan_ledger/p2p/identity/device_identity.dart';
import 'package:chengtuan_ledger/p2p/net/path_check.dart';
import 'package:chengtuan_ledger/p2p/net/peer_connector.dart';
import 'package:chengtuan_ledger/p2p/net/sdp_guard.dart';
import 'package:chengtuan_ledger/p2p/net/signal_channels.dart';
import 'package:chengtuan_ledger/p2p/net/webrtc_transport.dart';
import 'package:chengtuan_ledger/p2p/p2p_contracts.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';

import 'p2p_test_helpers.dart';

String fingerprint(int n) =>
    List.filled(32, n.toRadixString(16).padLeft(2, '0').toUpperCase()).join(':');

String sdp({int fp = 1, List<String> lines = const [], String media = 'application'}) => [
      'v=0',
      'o=- 1 2 IN IP4 127.0.0.1',
      's=-',
      't=0 0',
      'm=$media 9 UDP/DTLS/SCTP webrtc-datachannel',
      'a=fingerprint:sha-256 ${fingerprint(fp)}',
      'a=candidate:1 1 udp 2122260223 192.168.1.5 50000 typ host generation 0',
      ...lines,
      '',
    ].join('\r\n');

List<StatsReport> stats({
  String local = 'host',
  String remote = 'host',
  Map<String, dynamic> localExtra = const {},
  bool transport = true,
}) =>
    [
      if (transport) StatsReport('T', 'transport', 0, {'selectedCandidatePairId': 'P'}),
      StatsReport('P', 'candidate-pair', 0, {
        'localCandidateId': 'L',
        'remoteCandidateId': 'R',
        'nominated': true,
        'state': 'succeeded',
      }),
      StatsReport('L', 'local-candidate', 0, {'candidateType': local, ...localExtra}),
      StatsReport('R', 'remote-candidate', 0, {'candidateType': remote}),
    ];

/// 一对假连接：SDP 换到了就算连上，不碰原生代码。
class FakeRtc {
  final List<FakeConnection> all = [];
  final Map<String, FakeConnection> _bySdp = {};
  final List<Map<String, dynamic>> configurations = [];
  bool neverOpen = false, gatherForever = false;
  List<StatsReport> Function() report = stats;
  String Function(int n) makeSdp = (n) => sdp(fp: n);
  Object? failWith;

  Future<RTCPeerConnection> create(Map<String, dynamic> configuration) async {
    if (failWith case final e?) throw e;
    configurations.add(configuration);
    final c = FakeConnection(this, all.length + 1);
    all.add(c);
    return c;
  }
}

class FakeConnection extends Fake implements RTCPeerConnection {
  FakeConnection(this.net, this.number);
  final FakeRtc net;
  final int number;
  FakeConnection? other;
  FakeChannel? channel;
  RTCSessionDescription? _local;
  bool closed = false, disposed = false;

  @override
  void Function(RTCIceCandidate candidate)? onIceCandidate;
  @override
  void Function(RTCIceGatheringState state)? onIceGatheringState;
  @override
  void Function(RTCPeerConnectionState state)? onConnectionState;
  @override
  void Function(RTCDataChannel channel)? onDataChannel;
  @override
  dynamic Function(RTCIceCandidatePair pair)? onSelectedCandidatePairChanged;

  @override
  Future<RTCDataChannel> createDataChannel(String label, RTCDataChannelInit init) async =>
      channel = FakeChannel(label);
  @override
  Future<RTCSessionDescription> createOffer([Map<String, dynamic>? constraints]) async =>
      RTCSessionDescription(net.makeSdp(number), 'offer');
  @override
  Future<RTCSessionDescription> createAnswer([Map<String, dynamic>? constraints]) async =>
      RTCSessionDescription(net.makeSdp(number), 'answer');
  @override
  Future<void> setLocalDescription(RTCSessionDescription description) async {
    _local = description;
    net._bySdp[description.sdp!] = this;
    if (net.gatherForever) {
      scheduleMicrotask(() => onIceCandidate?.call(RTCIceCandidate(
          'candidate:2 1 udp 1 203.0.113.9 6000 typ srflx raddr 0.0.0.0 rport 0', '0', 0)));
    } else {
      scheduleMicrotask(() =>
          onIceGatheringState?.call(RTCIceGatheringState.RTCIceGatheringStateComplete));
    }
    if (description.type == 'answer') _open();
  }

  @override
  Future<RTCSessionDescription?> getLocalDescription() async => _local;
  @override
  Future<void> setRemoteDescription(RTCSessionDescription description) async {
    other = net._bySdp[description.sdp!];
    other?.other = this;
  }

  void _open() {
    if (net.neverOpen) return;
    Timer.run(() {
      final theirs = other!.channel!, mine = channel = FakeChannel(theirs.label);
      mine.other = theirs;
      theirs.other = mine;
      onDataChannel?.call(mine);
      mine.open();
      theirs.open();
    });
  }

  @override
  Future<List<StatsReport>> getStats([MediaStreamTrack? track]) async => net.report();
  @override
  Future<void> close() async {
    closed = true;
    channel?.shut();
    channel?.other?.shut();
  }

  @override
  Future<void> dispose() async => disposed = true;
}

class FakeChannel extends Fake implements RTCDataChannel {
  FakeChannel(this.label);
  @override
  final String label;
  FakeChannel? other;
  @override
  RTCDataChannelState? state = RTCDataChannelState.RTCDataChannelConnecting;
  @override
  void Function(RTCDataChannelState state)? onDataChannelState;
  @override
  void Function(RTCDataChannelMessage data)? onMessage;

  int buffered = 0, sends = 0;
  bool holdBuffer = false;

  void open() {
    state = RTCDataChannelState.RTCDataChannelOpen;
    onDataChannelState?.call(state!);
  }

  void shut() {
    if (state == RTCDataChannelState.RTCDataChannelClosed) return;
    state = RTCDataChannelState.RTCDataChannelClosed;
    onDataChannelState?.call(state!);
  }

  @override
  Future<void> send(RTCDataChannelMessage message) async {
    if (state != RTCDataChannelState.RTCDataChannelOpen) throw StateError('closed');
    sends++;
    if (holdBuffer) buffered += message.binary.length;
    scheduleMicrotask(() => other?.onMessage?.call(message));
  }

  @override
  Future<int> getBufferedAmount() async => buffered;
  @override
  Future<void> close() async => shut();
}

/// 两台设备之间的信使；[tamper] 可以改内容或吞掉。
class Wire implements SignalChannel {
  final _in = StreamController<SignalEnvelope>.broadcast();
  late Wire other;
  final List<SignalEnvelope> sent = [];
  SignalEnvelope? Function(SignalEnvelope e) tamper = (e) => e;

  static (Wire, Wire) pair() {
    final a = Wire(), b = Wire();
    a.other = b;
    b.other = a;
    return (a, b);
  }

  void deliver(SignalEnvelope e) => _in.add(e);
  @override
  Stream<SignalEnvelope> get incoming => _in.stream;
  @override
  Stream<PresenceChange> get presence => const Stream.empty();
  @override
  Future<void> send(SignalEnvelope envelope) async {
    sent.add(envelope);
    if (tamper(envelope) case final e?) other.deliver(e);
  }

  @override
  Future<void> watch(Set<String> deviceIds) async {}
}

SignalEnvelope edit(SignalEnvelope e, {String? sdp, String? from, String? sig}) => SignalEnvelope(
      from: from ?? e.from,
      to: e.to,
      sid: e.sid,
      ts: e.ts,
      type: e.type,
      sig: sig ?? e.sig,
      sdp: sdp ?? e.sdp,
      publicKey: e.publicKey,
    );

class Net {
  final rtc = FakeRtc();
  late DeviceIdentity a, b;
  late WebRtcTransport ta, tb;
  late Wire wa, wb;
  final Map<String, KnownPeer> bKnows = {};
  final List<PeerLink> arrived = [];
  List<String> stun = ['stun:example.com:3478'];

  static const timings = TransportTimings(
    gather: Duration(milliseconds: 30),
    accept: Duration(milliseconds: 1500),
    pathRetries: 2,
    pathRetryDelay: Duration(milliseconds: 5),
    disconnectGrace: Duration(milliseconds: 400),
  );

  static Future<Net> create() async {
    final n = Net();
    n.a = await identity(1);
    n.b = await identity(2);
    final (wa, wb) = Wire.pair();
    n
      ..wa = wa
      ..wb = wb;
    n.bKnows[n.a.deviceId] = (publicKey: n.a.publicKey, allowed: true);
    n.ta = WebRtcTransport(
        identity: n.a,
        lookup: (_) => null,
        stunServers: () => n.stun,
        factory: n.rtc.create,
        timings: timings);
    n.tb = WebRtcTransport(
        identity: n.b,
        lookup: (id) => n.bKnows[id],
        stunServers: () => n.stun,
        factory: n.rtc.create,
        timings: timings)
      ..attach(n.wb)
      ..incoming.listen(n.arrived.add);
    addTearDown(() async {
      await n.ta.close();
      await n.tb.close();
    });
    return n;
  }

  Future<PeerLink> connect({int ms = 3000}) => ta.connect(
        PeerDevice(deviceId: b.deviceId, publicKey: b.publicKey, name: 'b', memberUuid: 'm'),
        via: wa,
        timeout: Duration(milliseconds: ms),
      );

  /// 没有交出去的连接都要释放掉。
  Future<void> expectAllReleased() async {
    await until(() => rtc.all.every((c) => c.closed && c.disposed), '所有连接释放');
  }
}

void main() {
  group('SDP 检查', () {
    test('直连地址放行并给出指纹', () {
      expect(
          checkSdp(sdp(lines: [
            'a=candidate:2 1 udp 1 1.2.3.4 5 typ srflx raddr 0.0.0.0 rport 0',
            'a=candidate:3 1 udp 1 1.2.3.4 5 typ prflx',
          ])),
          fingerprint(1));
    });

    final bad = <String, String>{
      '中转地址': sdp(lines: ['a=candidate:4 1 udp 1 9.9.9.9 5 typ relay raddr 1.1.1.1 rport 2']),
      '大写的中转地址': sdp(lines: ['a=candidate:4 1 UDP 1 9.9.9.9 5 TYP RELAY']),
      '多个空格': sdp(lines: ['a=candidate:4 1 udp 1 9.9.9.9 5 typ   relay']),
      '用制表符隔开': sdp(lines: ['a=candidate:4 1 udp 1 9.9.9.9 5 typ\trelay']),
      '写两个类型': sdp(lines: ['a=candidate:4 1 udp 1 9.9.9.9 5 typ host typ relay']),
      '换个属性名': sdp(lines: ['a=x:1 typ relay']),
      '行首有空格': sdp(lines: ['  a=candidate:4 1 udp 1 9.9.9.9 5 typ relay']),
      '只用回车换行': '${sdp().replaceAll('\r\n', '\r')}a=candidate:4 1 udp 1 9.9.9.9 5 typ relay',
      '不认识的类型': sdp(lines: ['a=candidate:4 1 udp 1 9.9.9.9 5 typ magic']),
      '没写类型': sdp(lines: ['a=candidate:4 1 udp 1 9.9.9.9 5']),
      '音频': sdp(media: 'audio'),
      '多一段媒体': sdp(lines: ['m=video 9 UDP/TLS/RTP/SAVPF 96']),
      '没有指纹': sdp().replaceAll(RegExp('a=fingerprint.*\r\n'), ''),
      '两个不同指纹': sdp(lines: ['a=fingerprint:sha-256 ${fingerprint(9)}']),
      '弱摘要': sdp().replaceAll('sha-256', 'sha-1'),
      '指纹太短': sdp().replaceAll(fingerprint(1), 'AA:BB'),
      '空的': '',
    };
    for (final MapEntry(key: name, value: text) in bad.entries) {
      test('拒绝：$name',
          () => expect(() => checkSdp(text), throwsP2p(P2pErrorCode.directUnavailable)));
    }
    test('过长', () => expect(() => checkSdp('x' * 7001), throwsP2p(P2pErrorCode.tooLarge)));
  });

  test('实际路径：任一端是中转、信息不全、查不到都不算直连', () {
    expect(resolvePath(stats()), PathKind.host);
    expect(resolvePath(stats(remote: 'srflx')), PathKind.srflx);
    expect(resolvePath(stats(local: 'prflx', remote: 'srflx')), PathKind.prflx);
    expect(resolvePath(stats(transport: false)), PathKind.host);
    expect(resolvePath(stats(local: 'relay')), isNull);
    expect(resolvePath(stats(remote: 'relay')), isNull);
    expect(resolvePath(stats(remote: 'relay', transport: false)), isNull);
    expect(resolvePath(stats(local: 'prflx', localExtra: {'relayProtocol': 'udp'})), isNull);
    expect(resolvePath(stats(local: '未知')), isNull);
    expect(resolvePath(const []), isNull);
    expect(resolvePath(stats().where((r) => r.id != 'R').toList()), isNull);
    expect(resolvePath(stats().where((r) => r.id != 'P').toList()), isNull);
  });

  group('建立连接', () {
    test('连上后两边身份、指纹、收发都对；只配置 STUN', () async {
      final n = await Net.create();
      final link = await n.connect();
      await until(() => n.arrived.isNotEmpty);
      final back = n.arrived.single;
      expect((link.remoteDeviceId, back.remoteDeviceId), (n.b.deviceId, n.a.deviceId));
      expect(link.path, PathKind.host);
      expect(link.fingerprints, (local: fingerprint(1), remote: fingerprint(2)));
      expect(back.fingerprints, (local: fingerprint(2), remote: fingerprint(1)));
      final got = <int>[];
      back.messages.listen((m) => got.add(m.first), onDone: () => got.add(-1));
      await Future.wait([for (var i = 0; i < 5; i++) link.send(Uint8List.fromList([i]))]);
      await link.close();
      await until(() => got.contains(-1));
      expect(got, [0, 1, 2, 3, 4, -1]);
      expect(n.rtc.configurations.map((c) => c['iceServers']), everyElement([
        {'urls': 'stun:example.com:3478'},
      ]));
      await link.close();
      await n.expectAllReleased();
      await expectLater(link.send(Uint8List(1)), throwsP2p(P2pErrorCode.directUnavailable));
    });

    test('配置里混进中转地址：直接报错，不创建连接', () async {
      for (final url in ['turn:x:1', 'turns:x', 'TURN:x', 'stun:x?transport=tcp', 'stun:u@x']) {
        final n = await Net.create();
        n.stun = [url];
        await expectLater(n.connect(), throwsArgumentError);
        expect(n.rtc.all, isEmpty);
      }
    });

    test('连上后发现是中转，或查不到路径：不交出连接并释放', () async {
      for (final report in [() => stats(local: 'relay'), () => <StatsReport>[]]) {
        final n = await Net.create();
        n.rtc.report = report;
        await expectLater(n.connect(), throwsP2p(P2pErrorCode.directUnavailable));
        await n.expectAllReleased();
        expect(n.arrived, isEmpty);
      }
    });

    test('用着用着换成了中转：立即断开', () async {
      final n = await Net.create();
      final link = await n.connect();
      final ended = link.messages.drain<void>();
      n.rtc.report = () => stats(remote: 'relay');
      n.rtc.all.first.onSelectedCandidatePairChanged!(RTCIceCandidatePair(
          RTCIceCandidate('', '', 0), RTCIceCandidate('', '', 0)));
      await ended.timeout(const Duration(seconds: 1));

      final m = await Net.create();
      final again = await m.connect();
      m.rtc.report = () => const [];
      m.ta.recheckAll();
      await again.messages.drain<void>().timeout(const Duration(seconds: 1));
    });

    test('自己或对方的 SDP 含中转地址：都不接受', () async {
      final relay = sdp(lines: ['a=candidate:4 1 udp 1 9.9.9.9 5 typ relay']);
      final own = await Net.create();
      own.rtc.makeSdp = (_) => relay;
      await expectLater(own.connect(), throwsP2p(P2pErrorCode.directUnavailable));
      expect(own.wa.sent, isEmpty, reason: '不能把中转地址发出去');

      // 对方签名没问题，但内容带中转地址。
      final offerer = await Net.create();
      offerer.wa.deliver(await signEnvelope(offerer.b,
          to: offerer.a.deviceId, sid: 'x', ts: 1, type: 'answer', sdp: relay));
      offerer.wb.deliver(await signEnvelope(offerer.a,
          to: offerer.b.deviceId, sid: 'y', ts: 1, type: 'offer', sdp: relay));
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(offerer.rtc.all, isEmpty);
      expect(offerer.wb.sent, isEmpty);

      final answerer = await Net.create();
      await answerer.tb.detach(answerer.wb);
      answerer.wb.incoming.listen((e) async => answerer.wb.send(await signEnvelope(answerer.b,
          to: e.from, sid: e.sid, ts: 1, type: 'answer', sdp: relay)));
      await expectLater(answerer.connect(), throwsP2p(P2pErrorCode.directUnavailable));
      await answerer.expectAllReleased();
    });

    test('伪造的应答不理会；只收到伪造的就说明身份无法确认', () async {
      final n = await Net.create();
      n.wb.tamper = (e) {
        n.wa.deliver(edit(e, sdp: sdp(fp: 9)));
        return e;
      };
      final link = await n.connect();
      expect(link.fingerprints.remote, fingerprint(2));

      final m = await Net.create();
      m.wb.tamper = (e) => edit(e, sdp: sdp(fp: 9));
      await expectLater(m.connect(ms: 300), throwsP2p(P2pErrorCode.badSignature));
      await m.expectAllReleased();
    });

    test('陌生人、签名不对、重放、发错人的请求：不建连接也不回应', () async {
      final n = await Net.create();
      final evil = await identity(9);
      Future<SignalEnvelope> offer(DeviceIdentity from, String to, String sid) =>
          signEnvelope(from, to: to, sid: sid, ts: 1, type: 'offer', sdp: sdp());
      final good = await offer(n.a, n.b.deviceId, 'g');
      n.wb
        ..deliver(await offer(evil, n.b.deviceId, '1'))
        ..deliver(edit(await offer(evil, n.b.deviceId, '2'), from: n.a.deviceId))
        ..deliver(edit(good, sdp: sdp(fp: 5)))
        ..deliver(await offer(n.a, evil.deviceId, '3'));
      await Future<void>.delayed(const Duration(milliseconds: 40));
      expect(n.rtc.all, isEmpty);
      expect(n.wb.sent, isEmpty);
      n.rtc.neverOpen = true;
      n.wb
        ..deliver(good)
        ..deliver(good);
      await Future<void>.delayed(const Duration(milliseconds: 40));
      expect(n.rtc.all, hasLength(1), reason: '同一条请求只处理一次');
    });

    test('已移除的设备：明确拒绝，它那边显示不在名单', () async {
      final n = await Net.create();
      n.bKnows[n.a.deviceId] = (publicKey: n.a.publicKey, allowed: false);
      await expectLater(n.connect(), throwsP2p(P2pErrorCode.notMember));
      expect(n.rtc.all, hasLength(1), reason: 'B 没有建连接');
      await n.expectAllReleased();
    });

    test('对方不应答、通道打不开、插件报错：到时间放弃并释放', () async {
      final silent = await Net.create();
      silent.wa.tamper = (_) => null;
      await expectLater(silent.connect(ms: 100), throwsP2p(P2pErrorCode.directUnavailable));
      await silent.expectAllReleased();

      final stuck = await Net.create();
      stuck.rtc.neverOpen = true;
      await expectLater(stuck.connect(ms: 100), throwsP2p(P2pErrorCode.directUnavailable));
      await stuck.expectAllReleased();

      final broken = await Net.create();
      broken.rtc.failWith = 'Unable to RTCPeerConnection::x 1.2.3.4';
      await expectLater(
          broken.connect(),
          throwsA(isA<P2pException>()
              .having((e) => '$e ${e.debug}', '不带插件的原文', isNot(contains('1.2.3.4')))));
    });

    test('地址收集一直不结束：到时用已有的', () async {
      final n = await Net.create();
      n.rtc.gatherForever = true;
      expect(await n.connect(), isA<PeerLink>());
    });

    test('问到公网地址就开始连，不等其余网卡超时', () async {
      final n = await Net.create();
      n.rtc.gatherForever = true;
      final quick = WebRtcTransport(
        identity: n.a,
        lookup: (_) => null,
        stunServers: () => n.stun,
        factory: n.rtc.create,
        timings: const TransportTimings(
            gather: Duration(hours: 1), gatherTail: Duration(milliseconds: 5), pathRetries: 2),
      );
      addTearDown(quick.close);
      final link = await quick.connect(
        PeerDevice(deviceId: n.b.deviceId, publicKey: n.b.publicKey, name: '', memberUuid: ''),
        via: n.wa,
        timeout: const Duration(seconds: 3),
      );
      expect(link.remoteDeviceId, n.b.deviceId);
    });

    test('短暂断开能恢复；恢复不了才关', () async {
      final n = await Net.create();
      final link = await n.connect();
      var ended = false;
      link.messages.listen((_) {}, onDone: () => ended = true);
      final c = n.rtc.all.first;
      c.onConnectionState!(RTCPeerConnectionState.RTCPeerConnectionStateDisconnected);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      c.onConnectionState!(RTCPeerConnectionState.RTCPeerConnectionStateConnected);
      await Future<void>.delayed(const Duration(milliseconds: 500));
      expect(ended, isFalse);
      c.onConnectionState!(RTCPeerConnectionState.RTCPeerConnectionStateDisconnected);
      await until(() => ended);
    });

    test('发送缓冲过高时等待，降下来再继续', () async {
      final n = await Net.create();
      final link = await n.connect();
      final channel = n.rtc.all.first.channel!..holdBuffer = true;
      final sending = Future.wait([for (var i = 0; i < 200; i++) link.send(Uint8List(16384))]);
      await Future<void>.delayed(const Duration(milliseconds: 80));
      final paused = channel.sends;
      expect(paused, lessThan(80));
      await Future<void>.delayed(const Duration(milliseconds: 60));
      expect(channel.sends, paused);
      channel
        ..holdBuffer = false
        ..buffered = 0;
      await sending;
      expect(channel.sends, 200);
      expect(() => link.send(Uint8List(16385)), throwsArgumentError);
    });

    test('对方发来超大或文本消息：断开', () async {
      for (final message in [
        RTCDataChannelMessage.fromBinary(Uint8List(16385)),
        RTCDataChannelMessage('文本'),
      ]) {
        final n = await Net.create();
        final link = await n.connect();
        n.rtc.all.first.channel!.onMessage!(message);
        expect(await link.messages.isEmpty.timeout(const Duration(seconds: 1)), isTrue);
      }
    });

    test('配对敲门：凭自带的公钥验签；冒名和重放不接受', () async {
      final n = await Net.create();
      n.bKnows.clear();
      final joined = Completer<PeerLink>();
      final knocker = _Knocker(n.wa, (token, e) async {
        expect(e.publicKey, n.a.publicKey);
        final knock = KnockEvent(tokenHash: 'h', envelope: e);
        joined.complete(n.tb.acceptKnock(knock, n.wb));
        await expectLater(n.tb.acceptKnock(knock, n.wb), throwsP2p(P2pErrorCode.badSignature));
        await expectLater(
            n.tb.acceptKnock(
                KnockEvent(tokenHash: 'h', envelope: edit(e, sdp: sdp(fp: 7))), n.wb),
            throwsP2p(P2pErrorCode.badSignature));
      });
      final link = await n.ta.connect(
        PeerDevice(deviceId: n.b.deviceId, publicKey: n.b.publicKey, name: '', memberUuid: ''),
        via: KnockSignalChannel(knocker, Uint8List(32)),
        timeout: const Duration(seconds: 1),
      );
      expect((await joined.future).fingerprints.local, link.fingerprints.remote);
      expect(n.arrived, isEmpty, reason: '配对的连接不走平常入口');
    });

    test('有新改动的提示：只认名单内设备', () async {
      final n = await Net.create();
      final hints = <String>[];
      n.tb.updateHints.listen(hints.add);
      await n.ta.notifyUpdates(n.b.deviceId, n.wa);
      final evil = await identity(9);
      n.wb.deliver(await signEnvelope(evil,
          to: n.b.deviceId, sid: 'e', ts: 1, type: 'has_updates'));
      await until(() => hints.isNotEmpty);
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(hints, [n.a.deviceId]);
    });

    test('关闭后不再接受和发起', () async {
      final n = await Net.create();
      final link = await n.connect();
      await n.ta.close();
      expect(await link.messages.isEmpty, isTrue);
      await expectLater(n.connect(), throwsP2p(P2pErrorCode.directUnavailable));
    });
  });

  test('先局域网再发现服务，结果记进诊断', () async {
    final (lan, server) = Wire.pair();
    final outcomes = <SignalChannel, Object>{};
    final transport = _ScriptedTransport(outcomes);
    final attempts = <ConnectAttempt>[];
    final connector = PeerConnector(
      transport: transport,
      routes: () => [
        ConnectRoute(lan, isLan: true, timeout: const Duration(seconds: 1)),
        ConnectRoute(server, isLan: false, timeout: const Duration(seconds: 1)),
      ],
      onAttempt: attempts.add,
    );
    final a = await identity(1), b = await identity(2);
    final peer =
        PeerDevice(deviceId: b.deviceId, publicKey: b.publicKey, name: '平板', memberUuid: 'm');
    final link = MemoryLink.pair(a, b).$1;
    outcomes[lan] = const P2pException(P2pErrorCode.peerOffline);
    outcomes[server] = link;
    expect(await connector.connect(peer), link);
    expect(attempts.map((x) => (x.viaLan, x.error, x.path)), [(false, null, PathKind.host)]);

    outcomes[lan] = const P2pException(P2pErrorCode.directUnavailable);
    outcomes[server] = const P2pException(P2pErrorCode.peerOffline);
    await expectLater(connector.connect(peer), throwsP2p(P2pErrorCode.directUnavailable));
    outcomes[lan] = link;
    transport.calls = 0;
    expect(await connector.connect(peer), link);
    expect(transport.calls, 1);
  });

  test('代码里没有任何中转配置，也不碰服务器同步接口', () {
    final files = Directory('lib/p2p')
        .listSync(recursive: true)
        .whereType<File>()
        .where((f) => f.path.endsWith('.dart'));
    expect(files, isNotEmpty);
    for (final f in files) {
      final text = f.readAsStringSync();
      for (final banned in ['turn:', 'turns:', '/v1/sync', '/v1/blobs', "'credential'"]) {
        expect(text, isNot(contains(banned)), reason: f.path);
      }
    }
  });
}

class _Knocker implements PairingSignal {
  _Knocker(this._wire, this._onKnock);
  final Wire _wire;
  final Future<void> Function(Uint8List token, SignalEnvelope e) _onKnock;

  @override
  Future<void> knock(Uint8List token, SignalEnvelope envelope) => _onKnock(token, envelope);
  @override
  Stream<KnockEvent> get knocks => const Stream.empty();
  @override
  Stream<SignalEnvelope> get incoming => _wire.incoming;
  @override
  Stream<PresenceChange> get presence => const Stream.empty();
  @override
  Future<void> send(SignalEnvelope envelope) => _wire.send(envelope);
  @override
  Future<void> watch(Set<String> deviceIds) async {}
  @override
  Future<void> openInvite(Uint8List token, Duration ttl) async {}
  @override
  Future<void> closeInvite(Uint8List token) async {}
}

class _ScriptedTransport implements PeerTransport {
  _ScriptedTransport(this._outcomes);
  final Map<SignalChannel, Object> _outcomes;
  int calls = 0;

  @override
  Stream<PeerLink> get incoming => const Stream.empty();
  @override
  Future<PeerLink> connect(PeerDevice peer,
      {required SignalChannel via, Duration timeout = Duration.zero}) async {
    calls++;
    final outcome = _outcomes[via]!;
    return outcome is PeerLink ? outcome : throw outcome;
  }
}
