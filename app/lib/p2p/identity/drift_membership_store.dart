import 'dart:convert';

import 'package:drift/drift.dart';

import '../../data/database/app_database.dart';
import '../p2p_contracts.dart';
import 'membership.dart';
import 'p2p_codec.dart';

/// 名单存在账本自己的数据库里：`p2p_membership_log` 是依据，`p2p_devices` 是推算结果。
class DriftMembershipStore implements MembershipStore {
  DriftMembershipStore(this._db);

  /// `sync_meta` 里记录创建者设备编号的键。
  static const String rootMetaKey = 'p2p_root_device';

  final AppDatabase _db;

  @override
  Future<({String? root, List<Map<String, dynamic>> ops})> load() async {
    final meta = await (_db.select(_db.syncMeta)..where((t) => t.key.equals(rootMetaKey)))
        .getSingleOrNull();
    final rows = await _db.select(_db.p2pMembershipLog).get();
    return (
      root: meta?.value,
      ops: [for (final row in rows) jsonDecode(row.opJson) as Map<String, dynamic>],
    );
  }

  @override
  Future<void> save({
    required String root,
    required List<MemberOp> added,
    required DeviceRoster roster,
    bool replace = false,
  }) =>
      _db.transaction(() async {
        if (replace) {
          await _db.delete(_db.p2pMembershipLog).go();
          await _db.delete(_db.p2pDevices).go();
        }
        await _db.into(_db.syncMeta).insertOnConflictUpdate(
              SyncMetaCompanion.insert(key: rootMetaKey, value: root),
            );
        for (final op in added) {
          await _db.into(_db.p2pMembershipLog).insert(
                P2pMembershipLogCompanion.insert(
                    opId: op.opId, opJson: jsonEncode(op.raw), tsMs: op.ts),
                mode: InsertMode.insertOrIgnore,
              );
        }
        for (final entry in roster.entries.values) {
          final status = entry.active ? 'active' : 'removed';
          await _db.into(_db.p2pDevices).insert(
                P2pDevicesCompanion.insert(
                  deviceId: entry.deviceId,
                  pubkey: b64Encode(entry.publicKey),
                  name: entry.name,
                  memberUuid: entry.memberUuid,
                  status: status,
                ),
                // 只更新名单相关的列，最后同步时间等保持不动。
                onConflict: DoUpdate((_) => P2pDevicesCompanion(
                      name: Value(entry.name),
                      memberUuid: Value(entry.memberUuid),
                      status: Value(status),
                    )),
              );
        }
      });

  /// 记录与某台设备的最近一次结果；[error] 为空表示成功。
  Future<void> recordResult(String deviceId, DateTime at, {P2pErrorCode? error}) =>
      (_db.update(_db.p2pDevices)..where((t) => t.deviceId.equals(deviceId))).write(
        P2pDevicesCompanion(
          lastSeenMs: error == null ? Value(at.millisecondsSinceEpoch) : const Value.absent(),
          lastSyncMs: error == null ? Value(at.millisecondsSinceEpoch) : const Value.absent(),
          lastError: Value(error?.wire),
        ),
      );
}
