import 'dart:async';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import '../../data/demo_cleanup.dart';
import '../../data/ledgers/ledger_contracts.dart';
import '../../data/ledgers/ledger_manager.dart';
import '../../data/ledgers/ledger_preferences.dart';
import '../../data/media/media_store.dart';
import '../sync_api.dart';
import '../sync_engine.dart';
import '../sync_service.dart';
import 'auto_backup.dart';
import 'convert_contracts.dart';
import 'convert_errors.dart';
import 'ledger_images.dart';
import 'ledger_snapshot.dart';
import 'ledger_switch.dart';
import 'p2p_convert_port.dart';
import 'server_copy.dart';

/// 本机原有的账本已经转成直连、等着加入；加入有了结果后二选一。
class PreparedJoin {
  PreparedJoin._(this._converter, this._runtime);

  final DriftLedgerConverter _converter;
  final LedgerRuntime _runtime;
  bool _settled = false;

  /// 加入成功：不再需要退回去。
  Future<void> commit() async {
    if (_settled) return;
    _settled = true;
    await LedgerSnapshot(_runtime).discard();
  }

  /// 加入失败：回到原来的同步方式，对方已经传来的数据一并撤掉。
  Future<void> rollback() async {
    if (_settled) return;
    _settled = true;
    await _converter._undoJoin(_runtime);
  }
}

/// 三种同步方式互相转化。
///
/// 切换之前只读本机的库（除了补下载图片），真正的改动集中在 [LedgerSwitch] 的一个事务里，
/// 所以在任何一步失败或被杀，数据和同步方式都还是原来的。
class DriftLedgerConverter implements LedgerConverter {
  DriftLedgerConverter({
    required this.manager,
    required this.p2p,
    this.apiFactory = const HttpSyncApiFactory(),
  });

  final DriftLedgerManager manager;
  final P2pConvertPort p2p;
  final SyncApiFactory apiFactory;

  final Set<String> _busy = {};

  // ---------------------------------------------------------------------------
  // 检查
  // ---------------------------------------------------------------------------

  @override
  Future<ConvertPlan> plan(String localId, LedgerMode to) => guardConvert(() async {
    final ledger = _ready(localId, to);
    final runtime = await manager.open(localId);
    final engine = _engine(runtime);
    var records = 0;
    for (final table in SyncEngine.tableOrder) {
      final row = await runtime.db
          .customSelect('SELECT COUNT(*) AS c FROM $table WHERE deleted_at IS NULL')
          .getSingle();
      records += row.read<int>('c');
    }
    final images = await ledgerImages(runtime);
    return ConvertPlan(
      from: ledger.mode,
      to: to,
      recordCount: records,
      imageCount: images.length,
      missingOriginals: ledger.mode == LedgerMode.local ? 0 : (await _missing(runtime)).length,
      pendingCount: ledger.mode == LedgerMode.server ? await engine.pendingCount() : 0,
      demoData: await _hasDemoData(runtime),
      unsyncedDevices: ledger.mode == LedgerMode.p2p ? await _syncPeers(localId) : const [],
    );
  }, '检查账本时出错了，请重试。');

  LocalLedger _find(String localId) =>
      manager.ledgers.where((l) => l.localId == localId).firstOrNull ??
      (throw const ConvertException('本机没有这本账。'));

  LocalLedger _ready(String localId, LedgerMode to) {
    final ledger = _find(localId);
    if (ledger.state != LedgerState.ready) {
      throw const ConvertException('这本账现在不能转化，请先处理完上一次的操作。');
    }
    if (ledger.mode == to) throw const ConvertException('这本账已经是这种同步方式了。');
    return ledger;
  }

  Future<bool> _hasDemoData(LedgerRuntime runtime) async {
    final stats = await DemoDataCleanup(
      db: runtime.db,
      mediaStore: runtime.mediaStore,
      prefs: manager.prefs,
    ).inspect();
    return stats.billCount > 0 || stats.attachmentCount > 0;
  }

  Future<List<String>> _syncPeers(String localId) async {
    try {
      return await p2p.syncAll(localId);
    } catch (_) {
      throw const ConvertException('没能和其他设备同步，请检查网络后重试。');
    }
  }

  SyncEngine _engine(LedgerRuntime r) => SyncEngine(db: r.db, mediaStore: r.mediaStore);

  // ---------------------------------------------------------------------------
  // 转化
  // ---------------------------------------------------------------------------

  /// 开始后会一直做完，中途取消监听也不会停在半路。
  @override
  Stream<ConvertProgress> convert(
    String localId,
    LedgerMode to, {
    ServerTarget? server,
    bool acceptMissing = false,
  }) {
    final out = StreamController<ConvertProgress>();
    out.onListen = () async {
      try {
        await guardConvert(
          () => _convert(localId, to, server, acceptMissing, out.add),
          '转化没有完成，请重试。',
        );
      } catch (e) {
        out.addError(e);
      } finally {
        unawaited(out.close());
      }
    };
    return out.stream;
  }

  Future<void> _convert(
    String localId,
    LedgerMode to,
    ServerTarget? server,
    bool acceptMissing,
    void Function(ConvertProgress) report,
  ) async {
    if (!_busy.add(localId)) throw const ConvertException('这本账正在转化，请等它做完。');
    try {
      final from = _ready(localId, to).mode;
      if (from == LedgerMode.local && to == LedgerMode.server) {
        throw const ConvertException('仅本机的账本请直接上传到服务器。');
      }
      if (to == LedgerMode.server &&
          (server == null || server.account.token.isEmpty || server.ledgerName.trim().isEmpty)) {
        throw const ConvertException('请先登录账号，并填好账本名称。');
      }
      final runtime = await manager.open(localId);
      if (await _hasDemoData(runtime)) {
        throw const ConvertException('账本里还有演示数据，请先在设置里清空演示数据再转化。');
      }
      await _clearLeftovers(runtime);
      await manager.setState(localId, LedgerState.converting);

      final run = _Run(this, runtime, from, to, acceptMissing, report);
      try {
        await run.prepareAndSwitch(server);
      } catch (e) {
        final left = await run.undo();
        await _backToReady(localId);
        final reason = convertMessage(e, '转化没有完成。');
        throw ConvertException(
          left == null ? reason : '$reason${_leftoverText(left)}',
          damagedImages: e is ConvertException ? e.damagedImages : 0,
        );
      }
      // 从这里开始已经是新方式了，后面的事做不成也不能算失败。
      await run.finish();
      await _resume(runtime);
      report(const ConvertProgress(ConvertStep.done));
    } finally {
      _busy.remove(localId);
    }
  }

  static String _leftoverText(String name) =>
      '服务器上留下了一本没有用的账本「$name」，可以登录后在「我的账本」里删除；你原来的账本没有动。';

  /// 上次加入成功后没来得及删的快照等。账本现在可以正常记账，说明它们都已经没用了。
  Future<void> _clearLeftovers(LedgerRuntime runtime) async {
    await LedgerSnapshot(runtime).discard();
    final engine = _engine(runtime);
    await engine.metaDelete(convertedMetaKey);
    await engine.metaDelete(leftoverMetaKey);
    await _deleteTemp(runtime);
  }

  /// 换好后端再恢复可写，这样新后端只启动一次。
  Future<void> _resume(LedgerRuntime runtime) async {
    await manager.reloadBackend(runtime.localId);
    await _backToReady(runtime.localId);
    await _engine(runtime).metaDelete(convertedMetaKey);
  }

  Future<void> _backToReady(String localId) => manager.setState(localId, LedgerState.ready);

  @override
  Future<void> abandon(String localId) => guardConvert(() async {
    if (_busy.contains(localId)) throw const ConvertException('这本账正在转化，请等它做完。');
    if (_find(localId).state != LedgerState.converting) return;
    final runtime = await manager.open(localId);
    // 打开时发现其实已经转成了，会直接恢复可写。
    if (_find(localId).state != LedgerState.converting) return;
    final engine = _engine(runtime);
    final snapshot = LedgerSnapshot(runtime);
    if (await engine.metaGet(convertedMetaKey) == null && await snapshot.exists()) {
      await _undoJoin(runtime);
      return;
    }
    final leftover = await engine.metaGet(leftoverMetaKey);
    await engine.metaDelete(leftoverMetaKey);
    await _deleteTemp(runtime);
    await _resume(runtime);
    // 账本已经恢复，这里只是要让用户知道服务器上多了一本。
    if (leftover != null) throw ConvertException('账本已经恢复原样。${_leftoverText(leftover)}');
  }, '没能放弃这次转化，请重试。');

  @override
  Future<void> releaseHandoff(String localId) => guardConvert(() async {
    if (!_busy.add(localId)) throw const ConvertException('这本账正在处理，请等它做完。');
    try {
      final ledger = _find(localId);
      if (ledger.state != LedgerState.handoff) return;
      final runtime = await manager.open(localId);
      if (_find(localId).state != LedgerState.handoff) return;
      final run = _Run(this, runtime, ledger.mode, LedgerMode.local, true, (_) {});
      final owners = await run._owners();
      await manager.suspendBackend(localId);
      try {
        await LedgerSwitch(runtime).releaseHandoff(oldOwners: owners);
      } catch (_) {
        await manager.reloadBackend(localId);
        rethrow;
      }
      await _resume(runtime);
    } finally {
      _busy.remove(localId);
    }
  }, '没能改成仅本机，账本没有变化，请重试。');

  // ---------------------------------------------------------------------------
  // 扫码加入时，本机原有的账本
  // ---------------------------------------------------------------------------

  /// 把本机已有的同一本账原地转成直连，等着和对方对账。
  ///
  /// 返回后账本仍是「转化中」，后端已换成直连、还没启动。加入成功后先
  /// `setState(ready)` 再 [PreparedJoin.commit]；失败时调 [PreparedJoin.rollback]。
  /// 中途被杀，下次打开放弃转化也会退回去。
  Future<PreparedJoin> prepareExisting(String localId) => guardConvert(() async {
    if (!_busy.add(localId)) throw const ConvertException('这本账正在转化，请等它做完。');
    try {
      final from = _ready(localId, LedgerMode.p2p).mode;
      final runtime = await manager.open(localId);
      if (await _hasDemoData(runtime)) {
        throw const ConvertException('本机这本账里还有演示数据，请先在设置里清空，再重新扫码。');
      }
      await _clearLeftovers(runtime);
      await manager.setState(localId, LedgerState.converting);
      final run = _Run(this, runtime, from, LedgerMode.p2p, true, (_) {});
      try {
        await run.prepareJoin();
      } catch (e) {
        await run.undo();
        await LedgerSnapshot(runtime).discard();
        await _backToReady(localId);
        throw ConvertException(convertMessage(e, '本机这本账没能转成设备直连，没有变化。'));
      }
      try {
        await manager.reloadBackend(localId);
      } catch (_) {
        await _undoJoin(runtime);
        rethrow;
      }
      return PreparedJoin._(this, runtime);
    } finally {
      _busy.remove(localId);
    }
  }, '本机这本账没能转成设备直连，请重试。');

  Future<void> _undoJoin(LedgerRuntime runtime) async {
    final id = runtime.localId;
    await manager.setState(id, LedgerState.converting);
    await manager.suspendBackend(id);
    // 直连后端是由加入流程启动的，账本管理不知道它在跑。
    await runtime.backend.stop();
    await LedgerSnapshot(runtime).restore();
    await _resume(runtime);
  }

  // ---------------------------------------------------------------------------
  // 共用
  // ---------------------------------------------------------------------------

  /// 本机没有原图的附件。
  ///
  /// 给转化前的估算用，只看文件在不在：打开页面就把全部图片算一遍摘要太慢。
  /// 在但坏了的，转化时 [_Run._fetchOriginals] 再查。
  Future<List<LedgerImage>> _missing(LedgerRuntime runtime) async => [
    for (final image in await ledgerImages(runtime))
      if (!image.icon && image.original != null && !await image.original!.exists()) image,
  ];

  static Directory _temp(LedgerRuntime runtime) =>
      Directory(p.join(runtime.mediaStore.rootDir.path, 'convert-tmp'));

  Future<void> _deleteTemp(LedgerRuntime runtime) async {
    try {
      final dir = _temp(runtime);
      if (await dir.exists()) await dir.delete(recursive: true);
    } catch (_) {
      // 只是下载到一半的图片，下次再删。
    }
  }
}

/// 一次转化。
class _Run {
  _Run(this._owner, this.runtime, this.from, this.to, this.acceptMissing, this._report)
    : _switch = LedgerSwitch(runtime);

  final DriftLedgerConverter _owner;
  final LedgerRuntime runtime;
  final LedgerMode from, to;
  final bool acceptMissing;
  final void Function(ConvertProgress) _report;
  final LedgerSwitch _switch;

  DriftLedgerManager get _manager => _owner.manager;
  SyncService? _service;
  ServerCopy? _copy;

  void Function(int, int) _step(ConvertStep step) {
    _report(ConvertProgress(step));
    return (done, total) => _report(ConvertProgress(step, done: done, total: total));
  }

  Future<void> prepareAndSwitch(ServerTarget? server) async {
    // 直连后端要留着：取原图、最后通知其他设备都靠它。
    if (from != LedgerMode.p2p) await _manager.suspendBackend(runtime.localId);
    await AutoBackup.create(runtime, onProgress: _step(ConvertStep.backup));

    if (from != LedgerMode.local) {
      _step(ConvertStep.syncFirst);
      await _syncFirst();
      await _fetchOriginals(_step(ConvertStep.fetchOriginals));
    }
    if (to == LedgerMode.server) return _toServer(server!);

    _step(ConvertStep.prepare);
    final owners = await _owners();
    final member = to == LedgerMode.p2p ? await _switch.defaultMember() : '';
    await _stopService();
    _step(ConvertStep.switchOver);
    await (to == LedgerMode.p2p
        ? _switch.toP2p(memberUuid: member, oldOwners: owners)
        : _switch.toLocal(oldOwners: owners));
  }

  Future<void> prepareJoin() async {
    await _manager.suspendBackend(runtime.localId);
    // 原图不用补：对方也有，进入直连后会按需取。
    if (from == LedgerMode.server) await _syncFirst();
    final owners = await _owners();
    final member = await _switch.defaultMember();
    await _stopService();
    final snapshot = await LedgerSnapshot(runtime).take();
    await _switch.toP2p(memberUuid: member, oldOwners: owners, snapshot: snapshot);
  }

  /// 换方式前「我」的 AI 规则记在谁名下。
  Future<List<String>> _owners() async {
    final engine = _switch.engine;
    switch (from) {
      case LedgerMode.local:
        // 退出过服务器同步的，规则还记在原来的用户名下。
        return ['', (await engine.metaGet('last_username') ?? '').trim()];
      case LedgerMode.server:
        return [(await engine.metaGet('username') ?? '').trim()]..remove('');
      case LedgerMode.p2p:
        return [await _switch.defaultMember()];
    }
  }

  // ---------------------------------------------------------------------------
  // 先同步
  // ---------------------------------------------------------------------------

  Future<void> _syncFirst() async {
    if (from == LedgerMode.p2p) {
      final left = await _owner._syncPeers(runtime.localId);
      if (left.isNotEmpty && !acceptMissing) {
        throw ConvertException('还有设备没同步上：${left.join('、')}。请让它们上线，或确认后再继续。');
      }
      return;
    }
    // 单独开一个，不受界面上那个的定时器和前后台切换影响。
    final service = _service = SyncService(
      db: runtime.db,
      mediaStore: runtime.mediaStore,
      prefs: LedgerPreferences.scope(_manager.prefs, runtime.localId),
      apiFactory: _owner.apiFactory,
      enableAutoTriggers: false,
    );
    await service.init();
    if (!service.loggedIn) throw const ConvertException('服务器登录已过期，请重新登录后再试。');
    await _pushAll();
  }

  /// 本机的改动必须全部上传：断开服务器之后就再也传不上去了。
  Future<void> _pushAll() async {
    final service = _service!;
    for (var i = 0; i < 5; i++) {
      await service.syncNow();
      if (service.state != SyncState.idle) {
        throw ConvertException(
          service.state == SyncState.unauthorized
              ? '服务器登录已过期，请重新登录后再试。'
              : '还没有和服务器同步完，请检查网络后重试。',
        );
      }
      if (await _switch.engine.pendingCount() == 0) return;
    }
    throw const ConvertException('还有改动没能上传到服务器，请先同步完再试。');
  }

  Future<void> _stopService() async {
    final service = _service;
    if (service == null) return;
    _service = null;
    await service.stop();
    service.dispose();
    if (await _switch.engine.pendingCount() != 0) {
      throw const ConvertException('还有改动没能上传到服务器，请先同步完再试。');
    }
  }

  // ---------------------------------------------------------------------------
  // 补原图
  // ---------------------------------------------------------------------------

  /// 没有原图、或原图坏了的都取一份完好的。取不到的要用户确认过才继续，坏文件原样留着。
  Future<void> _fetchOriginals(void Function(int, int) progress) async {
    final images = [
      for (final image in await ledgerImages(runtime))
        if (!image.icon && image.original != null) image,
    ];
    if (images.isEmpty) return;
    final dir = DriftLedgerConverter._temp(runtime);
    await dir.create(recursive: true);
    final server = _service?.openOriginalFetcher(dir);
    var failed = 0, damaged = 0;
    try {
      for (final (i, image) in images.indexed) {
        progress(i, images.length);
        final original = image.original!;
        if (await MediaStore.isIntact(original, image.sha)) continue;
        final broken = await original.exists();
        final file = server != null
            ? await server.fetch(image.sha)
            : await runtime.backend.fetchOriginal(image.sha, dir);
        if (file == null || !await _keep(file, image)) {
          failed++;
          if (broken) damaged++;
        }
      }
    } finally {
      server?.close();
      await _owner._deleteTemp(runtime);
    }
    progress(images.length, images.length);
    if (failed > 0 && !acceptMissing) {
      throw ConvertException(
        damaged == 0
            ? '有 $failed 张图片取不到原图，确认只保留缩略图后才能继续。'
            : damaged == failed
            ? '有 $damaged 张图片的文件坏了，也没能取到完好的，确认只保留缩略图后才能继续。'
            : '有 $failed 张图片取不到原图（其中 $damaged 张是手机上的文件坏了），确认只保留缩略图后才能继续。',
        damagedImages: damaged,
      );
    }
  }

  Future<bool> _keep(File file, LedgerImage image) async {
    if ('${await sha256.bind(file.openRead()).first}' != image.sha) return false;
    final target = image.original!;
    await target.parent.create(recursive: true);
    await file.rename(target.path);
    return true;
  }

  // ---------------------------------------------------------------------------
  // 直连 → 服务器
  // ---------------------------------------------------------------------------

  Future<void> _toServer(ServerTarget target) async {
    _step(ConvertStep.prepare);
    final copy = _copy = ServerCopy(
      runtime: runtime,
      target: target,
      factory: _owner.apiFactory,
    );
    await copy.open(memberUuid: await _switch.defaultMember());
    // 转化期间别的设备还可能传来改动，变了就再传一遍有变化的。
    for (var i = 0; i < 3; i++) {
      await _switch.versions.reconcileDerived();
      await copy.uploadRecords(_step(ConvertStep.uploadRecords));
      await copy.uploadImages(_step(ConvertStep.uploadImages));
      await copy.verify(_step(ConvertStep.verify));
      _step(ConvertStep.switchOver);
      if (await copy.commit()) return;
    }
    throw const ConvertException('其他设备一直在改这本账，请让大家先停一下再转化。');
  }

  // ---------------------------------------------------------------------------
  // 收尾
  // ---------------------------------------------------------------------------

  /// 没转成，把做到一半的清掉。返回服务器上没能删掉的账本名。
  Future<String?> undo() async {
    final service = _service;
    _service = null;
    if (service != null) {
      await service.stop();
      service.dispose();
    }
    await _owner._deleteTemp(runtime);
    final copy = _copy;
    if (copy == null) return null;
    final left = await copy.discard();
    copy.close();
    return left;
  }

  Future<void> finish() async {
    final id = runtime.localId;
    try {
      if (from == LedgerMode.p2p && to == LedgerMode.local) {
        await _owner.p2p.leave(id);
      } else if (_copy case final copy?) {
        await _owner.p2p.notifyMoved(
          id,
          serverUrl: copy.serverUrl,
          ledgerUuid: copy.ledgerUuid,
          inviteCode: copy.inviteCode,
        );
      }
    } catch (_) {
      // 对方可能不在线。本机已经转好了，用户可以把邀请码另外发给他。
    }
    _copy?.close();
    if (from == LedgerMode.p2p) {
      // 先停旧后端，它停下前可能还会写名单。
      try {
        await _manager.suspendBackend(id);
        await runtime.backend.stop();
        await _switch.clearP2p();
      } catch (_) {
        // 留着也不会用到，下次转直连时会先清空。
      }
    }
  }
}
