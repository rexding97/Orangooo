import 'dart:io';

import 'package:flutter/foundation.dart';

import '../../data/database/write_marks.dart';
import '../../data/ledgers/ledger_contracts.dart';
import '../../data/ledgers/ledger_manager.dart';
import '../sync_api.dart';
import '../sync_engine.dart';
import '../sync_models.dart';
import '../sync_time.dart';
import 'convert_contracts.dart';
import 'convert_errors.dart';
import 'ledger_images.dart';
import 'server_copy.dart' show deletedVersions, replacedByKey;

/// 「我是哪位成员」这一页要的内容。
@immutable
class MovedLedgerPlan {
  const MovedLedgerPlan({required this.members, this.suggested});

  /// 可以选的成员：uuid → 名字。已经被别人认领的不在里面。
  final Map<String, String> members;

  /// 在原来的直连账本里本机是谁；可能已经被别人认领，那时为 null。
  final String? suggested;
}

/// 直连账本被别人转到服务器之后，其他设备接着用。
///
/// 先用邀请码加入服务器账本（本机多出一本新的），再在这里把两本接上：
/// 自己以前记的账挂到服务器分配的新编号，没来得及同步的改动补传。原来那本只读不改。
class MovedLedger {
  MovedLedger({required this.manager, this.apiFactory = const HttpSyncApiFactory()});

  final DriftLedgerManager manager;
  final SyncApiFactory apiFactory;

  /// [oldId] 是原来的直连账本，[newId] 是刚加入的服务器账本。
  Future<MovedLedgerPlan> plan({required String oldId, required String newId}) =>
      guardConvert(() async {
        final s = await _open(oldId, newId);
        try {
          final members = {
            for (final r in s.old.values)
              if (r.table == 'members' && !r.isDeleted && s.claimable(r.uuid))
                r.uuid: '${r.data['name']}',
          };
          return MovedLedgerPlan(
            members: members,
            suggested: members.containsKey(s.oldMe) ? s.oldMe : null,
          );
        } finally {
          s.close();
        }
      }, '没能读取这本账，请重试。');

  /// [memberUuid] 是原来那本里的我；null 表示都不是，只补传改动。
  ///
  /// 可以重复执行：断网失败后再来一次即可。成功后界面把 [oldId] 归档。
  Future<void> claim({
    required String oldId,
    required String newId,
    required String? memberUuid,
  }) => guardConvert(() async {
    final s = await _open(oldId, newId);
    final written = <File>[];
    try {
      if (memberUuid != null && !s.claimable(memberUuid)) {
        throw const ConvertException('这位成员已经被别人选了，请重新选择。');
      }
      if (memberUuid != null) s.replaced[memberUuid] = s.me;
      final changed = s.changed(memberUuid);
      final images = {
        for (final r in changed)
          if (!r.isDeleted && r.table == 'attachments')
            r.data['sha256'] as String
          else if (!r.isDeleted && r.data['icon_type'] == 'custom')
            r.data['icon_ref'] as String,
      };
      await copyImages(s.from, s.to, images, written);
      try {
        await s.write(changed);
        if (memberUuid != null) await s.relink(memberUuid);
      } catch (_) {
        await removeImages(written);
        rethrow;
      }
      if (memberUuid != null) await s.retire(memberUuid);
    } finally {
      s.close();
    }
    // 传不完也没关系，已经在待上传里了。
    await s.to.backend.syncNow();
  }, '没有接上，请检查网络后重试。');

  Future<_Session> _open(String oldId, String newId) async {
    LocalLedger find(String id) =>
        manager.ledgers.where((l) => l.localId == id).firstOrNull ??
        (throw const ConvertException('本机没有这本账。'));
    final target = find(newId);
    if (oldId == newId || target.mode != LedgerMode.server || !target.writable) {
      throw const ConvertException('请先加入服务器上的账本。');
    }
    find(oldId);
    final session = _Session(await manager.open(oldId), await manager.open(newId));
    await session.load(apiFactory);
    return session;
  }
}

class _Session {
  _Session(this.from, this.to)
    : _old = SyncEngine(db: from.db, mediaStore: from.mediaStore),
      _new = SyncEngine(db: to.db, mediaStore: to.mediaStore);

  final LedgerRuntime from, to;
  final SyncEngine _old, _new;
  SyncApiClient? _client;

  /// 服务器分配给本机账号的成员编号、用户名。
  late final String me, _username, _ledgerUuid;
  String? oldMe;

  /// 旧成员 → 服务器上的新编号。
  final Map<String, String> replaced = {};
  final Map<String, SyncRecord> _server = {}, old = {};

  void close() => _client?.close();

  Future<void> load(SyncApiFactory factory) async {
    final url = await _new.metaGet('server_url') ?? '';
    final token = await _new.metaGet('token') ?? '';
    me = await _new.metaGet('member_uuid') ?? '';
    _username = (await _new.metaGet('username') ?? '').trim();
    _ledgerUuid = await _new.metaGet('ledger_uuid') ?? '';
    if (url.isEmpty || token.isEmpty || me.isEmpty || _ledgerUuid.isEmpty) {
      throw const ConvertException('服务器登录已过期，请重新登录后再试。');
    }
    final client = _client = factory.create(baseUrl: url, token: token);
    try {
      if (client case final LedgerScopedApi scoped) scoped.ledgerUuid = _ledgerUuid;
      // 从头拉：删除记录和成员换成了谁，本机的库里没有。
      var since = 0;
      while (true) {
        final page = await client.pull(since: since);
        for (final r in page.records) {
          _server[r.record.uuid] = r.record;
        }
        if (!page.hasMore || page.nextSince <= since) break;
        since = page.nextSince;
      }
      if (client is LedgerScopedApi && !(client as LedgerScopedApi).ledgerConfirmed) {
        final ledgers = await client.listLedgers();
        if (!ledgers.any((l) => l.active && l.uuid == _ledgerUuid)) {
          throw const SyncException('服务器正在使用另一本账本，请先在「我的账本」里切换过去。');
        }
      }
      for (final r in _server.values) {
        final to = r.data[replacedByKey];
        if (r.table == 'members' && r.isDeleted && to is String && to.isNotEmpty) {
          replaced[r.uuid] = to;
        }
      }
      for (final table in SyncEngine.tableOrder) {
        final rows = await from.db.customSelect('SELECT uuid FROM $table ORDER BY id').get();
        final records = await _old.exportRows([for (final r in rows) (table, r.read<String>('uuid'))]);
        for (final r in records.values) {
          old[r.uuid] = r;
        }
      }
      // 直接删掉的行（如账单上的标签）只剩版本，内容用服务器上的。
      for (final r in await deletedVersions(from.db)) {
        final there = _server[r.uuid];
        if (there == null || there.isDeleted || old.containsKey(r.uuid)) continue;
        old[r.uuid] = SyncRecord(
          table: r.table,
          uuid: r.uuid,
          rev: there.rev + 1,
          updatedAt: r.updatedAt,
          deviceId: r.deviceId,
          deletedAt: r.deletedAt,
          data: there.data,
        );
      }
      // 随便拿两本不相干的账来接，会把一本的内容全倒进另一本。
      final members = old.values.where((r) => r.table == 'members' && !r.isDeleted);
      if (replaced.isEmpty || !members.any((m) => _server.containsKey(m.uuid))) {
        throw const ConvertException('这两本不是同一本账，不能接上。');
      }
      oldMe = await _old.metaGet('p2p_member_uuid');
    } catch (_) {
      client.close();
      rethrow;
    }
  }

  /// 没被认领的，或者就是我自己认领的（上次没做完，或我的另一台手机做过）。
  bool claimable(String uuid) {
    final record = _server[uuid];
    if (record == null || record.table != 'members') return false;
    return record.isDeleted ? replaced[uuid] == me : uuid != me;
  }

  /// 本机改过、服务器上还没有的，换成服务器上的编号。
  List<SyncRecord> changed(String? mine) {
    final out = <SyncRecord>[];
    for (final r in old.values) {
      // 账本名、成员由转化的人定；换了编号的成员也不能再传旧的。
      if (r.table == 'ledgers' || r.table == 'members') continue;
      final there = _server[r.uuid];
      if (there == null ? r.isDeleted : !_newer(r, there)) continue;
      final owner = r.data['owner_username'];
      out.add(
        SyncRecord(
          table: r.table,
          uuid: r.uuid,
          rev: r.rev,
          updatedAt: r.updatedAt,
          deviceId: r.deviceId,
          deletedAt: r.deletedAt,
          data: {
            ...r.data,
            if (r.data.containsKey('ledger_uuid')) 'ledger_uuid': _ledgerUuid,
            if (r.data['member_uuid'] case final String m) 'member_uuid': replaced[m] ?? m,
            if (owner is String && owner.isNotEmpty && replaced[owner] == me)
              'owner_username': _username,
          },
        ),
      );
    }
    return out;
  }

  static bool _newer(SyncRecord a, SyncRecord b) =>
      parseUtcIso(a.updatedAt).isAfter(parseUtcIso(b.updatedAt));

  Future<void> write(List<SyncRecord> records) async {
    if (records.isEmpty) return;
    await to.db.applyingRemote(() async {
      for (final r in records) {
        final key = (r.table, r.uuid);
        final existing = (await _new.exportRows([key]))[key];
        // 加入之后又在新账本里改过的，以新的为准。
        if (existing != null && !_newer(r, existing)) continue;
        try {
          // 单独一条写不进去（例如同一分类两边各建了预算）不影响其他的。
          await to.db.transaction(() => _new.applyExact(r));
        } catch (_) {
          continue;
        }
        final now = (await _new.exportRows([key]))[key];
        if (now != null && now.updatedAt == r.updatedAt) await _new.enqueueOutbox(r.table, r.uuid);
      }
    });
    _new.notifyTables({for (final r in records) r.table});
  }

  /// 新账本里挂在旧编号上的，改挂到我现在的编号；当成一次普通修改上传。
  Future<void> relink(String oldMember) async {
    final db = to.db;
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    const bump = 'updated_at = MAX(updated_at + 1, ?3), rev = rev + 1';
    await db.transaction(() async {
      for (final table in const ['bills', 'recurring_rules', 'accounts']) {
        await db.customStatement(
          'UPDATE $table SET member_id = (SELECT id FROM members WHERE uuid = ?2), $bump '
          'WHERE member_id = (SELECT id FROM members WHERE uuid = ?1)',
          [oldMember, me, now],
        );
      }
      for (final table in const ['ai_profiles', 'ai_rules', 'ai_memories']) {
        // 每人只有一份偏好，在新账本里已经有了就不换。
        final once = table == 'ai_profiles'
            ? ' AND NOT EXISTS (SELECT 1 FROM ai_profiles o '
                  'WHERE o.owner_username = ?2 AND o.deleted_at IS NULL)'
            : '';
        await db.customStatement(
          'UPDATE $table SET owner_username = ?2, $bump WHERE owner_username = ?1$once',
          [oldMember, _username, now],
        );
      }
      // 名字和颜色沿用原来的，历史账单看起来不变。
      await db.customStatement(
        'UPDATE members SET name = o.name, color_slot = o.color_slot, $bump '
        'FROM (SELECT name, color_slot FROM members WHERE uuid = ?1 AND deleted_at IS NULL) AS o '
        'WHERE uuid = ?2',
        [oldMember, me, now],
      );
    });
    _new.notifyTables({
      'bills', 'recurring_rules', 'accounts', 'members', 'ai_profiles', 'ai_rules', 'ai_memories', //
    });
  }

  /// 旧编号作废，并记下换成了谁，其他设备补传时才对得上。
  Future<void> retire(String oldMember) async {
    final there = _server[oldMember]!;
    if (there.isDeleted) return;
    final before = isoToEpochSeconds(there.updatedAt);
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final at = isoFromEpochSeconds(now > before ? now : before + 1);
    final tombstone = SyncRecord(
      table: 'members',
      uuid: oldMember,
      rev: there.rev + 1,
      updatedAt: at,
      deviceId: to.db.deviceId,
      deletedAt: at,
      data: {replacedByKey: me},
    );
    final result = await _client!.push(deviceId: to.db.deviceId, records: [tombstone]);
    if (!result.accepted.contains(oldMember)) {
      throw const ConvertException('这位成员刚被别人改过，请重试。');
    }
    await _new.applyRemoteRecords([tombstone]);
    await _new.clearPendingFor([oldMember]);
  }
}
