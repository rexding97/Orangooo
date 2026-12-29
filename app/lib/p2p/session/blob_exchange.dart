import 'dart:async';
import 'dart:collection';
import 'dart:io';
import 'dart:typed_data';

import '../p2p_contracts.dart';
import 'blob_store.dart';
import 'frames.dart';
import 'message_channel.dart';

/// 同时发出的取图请求数：缩略图很小，一张一张等往返太慢。
const int _maxOutstanding = 4;
const int _maxServeQueue = 16;

/// 一次会话里的图片收发。双方都既是请求方也是提供方。
class BlobExchange {
  BlobExchange(this._channel, this._store,
      {required this.stallTimeout, this.onProgress, this.onServeDone});

  final MessageChannel _channel;
  final BlobStore _store;

  /// 这么久没有任何进展就放弃这一张。
  final Duration stallTimeout;
  final void Function(int done, int total)? onProgress;
  final void Function()? onServeDone;

  final Queue<BlobKey> _toServe = Queue();
  final Map<BlobKey, Map<String, dynamic>> _requests = {};
  Future<void>? _server;
  bool get serving => _server != null;
  final Map<BlobKey, _Download> _requested = {};
  _Download? _receiving;
  bool _closed = false;

  // ---- 提供方 ----

  void onGet(Map<String, dynamic> body) {
    final key = _readKey(body);
    readOffset(body);
    // 正常的对方不会排这么多，超过就是在滥用。
    if (_toServe.length >= _maxServeQueue) {
      throw const P2pException(P2pErrorCode.rateLimited, 'blob_get');
    }
    if (!_requests.containsKey(key)) _toServe.add(key);
    _requests[key] = body;
    _server ??= _serve().whenComplete(() {
      _server = null;
      // 从发完这一批开始算空闲，给对方留出校验和重试的时间。
      if (!_closed) onServeDone?.call();
    });
  }

  static int readOffset(Map<String, dynamic> body) {
    final offset = body['offset'];
    if (offset is! int || offset < 0 || offset > maxBlobBytes) throw _malformed;
    return offset;
  }

  static BlobKey _readKey(Map<String, dynamic> body) {
    final part = BlobPart.fromWire(body['part']);
    if (part == null || !isSha256Hex(body['sha256'])) throw _malformed;
    return BlobKey(body['sha256'] as String, part);
  }

  Future<void> _serve() async {
    while (_toServe.isNotEmpty && !_closed) {
      final key = _toServe.removeFirst();
      final request = _requests.remove(key)!;
      try {
        await _serveOne(key, request);
      } on P2pException {
        return; // 连接断了，会话自己会收尾。
      } on FileSystemException {
        // 已经说好了大小却读不出来，没有别的办法告诉对方，只能断开，下次续传。
        return _channel.close('blob_read');
      }
    }
  }

  Future<void> _serveOne(BlobKey key, Map<String, dynamic> request) async {
    final file = await _store.open(key);
    final reader = file == null ? null : await _openOrNull(file);
    final size = await reader?.length() ?? 0;
    if (file == null || reader == null || size == 0 || size > key.part.maxBytes) {
      await reader?.close();
      await _channel.sendJson({
        'type': 'blob_head',
        'msg_id': 0,
        'sha256': key.sha256,
        'part': key.part.name,
        'offset': 0,
        'size': -1,
      });
      return;
    }
    try {
      // 缩略图的编号是原图的 sha256，需要另给一个内容摘要才能校验和续传。
      final digest = key.part == BlobPart.thumb ? await digestOfFile(file) : key.sha256;
      final requested = readOffset(request);
      final offset = request['digest'] == digest && requested < size ? requested : 0;
      final id = _channel.allocateId();
      await _channel.sendJson({
        'type': 'blob_head',
        'msg_id': id,
        'sha256': key.sha256,
        'part': key.part.name,
        'offset': offset,
        'size': size,
        'digest': digest,
      });
      await reader.setPosition(offset);
      for (var at = offset; at < size && !_closed;) {
        final want = size - at < maxFramePayload ? size - at : maxFramePayload;
        final bytes = await reader.read(want);
        if (bytes.length != want) throw FileSystemException('图片变短了', file.path);
        at += want;
        await _channel.sendChunk(id, bytes, last: at == size);
      }
    } finally {
      await reader.close();
    }
  }

  static Future<RandomAccessFile?> _openOrNull(File file) async {
    try {
      return await file.open();
    } on FileSystemException {
      return null;
    }
  }

  // ---- 请求方 ----

  /// 依次取回 [keys]，返回成功的张数。对方没有、或内容不对的跳过，不影响其他图片。
  Future<int> fetchAll(List<BlobKey> keys) async {
    var done = 0, finished = 0, next = 0;
    onProgress?.call(0, keys.length);
    Future<void> worker() async {
      while (next < keys.length && !_closed) {
        if (await fetch(keys[next++])) done++;
        onProgress?.call(++finished, keys.length);
      }
    }

    await Future.wait([for (var i = 0; i < _maxOutstanding; i++) worker()]);
    return done;
  }

  Future<bool> fetch(BlobKey key) async {
    // 内容对不上时丢掉残片从头再来一次；还不对就等下次会话。
    for (var attempt = 0; attempt < 2 && !_closed; attempt++) {
      final result = await _fetchOnce(key);
      if (result != _Outcome.corrupt) return result == _Outcome.ok;
    }
    return false;
  }

  Future<_Outcome> _fetchOnce(BlobKey key) async {
    // 自动补图和用户点开同一张时，共用一次下载。
    if (_requested[key] case final running?) return running.result.future;
    final download = _Download(key);
    _requested[key] = download;
    try {
      final partial = download.partial = await _store.partial(key);
      final digest = await partial.digest();
      final have = digest == null ? 0 : await partial.length();
      if (_closed) return _Outcome.failed;
      // 先记下再发：对方可能回得比发送返回还快。
      download.requestedOffset = have;
      await _channel.sendJson({
        'type': 'blob_get',
        'sha256': key.sha256,
        'part': key.part.name,
        'offset': have,
        'digest': ?digest,
      });
      _watch(download);
      return await download.result.future;
    } on P2pException {
      return _Outcome.failed;
    } on FileSystemException {
      return _Outcome.failed;
    } finally {
      download.finish(_Outcome.failed);
      _requested.remove(key);
    }
  }

  /// 排在后面的请求要等前面的传完，所以只要整体还在收数据就不算卡住。
  void _watch(_Download download) {
    download.timer = Timer(stallTimeout, () {
      if (_sinceActivity.elapsed < stallTimeout) {
        _watch(download);
        return;
      }
      // 之后若还有分片来，收下丢掉即可，残片留着下次续。
      unawaited(download.closeSink());
      download.finish(_Outcome.failed);
    });
  }

  final Stopwatch _sinceActivity = Stopwatch()..start();

  Future<void> onHead(Map<String, dynamic> body) async {
    _sinceActivity.reset();
    final key = _readKey(body);
    final download = _requested[key];
    final size = body['size'];
    if (_receiving != null || size is! int) throw _malformed;
    if (size == -1) {
      download?.finish(_Outcome.missing);
      return;
    }
    if (size <= 0) throw _malformed;
    if (size > key.part.maxBytes) throw const P2pException(P2pErrorCode.tooLarge, 'blob');
    final offset = readOffset(body), id = body['msg_id'], digest = body['digest'];
    if (id is! int || id <= 0 || !isSha256Hex(digest) || offset >= size) throw _malformed;
    if (key.part != BlobPart.thumb && digest != key.sha256) throw _malformed;
    if (download == null || download.done) {
      // 已经放弃的请求：把后面的分片收下来丢掉，不当成错误。
      _receiving = _Download(key)
        ..msgId = id
        ..remaining = size - offset;
      return;
    }
    if (offset != 0 && offset != download.requestedOffset) throw _malformed;
    if (offset == 0) await download.partial!.begin(digest as String);
    download
      ..msgId = id
      ..digest = digest as String
      ..remaining = size - offset
      ..sink = await download.partial!.file.open(mode: FileMode.append);
    _receiving = download;
  }

  Future<void> onChunk(BlobChunk chunk) async {
    _sinceActivity.reset();
    final download = _receiving;
    // 没有先说明就来的图片，或超出声明大小，都立即断开。
    if (download == null || download.msgId != chunk.msgId) throw _malformed;
    download.remaining -= chunk.bytes.length;
    if (download.remaining < 0) throw const P2pException(P2pErrorCode.tooLarge, 'blob');
    if (chunk.last != (download.remaining == 0)) throw _malformed;
    await download.sink?.writeFrom(chunk.bytes);
    if (!chunk.last) return;
    _receiving = null;
    if (download.sink != null) await _complete(download);
  }

  Future<void> _complete(_Download download) async {
    await download.closeSink();
    final partial = download.partial!;
    if (await digestOfFile(partial.file) != download.digest) {
      await partial.discard();
      download.finish(_Outcome.corrupt);
      return;
    }
    if (download.key.part == BlobPart.thumb) {
      final head = await partial.file.openRead(0, 12).expand((b) => b).toList();
      if (!looksLikeImage(Uint8List.fromList(head))) {
        await partial.discard();
        download.finish(_Outcome.corrupt);
        return;
      }
    }
    await _store.commit(download.key, partial);
    download.finish(_Outcome.ok);
  }

  /// 会话结束：停下所有收发，已收到的残片留着下次续。返回后不再写文件。
  Future<void> close() async {
    _closed = true;
    await _receiving?.closeSink();
    _receiving = null;
    for (final download in _requested.values.toList()) {
      download.finish(_Outcome.failed);
    }
    await _server;
  }
}

const P2pException _malformed = P2pException(P2pErrorCode.protoMismatch, 'malformed_blob');

enum _Outcome { ok, missing, corrupt, failed }

class _Download {
  _Download(this.key);

  final BlobKey key;
  final Completer<_Outcome> result = Completer();
  PartialBlob? partial;
  int requestedOffset = 0;
  int msgId = 0;
  int remaining = 0;
  String? digest;
  RandomAccessFile? sink;
  Timer? timer;

  bool get done => result.isCompleted;

  void finish(_Outcome outcome) {
    timer?.cancel();
    if (!result.isCompleted) result.complete(outcome);
  }

  Future<void> closeSink() async {
    final open = sink;
    sink = null;
    await open?.close();
  }
}
