import 'dart:convert';
import 'dart:math' as math;

import '../../data/database/app_database.dart';
import '../../data/ledgers/ledger_contracts.dart';
import '../../data/media/media_store.dart';
import '../sync_api.dart';
import '../sync_engine.dart';
import '../sync_models.dart';
import '../server_account.dart';
import '../sync_time.dart';
import 'convert_contracts.dart';
import 'ledger_images.dart';
import 'ledger_switch.dart';

/// 成员记录里的附加说明：这位成员在服务器上换成了哪个编号。
/// 其他设备转过来时靠它把旧编号的账单对上，见 `MovedLedger`。
const String replacedByKey = 'replaced_by';

/// 直连账本里被删掉的行，做成删除记录。本机可能早就没有内容了。
Future<List<SyncRecord>> deletedVersions(AppDatabase db) async {
  final out = <SyncRecord>[];
  for (final r in await db
      .customSelect('SELECT table_name, row_uuid, hlc FROM row_versions WHERE cl % 2 = 1')
      .get()) {
    final at = isoFromEpochSeconds(int.parse(r.read<String>('hlc').substring(0, 13)) ~/ 1000);
    out.add(
      SyncRecord(
        table: r.read<String>('table_name'),
        uuid: r.read<String>('row_uuid'),
        rev: 0,
        updatedAt: at,
        deviceId: db.deviceId,
        deletedAt: at,
      ),
    );
  }
  return out;
}

/// 把直连账本完整复制到服务器上的一本**新**账本，并从头拉回来核对。
///
/// 只读本机的库，任何时候失败都不影响本机；用户原来在服务器上的账本不读也不写。
class ServerCopy {
  ServerCopy({required this.runtime, required this.target, required this._factory})
    : _engine = SyncEngine(db: runtime.db, mediaStore: runtime.mediaStore),
      _switch = LedgerSwitch(runtime);

  final LedgerRuntime runtime;
  final ServerTarget target;
  final SyncApiFactory _factory;
  final SyncEngine _engine;
  final LedgerSwitch _switch;

  AppDatabase get _db => runtime.db;
  ServerCredentials get _login => target.account;
  String get _url => normalizeServerUrl(_login.serverUrl);

  late SyncApiClient _client;
  late LedgerSession _session;
  late String _oldMember;

  /// 新建账本前账号正在用的那本；删掉空账本前要先切回去。
  String? _previous;
  bool _created = false, _opened = false;

  /// 账本、「我」这两行换了编号，时间必须比服务器建的那条新。
  late int _stamp;
  int _seq = 0;
  int _since = 0;
  Map<String, SyncRecord> _records = {};
  final Map<String, SyncRecord> _sent = {};
  late String inviteCode;

  String get serverUrl => _url;
  String get ledgerUuid => _session.ledgerUuid;

  Future<void> open({required String memberUuid}) async {
    _oldMember = memberUuid;
    _client = _factory.create(baseUrl: _url, token: _login.token);
    _opened = true;
    final existing = await _client.listLedgers();
    _previous = existing.where((l) => l.active).firstOrNull?.uuid;
    _session = await _client.createLedger(target.ledgerName.trim());
    if (existing.any((l) => l.uuid == _session.ledgerUuid)) {
      throw const SyncException('服务器没有建出新的账本');
    }
    _created = true;
    if (_session.ledgerUuid.isEmpty || _session.memberUuid.isEmpty) {
      throw const SyncException('服务器响应不完整');
    }
    await _engine.metaSet(leftoverMetaKey, _session.ledgerName);
    await _checkEmpty();
  }

  /// 确认之后的读写都落在这本新账上，而且它是空的。
  Future<void> _checkEmpty() async {
    final client = _client;
    if (client case final LedgerScopedApi scoped) scoped.ledgerUuid = _session.ledgerUuid;
    final page = await client.pull(since: 0, limit: 500);
    if (client is LedgerScopedApi && !(client as LedgerScopedApi).ledgerConfirmed) {
      final ledgers = await client.listLedgers();
      if (!ledgers.any((l) => l.active && l.uuid == _session.ledgerUuid)) {
        throw const SyncException('服务器版本太旧，请先升级服务器再转化。');
      }
    }
    if (page.hasMore || page.records.any((r) => r.record.uuid != _session.memberUuid)) {
      throw const SyncException('服务器上的新账本不是空的，没有继续。');
    }
    var stamp = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    for (final r in page.records) {
      stamp = math.max(stamp, isoToEpochSeconds(r.record.updatedAt) + 1);
    }
    _stamp = stamp;
  }

  // ---------------------------------------------------------------------------
  // 上传
  // ---------------------------------------------------------------------------

  /// 上传全部记录，包括删除记录。再次调用只传变了的。
  Future<void> uploadRecords(void Function(int done, int total) onProgress) async {
    _seq = await _switch.versions.currentSeq();
    _records = {for (final r in await _export()) r.uuid: r};
    final pending = [
      for (final r in _records.values)
        if (_sent[r.uuid] == null || !_same(_sent[r.uuid]!, r)) r,
    ];
    onProgress(0, pending.length);
    for (var i = 0; i < pending.length; i += 500) {
      final batch = pending.sublist(i, math.min(i + 500, pending.length));
      final result = await _client.push(deviceId: _db.deviceId, records: batch);
      if (result.rejected.isNotEmpty || !result.accepted.toSet().containsAll(batch.map((r) => r.uuid))) {
        throw const ConvertException('服务器没有收下全部记录');
      }
      for (final r in batch) {
        _sent[r.uuid] = r;
      }
      onProgress(i + batch.length, pending.length);
    }
  }

  Future<List<SyncRecord>> _export() async {
    final out = <SyncRecord>[];
    for (final table in SyncEngine.tableOrder) {
      final uuids = [
        for (final r in await _db.customSelect('SELECT uuid FROM $table ORDER BY id').get())
          r.read<String>('uuid'),
      ];
      for (var i = 0; i < uuids.length; i += 500) {
        final rows = await _engine.exportRows([
          for (final u in uuids.sublist(i, math.min(i + 500, uuids.length))) (table, u),
        ]);
        for (final r in rows.values) {
          out.add(_translate(r));
        }
      }
    }
    // 本机只知道「删过」、没有内容的。
    final known = {for (final r in out) r.uuid};
    for (final r in await deletedVersions(_db)) {
      if (known.add(r.uuid)) out.add(r);
    }
    final at = isoFromEpochSeconds(_stamp);
    out.add(
      SyncRecord(
        table: 'members',
        uuid: _oldMember,
        rev: 1,
        updatedAt: at,
        deviceId: _db.deviceId,
        deletedAt: at,
        data: {replacedByKey: _session.memberUuid},
      ),
    );
    return out;
  }

  /// 换成服务器上的编号；其他成员、所有账单的编号都不变。
  SyncRecord _translate(SyncRecord r) {
    final isLedger = r.table == 'ledgers';
    final isMe = r.table == 'members' && r.uuid == _oldMember;
    final isMine = r.data['owner_username'] == _oldMember && !r.isDeleted;
    final moved = isLedger || isMe || isMine;
    final updated = isoToEpochSeconds(r.updatedAt);
    return SyncRecord(
      table: r.table,
      uuid: isLedger
          ? _session.ledgerUuid
          : isMe
          ? _session.memberUuid
          : r.uuid,
      rev: moved ? r.rev + 1 : r.rev,
      updatedAt: moved ? isoFromEpochSeconds(math.max(updated + 1, _stamp)) : r.updatedAt,
      deviceId: r.deviceId.isEmpty ? _db.deviceId : r.deviceId,
      deletedAt: r.deletedAt,
      data: {
        ...r.data,
        if (isLedger) 'name': target.ledgerName.trim(),
        if (r.data.containsKey('ledger_uuid')) 'ledger_uuid': _session.ledgerUuid,
        if (r.data['member_uuid'] == _oldMember) 'member_uuid': _session.memberUuid,
        // 「默认成员」指本机的我，每台手机自己定。
        if (r.table == 'members') 'is_default': false,
        if (isMine) 'owner_username': _username,
      },
    );
  }

  String get _username =>
      (_session.username.isEmpty ? _login.username : _session.username).trim();

  Future<void> uploadImages(void Function(int done, int total) onProgress) async {
    final images = await ledgerImages(runtime);
    for (final (i, image) in images.indexed) {
      onProgress(i, images.length);
      for (final (file, thumb) in [(image.original, false), (image.thumb, true)]) {
        if (file == null || !await file.exists()) continue;
        if (await _client.blobExists(image.sha, thumb: thumb)) continue;
        // 坏掉的原图和图标服务器按摘要拒收。跳过，文件原样留着；缩略图照传。
        if (!thumb && !await MediaStore.isIntact(file, image.sha)) continue;
        await _client.putBlob(image.sha, await file.readAsBytes(), thumb: thumb);
      }
    }
    onProgress(images.length, images.length);
  }

  // ---------------------------------------------------------------------------
  // 核对
  // ---------------------------------------------------------------------------

  Future<void> verify(void Function(int done, int total) onProgress) async {
    final expected = {..._records};
    final total = expected.length;
    var since = 0;
    while (true) {
      final page = await _client.pull(since: since, limit: 500);
      for (final r in page.records) {
        final want = expected.remove(r.record.uuid);
        if (want == null || !_same(want, r.record)) throw _mismatch;
      }
      onProgress(total - expected.length, total);
      final stuck = page.nextSince <= since;
      since = math.max(since, page.nextSince);
      if (!page.hasMore) break;
      if (stuck) throw _mismatch;
    }
    if (expected.isNotEmpty) throw _mismatch;
    _since = since;
    for (final image in await ledgerImages(runtime)) {
      for (final (file, thumb) in [(image.original, false), (image.thumb, true)]) {
        if (file == null || !await file.exists()) continue;
        if (await _client.blobExists(image.sha, thumb: thumb)) continue;
        // 上传时跳过的坏图，服务器上本来就没有。
        if (thumb || await MediaStore.isIntact(file, image.sha)) throw _mismatch;
      }
    }
    // 切换之后就不能失败了，要告诉其他设备的邀请码先拿到手。
    inviteCode = (await _client.shareLedger()).code;
    if (inviteCode.isEmpty) throw const SyncException('没有拿到邀请码');
  }

  static const _mismatch = ConvertException('从服务器拉回来核对时，内容对不上');

  static bool _same(SyncRecord a, SyncRecord b) =>
      a.table == b.table &&
      a.rev == b.rev &&
      a.isDeleted == b.isDeleted &&
      parseUtcIso(a.updatedAt) == parseUtcIso(b.updatedAt) &&
      _equal(jsonDecode(jsonEncode(a.data)), b.data);

  static bool _equal(Object? a, Object? b) {
    if (a is Map && b is Map) {
      return a.length == b.length && a.keys.every((k) => b.containsKey(k) && _equal(a[k], b[k]));
    }
    if (a is List && b is List) {
      return a.length == b.length && [for (var i = 0; i < a.length; i++) i].every((i) => _equal(a[i], b[i]));
    }
    return a == b;
  }

  /// 本机切换成服务器同步。上传之后本机又变了就返回 false，要重新上传核对。
  Future<bool> commit() => _switch.toServer(
    expectedSeq: _seq,
    ledger: _records[_session.ledgerUuid]!,
    me: _records[_session.memberUuid]!,
    oldMemberUuid: _oldMember,
    owners: _records.values.where((r) => !r.isDeleted && r.data['owner_username'] == _username),
    login: {
      'server_url': _url,
      'token': _login.token,
      'user_uuid': _login.userUuid,
      'username': _username,
      'display_name': _session.display.isEmpty ? _login.displayName : _session.display,
      'member_uuid': _session.memberUuid,
      'ledger_uuid': _session.ledgerUuid,
      'ledger_name': _session.ledgerName,
      'since_seq': '$_since',
    },
  );

  // ---------------------------------------------------------------------------
  // 收尾
  // ---------------------------------------------------------------------------

  /// 没转成：删掉刚建的空账本。返回没删掉的账本名；删掉了或没建过返回 null。
  Future<String?> discard() async {
    if (!_created) return null;
    try {
      final previous = _previous;
      // 账号里只有这一本时，服务器不允许删。
      if (previous == null || previous == _session.ledgerUuid) return _session.ledgerName;
      await _client.switchLedger(previous);
      await _client.removeLedger(_session.ledgerUuid, leave: false);
      await _engine.metaDelete(leftoverMetaKey);
      return null;
    } catch (_) {
      return _session.ledgerName;
    }
  }

  void close() {
    if (_opened) _client.close();
  }
}
