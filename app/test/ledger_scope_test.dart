import 'dart:convert';
import 'dart:io';

import 'package:chengtuan_ledger/data/ledgers/ledger_contracts.dart';
import 'package:chengtuan_ledger/sync/server_backend.dart';
import 'package:chengtuan_ledger/sync/sync_api.dart';
import 'package:chengtuan_ledger/sync/sync_backend.dart';
import 'package:chengtuan_ledger/sync/sync_models.dart';
import 'package:chengtuan_ledger/sync/sync_service.dart';
import 'package:flutter_test/flutter_test.dart';

import 'sync_test_helpers.dart';

/// 真 HTTP 的小服务端：记录请求，[echo] 模拟新服务端回显账本编号。
/// 与真服务端一致：账号级接口（账本列表等）不回显。
class _Server {
  late final HttpServer http;
  bool echo = true;
  String active = 'l-a';
  final pushedTo = <String?>[];
  String get url => 'http://127.0.0.1:${http.port}';

  Future<void> start() async {
    http = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    http.listen((req) async {
      final text = await utf8.decoder.bind(req).join();
      final uuids = text.contains('"records"')
          ? [for (final r in (jsonDecode(text) as Map)['records'] as List) (r as Map)['uuid']]
          : const [];
      final scope = req.headers.value('x-ledger-uuid');
      if (echo && scope != null && req.uri.path.startsWith('/v1/sync/')) req.response.headers.set('X-Ledger-Uuid', scope);
      final Object body = switch (req.uri.path) {
        '/v1/ledgers' => {
            'ledgers': [
              for (final id in ['l-a', 'l-b'])
                {'uuid': id, 'name': id, 'member_uuid': 'm-$id', 'active': id == active},
            ],
          },
        '/v1/sync/pull' => {'records': [], 'next_since': 0, 'has_more': false},
        '/v1/sync/push' => {'accepted': uuids, 'rejected': [], 'server_seq': 0},
        _ => {'error': 'not_found'},
      };
      if (req.uri.path == '/v1/sync/push') pushedTo.add(echo ? scope : active);
      if (body case {'error': _}) req.response.statusCode = 404;
      req.response.write(jsonEncode(body));
      await req.response.close();
    });
  }
}

const _session = LedgerSession(
  username: 'alice',
  display: 'Alice',
  memberUuid: 'm-l-a',
  ledgerUuid: 'l-a',
  ledgerName: '家',
);

void main() {
  late _Server server;
  late TestDevice device;
  late SyncService service;

  setUp(() async {
    server = _Server();
    await server.start();
    device = await createTestDevice(FakeSyncBackend(), 'scope');
    service = SyncService(
      db: device.db,
      mediaStore: device.store,
      prefs: device.service.prefs,
      apiFactory: const HttpSyncApiFactory(),
      enableAutoTriggers: false,
    );
    await service.init();
  });

  tearDown(() async {
    await server.http.close(force: true);
    await device.dispose();
  });

  Future<void> attach() => service.attach(
        ServerCredentials(
          serverUrl: server.url,
          token: 't',
          userUuid: 'u',
          username: 'alice',
          displayName: 'Alice',
        ),
        _session,
      );

  test('旧服务端：接入一本账时，当前账本不对就不下载', () async {
    server
      ..echo = false
      ..active = 'l-b';
    await expectLater(attach(), throwsA(isA<SyncException>()));
    expect(service.loggedIn, isFalse);
    expect(server.pushedTo, isEmpty);
  });

  test('新服务端：推送总是说明账本，别的手机切走也不受影响', () async {
    server.active = 'l-b';
    await attach();
    expect(service.state, SyncState.idle, reason: service.lastError);
    expect(server.pushedTo, isNotEmpty);
    expect(server.pushedTo.toSet(), {'l-a'});
  });

  test('旧服务端：当前账本对得上才推送', () async {
    server.echo = false;
    await attach();
    expect(service.state, SyncState.idle, reason: service.lastError);
    final before = server.pushedTo.length;
    expect(before, greaterThan(0));

    server.active = 'l-b';
    await addTestBill(device, merchant: '小店', amountCents: 100, attachmentCount: 0);
    await service.syncNow();
    expect(service.state, SyncState.error);
    expect(service.lastError, contains('没有同步'));
    expect(server.pushedTo.length, before, reason: '不能推进另一本账');
    expect(service.pendingCount, greaterThan(0), reason: '改动要留着');
  });

  test('设备直连的账本不能直接登录服务器', () async {
    await service.engine.metaSet(syncModeMetaKey, LedgerMode.p2p.name);
    await expectLater(
      service.login(serverUrl: server.url, username: 'a', password: 'b'),
      throwsA(isA<SyncException>()),
    );
    await expectLater(attach(), throwsA(isA<SyncException>()));
  });

  test('ServerBackend 反映服务状态，停止后不再同步', () async {
    final backend = ServerBackend(service);
    expect(backend.mode, LedgerMode.local);
    expect(backend.status.phase, SyncPhase.off);
    await attach();
    expect(backend.mode, LedgerMode.server);
    expect(backend.identity.memberUuid, 'm-l-a');
    expect(backend.identity.ownerKey, 'alice');
    await addTestBill(device, merchant: '小店', amountCents: 100, attachmentCount: 0);
    await backend.stop();
    await backend.stop();
    final before = server.pushedTo.length;
    await service.syncNow();
    expect(server.pushedTo.length, before);
  });
}
