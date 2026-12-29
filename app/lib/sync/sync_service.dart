import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../core/widgets/media_revision.dart';
import '../data/database/app_database.dart';
import '../data/ledgers/ledger_contracts.dart';
import '../data/media/media_store.dart';
import '../data/recurring/recurring_generator.dart';
import 'conflict_log.dart';
import 'server_account.dart';
import 'sync_api.dart';
import 'sync_engine.dart';
import 'sync_models.dart';
import 'sync_time.dart';
import 'thumbnail_upgrader.dart';

export 'server_account.dart' show ServerCredentials, normalizeServerUrl;

part 'sync_handoff.dart';

/// 源码里不预置任何服务器地址；用户在「我的 › 账号」里填写自己的自托管地址。
const String defaultSyncServerUrl = '';
const String syncServerUrlHint = 'https://ledger.example.com';

enum SyncState { notLoggedIn, syncing, idle, offline, error, unauthorized }

/// 一本账的服务器同步：首次合并、推送、拉取、blob 下载、防抖/前台/定时触发。
///
/// 登录、退出在 [ServerAccount]；这里只记着这本账属于哪个账号，账号换了登录信息就跟着换。
class SyncService extends ChangeNotifier {
  SyncService({
    required this.db,
    required this.mediaStore,
    required this.prefs,
    this.account,
    this.apiFactory = const HttpSyncApiFactory(),
    this.enableAutoTriggers = true,
    this.debounceDuration = const Duration(seconds: 3),
    this.periodicInterval = const Duration(minutes: 15),
    this.retryDelay = const Duration(seconds: 15),
  }) : engine = SyncEngine(db: db, mediaStore: mediaStore);

  final AppDatabase db;
  final MediaStore mediaStore;
  final SharedPreferences prefs;

  /// 这台手机登录的账号；测试里可以没有。
  final ServerAccount? account;
  final SyncApiFactory apiFactory;
  final bool enableAutoTriggers;
  final Duration debounceDuration;
  final Duration periodicInterval;
  final Duration retryDelay;
  final SyncEngine engine;

  SyncState _state = SyncState.notLoggedIn;
  Future<void>? _initializing;
  bool _handoffPending = false;
  final Set<String> _badRemoteThumbs = {};
  bool get handoffPending => _handoffPending;
  bool _disposed = false;
  bool _foreground = true;
  bool _suspended = false;
  bool _syncRunning = false;
  bool _queued = false;
  Completer<void>? _activeSync;
  StreamSubscription<dynamic>? _tableSub;
  Timer? _debounceTimer;
  Timer? _retryTimer;
  Timer? _periodicTimer;

  String _serverUrl = defaultSyncServerUrl;
  String? _token;
  String? _userUuid;
  String? _username;
  String? _lastUsername;
  String? _displayName;
  String? _memberUuid;
  String? _ledgerUuid;
  String? _ledgerName;
  int _since = 0;
  DateTime? _lastSyncAt;
  String? _lastError;
  String? _notice;
  int _pendingCount = 0;

  /// 服务端已确认会按 [LedgerScopedApi.ledgerUuid] 处理请求，不用每次同步前再核对。
  bool _ledgerScopeConfirmed = false;

  SyncState get state => _state;
  bool get syncing => _activeSync != null || _state == SyncState.syncing;
  bool get loggedIn => _token != null && _token!.isNotEmpty;

  /// 当前登录 token，仅用于 AI 识别等需要 Bearer 鉴权的请求。
  String? get accessToken => _token;
  String get serverUrl => _serverUrl;
  String? get userUuid => _userUuid;
  String? get username => _username ?? (_isServer ? _lastUsername : null);
  String? get displayName => _displayName;
  String? get memberUuid => _memberUuid;
  String? get ledgerUuid => _ledgerUuid;
  String? get ledgerName => _ledgerName;
  int get since => _since;
  DateTime? get lastSyncAt => _lastSyncAt;
  String? get lastError => _lastError;
  String? get notice => _notice;
  int get pendingCount => _pendingCount;
  SyncEngine get syncEngine => engine;

  String get stateLabel {
    switch (_state) {
      case SyncState.notLoggedIn:
        return '未开启服务器同步';
      case SyncState.syncing:
        return '同步中…';
      case SyncState.idle:
        return '已同步';
      case SyncState.offline:
        return '离线';
      case SyncState.error:
        return '同步出错';
      case SyncState.unauthorized:
        return '需要登录账号';
    }
  }

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  Future<void> init() => _initializing ??= _initialize();

  Future<void> _initialize() async {
    _handoffPending = await engine.metaGet('handoff_pending') != null;
    _serverUrl = normalizeServerUrl(
      await engine.metaGet('server_url') ?? defaultSyncServerUrl,
    );
    _lastUsername = await engine.metaGet('last_username');
    // 设备直连的账本绝不连服务器，库里就算留着旧的登录信息也不用。
    if (await engine.metaGet(syncModeMetaKey) == LedgerMode.p2p.name) {
      _notify();
      return;
    }
    _token = _handoffPending ? null : await engine.metaGet('token');
    _userUuid = await engine.metaGet('user_uuid');
    _username = await engine.metaGet('username');
    _displayName = await engine.metaGet('display_name');
    _memberUuid = await engine.metaGet('member_uuid');
    _ledgerUuid = await engine.metaGet('ledger_uuid');
    _ledgerName = await engine.metaGet('ledger_name');
    _since = int.tryParse(await engine.metaGet('since_seq') ?? '') ?? 0;
    final last = await engine.metaGet('last_sync_at');
    if (last != null && last.isNotEmpty) _lastSyncAt = DateTime.tryParse(last)?.toLocal();
    _notice = await engine.metaGet('sync_notice');
    _isServer = loggedIn || await engine.metaGet(syncModeMetaKey) == LedgerMode.server.name;
    if (loggedIn) {
      _state = SyncState.idle;
    } else if (_isServer) {
      _state = SyncState.unauthorized;
      _lastError = _handoffPending ? '请先核对交接账本的服务器身份。' : _needSignIn;
    }
    _pendingCount = await engine.pendingCount();
    account?.addListener(_onAccount);
    await _followAccount();
    if (enableAutoTriggers) {
      _tableSub = db.tableUpdates().listen((_) => _onDbChanged());
      if (loggedIn && _foreground) _startPeriodic();
    }
    _notify();
  }

  /// 这本账属于服务器；没登录时也算，只是暂时停在本机。
  bool _isServer = false;
  bool get isServerLedger => _isServer;

  static const _needSignIn = '登录账号后会接着同步，本机数据都还在。';

  void _onAccount() => unawaited(_followAccount().catchError((_) {}));

  /// 账号重新登录后换上新的登录信息，退出后停下来。别的账号的账本不受影响。
  Future<void> _followAccount() async {
    if (_handoffPending) return;
    final known = account?.lastKnown;
    if (known == null || !_isServer || _stopping || _disposed) return;
    if (!known.sameUser(
      serverUrl: _serverUrl,
      userUuid: _userUuid,
      username: _username ?? _lastUsername,
    )) {
      return;
    }
    if (known.token == _token) return;
    if (known.token.isEmpty) {
      if (account!.signedOut && loggedIn) await _dropToken('你退出了账号。$_needSignIn');
      return;
    }
    if (_ledgerUuid?.isEmpty ?? true) {
      // 要连网，不能让打开账本等着它。
      unawaited(_relink(known).catchError((_) {}));
      return;
    }
    _token = known.token;
    await engine.metaSet('token', known.token);
    _state = SyncState.idle;
    _lastError = null;
    _notify();
    if (enableAutoTriggers && _foreground) {
      _startPeriodic();
      unawaited(syncNow());
    }
  }

  /// 老版本登录过期时会忘掉这本账在服务器上的编号；账本行里还留着，用它接回原来那本。
  Future<void> _relink(ServerCredentials known) async {
    final row = await db
        .customSelect('SELECT uuid FROM ledgers WHERE deleted_at IS NULL ORDER BY id LIMIT 1')
        .getSingleOrNull();
    if (row == null) return;
    final client = apiFactory.create(baseUrl: known.serverUrl, token: known.token);
    try {
      final session = await client.switchLedger(row.read<String>('uuid'));
      await attach(known, session);
    } on SyncException catch (e) {
      _state = SyncState.unauthorized;
      _lastError = e.statusCode == 404 ? '这本账在服务器上已经不在了，或者你已退出。本机数据还在。' : e.message;
      _notify();
    } finally {
      client.close();
    }
  }

  /// 只丢掉登录信息，这本账是谁的、同步到哪里了都留着，重新登录就能接着来。
  Future<void> _dropToken(String message) async {
    _cancelTimers();
    _token = null;
    await engine.metaDelete('token');
    _lastError = message;
    _state = SyncState.unauthorized;
    _pendingCount = await engine.pendingCount();
    _notify();
  }

  @override
  void dispose() {
    _disposed = true;
    account?.removeListener(_onAccount);
    _cancelTimers();
    _tableSub?.cancel();
    super.dispose();
  }

  void _cancelTimers() {
    _debounceTimer?.cancel();
    _debounceTimer = null;
    _retryTimer?.cancel();
    _retryTimer = null;
    _periodicTimer?.cancel();
    _periodicTimer = null;
  }

  void _startPeriodic() {
    _periodicTimer?.cancel();
    if (!enableAutoTriggers || !loggedIn) return;
    _periodicTimer = Timer.periodic(periodicInterval, (_) {
      if (loggedIn && _foreground && _activeSync == null) {
        unawaited(syncNow());
      }
    });
  }

  Future<void> _onDbChanged() async {
    if (_disposed || !enableAutoTriggers) return;
    if (!loggedIn || _suspended || _syncRunning || !_foreground) return;
    final count = await engine.pendingCount();
    if (_disposed || !loggedIn || _syncRunning) return;
    if (count != _pendingCount) {
      _pendingCount = count;
      _notify();
    }
    if (count > 0) {
      _debounceTimer?.cancel();
      _debounceTimer = Timer(debounceDuration, () {
        _debounceTimer = null;
        if (loggedIn && !_syncRunning) unawaited(syncNow());
      });
    }
  }

  void onAppResumed() {
    _foreground = true;
    if (!loggedIn) return;
    if (enableAutoTriggers) _startPeriodic();
    unawaited(syncNow());
  }

  void onAppPaused() {
    _foreground = false;
    _periodicTimer?.cancel();
    _periodicTimer = null;
    _debounceTimer?.cancel();
    _debounceTimer = null;
    _retryTimer?.cancel();
    _retryTimer = null;
  }

  /// 停止同步；返回后不再写数据库。
  Future<void> stop() async {
    _suspended = true;
    _stopping = true;
    account?.removeListener(_onAccount);
    _queued = false;
    _cancelTimers();
    await _tableSub?.cancel();
    _tableSub = null;
    await _activeSync?.future;
    _cancelTimers();
  }

  bool _stopping = false;

  SyncApiClient _client(String url, String? token, {String? ledgerUuid}) {
    final client = apiFactory.create(baseUrl: url, token: token);
    if (client case final LedgerScopedApi scoped) {
      scoped.ledgerUuid = ledgerUuid ?? _ledgerUuid;
    }
    return client;
  }

  /// 推送前确认服务器会把数据写进这本账，对不上就不推送。
  Future<void> _ensureSameLedger(SyncApiClient client, {String? expected}) async {
    final want = expected ?? _ledgerUuid;
    if (_ledgerScopeConfirmed || client is! LedgerScopedApi) return;
    final scoped = client as LedgerScopedApi;
    // 只有按账本处理的接口才回显，账号级接口（账本列表）不回显，所以用一次最小的拉取来试探。
    await client.pull(since: _since, limit: 1);
    if (scoped.ledgerConfirmed) {
      _ledgerScopeConfirmed = true;
      return;
    }
    final List<LedgerSummary> ledgers;
    try {
      ledgers = await client.listLedgers();
    } on SyncException catch (e) {
      // 更早的服务端没有多账本，不存在推错账本的问题。
      if (e.statusCode == 404) return;
      rethrow;
    }
    if (!ledgers.any((l) => l.active && l.uuid == want)) {
      throw const SyncException(
        '服务器版本较旧，而且正在使用另一本账本。为避免记错账本，这次没有同步；请先升级服务器。',
      );
    }
  }

  Future<void> _ensureCanAttach() async {
    if (_handoffPending || await engine.metaGet('handoff_pending') != null) {
      throw const SyncException('请先完成交接核对');
    }
    if (await engine.metaGet(syncModeMetaKey) == LedgerMode.p2p.name) {
      throw const SyncException('这本账正在用设备直连，请先在「同步方式」里转化');
    }
  }

  /// 交接核验失败保留全部旧队列，交由用户重新登录或重试。
  ///
  /// 服务器恢复过时抛 [HandoffRestoredException]，用户同意后带 [acceptRestored] 再来一次。
  /// 返回两边都改过、采用了服务器那一版的条数，本机的内容在冲突记录里。
  Future<int> resumeHandoff({bool acceptRestored = false}) async {
    await init();
    if (!_handoffPending) {
      if (_isServer && await engine.metaGet('handoff_verified') == '1') return 0;
      throw const SyncException('没有待核对的服务器交接信息');
    }
    if (_stopping || _disposed || syncing) throw const SyncException('账本正在切换或同步，请稍后重试');
    final active = _activeSync = Completer<void>();
    _syncRunning = true;
    _state = SyncState.syncing;
    _notify();
    try {
      final lost = await _resumeHandoffQueue(acceptRestored: acceptRestored);
      _state = SyncState.idle;
      if (_foreground && !_stopping && !_disposed) _startPeriodic();
      return lost;
    } catch (e) {
      _state = SyncState.unauthorized;
      _lastError = switch (e) {
        SyncException(statusCode: 401) => '登录已过期，请重新登录原账号',
        SyncException(statusCode: 404, message: 'ledger_not_found') => '这本账在服务器上已经不在了，或者这个账号已退出。本机数据还在。',
        SyncException(statusCode: 404) => '服务器版本较旧，还不支持交接核对。请先升级服务器再重试，待同步内容已保留。',
        SyncException(statusCode: 409) => '服务器进度或记录发生冲突，请核对后重试',
        SyncException(statusCode: 0) => e.message,
        _ => '交接核对未完成，待发记录已保留，请检查服务器和网络后重试',
      };
      if (e is HandoffRestoredException) rethrow;
      throw SyncException(_lastError!);
    } finally {
      _syncRunning = false;
      _activeSync = null;
      active.complete();
      _notify();
    }
  }

  Future<void> refreshPending() async {
    _pendingCount = await engine.pendingCount();
    _notify();
  }

  // ---------------------------------------------------------------------------
  // 接到服务器上的一本账
  // ---------------------------------------------------------------------------

  /// 拉取远端并合并本机数据，写入登录状态。
  Future<void> _finishLedgerSync({
    required String url,
    required String token,
    required LoginResult result,
    required String usernameFallback,
    required bool keepOtherMembers,
  }) async {
    final auth = _client(url, token, ledgerUuid: result.ledgerUuid);
    try {
      await _ensureSameLedger(auth, expected: result.ledgerUuid);
      await engine.prepareLedgerForLogin(
        ledgerUuid: result.ledgerUuid,
        ledgerName: result.ledgerName.isEmpty ? '我们的账本' : result.ledgerName,
      );

      // 首次全量拉取（多页）+ 依赖暂存重试。
      var cursor = 0;
      final remoteUuids = <String, Set<String>>{};
      var deferred = <SyncRecord>[];
      var epoch = '';
      while (true) {
        final page = await auth.pull(since: cursor, limit: 500);
        epoch = page.epoch;
        final incoming = [for (final p in page.records) p.record];
        for (final record in incoming) {
          remoteUuids.putIfAbsent(record.table, () => <String>{}).add(record.uuid);
        }
        final batch = <SyncRecord>[...deferred, ...incoming];
        deferred = await engine.applyRemoteRecords(batch, settleConflicts: false);
        cursor = page.nextSince;
        if (!page.hasMore) break;
      }
      if (deferred.isNotEmpty) {
        deferred = await engine.applyRemoteRecords(deferred);
      }

      final merge = await engine.mergeLocalDataAfterFirstPull(
        login: result,
        remoteUuids: remoteUuids,
        keepOtherMembers: keepOtherMembers,
      );

      _serverUrl = url;
      _token = token;
      _isServer = true;
      _userUuid = result.userUuid;
      _username = result.username.isEmpty ? usernameFallback : result.username;
      _lastUsername = _username;
      _displayName = result.display;
      _memberUuid = result.memberUuid;
      _ledgerUuid = result.ledgerUuid;
      _ledgerName = result.ledgerName;
      _since = cursor;
      _lastError = null;
      _notice = merge.notice;
      _lastSyncAt = null;
      await _persistAuthMeta();
      await engine.metaSet('since_seq', '$cursor');
      if (epoch.isNotEmpty) await engine.metaSet('server_epoch', epoch);
      await engine.metaSet('last_username', _username ?? usernameFallback);
      if (_notice == null) {
        await engine.metaDelete('sync_notice');
      } else {
        await engine.metaSet('sync_notice', _notice!);
      }
      await _saveDeferred(deferred);
      _state = SyncState.idle;
      _pendingCount = await engine.pendingCount();
      _suspended = false;
      _notify();
      if (enableAutoTriggers && _foreground) _startPeriodic();
    } finally {
      auth.close();
    }
  }

  // ---------------------------------------------------------------------------
  // 接上服务器账本、邀请
  // ---------------------------------------------------------------------------

  SyncApiClient _ledgerClient() {
    final token = _token;
    if (token == null || token.isEmpty) {
      throw const SyncException('请先登录账号');
    }
    return _client(_serverUrl, token);
  }

  Future<ShareLedgerResult> shareCurrentLedger() async {
    final client = _ledgerClient();
    try {
      return await client.shareLedger();
    } finally {
      client.close();
    }
  }

  /// 把这个账本库接到服务器上的一本账：下载对方的数据，本机已有的合并后上传。
  /// 其他账本的数据不受影响。
  ///
  /// [keepOtherMembers] 用于把本机的账本传到一本**新**账本上：那边只有「我」，
  /// 其他成员照原样带上去；接到已有的账本时，本机的其他成员归到对方名下。
  Future<void> attach(
    ServerCredentials credentials,
    LedgerSession session, {
    bool keepOtherMembers = false,
  }) async {
    if (loggedIn) throw const SyncException('这本账已经在同步');
    await _ensureCanAttach();
    _suspended = true;
    _state = SyncState.syncing;
    _lastError = null;
    _notify();
    try {
      await _finishLedgerSync(
        url: credentials.serverUrl,
        token: credentials.token,
        result: LoginResult(
          token: credentials.token,
          userUuid: credentials.userUuid,
          username: session.username.isEmpty ? credentials.username : session.username,
          display: session.display.isEmpty ? credentials.displayName : session.display,
          memberUuid: session.memberUuid,
          ledgerUuid: session.ledgerUuid,
          ledgerName: session.ledgerName,
        ),
        usernameFallback: credentials.username,
        keepOtherMembers: keepOtherMembers,
      );
    } catch (_) {
      _state = _isServer ? SyncState.unauthorized : SyncState.notLoggedIn;
      _notify();
      rethrow;
    } finally {
      _suspended = false;
    }
    await syncNow();
  }

  Future<void> _persistAuthMeta() async {
    await engine.metaSet('server_url', _serverUrl);
    await engine.metaSet('token', _token ?? '');
    await engine.metaSet('user_uuid', _userUuid ?? '');
    await engine.metaSet('username', _username ?? '');
    await engine.metaSet('display_name', _displayName ?? '');
    await engine.metaSet('member_uuid', _memberUuid ?? '');
    await engine.metaSet('ledger_uuid', _ledgerUuid ?? '');
    await engine.metaSet('ledger_name', _ledgerName ?? '');
    await engine.metaSet(syncModeMetaKey, LedgerMode.server.name);
  }

  // ---------------------------------------------------------------------------
  // 一次性完整同步（同一时刻只跑一个）
  // ---------------------------------------------------------------------------

  Future<void> syncNow() {
    if (_handoffPending || !loggedIn || _stopping) return Future<void>.value();
    final active = _activeSync;
    if (active != null) {
      _queued = true;
      return active.future;
    }
    final completer = Completer<void>();
    _activeSync = completer;
    () async {
      _syncRunning = true;
      _state = SyncState.syncing;
      _lastError = null;
      _notify();
      final used = _token;
      try {
        await _runFullSync();
      } on SyncException catch (e) {
        if (e.unauthorized) {
          if (used != _token && loggedIn) {
            // 同步途中刚好重新登录了，用新的再来一次。
            _queued = true;
          } else {
            await _dropToken('登录已过期。$_needSignIn');
            if (used != null) account?.reportExpired(used);
          }
        } else if (e is SyncOfflineException) {
          await _markOffline(e.message);
        } else if (e.message == 'ledger_not_found') {
          await _markError('这本账在服务器上已经不在了，或者你已退出。本机数据还在。');
        } else {
          await _markError(e.message);
        }
      } on SocketException {
        await _markOffline('网络不可用，稍后会自动重试');
      } on TimeoutException {
        await _markOffline('网络超时，稍后会自动重试');
      } on HandshakeException {
        await _markOffline('安全连接失败，请检查网络');
      } on HttpException {
        await _markOffline('网络异常，稍后会自动重试');
      } catch (e) {
        await _markError('同步失败：$e');
      } finally {
        _syncRunning = false;
        _activeSync = null;
        if (!_disposed) notifyListeners();
        if (!completer.isCompleted) completer.complete();
        if (_queued && loggedIn && !_disposed) {
          _queued = false;
          unawaited(syncNow());
        }
      }
    }();
    return completer.future;
  }

  Future<void> _markOffline(String message) async {
    _state = SyncState.offline;
    _lastError = message;
    _pendingCount = await engine.pendingCount();
    _notify();
    _scheduleRetry();
  }

  Future<void> _markError(String message) async {
    _state = SyncState.error;
    _lastError = message;
    _pendingCount = await engine.pendingCount();
    _notify();
  }

  void _scheduleRetry() {
    if (!enableAutoTriggers) return;
    _retryTimer?.cancel();
    _retryTimer = Timer(retryDelay, () {
      _retryTimer = null;
      if (loggedIn && _foreground && _activeSync == null) {
        unawaited(syncNow());
      }
    });
  }

  Future<void> _runFullSync() async {
    final token = _token;
    if (token == null || token.isEmpty) return;
    final client = _client(_serverUrl, token);
    _storageFull = false;
    _damagedBlobs.clear();
    try {
      await _ensureSameLedger(client);
      // 以前没传上去的接着记着：这一轮中途断了也不能丢。
      await _loadSkippedBlobs();
      // 1) 推送 outbox（每批 ≤ 500）
      var pending = await engine.pendingRecords();
      var heldMoments = 0;
      final checkedBlobs = <String>{};
      final rejectedDeferred = <SyncRecord>[];
      for (var offset = 0; offset < pending.length;) {
        final end = (offset + 500).clamp(0, pending.length);
        final batch = pending.sublist(offset, end);
        await _uploadBlobs(batch, client, checkedBlobs);
        final PushResult result;
        try {
          result = await client.push(deviceId: db.deviceId, records: batch);
        } on SyncException catch (e) {
          // 旧版服务器不认识时光表，一批里有一条就整批退回，账单也跟着传不上去。
          // 时光和挂在它上面的图片先留在本机队列里，其余照常同步；服务器更新后下一轮自己补上。
          final rest = pending.sublist(offset);
          final others = [for (final r in rest) if (!_isMoment(r)) r];
          if (e.statusCode != 400 || others.length == rest.length) rethrow;
          heldMoments += rest.where((r) => r.table == 'moments').length;
          pending = others;
          offset = 0;
          continue;
        }
        offset = end;
        // 先让「推送之后没再改过」的出队，再应用服务器退回来的版本：
        // 还留在队列里的都是刚又改过的，不能被退回来的旧版本盖掉。
        final answered = {...result.accepted, for (final r in result.rejected) r.uuid};
        // 出队以后就没人再提这些图了，补传清单要先落盘。
        await _saveSkippedBlobs();
        await engine.clearPushed([for (final r in batch) if (answered.contains(r.uuid)) r]);
        if (result.rejected.isNotEmpty) {
          rejectedDeferred.addAll(await engine.applyRemoteRecords(
            result.rejected,
            keepLocalPending: true,
            settleConflicts: false,
          ));
        }
      }

      // 1.5) 升级过的高清缩略图：强制 PUT 覆盖服务端旧缩略图。
      await _uploadPendingThumbs(client);
      await _retrySkippedBlobs(client);
      await _saveSkippedBlobs();

      // 2) 拉取（按 seq 分页）
      var since = _since;
      var deferred = <SyncRecord>[
        ...await _loadDeferred(),
        ...rejectedDeferred,
      ];
      while (true) {
        final page = await client.pull(since: since, limit: 500);
        if (await _adoptEpoch(page.epoch)) {
          since = 0;
          deferred = [];
          continue;
        }
        final incoming = [for (final p in page.records) p.record];
        // 暂存的旧版本如果这一页又来了新版，只应用新版。
        final newer = {for (final r in incoming) (r.table, r.uuid)};
        final batch = <SyncRecord>[
          for (final r in deferred)
            if (!newer.contains((r.table, r.uuid))) r,
          ...incoming,
        ];
        // 游标和暂存一起落盘：游标过去了而暂存没记下，那些账就再也拉不到了。
        await db.transaction(() async {
          deferred = await engine.applyRemoteRecords(batch, keepLocalPending: true, settleConflicts: false);
          await _saveDeferred(deferred);
          if (page.nextSince != since) await engine.metaSet('since_seq', '${page.nextSince}');
        });
        since = page.nextSince;
        _since = since;
        if (!page.hasMore) break;
      }
      if (deferred.isNotEmpty) {
        deferred = await engine.applyRemoteRecords(deferred, keepLocalPending: true);
      }
      deferred = _withoutOrphans(deferred);
      await _saveDeferred(deferred);

      // 3) 下载缺失的缩略图与自定义图标（原图全屏查看时按需下载）
      final tasks = await engine.missingBlobDownloads();
      var mediaChanged = false;
      for (final task in tasks) {
        if (task.thumb && _badRemoteThumbs.contains(task.sha256)) continue;
        try {
          final bytes = await client.getBlob(task.sha256, thumb: task.thumb);
          await engine.saveBlobBytes(task, bytes);
          mediaChanged = true;
          // 服务器上的缩略图已损坏时，每轮重下也没有用，下次启动再试。旧规格的会被高清版替换，继续重下。
          if (task.thumb &&
              await mediaStore.readImageSize(mediaStore.thumbFile(task.relativePath), checkEnd: true) == null) {
            _badRemoteThumbs.add(task.sha256);
          }
        } on SyncException catch (e) {
          if (e.statusCode == 404 && !e.unauthorized) continue;
          rethrow;
        }
      }
      if (mediaChanged) bumpMediaRevision();

      // 4) 拉取到新的周期规则后补齐到期期次；新生成的账单会进 outbox，
      //    下面的 pendingCount 检测到后会让本轮结束后自动再推一轮。
      try {
        await RecurringGenerator(db).generateDue();
      } catch (_) {
        // 周期账单生成失败不影响本轮同步结果，下次同步或启动会重试。
      }

      final damaged = _skippedBlobs.where((b) => b['kind'] != 't' && _damagedBlobs.contains(b['sha'])).length;
      final full = _skippedBlobs.length - damaged;
      _lastError = deferred.isNotEmpty
          ? '${deferred.length} 条远端记录缺少依赖，下次同步重试'
          : heldMoments > 0
          ? '同步服务器的版本还不支持时光，有 $heldMoments 条时光记录先留在这台手机上。账单照常同步，服务器更新后会自动补传。'
          : full > 0
          ? '服务器上的图片空间用完了，有 $full 张图片只留在这台手机上。账单照常同步，腾出空间后会自动补传。'
          : damaged > 0
          ? '有 $damaged 张图片在这台手机上的文件已损坏，没有传到服务器。账单照常同步。'
          : null;
      _lastSyncAt = DateTime.now();
      await engine.metaSet('last_sync_at', isoUtc(_lastSyncAt!));
      _state = SyncState.idle;
      _retryTimer?.cancel();
      _retryTimer = null;
      _pendingCount = await engine.pendingCount();
      _notify();
      // 被旧服务器退回的时光还在队列里，马上再试只会再被退一次。
      if (_pendingCount > 0 && heldMoments == 0) _queued = true;
    } finally {
      client.close();
    }
  }

  static bool _isMoment(SyncRecord r) =>
      r.table == 'moments' || (r.table == 'attachments' && r.data['owner_type'] == 'moment');

  /// 子记录没有独立业务含义：全量拉取并重试后仍找不到父记录，
  /// 说明父记录已被删除或是历史遗留的孤立关联，丢弃而不是永久阻塞同步。
  static List<SyncRecord> _withoutOrphans(List<SyncRecord> deferred) {
    const dependentTables = {
      'bill_tags',
      'refunds',
      'attachments',
      'savings_entries',
      'item_logs',
    };
    return [
      for (final r in deferred)
        if (!dependentTables.contains(r.table)) r,
    ];
  }

  /// [requireImages]：交接时原图两边都没有就停下，不能让唯一的一份悄悄丢掉。
  Future<void> _uploadBlobs(
    List<SyncRecord> records,
    SyncApiClient client,
    Set<String> checked, {
    bool requireImages = false,
  }) async {
    for (final record in records) {
      if (record.isDeleted) continue;
      if (record.table == 'attachments') {
        final row = await engine.attachmentRowByUuid(record.uuid);
        if (requireImages && (row == null || (row['sha256'] as String? ?? '').isEmpty ||
            (row['original_path'] as String? ?? '').isEmpty)) {
          throw const SyncException('待上传的交接图片信息不完整');
        }
        if (row == null) continue;
        final sha = row['sha256'] as String? ?? '';
        if (sha.isEmpty) continue;
        final originalPath = row['original_path'] as String? ?? '';
        if (originalPath.isNotEmpty && checked.add('o:$sha')) {
          final file = mediaStore.originalFile(originalPath);
          if (await file.exists()) {
            final exists = await client.blobExists(sha);
            if (!exists) await _put(client, sha, file, originalPath);
          } else if (requireImages && !await client.blobExists(sha)) {
            throw const SyncException('本机和服务器都缺少待上传的交接原图');
          }
        }
        if (checked.add('t:$sha')) {
          final thumbPath = row['thumb_path'] as String? ?? '';
          if (thumbPath.isNotEmpty) {
            final file = mediaStore.thumbFile(thumbPath);
            if (await file.exists()) {
              final exists = await client.blobExists(sha, thumb: true);
              if (!exists) await _put(client, sha, file, thumbPath, thumb: true);
            }
          }
        }
      } else if (record.table == 'categories' &&
          record.data['icon_type'] == 'custom') {
        final sha = (record.data['icon_ref'] ?? '').toString();
        if (sha.isEmpty || !checked.add('i:$sha')) continue;
        final file = mediaStore.iconFile('media/icons/$sha.png');
        if (await file.exists()) {
          final exists = await client.blobExists(sha);
          if (!exists) await _put(client, sha, file, 'media/icons/$sha.png', icon: true);
        } else if (requireImages && !await client.blobExists(sha)) {
          throw const SyncException('本机和服务器都缺少待上传的交接图标');
        }
      }
    }
  }

  /// 服务器说图片空间满了时，这一轮后面的图都不再试，记下来以后补传；账单照常同步。
  bool _storageFull = false;

  /// 还没传上去的图，和 [_skippedBlobsKey] 里存的是同一份；传成功或图删掉了才拿掉。
  final List<Map<String, String>> _skippedBlobs = [];

  /// 这一轮发现本机文件已经坏了的图。
  final Set<String> _damagedBlobs = {};
  static const _skippedBlobsKey = 'blobs_waiting_for_space';

  Future<void> _put(
    SyncApiClient client,
    String sha,
    File file,
    String path, {
    bool thumb = false,
    bool icon = false,
  }) async {
    final entry = {'sha': sha, 'path': path, 'kind': icon ? 'i' : (thumb ? 't' : 'o')};
    bool same(Map<String, String> b) => b['sha'] == sha && b['kind'] == entry['kind'];
    if (!_storageFull) {
      final bytes = await file.readAsBytes();
      // 服务器会核对原图和图标的摘要，坏文件每次都被拒，整本账就一直卡在这里：跳过并记下，修好了再传。
      if (!thumb && sha256.convert(bytes).toString() != sha.toLowerCase()) {
        // 别的设备已经传过完好的，就不用再惦记了。
        if (await client.blobExists(sha)) {
          _skippedBlobs.removeWhere(same);
          return;
        }
        _damagedBlobs.add(sha);
      } else {
        try {
          await client.putBlob(sha, bytes, thumb: thumb);
          _skippedBlobs.removeWhere(same);
          return;
        } on SyncException catch (e) {
          if (!e.storageFull) rethrow;
          _storageFull = true;
        }
      }
    }
    if (!_skippedBlobs.any(same)) _skippedBlobs.add(entry);
  }

  Future<void> _loadSkippedBlobs() async {
    _skippedBlobs.clear();
    final raw = await engine.metaGet(_skippedBlobsKey);
    if (raw == null || raw.isEmpty) return;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! List) return;
      for (final item in decoded) {
        if (item is! Map) continue;
        final sha = '${item['sha'] ?? ''}';
        final path = '${item['path'] ?? ''}';
        if (sha.isEmpty || path.isEmpty) continue;
        _skippedBlobs.add({'sha': sha, 'path': path, 'kind': '${item['kind'] ?? ''}'});
      }
    } on FormatException {
      // 记坏了就当没有。
    }
  }

  Future<void> _saveSkippedBlobs() => _skippedBlobs.isEmpty
      ? engine.metaDelete(_skippedBlobsKey)
      : engine.metaSet(_skippedBlobsKey, jsonEncode(_skippedBlobs));

  /// 上次因为空间满没传上去的图，这次再试；还是满的就接着留着。
  Future<void> _retrySkippedBlobs(SyncApiClient client) async {
    for (final entry in [..._skippedBlobs]) {
      final path = entry['path']!;
      final kind = entry['kind']!;
      final file = switch (kind) {
        'i' => mediaStore.iconFile(path),
        't' => mediaStore.thumbFile(path),
        _ => mediaStore.originalFile(path),
      };
      // 图已经被删掉的不用再传。
      if (!await file.exists()) {
        if (_handoffPending && !await client.blobExists(entry['sha']!, thumb: kind == 't')) {
          throw const SyncException('缺少交接清单里待补传的图片');
        }
        _skippedBlobs.remove(entry);
        continue;
      }
      await _put(client, entry['sha']!, file, path, thumb: kind == 't', icon: kind == 'i');
    }
  }

  /// 把升级后的高清缩略图强制 PUT 到服务端（覆盖旧版本）。只清除本轮已处理的待办。
  Future<void> _uploadPendingThumbs(SyncApiClient client) async {
    const key = ThumbnailUpgrader.pendingUploadKey;
    final list = (await ThumbnailUpgrader.pendingUploads(engine)).toList();
    if (list.isEmpty) return;

    // 网络请求期间升级任务可能已追加新图，只移除这一轮处理完的部分。
    final done = <String>{};
    Future<void> acknowledge() async {
      if (done.isEmpty) return;
      await db.transaction(() async {
        final pending = await ThumbnailUpgrader.pendingUploads(engine);
        pending.removeAll(done);
        if (pending.isEmpty) {
          await engine.metaDelete(key);
        } else {
          await engine.metaSet(key, jsonEncode(pending.toList()));
        }
      });
    }

    for (final sha in list) {
      final file = mediaStore.thumbFile('media/thumbs/$sha.jpg');
      try {
        if (!await file.exists()) continue;
        final bytes = await file.readAsBytes();
        // 核对即将发送的字节，不能用截断的本机文件覆盖服务端完好副本。
        if (!MediaStore.validThumbBytes(bytes, upgraded: true)) continue;
        await client.putBlob(sha, bytes, thumb: true);
        done.add(sha);
      } catch (e) {
        await acknowledge();
        // 空间满了不算同步失败，留着下次再传。
        if (e is SyncException && e.storageFull) return;
        rethrow;
      }
    }
    await acknowledge();
  }

  /// 记下服务器数据的代号。代号换了说明它从备份恢复过，游标和序号都对不上了：
  /// 返回 true，本机记录全部重新排队，从头拉。
  Future<bool> _adoptEpoch(String epoch) async {
    if (epoch.isEmpty) return false;
    final known = await engine.metaGet('server_epoch');
    if (known == epoch) return false;
    final restored = known != null;
    await db.transaction(() async {
      await engine.metaSet('server_epoch', epoch);
      if (!restored) return;
      await engine.enqueueAll();
      await engine.metaDelete('since_seq');
      await engine.metaDelete('deferred_records');
    });
    if (restored) _since = 0;
    return restored;
  }

  Future<List<SyncRecord>> _loadDeferred() async {
    final raw = await engine.metaGet('deferred_records');
    if (raw == null || raw.isEmpty) return [];
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! List) return [];
      return [
        for (final item in decoded)
          if (item is Map) SyncRecord.fromJson(Map<String, dynamic>.from(item)),
      ];
    } catch (_) {
      return [];
    }
  }

  Future<void> _saveDeferred(List<SyncRecord> deferred) async {
    if (deferred.isEmpty) {
      await engine.metaDelete('deferred_records');
    } else {
      await engine.metaSet(
        'deferred_records',
        jsonEncode([for (final r in deferred) r.toJson()]),
      );
    }
  }

  // ---------------------------------------------------------------------------
  // 按需下载原图（全屏查看时调用）
  // ---------------------------------------------------------------------------

  /// 做完整备份时用：手机上没有的原图临时下载到 [dir]，用完由调用方删除。
  /// 没登录、服务器上没有、连续连不上都返回 null。用完要 close。
  ({Future<File?> Function(String sha256) fetch, void Function() close}) openOriginalFetcher(Directory dir) {
    if (!loggedIn) return (fetch: (_) async => null, close: () {});
    final client = _client(_serverUrl, _token);
    var failures = 0;
    return (
      fetch: (sha) async {
        // 服务器连不上时别让每张图都等到超时。
        if (failures >= 3) return null;
        try {
          final file = File('${dir.path}/original-$sha');
          await file.writeAsBytes(await client.getBlob(sha));
          failures = 0;
          return file;
        } on SyncException catch (e) {
          if (e.statusCode != 404) failures++;
          return null;
        }
      },
      close: client.close,
    );
  }

  /// 保证手机上有一份完好的原图：没有或坏了就从服务器下载。
  /// 下回来的内容对不上按失败算，原来的文件原样留着。
  Future<void> ensureOriginal(Attachment attachment) async {
    final target = mediaStore.originalFile(attachment.originalPath);
    final sha = attachment.sha256;
    if (await MediaStore.isIntact(target, sha)) return;
    final damaged = await target.exists();
    const noGoodCopy = '这张图片的文件坏了，服务器上也没有完整的';
    if (!loggedIn) {
      throw SyncException(
        !damaged
            ? '未开启服务器同步，无法下载原图'
            : state == SyncState.unauthorized
            ? '这张图片在手机上的文件坏了，重新登录后再打开才能下载'
            : '这张图片在手机上的文件坏了，没有别的副本',
      );
    }
    final client = _client(_serverUrl, _token);
    try {
      final bytes = await client.getBlob(sha);
      if (sha.isNotEmpty && sha256.convert(bytes).toString() != sha.toLowerCase()) {
        throw SyncException(damaged ? noGoodCopy : '下载到的原图不完整');
      }
      await MediaStore.writeFile(target, bytes);
    } on SyncException catch (e) {
      if (e.statusCode == 404 && !e.unauthorized) {
        throw SyncException(damaged ? noGoodCopy : '服务器上没有这张原图');
      }
      if (!damaged || e.message == noGoodCopy) rethrow;
      throw SyncException('这张图片的文件坏了，重新下载没成功：${e.message}', statusCode: e.statusCode);
    } finally {
      client.close();
    }
  }
}
