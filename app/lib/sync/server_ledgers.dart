import '../data/demo_cleanup.dart';
import '../data/ledgers/ledger_contracts.dart';
import 'convert/auto_backup.dart';
import 'server_account.dart';
import 'server_backend.dart';
import 'sync_models.dart';

/// 服务器账本和本机账本之间的事：新建、加入、下载、上传。
///
/// 每本账是独立的数据库，所以这里只会新增，任何时候都不清空已有账本。
/// [activate] 为 false 时做完不切换，留在原来的账本。
class ServerLedgers {
  ServerLedgers({required this.manager, required this._remote});

  final LedgerManager manager;

  /// 用哪个账号；没登录时为 null。每次用都重新取，登录后不用重建。
  final RemoteLedgers? Function() _remote;

  RemoteLedgers get _signedIn =>
      _remote() ?? (throw const SyncException('请先登录账号'));

  Future<LocalLedger> create(String name, {bool activate = true}) =>
      _add((r) => r.create(name.trim()), seed: true, activate: activate);

  Future<LocalLedger> join(String code, {bool activate = true}) =>
      _add((r) => r.join(code.trim()), seed: false, activate: activate);

  /// 打开服务器上的一本账：本机有就直接用，没有就下载。
  Future<LocalLedger> open(LedgerSummary ledger, {bool activate = true}) => _add(
    (r) => r.open(ledger.uuid),
    seed: false,
    activate: activate,
    knownUuid: ledger.uuid,
  );

  /// 把本机的账本传到服务器，以后就是服务器同步。这本账以前在这个账号里、
  /// 本机又没有另一份时接回原来那本，否则在服务器上新建一本。
  Future<void> upload(String localId, {required String name}) async {
    final remote = _signedIn;
    final ledger = manager.ledgers.firstWhere((l) => l.localId == localId);
    final runtime = await manager.open(localId);
    final backend = runtime.backend;
    if (ledger.mode != LedgerMode.local || !ledger.writable || backend is! ServerBackend) {
      throw const SyncException('这本账现在不能上传，请先处理完上一次的操作');
    }
    final demo = await DemoDataCleanup(
      db: runtime.db,
      mediaStore: runtime.mediaStore,
      prefs: backend.service.prefs,
    ).inspect();
    if (demo.billCount > 0 || demo.attachmentCount > 0) {
      throw const SyncException('这本账里还有演示数据，请先在「我的 › 同步与更多」里清空');
    }
    final uuid = ledger.ledgerUuid;
    final known = uuid != null &&
        localCopyOf(uuid) == null &&
        (await remote.list()).any((l) => l.uuid == uuid);
    await AutoBackup.create(runtime);
    final session = known ? await remote.open(uuid) : await remote.create(name.trim());
    await backend.service.init();
    await backend.service.attach(remote.credentials, session, keepOtherMembers: !known);
  }

  Future<LedgerSummary> find(String ledgerUuid) async =>
      (await _signedIn.list()).where((l) => l.uuid == ledgerUuid).firstOrNull ??
      (throw const SyncException('你的账号里没有这本账，可能已经删除或退出了'));

  /// 从服务器上删除，还有别人在用的就只是自己退出。本机下载过的那份不动。
  Future<void> remove(LedgerSummary ledger) async {
    final remote = _signedIn;
    final all = await remote.list();
    final now = all.where((l) => l.uuid == ledger.uuid).firstOrNull;
    if (now == null) throw const SyncException('这本账本已经不在了，刷新一下看看');
    if (now.active) {
      // 服务器不让删账号当前的那本，先指到别的上。
      final other = all.where((l) => l.uuid != ledger.uuid).firstOrNull;
      if (other == null) throw const SyncException('这是账号里最后一本账，不能删除');
      await remote.open(other.uuid);
    }
    await remote.remove(ledger.uuid, leave: ledger.memberCount > 1);
  }

  /// 本机跟着这个账号同步的账本。账号注销后它们再也同步不了，也转不成别的方式，
  /// 所以注销前要先处理完。只留作查看的不算。
  Future<List<LocalLedger>> following(ServerCredentials account) async {
    final out = <LocalLedger>[];
    for (final ledger in manager.ledgers.toList()) {
      if (ledger.mode != LedgerMode.server || ledger.state == LedgerState.archived) continue;
      final backend = (await manager.open(ledger.localId)).backend;
      if (backend is! ServerBackend) continue;
      final service = backend.service;
      await service.init();
      if (account.sameUser(
        serverUrl: service.serverUrl,
        userUuid: service.userUuid,
        username: service.username,
      )) {
        out.add(ledger);
      }
    }
    return out;
  }

  LocalLedger? localCopyOf(String ledgerUuid) {
    for (final ledger in manager.ledgers) {
      if (ledger.ledgerUuid == ledgerUuid &&
          ledger.mode == LedgerMode.server &&
          (ledger.state == LedgerState.ready || ledger.state == LedgerState.handoff)) {
        return ledger;
      }
    }
    return null;
  }

  Future<LocalLedger> _add(
    Future<LedgerSession> Function(RemoteLedgers remote) request, {
    required bool seed,
    required bool activate,
    String? knownUuid,
  }) async {
    final remote = _signedIn;

    if (knownUuid != null) {
      final existing = localCopyOf(knownUuid);
      if (existing != null) {
        if (activate) await manager.activate(existing.localId);
        return existing;
      }
    }
    final session = await request(remote);
    final existing = localCopyOf(session.ledgerUuid);
    if (existing != null) {
      if (activate) await manager.activate(existing.localId);
      return existing;
    }

    // 上次下载到一半被杀留下的空账本，不删就建不了同一本。
    for (final half in manager.ledgers.toList()) {
      if (half.ledgerUuid == session.ledgerUuid &&
          half.mode == LedgerMode.server &&
          half.state == LedgerState.joining) {
        await manager.deleteLocal(half.localId);
      }
    }
    final created = await manager.create(
      name: session.ledgerName,
      mode: LedgerMode.server,
      ledgerUuid: session.ledgerUuid,
      state: LedgerState.joining,
      seed: seed,
    );
    try {
      final backend = (await manager.open(created.localId)).backend;
      if (backend is! ServerBackend) throw const SyncException('账本打开失败，请重试');
      await backend.service.attach(remote.credentials, session);
      await manager.setState(created.localId, LedgerState.ready);
    } catch (_) {
      // 刚建的空库，里面没有用户自己记的账。
      try {
        await manager.deleteLocal(created.localId);
      } catch (_) {
        // 删不掉时留着一本「正在加入」的空账，用户可以手动删；要报的是原来的错误。
      }
      rethrow;
    }
    if (activate) await manager.activate(created.localId);
    return manager.ledgers.firstWhere((l) => l.localId == created.localId);
  }
}
