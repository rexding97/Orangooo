import 'package:drift/drift.dart';
import 'package:uuid/uuid.dart';

import '../../data/database/app_database.dart';
import '../../data/database/write_marks.dart';
import '../../data/ledgers/ledger_contracts.dart';
import '../../data/ledgers/ledger_manager.dart' show convertedMetaKey;
import '../sync_engine.dart';
import '../sync_models.dart';
import '../sync_time.dart';
import '../thumbnail_upgrader.dart';
import '../versions/drift_version_store.dart';
import 'convert_contracts.dart';
import 'ledger_snapshot.dart';

/// 直连后端存「我」是哪位成员、账本转去了哪里的键。
const String p2pMemberMetaKey = 'p2p_member_uuid';
const String p2pMovedMetaKey = 'p2p_moved';

/// 转成服务器失败、又没能删掉的空账本名称，放弃时要告诉用户。
const String leftoverMetaKey = 'convert_leftover';

/// 切换同步方式的最后一步。每个方法都是一个事务：要么整套换好，要么什么都没变。
class LedgerSwitch {
  LedgerSwitch(this.runtime)
    : engine = SyncEngine(db: runtime.db, mediaStore: runtime.mediaStore),
      versions = DriftVersionStore(db: runtime.db, mediaStore: runtime.mediaStore);

  final LedgerRuntime runtime;
  final SyncEngine engine;
  final DriftVersionStore versions;

  AppDatabase get db => runtime.db;

  static const _loginKeys = [
    'token',
    'user_uuid',
    'username',
    'display_name',
    'member_uuid',
    'ledger_uuid',
    'ledger_name',
    'since_seq',
    'last_sync_at',
    'sync_notice',
    'deferred_records',
    ThumbnailUpgrader.pendingUploadKey,
  ];

  /// [snapshot] 是扫码加入前的快照名；有它说明还没做完，之后可能要还原。
  Future<void> toP2p({
    required String memberUuid,
    required Iterable<String> oldOwners,
    String? snapshot,
  }) => _switch(LedgerMode.p2p, done: snapshot == null, () async {
    await _moveOwner(oldOwners, memberUuid);
    await _clearP2p();
    await versions.rebuildBaseline();
    await _checkBaseline();
    await db.customStatement('DELETE FROM sync_outbox');
    await _clearLogin();
    await engine.metaSet(p2pMemberMetaKey, memberUuid);
    if (snapshot != null) await engine.metaSet(LedgerSnapshot.metaKey, snapshot);
  });

  Future<void> toLocal({required Iterable<String> oldOwners}) =>
      _switch(LedgerMode.local, () async {
        await _moveOwner(oldOwners, '');
        // 只剩删除记录的行没有内容，留成墓碑，以后再转直连时不会被旧设备带回来。
        await db.customStatement(
          'INSERT OR IGNORE INTO sync_tombstones (table_name, row_uuid, deleted_at) '
          'SELECT table_name, row_uuid, CAST(substr(hlc, 1, 13) AS INTEGER) FROM row_versions v '
          'WHERE cl % 2 = 1 AND NOT (${_rowExists('v')})',
        );
        await _clearLogin();
      });

  /// 换新版后不再接回原来的同步：换一个账本编号当作单独的一本，
  /// 以后还能从服务器重新下载，或扫码加入原来那本，两份互不影响。
  Future<void> releaseHandoff({required Iterable<String> oldOwners}) => db.transaction(() async {
    await toLocal(oldOwners: oldOwners);
    await _clearP2p();
    await db.applyingRemote(() async {
      await db.customStatement("DELETE FROM sync_outbox WHERE table_name = 'ledgers'");
      await db.customStatement(
        'UPDATE ledgers SET uuid = ?, updated_at = ?, rev = rev + 1 WHERE deleted_at IS NULL',
        [const Uuid().v4(), DateTime.now().millisecondsSinceEpoch ~/ 1000],
      );
    });
    for (final key in const ['server_url', 'server_epoch', 'p2p_root_device', 'handoff_device_id', 'handoff_rebased', 'handoff_pending']) {
      await engine.metaDelete(key);
    }
    // 切换和登记在两个库里：登记前被杀，下次打开看到这个标记就会补上。
    await engine.metaSet('handoff_verified', '1');
  });

  /// 本机这份换成和服务器上刚核对过的一样。行的本地编号不变，
  /// 所以只改账本和「我」两行的 uuid，引用它们的账单自动跟着变。
  ///
  /// [owners] 是归属从成员换成用户名的 AI 规则、习惯和偏好。
  /// [expectedSeq] 是导出时的版本序号；对不上说明又收到了别人的改动，返回 false。
  Future<bool> toServer({
    required int expectedSeq,
    required SyncRecord ledger,
    required SyncRecord me,
    required String oldMemberUuid,
    required Iterable<SyncRecord> owners,
    required Map<String, String> login,
  }) async {
    if (await versions.currentSeq() != expectedSeq) return false;
    var changed = false;
    await _switch(LedgerMode.server, () async {
      if (await versions.currentSeq() != expectedSeq) {
        changed = true;
        throw const _Changed();
      }
      await db.customStatement(
        'UPDATE ledgers SET uuid = ?, name = ?, updated_at = ?, rev = ? WHERE deleted_at IS NULL',
        [ledger.uuid, ledger.data['name'], isoToEpochSeconds(ledger.updatedAt), ledger.rev],
      );
      await db.customStatement(
        'UPDATE members SET uuid = ?, updated_at = ?, rev = ? WHERE uuid = ?',
        [me.uuid, isoToEpochSeconds(me.updatedAt), me.rev, oldMemberUuid],
      );
      await db.customStatement(
        'UPDATE members SET is_default = (uuid = ?) WHERE deleted_at IS NULL',
        [me.uuid],
      );
      for (final r in owners) {
        await db.customStatement(
          'UPDATE ${SyncEngine.tableOrder.firstWhere((t) => t == r.table)} '
          'SET owner_username = ?, updated_at = ?, rev = ? WHERE uuid = ?',
          [r.data['owner_username'], isoToEpochSeconds(r.updatedAt), r.rev, r.uuid],
        );
      }
      await _clearP2p();
      await db.customStatement('DELETE FROM sync_outbox');
      await db.customStatement('DELETE FROM sync_tombstones');
      await _clearLogin();
      for (final MapEntry(:key, :value) in login.entries) {
        await engine.metaSet(key, value);
      }
      await engine.metaSet('last_username', login['username']!);
      await engine.metaDelete(leftoverMetaKey);
    }).catchError((_) {}, test: (e) => e is _Changed);
    return !changed;
  }

  /// 转成仅本机、移出名单之后，名单和版本都用不上了。
  Future<void> clearP2p() => db.transaction(_clearP2p);

  Future<void> _switch(LedgerMode mode, Future<void> Function() body, {bool done = true}) async {
    // 删掉的登录信息要从文件里抹掉，不能只是标记为空闲。
    await db.customStatement('PRAGMA secure_delete = ON');
    await db.applyingRemote(() async {
      await body();
      await engine.metaDelete(p2pMovedMetaKey);
      if (mode != LedgerMode.p2p) await engine.metaDelete(p2pMemberMetaKey);
      await engine.metaSet(syncModeMetaKey, mode.name);
      if (done) await engine.metaSet(convertedMetaKey, '1');
    });
    db.markTablesUpdated(db.allTables);
  }

  Future<void> _clearLogin() async {
    for (final key in _loginKeys) {
      await engine.metaDelete(key);
    }
  }

  Future<void> _clearP2p() async {
    for (final table in const [
      'row_versions',
      'p2p_clock',
      'p2p_cursors',
      'p2p_deferred',
      'p2p_devices',
      'p2p_membership_log',
    ]) {
      await db.customStatement('DELETE FROM $table');
    }
  }

  static String _rowExists(String v) => SyncEngine.tableOrder
      .map((t) => "$v.table_name = '$t' AND EXISTS (SELECT 1 FROM $t WHERE uuid = $v.row_uuid)")
      .join(' OR ');

  /// 每一行都必须有版本，漏掉的永远同步不到别的设备。
  Future<void> _checkBaseline() async {
    for (final table in SyncEngine.tableOrder) {
      final missing = await db.customSelect(
        'SELECT 1 FROM $table t WHERE NOT EXISTS (SELECT 1 FROM row_versions v '
        "WHERE v.table_name = '$table' AND v.row_uuid = t.uuid) LIMIT 1",
      ).get();
      if (missing.isNotEmpty) throw const ConvertException('核对没有通过，账本没有变化，请重试。');
    }
  }

  /// 「个人 AI 规则归谁」在三种方式下写法不同，换方式时一起换。
  Future<void> _moveOwner(Iterable<String> from, String to) async {
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    for (final owner in from.toSet()..remove(to)) {
      for (final (table, where) in [
        // 每人只有一份偏好。
        (
          'ai_profiles',
          ' AND NOT EXISTS (SELECT 1 FROM ai_profiles o '
              'WHERE o.owner_username = ?2 AND o.deleted_at IS NULL)',
        ),
        // 本机的规则不分你我，标了「全账本」的继续共用。
        ('ai_rules', owner.isEmpty ? " AND scope_type <> 'ledger'" : ''),
        ('ai_memories', ''),
      ]) {
        await db.customStatement(
          'UPDATE $table SET owner_username = ?2, updated_at = MAX(updated_at + 1, ?3), rev = rev + 1 '
          'WHERE owner_username = ?1 AND deleted_at IS NULL$where',
          [owner, to, now],
        );
      }
    }
  }

  /// 仅本机、直连时「我」是默认成员。
  Future<String> defaultMember() async {
    final saved = await engine.metaGet(p2pMemberMetaKey) ?? await engine.metaGet('member_uuid');
    final rows = await (db.select(db.members)
          ..where((m) => m.deletedAt.isNull())
          ..orderBy([
            (m) => OrderingTerm.desc(m.isDefault),
            (m) => OrderingTerm.asc(m.sortOrder),
            (m) => OrderingTerm.asc(m.id),
          ]))
        .get();
    if (rows.isEmpty) throw const ConvertException('账本里还没有成员，不能转化。');
    return rows.any((m) => m.uuid == saved) ? saved! : rows.first.uuid;
  }
}

class _Changed implements Exception {
  const _Changed();
}
