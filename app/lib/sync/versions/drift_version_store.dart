import 'dart:convert';
import 'dart:math' as math;

import 'package:drift/drift.dart';

import '../../data/database/app_database.dart' hide RowVersion;
import '../../data/database/write_marks.dart';
import '../../data/ledgers/ledger_contracts.dart';
import '../../data/media/media_store.dart';
import '../sync_engine.dart';
import '../sync_models.dart';
import '../sync_time.dart';
import 'record_schema.dart';
import 'version_contracts.dart';
import 'version_merge.dart';

typedef _Key = (String table, String uuid);

/// 直连账本的版本与合并，直接读写账本库。
class DriftVersionStore implements VersionStore {
  DriftVersionStore({
    required this.db,
    required MediaStore mediaStore,
    DateTime Function()? now,
    Uint8List Function(int length)? randomBytes,
  }) : _engine = SyncEngine(db: db, mediaStore: mediaStore),
       _now = now ?? DateTime.now,
       _random = randomBytes ?? _secureBytes;

  final AppDatabase db;
  final SyncEngine _engine;
  final DateTime Function() _now;
  final Uint8List Function(int length) _random;

  /// 连接时已经拒绝相差 24 小时以上的设备；数据可能经第三台接力，多留一天余量。
  static const maxClockAhead = Duration(hours: 48);

  static const _maxBatchBytes = 1 << 20;

  /// [p2p_deferred] 里表示「和另一条记录撞了唯一约束」，而不是在等父记录。
  static const _waitUnique = '=';

  /// 基线版本的作者。进入直连前的数据不属于哪台设备：同一本账的两台手机各自建基线，
  /// 时间相同的行要得到完全相同的版本，否则之后一方再改就会被误报成冲突。
  static const baselineReplica = '00000000000000000000000000000000';

  static final _replicaPattern = RegExp(r'^[0-9a-f]{32}$');

  static Uint8List _secureBytes(int length) {
    final random = math.Random.secure();
    return Uint8List.fromList([for (var i = 0; i < length; i++) random.nextInt(256)]);
  }

  String _newReplicaId() =>
      [for (final b in _random(16)) b.toRadixString(16).padLeft(2, '0')].join();

  int get _nowMs => _now().millisecondsSinceEpoch;
  int get _maxWallMs => _nowMs + maxClockAhead.inMilliseconds;

  Future<List<Map<String, dynamic>>> _query(String sql, [List<Object> args = const []]) async => [
    for (final r in await db.customSelect(sql, variables: [for (final a in args) Variable(a)]).get())
      r.data,
  ];

  // ---------------------------------------------------------------------------
  // 时钟
  // ---------------------------------------------------------------------------

  Future<_Clock> _loadClock() async {
    final rows = await _query('SELECT * FROM p2p_clock');
    if (rows.isNotEmpty) {
      final r = rows.first;
      return _Clock(
        r['replica_id'] as String,
        r['wall_ms'] as int,
        r['counter'] as int,
        r['seq'] as int,
      );
    }
    final clock = _Clock(_newReplicaId(), 0, 0, 0);
    await _saveClock(clock);
    return clock;
  }

  Future<void> _saveClock(_Clock c) => db.customStatement(
    'INSERT OR REPLACE INTO p2p_clock (id, replica_id, wall_ms, counter, seq) VALUES (1, ?, ?, ?, ?)',
    [c.replicaId, c.wallMs, c.counter, c.seq],
  );

  @override
  Future<String> replicaId() async => (await db.transaction(_loadClock)).replicaId;

  @override
  Future<int> currentSeq() => db.transaction(() async {
    final clock = await _loadClock();
    await _repairFutureVersions(clock);
    return clock.seq;
  });

  /// 本机时钟曾经快很多、后来校准了：那段时间的修改带着未来的时间，对方永远不会收。
  /// 按现在的时间重新盖一次；内容没变，不会造成冲突。
  Future<void> _repairFutureVersions(_Clock clock) async {
    final limit = _maxWallMs;
    if (clock.wallMs <= limit) return;
    final limitHlc = formatHlc(limit, 999999, 'g');
    final past = await _query('SELECT MAX(hlc) AS h FROM row_versions WHERE hlc <= ?', [limitHlc]);
    final last = past.first['h'] as String?;
    clock
      ..wallMs = math.max(_nowMs, last == null ? 0 : int.parse(last.substring(0, 13)))
      ..counter = 999999;
    for (final r in await _query(
      'SELECT * FROM row_versions WHERE hlc > ? ORDER BY hlc',
      [limitHlc],
    )) {
      final v = _versionFrom(r);
      await _saveVersion(
        (r['table_name'] as String, r['row_uuid'] as String),
        clock.stamp(cl: v.cl, vv: v.vv, nowMs: _nowMs),
        clock.seq,
      );
    }
    await _saveClock(clock);
  }

  // ---------------------------------------------------------------------------
  // 读
  // ---------------------------------------------------------------------------

  RowVersion _versionFrom(Map<String, dynamic> r) => RowVersion(
    cl: r['cl'] as int,
    hlc: r['hlc'] as String,
    vv: (jsonDecode(r['vv'] as String) as Map).cast<String, int>(),
  );

  /// 本机内容整理成可比较的样子；是否删除以版本为准。
  /// 历史坏数据整理不了就当没有内容，不能让它挡住其他记录。
  SyncRecord? _normalizeLocal(SyncRecord? r, RowVersion version) {
    if (r == null) return null;
    try {
      if (version.deleted != r.isDeleted) {
        r = SyncRecord(
          table: r.table,
          uuid: r.uuid,
          rev: r.rev,
          updatedAt: r.updatedAt,
          deviceId: r.deviceId,
          deletedAt: version.deleted ? isoFromEpochSeconds(version.wallMs ~/ 1000) : null,
          data: r.data,
        );
      }
      return RecordSchema.normalize(r);
    } on FormatException {
      return null;
    }
  }

  @override
  Future<ChangeBatch> changesSince(int seq, {required int upTo, int limit = 256}) =>
      db.transaction(() async {
        final versions = await _query(
          'SELECT * FROM row_versions WHERE seq > ? AND seq <= ? ORDER BY seq LIMIT ?',
          [seq, upTo, limit + 1],
        );
        final page = versions.take(limit).toList();
        final rows = await _engine.exportRows([
          for (final v in page) (v['table_name'] as String, v['row_uuid'] as String),
        ]);
        final records = <VersionedRecord>[];
        var toSeq = seq;
        var bytes = 0;
        for (final v in page) {
          final key = (v['table_name'] as String, v['row_uuid'] as String);
          final version = _versionFrom(v);
          final record = _normalizeLocal(rows[key], version);
          // 行还在却没有内容可传的只有坏数据，对方也收不下，跳过。
          if (record != null || version.deleted) {
            final item = VersionedRecord(
              table: key.$1,
              uuid: key.$2,
              version: version,
              record: record,
            );
            bytes += utf8.encode(jsonEncode(item.toJson())).length;
            if (records.isNotEmpty && bytes > _maxBatchBytes) {
              return ChangeBatch(records: records, toSeq: toSeq, more: true);
            }
            records.add(item);
          }
          toSeq = v['seq'] as int;
        }
        final more = versions.length > limit;
        return ChangeBatch(records: records, toSeq: more ? toSeq : math.max(seq, upTo), more: more);
      });

  // ---------------------------------------------------------------------------
  // 写
  // ---------------------------------------------------------------------------

  @override
  Future<ApplyReport> apply(
    List<VersionedRecord> records, {
    required String fromDevice,
    PeerCursor? advance,
  }) async {
    if (advance != null &&
        (advance.deviceId != fromDevice ||
            advance.receivedSeq < 0 ||
            !_replicaPattern.hasMatch(advance.replicaId))) {
      throw const FormatException('同步进度不正确');
    }
    final checked = [for (final r in records) _check(r)];
    return _write(fromDevice, (batch) async {
      // 序号比本机还大，说明这份数据库是从旧备份还原的，旧序号会被重复使用。
      // 换一个编号，对方会当成新副本从头对账。
      if (checked.any((r) => (r.version.vv[batch.clock.replicaId] ?? 0) > batch.clock.seq)) {
        batch.clock.replicaId = _newReplicaId();
        await db.customStatement('UPDATE p2p_cursors SET acked_seq = 0');
      }
      await batch.checkLedger(checked);
      for (final r in _parentsFirst(checked)) {
        await batch.receive(r);
      }
      await batch.retryDeferred();
      if (advance != null) await _saveCursor(advance);
    });
  }

  @override
  Future<void> reconcileDerived() => _write('', (batch) async {
    await batch.resolveAllDeferred();
    await batch.breakLoops();
    await batch.recountItems(null);
  });

  Future<ApplyReport> _write(
    String fromDevice,
    Future<void> Function(_Batch batch) body,
  ) async {
    final batch = _Batch(this, fromDevice);
    var deferred = 0;
    await db.applyingRemote(() async {
      if (await _engine.metaGet(syncModeMetaKey) != LedgerMode.p2p.name) {
        throw StateError('这本账不是设备直连');
      }
      batch.clock = await _loadClock();
      await body(batch);
      await batch.recountItems(batch.touchedItems);
      await _saveClock(batch.clock);
      deferred = (await _query('SELECT COUNT(*) AS c FROM p2p_deferred')).first['c'] as int;
    });
    _engine.notifyTables(batch.touchedTables);
    db.markTablesUpdated([
      db.p2pCursors,
      if (batch.touchedTables.isNotEmpty) db.rowVersions,
      if (batch.conflicts > 0) db.conflictHistory,
    ]);
    return ApplyReport(
      applied: batch.applied,
      unchanged: batch.unchanged,
      deferred: deferred,
      conflicts: batch.conflicts,
    );
  }

  /// 全部检查完才开始写，有一条不对整批都不要。
  VersionedRecord _check(VersionedRecord r) {
    final v = r.version;
    if (!RecordSchema.knows(r.table) ||
        r.uuid.isEmpty ||
        r.uuid.length > 200 ||
        v.cl < 0 ||
        !VersionedRecord.hlcPattern.hasMatch(v.hlc) ||
        v.vv.length > 1024 ||
        v.vv.entries.any((e) => !_replicaPattern.hasMatch(e.key) || e.value < 0) ||
        (v.vv[v.author] ?? 0) < 1 ||
        r.record == null && !v.deleted ||
        r.record != null &&
            (r.record!.table != r.table ||
                r.record!.uuid != r.uuid ||
                r.record!.isDeleted != v.deleted) ||
        // 账本这一行没了，整本账就打不开。
        r.table == 'ledgers' && v.deleted) {
      throw const FormatException('记录格式不正确');
    }
    if (v.wallMs > _maxWallMs) throw const ClockSkewException();
    return VersionedRecord(
      table: r.table,
      uuid: r.uuid,
      version: v,
      record: r.record == null ? null : RecordSchema.normalize(r.record!),
    );
  }

  /// 按依赖顺序排，同一张表保持对方发来的先后。
  List<VersionedRecord> _parentsFirst(List<VersionedRecord> records) {
    int rank(VersionedRecord r) =>
        SyncEngine.tableOrder.indexOf(r.table) * 2 +
        (r.record?.data['parent_uuid'] == null ? 0 : 1);
    final indexed = records.indexed.toList()
      ..sort((a, b) {
        final byRank = rank(a.$2).compareTo(rank(b.$2));
        return byRank != 0 ? byRank : a.$1.compareTo(b.$1);
      });
    return [for (final (_, r) in indexed) r];
  }

  Future<void> _saveVersion(_Key key, RowVersion v, int seq) => db.customStatement(
    'INSERT OR REPLACE INTO row_versions (table_name, row_uuid, cl, hlc, vv, seq) '
    'VALUES (?, ?, ?, ?, ?, ?)',
    [key.$1, key.$2, v.cl, v.hlc, jsonEncode(v.vv), seq],
  );

  // ---------------------------------------------------------------------------
  // 游标
  // ---------------------------------------------------------------------------

  Future<P2pCursorRow?> _cursor(String deviceId) => (db.select(
    db.p2pCursors,
  )..where((c) => c.deviceId.equals(deviceId))).getSingleOrNull();

  /// 对方换了副本编号就从头开始。[received] 以会话给的为准：对方的库退回旧备份时要跟着退。
  Future<void> _putCursor(String deviceId, String replicaId, {int? received, int acked = 0}) async {
    final old = await _cursor(deviceId);
    final same = old?.replicaId == replicaId;
    await db.customStatement(
      'INSERT OR REPLACE INTO p2p_cursors (device_id, replica_id, received_seq, acked_seq) '
      'VALUES (?, ?, ?, ?)',
      [
        deviceId,
        replicaId,
        received ?? (same ? old!.receivedSeq : 0),
        math.max(acked, same ? old!.ackedSeq : 0),
      ],
    );
  }

  Future<void> _saveCursor(PeerCursor c) =>
      _putCursor(c.deviceId, c.replicaId, received: c.receivedSeq);

  @override
  Future<PeerCursor?> cursorOf(String deviceId, {required String replicaId}) async {
    final row = await _cursor(deviceId);
    if (row == null || row.replicaId != replicaId) return null;
    return PeerCursor(deviceId: deviceId, replicaId: replicaId, receivedSeq: row.receivedSeq);
  }

  @override
  Future<void> saveAcked(String deviceId, {required String replicaId, required int seq}) async {
    if (!_replicaPattern.hasMatch(replicaId) || seq < 0) {
      throw const FormatException('同步进度不正确');
    }
    await db.transaction(() async {
      final clock = await _loadClock();
      await _putCursor(deviceId, replicaId, acked: math.min(seq, clock.seq));
    });
    db.markTablesUpdated([db.p2pCursors]);
  }

  /// 至少有一台还没收到的改动条数。对方自己写的那一版它当然有，不算。
  @override
  Future<int> pendingFor(Iterable<String> deviceIds) async {
    final rows = await _query(
      'SELECT COUNT(*) AS c FROM row_versions v WHERE EXISTS ('
      'SELECT 1 FROM json_each(?) d LEFT JOIN p2p_cursors c ON c.device_id = d.value '
      "WHERE v.seq > COALESCE(c.acked_seq, 0) AND substr(v.hlc, 22) <> COALESCE(c.replica_id, ''))",
      [jsonEncode(deviceIds.toList())],
    );
    return rows.first['c'] as int;
  }

  /// 本机的库可能是别处拷来的（系统备份恢复）：换一个编号，别人会从头对账，不会漏。
  Future<void> renewReplica() => db.transaction(() async {
    final clock = await _loadClock();
    clock.replicaId = _newReplicaId();
    await _saveClock(clock);
    await db.customStatement('DELETE FROM p2p_cursors');
  });

  // ---------------------------------------------------------------------------
  // 基线
  // ---------------------------------------------------------------------------

  @override
  Future<void> rebuildBaseline() => db.transaction(() async {
    final now = _nowMs;
    // 换新编号：旧编号的序号别人可能还记着，不能重复使用。
    final replica = _newReplicaId();
    for (final table in ['row_versions', 'p2p_cursors', 'p2p_deferred']) {
      await db.customStatement('DELETE FROM $table');
    }
    var seq = 0;
    Future<void> add(String select) async {
      await db.customStatement(
        'INSERT INTO row_versions (table_name, row_uuid, cl, hlc, vv, seq) '
        "SELECT t, uuid, cl, printf('%013d-%06d-%s', ms, counter, '$baselineReplica'), "
        // 时间越晚数字越大，另一台手机上更旧的同一行会被认成「见过」。
        "json_object('$baselineReplica', ms * 1000 + MIN(counter, 999) + 1), $seq + n FROM ("
        'SELECT t, uuid, cl, MIN(MAX(ms, 0), $now) AS ms, '
        'MIN(MAX(counter, 0), 999999) AS counter, n FROM ($select))',
      );
      final rows = await _query('SELECT COALESCE(MAX(seq), 0) AS s FROM row_versions');
      seq = rows.first['s'] as int;
    }

    // 序号按依赖顺序排，新设备首次同步时父记录先到。
    for (final table in SyncEngine.tableOrder) {
      final parentsFirst = const {'categories', 'tags'}.contains(table) ? 'parent_id IS NOT NULL, ' : '';
      await add(
        "SELECT '$table' AS t, uuid, deleted_at IS NOT NULL AS cl, rev AS counter, "
        // 个别旧版本把毫秒写进了秒的列。
        'CASE WHEN updated_at > 100000000000 THEN updated_at ELSE updated_at * 1000 END AS ms, '
        'ROW_NUMBER() OVER (ORDER BY ${parentsFirst}id) AS n FROM $table',
      );
    }
    await add(
      'SELECT table_name AS t, row_uuid AS uuid, 1 AS cl, 0 AS counter, deleted_at AS ms, '
      'ROW_NUMBER() OVER (ORDER BY table_name, row_uuid) AS n FROM sync_tombstones s '
      "WHERE table_name <> 'ledgers' AND table_name IN "
      "(${SyncEngine.tableOrder.map((t) => "'$t'").join(', ')}) "
      'AND NOT EXISTS (SELECT 1 FROM row_versions v '
      'WHERE v.table_name = s.table_name AND v.row_uuid = s.row_uuid)',
    );
    // 计数器记满，之后的第一次修改一定比基线新。
    await _saveClock(_Clock(replica, now, 999999, seq));
  });
}

class _Clock {
  _Clock(this.replicaId, this.wallMs, this.counter, this.seq);
  String replicaId;
  int wallMs;
  int counter;
  int seq;

  /// 看到别人的时间后，本机之后的修改一定比它新。
  void observe(RowVersion v) {
    if (v.wallMs > wallMs) {
      wallMs = v.wallMs;
      counter = v.counter;
    } else if (v.wallMs == wallMs) {
      counter = math.max(counter, v.counter);
    }
  }

  /// 本机的一次新修改，规则和触发器一致。
  RowVersion stamp({required int cl, required Map<String, int> vv, required int nowMs}) {
    if (nowMs > wallMs) {
      wallMs = nowMs;
      counter = 0;
    } else if (counter >= 999999) {
      wallMs++;
      counter = 0;
    } else {
      counter++;
    }
    seq++;
    return RowVersion(
      cl: cl,
      hlc: formatHlc(wallMs, counter, replicaId),
      vv: {...vv, replicaId: seq},
    );
  }
}

/// 一个事务内的合并过程。
class _Batch {
  _Batch(this.store, this.fromDevice);

  final DriftVersionStore store;
  final String fromDevice;
  late final _Clock clock;

  int applied = 0, unchanged = 0, conflicts = 0;
  final Set<String> touchedTables = {};
  final Set<String> touchedItems = {};

  /// 本批新写入的行，用来唤醒正在等它们的暂存记录。
  Set<_Key> _arrived = {};

  AppDatabase get db => store.db;
  SyncEngine get _engine => store._engine;

  /// 库里只有一本账，不能让对方换掉它。
  Future<void> checkLedger(List<VersionedRecord> records) async {
    final rows = await store._query('SELECT uuid FROM ledgers ORDER BY id LIMIT 1');
    final mine = rows.isEmpty ? null : rows.first['uuid'];
    for (final r in records) {
      final ledger = r.table == 'ledgers' ? r.uuid : r.record?.data['ledger_uuid'];
      if (ledger != null && ledger != mine) throw const FormatException('不是同一本账的数据');
    }
  }

  Future<VersionedRecord?> _local(_Key key) async {
    final versions = await store._query(
      'SELECT * FROM row_versions WHERE table_name = ? AND row_uuid = ?',
      [key.$1, key.$2],
    );
    final row = (await _engine.exportRows([key]))[key];
    if (versions.isEmpty && row == null) return null;
    final version = versions.isNotEmpty
        ? store._versionFrom(versions.first)
        // 没有版本的行：按自动生成的数据对待，谁的都比它新。
        : RowVersion(
            cl: row!.isDeleted ? 1 : 0,
            hlc: formatHlc(0, 0, clock.replicaId),
            vv: {clock.replicaId: ++clock.seq},
          );
    return VersionedRecord(
      table: key.$1,
      uuid: key.$2,
      version: version,
      record: store._normalizeLocal(row, version),
    );
  }

  /// 合并一条；[finalRound] 为 true 表示对方的都收完了：唯一约束冲突当场裁决，否则先暂存。
  Future<void> receive(VersionedRecord remote, {bool finalRound = false}) async {
    final key = (remote.table, remote.uuid);
    clock.observe(remote.version);
    final waiting = await _takeDeferred(key);
    if (waiting != null) {
      final d = decide(waiting, remote);
      if (d.conflict) await _archive(d.takeRemote ? waiting : remote, d.result, mine: false);
      remote = d.result;
    }

    final local = await _local(key);
    final decision = local == null ? null : decide(local, remote);
    if (decision != null && !decision.takeRemote) {
      if (decision.conflict) await _archive(remote, local!, mine: false);
      if (decision.changed) {
        await store._saveVersion(key, decision.result.version, ++clock.seq);
        touchedTables.add(key.$1);
      }
      unchanged++;
      return;
    }

    var result = decision?.result ?? remote;
    var stamped = false;
    final content = result.record;
    if (content != null) {
      for (final parent in RecordSchema.parents(content)) {
        if (await _exists(parent)) continue;
        // 上级可能永远不来（被彻底删除过）。删除要先生效并能继续传下去，内容留着等上级。
        final known =
            local != null &&
            local.version.cl == result.version.cl &&
            local.version.hlc == result.version.hlc;
        if (finalRound && result.version.deleted && !known) {
          await _put(
            VersionedRecord(table: result.table, uuid: result.uuid, version: result.version),
            ++clock.seq,
          );
        }
        return _defer(remote, '${parent.$1}|${parent.$2}');
      }
      if (!result.version.deleted) {
        final rival = await _uniqueRival(content);
        if (rival != null) {
          // 对方可能先改了那一条再建这一条，只是还没传到。等这轮收完再裁决。
          if (!finalRound) return _defer(remote, DriftVersionStore._waitUnique);
          final settled = await _settle(result, rival);
          // 输的是收到的这条：裁决时已经给它分过新序号。
          stamped = !identical(settled, result);
          result = settled;
        }
      }
    }
    if (decision != null && decision.conflict) await _archive(local!, result, mine: true);
    await _put(result, stamped ? clock.seq : ++clock.seq);
    applied++;
  }

  Future<void> _put(VersionedRecord r, int seq) async {
    final key = (r.table, r.uuid);
    if (r.record != null) {
      await _engine.applyExact(r.record!);
      _arrived.add(key);
    } else {
      // 只剩删除记录。本机内容整理不出来时，至少把它标成已删除。
      await db.customStatement(
        'UPDATE ${r.table} SET deleted_at = ? WHERE uuid = ? AND deleted_at IS NULL',
        [r.version.wallMs ~/ 1000, r.uuid],
      );
    }
    await store._saveVersion(key, r.version, seq);
    touchedTables.add(r.table);
    if (r.table == 'items') touchedItems.add(r.uuid);
    if (r.table == 'item_logs' && r.record != null) {
      touchedItems.add(r.record!.data['item_uuid'] as String);
    }
  }

  Future<bool> _exists(_Key key) async =>
      (await store._query('SELECT 1 FROM ${key.$1} WHERE uuid = ?', [key.$2])).isNotEmpty;

  // --- 唯一约束 --------------------------------------------------------------

  /// 数据库只允许同一分类同一周期有一条预算、同一规则同一期有一笔账。
  Future<String?> _uniqueRival(SyncRecord r) async {
    final d = r.data;
    final List<Map<String, dynamic>> rows;
    if (r.table == 'budgets') {
      rows = await store._query(
        'SELECT b.uuid FROM budgets b LEFT JOIN categories c ON c.id = b.category_id '
        "WHERE b.deleted_at IS NULL AND b.uuid <> ? AND b.period = ? AND COALESCE(c.uuid, '') = ?",
        [r.uuid, d['period'] as String, (d['category_uuid'] ?? '') as String],
      );
    } else if (r.table == 'bills' &&
        d['recurring_rule_uuid'] != null &&
        d['recurring_occurrence'] != null) {
      rows = await store._query(
        'SELECT b.uuid FROM bills b JOIN recurring_rules r ON r.id = b.recurring_rule_id '
        'WHERE b.deleted_at IS NULL AND b.uuid <> ? AND r.uuid = ? AND b.recurring_occurrence = ?',
        [r.uuid, d['recurring_rule_uuid'] as String, d['recurring_occurrence'] as String],
      );
    } else {
      return null;
    }
    return rows.isEmpty ? null : rows.first['uuid'] as String;
  }

  /// 留编号小的一条，每台设备各自裁决结果都一样；另一条作为一次新的删除传出去。
  Future<VersionedRecord> _settle(VersionedRecord incoming, String rivalUuid) async {
    VersionedRecord deleted(VersionedRecord r) {
      final version = clock.stamp(cl: r.version.cl + 1, vv: r.version.vv, nowMs: store._nowMs);
      return VersionedRecord(
        table: r.table,
        uuid: r.uuid,
        version: version,
        record: r.record == null ? null : markDeleted(r.record!, version),
      );
    }

    final rival = (await _local((incoming.table, rivalUuid)))!;
    if (incoming.uuid.compareTo(rivalUuid) > 0) {
      await _archive(incoming, rival, mine: false);
      return deleted(incoming);
    }
    await _archive(rival, incoming, mine: true);
    await _put(deleted(rival), clock.seq);
    return incoming;
  }

  // --- 暂存 ------------------------------------------------------------------

  Future<void> _defer(VersionedRecord r, String wait) async {
    await db.customStatement(
      'INSERT OR REPLACE INTO p2p_deferred (table_name, row_uuid, record_json) VALUES (?, ?, ?)',
      [r.table, r.uuid, jsonEncode({'wait': wait, 'rec': r.toJson()})],
    );
  }

  Future<VersionedRecord?> _takeDeferred(_Key key) async {
    final rows = await store._query(
      'SELECT record_json FROM p2p_deferred WHERE table_name = ? AND row_uuid = ?',
      [key.$1, key.$2],
    );
    if (rows.isEmpty) return null;
    await db.customStatement(
      'DELETE FROM p2p_deferred WHERE table_name = ? AND row_uuid = ?',
      [key.$1, key.$2],
    );
    return _decode(rows.first['record_json'] as String);
  }

  VersionedRecord _decode(String json) =>
      VersionedRecord.fromJson((jsonDecode(json) as Map)['rec'] as Map<String, dynamic>);

  Future<List<VersionedRecord>> _deferredWhere(String where, [List<Object> args = const []]) async =>
      store._parentsFirst([
        for (final r in await store._query(
          'SELECT record_json FROM p2p_deferred WHERE $where ORDER BY table_name, row_uuid',
          args,
        ))
          _decode(r['record_json'] as String),
      ]);

  /// 重新处理一条暂存的；还不行的会自己放回去。
  Future<void> _retry(VersionedRecord r, {bool finalRound = false}) async {
    final taken = await _takeDeferred((r.table, r.uuid));
    if (taken == null) return;
    await receive(taken, finalRound: finalRound);
  }

  /// 父记录刚到的、以及撞了唯一约束的，再试一次。
  Future<void> retryDeferred() async {
    for (final r in await _deferredWhere("json_extract(record_json, '\$.wait') = ?", [
      DriftVersionStore._waitUnique,
    ])) {
      await _retry(r);
    }
    while (_arrived.isNotEmpty) {
      final keys = [for (final k in _arrived) '${k.$1}|${k.$2}'];
      _arrived = {};
      for (final r in await _deferredWhere(
        "json_extract(record_json, '\$.wait') IN (SELECT value FROM json_each(?))",
        [jsonEncode(keys)],
      )) {
        await _retry(r);
      }
    }
  }

  /// 一轮都收完了：全部再试一遍，剩下的唯一约束冲突当场裁决。
  Future<void> resolveAllDeferred() async {
    for (final r in await _deferredWhere('1 = 1')) {
      await _retry(r, finalRound: true);
    }
    await retryDeferred();
    await _breakParentCycles();
  }

  /// 两人同时把甲移到乙下面、把乙移到甲下面，合并后就互为上级，
  /// 新设备上谁都等不到对方。先放一条没有上级的占位，再写真正的内容。
  Future<void> _breakParentCycles() async {
    final waiting = {
      for (final r in await _deferredWhere("table_name IN ('categories', 'tags')"))
        (r.table, r.uuid): r,
    };
    for (final MapEntry(key: start, value: r) in waiting.entries) {
      final seen = <_Key>{};
      _Key? at = start;
      while (at != null && seen.add(at)) {
        final parent = waiting[at]?.record?.data['parent_uuid'] as String?;
        at = parent == null ? null : (start.$1, parent);
      }
      if (at != start || await _exists(start)) continue;
      final content = r.record!;
      await _engine.applyExact(
        SyncRecord(
          table: content.table,
          uuid: content.uuid,
          rev: content.rev,
          updatedAt: content.updatedAt,
          deviceId: content.deviceId,
          deletedAt: content.deletedAt,
          data: {...content.data, 'parent_uuid': null},
        ),
      );
      _arrived.add(start);
      await retryDeferred();
    }
  }

  /// 互为上级的分类、标签在界面上哪一级都不显示。把环里编号最小的一条改成顶级：
  /// 各设备自己算，选的都是同一条，改成的内容也一样，不会互相冲突。
  Future<void> breakLoops() async {
    for (final table in ['categories', 'tags']) {
      final parents = <String, String>{
        for (final r in await store._query(
          'SELECT c.uuid AS u, p.uuid AS p FROM $table c JOIN $table p ON p.id = c.parent_id',
        ))
          r['u'] as String: r['p'] as String,
      };
      final checked = <String>{};
      for (final start in parents.keys.toList()..sort()) {
        final path = <String>[];
        String? at = start;
        while (at != null && !checked.contains(at) && !path.contains(at)) {
          path.add(at);
          at = parents[at];
        }
        if (at != null && path.contains(at)) {
          final loop = path.sublist(path.indexOf(at))..sort();
          await _makeTopLevel((table, loop.first));
        }
        checked.addAll(path);
      }
    }
  }

  Future<void> _makeTopLevel(_Key key) async {
    final row = (await _local(key))!;
    final content = row.record;
    if (content == null) return;
    final version = clock.stamp(cl: row.version.cl, vv: row.version.vv, nowMs: store._nowMs);
    await _put(
      VersionedRecord(
        table: key.$1,
        uuid: key.$2,
        version: version,
        // 其余字段一律不动，几台设备各自改出来才逐字节相同。
        record: SyncRecord(
          table: content.table,
          uuid: content.uuid,
          rev: content.rev,
          updatedAt: content.updatedAt,
          deviceId: content.deviceId,
          deletedAt: content.deletedAt,
          data: {...content.data, 'parent_uuid': null},
        ),
      ),
      clock.seq,
    );
  }

  // --- 冲突与库存 -------------------------------------------------------------

  /// [mine]：输的是本机现有的那一版。
  Future<void> _archive(VersionedRecord lost, VersionedRecord kept, {required bool mine}) async {
    if (lost.record == null) return;
    await db.customStatement(
      'INSERT INTO conflict_history '
      '(table_name, row_uuid, lost_json, kept_json, lost_device, created_ms, state) '
      "VALUES (?, ?, ?, ?, ?, ?, 'new')",
      [
        lost.table,
        lost.uuid,
        jsonEncode(lost.record!.toJson()),
        jsonEncode(kept.record?.toJson() ?? const {}),
        await _deviceOf(lost.version.author, mine: mine),
        store._nowMs,
      ],
    );
    conflicts++;
  }

  /// 空串 = 本机；认不出是哪台（例如它换过编号）时存副本编号。
  Future<String> _deviceOf(String author, {required bool mine}) async {
    if (author == clock.replicaId) return '';
    final rows = await store._query('SELECT device_id FROM p2p_cursors WHERE replica_id = ?', [
      author,
    ]);
    if (rows.isNotEmpty) return rows.first['device_id'] as String;
    if (mine && author == DriftVersionStore.baselineReplica) return '';
    return mine || fromDevice.isEmpty ? 'replica:$author' : fromDevice;
  }

  /// 两人同时「用掉一个」只会留下一边的库存，日志却是两条，所以按日志重算。
  ///
  /// 结果只由日志决定，每台设备算出来都一样，因此不算一次修改、不产生新版本，
  /// 也就不会盖掉别人同时改的名字等内容。没有「创建」日志的物品无从算起，保持原样。
  Future<void> recountItems(Set<String>? uuids) async {
    if (uuids != null && uuids.isEmpty) return;
    final rows = await store._query(
      'SELECT i.id, i.quantity, i.used_count, l.kind, l.delta_quantity '
      'FROM items i JOIN item_logs l ON l.item_id = i.id '
      'WHERE i.deleted_at IS NULL AND l.deleted_at IS NULL '
      '${uuids == null ? '' : 'AND i.uuid IN (SELECT value FROM json_each(?)) '}'
      // 时间只到秒：同一秒里先加后减，避免库存被错误地压到 0。
      "ORDER BY i.id, l.kind <> 'create', l.created_at, l.delta_quantity < 0, l.uuid",
      [if (uuids != null) jsonEncode(uuids.toList())],
    );
    for (var i = 0; i < rows.length;) {
      final item = rows[i];
      var quantity = 0, used = 0;
      final counted = item['kind'] == 'create';
      for (; i < rows.length && rows[i]['id'] == item['id']; i++) {
        final delta = rows[i]['delta_quantity'] as int;
        // 和记录使用时一样，库存不会小于 0。
        quantity = math.max(0, quantity + delta);
        if (rows[i]['kind'] == 'use') used -= delta;
      }
      if (!counted || quantity == item['quantity'] && used == item['used_count']) continue;
      await db.customStatement('UPDATE items SET quantity = ?, used_count = ? WHERE id = ?', [
        quantity,
        used,
        item['id'],
      ]);
      touchedTables.add('items');
    }
  }
}
