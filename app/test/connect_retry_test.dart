import 'dart:io';

import 'package:chengtuan_ledger/ai/brain/connect_retry.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const waits = [Duration(milliseconds: 5), Duration(milliseconds: 5)];
  final client = HttpClient();
  tearDownAll(() => client.close(force: true));

  test('刚好没网时自己再连，连上就接着用；内容只发出去一次', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    var got = 0, tries = 0;
    server.listen((r) async {
      got++;
      await r.response.close();
    });
    final req = await connectWithRetry(() {
      if (++tries < 3) throw const SocketException('没网');
      return client.postUrl(Uri.parse('http://127.0.0.1:${server.port}/'));
    }, waits: waits);
    expect((await req.close()).statusCode, 200);
    expect((tries, got), (3, 1));
  });

  test('一直连不上就把原来的错误交出去；别的错误不重试', () async {
    var tries = 0;
    await expectLater(
      connectWithRetry(() async {
        tries++;
        throw const SocketException('没网');
      }, waits: waits),
      throwsA(isA<SocketException>()),
    );
    expect(tries, 3);
    tries = 0;
    await expectLater(
      connectWithRetry(() async {
        tries++;
        throw const FormatException('地址不对');
      }, waits: waits),
      throwsFormatException,
    );
    expect(tries, 1);
  });
}
