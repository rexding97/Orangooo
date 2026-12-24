import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:chengtuan_ledger/sync/sync_api.dart';
import 'package:chengtuan_ledger/sync/sync_models.dart';

void main() {
  late HttpServer server;
  late String baseUrl;
  final requests = <String, Map<String, dynamic>>{};

  setUp(() async {
    requests.clear();
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    baseUrl = 'http://127.0.0.1:${server.port}';
    server.listen((req) async {
      final path = req.uri.path;
      final text = await utf8.decoder.bind(req).join();
      Map<String, dynamic> body = const {};
      if (text.isNotEmpty) {
        body = Map<String, dynamic>.from(jsonDecode(text) as Map);
      }
      requests['${req.method} $path'] = body;
      req.response.headers.contentType = ContentType.json;
      if (path == '/v1/auth/register') {
        req.response.write(jsonEncode({
          'token': 'tok-new',
          'user': {
            'uuid': 'u-new',
            'username': body['username'],
            'display': body['display'],
            'member_uuid': 'm-new',
          },
          'ledger': {'uuid': 'l-new', 'name': body['ledger_name']},
        }));
      } else if (req.headers.value('authorization') != 'Bearer tok-1') {
        req.response.statusCode = 401;
        req.response.write(jsonEncode({'error': 'unauthorized'}));
      } else if (path == '/v1/ledgers' && req.method == 'GET') {
        req.response.write(jsonEncode({
          'ledgers': [
            {
              'uuid': 'l1',
              'name': '家庭账本',
              'member_uuid': 'm1',
              'role': 'owner',
              'member_count': 2,
              'active': true,
            },
            {
              'uuid': 'l2',
              'name': '旅行账本',
              'member_uuid': 'm2',
              'role': 'member',
              'member_count': 1,
              'active': false,
            },
          ],
        }));
      } else if (path == '/v1/ledgers' && req.method == 'POST') {
        req.response.write(jsonEncode({
          'user': {'uuid': 'u1', 'username': 'alice', 'display': 'Alice', 'member_uuid': 'm9'},
          'ledger': {'uuid': 'l9', 'name': body['name']},
        }));
      } else if (path == '/v1/ledgers/switch') {
        req.response.write(jsonEncode({
          'user': {'uuid': 'u1', 'username': 'alice', 'display': 'Alice', 'member_uuid': 'm2'},
          'ledger': {'uuid': body['ledger_uuid'], 'name': '共享账本'},
        }));
      } else if (path == '/v1/ledgers/share') {
        req.response.write(jsonEncode({'code': 'ABCD2345', 'ledger_uuid': 'l1'}));
      } else if (path == '/v1/ledgers/join') {
        req.response.write(jsonEncode({
          'user': {'uuid': 'u1', 'username': 'alice', 'display': 'Alice', 'member_uuid': 'm5'},
          'ledger': {'uuid': 'l5', 'name': '朋友的账本'},
        }));
      } else {
        req.response.statusCode = 404;
        req.response.write(jsonEncode({'error': 'not_found'}));
      }
      await req.response.close();
    });
  });

  tearDown(() async {
    await server.close(force: true);
  });

  test('账本 HTTP API：注册、列表、新建、切换、分享、加入', () async {
    final unauth = HttpSyncApiClient(baseUrl: baseUrl);
    final reg = await unauth.register(
      username: 'alice',
      display: 'Alice',
      password: 'pw123456',
      ledgerName: 'Alice的账本',
      deviceId: 'dev-1',
      deviceName: '手机',
    );
    expect(reg.token, 'tok-new');
    expect(reg.ledgerUuid, 'l-new');
    expect(reg.memberUuid, 'm-new');
    expect(requests['POST /v1/auth/register']!['ledger_name'], 'Alice的账本');
    expect(requests['POST /v1/auth/register']!['display'], 'Alice');
    unauth.close();

    final api = HttpSyncApiClient(baseUrl: baseUrl, token: 'tok-1');
    final ledgers = await api.listLedgers();
    expect(ledgers.length, 2);
    expect(ledgers[0].name, '家庭账本');
    expect(ledgers[0].active, isTrue);
    expect(ledgers[0].memberCount, 2);
    expect(ledgers[1].role, 'member');

    final created = await api.createLedger('旅行账本');
    expect(created.ledgerUuid, 'l9');
    expect(created.memberUuid, 'm9');
    expect(requests['POST /v1/ledgers']!['name'], '旅行账本');

    final switched = await api.switchLedger('l2');
    expect(switched.ledgerUuid, 'l2');
    expect(switched.memberUuid, 'm2');
    expect(requests['POST /v1/ledgers/switch']!['ledger_uuid'], 'l2');

    final shared = await api.shareLedger();
    expect(shared.code, 'ABCD2345');
    expect(shared.ledgerUuid, 'l1');

    final joined = await api.joinLedger('ABCD2345');
    expect(joined.ledgerUuid, 'l5');
    expect(joined.ledgerName, '朋友的账本');
    expect(requests['POST /v1/ledgers/join']!['code'], 'ABCD2345');
    api.close();
  });

  test('账本模型解析容错', () {
    expect(LedgerSession.fromJson(const {}).ledgerUuid, '');
    expect(LedgerSummary.fromJson(const {}).memberCount, 1);
    expect(const LedgerSummary(
      uuid: 'u',
      name: 'n',
      memberUuid: 'm',
      role: 'owner',
      memberCount: 2,
      active: true,
    ).active, isTrue);
  });
}
