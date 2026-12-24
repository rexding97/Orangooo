import 'dart:math' as math;

import 'package:flutter/foundation.dart';

import '../sync_models.dart';
import '../sync_time.dart';
import 'record_schema.dart';
import 'version_contracts.dart';

/// `13位毫秒-6位计数-replica_id`。
String formatHlc(int wallMs, int counter, String replicaId) =>
    '${wallMs.toString().padLeft(13, '0')}-${counter.toString().padLeft(6, '0')}-$replicaId';

extension HlcParts on RowVersion {
  int get wallMs => int.parse(hlc.substring(0, 13));
  int get counter => int.parse(hlc.substring(14, 20));

  /// 这个版本是哪个数据库副本写的。
  String get author => hlc.substring(21);
}

/// 一行数据两个版本的合并结果。
@immutable
class MergeDecision {
  const MergeDecision({
    required this.takeRemote,
    required this.result,
    required this.changed,
    required this.conflict,
  });

  final bool takeRemote;

  /// 合并后本机应有的样子。
  final VersionedRecord result;

  /// 和本机原来的不一样；一样时不能记新序号，否则两台手机会来回传。
  final bool changed;

  /// 双方都没见过对方的修改，且输的一方有值得找回的内容。
  final bool conflict;
}

/// 先比删除计数，再比时间，大的赢；都相同才比内容，保证任何顺序合并结果都一样。
///
/// 两边的内容必须都经过 [RecordSchema.normalize]。
MergeDecision decide(VersionedRecord local, VersionedRecord remote) {
  final a = local.version, b = remote.version;
  var order = b.cl.compareTo(a.cl);
  if (order == 0) order = b.hlc.compareTo(a.hlc);
  if (order == 0) order = _content(remote).compareTo(_content(local));
  final takeRemote = order > 0;
  final winner = takeRemote ? remote : local;
  final loser = takeRemote ? local : remote;

  final vv = {...a.vv};
  b.vv.forEach((replica, seq) => vv[replica] = math.max(vv[replica] ?? 0, seq));
  final concurrent = !_covers(a.vv, b.vv) && !_covers(b.vv, a.vv);

  final lost = loser.record, kept = winner.record;
  final conflict =
      concurrent &&
      lost != null &&
      !(winner.version.deleted && loser.version.deleted) &&
      (winner.version.deleted || kept != null && RecordSchema.differs(lost, kept));

  return MergeDecision(
    takeRemote: takeRemote,
    result: VersionedRecord(
      table: local.table,
      uuid: local.uuid,
      version: RowVersion(cl: winner.version.cl, hlc: winner.version.hlc, vv: vv),
      record: kept ?? (lost == null ? null : markDeleted(lost, winner.version)),
    ),
    changed: takeRemote || !mapEquals(vv, a.vv),
    conflict: conflict,
  );
}

/// 对方只传来删除记录、没有内容时，保留本机内容并标记删除。
/// 时间只取自版本，各设备算出来才一样。
SyncRecord markDeleted(SyncRecord r, RowVersion version) {
  final at = isoFromEpochSeconds(version.wallMs ~/ 1000);
  return SyncRecord(
    table: r.table,
    uuid: r.uuid,
    rev: r.rev,
    updatedAt: at,
    deviceId: r.deviceId,
    deletedAt: at,
    data: r.data,
  );
}

String _content(VersionedRecord r) => r.record == null ? '' : RecordSchema.canonical(r.record!);

bool _covers(Map<String, int> a, Map<String, int> b) =>
    b.entries.every((e) => (a[e.key] ?? 0) >= e.value);
