import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:chengtuan_ledger/data/database/app_database.dart';
import 'package:chengtuan_ledger/data/database/tables.dart';
import 'package:chengtuan_ledger/data/ledgers/ledger_contracts.dart';
import 'package:chengtuan_ledger/data/ledgers/ledger_manager.dart';
import 'package:chengtuan_ledger/data/ledgers/ledger_preferences.dart';
import 'package:chengtuan_ledger/data/repositories/attachment_repository.dart';
import 'package:chengtuan_ledger/data/repositories/bill_repository.dart';
import 'package:chengtuan_ledger/sync/convert/convert_contracts.dart';
import 'package:chengtuan_ledger/sync/convert/p2p_convert_port.dart';
import 'package:chengtuan_ledger/sync/server_account.dart';
import 'package:chengtuan_ledger/sync/server_backend.dart';
import 'package:chengtuan_ledger/sync/sync_api.dart';
import 'package:chengtuan_ledger/sync/sync_backend.dart';
import 'package:chengtuan_ledger/sync/sync_models.dart';
import 'package:chengtuan_ledger/sync/sync_service.dart';
import 'package:drift/drift.dart' show Value;
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import 'ledger_test_storage.dart';
import 'sync_test_helpers.dart' show FakeSyncApiClient, FakeSyncBackend, sha256Hex;

export 'sync_test_helpers.dart' show AttachForTest;

/// 服务器上的一本账，规则和 server/ledger.go 一致。
class ServerBook extends FakeSyncBackend {
  ServerBook(String uuid, String name)
    : super(ledgerUuid: uuid, ledgerName: name, seedDefaultUsers: false);

  /// 账号 → 这本账里的成员编号。
  final Map<String, String> members = {};

  void addMember(String username, String display) {
    final uuid = 'member-$username-$ledgerUuid';
    final slot = members.length;
    members[username] = uuid;
    records[uuid] = _stored(
      SyncRecord(
        table: 'members',
        uuid: uuid,
        rev: 1,
        updatedAt: DateTime.now().toUtc().toIso8601String(),
        deviceId: 'server',
        data: {'name': display, 'color_slot': slot, 'ledger_uuid': ledgerUuid},
      ),
    );
  }

  dynamic _stored(SyncRecord r) {
    push([r]);
    return records[r.uuid];
  }
}

/// 一台可以有很多账号、很多账本的服务器。
class ConvertServer implements SyncApiFactory {
  final Map<String, ServerBook> books = {};
  final Map<String, String> passwords = {};

  /// 账号 → 当前账本。
  final Map<String, String> active = {};
  final Map<String, String> tokens = {};
  final Map<String, String> invites = {};

  /// 每次请求前调用；抛异常就是这次请求失败。
  Future<void> Function(String call)? onCall;
  final List<String> calls = [];
  int _next = 0;

  /// 每页条数，调小就会分成很多页。
  int pageSize = 500;

  /// 旧服务端：不认请求里的账本编号。
  bool old = false;

  ServerBook account(String username, {String password = 'pass', String book = '家'}) {
    passwords[username] = password;
    return _newBook(username, book);
  }

  ServerBook _newBook(String username, String name) {
    final uuid = 'book-${++_next}';
    final book = books[uuid] = ServerBook(uuid, name)..addMember(username, username);
    active[username] = uuid;
    return book;
  }

  /// 已经登录好的账号，转化时用。
  ServerTarget target(String username, {String url = 'http://127.0.0.1:1', String ledgerName = '新家'}) {
    final token = 'tok-secret-$username-${++_next}';
    tokens[token] = username;
    return ServerTarget(
      account: ServerCredentials(
        serverUrl: url,
        token: token,
        userUuid: 'user-$username',
        username: username,
        displayName: username,
      ),
      ledgerName: ledgerName,
    );
  }

  @override
  SyncApiClient create({required String baseUrl, String? token}) => _Client(this, baseUrl, token);
}

class _Client extends FakeSyncApiClient implements LedgerScopedApi {
  _Client(this.server, String baseUrl, String? token)
    : super(backend: FakeSyncBackend(seedDefaultUsers: false), baseUrl: baseUrl, token: token);

  final ConvertServer server;
  @override
  String? ledgerUuid;
  @override
  bool ledgerConfirmed = false;

  Future<String> _enter(String call) async {
    server.calls.add(call);
    await server.onCall?.call(call);
    final user = server.tokens[token];
    if (user == null) throw const SyncException('unauthorized', statusCode: 401);
    return user;
  }

  Future<ServerBook> _book(String call) async {
    final user = await _enter(call);
    final wanted = server.old ? null : ledgerUuid;
    final book = server.books[wanted ?? server.active[user]];
    if (book == null || !book.members.containsKey(user)) {
      throw const SyncException('not_member', statusCode: 403);
    }
    if (wanted != null) ledgerConfirmed = true;
    return book;
  }

  LedgerSession _session(String user, ServerBook book) => LedgerSession(
    username: user,
    display: user,
    memberUuid: book.members[user]!,
    ledgerUuid: book.ledgerUuid,
    ledgerName: book.ledgerName,
  );

  LoginResult _result(String user) {
    final book = server.books[server.active[user]]!;
    final token = 'tok-secret-$user-${++server._next}';
    server.tokens[token] = user;
    return LoginResult(
      token: token,
      userUuid: 'user-$user',
      username: user,
      display: user,
      memberUuid: book.members[user]!,
      ledgerUuid: book.ledgerUuid,
      ledgerName: book.ledgerName,
    );
  }

  @override
  Future<LoginResult> login({
    required String username,
    required String password,
    required String deviceId,
    required String deviceName,
  }) async {
    server.calls.add('login');
    await server.onCall?.call('login');
    if (server.passwords[username] != password) {
      throw const SyncException('invalid_credentials', statusCode: 401);
    }
    return _result(username);
  }

  @override
  Future<LoginResult> register({
    required String username,
    required String display,
    required String password,
    required String ledgerName,
    required String deviceId,
    required String deviceName,
    String inviteCode = '',
  }) async {
    server.calls.add('register');
    await server.onCall?.call('register');
    if (server.passwords.containsKey(username)) {
      throw const SyncException('username_taken', statusCode: 409);
    }
    server.account(username, password: password, book: ledgerName);
    return _result(username);
  }

  @override
  Future<void> logout() async => server.tokens.remove(token);

  @override
  Future<void> changePassword({required String oldPassword, required String newPassword}) async {
    final user = await _enter('password');
    if (server.passwords[user] != oldPassword) throw const SyncException('wrong_password', statusCode: 403);
    server.passwords[user] = newPassword;
    server.tokens.removeWhere((t, u) => u == user && t != token);
  }

  @override
  Future<void> deleteAccount({required String password}) async {
    final user = await _enter('delete');
    if (server.passwords[user] != password) throw const SyncException('wrong_password', statusCode: 403);
    server.passwords.remove(user);
    server.tokens.removeWhere((_, u) => u == user);
    server.books.removeWhere((_, b) => b.members.length == 1 && b.members.containsKey(user));
  }

  @override
  Future<List<LedgerSummary>> listLedgers() async {
    final user = await _enter('list');
    return [
      for (final b in server.books.values)
        if (b.members.containsKey(user))
          LedgerSummary(
            uuid: b.ledgerUuid,
            name: b.ledgerName,
            memberUuid: b.members[user]!,
            role: 'owner',
            memberCount: b.members.length,
            active: server.active[user] == b.ledgerUuid,
          ),
    ];
  }

  @override
  Future<LedgerSession> createLedger(String name) async {
    final user = await _enter('create');
    return _session(user, server._newBook(user, name));
  }

  @override
  Future<LedgerSession> switchLedger(String uuid) async {
    final user = await _enter('switch');
    server.active[user] = uuid;
    return _session(user, server.books[uuid]!);
  }

  @override
  Future<ShareLedgerResult> shareLedger() async {
    final book = await _book('share');
    server.invites['CODE-${book.ledgerUuid}'] = book.ledgerUuid;
    return ShareLedgerResult(code: 'CODE-${book.ledgerUuid}', ledgerUuid: book.ledgerUuid);
  }

  @override
  Future<LedgerSession> joinLedger(String code) async {
    final user = await _enter('join');
    final book = server.books[server.invites[code]];
    if (book == null) throw const SyncException('invalid_invite', statusCode: 404);
    book.addMember(user, user);
    server.active[user] = book.ledgerUuid;
    return _session(user, book);
  }

  @override
  Future<void> removeLedger(String uuid, {required bool leave}) async {
    final user = await _enter('remove');
    if (server.active[user] == uuid) throw const SyncException('ledger_active', statusCode: 409);
    server.books.remove(uuid);
  }

  @override
  Future<PushResult> push({required String deviceId, required List<SyncRecord> records}) async {
    final book = await _book('push');
    if (records.length > 500) throw const SyncException('too_many', statusCode: 400);
    // 和真服务器一样过一遍 JSON。
    return book.push([
      for (final r in records)
        SyncRecord.fromJson(jsonDecode(jsonEncode(r.toJson())) as Map<String, dynamic>),
    ]);
  }

  @override
  Future<PullResult> pull({required int since, int limit = 500}) async =>
      (await _book('pull')).pull(
        since: since,
        limit: limit < server.pageSize ? limit : server.pageSize,
      );

  static String _key(String sha, bool thumb) => thumb ? '$sha#thumb' : sha;

  @override
  Future<bool> blobExists(String sha256, {bool thumb = false}) async =>
      (await _book('head')).blobs.containsKey(_key(sha256, thumb));

  @override
  Future<Uint8List> getBlob(String sha256, {bool thumb = false}) async =>
      (await _book('get')).blobs[_key(sha256, thumb)] ??
      (throw const SyncException('not_found', statusCode: 404));

  @override
  Future<void> putBlob(String sha256, Uint8List bytes, {bool thumb = false}) async {
    final book = await _book('put');
    if (!thumb && sha256Hex(bytes) != sha256) {
      throw const SyncException('bad_sha', statusCode: 400);
    }
    book.blobs[_key(sha256, thumb)] = bytes;
  }
}

class AwaitableServerBackend extends ServerBackend {
  AwaitableServerBackend(super.service);
  final started = Completer<void>();

  @override
  Future<void> start() async {
    await super.start();
    started.complete();
  }
}

/// 代替真的直连后端：只记下启动、停止，能给出预先放好的原图。
class FakeP2pBackend extends ChangeNotifier implements SyncBackend {
  FakeP2pBackend(this.originals);

  final Map<String, Uint8List> originals;
  int starts = 0, stops = 0;

  @override
  LedgerMode get mode => LedgerMode.p2p;
  @override
  LedgerIdentity get identity => LedgerIdentity.local;
  @override
  SyncStatus get status => SyncStatus.off;
  @override
  Future<void> start() async => starts++;
  @override
  Future<void> stop() async => stops++;
  @override
  Future<void> syncNow() async {}
  @override
  void onForeground() {}
  @override
  void onBackground() {}
  @override
  Future<File?> fetchOriginal(String sha256, Directory into) async {
    final bytes = originals[sha256];
    if (bytes == null) return null;
    return File(p.join(into.path, 'x-$sha256'))..writeAsBytesSync(bytes);
  }
}

class FakeP2pPort implements P2pConvertPort {
  List<String> unsynced = const [];
  Future<void> Function(String call)? onCall;
  final List<String> calls = [];

  Future<void> _call(String name) async {
    calls.add(name);
    await onCall?.call(name);
  }

  @override
  Future<List<String>> syncAll(String localId) async {
    await _call('syncAll');
    return unsynced;
  }

  @override
  Future<void> notifyMoved(
    String localId, {
    required String serverUrl,
    required String ledgerUuid,
    required String inviteCode,
  }) => _call('moved $serverUrl $ledgerUuid $inviteCode');

  @override
  Future<void> leave(String localId) => _call('leave');
}

/// 一部手机：临时目录里的真数据库文件 + 假的直连。
class Phone {
  Phone(this.root, this.prefs, this.server, {this.originals = const {}});

  final Directory root;
  final SharedPreferences prefs;
  final ConvertServer server;
  final Map<String, Uint8List> originals;
  late DriftLedgerManager manager;

  /// 手机登录的账号；放进来后重新 [open] 才生效。
  ServerAccount? account;

  static Future<Phone> boot(
    ConvertServer server, {
    Directory? root,
    Map<String, Uint8List>? originals,
    String device = 'dev-1',
  }) async {
    if (root == null) {
      root = await Directory.systemTemp.createTemp('ledger_convert_');
      SharedPreferences.setMockInitialValues({'device.id': device});
    }
    final phone = Phone(root, await SharedPreferences.getInstance(), server, originals: originals ?? {});
    await phone.open();
    await phone.ready();
    return phone;
  }

  Future<void> open() async => manager = await bootstrapLedgers(
    prefs: prefs,
    storage: TestStorage(root),
    backendFactory: (r, mode) => mode == LedgerMode.p2p
        ? FakeP2pBackend(originals)
        : AwaitableServerBackend(
            SyncService(
              db: r.db,
              mediaStore: r.mediaStore,
              prefs: LedgerPreferences.scope(prefs, r.localId),
              account: account,
              apiFactory: server,
              enableAutoTriggers: false,
            ),
          ),
  );

  Future<void> restart() async {
    await manager.close();
    await open();
    await ready();
  }

  /// 等同步服务读完登录信息；账本管理启动后端时不会等它。
  Future<void> ready() async {
    final backend = manager.active.backend;
    if (backend is AwaitableServerBackend && ledger.writable) await backend.started.future;
  }

  AppDatabase get db => manager.active.db;
  LocalLedger get ledger => manager.ledgers.firstWhere((l) => l.localId == manager.active.localId);
  SyncService get service => (manager.active.backend as ServerBackend).service;

  /// 此刻被杀时磁盘上的样子，复制到另一个新目录。
  Directory freeze() {
    final copy = Directory.systemTemp.createTempSync('ledger_convert_kill_');
    for (final e in root.listSync(recursive: true)) {
      final to = p.join(copy.path, p.relative(e.path, from: root.path));
      if (e is Directory) Directory(to).createSync(recursive: true);
    }
    for (final e in root.listSync(recursive: true)) {
      if (e is File) e.copySync(p.join(copy.path, p.relative(e.path, from: root.path)));
    }
    return copy;
  }

  Future<void> dispose() async {
    await manager.close();
    await root.delete(recursive: true);
  }
}

final photo = File('assets/demo/demo_1.png').readAsBytesSync();
final photo2 = File('assets/demo/demo_2.png').readAsBytesSync();

/// 往当前账本里记一套有代表性的数据：两位成员、分类标签、账单、图片、退款、周期、规则、删除记录。
Future<void> fillLedger(Phone phone) async {
  final db = phone.db;
  final now = DateTime(2026, 12, 1);
  final ledger = (await db.select(db.ledgers).get()).single;
  final category = (await db.select(db.categories).get()).first;
  if ((await db.select(db.members).get()).where((m) => m.deletedAt == null).length < 2) {
    await db.into(db.members).insert(
      MembersCompanion.insert(
        uuid: 'member-other',
        ledgerId: ledger.id,
        name: '另一位',
        createdAt: now,
        updatedAt: now,
      ),
    );
  }
  final members = (await db.select(db.members).get()).where((m) => m.deletedAt == null).toList();
  final bills = BillRepository(db);
  final ids = <int>[];
  for (var i = 0; i < 4; i++) {
    ids.add(
      await bills.createBill(
        ledgerId: ledger.id,
        type: BillType.expense,
        amountCents: 1000 + i,
        categoryId: category.id,
        occurredAt: DateTime(2026, 12, 2 + i, 12),
        merchant: '店$i',
        memberId: members[i % 2].id,
      ),
    );
  }
  for (final (i, bytes) in [photo, photo2].indexed) {
    final stored = await phone.manager.active.mediaStore.importBytes(
      bytes,
      extension: '.png',
      kind: 'bill',
    );
    await AttachmentRepository(db).addAttachments(
      ownerType: AttachmentOwnerType.bill,
      ownerId: ids[i],
      items: [
        NewAttachment(
          sha256: stored.sha256,
          originalPath: stored.originalPath,
          thumbPath: stored.thumbPath,
          width: stored.width,
          height: stored.height,
          kind: 'bill',
        ),
      ],
    );
  }
  await db.into(db.recurringRules).insert(
    RecurringRulesCompanion.insert(
      uuid: 'rule-1',
      ledgerId: ledger.id,
      frequency: RecurringFrequency.yearly,
      startDate: DateTime(2030),
      type: BillType.expense,
      amount: 100,
      memberId: Value(members.first.id),
      createdAt: now,
      updatedAt: now,
    ),
  );
  final owner = phone.ledger.mode == LedgerMode.server ? phone.service.username! : '';
  await db.into(db.aiRules).insert(
    AiRulesCompanion.insert(
      uuid: 'ai-rule-1',
      ledgerId: ledger.id,
      ruleText: '奶茶记到餐饮',
      ownerUsername: Value(owner),
      createdAt: now,
      updatedAt: now,
    ),
  );
  await bills.softDeleteBill(ids.last);
}

const _volatileMeta = {'last_sync_at', 'since_seq', 'server_url', 'last_username'};

/// 整个库逐行的内容，用来判断「和原来一样」。
///
/// 服务器来源开始前会先同步一次，[lenient] 时不比较同步进度。
Future<Map<String, List<String>>> dumpLedger(AppDatabase db, {bool lenient = false}) async {
  final out = <String, List<String>>{};
  for (final t in db.allTables) {
    final name = t.actualTableName;
    final rows = await db.customSelect('SELECT * FROM "$name"').get();
    out[name] = [
      for (final r in rows)
        if (!(lenient && name == 'sync_meta' && _volatileMeta.contains(r.data['key'])))
          jsonEncode(r.data),
    ]..sort();
  }
  return out;
}

Future<Map<String, String>> metaOf(AppDatabase db) async => {
  for (final m in await db.select(db.syncMeta).get()) m.key: m.value,
};
