// 真实服务端联调：设置 LEDGER_E2E_URL 时才运行，否则跳过。服务端要允许注册。
//   LEDGER_E2E_URL=http://127.0.0.1:8080 flutter test test/convert_real_server_test.dart
import 'dart:io';

import 'package:chengtuan_ledger/data/ledgers/ledger_contracts.dart';
import 'package:chengtuan_ledger/data/ledgers/ledger_manager.dart';
import 'package:chengtuan_ledger/data/ledgers/ledger_preferences.dart';
import 'package:chengtuan_ledger/sync/convert/convert_contracts.dart';
import 'package:chengtuan_ledger/sync/convert/ledger_converter.dart';
import 'package:chengtuan_ledger/sync/convert/moved_ledger.dart';
import 'package:chengtuan_ledger/sync/server_account.dart';
import 'package:chengtuan_ledger/sync/server_ledgers.dart';
import 'package:chengtuan_ledger/sync/sync_api.dart';
import 'package:chengtuan_ledger/sync/sync_service.dart';
import 'package:flutter_test/flutter_test.dart';

import 'convert_test_helpers.dart';
import 'ledger_test_storage.dart';
import 'p2p/p2p_test_helpers.dart' show MemorySecretStore;

final _url = Platform.environment['LEDGER_E2E_URL'];

/// 直连仍是假的，服务器用真的。
class _RealPhone extends Phone {
  _RealPhone(super.root, super.prefs, super.server);

  static Future<_RealPhone> from(Phone phone, Directory root) async {
    final real = _RealPhone(root, phone.prefs, phone.server);
    await real.open();
    await real.ready();
    return real;
  }

  @override
  Future<void> open() async => manager = await bootstrapLedgers(
    prefs: prefs,
    storage: TestStorage(root),
    backendFactory: (r, mode) => mode == LedgerMode.p2p
        ? FakeP2pBackend(const {})
        : AwaitableServerBackend(
            SyncService(
              db: r.db,
              mediaStore: r.mediaStore,
              prefs: LedgerPreferences.scope(prefs, r.localId),
              apiFactory: const HttpSyncApiFactory(),
              enableAutoTriggers: false,
            ),
          ),
  );
}

void main() {
  test('真实服务端：注册转入、登录转入、失败不留空账本、其他设备接上', () async {
    final stamp = DateTime.now().millisecondsSinceEpoch;
    final seed = await Phone.boot(ConvertServer());
    await fillLedger(seed);
    await DriftLedgerConverter(
      manager: seed.manager,
      p2p: FakeP2pPort(),
    ).convert('main', LedgerMode.p2p).drain<void>();

    final phones = [for (var i = 0; i < 3; i++) await _RealPhone.from(seed, seed.freeze())];
    final [a, b, c] = phones;
    String? invite, url;
    Future<ServerCredentials> signIn(String user, {required bool register}) {
      final account = ServerAccount(prefs: seed.prefs, secrets: MemorySecretStore());
      return (register ? account.register : account.signIn)(
        serverUrl: _url!,
        username: user,
        password: 'password-e2e',
      );
    }

    Future<void> toServer(Phone phone, String user, {required bool register}) async {
      final port = FakeP2pPort();
      await DriftLedgerConverter(manager: phone.manager, p2p: port)
          .convert(
            'main',
            LedgerMode.server,
            server: ServerTarget(account: await signIn(user, register: register), ledgerName: '新家'),
          )
          .drain<void>();
      final moved = port.calls.last.split(' ');
      url = moved[1];
      invite = moved.last;
      await phone.ready();
      await phone.service.syncNow();
      expect(phone.service.state, SyncState.idle, reason: phone.service.lastError);
      expect(phone.service.pendingCount, 0);
    }

    try {
      await toServer(a, 'a$stamp', register: true);
      final before = (await a.service.remoteForTest!.list()).map((l) => l.uuid).toList();
      // 用已有账号再转一本：原来那本不动。
      await toServer(b, 'a$stamp', register: false);
      final after = await b.service.remoteForTest!.list();
      expect(after.map((l) => l.uuid), containsAll(before));
      expect(after, hasLength(3), reason: '注册时的空账本加上转进来的两本');

      // 另一台设备用邀请码加入第二本，再接上自己的历史。
      final db = c.db;
      final other = (await db.select(db.members).get()).firstWhere((m) => !m.isDefault).uuid;
      final first = await c.manager.create(name: '客人家', mode: LedgerMode.local);
      await c.manager.activate(first.localId);
      await c.ready();
      final api = const HttpSyncApiFactory().create(baseUrl: url!);
      await api.register(
        username: 'c$stamp',
        display: '丙',
        password: 'password-e2e',
        ledgerName: '客人家',
        deviceId: 'dev-c',
        deviceName: 'c',
      );
      api.close();
      await c.service.login(serverUrl: url!, username: 'c$stamp', password: 'password-e2e');
      final joined = await ServerLedgers(manager: c.manager, remote: () => c.service.remoteForTest).join(invite!);
      final moved = MovedLedger(manager: c.manager);
      final plan = await moved.plan(oldId: 'main', newId: joined.localId);
      expect(plan.members.keys, [other]);
      await c.manager.activate(joined.localId);
      await c.ready();
      await moved.claim(oldId: 'main', newId: joined.localId, memberUuid: other);
      expect(c.service.pendingCount, 0);
      await b.service.syncNow();
      expect((await b.db.select(b.db.members).get()).firstWhere((m) => m.uuid == other).deletedAt, isNotNull);
    } finally {
      for (final p in [...phones, seed]) {
        await p.dispose();
      }
    }
  }, skip: _url == null ? '未设置 LEDGER_E2E_URL，跳过真实服务端联调' : null);

  test('真实服务端：登录后新建第二本，两本各记各的，切换不串', () async {
    final seed = await Phone.boot(ConvertServer());
    final phone = await _RealPhone.from(seed, seed.freeze());
    addTearDown(() async {
      await phone.dispose();
      await seed.dispose();
    });
    final name = 'two${DateTime.now().millisecondsSinceEpoch}';
    final account = ServerAccount(prefs: phone.prefs, secrets: MemorySecretStore());
    await account.register(serverUrl: _url!, username: name, display: '我', password: 'password-123');
    final ledgers = ServerLedgers(manager: phone.manager, remote: () => account.remote);
    final first = phone.manager.active.localId;
    await ledgers.upload(first, name: '第一本$name');
    await phone.ready();
    expect(phone.ledger.mode, LedgerMode.server);
    expect(phone.service.pendingCount, 0);
    final second = await ledgers.create('第二本$name');
    expect(phone.manager.active.localId, second.localId);
    expect(phone.ledger.mode, LedgerMode.server);
    expect(phone.ledger.state, LedgerState.ready);
    await phone.ready();
    await phone.db.customStatement("UPDATE ledgers SET name = '改名$name', rev = rev + 1, updated_at = updated_at + 5");
    await phone.service.syncNow();
    expect(phone.service.lastError, isNull);
    await phone.manager.activate(first);
    await phone.ready();
    await phone.service.syncNow();
    expect(phone.service.lastError, isNull);
    expect((await account.remote!.list()).map((l) => l.name), containsAll(['第一本$name', '改名$name']));
  }, skip: _url == null ? '未设置 LEDGER_E2E_URL，跳过真实服务端联调' : null);
}
