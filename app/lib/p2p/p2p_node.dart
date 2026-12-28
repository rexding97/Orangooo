import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../data/ledgers/ledger_contracts.dart';
import '../sync/convert/convert_contracts.dart';
import '../sync/convert/ledger_converter.dart' show PreparedJoin;
import 'identity/device_identity.dart';
import 'identity/invite_code.dart';
import 'identity/pairing.dart';
import 'net/lan_discovery.dart';
import 'net/lan_signal.dart';
import 'net/p2p_platform.dart';
import 'net/peer_connector.dart';
import 'net/signal_channels.dart';
import 'net/signal_client.dart';
import 'net/webrtc_transport.dart';
import 'p2p_backend.dart';
import 'p2p_contracts.dart';
import 'session/message_channel.dart';
import 'session/p2p_session.dart';
import 'session/sync_coordinator.dart';

/// 传输层对上的样子；测试里换成内存实现。
abstract interface class NodeTransport implements PeerTransport {
  void attach(SignalChannel channel);
  Future<void> detach(SignalChannel channel);
  Future<PeerLink> acceptKnock(KnockEvent knock, SignalChannel via);
  void recheckAll();
  Future<void> close();
}

typedef TransportFactory = NodeTransport Function({
  required DeviceIdentity identity,
  required KnownPeer? Function(String deviceId) lookup,
  required List<String> Function() stunServers,
});

class _WebRtcNodeTransport extends WebRtcTransport implements NodeTransport {
  _WebRtcNodeTransport({
    required super.identity,
    required super.lookup,
    required super.stunServers,
  });
}

/// 全 App 一个：设备身份、发现服务、局域网发现、直连和后台常驻。
///
/// 有直连账本、或正在扫码加入时才启动；其他用户不会多出任何网络请求。
class P2pNode extends ChangeNotifier implements P2pNodeService {
  P2pNode({
    required this.prefs,
    SecretStore secrets = const SecureSecretStore(),
    P2pPlatform? platform,
    TransportFactory? transportFactory,
    Future<List<String>> Function()? lanHosts,
    LanSignalChannel Function(String deviceId, LanDiscovery discovery)? lanFactory,
    this.syncInterval = const Duration(minutes: 15),
    this.builtInSignalUrl = const String.fromEnvironment('DEFAULT_SIGNAL_URL'),
    this.builtInSignalKey = const String.fromEnvironment('DEFAULT_SIGNAL_KEY'),
  }) : _secrets = secrets,
       platform = platform ?? P2pPlatform(),
       _transportFactory = transportFactory ?? _WebRtcNodeTransport.new,
       _lanHosts = lanHosts ?? localLanHosts,
       _lanFactory =
           lanFactory ??
           ((id, discovery) => LanSignalChannel(deviceId: id, discovery: discovery)),
       _identities = DeviceIdentityStore(secrets);

  static const String _accessKeyName = 'signal_access_key_v1';
  static const String _urlKey = 'p2p.signal_url_v1';
  static const String _keepAliveKey = 'p2p.keep_alive_v1';
  static const String _bootKey = 'p2p.start_on_boot_v1';
  static const String _originalsKey = 'p2p.originals_on_wifi_v1';
  static const String _nameKey = 'p2p.device_name_v1';

  final SharedPreferences prefs;
  final SecretStore _secrets;
  final P2pPlatform platform;
  final TransportFactory _transportFactory;
  final Future<List<String>> Function() _lanHosts;
  final LanSignalChannel Function(String, LanDiscovery) _lanFactory;
  final DeviceIdentityStore _identities;
  final Duration syncInterval;

  /// 打包时带进来的默认发现服务（`--dart-define-from-file`）。源码里不写地址，不带就是空。
  /// 用户自己没填过时用它；填过或停用过，就一直按用户的来。
  @override
  final String builtInSignalUrl;
  final String builtInSignalKey;

  /// 账本管理建好后由主程序填上；两者互相需要。
  late LedgerManager manager;

  /// 本机原来就有这本账、但还不是直连时，加入前先把它转成直连。由转化模块提供。
  Future<PreparedJoin> Function(String localId)? prepareExisting;

  P2pSettings _settings = const P2pSettings();
  bool _settingsLoaded = false;
  bool _notificationAllowed = false, _batteryUnrestricted = false;

  DeviceIdentity? _identity;
  LanSignalChannel? _lan;
  SignalClient? _signal;

  /// 扫到的二维码用的是另一个发现服务时，只在配对期间连着它。
  SignalClient? _pairingSignal;
  NodeTransport? _transport;
  SyncCoordinator? _coordinator;
  late PeerConnector _connector;
  Future<DeviceIdentity>? _starting;
  final List<StreamSubscription<void>> _subscriptions = [];
  final List<StreamSubscription<PresenceChange>> _presence = [];
  Timer? _periodic;
  bool _foreground = true, _disposed = false;

  final Map<String, P2pBackend> _backends = {};
  final Set<String> _joining = {};
  final Set<PairingSession> _pairings = {};
  final Map<String, void Function(int done, int total)> _pairingProgress = {};
  final List<ConnectAttempt> _attempts = [];

  List<ConnectAttempt> get attempts => List.unmodifiable(_attempts.reversed);

  // ---------------------------------------------------------------------------
  // 启动与停止
  // ---------------------------------------------------------------------------

  Future<void> loadSettings() async {
    if (_settingsLoaded) return;
    String key = '';
    try {
      key = await _secrets.read(_accessKeyName) ?? '';
    } catch (_) {
      // 读不出口令时按没填处理，局域网仍可用。
    }
    final saved = prefs.getString(_urlKey);
    final builtIn = saved == null && builtInSignalUrl.isNotEmpty;
    _settings = P2pSettings(
      signalUrl: builtIn ? builtInSignalUrl : saved ?? '',
      signalAccessKey: builtIn ? builtInSignalKey : key,
      builtInSignal: builtIn,
      keepAlive: prefs.getBool(_keepAliveKey) ?? true,
      startOnBoot: prefs.getBool(_bootKey) ?? true,
      originalsOnWifi: prefs.getBool(_originalsKey) ?? true,
    );
    _settingsLoaded = true;
    await refreshPermissions();
  }

  Future<DeviceIdentity> ensureStarted() {
    _idle?.cancel();
    return _starting ??= _start().catchError((Object e) async {
      await _shutdown();
      throw e;
    });
  }

  Future<DeviceIdentity> _start() async {
    await _closing;
    await loadSettings();
    final identity = _identity = await _identities.loadOrCreate();
    final transport = _transport = _transportFactory(
      identity: identity,
      lookup: _lookup,
      stunServers: () => {...?_signal?.stunServers, ...?_pairingSignal?.stunServers}.toList(),
    );
    _connector = PeerConnector(
      transport: transport,
      routes: _routes,
      onAttempt: (attempt) {
        _attempts.add(attempt);
        if (_attempts.length > 50) _attempts.removeAt(0);
        _notifyAll();
      },
    );
    _coordinator = SyncCoordinator(
      identity: identity,
      connect: _connector.connect,
      incoming: transport.incoming,
      onProgress: (uuid, device, progress) {
        _backends[uuid]?.onSessionProgress(device, progress);
        _pairingProgress[uuid]?.call(progress.receivedSeq, progress.receiveTarget);
      },
      onSynced: (uuid, device) => unawaited(_backends[uuid]?.onSynced(device)),
      onResult: (device, result) {
        final backend = _backends[result.ledgerUuid];
        if (backend != null) unawaited(backend.onSessionResult(device, result));
        _updateStatus();
      },
    );
    await platform.attach();
    final lan = _lan = _lanFactory(identity.deviceId, platform);
    transport.attach(lan);
    _presence.add(lan.presence.listen(_onPresence));
    try {
      await lan.start();
    } catch (_) {
      // 局域网不可用时，跨网络那条路还能用。
    }
    _startSignal();
    _subscriptions
      ..add(platform.networkChanges.listen((_) => _onNetworkChanged()))
      ..add(platform.heartbeats.listen((_) => _onHeartbeat()));
    _periodic = Timer.periodic(syncInterval, (_) => _syncAll());
    _lastSync = DateTime.now();
    return identity;
  }

  void _startSignal() {
    if (_settings.signalUrl.isEmpty || _identity == null) return;
    final SignalClient signal;
    try {
      signal = SignalClient(
        identity: _identity!,
        url: _settings.signalUrl,
        accessKey: _settings.signalAccessKey,
      );
    } on FormatException {
      return;
    }
    _signal = signal;
    signal
      ..addListener(_notifyAll)
      ..setForeground(_foreground);
    _presence.add(signal.presence.listen(_onPresence));
    _transport!.attach(signal);
    unawaited(signal.watch(_watchSet));
    signal.start();
  }

  Future<void> _stopSignal() async {
    final signal = _signal;
    _signal = null;
    if (signal == null) return;
    signal.removeListener(_notifyAll);
    await _transport?.detach(signal);
    signal.dispose();
  }

  Future<void>? _closing;
  Timer? _idle;

  /// 没有直连账本、也没在配对时，过一会儿就停下来；换后端时会短暂没有账本，不急着停。
  void _stopWhenIdle() {
    _idle?.cancel();
    if (_starting == null || _backends.isNotEmpty || _disposed) return;
    _idle = Timer(const Duration(seconds: 30), () {
      if (_backends.isNotEmpty) return;
      _pairings.isNotEmpty ? _stopWhenIdle() : unawaited(_shutdown());
    });
  }

  Future<void> _shutdown() {
    _idle?.cancel();
    _starting = null;
    _periodic?.cancel();
    final subscriptions = [..._subscriptions, ..._presence];
    _subscriptions.clear();
    _presence.clear();
    final coordinator = _coordinator, transport = _transport, lan = _lan;
    final signals = [?_signal, ?_pairingSignal];
    _signal?.removeListener(_notifyAll);
    _coordinator = null;
    _transport = null;
    _lan = null;
    _signal = null;
    _pairingSignal = null;
    _identity = null;
    return _closing = () async {
      for (final s in subscriptions) {
        await s.cancel();
      }
      await coordinator?.close();
      await transport?.close();
      for (final signal in signals) {
        signal.dispose();
      }
      await lan?.stop();
      await platform.detach();
    }();
  }

  @override
  void dispose() {
    _disposed = true;
    unawaited(_shutdown());
    super.dispose();
  }

  void _notifyAll() {
    if (_disposed) return;
    notifyListeners();
    _updateStatus();
  }

  // ---------------------------------------------------------------------------
  // 账本
  // ---------------------------------------------------------------------------

  bool isJoining(String localId) => _joining.contains(localId) || _state(localId) == LedgerState.joining;
  bool isReadOnly(String localId) => _state(localId) != LedgerState.ready;

  LedgerState? _state(String localId) {
    for (final l in manager.ledgers) {
      if (l.localId == localId) return l.state;
    }
    return null;
  }

  Future<void> register(P2pBackend backend, {required bool attach}) async {
    _backends[backend.ledgerUuid] = backend;
    if (attach) {
      _coordinator?.attach(backend.sessionLedger);
    } else {
      await _coordinator?.detach(backend.ledgerUuid);
    }
    rosterChanged();
    if (_foreground) unawaited(_applyKeepAlive());
  }

  Future<void> unregister(P2pBackend backend) async {
    if (identical(_backends[backend.ledgerUuid], backend)) _backends.remove(backend.ledgerUuid);
    await _coordinator?.detach(backend.ledgerUuid);
    rosterChanged();
    unawaited(_applyKeepAlive());
    _stopWhenIdle();
  }

  void rosterChanged() {
    final ids = _watchSet;
    unawaited(_lan?.watch(ids));
    unawaited(_signal?.watch(ids));
    _notifyAll();
  }

  Set<String> get _watchSet => {for (final b in _backends.values) ...b.peerIds};

  KnownPeer? _lookup(String deviceId) {
    KnownPeer? removed;
    for (final backend in _backends.values) {
      final entry = backend.book?.roster.entries[deviceId];
      if (entry == null) continue;
      if (entry.active && backend.isMember) return (publicKey: entry.publicKey, allowed: true);
      removed = (publicKey: entry.publicKey, allowed: false);
    }
    return removed;
  }

  List<ConnectRoute> _routes() => [
    if (_lan case final lan?)
      ConnectRoute(lan, isLan: true, timeout: const Duration(seconds: 12)),
    if (_signal case final signal? when signal.connected)
      ConnectRoute(signal, isLan: false, timeout: const Duration(seconds: 20)),
  ];

  // ---------------------------------------------------------------------------
  // 在线与触发
  // ---------------------------------------------------------------------------

  bool isOnline(String deviceId) =>
      (_lan?.online.contains(deviceId) ?? false) ||
      (_signal?.online.contains(deviceId) ?? false);

  /// 至少有一条能找人的途径：填了发现服务却没连上、又不在 Wi-Fi 里时为 false。
  bool get canReachOthers =>
      (_signal?.connected ?? false) || platform.network.wifi || _settings.signalUrl.isEmpty;

  Future<void> refreshPresence() async {
    await _lan?.refresh();
  }

  void _onPresence(PresenceChange change) {
    for (final backend in _backends.values.toList()) {
      if (!backend.peerIds.contains(change.deviceId)) continue;
      change.online ? backend.onPresence() : backend.presenceLost();
    }
    _updateStatus();
  }

  DateTime _lastSync = DateTime.now();

  void _syncAll() {
    _lastSync = DateTime.now();
    for (final backend in _backends.values.toList()) {
      if (backend.attached) backend.onForeground();
    }
  }

  void _onNetworkChanged() {
    _signal?.onNetworkChanged();
    unawaited(_lan?.onNetworkChanged());
    _transport?.recheckAll();
    _updateStatus();
  }

  void _onHeartbeat() {
    _signal?.ping();
    // 手机休眠时 Dart 的定时器不走，借系统闹钟补上定时同步。
    if (DateTime.now().difference(_lastSync) >= syncInterval) _syncAll();
  }

  void setForeground(bool foreground) {
    _foreground = foreground;
    _signal?.setForeground(foreground);
    if (!foreground) return;
    unawaited(refreshPermissions());
    if (_starting != null) {
      unawaited(_applyKeepAlive());
      _syncAll();
    }
  }

  KeepAliveStatus? _shown;

  void _updateStatus() {
    if (_starting == null || _backends.isEmpty) return;
    final peers = _watchSet;
    final status = _backends.values.any((b) => b.busy)
        ? KeepAliveStatus.syncing
        : !platform.network.connected
            ? KeepAliveStatus.offline
            : peers.isNotEmpty && !peers.any(isOnline)
                ? KeepAliveStatus.peerOffline
                : KeepAliveStatus.online;
    if (status == _shown) return;
    _shown = status;
    unawaited(platform.setStatus(status));
  }

  Future<void> _applyKeepAlive() async {
    await platform.setKeepAlive(
      enabled: _settings.keepAlive && _backends.isNotEmpty,
      startOnBoot: _settings.startOnBoot,
    );
    // 服务刚启动时通知是默认文字，要重发一次状态。
    _shown = null;
    _updateStatus();
  }

  // ---------------------------------------------------------------------------
  // 会话
  // ---------------------------------------------------------------------------

  SyncCoordinator get _sessions =>
      _coordinator ?? (throw const P2pException(P2pErrorCode.signalUnavailable, 'not_started'));

  Future<void> sync(String ledgerUuid, PeerDevice peer) => _sessions.sync(ledgerUuid, peer);

  /// 确保和 [peer] 连着，不等同步完。
  Future<void> connect(String ledgerUuid, PeerDevice peer) => _sessions.connect(ledgerUuid, peer);
  void poke(String ledgerUuid) => _coordinator?.poke(ledgerUuid);
  Future<File?> fetchOriginal(String ledgerUuid, PeerDevice peer, String sha256) =>
      _sessions.fetchOriginal(ledgerUuid, peer, sha256);
  Future<void> sendMoved(String ledgerUuid, PeerDevice peer, MovedNotice notice) =>
      _sessions.sendMoved(ledgerUuid, peer, notice);
  /// 加入方：在配对的连接上发起首次同步，等到收发完整。
  Future<void> syncAsJoiner(MessageChannel channel, SessionLedger ledger) =>
      _sessions.untilSynced(ledger.ledgerUuid, _sessions.initiate(channel, ledger));

  /// 邀请方：等对方发起。对方要先建账本、并入名单，所以等久一点。
  Future<void> syncAsInviter(MessageChannel channel, String ledgerUuid) => _sessions.untilSynced(
    ledgerUuid,
    _sessions.respond(channel, helloTimeout: const Duration(minutes: 2)),
  );

  // ---------------------------------------------------------------------------
  // 配对
  // ---------------------------------------------------------------------------

  Future<String> deviceName() async {
    final saved = prefs.getString(_nameKey) ?? '';
    return saved.isNotEmpty ? saved : platform.deviceModel();
  }

  Future<PairingSession> invite(P2pBackend backend, Future<String> Function() resolveMember) async {
    await ensureStarted();
    final lan = _lan!, signal = _signal;
    final hosts = await _lanHosts();
    final port = lan.port;
    final useSignal = signal != null && signal.connected;
    final session = InviterPairing(
      identity: _identity!,
      members: backend.book!,
      ledgerName: backend.ledgerName,
      schemaVersion: backend.runtime.db.schemaVersion,
      deviceName: await deviceName(),
      channels: [lan, if (useSignal) signal],
      accept: _transport!.acceptKnock,
      resolveMember: resolveMember,
      sync: (channel, _) => syncAsInviter(channel, backend.ledgerUuid),
      signalUrl: useSignal ? _settings.signalUrl : '',
      accessKey: useSignal ? _settings.signalAccessKey : '',
      lanAddresses: [
        if (port != null)
          for (final host in hosts) '$host:$port',
      ],
    );
    await session.start();
    _hold(session);
    return session;
  }

  @override
  Future<PairingSession> join(String qrText) async {
    final payload = InvitePayload.parse(qrText);
    await _renewIdentityIfRemoved(payload.ledgerUuid);
    final identity = await ensureStarted();
    late final JoinerPairing session;
    session = JoinerPairing(
      payload: payload,
      identity: identity,
      deviceName: await deviceName(),
      schemaVersion: manager.active.db.schemaVersion,
      channels: [
        if (payload.lanAddresses.isNotEmpty) () async => _lan!.toInviter(payload.lanAddresses),
        if (payload.signalUrl.isNotEmpty) () => _signalFor(payload),
      ],
      connect: (peer, via) => _transport!.connect(
        peer,
        via: via,
        timeout: const Duration(seconds: 25),
      ),
      join: (approval) => _completeJoin(payload, approval, session),
    );
    _hold(session);
    unawaited(
      session.start().whenComplete(() async {
        await _dropPairingSignal();
        await _afterFailedJoin(session);
        _stopWhenIdle();
      }),
    );
    return session;
  }

  /// 配对结束前留住引用，免得没有监听者时被当成没人用。
  void _hold(PairingSession session) {
    _pairings.add(session);
    void check() {
      final step = session.status.step;
      if (step == PairingStep.done || step == PairingStep.failed) {
        _pairings.remove(session);
        unawaited(Future.microtask(() => session.removeListener(check)));
      }
    }

    session.addListener(check);
  }

  Future<PairingSignal> _signalFor(InvitePayload payload) async {
    final own = _signal;
    if (own != null && _settings.signalUrl == payload.signalUrl) {
      await own.waitOnline(timeout: const Duration(seconds: 10));
      return own;
    }
    await _dropPairingSignal();
    final signal = _pairingSignal = SignalClient(
      identity: _identity!,
      url: payload.signalUrl,
      accessKey: payload.accessKey,
    );
    await signal.waitOnline(timeout: const Duration(seconds: 10));
    return signal;
  }

  Future<void> _dropPairingSignal() async {
    _pairingSignal?.dispose();
    _pairingSignal = null;
  }

  Future<String> _completeJoin(
    InvitePayload payload,
    JoinApproval approval,
    JoinerPairing session,
  ) async {
    final existing = manager.ledgers
        .where((l) => l.ledgerUuid == approval.ledgerUuid && l.state != LedgerState.archived)
        .firstOrNull;
    PreparedJoin? prepared;
    final String localId;
    if (existing == null) {
      final created = await manager.create(
        name: approval.ledgerName.isEmpty ? '共享账本' : approval.ledgerName,
        mode: LedgerMode.p2p,
        ledgerUuid: approval.ledgerUuid,
        state: LedgerState.joining,
        seed: false,
      );
      localId = created.localId;
    } else {
      if (existing.state == LedgerState.converting) {
        throw const P2pException(
          P2pErrorCode.localPrepare,
          null,
          '本机这本账上次的转化还没完成，请先到「我的账本」里处理，再重新扫码。',
        );
      }
      localId = existing.localId;
      _joining.add(localId);
    }
    _pairingProgress[approval.ledgerUuid] = session.reportProgress;
    try {
      if (existing != null && existing.mode != LedgerMode.p2p) {
        try {
          prepared = await prepareExisting!(localId);
        } on ConvertException catch (e) {
          throw P2pException(P2pErrorCode.localPrepare, null, e.message);
        }
      }
      final backend = (await manager.open(localId)).backend;
      if (backend is! P2pBackend) throw const P2pException(P2pErrorCode.wrongLedger, 'backend');
      if (existing?.state == LedgerState.handoff) {
        await backend.checkHandoff(approval);
      }
      await backend.completeJoin(approval);
      if (existing?.state == LedgerState.handoff) await backend.finishHandoff();
      await manager.setState(localId, LedgerState.ready);
      await prepared?.commit();
    } catch (_) {
      await prepared?.rollback();
      // 刚建的库里只有对方传来的一部分，没有本机记的账；本来就有的一律保留。
      if (existing == null) {
        try {
          await manager.deleteLocal(localId);
        } catch (_) {}
      }
      rethrow;
    } finally {
      _joining.remove(localId);
      _pairingProgress.remove(approval.ledgerUuid);
    }
    // 以后要靠同一个发现服务找到对方；自己已经填过的不改。
    if (_settings.signalUrl.isEmpty && payload.signalUrl.isNotEmpty) {
      await updateSettings(
        P2pSettings(
          signalUrl: payload.signalUrl,
          signalAccessKey: payload.accessKey,
          keepAlive: _settings.keepAlive,
          startOnBoot: _settings.startOnBoot,
          originalsOnWifi: _settings.originalsOnWifi,
        ),
      );
    }
    return localId;
  }

  /// 移除是永久的：被移出过的设备要换一个新身份才能再加入。
  /// 只有在本机没有其他账本还靠旧身份时才换，否则那些账本会一起断开。
  bool _identityInUse(String except) => _backends.values.any(
    (b) => b.ledgerUuid != except && !b.expelled && b.peerIds.isNotEmpty,
  );

  Future<void> _renewIdentityIfRemoved(String ledgerUuid) async {
    final backend = _backends[ledgerUuid];
    if (backend == null || !backend.expelled || _identityInUse(ledgerUuid)) return;
    await _renewIdentity();
  }

  Future<void> _afterFailedJoin(JoinerPairing session) async {
    // 本机已经没有那本账了，只能从对方的答复里知道自己被移出过。换好身份，再扫一次就能加入。
    if (session.status.error == P2pErrorCode.notMember &&
        !_identityInUse(session.payload.ledgerUuid)) {
      await _renewIdentity();
    }
  }

  Future<void> _renewIdentity() async {
    final affected = _backends.values.toList();
    await _shutdown();
    await _identities.reset();
    for (final backend in affected) {
      if (_backends[backend.ledgerUuid] == backend) await manager.reloadBackend(backend.localId);
    }
  }

  // ---------------------------------------------------------------------------
  // 设置
  // ---------------------------------------------------------------------------

  @override
  P2pSettings get settings => _settings;

  @override
  Future<void> updateSettings(P2pSettings settings) async {
    final url = settings.signalUrl.trim();
    if (url.isNotEmpty) signalEndpoint(url);
    final key = settings.signalAccessKey.trim();
    // 和自带的一样就不另存，以后安装包换了默认地址能跟着走。
    final builtIn =
        builtInSignalUrl.isNotEmpty && url == builtInSignalUrl && (key.isEmpty || key == builtInSignalKey);
    final next = P2pSettings(
      signalUrl: url,
      signalAccessKey: builtIn ? builtInSignalKey : key,
      builtInSignal: builtIn,
      keepAlive: settings.keepAlive,
      startOnBoot: settings.startOnBoot,
      originalsOnWifi: settings.originalsOnWifi,
    );
    final signalChanged =
        next.signalUrl != _settings.signalUrl || next.signalAccessKey != _settings.signalAccessKey;
    if (builtIn || next.signalAccessKey.isEmpty) {
      await _secrets.delete(_accessKeyName);
    } else {
      await _secrets.write(_accessKeyName, next.signalAccessKey);
    }
    if (builtIn) {
      await prefs.remove(_urlKey);
    } else {
      await prefs.setString(_urlKey, next.signalUrl);
    }
    await prefs.setBool(_keepAliveKey, next.keepAlive);
    await prefs.setBool(_bootKey, next.startOnBoot);
    await prefs.setBool(_originalsKey, next.originalsOnWifi);
    _settings = next;
    if (signalChanged && _starting != null) {
      await _stopSignal();
      _startSignal();
    }
    if (_starting != null) await _applyKeepAlive();
    _notifyAll();
  }

  @override
  bool get signalConnected => _signal?.connected ?? false;
  @override
  bool get running => _starting != null;
  @override
  bool get notificationAllowed => _notificationAllowed;
  @override
  bool get batteryUnrestricted => _batteryUnrestricted;

  Future<void> refreshPermissions() async {
    _notificationAllowed = await platform.notificationAllowed();
    _batteryUnrestricted = await platform.batteryUnrestricted();
    if (!_disposed) notifyListeners();
  }

  @override
  Future<void> requestNotification() async {
    await platform.requestNotification();
    await refreshPermissions();
  }

  @override
  Future<void> openBatterySettings() => platform.openBatterySettings();
}
