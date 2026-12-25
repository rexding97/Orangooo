import 'package:chengtuan_ledger/data/ledgers/ledger_contracts.dart';
import 'package:chengtuan_ledger/data/repositories/bill_repository.dart';
import 'package:chengtuan_ledger/sync/convert/ledger_converter.dart';
import 'package:chengtuan_ledger/sync/server_account.dart';
import 'package:chengtuan_ledger/sync/server_ledgers.dart';
import 'package:chengtuan_ledger/sync/sync_engine.dart';
import 'package:chengtuan_ledger/sync/sync_models.dart';
import 'package:chengtuan_ledger/sync/sync_service.dart';
import 'package:flutter_test/flutter_test.dart';

import 'convert_test_helpers.dart';
import 'p2p/p2p_test_helpers.dart' show MemorySecretStore;

const _url = 'http://127.0.0.1:1';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late ConvertServer server;
  late Phone phone;
  late MemorySecretStore secrets;
  late ServerAccount account;

  /// 换一个账号对象，相当于重启 App。
  Future<void> reboot() async {
    account = ServerAccount(prefs: phone.prefs, secrets: secrets, apiFactory: server);
    await account.load();
    phone.account = account;
    await phone.restart();
  }

  Future<void> signIn({String user = 'demo'}) =>
      account.signIn(serverUrl: '$_url/', username: user, password: 'pass');

  ServerLedgers ledgers() => ServerLedgers(manager: phone.manager, remote: () => account.remote);

  setUp(() async {
    server = ConvertServer()
      ..account('demo')
      ..account('guest', book: '客人家');
    secrets = MemorySecretStore();
    phone = await Phone.boot(server);
    await reboot();
  });
  tearDown(() => phone.dispose());

  Matcher says(String text) =>
      throwsA(isA<SyncException>().having((e) => e.message, 'message', contains(text)));

  group('账号', () {
    test('登录不动账本；重启后还在；token 不落在普通设置里', () async {
      await signIn();
      expect(phone.ledger.mode, LedgerMode.local);
      expect(phone.service.isServerLedger, isFalse);
      expect(server.calls, ['login']);
      final token = account.credentials!.token;
      expect(phone.prefs.getString(ServerAccount.infoKey), isNot(contains(token)));
      await reboot();
      expect(account.credentials!.token, token);
      expect(account.credentials!.serverUrl, _url);
      expect((await account.remote!.list()).single.name, '家');
    });

    test('密码不对、名字被占、地址没填：说人话，也不记下来', () async {
      await expectLater(
        account.signIn(serverUrl: _url, username: 'demo', password: 'x'),
        says('用户名或密码不正确'),
      );
      await expectLater(
        account.register(serverUrl: _url, username: 'demo', password: 'x'),
        says('已经被注册'),
      );
      await expectLater(account.signIn(serverUrl: ' ', username: 'a', password: 'b'), says('请填写服务器地址'));
      expect(account.signedIn, isFalse);
      expect(account.lastKnown, isNull);
    });

    test('服务器不认了：变成过期，记着用户名；换过新的以后旧请求不影响', () async {
      await signIn();
      final old = account.credentials!.token;
      final stale = account.remote!;
      server.tokens.clear();
      await expectLater(stale.list(), says('登录已过期'));
      expect((account.signedIn, account.expired), (false, true));
      expect(account.lastKnown!.username, 'demo');
      await signIn();
      account.reportExpired(old);
      expect(account.signedIn, isTrue);
    });

    test('安全存储用不了：这次能用，下次要重新登录', () async {
      secrets.dropWrites = true;
      await signIn();
      expect(account.signedIn, isTrue);
      await reboot();
      expect((account.signedIn, account.expired), (false, true));
    });

    test('登录时带上手机名字；问不到也照样登录；退出时服务器那边一起作废', () async {
      account = ServerAccount(
        prefs: phone.prefs,
        secrets: secrets,
        apiFactory: server,
        deviceName: () async => throw StateError('没有'),
      );
      await signIn();
      final token = account.credentials!.token;
      expect(server.tokens, contains(token));
      await account.signOut();
      await pumpEventQueue();
      expect(server.tokens, isNot(contains(token)));
    });

    test('改密码：旧密码不对只提示，不会被当成登录过期', () async {
      await signIn();
      await expectLater(account.changePassword(oldPassword: 'x', newPassword: 'new'), says('当前密码不对'));
      expect((account.signedIn, account.expired), (true, false));
      await account.changePassword(oldPassword: 'pass', newPassword: 'new');
      expect(account.signedIn, isTrue);
      expect(await account.remote!.list(), hasLength(1), reason: '这台不用重新登录');
      expect(server.passwords['demo'], 'new');
    });

    test('注销：密码不对什么都不动；注销后不留用户名，重启也不会回来', () async {
      await signIn();
      await expectLater(account.deleteAccount('x'), says('当前密码不对'));
      expect(account.signedIn, isTrue);
      await account.deleteAccount('pass');
      expect((account.signedIn, account.expired, account.lastKnown), (false, false, null));
      await reboot();
      expect(account.lastKnown, isNull);
      expect(server.passwords, isNot(contains('demo')));
    });

    test('升级上来：已经登录的服务器账本，账号直接接过来', () async {
      await phone.service.login(serverUrl: _url, username: 'demo', password: 'pass');
      final other = await phone.manager.create(name: '旅行', mode: LedgerMode.local);
      await phone.manager.activate(other.localId);
      await account.adoptFrom(phone.manager, onlyActive: true);
      expect(account.signedIn, isFalse, reason: '正在用的不是服务器账本');
      await account.adoptFrom(phone.manager, onlyActive: false);
      expect(account.credentials!.username, 'demo');
      expect((await account.remote!.list()), hasLength(1));
      await account.signOut();
      await account.adoptFrom(phone.manager, onlyActive: false);
      expect(account.signedIn, isFalse, reason: '自己退出的不能又接回来');
    });
  });

  group('账本跟着账号', () {
    setUp(() async {
      await signIn();
      await fillLedger(phone);
      await ledgers().upload(phone.ledger.localId, name: '我们家');
      await phone.ready();
    });

    ServerBook book() => server.books.values.singleWhere((b) => b.ledgerName == '我们家');
    int bills() => book().recordsForTable('bills').length;
    Future<void> addBill() async {
      final one = (await phone.db.select(phone.db.bills).get()).first;
      await BillRepository(phone.db).createBill(
        ledgerId: 1,
        type: one.type,
        amountCents: 5,
        occurredAt: DateTime(2026, 12, 9),
      );
    }

    test('上传：新建一本，账单、图片和另一位成员都在；原来那本不动', () async {
      expect(phone.ledger.mode, LedgerMode.server);
      expect(phone.ledger.ledgerUuid, book().ledgerUuid);
      expect(bills(), 3, reason: '删掉的那笔不用上传');
      expect(book().blobs, isNotEmpty);
      final names = [for (final m in book().recordsForTable('members')) if (!m.isDeleted) m.data['name']];
      expect(names, hasLength(2), reason: '自己和另一位');
      final live = (await phone.db.select(phone.db.members).get()).where((m) => m.deletedAt == null);
      expect(live, hasLength(2));
      expect(
        (await phone.db.select(phone.db.bills).get()).map((b) => b.memberId).toSet(),
        hasLength(2),
        reason: '另一位记的账不能变成我的',
      );
      expect(phone.service.pendingCount, 0);
      expect(server.books['book-1']!.recordsForTable('bills'), isEmpty);
    });

    test('退出后停下来，重新登录接着同步，不重新下载', () async {
      final since = phone.service.since;
      await account.signOut();
      await pumpEventQueue();
      expect((phone.service.loggedIn, phone.service.isServerLedger), (false, true));
      expect(phone.service.state, SyncState.unauthorized);
      await addBill();
      expect(bills(), 3);
      await reboot();
      expect(phone.service.loggedIn, isFalse);
      expect(phone.service.since, since);

      await signIn();
      await pumpEventQueue();
      expect(phone.service.loggedIn, isTrue);
      await phone.service.syncNow();
      expect(phone.service.state, SyncState.idle, reason: phone.service.lastError);
      expect(bills(), 4);
    });

    test('注销前查得出还有哪些账本跟着：改成仅本机后就没有了，账和图都在', () async {
      expect((await ledgers().following(account.credentials!)).map((l) => l.localId), [phone.ledger.localId]);
      final guest = ServerCredentials(
        serverUrl: _url,
        token: 't',
        userUuid: 'user-guest',
        username: 'guest',
        displayName: '',
      );
      expect(await ledgers().following(guest), isEmpty, reason: '别的账号的不算');

      final id = phone.ledger.localId;
      final before = (await phone.db.select(phone.db.bills).get()).length;
      await DriftLedgerConverter(manager: phone.manager, p2p: FakeP2pPort(), apiFactory: server)
          .convert(id, LedgerMode.local)
          .drain<void>();
      await phone.ready();
      expect(await ledgers().following(account.credentials!), isEmpty);
      await account.deleteAccount('pass');
      await pumpEventQueue();
      expect(phone.ledger.mode, LedgerMode.local);
      expect(await phone.db.select(phone.db.bills).get(), hasLength(before));
      await addBill();
    });

    test('重新登录后服务器作废旧 token：账本换上新的', () async {
      server.tokens.clear();
      await signIn();
      await pumpEventQueue();
      await phone.service.syncNow();
      expect(phone.service.state, SyncState.idle, reason: phone.service.lastError);
      expect(phone.service.accessToken, account.credentials!.token);
    });

    test('同步时发现过期：账号也变成要重新登录，编号和进度还在', () async {
      final uuid = phone.service.ledgerUuid;
      server.tokens.clear();
      await phone.service.syncNow();
      expect(phone.service.state, SyncState.unauthorized);
      expect(account.expired, isTrue);
      expect(phone.service.ledgerUuid, uuid);
    });

    test('换成别人的账号：这本账不换登录信息，照样用原来的', () async {
      final token = phone.service.accessToken;
      await signIn(user: 'guest');
      await pumpEventQueue();
      expect(phone.service.accessToken, token);
      await account.signOut();
      await pumpEventQueue();
      expect(phone.service.loggedIn, isTrue, reason: '退出的是别人');
    });

    test('老版本过期时丢了编号的账本：登录后接回原来那本，不另建', () async {
      final uuid = book().ledgerUuid;
      final engine = SyncEngine(db: phone.db, mediaStore: phone.manager.active.mediaStore);
      for (final k in ['token', 'ledger_uuid', 'member_uuid', 'user_uuid', 'username', 'since_seq']) {
        await engine.metaDelete(k);
      }
      await engine.metaSet('last_username', 'demo');
      await account.signOut();
      await reboot();
      expect(phone.service.isServerLedger, isTrue);
      final count = server.books.length;
      await signIn();
      for (var i = 0; i < 200 && phone.service.state != SyncState.idle; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(phone.service.ledgerUuid, uuid);
      await phone.service.syncNow();
      expect(phone.service.state, SyncState.idle, reason: phone.service.lastError);
      expect(server.books, hasLength(count));
      expect(bills(), 3);
    });
  });

  test('上传：没登录、已经在同步的都拦下，什么都不建', () async {
    await expectLater(ledgers().upload(phone.ledger.localId, name: 'x'), says('请先登录'));
    await signIn();
    await fillLedger(phone);
    await ledgers().upload(phone.ledger.localId, name: 'x');
    final count = server.books.length;
    await expectLater(ledgers().upload(phone.ledger.localId, name: 'y'), says('不能上传'));
    expect(server.books, hasLength(count));
  });
}
