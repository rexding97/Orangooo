import 'dart:typed_data';

import '../p2p_contracts.dart';

/// 消息头：kind(1) | flags(1) | msg_id(4，大端)。
const int frameHeaderBytes = 6;
const int maxFramePayload = maxPeerMessageBytes - frameHeaderBytes;
const int maxJsonBytes = 4 * 1024 * 1024;
const int maxBlobBytes = 30 * 1024 * 1024;

enum FrameKind { json, blob }

class Frame {
  const Frame({
    required this.kind,
    required this.last,
    required this.msgId,
    required this.payload,
  });

  final FrameKind kind;
  final bool last;
  final int msgId;
  final Uint8List payload;

  Uint8List encode() {
    if (payload.length > maxFramePayload) throw ArgumentError('分片过大');
    final out = Uint8List(frameHeaderBytes + payload.length);
    out[0] = kind.index;
    out[1] = last ? 1 : 0;
    ByteData.sublistView(out).setUint32(2, msgId);
    out.setRange(frameHeaderBytes, out.length, payload);
    return out;
  }

  /// 格式不对抛 [FormatException]。
  factory Frame.decode(Uint8List message) {
    if (message.length < frameHeaderBytes || message.length > maxPeerMessageBytes) {
      throw const FormatException('消息长度不正确');
    }
    // 除最后一片标记外的位都没有定义，出现就说明对方不守约定。
    if (message[0] >= FrameKind.values.length || message[1] > 1) {
      throw const FormatException('消息头不正确');
    }
    final last = message[1] == 1;
    if (!last && message.length == frameHeaderBytes) throw const FormatException('空的分片');
    return Frame(
      kind: FrameKind.values[message[0]],
      last: last,
      msgId: ByteData.sublistView(message).getUint32(2),
      payload: Uint8List.sublistView(message, frameHeaderBytes),
    );
  }
}

/// 把 JSON 分片拼回一条。编号必须递增、同一时刻只能有一条在拼：乱序和交错直接报错。
class JsonAssembler {
  final BytesBuilder _buffer = BytesBuilder(copy: false);
  int? _current;
  int _lastId = 0;

  /// 拼完返回完整内容，没拼完返回 null。
  Uint8List? add(Frame frame) {
    if (_current == null) {
      if (frame.msgId <= _lastId) throw const FormatException('消息编号没有递增');
      _current = _lastId = frame.msgId;
    } else if (_current != frame.msgId) {
      throw const FormatException('消息分片交错');
    }
    if (_buffer.length + frame.payload.length > maxJsonBytes) {
      throw const P2pException(P2pErrorCode.tooLarge, 'json');
    }
    _buffer.add(frame.payload);
    if (!frame.last) return null;
    _current = null;
    return _buffer.takeBytes();
  }
}
