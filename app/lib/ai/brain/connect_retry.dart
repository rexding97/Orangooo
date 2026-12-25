import 'dart:async';
import 'dart:io';

/// 连不上时等一小会儿再试，最多试三次。截完图正好没信号、切网络时常见。
///
/// 只包住「连接」这一步：这时内容还没发出去，重试不会多算一次用量。
/// 等了很久才超时的不再试，免得让人干等。
Future<HttpClientRequest> connectWithRetry(
  Future<HttpClientRequest> Function() connect, {
  List<Duration> waits = const [Duration(seconds: 1), Duration(seconds: 3)],
}) async {
  for (final wait in waits) {
    final watch = Stopwatch()..start();
    try {
      return await connect().timeout(const Duration(seconds: 10));
    } on IOException catch (e) {
      if (e is! SocketException && e is! HandshakeException) rethrow;
      if (watch.elapsed > const Duration(seconds: 3)) rethrow;
    }
    await Future<void>.delayed(wait);
  }
  return connect().timeout(const Duration(seconds: 10));
}
