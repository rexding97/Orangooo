import 'dart:async';
import 'dart:convert';

import 'package:drift/drift.dart';
import 'package:flutter/foundation.dart';

import '../data/database/app_database.dart';
import '../p2p/p2p_contracts.dart';
import 'sync_engine.dart';
import 'sync_models.dart';

/// 两边都改过同一条时，把没有生效的那一版存下来，可以找回。
Future<void> archiveConflict(
  AppDatabase db, {
  required SyncRecord lost,
  required SyncRecord kept,
  required String device,
}) => db
    .into(db.conflictHistory)
    .insert(
      ConflictHistoryCompanion.insert(
        tableKey: lost.table,
        rowUuid: lost.uuid,
        lostJson: jsonEncode(lost.toJson()),
        keptJson: jsonEncode(kept.toJson()),
        lostDevice: device,
        createdMs: DateTime.now().millisecondsSinceEpoch,
        state: 'new',
      ),
    );

/// 冲突记录的读取、换回和标记已看。设备直连和其他账本共用。
class ConflictLog {
  ConflictLog(this.engine);

  final SyncEngine engine;

  AppDatabase get _db => engine.db;

  Future<List<ConflictEntry>> load(String Function(String device) nameOf) async {
    final rows =
        await (_db.select(_db.conflictHistory)
              ..orderBy([(c) => OrderingTerm(expression: c.id, mode: OrderingMode.desc)])
              ..limit(500))
            .get();
    return [for (final r in rows) _entry(r, nameOf)];
  }

  static ConflictEntry _entry(ConflictRow r, String Function(String device) nameOf) {
    final lost = jsonDecode(r.lostJson) as Map<String, dynamic>;
    final kept = jsonDecode(r.keptJson) as Map<String, dynamic>;
    Map<String, dynamic> data(Map<String, dynamic> json) =>
        (json['data'] as Map?)?.cast<String, dynamic>() ?? const {};
    return ConflictEntry(
      id: r.id,
      table: r.tableKey,
      rowUuid: r.rowUuid,
      lost: data(lost),
      kept: data(kept),
      lostDeviceName: nameOf(r.lostDevice),
      createdAt: DateTime.fromMillisecondsSinceEpoch(r.createdMs),
      state: switch (r.state) {
        'restored' => ConflictState.restored,
        'seen' => ConflictState.seen,
        _ => ConflictState.fresh,
      },
      keptDeleted: kept.isEmpty || kept['deleted_at'] != null,
    );
  }

  /// 当作一次普通的新修改写入：触发器会让它排队同步，或给它一个比现在都新的版本。
  Future<void> restore(int id) async {
    final row = await (_db.select(
      _db.conflictHistory,
    )..where((c) => c.id.equals(id))).getSingleOrNull();
    if (row == null) return;
    final lost = SyncRecord.fromJson(jsonDecode(row.lostJson) as Map<String, dynamic>);
    if (!SyncEngine.tableOrder.contains(row.tableKey)) throw ArgumentError.value(row.tableKey, 'table');
    await _db.transaction(() async {
      if (!lost.isDeleted && await engine.uniqueRival(lost) != null) {
        throw const SyncException('已经有另一条相同的预算或周期账单，请先删掉它再换回。');
      }
      Future<int?> rev() async => (await _db
              .customSelect('SELECT rev FROM ${row.tableKey} WHERE uuid = ?',
                  variables: [Variable.withString(row.rowUuid)])
              .getSingleOrNull())
          ?.read<int>('rev');
      final next = (await rev() ?? lost.rev) + 1;
      await engine.applyExact(SyncRecord(
        table: lost.table,
        uuid: lost.uuid,
        rev: next,
        updatedAt: DateTime.now().toUtc().toIso8601String(),
        deviceId: _db.deviceId,
        deletedAt: lost.deletedAt,
        data: lost.data,
      ));
      // 它依赖的内容（比如整笔账单）已经不在了，写不进去。
      if (await rev() != next) throw const SyncException('它所属的内容已经不在了，没有换回。');
      await _setState(id, 'restored');
    });
    engine.notifyTables({row.tableKey});
    _db.markTablesUpdated([_db.conflictHistory]);
  }

  Future<void> _setState(int id, String state) => (_db.update(
    _db.conflictHistory,
  )..where((c) => c.id.equals(id))).write(ConflictHistoryCompanion(state: Value(state)));

  Future<void> markSeen() => (_db.update(
    _db.conflictHistory,
  )..where((c) => c.state.equals('new'))).write(const ConflictHistoryCompanion(state: Value('seen')));
}

/// 不用设备直连的账本的冲突记录。只有换新版后第一次核对时会产生。
class LedgerConflicts extends ChangeNotifier implements ConflictSource {
  LedgerConflicts(SyncEngine engine) : _log = ConflictLog(engine) {
    final db = engine.db;
    _sub = db
        .tableUpdates(TableUpdateQuery.onTable(db.conflictHistory))
        .listen((_) => unawaited(_reload()));
    ready = _reload();
  }

  final ConflictLog _log;
  late final StreamSubscription<void> _sub;
  bool _disposed = false;

  @override
  late final Future<void> ready;

  @override
  List<ConflictEntry> conflicts = const [];

  Future<void> _reload() async {
    try {
      final device = _log.engine.db.deviceId;
      final loaded = await _log.load((d) => d.isEmpty || d == device ? '本机' : '其他设备');
      if (_disposed) return;
      conflicts = loaded;
      notifyListeners();
    } catch (_) {
      // 账本正在关闭，或这条记录读不出来：页面保持原样。
    }
  }

  @override
  Future<void> restoreConflict(int id) async {
    await _log.restore(id);
    await _reload();
  }

  @override
  Future<void> markConflictsSeen() async {
    await _log.markSeen();
    await _reload();
  }

  @override
  void dispose() {
    _disposed = true;
    unawaited(_sub.cancel());
    super.dispose();
  }
}
