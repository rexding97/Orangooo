part of 'sync_service.dart';

/// 服务器数据恢复过，本机记下的进度已经对不上，要用户确认后才从头核对。
class HandoffRestoredException extends SyncException {
  const HandoffRestoredException()
    : super('服务器上的数据恢复过，和这台手机记下的进度对不上。需要你确认后，再把两边从头核对一遍。');
}

/// 仅用于已冻结的服务器账本。全程不切换远端账本、不走首次合并或普通同步。
///
/// 同一条记录两边都改过时，和平常同步一样较新的一版生效，本机被盖掉的内容存进冲突记录。
extension _SyncHandoff on SyncService {
  /// 从头核对过一次的标记。这时所有记录都重新排了队，历史上就缺的原图不能再挡住恢复。
  static const _rebasedKey = 'handoff_rebased';

  /// 返回存进冲突记录的条数。
  Future<int> _resumeHandoffQueue({required bool acceptRestored}) async {
    try {
      return await _resumeFrozenQueue(acceptRestored: acceptRestored);
    } on SyncException catch (e) {
      // 服务器上有更新的一版，却在本机记下的进度之前。退回起点全部收一遍，由同一套规则裁决。
      if (e.message != 'handoff_conflict' || _since == 0) rethrow;
      await _rewindHandoff();
      return _resumeFrozenQueue(acceptRestored: false);
    }
  }

  /// 进度退回起点，[epoch] 是要记下的服务器代号。
  /// [restored] 表示服务器恢复过：本机记录可能比服务器多，也要全部重新排队。
  Future<void> _rewindHandoff({String? epoch, bool restored = false}) async {
    await db.transaction(() async {
      if (epoch != null) await engine.metaSet('server_epoch', epoch);
      if (restored) {
        await engine.metaSet(_rebasedKey, '1');
        await engine.enqueueAll();
      }
      await engine.metaSet('since_seq', '0');
      await engine.metaDelete('deferred_records');
    });
    _since = 0;
  }

  /// 内容是否一样。创建时间不算：两台手机各自生成的同一期账单只差这个。
  static bool _sameContent(SyncRecord a, SyncRecord b) {
    if (a.isDeleted || b.isDeleted) return a.isDeleted == b.isDeleted;
    bool same(Object? x, Object? y) {
      if (x is Map && y is Map) {
        return {...x.keys, ...y.keys}.every((k) => k == 'created_at' || same(x[k], y[k]));
      }
      if (x is List && y is List) {
        return x.length == y.length && [for (var i = 0; i < x.length; i++) i].every((i) => same(x[i], y[i]));
      }
      return x == y;
    }

    return same(jsonDecode(jsonEncode(a.data)), b.data);
  }

  Future<int> _resumeFrozenQueue({required bool acceptRestored}) async {
    final login = account?.credentials;
    if (login == null ||
        login.token.isEmpty ||
        _serverUrl.isEmpty ||
        normalizeServerUrl(login.serverUrl) != _serverUrl ||
        login.userUuid.isEmpty ||
        login.userUuid != _userUuid) {
      throw const SyncException('请在原服务器登录交接账本所属的账号');
    }
    void checkActive() {
      if (_stopping || _disposed || account?.credentials != login) {
        throw const SyncException('登录或账本已变化，请重新核对');
      }
    }

    final source = await engine.metaGet('handoff_device_id');
    // v0.6.7 及更早的版本不记服务器代号，升级后没同步过就交接的，这里是空的。
    var epoch = await engine.metaGet('server_epoch') ?? '';
    final ledger = await db
        .customSelect('SELECT uuid FROM ledgers WHERE deleted_at IS NULL')
        .getSingleOrNull();
    if (await engine.metaGet(syncModeMetaKey) != LedgerMode.server.name ||
        source == null ||
        source.trim().isEmpty ||
        (_memberUuid?.isEmpty ?? true) ||
        (_ledgerUuid?.isEmpty ?? true) ||
        ledger?.read<String>('uuid') != _ledgerUuid ||
        _since < 0 ||
        int.tryParse(await engine.metaGet('since_seq') ?? '0') != _since) {
      throw const SyncException('原账本缺少交接身份或同步进度，已暂停同步');
    }
    HandoffScope expected(int seq) => (
      userUuid: login.userUuid,
      memberUuid: _memberUuid!,
      ledgerUuid: _ledgerUuid!,
      epoch: epoch,
      maxSeq: seq,
    );
    final client = _client(_serverUrl, login.token);
    try {
      if (client is! HandoffApi) throw const SyncException('当前客户端不支持交接核对');
      final api = client as HandoffApi;
      bool sameLedger(HandoffScope scope) =>
          (scope.userUuid, scope.memberUuid, scope.ledgerUuid) ==
          (login.userUuid, _memberUuid, _ledgerUuid);

      checkActive();
      ({HandoffScope scope, PullResult page})? first;
      var fromStart = false;
      try {
        first = await api.handoffPull(_since);
      } on SyncException catch (e) {
        // 本机进度比服务器还靠后时服务器直接拒绝，从起点再问一次才知道是不是恢复过。
        if (e.message != 'handoff_scope_changed' || _since == 0) rethrow;
        first = await api.handoffPull(0);
        fromStart = true;
      }
      if (sameLedger(first.scope) &&
          first.scope.epoch.isNotEmpty &&
          (first.scope.epoch != epoch || first.scope.maxSeq < _since)) {
        // 没记过代号的，看不出服务器有没有恢复过。进度没倒退就从头收一遍，不用重传。
        final restored = epoch.isNotEmpty || first.scope.maxSeq < _since;
        if (restored && !acceptRestored) throw const HandoffRestoredException();
        checkActive();
        epoch = first.scope.epoch;
        await _rewindHandoff(epoch: epoch, restored: restored);
        fromStart = true;
      }
      if (fromStart) first = null;

      final frozen = SyncEngine(
        db: db,
        mediaStore: mediaStore,
        handoffDeviceId: source,
      );
      final pending = await frozen.pendingRecords();
      if ({for (final r in pending) r.uuid}.length != pending.length) {
        throw const SyncException('待发记录编号重复');
      }
      final remote = <String, SyncRecord>{};
      void collect(SyncRecord r) {
        if (r.uuid.isEmpty ||
            !SyncEngine.tableOrder.contains(r.table) ||
            r.updatedAt.isEmpty ||
            r.deviceId.isEmpty ||
            (r.table == 'ledgers' && (r.uuid != _ledgerUuid || r.isDeleted))) {
          throw const SyncException('交接中发现无法识别的记录，已暂停同步');
        }
        remote[r.uuid] = r;
      }

      (await _loadDeferred()).forEach(collect);
      var cursor = _since;
      int? high;
      do {
        checkActive();
        final (:scope, :page) = first ?? await api.handoffPull(cursor);
        first = null;
        high ??= scope.maxSeq;
        if (scope != expected(high) || high < cursor || page.epoch != epoch) {
          throw const SyncException('服务器身份、成员或账本进度不一致，已暂停同步');
        }
        final start = cursor;
        for (final row in page.records) {
          if (row.seq <= cursor || row.seq > high) {
            throw const SyncException('服务器交接序号异常');
          }
          collect(row.record);
          cursor = row.seq;
        }
        if (page.nextSince != cursor ||
            page.hasMore != (cursor < high) ||
            (page.hasMore && cursor == start)) {
          throw const SyncException('服务器交接进度不完整');
        }
        if (!page.hasMore) break;
      } while (true);

      // 和服务器同一套比法：时间、设备、版本号。
      final outgoing = <SyncRecord>[];
      final lost = <(SyncRecord, SyncRecord)>[];
      for (final local in pending) {
        final other = remote[local.uuid];
        if (other == null) {
          outgoing.add(local);
          continue;
        }
        if (other.table != local.table) {
          throw const SyncException('交接中发现无法识别的记录，已暂停同步');
        }
        var order = local.updatedAt.compareTo(other.updatedAt);
        if (order == 0) order = local.deviceId.compareTo(other.deviceId);
        if (order == 0) order = local.rev.compareTo(other.rev);
        final same = _sameContent(local, other);
        if (order > 0) {
          outgoing.add(local);
          remote.remove(local.uuid);
        } else if (order == 0 && same) {
          // 上次已经送到，只是没等到回执。不再应用自己的修改和删除。
          remote.remove(local.uuid);
        } else if (!same && !local.isDeleted) {
          lost.add((local, other));
        }
      }
      final dropped = {for (final (local, _) in lost) local.uuid};

      // 快照核验之后文件仍可能丢失。发送任何账务批次之前再确认原图和补传清单。
      checkActive();
      _storageFull = false;
      _damagedBlobs.clear();
      await _loadSkippedBlobs();
      await _retrySkippedBlobs(client);
      await _uploadBlobs(
        [for (final r in pending) if (!dropped.contains(r.uuid)) r],
        client,
        <String>{},
        requireImages: await engine.metaGet(_rebasedKey) == null,
      );
      if (_damagedBlobs.isNotEmpty || _storageFull) {
        throw SyncException(
          _storageFull ? '服务器图片空间不足，请腾出空间再接回账本' : '交接图片损坏，请先核对原图',
        );
      }
      for (var i = 0; i < outgoing.length; i += 500) {
        checkActive();
        final batch = outgoing.sublist(i, (i + 500).clamp(0, outgoing.length));
        final result = await api.handoffPush(
          expected(cursor),
          db.deviceId,
          batch,
        );
        if (result.rejected.isNotEmpty ||
            result.serverSeq < cursor ||
            result.serverSeq > cursor + batch.length ||
            !listEquals(result.accepted, [for (final r in batch) r.uuid])) {
          throw const SyncException('待发记录未全部确认，请重试');
        }
        // 服务器在同一事务比较 max_seq，新增序号只能来自本批。
        cursor = result.serverSeq;
      }

      // 最后一批送达后服务器仍可能恢复或出现并发修改。再次核对后才解除冻结。
      checkActive();
      final confirmation = await api.handoffPull(cursor);
      if (confirmation.scope != expected(cursor) ||
          confirmation.page.epoch != epoch ||
          confirmation.page.nextSince != cursor ||
          confirmation.page.hasMore ||
          confirmation.page.records.isNotEmpty) {
        throw const SyncException('服务器进度在交接期间发生变化，请重试');
      }
      final now = DateTime.now();
      await db.transaction(() async {
        checkActive();
        await frozen.clearPushed(pending);
        if (await engine.pendingCount() != 0) {
          throw const SyncException('待发队列已变化，请重试');
        }
        for (final (local, kept) in lost) {
          await archiveConflict(db, lost: local, kept: kept, device: db.deviceId);
        }
        // 和平常同步一样：先收下全部删除，再裁决重复的预算和周期账单，结果由下一轮普通同步送出。
        var deferred = await engine.applyRemoteRecords(
          remote.values.toList(),
          settleConflicts: false,
        );
        if (deferred.isNotEmpty) {
          deferred = await engine.applyRemoteRecords(deferred, keepLocalPending: true);
        }
        await _saveDeferred(SyncService._withoutOrphans(deferred));
        await _saveSkippedBlobs();
        await engine.metaSet('token', login.token);
        await engine.metaSet('display_name', login.displayName);
        await engine.metaSet('since_seq', '$cursor');
        await engine.metaSet('last_sync_at', isoUtc(now));
        await engine.metaDelete('handoff_device_id');
        await engine.metaDelete('handoff_pending');
        await engine.metaDelete(_rebasedKey);
        await engine.metaSet('handoff_verified', '1');
        checkActive();
      });
      _token = login.token;
      _displayName = login.displayName;
      _since = cursor;
      _lastSyncAt = now;
      _lastError = null;
      _pendingCount = await engine.pendingCount();
      _handoffPending = false;
      return lost.length;
    } on SyncException catch (e) {
      if (e.unauthorized) account?.reportExpired(login.token);
      rethrow;
    } finally {
      client.close();
    }
  }
}
