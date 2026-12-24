import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:chengtuan_ledger/sync/sync_api.dart';
import 'package:chengtuan_ledger/sync/sync_models.dart';

void main() {
  late HttpServer server;
  late String baseUrl;
  final seen = <String>[];
  final blobs = <String, List<int>>{};
  final pushed = <Map<String, dynamic>>[];

  setUp(() async {
    seen.clear();
    blobs.clear();
    pushed.clear();
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    baseUrl = 'http://127.0.0.1:${server.port}';
    server.listen((req) async {
      final path = req.uri.path;
      seen.add('${req.method} $path?${req.uri.query}');
      final auth = req.headers.value('authorization');
      if (auth != null && auth != 'Bearer tok-1') {
        req.response.statusCode = 401;
        req.response.write(jsonEncode({'error': 'unauthorized'}));
        await req.response.close();
        return;
      }
      if (req.method == 'POST' && path == '/v1/auth/login') {
        final body = jsonDecode(await utf8.decoder.bind(req).join()) as Map<String, dynamic>;
        if (body['username'] != 'demo' || body['password'] != 'pw') {
          req.response.statusCode = 401;
          req.response.write(jsonEncode({'error': 'unauthorized'}));
          await req.response.close();
          return;
        }
        req.response.write(jsonEncode({
          'token': 'tok-1',
          'user': {'uuid': 'u1', 'username': 'demo', 'display': 'Demo', 'member_uuid': 'm1'},
          'ledger': {'uuid': 'l1', 'name': 'home'},
        }));
        await req.response.close();
        return;
      }
      if (req.method == 'POST' && path == '/v1/sync/push') {
        final body = jsonDecode(await utf8.decoder.bind(req).join()) as Map<String, dynamic>;
        final records = (body['records'] as List).cast<Map>();
        pushed.addAll(records.map((r) => Map<String, dynamic>.from(r)));
        req.response.write(jsonEncode({
          'accepted': [for (final r in records) r['uuid']],
          'rejected': <Object>[],
          'server_seq': 1,
        }));
        await req.response.close();
        return;
      }
      if (req.method == 'GET' && path == '/v1/sync/pull') {
        final since = int.parse(req.uri.queryParameters['since'] ?? '0');
        final records = since < 1
            ? [
                {
                  'table': 'ledgers',
                  'uuid': 'l1',
                  'rev': 1,
                  'updated_at': '2026-12-18T00:00:00.000Z',
                  'device_id': 'd',
                  'deleted_at': null,
                  'data': {'name': 'home'},
                  'seq': 1,
                }
              ]
            : <Object>[];
        req.response.write(jsonEncode({'records': records, 'next_since': 1, 'has_more': false}));
        await req.response.close();
        return;
      }
      if (path.startsWith('/v1/blobs/')) {
        final parts = path.substring('/v1/blobs/'.length).split('/');
        final sha = parts.first;
        final thumb = parts.length > 1 && parts[1] == 'thumb';
        final key = thumb ? '$sha#thumb' : sha;
        if (req.method == 'HEAD') {
          req.response.statusCode = blobs.containsKey(key) ? 200 : 404;
          await req.response.close();
          return;
        }
        if (req.method == 'GET') {
          final data = blobs[key];
          if (data == null) {
            req.response.statusCode = 404;
            req.response.write(jsonEncode({'error': 'not_found'}));
            await req.response.close();
            return;
          }
          req.response.add(data);
          await req.response.close();
          return;
        }
        if (req.method == 'PUT') {
          final bytes = await req.fold<List<int>>(<int>[], (a, b) => a..addAll(b));
          if (!thumb) {
            final digest = sha256.convert(bytes).toString();
            if (digest != sha) {
              req.response.statusCode = 400;
              req.response.write(jsonEncode({'error': 'sha256_mismatch'}));
              await req.response.close();
              return;
            }
          }
          blobs[key] = bytes;
          req.response.write(jsonEncode({'ok': true}));
          await req.response.close();
          return;
        }
      }
      req.response.statusCode = 404;
      await req.response.close();
    });
  });

  tearDown(() async {
    await server.close(force: true);
  });

  test('HttpSyncApiClient：登录、推送、拉取、blob 与错误映射', () async {
    final client = HttpSyncApiClient(baseUrl: '$baseUrl/');
    await expectLater(
      client.login(username: 'demo', password: 'bad', deviceId: 'dev-1', deviceName: '橙团记账'),
      throwsA(isA<SyncException>().having((e) => e.statusCode, 'statusCode', 401)),
    );
    final login = await client.login(
      username: 'demo',
      password: 'pw',
      deviceId: 'dev-1',
      deviceName: '橙团记账',
    );
    expect(login.token, 'tok-1');
    expect(login.memberUuid, 'm1');
    expect(login.ledgerUuid, 'l1');
    client.close();

    final authed = HttpSyncApiClient(baseUrl: baseUrl, token: 'tok-1');
    final record = SyncRecord(
      table: 'ledgers',
      uuid: 'l1',
      rev: 1,
      updatedAt: '2026-12-18T00:00:00.000Z',
      deviceId: 'dev-1',
      data: {'name': 'home'},
    );
    final push = await authed.push(deviceId: 'dev-1', records: [record]);
    expect(push.accepted, ['l1']);
    expect(push.rejected, isEmpty);
    expect(pushed.single['updated_at'], '2026-12-18T00:00:00.000Z');
    expect(pushed.single['data'], {'name': 'home'});

    final pull = await authed.pull(since: 0, limit: 500);
    expect(pull.records.single.record.uuid, 'l1');
    expect(pull.records.single.seq, 1);
    expect(pull.nextSince, 1);
    expect(pull.hasMore, isFalse);
    expect(seen.any((s) => s.startsWith('GET /v1/sync/pull?since=0&limit=500')), isTrue);
    expect(seen.any((s) => s.startsWith('POST /v1/sync/push')), isTrue);

    final bytes = Uint8List.fromList([1, 2, 3, 4]);
    final sha = sha256.convert(bytes).toString();
    expect(await authed.blobExists(sha), isFalse);
    await authed.putBlob(sha, bytes);
    expect(await authed.blobExists(sha), isTrue);
    expect(await authed.getBlob(sha), bytes);
    expect(await authed.blobExists(sha, thumb: true), isFalse);
    await authed.putBlob(sha, Uint8List.fromList([9, 9]), thumb: true);
    expect(await authed.getBlob(sha, thumb: true), [9, 9]);
    expect(seen.any((s) => s.startsWith('PUT /v1/blobs/$sha?')), isTrue);
    expect(seen.any((s) => s.startsWith('PUT /v1/blobs/$sha/thumb?')), isTrue);
    expect(seen.any((s) => s.startsWith('HEAD /v1/blobs/$sha/thumb?')), isTrue);
    await expectLater(
      authed.getBlob('f' * 64, thumb: true),
      throwsA(isA<SyncException>().having((e) => e.statusCode, 'statusCode', 404)),
    );
    authed.close();

    final bad = HttpSyncApiClient(baseUrl: baseUrl, token: 'wrong');
    await expectLater(
      bad.pull(since: 0),
      throwsA(isA<SyncException>().having((e) => e.unauthorized, 'unauthorized', isTrue)),
    );
    bad.close();
  });
}
