import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:drift/drift.dart' show Value, Variable, OrderingTerm, OrderingMode, TableUpdateQuery;
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:uuid/uuid.dart';

import '../core/widgets/media_revision.dart';
import '../data/database/app_database.dart';
import '../data/ledgers/ledger_contracts.dart';
import '../data/recurring/recurring_generator.dart';
import '../sync/sync_backend.dart';
import '../sync/sync_engine.dart';
import '../sync/sync_models.dart';
import '../sync/versions/drift_version_store.dart';
import 'identity/device_identity.dart';
import 'identity/drift_membership_store.dart';
import 'identity/membership.dart';
import 'identity/pairing.dart';
import 'p2p_contracts.dart';
import 'p2p_node.dart';
import 'session/blob_store.dart';
import 'session/drift_blob_references.dart';
import 'session/p2p_session.dart';

/// 一本设备直连账本的同步。网络部分由全 App 共用的 [P2pNode] 提供。
class P2pBackend extends ChangeNotifier implements SyncBackend, P2pLedgerService {
  P2pBackend({
    required this.runtime,
    required this.node,
    this.debounce = const Duration(seconds: 3),
  }) : versions = DriftVersionStore(db: runtime.db, mediaStore: runtime.mediaStore),
       _engine = SyncEngine(db: runtime.db, mediaStore: runtime.mediaStore),
       _store = DriftMembershipStore(runtime.db);

  /// 「我」是哪位成员；进入直连时写入，名单建立后以名单为准。
  static const String memberMetaKey = 'p2p_member_uuid';
  static const String movedMetaKey = 'p2p_moved';

  final LedgerRuntime runtime;
  final P2pNode node;
  final Duration debounce;
  final DriftVersionStore versions;
  final SyncEngine _engine;
  final DriftMembershipStore _store;

  AppDatabase get _db => runtime.db;
  String get localId => runtime.localId;

  MembershipBook? _book;
  DeviceIdentity? _me;
  String _ledgerUuid = '';
  String _ledgerName = '';
  Map<String, String> _memberNames = const {};
  Map<String, P2pDeviceRow> _deviceRows = const {};
  List<ConflictEntry> _conflicts = const [];
  LedgerMoved? _moved;
  int _pending = 0;
  P2pErrorCode? _error;
  bool _localFailure = false;
  final Set<String> _syncing = {};
  DateTime? _lastSyncAt;

  Future<void>? _starting;
  bool _stopped = false, _attached = false;
  StreamSubscription<void>? _changes;
  Timer? _debounceTimer;
  Future<void>? _refreshing;
  bool _refreshAgain = false;
  Future<void>? _round;

  String get ledgerUuid => _ledgerUuid;
  String get ledgerName => _ledgerName;
  MembershipBook? get book => _book;
  bool get attached => _attached;

  /// 本机还在名单里。
  bool get isMember => _me != null && (_book?.roster.isActive(_me!.deviceId) ?? false);

  /// 不在名单里，或对方说本机已被移除（本机可能还没收到那条名单）。
  bool get expelled => !isMember || _error == P2pErrorCode.notMember;

  Iterable<RosterEntry> get _peers =>
      _book?.roster.active.where((e) => e.deviceId != _me?.deviceId) ?? const [];
  Set<String> get peerIds => isMember ? {for (final e in _peers) e.deviceId} : const {};

  void _notify() {
    if (!_stopped) notifyListeners();
  }

  // ---------------------------------------------------------------------------
  // 启动与停止
  // ---------------------------------------------------------------------------

  @override
  LedgerMode get mode => LedgerMode.p2p;

  @override
  Future<void> start() => _starting ??= _start().catchError((Object e) {
    // 失败后允许再试，例如重启手机前安全存储暂时读不出来。
    _starting = null;
    _localFailure = true;
    _notify();
    throw e;
  });

  Future<void> _start() async {
    final me = _me = await node.ensureStarted();
    final ledger = await _ledgerRow();
    _ledgerUuid = ledger.uuid;
    _ledgerName = ledger.name;
    final book = _book = await MembershipBook.open(_store, _ledgerUuid);
    // 正在加入的账本，名单由邀请方给；其余是由本机转成直连的，本机就是创建者。
    if (book.root == null && !node.isJoining(localId)) {
      await book.createRoot(
        me,
        name: await node.deviceName(),
        memberUuid: await _ownMember(),
      );
    }
    if (_stopped) return;
    book.addListener(_onRoster);
    node.addListener(_notify);
    _localFailure = false;
    // 只看账本内容。同步结果、进度也写在这个库里，看它们会自己触发自己。
    _changes = _db
        .tableUpdates(TableUpdateQuery.onAllTables([
          for (final t in _db.allTables)
            if (SyncEngine.tableOrder.contains(t.actualTableName)) t,
        ]))
        .listen((_) => _onDbChanged());
    if (book.root != null) await _attach();
    await _refresh();
    _syncSoon();
  }

  Future<void> _attach() async {
    if (_attached || _stopped) return;
    if (!isMember) {
      _error = P2pErrorCode.notMember;
      await node.register(this, attach: false);
      return;
    }
    _attached = true;
    await node.register(this, attach: true);
  }

  SessionLedger get sessionLedger => SessionLedger(
    ledgerUuid: _ledgerUuid,
    schemaVersion: _db.schemaVersion,
    tables: SyncEngine.tableOrder.toSet(),
    versions: versions,
    members: _book!,
    blobs: FileBlobStore(
      runtime.mediaStore,
      references: () => loadBlobReferences(_db),
      lookup: (key) => lookupBlobReference(_db, key),
    ),
    allowOriginals: () async =>
        node.settings.originalsOnWifi && node.platform.network.allowsOriginals,
    onMoved: (notice, from) => unawaited(_saveMoved(notice, from)),
  );

  @override
  Future<void> stop() async {
    if (_stopped) return;
    _stopped = true;
    _debounceTimer?.cancel();
    try {
      await _starting;
    } catch (_) {}
    await _changes?.cancel();
    _book?.removeListener(_onRoster);
    node.removeListener(_notify);
    await node.unregister(this);
    await _round;
    await _refreshing;
  }

  Future<Ledger> _ledgerRow() async =>
      (await (_db.select(_db.ledgers)
                ..where((l) => l.deletedAt.isNull())
                ..orderBy([(l) => OrderingTerm(expression: l.id)])
                ..limit(1))
              .getSingleOrNull()) ??
      (throw StateError('账本尚未初始化'));

  Future<String> _ownMember() async {
    final saved =
        await _engine.metaGet(memberMetaKey) ?? await _engine.metaGet('member_uuid') ?? '';
    final members =
        await (_db.select(_db.members)
              ..where((m) => m.deletedAt.isNull())
              ..orderBy([
                (m) => OrderingTerm(expression: m.isDefault, mode: OrderingMode.desc),
                (m) => OrderingTerm(expression: m.sortOrder),
                (m) => OrderingTerm(expression: m.id),
              ]))
            .get();
    if (members.any((m) => m.uuid == saved)) return saved;
    if (members.isEmpty) throw StateError('账本里没有成员');
    return members.first.uuid;
  }

  void _onRoster() {
    node.rosterChanged();
    if (!isMember && _attached) {
      _attached = false;
      _error = P2pErrorCode.notMember;
      // 晚一步再停会话：同一次通知里，会话还要先把「已退出」告诉对方。
      scheduleMicrotask(() => unawaited(node.register(this, attach: false)));
    }
    _syncSoon();
    unawaited(_refresh());
  }

  // ---------------------------------------------------------------------------
  // 状态
  // ---------------------------------------------------------------------------

  @override
  LedgerIdentity get identity {
    final me = _book?.roster.entries[_me?.deviceId];
    if (me == null) return LedgerIdentity.local;
    return LedgerIdentity(
      memberUuid: me.memberUuid,
      ownerKey: me.memberUuid,
      displayName: _memberNames[me.memberUuid] ?? '',
    );
  }

  @override
  SyncStatus get status {
    final (phase, message) = _phase();
    return SyncStatus(
      phase: phase,
      pendingCount: _pending,
      lastSyncAt: _lastSyncAt,
      message: message,
    );
  }

  (SyncPhase, String?) _phase() {
    if (_localFailure) return (SyncPhase.error, '本机读写出错，请检查手机剩余空间后重试。');
    if (_syncing.isNotEmpty) return (SyncPhase.syncing, null);
    final error = _error;
    if (error == P2pErrorCode.notMember) return (SyncPhase.error, error!.text);
    if (peerIds.isEmpty) return (SyncPhase.idle, '还没有添加其他设备。');
    return switch (error) {
      P2pErrorCode.directUnavailable => (SyncPhase.directUnavailable, error!.text),
      P2pErrorCode.signalUnavailable => (SyncPhase.offline, error!.text),
      null || P2pErrorCode.peerOffline =>
        peerIds.any(node.isOnline)
            ? (SyncPhase.idle, null)
            : (SyncPhase.waitingPeer, P2pErrorCode.peerOffline.text),
      _ => (SyncPhase.error, error.text),
    };
  }

  void _onDbChanged() {
    if (_stopped) return;
    _debounceTimer?.cancel();
    _debounceTimer = Timer(debounce, () async {
      await _refresh();
      if (_pending > 0) _syncSoon();
    });
  }

  /// 重新读一遍要显示的内容；连续触发时合并。
  Future<void> _refresh() {
    if (_refreshing != null) {
      _refreshAgain = true;
      return _refreshing!;
    }
    return _refreshing = () async {
      try {
        do {
          _refreshAgain = false;
          await _read();
        } while (_refreshAgain && !_stopped);
      } catch (_) {
        // 只是显示用的内容，读不出来时保留上一次的。
      } finally {
        _refreshing = null;
      }
      _notify();
    }();
  }

  Future<void> _read() async {
    final ledger = await _ledgerRow();
    _ledgerName = ledger.name;
    final members = await _db.select(_db.members).get();
    _memberNames = {for (final m in members) m.uuid: m.name};
    final devices = await _db.select(_db.p2pDevices).get();
    _deviceRows = {for (final d in devices) d.deviceId: d};
    final last = [for (final d in devices) d.lastSyncMs ?? 0].fold(0, (a, b) => a > b ? a : b);
    _lastSyncAt = last == 0 ? null : DateTime.fromMillisecondsSinceEpoch(last);
    _pending = peerIds.isEmpty ? 0 : await versions.pendingFor(peerIds);
    final rows =
        await (_db.select(_db.conflictHistory)
              ..orderBy([(c) => OrderingTerm(expression: c.id, mode: OrderingMode.desc)])
              ..limit(500))
            .get();
    _conflicts = [for (final r in rows) _toConflict(r)];
    final moved = await _engine.metaGet(movedMetaKey);
    _moved = null;
    if (moved != null) {
      final json = jsonDecode(moved) as Map<String, dynamic>;
      final notice = MovedNotice.fromJson(json);
      _moved = LedgerMoved(
        serverUrl: notice.serverUrl,
        ledgerUuid: notice.ledgerUuid,
        inviteCode: notice.inviteCode,
        byDeviceName: _deviceName(json['from'] as String? ?? ''),
      );
    }
  }

  // ---------------------------------------------------------------------------
  // 同步
  // ---------------------------------------------------------------------------

  /// 与所有在线设备各同步一次。同一时刻只跑一轮。
  @override
  Future<void> syncNow() => _round ??= _syncAll().whenComplete(() {
    _round = null;
    if (!_again) return;
    _again = false;
    _syncSoon();
  });

  Future<void> _syncAll() async {
    await start();
    if (_stopped || !_attached) return;
    node.poke(_ledgerUuid);
    await node.refreshPresence();
    final targets = [
      for (final e in _peers)
        if (node.isOnline(e.deviceId)) e,
    ];
    if (targets.isEmpty) {
      _error = peerIds.isEmpty
          ? null
          : node.canReachOthers
              ? P2pErrorCode.peerOffline
              : P2pErrorCode.signalUnavailable;
      _notify();
      return;
    }
    await Future.wait([for (final e in targets) _syncWith(e)]);
    await _refresh();
  }

  /// 和每台设备同步到两边都没有遗漏，返回没能同步完的设备名。转化前用。
  Future<List<String>> syncAll({Duration timeout = const Duration(minutes: 3)}) async {
    await start();
    if (!_attached) throw const P2pException(P2pErrorCode.notMember);
    await node.refreshPresence();
    final left = <String>[];
    await Future.wait([
      for (final e in _peers.toList())
        () async {
          try {
            if (!node.isOnline(e.deviceId)) throw const P2pException(P2pErrorCode.peerOffline);
            await _drain(e).timeout(timeout);
          } catch (_) {
            left.add(e.name);
          }
        }(),
    ]);
    await _refresh();
    return left;
  }

  Future<void> _drain(RosterEntry e) async {
    // 已经连着时同步会立刻返回，刚推过去的还要等对方确认收到。
    do {
      await node.sync(_ledgerUuid, _toPeer(e));
      if (await versions.pendingFor({e.deviceId}) == 0) return;
      await Future<void>.delayed(const Duration(milliseconds: 200));
    } while (!_stopped);
  }

  Future<void> _syncWith(RosterEntry entry) async {
    if (!_syncing.add(entry.deviceId)) return;
    _notify();
    try {
      await node.sync(_ledgerUuid, _toPeer(entry));
      _error = null;
    } on P2pException catch (e) {
      // 会话已经开始的，由 onResult 记录；这里补上连都没连上的。
      if (!peerIds.contains(entry.deviceId)) return;
      _error = e.code;
      await _store.recordResult(entry.deviceId, DateTime.now(), error: e.code);
    } finally {
      _syncing.remove(entry.deviceId);
      _notify();
    }
  }

  /// 双方交换完整，包括对方发起的；连接可能还留着等新改动。
  Future<void> onSynced(String deviceId) async {
    if (_stopped) return;
    _error = null;
    _localFailure = false;
    await _store.recordResult(deviceId, DateTime.now());
    await _refresh();
  }

  /// 每次会话结束，包括对方发起的。
  Future<void> onSessionResult(String deviceId, SessionResult result) async {
    if (_stopped) return;
    // 刚把对方移除，连接因此断开，不是本机的问题。
    if (result.error != null && peerIds.contains(deviceId)) {
      _localFailure = result.localFailure;
      if (!result.localFailure) {
        _error = result.error;
        await _store.recordResult(deviceId, DateTime.now(), error: result.error);
      }
    }
    if (result.applied > 0 && !node.isReadOnly(localId)) {
      try {
        // 刚收到新的周期规则时，把到期的补上。
        await RecurringGenerator(_db).generateDue();
      } catch (_) {
        // 下次同步或启动会再试。
      }
    }
    await _refresh();
  }

  void onPresence() {
    _notify();
    _syncSoon();
  }

  /// 正在同步时先把改动推给连着的设备，这一轮结束后再补一轮，照顾刚上线的设备。
  void _syncSoon() {
    if (!_attached || _stopped) return;
    if (_round != null) {
      node.poke(_ledgerUuid);
      _again = true;
      return;
    }
    unawaited(syncNow().catchError((_) {}));
  }

  bool _again = false;

  void presenceLost() => _notify();
  bool get busy => _syncing.isNotEmpty;

  void onSessionProgress(String deviceId, SessionProgress progress) {
    if (progress.blobsDone > 0 && progress.blobsDone == progress.blobsTotal) bumpMediaRevision();
  }

  @override
  void onForeground() => _syncSoon();
  @override
  void onBackground() {}

  @override
  Future<File?> fetchOriginal(String sha256, Directory into) async {
    if (!_attached) return null;
    for (final entry in _peers) {
      if (!node.isOnline(entry.deviceId)) continue;
      try {
        final file = await node.fetchOriginal(_ledgerUuid, _toPeer(entry), sha256);
        if (file == null) continue;
        await into.create(recursive: true);
        return await file.copy(p.join(into.path, 'original-$sha256'));
      } on P2pException {
        continue;
      }
    }
    return null;
  }

  PeerDevice _toPeer(RosterEntry e) => PeerDevice(
    deviceId: e.deviceId,
    publicKey: e.publicKey,
    name: e.name,
    memberUuid: e.memberUuid,
  );

  // ---------------------------------------------------------------------------
  // 设备与配对
  // ---------------------------------------------------------------------------

  @override
  List<PeerDevice> get devices => [
    for (final e in _book?.roster.active ?? const <RosterEntry>[])
      PeerDevice(
        deviceId: e.deviceId,
        publicKey: e.publicKey,
        name: e.name,
        memberUuid: e.memberUuid,
        isSelf: e.deviceId == _me?.deviceId,
        online: node.isOnline(e.deviceId),
        lastSyncAt: switch (_deviceRows[e.deviceId]?.lastSyncMs) {
          final int ms => DateTime.fromMillisecondsSinceEpoch(ms),
          null => null,
        },
        lastError: P2pErrorCode.fromWire(_deviceRows[e.deviceId]?.lastError),
      ),
  ];

  @override
  List<ConnectAttempt> get attempts => node.attempts;

  @override
  Future<PairingSession> invite(InviteAs who) async {
    await start();
    if (!_attached) throw const P2pException(P2pErrorCode.notMember);
    return node.invite(this, () => _resolveMember(who));
  }

  Future<String> _resolveMember(InviteAs who) async {
    switch (who) {
      case InviteMyDevice():
        return identity.memberUuid!;
      case InviteMember(:final memberUuid):
        return memberUuid;
      case InviteNewMember(:final name):
        final ledger = await _ledgerRow();
        final members = await _db.select(_db.members).get();
        final uuid = const Uuid().v4();
        await _db.into(_db.members).insert(
          MembersCompanion.insert(
            uuid: uuid,
            ledgerId: ledger.id,
            name: name.trim(),
            colorSlot: Value(members.length),
            sortOrder: Value(members.length),
            createdAt: DateTime.now(),
            updatedAt: DateTime.now(),
          ),
        );
        return uuid;
    }
  }

  /// 加入方：对方同意后，用同一条连接收下名单和全部数据。
  Future<void> completeJoin(JoinApproval approval) async {
    await start();
    final me = _me!, book = _book!;
    final wasMember = isMember;
    await book.bootstrap(
      root: approval.root,
      remote: approval.members,
      inviter: approval.inviterDeviceId,
      me: me,
    );
    // 本机原来就有这份数据、却不在名单里：可能是系统备份恢复来的，编号不能沿用。
    if (!wasMember) await versions.renewReplica();
    await _engine.metaSet(memberMetaKey, approval.memberUuid);
    await _engine.metaDelete(movedMetaKey);
    _error = null;
    await _attach();
    await node.syncAsJoiner(approval.channel, sessionLedger);
    await _refresh();
  }

  @override
  Future<void> removeDevice(String deviceId) async {
    await start();
    await _book!.remove(_me!, deviceId);
    _syncSoon();
  }

  /// 转成仅本机后把自己移出名单。在线的设备当场就能知道，不在线的由它们互相转告。
  Future<void> leave() async {
    await start();
    if (!isMember) return;
    await Future.wait([
      for (final e in _peers)
        if (node.isOnline(e.deviceId))
          node.connect(_ledgerUuid, _toPeer(e)).timeout(_stepTimeout).catchError((_) {}),
    ]);
    await _book!.remove(_me!, _me!.deviceId);
  }

  static const Duration _stepTimeout = Duration(seconds: 30);

  @override
  Future<void> renameThisDevice(String name) async {
    await start();
    await _book!.rename(_me!, name);
    _syncSoon();
  }

  // ---------------------------------------------------------------------------
  // 转到服务器
  // ---------------------------------------------------------------------------

  @override
  LedgerMoved? get moved => _moved;

  Future<void> notifyMoved(MovedNotice notice) => Future.wait([
    for (final e in _peers)
      if (node.isOnline(e.deviceId))
        node
            .sendMoved(_ledgerUuid, _toPeer(e), notice)
            .timeout(_stepTimeout)
            .catchError((_) {}),
  ]);

  Future<void> _saveMoved(MovedNotice notice, String from) async {
    await _engine.metaSet(movedMetaKey, jsonEncode({...notice.toJson(), 'from': from}));
    await _refresh();
  }

  // ---------------------------------------------------------------------------
  // 冲突
  // ---------------------------------------------------------------------------

  @override
  List<ConflictEntry> get conflicts => _conflicts;

  String _deviceName(String device) {
    if (device.isEmpty || device == _me?.deviceId) return '本机';
    return _book?.roster.entries[device]?.name ?? '其他设备';
  }

  ConflictEntry _toConflict(ConflictRow r) {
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
      lostDeviceName: _deviceName(r.lostDevice),
      createdAt: DateTime.fromMillisecondsSinceEpoch(r.createdMs),
      state: switch (r.state) {
        'restored' => ConflictState.restored,
        'seen' => ConflictState.seen,
        _ => ConflictState.fresh,
      },
      keptDeleted: kept.isEmpty || kept['deleted_at'] != null,
    );
  }

  @override
  Future<void> restoreConflict(int id) async {
    final row =
        await (_db.select(_db.conflictHistory)..where((c) => c.id.equals(id))).getSingleOrNull();
    if (row == null) return;
    final lost = SyncRecord.fromJson(jsonDecode(row.lostJson) as Map<String, dynamic>);
    await _db.transaction(() async {
      final current = await _db
          .customSelect('SELECT rev FROM ${_table(row.tableKey)} WHERE uuid = ?',
              variables: [Variable.withString(row.rowUuid)])
          .getSingleOrNull();
      // 当作一次普通的新修改写入：触发器会给它一个比现在都新的版本，再传给其他设备。
      await _engine.applyExact(SyncRecord(
        table: lost.table,
        uuid: lost.uuid,
        rev: (current?.read<int>('rev') ?? lost.rev) + 1,
        updatedAt: DateTime.now().toUtc().toIso8601String(),
        deviceId: _db.deviceId,
        deletedAt: lost.deletedAt,
        data: lost.data,
      ));
      await _setConflictState(id, 'restored');
    });
    _engine.notifyTables({row.tableKey});
    _db.markTablesUpdated([_db.rowVersions, _db.conflictHistory]);
    await _refresh();
  }

  static String _table(String name) => SyncEngine.tableOrder.contains(name)
      ? name
      : throw ArgumentError.value(name, 'table');

  Future<void> _setConflictState(int id, String state) => (_db.update(
    _db.conflictHistory,
  )..where((c) => c.id.equals(id))).write(ConflictHistoryCompanion(state: Value(state)));

  @override
  Future<void> markConflictsSeen() async {
    await (_db.update(_db.conflictHistory)..where((c) => c.state.equals('new'))).write(
      const ConflictHistoryCompanion(state: Value('seen')),
    );
    await _refresh();
  }
}
