import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'lan_discovery.dart';

/// 常驻通知上显示的状态；具体文字在原生侧，不含金额、商户和设备名。
enum KeepAliveStatus { online, syncing, peerOffline, offline }

@immutable
class NetworkState {
  const NetworkState({required this.connected, required this.wifi, required this.metered});

  static const NetworkState none = NetworkState(connected: false, wifi: false, metered: true);

  final bool connected;

  /// Wi-Fi 或有线。
  final bool wifi;

  /// 按流量计费（包括设成计费的 Wi-Fi）。
  final bool metered;

  /// 可以自动传原图。
  bool get allowsOriginals => connected && wifi && !metered;

  @override
  bool operator ==(Object other) =>
      other is NetworkState &&
      other.connected == connected &&
      other.wifi == wifi &&
      other.metered == metered;
  @override
  int get hashCode => Object.hash(connected, wifi, metered);
}

/// 安卓侧的后台常驻、网络变化、局域网发现和权限引导。
/// 其他平台和测试环境没有原生实现，全部安静地返回「不可用」。
class P2pPlatform implements LanDiscovery {
  P2pPlatform({
    this._methods = const MethodChannel('cn.rexding.chengtuan/p2p'),
    this._events = const EventChannel('cn.rexding.chengtuan/p2p_events'),
  });

  final MethodChannel _methods;
  final EventChannel _events;

  final _network = StreamController<NetworkState>.broadcast();
  final _heartbeat = StreamController<void>.broadcast();
  final _lan = StreamController<LanServiceEvent>.broadcast();
  StreamSubscription<dynamic>? _subscription;
  NetworkState _current = NetworkState.none;

  NetworkState get network => _current;

  /// 每次默认网络变化都会发，包括从一个 Wi-Fi 换到另一个。
  Stream<NetworkState> get networkChanges => _network.stream;

  /// 后台由系统闹钟唤醒，约 4 分钟一次；此时应立刻发心跳。
  Stream<void> get heartbeats => _heartbeat.stream;

  @override
  Stream<LanServiceEvent> get events => _lan.stream;

  /// 开始接收原生事件，并取一次当前网络状态。
  Future<void> attach() async {
    if (_subscription != null) return;
    _subscription = _events.receiveBroadcastStream().listen(_onEvent, onError: (Object _) {});
    final state = await _invoke<Map<Object?, Object?>>('networkState');
    if (state != null) _current = _readNetwork(state);
  }

  Future<void> detach() async {
    await _subscription?.cancel();
    _subscription = null;
  }

  NetworkState _readNetwork(Map<Object?, Object?> map) => NetworkState(
        connected: map['connected'] == true,
        wifi: map['wifi'] == true,
        metered: map['metered'] != false,
      );

  void _onEvent(Object? event) {
    if (event is! Map) return;
    switch (event['type']) {
      case 'network':
        _current = _readNetwork(event);
        _network.add(_current);
      case 'heartbeat':
        _heartbeat.add(null);
      case 'lan_found':
        final id = event['id'], hosts = event['hosts'], port = event['port'];
        if (id is String && hosts is List && port is int) {
          _lan.add(LanServiceFound(id, hosts: hosts.whereType<String>().toList(), port: port));
        }
      case 'lan_lost':
        if (event['id'] case final String id) _lan.add(LanServiceLost(id));
    }
  }

  Future<T?> _invoke<T>(String method, [Object? arguments]) async {
    try {
      return await _methods.invokeMethod<T>(method, arguments);
    } on MissingPluginException {
      return null;
    } on PlatformException {
      return null;
    }
  }

  /// 开关后台常驻；[startOnBoot] 单独控制开机启动。返回服务是否真的在运行。
  /// 要在界面可见时调用：安卓 12 起不允许在后台启动前台服务。
  Future<bool> setKeepAlive({required bool enabled, required bool startOnBoot}) async =>
      await _invoke<bool>('setKeepAlive', {'enabled': enabled, 'startOnBoot': startOnBoot}) ??
      false;

  Future<void> setStatus(KeepAliveStatus status) => _invoke<void>('setStatus', status.name);

  Future<bool> notificationAllowed() async => await _invoke<bool>('notificationAllowed') ?? false;

  /// 请求通知权限；以前拒绝过、系统不再弹窗时会打开通知设置页。
  Future<bool> requestNotification() async => await _invoke<bool>('requestNotification') ?? false;

  Future<bool> batteryUnrestricted() async => await _invoke<bool>('batteryUnrestricted') ?? false;
  Future<void> openBatterySettings() => _invoke<void>('openBatterySettings');

  /// 国产系统的自启动管理页；找不到时打开应用详情页。
  Future<void> openAutoStartSettings() => _invoke<void>('openAutoStartSettings');

  /// 本机型号，用作设备的默认名字。
  Future<String> deviceModel() async => await _invoke<String>('deviceModel') ?? '我的手机';

  @override
  Future<void> start({required String serviceId, required int port}) =>
      _invoke<void>('startLan', {'id': serviceId, 'port': port});

  @override
  Future<void> stop() => _invoke<void>('stopLan');
}
