import 'package:flutter/foundation.dart';

import '../identity/device_identity.dart';
import '../identity/p2p_codec.dart';
import '../p2p_contracts.dart';

/// 转发一条连接信息的上限；发现服务按整条 8 KiB 限制，留出外层字段的余量。
const int maxSignalBodyBytes = 7600;

/// 收的上限略大：发现服务转发时会加上来源等字段。
const int maxSignalFrameBytes = 16 * 1024;

/// 有人拿着口令敲门。口令是否有效由邀请方再核对一次。
@immutable
class KnockEvent {
  const KnockEvent({required this.tokenHash, required this.envelope});
  final String tokenHash;
  final SignalEnvelope envelope;
}

/// 能用于配对的通道：多了开邀请和敲门。
abstract interface class PairingSignal implements SignalChannel {
  Stream<KnockEvent> get knocks;
  Future<void> openInvite(Uint8List token, Duration ttl);
  Future<void> closeInvite(Uint8List token);
  Future<void> knock(Uint8List token, SignalEnvelope envelope);
}

/// 加入方用：把发出的 offer 改成「敲门」，其余原样。
/// 传输层因此不必关心这次是配对还是平常的连接。
class KnockSignalChannel implements SignalChannel {
  KnockSignalChannel(this._inner, this._token);

  final PairingSignal _inner;
  final Uint8List _token;

  @override
  Stream<SignalEnvelope> get incoming => _inner.incoming;
  @override
  Stream<PresenceChange> get presence => _inner.presence;
  @override
  Future<void> send(SignalEnvelope envelope) =>
      envelope.type == 'offer' ? _inner.knock(_token, envelope) : _inner.send(envelope);
  @override
  Future<void> watch(Set<String> deviceIds) => _inner.watch(deviceIds);
}

const Set<String> _signalTypes = {'offer', 'answer', 'reject', 'has_updates'};

Map<String, dynamic> _unsigned({
  required String from,
  required String to,
  required String sid,
  required int ts,
  required String type,
  String? sdp,
  Uint8List? publicKey,
}) =>
    {
      'v': 1,
      'from': from,
      'to': to,
      'sid': sid,
      'ts': ts,
      'type': type,
      'sdp': ?sdp,
      if (publicKey != null) 'pubkey': b64Encode(publicKey),
    };

Map<String, dynamic> envelopeToJson(SignalEnvelope e) => {
      ..._unsigned(
        from: e.from,
        to: e.to,
        sid: e.sid,
        ts: e.ts,
        type: e.type,
        sdp: e.sdp,
        publicKey: e.publicKey,
      ),
      'sig': e.sig,
    };

/// 只检查格式，不验签。不对抛 [FormatException]。
SignalEnvelope envelopeFromJson(Object? json) {
  if (json is! Map || json['v'] != 1) throw const FormatException('连接信息格式不正确');
  final type = readText(json, 'type', max: 20);
  if (!isHashText(json['from']) || !isHashText(json['to']) || !_signalTypes.contains(type)) {
    throw const FormatException('连接信息格式不正确');
  }
  final needsSdp = type == 'offer' || type == 'answer';
  if (needsSdp != json.containsKey('sdp')) throw const FormatException('连接信息格式不正确');
  final sid = readText(json, 'sid', max: 64);
  final publicKey =
      json.containsKey('pubkey') ? b64Decode(readText(json, 'pubkey'), length: 32) : null;
  if (publicKey != null && deviceIdOf(publicKey) != json['from']) {
    throw const FormatException('公钥与设备编号不符');
  }
  return SignalEnvelope(
    from: json['from'] as String,
    to: json['to'] as String,
    sid: sid,
    ts: readInt(json, 'ts'),
    type: type,
    sig: readText(json, 'sig', max: 100),
    sdp: needsSdp ? readText(json, 'sdp', max: maxSignalFrameBytes) : null,
    publicKey: publicKey,
  );
}

Future<SignalEnvelope> signEnvelope(
  DeviceIdentity me, {
  required String to,
  required String sid,
  required int ts,
  required String type,
  String? sdp,
  bool withPublicKey = false,
}) async {
  final publicKey = withPublicKey ? me.publicKey : null;
  final signed = await me.sign(
    SignPurpose.signal,
    _unsigned(
      from: me.deviceId,
      to: to,
      sid: sid,
      ts: ts,
      type: type,
      sdp: sdp,
      publicKey: publicKey,
    ),
  );
  return SignalEnvelope(
    from: me.deviceId,
    to: to,
    sid: sid,
    ts: ts,
    type: type,
    sig: signed['sig'] as String,
    sdp: sdp,
    publicKey: publicKey,
  );
}

Future<bool> verifyEnvelope(SignalEnvelope envelope, List<int> publicKey) async =>
    deviceIdOf(publicKey) == envelope.from &&
    await verifySigned(SignPurpose.signal, envelopeToJson(envelope), publicKey: publicKey);
