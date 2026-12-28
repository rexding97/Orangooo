part of 'ledger_manager.dart';

/// 只有 PREPARED 阶段之后才会请求旧端提交。启动清理只处理尚未准备好的文件。
/// 即使旧端确认后回执丢失，也保留同一份准备记录，绝不自动回滚成两端可写。
extension HandoffRegistration on DriftLedgerManager {
  static const _stage = 'handoff:prepared';
  static const _targetKey = 'handoff:target';

  Future<String?> _value(String key) async => (await (_registry.select(_registry.registryMeta)
        ..where((m) => m.key.equals(key))).getSingleOrNull())?.value;

  Future<void> _put(String key, String value) async {
    await _registry.into(_registry.registryMeta).insertOnConflictUpdate(
      RegistryMetaCompanion.insert(key: key, value: value),
    );
  }

  Future<void> _forgetStage() async {
    await (_registry.delete(_registry.registryMeta)..where((m) => m.key.equals(_stage))).go();
  }

  Future<String> _target() async {
    final saved = await _value(_targetKey);
    if (saved != null) return saved;
    final id = const Uuid().v4();
    await _put(_targetKey, id);
    return id;
  }

  Future<bool> hasHandoff(String session) async => await _value('handoff:done:$session') != null;

  Future<HandoffPreview> previewHandoff(HandoffChannel channel, HandoffTicket ticket) async {
    final target = await _serial(_target);
    return channel.receive(ticket, target);
  }

  Future<void> _writePrefs(String id, Map values) async {
    final scoped = LedgerPreferences.scope(prefs, id);
    for (final key in LedgerPreferences.scopedKeys) {
      if (!values.containsKey(key)) continue;
      final saved = await switch (values[key]) {
        int v => scoped.setInt(key, v),
        bool v => scoped.setBool(key, v),
        String v => scoped.setString(key, v),
        List v => scoped.setStringList(key, v.cast<String>()),
        _ => throw const HandoffError('旧版账本偏好无法识别。'),
      };
      if (!saved) throw const HandoffError('账本设置保存失败，请检查剩余空间。');
    }
  }

  Future<void> _checkConflicts(List<JsonObject> books) async {
    final occupied = {for (final r in _rows.values) if (r.state != 'archived') r.ledgerUuid};
    for (final b in books) {
      final uuid = b['summary']['ledgerUuid'] as String;
      if (uuid.isEmpty || !{'ready','archived'}.contains(b['state']) ||
          !LedgerMode.values.any((m) => m.name == b['mode'])) {
        throw const HandoffError('账本编号或状态不完整。');
      }
      if (b['state'] != 'archived' && !occupied.add(uuid)) {
        throw const HandoffError('新版已有相同编号的账本。请先核对两边内容，不会自动覆盖。');
      }
    }
  }

  // 只在亲自确认后调用。每个文件先归入待清理集合，整批检查完成才切换为持久保留。
  Future<List<String>> _prepare(HandoffPreview preview) async {
    final ids = <String>[];
    final files = <PendingRemoval>[];
    try {
      for (final (i, b) in preview.books.indexed) {
        final id = const Uuid().v4().replaceAll('-', '');
        final f = PendingRemoval(localId: id, dbName: 'ledger_$id', mediaRoot: 'ledgers/$id');
        await _registry.into(_registry.pendingRemovals).insert(f);
        files.add(f);
        final db = AppDatabase(storage.openDatabase(f.dbName), deviceId: deviceId, localId: id);
        try {
          final media = MediaStore(await storage.mediaParent(f.mediaRoot));
          final result = await HandoffSnapshot.restore(db, media, preview.bookDir(i));
          final mode = await _readMode(db);
          if (jsonEncode(result) != jsonEncode(b['summary']) || mode.name != b['mode']) {
            throw const HandoffError('迁入内容与旧版清单不一致。');
          }
          if (mode != LedgerMode.local && b['state'] != 'archived') {
            await db.transaction(() async {
              await db.into(db.syncMeta).insert(SyncMetaCompanion.insert(key: 'handoff_pending', value: '1'));
              if (mode == LedgerMode.server) {
                await db.into(db.syncMeta).insert(SyncMetaCompanion.insert(
                  key: 'handoff_device_id', value: preview.manifest['origin'] as String,
                ));
              }
            });
          }
          await _writePrefs(id, b['prefs'] as Map);
          ids.add(id);
        } finally {
          await db.close();
        }
      }
      await _registry.transaction(() async {
        for (final id in ids) {
          await (_registry.delete(_registry.pendingRemovals)..where((r) => r.localId.equals(id))).go();
        }
        await _put(_stage, jsonEncode({...preview.ticket.args, 'ids': ids}));
      });
      return ids;
    } catch (_) {
      // 登记事务是否已经提交可能不明确。只有仍挂在 pending 的暂存才允许删除。
      for (final f in files) {
        if (await (_registry.select(_registry.pendingRemovals)
              ..where((r) => r.localId.equals(f.localId))).getSingleOrNull() != null) {
          await _removeFiles(f.localId, f.dbName, f.mediaRoot).catchError((_) {});
        }
      }
      rethrow;
    }
  }

  /// 只有从同一个已验证旧包确认会话已取消（或已换新会话），才回收此前暂存。
  Future<void> discardCancelledHandoff(HandoffChannel channel) => _serial(() async {
    final raw = await _value(_stage);
    if (raw == null) return;
    final stage = jsonDecode(raw) as Map;
    final status = await channel.status();
    if (status['session'] == stage['session'] || !{'idle', 'ready'}.contains(status['phase'])) return;
    await _registry.transaction(() async {
      for (final id in (stage['ids'] as List).cast<String>()) {
        if (_rows.containsKey(id)) throw StateError('账本已登记');
        await _registry.into(_registry.pendingRemovals).insert(
          PendingRemoval(localId: id, dbName: 'ledger_$id', mediaRoot: 'ledgers/$id'),
        );
      }
      await _forgetStage();
    });
    await _removePendingFiles();
  });

  Future<List<LocalLedger>> acceptHandoff(HandoffChannel channel, HandoffPreview preview) => _serial(() async {
    final ticket = preview.ticket;
    final key = 'handoff:done:${ticket.session}';
    final done = await _value(key);
    if (done != null) {
      final saved = jsonDecode(done) as Map;
      if (saved['digest'] != ticket.digest) throw const HandoffError('同一交接编号的内容发生变化。');
      await _loadRows();
      return [for (final id in saved['ids']) if (_rows.containsKey(id)) _toLedger(_rows[id]!)];
    }
    final target = await _target();
    final books = preview.books;
    await _checkConflicts(books);
    final raw = await _value(_stage);
    final List<String> ids;
    if (raw == null) {
      ids = await _prepare(preview);
    } else {
      final stage = jsonDecode(raw) as Map;
      if (stage['session'] != ticket.session || stage['digest'] != ticket.digest) {
        throw const HandoffError('还有上一次交接待处理，请先重新检查旧版状态。');
      }
      ids = (stage['ids'] as List).cast<String>();
    }
    // 关闭再重开，阻止空库、部分写入、登记库不一致时误报接管成功。
    for (final (i, id) in ids.indexed) {
      final db = AppDatabase(storage.openDatabase('ledger_$id'), deviceId: deviceId, localId: id);
      try {
        final media = MediaStore(await storage.mediaParent('ledgers/$id'));
        await HandoffSnapshot.verifyRestored(db, media, preview.bookDir(i));
        final ledger = await _ledgerRow(db);
        if (ledger?.uuid != books[i]['summary']['ledgerUuid'] ||
            (await db.customSelect('PRAGMA quick_check').getSingle()).data.values.single != 'ok' ||
            (await db.customSelect('PRAGMA foreign_key_check').get()).isNotEmpty) {
          throw const HandoffError('账本复核失败，请保留旧版。');
        }
      } finally {
        await db.close();
      }
    }
    await channel.commit(ticket, target);
    var sort = _rows.values.fold(0, (int n, row) => row.sort > n ? row.sort : n);
    await _registry.transaction(() async {
      for (final (i, b) in books.indexed) {
        final id = ids[i];
        final state = b['state'] == 'archived' ? 'archived' : b['mode'] == 'local' ? 'ready' : 'handoff';
        await _registry.into(_registry.localLedgers).insert(LocalLedgerRow(
          localId: id, dbName: 'ledger_$id', mediaRoot: 'ledgers/$id',
          ledgerUuid: b['summary']['ledgerUuid'] as String, name: b['name'] as String,
          mode: b['mode'] as String, state: state, sort: ++sort,
          createdAt: b['created'] as int, lastOpenedAt: b['opened'] as int?,
        ));
      }
      await _put(key, jsonEncode({'digest': ticket.digest, 'ids': ids}));
      await _forgetStage();
    });
    await _loadRows();
    _notifyRows();
    return [for (final id in ids) _toLedger(_row(id))];
  });
}
