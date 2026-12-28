import 'dart:async';
import 'dart:convert';

import 'package:drift/drift.dart';
import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:uuid/uuid.dart';

import '../../sync/sync_backend.dart';
import '../../sync/thumbnail_upgrader.dart';
import '../../sync/versions/drift_version_store.dart';
import '../backup/handoff.dart';
import '../backup/handoff_snapshot.dart';
import '../database/app_database.dart';
import '../database/ledger_lock.dart';
import '../database/write_marks.dart';
import '../media/media_store.dart';
import '../recurring/recurring_generator.dart';
import '../recurring/recurring_schedule.dart';
import '../repositories/item_repository.dart';
import '../seed/seed_data.dart';
import 'ledger_contracts.dart';
import 'ledger_preferences.dart';
import 'ledger_registry.dart';
import 'ledger_storage.dart';

part 'handoff_registration.dart';

/// 账本库里的标记：转化已经切换成功，只差恢复可写。
const String convertedMetaKey = 'convert_done';

/// 按同步方式创建后端；本文件不认识具体的服务器或直连实现。
typedef LedgerBackendFactory = SyncBackend Function(LedgerRuntime runtime, LedgerMode mode);

/// 启动时调用一次：登记老账本、收拾上次没做完的事、打开当前账本。
///
/// 界面出来以后再调 [DriftLedgerManager.startBackgroundTasks]。
Future<DriftLedgerManager> bootstrapLedgers({
  required SharedPreferences prefs,
  required LedgerBackendFactory backendFactory,
  LedgerStorage storage = const DeviceLedgerStorage(),
  void Function(DriftLedgerManager manager)? onCreated,
}) async {
  // 每本账一个库文件，同时开着几本是正常的，不是误开了同一个库。
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
  var deviceId = prefs.getString('device.id');
  if (deviceId == null || deviceId.isEmpty) {
    deviceId = const Uuid().v4();
    await prefs.setString('device.id', deviceId);
  }
  final manager = DriftLedgerManager._(
    registry: LedgerRegistry(storage.openDatabase(LedgerRegistry.databaseName)),
    storage: storage,
    prefs: prefs,
    deviceId: deviceId,
    backendFactory: backendFactory,
  );
  // 后端在打开账本时就会启动，可能马上要用到账本管理。
  onCreated?.call(manager);
  await manager._bootstrap();
  return manager;
}

class DriftLedgerManager extends ChangeNotifier implements LedgerManager {
  DriftLedgerManager._({
    required this._registry,
    required this.storage,
    required this.prefs,
    required this.deviceId,
    required this.backendFactory,
  });

  final LedgerRegistry _registry;
  final LedgerStorage storage;

  /// 全局设置；某本账用的见 [LedgerPreferences.scope]。
  final SharedPreferences prefs;
  final String deviceId;
  final LedgerBackendFactory backendFactory;

  final Map<String, LocalLedgerRow> _rows = {};
  final Map<String, LedgerRuntime> _runtimes = {};
  final Map<String, StreamSubscription<void>> _subscriptions = {};

  /// 正在工作的后端；不在里面的要么没启动过，要么已经停了。
  final Map<String, SyncBackend> _running = {};
  final Set<SyncBackend> _stopped = Set.identity();
  final Map<SyncBackend, void Function()> _backendListeners = Map.identity();
  String? _activeId;

  /// 平时用的那本；[_activeId] 只在设置别的账本时和它不同。
  String? _currentId;
  bool _backgroundStarted = false;
  bool _disposed = false;

  Future<void> _queue = Future.value();

  // ---------------------------------------------------------------------------
  // 启动
  // ---------------------------------------------------------------------------

  Future<void> _bootstrap() async {
    await _removePendingFiles();
    if ((await _registry.select(_registry.localLedgers).get()).isEmpty) {
      // 老用户的账本原地登记，不移动也不复制；全新安装的第一本账也用同样的位置。
      // 编号固定：登记完还没打开就被杀，下次接着来也还是这一本。
      await _registry.into(_registry.localLedgers).insert(
        LocalLedgersCompanion.insert(
          localId: AppDatabase.firstLedgerId,
          dbName: 'tuantuan_ledger',
          mediaRoot: '',
          name: '',
          mode: LedgerMode.local.name,
          state: LedgerState.ready.name,
          sort: 0,
          createdAt: DateTime.now().millisecondsSinceEpoch,
        ),
        mode: InsertMode.insertOrIgnore,
      );
    }
    await _loadRows();

    final saved = await _registry.activeId();
    final candidates = [
      if (_rows.containsKey(saved)) saved!,
      ...(_rows.values.toList()
            ..sort((a, b) => (b.lastOpenedAt ?? 0).compareTo(a.lastOpenedAt ?? 0)))
          .map((r) => r.localId)
          .where((id) => id != saved),
    ];
    // 某一本坏了不能让其他账本也打不开。
    for (final (i, id) in candidates.indexed) {
      try {
        await _openLocked(id);
        _activeId = _currentId = id;
        break;
      } catch (_) {
        if (i == candidates.length - 1) rethrow;
      }
    }
    await _updateBackend(_activeId!);
  }

  /// 界面显示之后调用：升级旧缩略图，并打开需要在后台同步的直连账本。
  void startBackgroundTasks() {
    if (_backgroundStarted) return;
    _backgroundStarted = true;
    _runtimes.values.forEach(_upgradeThumbnails);
    for (final row in _rows.values) {
      if (row.mode == LedgerMode.p2p.name && row.state != LedgerState.archived.name) {
        unawaited(open(row.localId).then<void>((_) {}, onError: (_) {}));
      }
    }
  }

  /// App 可能连续运行很多天：回到前台时把新到期的周期账单补上。重复调用不会重复生成。
  ///
  /// [pendingOnly] 时跳过今天已经补成功的账本。成功与否记在 RecurringGenerator 里，
  /// 同步、直连和这里共用，失败后当天回前台还会重试。
  Future<void> generateDue({bool pendingOnly = false}) async {
    for (final runtime in _runtimes.values.toList()) {
      if (_rows[runtime.localId]?.state != LedgerState.ready.name) continue;
      if (pendingOnly && RecurringGenerator.doneDayFor(runtime.db) == dateOnly(DateTime.now())) continue;
      await _generateDue(runtime.db);
    }
  }

  /// 失败不往外抛：不能挡住启动和别的账本。
  Future<void> _generateDue(AppDatabase db) async {
    final now = DateTime.now();
    try {
      await RecurringGenerator(db).generateDue(now: now);
    } catch (_) {
      // RecurringGenerator 已经清掉成功记录，下次回前台会重试。
    }
  }

  void _upgradeThumbnails(LedgerRuntime r) {
    if (_rows[r.localId]?.state == LedgerState.handoff.name) return;
    // 失败不影响记账，下次启动会再试。
    unawaited(
      ThumbnailUpgrader(
        db: r.db,
        mediaStore: r.mediaStore,
      ).run().then<void>((_) {}, onError: (_) {}),
    );
  }

  /// 新建、删除到一半被杀留下的文件。
  Future<void> _removePendingFiles() async {
    for (final p in await _registry.select(_registry.pendingRemovals).get()) {
      try {
        await _removeFiles(p.localId, p.dbName, p.mediaRoot);
      } catch (_) {
        // 删不掉不能挡住启动，记录还在，下次再删。
      }
    }
  }

  Future<void> _removeFiles(String localId, String dbName, String mediaRoot) async {
    await storage.deleteDatabase(dbName);
    await storage.deleteMedia(mediaRoot);
    await LedgerPreferences.removeAll(prefs, localId);
    await (_registry.delete(
      _registry.pendingRemovals,
    )..where((p) => p.localId.equals(localId))).go();
  }

  // ---------------------------------------------------------------------------
  // 查询
  // ---------------------------------------------------------------------------

  @override
  List<LocalLedger> get ledgers => [for (final row in _rows.values) _toLedger(row)];

  @override
  LedgerRuntime get active => _opened(_activeId);

  @override
  LedgerRuntime get current => _opened(_currentId);

  LedgerRuntime _opened(String? id) =>
      _runtimes[id] ?? (throw StateError('还没有打开的账本'));

  LocalLedger _toLedger(LocalLedgerRow r) => LocalLedger(
    localId: r.localId,
    name: r.name,
    mode: _enum(LedgerMode.values, r.mode, LedgerMode.local),
    state: _enum(LedgerState.values, r.state, LedgerState.ready),
    ledgerUuid: r.ledgerUuid,
    createdAt: DateTime.fromMillisecondsSinceEpoch(r.createdAt),
    lastOpenedAt: r.lastOpenedAt == null
        ? null
        : DateTime.fromMillisecondsSinceEpoch(r.lastOpenedAt!),
  );

  static T _enum<T extends Enum>(List<T> values, String? name, T fallback) =>
      values.firstWhere((v) => v.name == name, orElse: () => fallback);

  LocalLedgerRow _row(String localId) =>
      _rows[localId] ?? (throw StateError('本机没有这本账'));

  Future<void> _loadRows() async {
    final rows = await (_registry.select(_registry.localLedgers)..orderBy([
          (t) => OrderingTerm.asc(t.sort),
          (t) => OrderingTerm.asc(t.createdAt),
          (t) => OrderingTerm.asc(t.localId),
        ]))
        .get();
    _rows
      ..clear()
      ..addEntries([for (final r in rows) MapEntry(r.localId, r)]);
  }

  void _notifyRows() {
    if (!_disposed) notifyListeners();
  }

  Future<void> _updateRow(String localId, LocalLedgersCompanion change) async {
    await (_registry.update(
      _registry.localLedgers,
    )..where((t) => t.localId.equals(localId))).write(change);
    await _loadRows();
    _notifyRows();
  }

  // ---------------------------------------------------------------------------
  // 打开与切换
  // ---------------------------------------------------------------------------

  /// 打开、切换、新建、删除一件一件来，不会同时动同一本账。
  Future<T> _serial<T>(Future<T> Function() body) {
    final result = _queue.then((_) => body());
    _queue = result.then<void>((_) {}, onError: (_) {});
    return result;
  }

  @override
  Future<LedgerRuntime> open(String localId) async {
    final opened = _runtimes[localId];
    if (opened != null) return opened;
    return _serial(() async {
      final runtime = await _openLocked(localId);
      await _updateBackend(localId);
      return runtime;
    });
  }

  Future<LedgerRuntime> _openLocked(String localId) async {
    final opened = _runtimes[localId];
    if (opened != null) return opened;
    var row = _row(localId);
    final db = AppDatabase(
      storage.openDatabase(row.dbName).interceptWith(ReadOnlyErrors()),
      deviceId: deviceId,
      localId: localId,
    );
    try {
      if (await _finishConversion(db, row)) row = _row(localId);
      if (row.state == LedgerState.handoff.name && await _handoffVerified(db)) {
        // 已完成各自账本事务，仅登记未落盘。
        await _updateRow(localId, const LocalLedgersCompanion(state: Value('ready')));
        row = _row(localId);
      }
      await _applyLock(db, row.state);
      final mediaStore = MediaStore(await storage.mediaParent(row.mediaRoot));
      final mode = await _readMode(db);
      await _prepareData(db, mode, _enum(LedgerState.values, row.state, LedgerState.ready));
      await mediaStore.ensureDirectories();
      final runtime = LedgerRuntime(
        localId: localId,
        db: db,
        mediaStore: mediaStore,
        backendFactory: (r) => backendFactory(r, mode),
      );
      _runtimes[localId] = runtime;
      // 打开途中状态又变了，以最新的为准。
      final now = _rows[localId]?.state;
      if (now != null && now != row.state) await _applyLock(db, now);
      await _refreshRow(localId);
      _subscriptions[localId] = db
          .tableUpdates(TableUpdateQuery.onTable(db.ledgers))
          .listen((_) => unawaited(_refreshRow(localId).catchError((_) {})));
      if (_backgroundStarted) _upgradeThumbnails(runtime);
      return runtime;
    } catch (_) {
      _runtimes.remove(localId);
      await db.close();
      rethrow;
    }
  }

  static const _readOnlyReasons = {
    LedgerState.handoff: '这本账还在等待核对同步身份，暂时只读。',
    LedgerState.joining: '这本账还没传完，暂时不能修改。',
    LedgerState.converting: '这本账的转化还没完成，暂时不能修改。到这本账的设置里处理。',
    LedgerState.archived: '这本账只能查看，不能修改。',
  };

  Future<void> _applyLock(AppDatabase db, String state) async {
    final LedgerState parsed = _enum(LedgerState.values, state, LedgerState.ready);
    final reason = _readOnlyReasons[parsed];
    await (reason == null ? db.unlock() : db.lock(reason));
  }

  /// 转化已经切换成功、还没来得及恢复可写就被杀：数据和同步方式都是新的，接着用就行。
  Future<bool> _finishConversion(AppDatabase db, LocalLedgerRow row) async {
    final done = await (db.select(
      db.syncMeta,
    )..where((m) => m.key.equals(convertedMetaKey))).getSingleOrNull();
    if (done == null) return false;
    if (row.state == LedgerState.converting.name) {
      await _updateRow(row.localId, LocalLedgersCompanion(state: Value(LedgerState.ready.name)));
    }
    await (db.delete(db.syncMeta)..where((m) => m.key.equals(convertedMetaKey))).go();
    return true;
  }

  /// 每次打开都要补齐的数据，全部可以重复执行。
  Future<void> _prepareData(AppDatabase db, LedgerMode mode, LedgerState state) async {
    // 正在加入的还没收完；转化中和已归档的只读。
    if (state != LedgerState.ready) return;
    if (mode != LedgerMode.p2p) await seedIfNeeded(db);
    try {
      await seedDefaultItemTypes(db);
    } catch (_) {
      // 默认物品类型补齐失败不阻塞启动。
    }
    await _generateDue(db);
  }

  /// 以账本库里的为准。老版本没写过这一项：登录着服务器同步的就是服务器账本。
  Future<LedgerMode> _readMode(AppDatabase db) async {
    final meta = {
      for (final m
          in await (db.select(db.syncMeta)
                ..where((m) => m.key.isIn(const [syncModeMetaKey, 'token', 'ledger_uuid'])))
              .get())
        m.key: m.value,
    };
    final saved = meta[syncModeMetaKey];
    if (saved != null) return _enum(LedgerMode.values, saved, LedgerMode.local);
    final loggedIn = (meta['token'] ?? '').isNotEmpty || (meta['ledger_uuid'] ?? '').isNotEmpty;
    if (!loggedIn) return LedgerMode.local;
    await _writeMode(db, LedgerMode.server);
    return LedgerMode.server;
  }

  Future<void> _writeMode(AppDatabase db, LedgerMode mode) => db
      .into(db.syncMeta)
      .insertOnConflictUpdate(
        SyncMetaCompanion.insert(key: syncModeMetaKey, value: mode.name),
      );

  Future<Ledger?> _ledgerRow(AppDatabase db) =>
      (db.select(db.ledgers)
            ..where((l) => l.deletedAt.isNull())
            ..orderBy([(l) => OrderingTerm.asc(l.id)])
            ..limit(1))
          .getSingleOrNull();

  /// 登记库里的名称、方式只是缓存，和账本库对不上时改成账本库的。
  Future<void> _refreshRow(String localId) async {
    final db = _runtimes[localId]?.db;
    if (db == null) return;
    final ledger = await _ledgerRow(db);
    final mode = await _readMode(db);
    final row = _rows[localId];
    if (row == null) return;
    final name = ledger?.name ?? row.name;
    final uuid = ledger?.uuid ?? row.ledgerUuid;
    if (row.name == name && row.ledgerUuid == uuid && row.mode == mode.name) return;
    await _updateRow(
      localId,
      LocalLedgersCompanion(
        name: Value(name),
        ledgerUuid: Value(uuid),
        mode: Value(mode.name),
      ),
    );
  }

  @override
  Future<void> activate(String localId) => _serial(() async {
    final previous = {_activeId, _currentId};
    // 先确认能打开，失败就留在原来的账本。
    final next = await _openLocked(localId);
    if (_stopped.contains(next.backend)) await _rebuildBackend(next);
    await _registry.setActiveId(localId);
    _activeId = _currentId = localId;
    await _updateRow(
      localId,
      LocalLedgersCompanion(lastOpenedAt: Value(DateTime.now().millisecondsSinceEpoch)),
    );
    // 服务器的「当前账本」跟着账号走，两本服务器账本同时同步会记串，
    // 所以先停掉原来的再启动新的。数据库不关，界面上还没结束的查询不会报错。
    for (final id in previous) {
      if (id != null && id != localId) await _updateBackend(id);
    }
    await _updateBackend(localId);
  });

  @override
  Future<void> visit(String localId) => _serial(() async {
    final next = await _openLocked(localId);
    if (_stopped.contains(next.backend)) await _rebuildBackend(next);
    final previous = _activeId;
    _activeId = localId;
    if (!_disposed) notifyListeners();
    if (previous != null && previous != localId) await _updateBackend(previous);
    await _updateBackend(localId);
  });

  @override
  void closeVisit() {
    final visited = _activeId;
    if (visited == null || visited == _currentId) return;
    _activeId = _currentId;
    if (!_disposed) notifyListeners();
    unawaited(_serial(() => _updateBackend(visited)).catchError((_) {}));
  }

  // ---------------------------------------------------------------------------
  // 同步后端
  // ---------------------------------------------------------------------------

  /// 直连账本一直在后台同步，其他方式只同步当前账本和正在设置的那本。
  /// 转化中保持原样，由转化流程自己控制。
  Future<void> _updateBackend(String localId) async {
    final runtime = _runtimes[localId];
    final row = _rows[localId];
    if (runtime == null || row == null || row.state == LedgerState.converting.name) return;
    final wanted =
        row.state != LedgerState.archived.name &&
        !(row.state == LedgerState.handoff.name && row.mode == LedgerMode.p2p.name) &&
        (row.mode == LedgerMode.p2p.name || localId == _activeId || localId == _currentId);
    if (wanted == _running.containsKey(localId)) return;
    if (!wanted) return _stopBackend(localId);
    // 停过的后端不保证还能再启动，换一个新的。
    if (_stopped.contains(runtime.backend)) await _rebuildBackend(runtime);
    _startBackend(runtime);
  }

  void _startBackend(LedgerRuntime runtime) {
    final backend = runtime.backend;
    _running[runtime.localId] = backend;
    // 登录、退出会改同步方式，登记的也要跟着改。
    void check() {
      final row = _rows[runtime.localId];
      if (row != null && row.mode != backend.mode.name) {
        unawaited(_refreshRow(runtime.localId).catchError((_) {}));
      }
    }

    backend.addListener(check);
    _backendListeners[backend] = check;
    // 不等它：可能要连网，不能挡住界面。错误由后端自己的状态反映。
    unawaited(Future.sync(backend.start).catchError((_) {}));
  }

  Future<void> _stopBackend(String localId) async {
    final backend = _running.remove(localId);
    if (backend == null) return;
    _stopped.add(backend);
    if (_backendListeners.remove(backend) case final check?) backend.removeListener(check);
    try {
      await backend.stop();
    } catch (_) {
      // 停止时出错也不再用它，之后会换新的。
    }
  }

  Future<void> _rebuildBackend(LedgerRuntime runtime) async {
    _stopped.remove(runtime.backend);
    runtime.backend = backendFactory(runtime, await _readMode(runtime.db));
    if (!_disposed) notifyListeners();
  }

  /// 停掉一本账的同步，等它不再写库才返回。之后用 [reloadBackend] 或 [setState] 恢复。
  Future<void> suspendBackend(String localId) => _serial(() => _stopBackend(localId));

  @override
  Future<void> reloadBackend(String localId) => _serial(() async {
    final runtime = _runtimes[localId] ?? (throw StateError('账本没有打开'));
    await _stopBackend(localId);
    await _refreshRow(localId);
    await _rebuildBackend(runtime);
    await _updateBackend(localId);
  });

  // ---------------------------------------------------------------------------
  // 新建、改名、状态、删除
  // ---------------------------------------------------------------------------

  @override
  Future<LocalLedger> create({
    required String name,
    required LedgerMode mode,
    String? ledgerUuid,
    LedgerState state = LedgerState.ready,
    bool seed = true,
  }) => _serial(() async {
    final trimmed = name.trim();
    if (trimmed.isEmpty) throw ArgumentError.value(name, 'name', '账本名称不能为空');
    if (ledgerUuid != null &&
        _rows.values.any(
          (r) => r.ledgerUuid == ledgerUuid && r.state != LedgerState.archived.name,
        )) {
      throw StateError('本机已经有这本账了');
    }
    final uuid = ledgerUuid ?? const Uuid().v4();
    final localId = const Uuid().v4().replaceAll('-', '');
    final dbName = 'ledger_$localId';
    final mediaRoot = 'ledgers/$localId';
    // 先记下要用的文件，再写内容，最后才登记成账本。
    // 中途被杀时，下次启动把这些文件删掉，不会留下半本账。
    await _registry.into(_registry.pendingRemovals).insert(
      PendingRemovalsCompanion.insert(localId: localId, dbName: dbName, mediaRoot: mediaRoot),
    );
    try {
      await _writeNewLedger(
        localId: localId,
        dbName: dbName,
        mediaRoot: mediaRoot,
        name: trimmed,
        uuid: uuid,
        mode: mode,
        seed: seed,
      );
      await _registry.transaction(() async {
        final sorts = _rows.values.map((r) => r.sort);
        await _registry.into(_registry.localLedgers).insert(
          LocalLedgersCompanion.insert(
            localId: localId,
            dbName: dbName,
            mediaRoot: mediaRoot,
            name: trimmed,
            mode: mode.name,
            state: state.name,
            ledgerUuid: Value(uuid),
            sort: sorts.isEmpty ? 0 : sorts.reduce((a, b) => a > b ? a : b) + 1,
            createdAt: DateTime.now().millisecondsSinceEpoch,
          ),
        );
        await (_registry.delete(
          _registry.pendingRemovals,
        )..where((p) => p.localId.equals(localId))).go();
      });
    } catch (_) {
      // 清理失败也没关系，下次启动会再删。
      await _removeFiles(localId, dbName, mediaRoot).catchError((_) {});
      rethrow;
    }
    await _loadRows();
    _notifyRows();
    return _toLedger(_row(localId));
  });

  /// 迁移文件全部写完才一次性登记。未登记的文件由启动时的清理流程接管。
  Future<List<LocalLedger>> restoreLocalBatch({
    required String digest,
    required List<({String name, bool archived})> entries,
    required Future<void> Function(int, AppDatabase, MediaStore, String) restore,
  }) => _serial(() async {
    final key = 'legacy-import:$digest';
    final previous = await (_registry.select(_registry.registryMeta)
          ..where((m) => m.key.equals(key))).getSingleOrNull();
    if (previous != null && previous.value.split(',').any(_rows.containsKey)) {
      throw StateError('这份文件已经导入过，请在账本列表中查看');
    }
    final pending = <PendingRemoval>[];
    final rows = <LocalLedgerRow>[];
    var sort = _rows.values.fold(0, (int max, row) => row.sort > max ? row.sort : max);
    try {
      for (final (index, entry) in entries.indexed) {
        final id = const Uuid().v4().replaceAll('-', '');
        final uuid = const Uuid().v4();
        final files = PendingRemoval(localId: id, dbName: 'ledger_$id', mediaRoot: 'ledgers/$id');
        await _registry.into(_registry.pendingRemovals).insert(files);
        pending.add(files);
        final db = AppDatabase(storage.openDatabase(files.dbName), deviceId: deviceId, localId: id);
        try {
          final media = MediaStore(await storage.mediaParent(files.mediaRoot));
          await restore(index, db, media, uuid);
        } finally {
          await db.close();
        }
        rows.add(LocalLedgerRow(
          localId: id, dbName: files.dbName, mediaRoot: files.mediaRoot,
          name: entry.name, ledgerUuid: uuid, mode: LedgerMode.local.name,
          state: (entry.archived ? LedgerState.archived : LedgerState.ready).name,
          sort: ++sort, createdAt: DateTime.now().millisecondsSinceEpoch,
        ));
      }
      await _registry.transaction(() async {
        for (final row in rows) {
          await _registry.into(_registry.localLedgers).insert(row);
          await (_registry.delete(_registry.pendingRemovals)
                ..where((p) => p.localId.equals(row.localId))).go();
        }
        await _registry.into(_registry.registryMeta).insertOnConflictUpdate(
          RegistryMetaCompanion.insert(key: key, value: rows.map((r) => r.localId).join(',')),
        );
      });
    } catch (_) {
      for (final file in pending) {
        await _removeFiles(file.localId, file.dbName, file.mediaRoot).catchError((_) {});
      }
      rethrow;
    }
    for (final row in rows) {
      _rows[row.localId] = row;
    }
    if (!_disposed) notifyListeners();
    return rows.map(_toLedger).toList();
  });

  Future<void> _writeNewLedger({
    required String localId,
    required String dbName,
    required String mediaRoot,
    required String name,
    required String uuid,
    required LedgerMode mode,
    required bool seed,
  }) async {
    final db = AppDatabase(
      storage.openDatabase(dbName),
      deviceId: deviceId,
      localId: localId,
    );
    try {
      final mediaStore = MediaStore(await storage.mediaParent(mediaRoot));
      await db.transaction(() async {
        if (seed) {
          await seedIfNeeded(db, ledgerName: name, ledgerUuid: uuid);
          await seedDefaultItemTypes(db);
        } else {
          // 加入别人的账本：占位的这一行时间记为 0，对方的一到就换掉，也不往外传。
          await db.applyingRemote(
            () => db.into(db.ledgers).insert(
              LedgersCompanion.insert(
                uuid: uuid,
                name: name,
                createdAt: DateTime.fromMillisecondsSinceEpoch(0),
                updatedAt: DateTime.fromMillisecondsSinceEpoch(0),
              ),
            ),
          );
        }
        if (mode == LedgerMode.p2p) {
          await DriftVersionStore(db: db, mediaStore: mediaStore).rebuildBaseline();
        }
        // 仅本机不写：之后登录服务器同步时，打开时会自动认成服务器账本。
        if (mode != LedgerMode.local) await _writeMode(db, mode);
      });
    } finally {
      await db.close();
    }
  }

  @override
  Future<void> rename(String localId, String name) async {
    final trimmed = name.trim();
    if (trimmed.isEmpty) throw ArgumentError.value(name, 'name', '账本名称不能为空');
    final db = (await open(localId)).db;
    final ledger = await _ledgerRow(db);
    if (ledger == null) throw StateError('账本尚未初始化');
    if (ledger.name != trimmed) {
      Future<void> write() => (db.update(db.ledgers)..where((l) => l.id.equals(ledger.id))).write(
        LedgersCompanion(
          name: Value(trimmed),
          updatedAt: Value(DateTime.now()),
          rev: Value(ledger.rev + 1),
        ),
      );
      // 归档的账本不能记账，但可以改名，好和新的那本区分开。
      await (_row(localId).state == LedgerState.archived.name ? db.whileLocked(write) : write());
    }
    await _refreshRow(localId);
  }

  // 重启补登记和正常接管必须看到同一份完整的核验结果。
  Future<bool> _handoffVerified(AppDatabase db) async {
    final flags = await (db.select(db.syncMeta)
          ..where((m) => m.key.isIn(['handoff_verified', 'handoff_pending'])))
        .get();
    return flags.length == 1 && flags.single.key == 'handoff_verified' && flags.single.value == '1';
  }

  @override
  Future<void> setState(String localId, LedgerState state) async {
    final row = _row(localId);
    final db = _runtimes[localId]?.db;
    if (row.state == LedgerState.handoff.name) {
      if (db == null || state != LedgerState.ready || !await _handoffVerified(db)) {
        throw StateError('请先完成交接核对');
      }
    }
    // 先锁再登记、先登记再解锁：中途失败时宁可多锁一会，也不能让只读的账本被改。
    if (db != null && state != LedgerState.ready) await _applyLock(db, state.name);
    await _updateRow(localId, LocalLedgersCompanion(state: Value(state.name)));
    if (db != null && state == LedgerState.ready) await _applyLock(db, state.name);
    // 不等待：可能正是后端自己在同步途中改的状态，等它停下来就互相卡住了。
    unawaited(_serial(() => _updateBackend(localId)).catchError((_) {}));
  }

  @override
  Future<void> deleteLocal(String localId) => _serial(() async {
    final row = _row(localId);
    if (row.state == LedgerState.handoff.name) throw StateError('请先完成交接核对');
    if (localId == _activeId || localId == _currentId) throw StateError('这本账正在使用，请先切换到别的账本');
    await _stopBackend(localId);
    // 先从登记里拿掉并记下要删的文件：删到一半被杀，下次启动接着删。
    await _registry.transaction(() async {
      await _registry.into(_registry.pendingRemovals).insertOnConflictUpdate(
        PendingRemovalsCompanion.insert(
          localId: localId,
          dbName: row.dbName,
          mediaRoot: row.mediaRoot,
        ),
      );
      await (_registry.delete(
        _registry.localLedgers,
      )..where((t) => t.localId.equals(localId))).go();
    });
    await _loadRows();
    _notifyRows();
    await _subscriptions.remove(localId)?.cancel();
    await _runtimes.remove(localId)?.db.close();
    try {
      await _removeFiles(localId, row.dbName, row.mediaRoot);
    } catch (_) {
      // 账本已经从登记里拿掉了；剩下的文件下次启动会接着删。
    }
  });

  /// 停掉所有后端并关闭数据库；正常使用不需要，进程退出和测试时用。
  Future<void> close() => _serial(() async {
    _disposed = true;
    for (final id in _running.keys.toList()) {
      await _stopBackend(id);
    }
    for (final s in _subscriptions.values) {
      await s.cancel();
    }
    _subscriptions.clear();
    for (final r in _runtimes.values) {
      await r.db.close();
    }
    _runtimes.clear();
    await _registry.close();
  });
}
