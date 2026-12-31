import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:drift/native.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:chengtuan_ledger/data/database/app_database.dart';
import 'package:chengtuan_ledger/data/database/tables.dart';
import 'package:chengtuan_ledger/data/media/media_store.dart';
import 'package:chengtuan_ledger/data/repositories/attachment_repository.dart';
import 'package:chengtuan_ledger/data/repositories/bill_repository.dart';
import 'package:chengtuan_ledger/data/repositories/member_repository.dart';
import 'package:chengtuan_ledger/data/seed/seed_data.dart';
import 'package:chengtuan_ledger/sync/server_account.dart';
import 'package:chengtuan_ledger/sync/sync_api.dart';
import 'package:chengtuan_ledger/sync/sync_models.dart';
import 'package:chengtuan_ledger/sync/sync_service.dart';

import 'p2p/p2p_test_helpers.dart' show MemorySecretStore;

class FakeUser {
  const FakeUser({
    required this.username,
    required this.password,
    required this.display,
    required this.memberUuid,
    required this.userUuid,
  });

  final String username;
  final String password;
  final String display;
  final String memberUuid;
  final String userUuid;
}

class FakeStoredRecord {
  FakeStoredRecord(this.record, this.seq);

  SyncRecord record;
  int seq;
}

/// 内存版同步服务端：按协议实现 LWW、seq、token 与 blob 校验。
class FakeSyncBackend {
  FakeSyncBackend({
    this.ledgerUuid = 'ledger-home',
    this.ledgerName = 'home',
    bool seedDefaultUsers = true,
  }) {
    if (seedDefaultUsers) {
      addUser(
        username: 'demo',
        password: 'demo-pass',
        display: 'Demo',
        memberUuid: 'member-demo',
        userUuid: 'user-demo',
      );
      addUser(
        username: 'xiaotuan',
        password: 'tt-pass',
        display: '小团',
        memberUuid: 'member-xiaotuan',
        userUuid: 'user-xiaotuan',
      );
    }
  }

  final String ledgerUuid;
  final String ledgerName;

  /// 账本管理页用的假列表，以及删除 / 退出的记录。
  final List<LedgerSummary> ledgers = [];
  final List<(String, bool)> removedLedgers = [];
  SyncException? removeLedgerError;
  SyncException? listError;
  bool online = true;
  int seq = 0;
  int tokenCounter = 0;
  int loginCalls = 0;
  int pushCalls = 0;
  int pullCalls = 0;
  int blobPutCalls = 0;
  Future<void> Function()? beforeBlobPut;

  /// 数据库代号；[restore] 之后会换，和真服务器从备份恢复一样。
  String epoch = 'epoch-1';

  /// 下一次推送在服务端收下之前先跑一遍，模拟「上传途中又改了账」。
  Future<void> Function()? duringPush;

  /// 这台服务器还不认识的表。和真服务端一样，一批里有一条就整批退回。
  Set<String> unknownTables = {};

  /// 一页最多给几条；第几次拉取时断网。
  int? pageLimit;
  int? failPullAt;

  (int, Map<String, FakeStoredRecord>) snapshot() =>
      (seq, {for (final e in records.entries) e.key: FakeStoredRecord(e.value.record, e.value.seq)});

  void restore((int, Map<String, FakeStoredRecord>) from) {
    seq = from.$1;
    records
      ..clear()
      ..addAll(from.$2);
    epoch = '$epoch+restored';
  }

  /// 公开服务的说明和额度；默认没有。
  ServerPlan plan = ServerPlan.none;

  /// 账号自助：设备列表、收到过的请求、要抛的错误。
  final List<AccountDevice> devices = [];
  final List<String> managed = [];
  SyncException? manageError;
  Future<void> manage(String call) async {
    _ensureOnline();
    if (manageError case final error?) throw error;
    managed.add(call);
  }

  /// 注册要填的邀请码；null 表示不用邀请码。
  String? registerInvite;

  /// 服务端收下推送之后做点什么（比如断网）。
  void Function()? afterPush;

  /// 图片空间满了：新图片一律拒收。
  bool storageFull = false;
  int blobGetCalls = 0;

  final Map<String, FakeUser> users = {};
  final Map<String, String> tokens = {};
  final Map<String, FakeStoredRecord> records = {};
  final Map<String, Uint8List> blobs = {};

  void addUser({
    required String username,
    required String password,
    required String display,
    required String memberUuid,
    required String userUuid,
  }) {
    final user = FakeUser(
      username: username,
      password: password,
      display: display,
      memberUuid: memberUuid,
      userUuid: userUuid,
    );
    users[username] = user;
    final slot = users.length - 1;
    // 模拟 `ledgerd user add`：同时写入一条 members 记录并分配 seq。
    final record = SyncRecord(
      table: 'members',
      uuid: memberUuid,
      rev: 1,
      updatedAt: '2026-12-01T00:00:00.000Z',
      deviceId: 'server',
      data: {
        'created_at': '2026-12-01T00:00:00.000Z',
        'ledger_uuid': ledgerUuid,
        'name': display,
        'color_slot': slot,
        'sort_order': slot,
        'is_default': false,
      },
    );
    records[record.uuid] = FakeStoredRecord(record, ++seq);
  }

  void _ensureOnline() {
    if (!online) throw const SyncOfflineException('家庭服务器不可用');
  }

  LoginResult login({
    required String username,
    required String password,
    required String deviceId,
  }) {
    _ensureOnline();
    loginCalls++;
    final user = users[username];
    if (user == null || user.password != password) {
      throw const SyncException('用户名或密码不正确', statusCode: 401);
    }
    final token = 'tok-${++tokenCounter}-$username-$deviceId';
    tokens[token] = username;
    return LoginResult(
      token: token,
      userUuid: user.userUuid,
      username: user.username,
      display: user.display,
      memberUuid: user.memberUuid,
      ledgerUuid: ledgerUuid,
      ledgerName: ledgerName,
    );
  }

  PushResult push(List<SyncRecord> incoming) {
    _ensureOnline();
    pushCalls++;
    if (incoming.any((r) => unknownTables.contains(r.table))) {
      throw const SyncException('invalid_record', statusCode: 400);
    }
    final accepted = <String>[];
    final rejected = <SyncRecord>[];
    for (final record in incoming) {
      final existing = records[record.uuid];
      if (existing == null) {
        records[record.uuid] = FakeStoredRecord(record, ++seq);
        accepted.add(record.uuid);
        continue;
      }
      var cmp = record.updatedAt.compareTo(existing.record.updatedAt);
      if (cmp == 0) cmp = record.deviceId.compareTo(existing.record.deviceId);
      // 时间只到秒：同一台设备同一秒里的下一次修改靠 rev 分先后。
      if (cmp == 0) cmp = record.rev > existing.record.rev ? 1 : 0;
      if (cmp > 0) {
        records[record.uuid] = FakeStoredRecord(record, ++seq);
        accepted.add(record.uuid);
      } else if (cmp == 0) {
        // 完全相同视为重复，幂等接受。
        accepted.add(record.uuid);
      } else {
        rejected.add(existing.record);
      }
    }
    return PushResult(
      accepted: accepted,
      rejected: rejected,
      serverSeq: seq,
    );
  }

  PullResult pull({required int since, int limit = 500}) {
    _ensureOnline();
    pullCalls++;
    final entries = records.values.where((e) => e.seq > since).toList()
      ..sort((a, b) => a.seq.compareTo(b.seq));
    if (pullCalls == failPullAt) throw const SyncOfflineException('断网');
    final page = entries.take(pageLimit ?? limit).toList();
    final hasMore = entries.length > page.length;
    final nextSince = page.isEmpty ? since : page.last.seq;
    return PullResult(
      records: [
        for (final entry in page)
          PulledRecord(record: entry.record, seq: entry.seq),
      ],
      nextSince: nextSince,
      hasMore: hasMore,
      epoch: epoch,
    );
  }

  Map<String, dynamic> recordMap() => {
        for (final entry in records.entries) entry.key: entry.value.record,
      };

  List<SyncRecord> recordsForTable(String table) => [
        for (final entry in records.values)
          if (entry.record.table == table) entry.record,
      ];

  String _blobKey(String sha, bool thumb) => thumb ? '$sha#thumb' : sha;
}

class FakeSyncApiFactory implements SyncApiFactory {
  FakeSyncApiFactory(this.backend);

  final FakeSyncBackend backend;
  int createCalls = 0;

  @override
  SyncApiClient create({required String baseUrl, String? token}) {
    createCalls++;
    return FakeSyncApiClient(backend: backend, baseUrl: baseUrl, token: token);
  }
}

class FakeSyncApiClient implements SyncApiClient {
  FakeSyncApiClient({
    required this.backend,
    required this.baseUrl,
    this.token,
  });

  final FakeSyncBackend backend;
  final String baseUrl;
  final String? token;

  FakeUser _requireUser() {
    backend._ensureOnline();
    final name = backend.tokens[token];
    final user = name == null ? null : backend.users[name];
    if (user == null) {
      throw const SyncException('unauthorized', statusCode: 401);
    }
    return user;
  }

  @override
  Future<LoginResult> login({
    required String username,
    required String password,
    required String deviceId,
    required String deviceName,
  }) async {
    return backend.login(
      username: username,
      password: password,
      deviceId: deviceId,
    );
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
    backend._ensureOnline();
    final need = backend.registerInvite;
    if (need != null && inviteCode.isEmpty) throw const SyncException('invite_required', statusCode: 403);
    if (need != null && inviteCode != need) throw const SyncException('invalid_invite', statusCode: 403);
    if (backend.users.containsKey(username)) throw const SyncException('username_taken', statusCode: 409);
    backend.addUser(
      username: username,
      password: password,
      display: display,
      memberUuid: 'member-$username',
      userUuid: 'user-$username',
    );
    return backend.login(username: username, password: password, deviceId: deviceId);
  }

  @override
  Future<void> logout() async => backend.tokens.remove(token);

  @override
  Future<void> changePassword({required String oldPassword, required String newPassword}) =>
      backend.manage('password $oldPassword $newPassword');

  @override
  Future<List<AccountDevice>> accountDevices() async {
    await backend.manage('devices');
    return List.of(backend.devices);
  }

  @override
  Future<void> revokeDevice(int id) async {
    await backend.manage('revoke $id');
    backend.devices.removeWhere((d) => d.id == id);
  }

  @override
  Future<void> deleteAccount({required String password}) => backend.manage('delete $password');

  @override
  Future<List<LedgerSummary>> listLedgers() async {
    if (backend.listError case final error?) throw error;
    return List.of(backend.ledgers);
  }

  @override
  Future<LedgerSession> createLedger(String name) async =>
      throw UnsupportedError('createLedger not implemented in fake');

  @override
  Future<LedgerSession> switchLedger(String ledgerUuid) async =>
      throw UnsupportedError('switchLedger not implemented in fake');

  @override
  Future<ShareLedgerResult> shareLedger() async =>
      throw UnsupportedError('shareLedger not implemented in fake');

  @override
  Future<LedgerSession> joinLedger(String code) async =>
      throw UnsupportedError('joinLedger not implemented in fake');

  @override
  Future<void> removeLedger(String ledgerUuid, {required bool leave}) async {
    final error = backend.removeLedgerError;
    if (error != null) throw error;
    backend.removedLedgers.add((ledgerUuid, leave));
    backend.ledgers.removeWhere((l) => l.uuid == ledgerUuid);
  }

  @override
  Future<PushResult> push({
    required String deviceId,
    required List<SyncRecord> records,
  }) async {
    _requireUser();
    final during = backend.duringPush;
    backend.duringPush = null;
    await during?.call();
    final result = backend.push(records);
    backend.afterPush?.call();
    return result;
  }

  @override
  Future<PullResult> pull({required int since, int limit = 500}) async {
    _requireUser();
    return backend.pull(since: since, limit: limit);
  }

  @override
  Future<bool> blobExists(String sha256, {bool thumb = false}) async {
    _requireUser();
    return backend.blobs.containsKey(backend._blobKey(sha256, thumb));
  }

  @override
  Future<Uint8List> getBlob(String sha256, {bool thumb = false}) async {
    _requireUser();
    backend.blobGetCalls++;
    final bytes = backend.blobs[backend._blobKey(sha256, thumb)];
    if (bytes == null) {
      throw const SyncException('blob not found', statusCode: 404);
    }
    return bytes;
  }

  @override
  Future<ServerPlan> serverPlan() async {
    backend._ensureOnline();
    return backend.plan;
  }

  @override
  Future<void> putBlob(String sha256, Uint8List bytes, {bool thumb = false}) async {
    _requireUser();
    backend.blobPutCalls++;
    if (backend.beforeBlobPut case final hook?) await hook();
    if (backend.storageFull && !backend.blobs.containsKey(backend._blobKey(sha256, thumb))) {
      throw const SyncException(storageQuotaExceeded, statusCode: 403);
    }
    if (!thumb) {
      final digest = sha256Hex(bytes);
      if (digest != sha256) {
        throw const SyncException('sha256 校验失败', statusCode: 400);
      }
    }
    backend.blobs[backend._blobKey(sha256, thumb)] = Uint8List.fromList(bytes);
  }

  @override
  void close() {}
}

/// 已经登录好的账号；[user] 为 null 时没登录。
Future<ServerAccount> testAccount(
  SyncApiFactory api, {
  String? user = 'demo',
  String password = 'demo-pass',
  SharedPreferences? prefs,
}) async {
  if (prefs == null) {
    SharedPreferences.setMockInitialValues({});
    prefs = await SharedPreferences.getInstance();
  }
  final account = ServerAccount(prefs: prefs, secrets: MemorySecretStore(), apiFactory: api);
  if (user != null) {
    await account.signIn(serverUrl: 'https://ledger.test', username: user, password: password);
  }
  return account;
}

/// 登录并把这本账接到账号的当前账本，省得每个测试都走一遍账号页和上传。
extension AttachForTest on SyncService {
  Future<void> login({required String serverUrl, required String username, required String password}) async {
    final url = normalizeServerUrl(serverUrl);
    final client = apiFactory.create(baseUrl: url);
    final LoginResult r;
    try {
      r = await client.login(username: username, password: password, deviceId: db.deviceId, deviceName: 'test');
    } finally {
      client.close();
    }
    await init();
    await attach(
      ServerCredentials(
        serverUrl: url,
        token: r.token,
        userUuid: r.userUuid,
        username: r.username,
        displayName: r.display,
      ),
      LedgerSession(
        username: r.username,
        display: r.display,
        memberUuid: r.memberUuid,
        ledgerUuid: r.ledgerUuid,
        ledgerName: r.ledgerName,
      ),
    );
  }

  /// 用这本账自己的登录信息操作服务器上的账本。
  RemoteLedgers? get remoteForTest => !loggedIn
      ? null
      : RemoteLedgers(
          credentials: ServerCredentials(
            serverUrl: serverUrl,
            token: accessToken!,
            userUuid: userUuid ?? '',
            username: username ?? '',
            displayName: displayName ?? '',
          ),
          apiFactory: apiFactory,
        );
}

String sha256Hex(List<int> bytes) => sha256.convert(bytes).toString();

class TestDevice {
  TestDevice({
    required this.name,
    required this.dir,
    required this.store,
    required this.db,
    required this.service,
    required this.factory,
  });

  final String name;
  final Directory dir;
  final MediaStore store;
  final AppDatabase db;
  final SyncService service;
  final FakeSyncApiFactory factory;

  Future<void> dispose() async {
    service.dispose();
    await db.close();
    if (dir.existsSync()) {
      try {
        dir.deleteSync(recursive: true);
      } catch (_) {}
    }
  }
}

Future<TestDevice> createTestDevice(
  FakeSyncBackend backend,
  String name, {
  bool enableAutoTriggers = false,
  Duration debounceDuration = const Duration(seconds: 3),
  Duration periodicInterval = const Duration(minutes: 15),
  Duration retryDelay = const Duration(seconds: 15),
}) async {
  final dir = await Directory.systemTemp.createTemp('chengtuan_sync_${name}_');
  final store = MediaStore(Directory('${dir.path}/support'));
  await store.ensureDirectories();
  final db = AppDatabase(NativeDatabase.memory(), deviceId: 'device-$name');
  await seedIfNeeded(db, now: DateTime(2026, 12, 1));
  SharedPreferences.setMockInitialValues({});
  final prefs = await SharedPreferences.getInstance();
  final factory = FakeSyncApiFactory(backend);
  final service = SyncService(
    db: db,
    mediaStore: store,
    prefs: prefs,
    apiFactory: factory,
    enableAutoTriggers: enableAutoTriggers,
    debounceDuration: debounceDuration,
    periodicInterval: periodicInterval,
    retryDelay: retryDelay,
  );
  await service.init();
  return TestDevice(
    name: name,
    dir: dir,
    store: store,
    db: db,
    service: service,
    factory: factory,
  );
}

Future<List<Bill>> activeBills(TestDevice device) async {
  final rows = await device.db.select(device.db.bills).get();
  return rows.where((b) => b.deletedAt == null).toList();
}

Future<List<Member>> activeMembers(TestDevice device) async {
  final rows = await MemberRepository(device.db).getMembers();
  return rows;
}

Future<int?> myMemberId(TestDevice device) async {
  final uuid = device.service.memberUuid;
  if (uuid == null) return null;
  final members = await activeMembers(device);
  for (final m in members) {
    if (m.uuid == uuid) return m.id;
  }
  return null;
}

Future<int> addTestBill(
  TestDevice device, {
  required String merchant,
  required int amountCents,
  int attachmentCount = 1,
  int? memberId,
  String? note,
  BillType type = BillType.expense,
}) async {
  final ledger = (await device.db.select(device.db.ledgers).get()).first;
  final cats = await device.db.select(device.db.categories).get();
  final category = cats.firstWhere(
    (c) =>
        c.name == (type == BillType.income ? '工资' : '奶茶') &&
        c.readKindName == (type == BillType.income ? 'income' : 'expense'),
  );
  final billId = await BillRepository(device.db).createBill(
    ledgerId: ledger.id,
    type: type,
    amountCents: amountCents,
    categoryId: category.id,
    account: '微信支付',
    occurredAt: DateTime(2026, 12, 18, 12, 0),
    note: note ?? merchant,
    merchant: merchant,
    memberId: memberId,
  );
  if (attachmentCount > 0) {
    final repo = AttachmentRepository(device.db);
    final items = <NewAttachment>[];
    for (var i = 0; i < attachmentCount; i++) {
      final index = (amountCents + i) % 8 + 1;
      final bytes = File('assets/demo/demo_$index.png').readAsBytesSync();
      final stored = await device.store.importBytes(
        Uint8List.fromList(bytes),
        extension: '.png',
        kind: 'bill',
      );
      items.add(NewAttachment(
        sha256: stored.sha256,
        originalPath: stored.originalPath,
        thumbPath: stored.thumbPath,
        width: stored.width,
        height: stored.height,
        kind: 'bill',
      ));
    }
    await repo.addAttachments(
      ownerType: AttachmentOwnerType.bill,
      ownerId: billId,
      items: items,
    );
  }
  return billId;
}

extension on Category {
  String get readKindName => kind.name;
}

/// 同步到停下来为止（拉到新东西、还有待推送时它会自己接着跑一轮）。
Future<void> syncUntilIdle(TestDevice device) async {
  await device.service.syncNow();
  for (var i = 0; device.service.syncing; i++) {
    if (i == 500) throw StateError('同步停不下来');
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}
