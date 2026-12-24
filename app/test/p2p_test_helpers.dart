import 'dart:convert';
import 'dart:io';

import 'package:chengtuan_ledger/data/database/app_database.dart' hide RowVersion;
import 'package:chengtuan_ledger/data/media/media_store.dart';
import 'package:chengtuan_ledger/data/seed/seed_data.dart';
import 'package:chengtuan_ledger/sync/sync_engine.dart';
import 'package:chengtuan_ledger/sync/sync_models.dart';
import 'package:chengtuan_ledger/sync/versions/drift_version_store.dart';
import 'package:chengtuan_ledger/sync/versions/record_schema.dart';
import 'package:chengtuan_ledger/sync/versions/version_contracts.dart';
import 'package:drift/native.dart';

const testLedger = 'ledger-p2p';

/// 直连账本的一台测试设备。
class P2pDevice {
  P2pDevice(this.name, this.db, {DateTime Function()? now})
    : store = DriftVersionStore(db: db, mediaStore: MediaStore(Directory.systemTemp), now: now),
      engine = SyncEngine(db: db, mediaStore: MediaStore(Directory.systemTemp));

  final String name;
  final AppDatabase db;
  final DriftVersionStore store;
  final SyncEngine engine;

  static Future<P2pDevice> open(String name, {bool seeded = false, NativeDatabase? executor}) async {
    final db = AppDatabase(executor ?? NativeDatabase.memory(), deviceId: 'dev-$name');
    if (seeded) {
      await seedIfNeeded(db, now: DateTime(2026, 12, 1));
      await db.customStatement("UPDATE ledgers SET uuid = '$testLedger'");
    } else {
      await db.customStatement(
        "INSERT INTO ledgers (uuid, created_at, updated_at, name) VALUES ('$testLedger', 1000, 1000, '家')",
      );
    }
    final d = P2pDevice(name, db);
    await d.enterP2p();
    return d;
  }

  Future<void> enterP2p() => db.transaction(() async {
    await store.rebuildBaseline();
    await engine.metaSet('sync_mode', 'p2p');
  });

  Future<void> sql(String statement, [List<Object?> args = const []]) =>
      db.customStatement(statement, args);

  /// 在指定的时刻（[minute] 分钟后）做一次本地修改。时间放在将来，触发器就不会用真实时钟。
  Future<void> at(int minute, String statement, [List<Object?> args = const []]) async {
    await setClock(minute);
    await sql(statement, args);
  }

  static final _base = DateTime.now().millisecondsSinceEpoch + 60000;

  Future<void> setClock(int minute) =>
      sql('UPDATE p2p_clock SET wall_ms = MAX(wall_ms, ?)', [_base + minute * 60000]);

  Future<List<Map<String, dynamic>>> rows(String query) async => [
    for (final r in await db.customSelect(query).get()) r.data,
  ];

  Future<Object?> value(String query) async => (await rows(query)).firstOrNull?.values.first;

  Future<List<ConflictRow>> conflicts() => db.select(db.conflictHistory).get();

  /// 所有业务内容 + 版本，两台设备应当完全一样。
  Future<Map<String, Object?>> snapshot() async {
    final result = <String, Object?>{};
    final versions = await rows('SELECT table_name, row_uuid, cl, hlc, vv FROM row_versions');
    final records = await engine.exportRows([
      for (final v in versions) (v['table_name'] as String, v['row_uuid'] as String),
    ]);
    for (final v in versions) {
      final key = (v['table_name'] as String, v['row_uuid'] as String);
      final vv = (jsonDecode(v['vv'] as String) as Map).cast<String, int>();
      final record = records[key];
      result['${key.$1}/${key.$2}'] = [
        v['cl'],
        v['hlc'],
        (vv.entries.map((e) => '${e.key}:${e.value}').toList()..sort()).join(','),
        // 没有内容的删除记录和已软删除的行，对用户是一回事。
        if (record != null && !record.isDeleted) jsonEncode(RecordSchema.normalize(record).toJson()),
      ];
    }
    return result;
  }

  Future<void> close() => db.close();
}

/// [to] 从 [from] 收一轮；经过真实的 JSON 编解码。返回每批的结果。
Future<List<ApplyReport>> pull(
  P2pDevice to,
  P2pDevice from, {
  int limit = 256,
  int? stopAfter,
  bool reconcile = true,
}) async {
  final replica = await from.store.replicaId();
  final upTo = await from.store.currentSeq();
  final reports = <ApplyReport>[];
  var seq = (await to.store.cursorOf(from.name, replicaId: replica))?.receivedSeq ?? 0;
  while (seq < upTo) {
    if (stopAfter != null && reports.length >= stopAfter) return reports;
    final batch = await from.store.changesSince(seq, upTo: upTo, limit: limit);
    final wire = jsonEncode([for (final r in batch.records) r.toJson()]);
    reports.add(
      await to.store.apply(
        [
          for (final r in jsonDecode(wire) as List)
            VersionedRecord.fromJson(r as Map<String, dynamic>),
        ],
        fromDevice: from.name,
        advance: PeerCursor(deviceId: from.name, replicaId: replica, receivedSeq: batch.toSeq),
      ),
    );
    seq = batch.toSeq;
    await from.store.saveAcked(to.name, replicaId: await to.store.replicaId(), seq: seq);
  }
  if (reconcile) await to.store.reconcileDerived();
  return reports;
}

Future<void> syncBoth(P2pDevice a, P2pDevice b, {int limit = 256}) async {
  await pull(b, a, limit: limit);
  await pull(a, b, limit: limit);
}

/// 互相同步到谁都没有新东西为止。
Future<int> settle(List<P2pDevice> devices, {int maxRounds = 12}) async {
  for (var round = 1; round <= maxRounds; round++) {
    final before = [for (final d in devices) await d.store.currentSeq()];
    for (final a in devices) {
      for (final b in devices) {
        if (!identical(a, b)) await pull(b, a);
      }
    }
    final after = [for (final d in devices) await d.store.currentSeq()];
    if ('$before' == '$after') return round;
  }
  throw StateError('同步 $maxRounds 轮还没停下来');
}

SyncRecord recordOf(String table, String uuid, Map<String, dynamic> data, {String? deletedAt}) =>
    SyncRecord(
      table: table,
      uuid: uuid,
      rev: 1,
      updatedAt: '2026-12-01T00:00:00.000Z',
      deviceId: 'dev-x',
      deletedAt: deletedAt,
      data: {'created_at': '2026-12-01T00:00:00.000Z', ...data},
    );
