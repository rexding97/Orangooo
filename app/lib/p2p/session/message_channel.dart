import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:typed_data';

import '../p2p_contracts.dart';
import 'frames.dart';

sealed class ChannelEvent {
  const ChannelEvent();
}

class JsonMessage extends ChannelEvent {
  const JsonMessage(this.type, this.body);
  final String type;
  final Map<String, dynamic> body;
}

class BlobChunk extends ChannelEvent {
  const BlobChunk(this.msgId, this.bytes, this.last);
  final int msgId;
  final Uint8List bytes;
  final bool last;
}

/// 在一条直连上收发消息：分片、拼装、限制大小。
///
/// 用「取一条」的方式读，配对完成后可以直接把它交给同步会话接着用。
/// 收到不合约定的内容立即断开，之后每次读取都抛同一个错误。
class MessageChannel {
  MessageChannel(this.link) {
    _subscription = link.messages.listen(
      _onMessage,
      onError: (Object _) => _finish(null),
      onDone: () => _finish(null),
    );
  }

  /// 还没处理的内容上限：一张最大的图加一条最大的消息，再留一点余量。
  static const int maxQueuedBytes = maxBlobBytes + maxJsonBytes + 1024 * 1024;

  final PeerLink link;
  late final StreamSubscription<Uint8List> _subscription;
  final Queue<(ChannelEvent, int)> _queue = Queue();
  final JsonAssembler _json = JsonAssembler();
  Completer<void>? _waiter;
  int _queuedBytes = 0;
  int _nextId = 1;
  bool _ended = false;
  P2pException? _error;
  Future<void> _jsonTail = Future.value();

  bool get ended => _ended;

  void _onMessage(Uint8List message) {
    if (_ended) return;
    try {
      final frame = Frame.decode(message);
      if (frame.kind == FrameKind.blob) {
        _push(BlobChunk(frame.msgId, frame.payload, frame.last), message.length);
        return;
      }
      final whole = _json.add(frame);
      if (whole == null) return;
      final body = jsonDecode(utf8.decode(whole));
      if (body is! Map<String, dynamic> || body['type'] is! String) {
        throw const FormatException('消息不是对象');
      }
      _push(JsonMessage(body['type'] as String, body), whole.length);
    } on P2pException catch (e) {
      _finish(e);
    } on FormatException {
      _finish(const P2pException(P2pErrorCode.protoMismatch, 'malformed'));
    }
  }

  void _push(ChannelEvent event, int size) {
    _queuedBytes += size;
    if (_queuedBytes > maxQueuedBytes) {
      _finish(const P2pException(P2pErrorCode.tooLarge, 'queue'));
      return;
    }
    _queue.add((event, size));
    _wake();
  }

  void _wake() {
    final waiter = _waiter;
    _waiter = null;
    waiter?.complete();
  }

  void _finish(P2pException? error) {
    if (_ended) return;
    _ended = true;
    _error = error;
    if (error != null) {
      // 出错以后，之前排队的内容也不再可信。
      _queue.clear();
      unawaited(link.close(error.code.wire));
    }
    unawaited(_subscription.cancel());
    _wake();
  }

  /// 下一条；连接结束返回 null，协议错误抛 [P2pException]，超时抛 [TimeoutException]。
  Future<ChannelEvent?> next({Duration? timeout}) async {
    while (_queue.isEmpty) {
      if (_error case final error?) throw error;
      if (_ended) return null;
      final waiter = _waiter ??= Completer<void>();
      timeout == null ? await waiter.future : await waiter.future.timeout(timeout);
    }
    final (event, size) = _queue.removeFirst();
    _queuedBytes -= size;
    return event;
  }

  /// 等到有内容或连接结束，但不取走；结束返回 null。
  Future<ChannelEvent?> peek() async {
    while (_queue.isEmpty) {
      if (_error case final error?) throw error;
      if (_ended) return null;
      await (_waiter ??= Completer<void>()).future;
    }
    return _queue.first.$1;
  }

  /// 下一条 JSON；类型不在 [expected] 里就报错。对方说 bye 时抛出它给的原因。
  Future<Map<String, dynamic>> expect(Set<String> expected, {required Duration timeout}) async {
    final ChannelEvent? event;
    try {
      event = await next(timeout: timeout);
    } on TimeoutException {
      throw const P2pException(P2pErrorCode.directUnavailable, 'timeout');
    }
    switch (event) {
      case null:
        throw const P2pException(P2pErrorCode.directUnavailable, 'link_closed');
      case JsonMessage(:final type, :final body) when expected.contains(type):
        return body;
      case JsonMessage(type: 'bye', :final body):
        throw P2pException(
          P2pErrorCode.fromWire(body['code'] is String ? body['code'] as String : null) ??
              P2pErrorCode.directUnavailable,
          'remote_bye',
        );
      default:
        throw const P2pException(P2pErrorCode.protoMismatch, 'unexpected_message');
    }
  }

  int allocateId() => _nextId++;

  /// 发一条 JSON。JSON 之间排队，图片分片可以插在中间。
  Future<void> sendJson(Map<String, dynamic> body) {
    final bytes = utf8.encode(jsonEncode(body));
    if (bytes.length > maxJsonBytes) {
      return Future.error(const P2pException(P2pErrorCode.tooLarge, 'send_json'));
    }
    final result = _jsonTail.then((_) async {
      final id = allocateId();
      var offset = 0;
      do {
        final end = (offset + maxFramePayload).clamp(0, bytes.length);
        await link.send(Frame(
          kind: FrameKind.json,
          last: end == bytes.length,
          msgId: id,
          payload: Uint8List.sublistView(bytes, offset, end),
        ).encode());
        offset = end;
      } while (offset < bytes.length);
    });
    _jsonTail = result.then<void>((_) {}, onError: (_) {});
    return result;
  }

  Future<void> sendChunk(int msgId, Uint8List bytes, {required bool last}) => link.send(
        Frame(kind: FrameKind.blob, last: last, msgId: msgId, payload: bytes).encode(),
      );

  /// 说明原因后断开；对方收不到也无妨。
  Future<void> bye(String code) async {
    try {
      if (!_ended) await sendJson({'type': 'bye', 'code': code}).timeout(const Duration(seconds: 2));
    } catch (_) {
      // 连接可能已经断了。
    }
    await close(code);
  }

  Future<void> close([String? reason]) async {
    _finish(null);
    await link.close(reason);
  }
}
