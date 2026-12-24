import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_webrtc/flutter_webrtc.dart';

import '../p2p_contracts.dart';

/// 发送缓冲超过上限就等，降到一半以下再继续。
const int sendBufferHigh = 1024 * 1024;
const int sendBufferLow = 512 * 1024;

/// 一条已确认是直连的数据通道。只由传输层在验签、查过路径之后创建。
class WebRtcPeerLink implements PeerLink {
  WebRtcPeerLink({
    required this.remoteDeviceId,
    required this.remotePublicKey,
    required this.fingerprints,
    required this._path,
    required this._connection,
    required this._channel,
    required this._inbox,
    this.onClosed,
  });

  final RTCPeerConnection _connection;
  final RTCDataChannel _channel;
  final StreamController<Uint8List> _inbox;
  final void Function()? onClosed;

  PathKind _path;
  bool _closed = false;
  final Completer<void> _closing = Completer();

  /// 本机估算的待发字节数：插件只在变少时通知，发出去的要自己加。
  int _buffered = 0;
  int _sinceCheck = 0;
  Future<void> _tail = Future.value();

  @override
  final String remoteDeviceId;
  @override
  final Uint8List remotePublicKey;
  @override
  final ({String local, String remote}) fingerprints;
  @override
  PathKind get path => _path;
  @override
  Stream<Uint8List> get messages => _inbox.stream;

  bool get isClosed => _closed;

  /// 网络变化后路径可能换过，由传输层重新确认后更新。
  set path(PathKind value) => _path = value;

  /// 排队发送，保证先后顺序。
  @override
  Future<void> send(Uint8List message) {
    if (message.length > maxPeerMessageBytes) throw ArgumentError('单条消息过大');
    final result = _tail.then((_) => _sendNow(message));
    _tail = result.then<void>((_) {}, onError: (Object _) {});
    return result;
  }

  Future<void> _sendNow(Uint8List message) async {
    // 每发一段就向系统核对一次真实积压，免得估算越来越偏。
    if (_sinceCheck >= sendBufferLow ~/ 2) await _measure();
    if (_buffered > sendBufferHigh) {
      while (!_closed && _buffered > sendBufferLow) {
        await Future.any([Future<void>.delayed(const Duration(milliseconds: 20)), _closing.future]);
        await _measure();
      }
    }
    if (_closed) throw const P2pException(P2pErrorCode.directUnavailable, 'link_closed');
    try {
      await _channel.send(RTCDataChannelMessage.fromBinary(message));
    } catch (_) {
      unawaited(close('send_failed'));
      throw const P2pException(P2pErrorCode.directUnavailable, 'send_failed');
    }
    _buffered += message.length;
    _sinceCheck += message.length;
  }

  Future<void> _measure() async {
    if (_closed) return;
    try {
      _buffered = await _channel.getBufferedAmount();
      _sinceCheck = 0;
    } catch (_) {
      unawaited(close('channel_gone'));
    }
  }

  @override
  Future<void> close([String? reason]) async {
    if (_closed) return;
    _closed = true;
    _closing.complete();
    onClosed?.call();
    unawaited(_inbox.close());
    // 刚发出的最后一条（多半是说明原因的 bye）给一点时间送出去。
    try {
      for (var i = 0; i < 25 && await _channel.getBufferedAmount() > 0; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      await Future<void>.delayed(const Duration(milliseconds: 100));
    } catch (_) {}
    await disposeConnection(_connection);
  }
}

/// 关闭并释放连接；插件里可能已经没有它，出错不影响收尾。
Future<void> disposeConnection(RTCPeerConnection connection) async {
  try {
    await connection.close();
  } catch (_) {}
  try {
    await connection.dispose();
  } catch (_) {}
}
