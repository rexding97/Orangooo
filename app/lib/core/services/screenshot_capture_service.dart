import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

/// 悬浮团子的大小（dp）、不透明度（%）和中心点在屏幕上的位置（%）。
class BubbleLook {
  const BubbleLook({this.size = 52, this.opacity = 100, this.x, this.y});

  static const minSize = 36, maxSize = 72, minOpacity = 30;

  final int size;
  final int opacity;

  /// 都为空是默认位置：右边、靠上三分之一。
  final int? x;
  final int? y;

  factory BubbleLook.fromMap(Map<Object?, Object?> m) => BubbleLook(
    size: m['size'] as int? ?? 52,
    opacity: m['opacity'] as int? ?? 100,
    x: m['x'] as int?,
    y: m['y'] as int?,
  );

  Map<String, int> toMap() => {'size': size, 'opacity': opacity, 'x': ?x, 'y': ?y};

  /// 拖到哪儿是用户自己摆的，不算改过样子。
  bool get plain => size == 52 && opacity == 100;

  @override
  bool operator ==(Object other) =>
      other is BubbleLook && other.size == size && other.opacity == opacity && other.x == x && other.y == y;

  @override
  int get hashCode => Object.hash(size, opacity, x, y);
}

/// 截屏记账（Android 无障碍服务 + 悬浮截屏条）的 Flutter 侧通道。
///
/// 原生侧在用户点「确定」后把截图路径写进待处理文件并拉起 MainActivity，
/// 这里负责读取待处理截图、查询/设置开关、跳转系统无障碍设置。
class ScreenshotCaptureService {
  ScreenshotCaptureService([this._channel = const MethodChannel(channelName)]);

  static const String channelName = 'cn.rexding.chengtuan/screenshot_capture';

  final MethodChannel _channel;

  /// 截屏记账目前只有 Android 原生实现。
  bool get isSupported => Platform.isAndroid;

  Future<bool> isAccessibilityEnabled() async {
    try {
      final result = await _channel.invokeMethod<bool>(
        'isAccessibilityEnabled',
      );
      return result ?? false;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }

  /// 无障碍在系统里开没开、服务是不是真的在运行、有没有开错成旧版、是不是被系统限制着。
  Future<AccessibilityState> getAccessibilityState() async {
    final raw = await _quiet<Map<Object?, Object?>>('getAccessibilityState');
    // 老的原生层没有这个方法：只知道开没开，当它在运行。
    if (raw == null) {
      final on = await isAccessibilityEnabled();
      return AccessibilityState(enabled: on, connected: on);
    }
    return AccessibilityState.fromMap(raw);
  }

  Future<void> openAccessibilitySettings() async {
    try {
      await _channel.invokeMethod<void>('openAccessibilitySettings');
    } on MissingPluginException {
      // 非 Android 或测试环境：忽略。
    } on PlatformException {
      // 系统设置打不开时由页面提示用户手动前往。
    }
  }

  /// 打开系统的「显示在其他应用上层」页；打不开返回 false。
  Future<bool> openOverlaySettings() async {
    try {
      return await _channel.invokeMethod<bool>('openOverlaySettings') ?? false;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }

  /// 打开系统「应用信息」页：Android 13+ 侧载安装需要在这里允许「受限制的设置」。
  Future<void> openAppDetailsSettings() async {
    try {
      await _channel.invokeMethod<void>('openAppDetailsSettings');
    } on MissingPluginException {
      // 非 Android 或测试环境：忽略。
    } on PlatformException {
      // 打不开时由页面提示用户手动前往。
    }
  }

  Future<bool> isCaptureEnabled() async {
    try {
      final result = await _channel.invokeMethod<bool>('isCaptureEnabled');
      return result ?? false;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }

  Future<bool> setCaptureEnabled(bool enabled) async {
    try {
      final result = await _channel.invokeMethod<bool>(
        'setCaptureEnabled',
        enabled,
      );
      return result ?? enabled;
    } on MissingPluginException {
      return enabled;
    } on PlatformException {
      return !enabled;
    }
  }

  /// 是否「仅用本地 OCR」识别页面：默认关，即文字优先、OCR 兜底；
  /// 开启后不读取页面节点文字，只用本机 OCR。
  Future<bool> isOcrOnly() async {
    try {
      final result = await _channel.invokeMethod<bool>('isOcrOnly');
      return result ?? false;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }

  Future<bool> setOcrOnly(bool enabled) async {
    try {
      final result = await _channel.invokeMethod<bool>('setOcrOnly', enabled);
      return result ?? enabled;
    } on MissingPluginException {
      return enabled;
    } on PlatformException {
      return !enabled;
    }
  }

  Future<bool> isScreenshotSupported() async {
    try {
      final result = await _channel.invokeMethod<bool>('isScreenshotSupported');
      return result ?? true;
    } on MissingPluginException {
      return true;
    } on PlatformException {
      return false;
    }
  }

  /// 是否在支持的应用里始终显示悬浮按钮（默认关，只在识别到账单页时出现）。
  Future<bool> isAlwaysShow() async {
    try {
      final result = await _channel.invokeMethod<bool>('isAlwaysShow');
      return result ?? false;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }

  Future<bool> setAlwaysShow(bool alwaysShow) async {
    try {
      final result = await _channel.invokeMethod<bool>(
        'setAlwaysShow',
        alwaysShow,
      );
      return result ?? alwaysShow;
    } on MissingPluginException {
      return alwaysShow;
    } on PlatformException {
      return !alwaysShow;
    }
  }

  /// 悬浮按钮出现后无操作自动隐藏的秒数（默认 15，0 = 不自动隐藏）。
  Future<int> getAutoHideSeconds() async {
    try {
      final result = await _channel.invokeMethod<int>('getAutoHideSeconds');
      return result ?? 15;
    } on MissingPluginException {
      return 15;
    } on PlatformException {
      return 15;
    }
  }

  Future<int> setAutoHideSeconds(int seconds) async {
    try {
      final result = await _channel.invokeMethod<int>(
        'setAutoHideSeconds',
        seconds,
      );
      return result ?? seconds;
    } on MissingPluginException {
      return seconds;
    } on PlatformException {
      return -1;
    }
  }

  /// 悬浮团子的样子；没有原生实现时返回 null。
  Future<BubbleLook?> getBubbleLook() async {
    try {
      final raw = await _channel.invokeMapMethod<String, int>('getBubbleLook');
      return raw == null ? null : BubbleLook.fromMap(raw);
    } on MissingPluginException {
      return null;
    } on PlatformException {
      return null;
    }
  }

  /// 返回手机上实际生效的样子。
  Future<BubbleLook?> setBubbleLook(BubbleLook look) async {
    try {
      final raw = await _channel.invokeMapMethod<String, int>('setBubbleLook', look.toMap());
      return raw == null ? null : BubbleLook.fromMap(raw);
    } on MissingPluginException {
      return null;
    } on PlatformException {
      return null;
    }
  }

  List<Map<String, dynamic>> _mapList(Object? value) {
    if (value is! List) return const <Map<String, dynamic>>[];
    return value
        .whereType<Map>()
        .map((m) => m.map((k, v) => MapEntry(k.toString(), v)))
        .toList();
  }

  /// 下拉快捷开关里有没有放「截屏记账」。
  Future<bool> isCaptureTileAdded() async => await _quiet<bool>('isCaptureTileAdded') ?? false;

  /// 请系统问用户要不要把「截屏记账」放进下拉快捷开关。
  Future<CaptureTileResult> addCaptureTile() async => switch (await _quiet<String>('addCaptureTile')) {
    'added' => CaptureTileResult.added,
    'refused' => CaptureTileResult.refused,
    _ => CaptureTileResult.manual,
  };

  /// 系统截图后问不问，和相册权限给了没有。
  Future<ShotWatch> getShotWatch() async => ShotWatch.fromMap(await _quiet<Map<Object?, Object?>>('getShotWatch'));

  /// 打开时没有相册权限就请系统问用户；没给够的话返回的还是关。
  Future<ShotWatch> setShotWatch(bool on) async =>
      ShotWatch.fromMap(await _quiet<Map<Object?, Object?>>('setShotWatch', on));

  /// 用户手动截过的页面。`state`：auto 会自己弹，never 说过不弹，ask 可以定成自动弹，thin 文字太少认不出。
  /// `listed` 是已经在弹或不弹的名单里。
  Future<List<Map<String, dynamic>>> getManualPages() async => _mapList(await _quiet<List<Object?>>('getManualPages'));

  /// 以后到这类页面自动弹出团子；文字太少认不出来的返回 false。
  Future<bool> autoShowManualPage(int id) async => await _quiet<bool>('autoShowManualPage', id) ?? false;

  Future<void> clearManualPages() => _quiet<void>('clearManualPages');

  /// 用户定下的页面：到了会自动弹的，和 `mute` 为 true、不弹的。
  Future<List<Map<String, dynamic>>> getTriggerRules() async {
    try {
      final result = await _channel.invokeMethod<List<Object?>>('getTriggerRules');
      return _mapList(result);
    } on MissingPluginException {
      return const <Map<String, dynamic>>[];
    } on PlatformException {
      return const <Map<String, dynamic>>[];
    }
  }

  Future<List<Map<String, dynamic>>> removeTriggerRule(int ruleId) async {
    try {
      final result = await _channel.invokeMethod<List<Object?>>(
        'removeTriggerRule',
        ruleId,
      );
      return _mapList(result);
    } on MissingPluginException {
      return const <Map<String, dynamic>>[];
    } on PlatformException {
      return const <Map<String, dynamic>>[];
    }
  }

  /// 最近一次事件/检测结果（只含包名、类型、文字长度、关键词等，不含屏幕文字）。
  Future<Map<String, dynamic>> getCaptureDiagnostics() async {
    try {
      final result = await _channel
          .invokeMethod<Map<Object?, Object?>>('getCaptureDiagnostics');
      if (result == null) return const <String, dynamic>{};
      return result.map((key, value) => MapEntry(key.toString(), value));
    } on MissingPluginException {
      return const <String, dynamic>{};
    } on PlatformException {
      return const <String, dynamic>{};
    }
  }

  /// 截屏记账的运行记录：什么时候弹出、收起、为什么没弹。只有包名、窗口、时间和原因，不含屏幕文字。
  Future<String> getCaptureLog() async {
    try {
      return await _channel.invokeMethod<String>('getCaptureLog') ?? '';
    } on MissingPluginException {
      return '';
    } on PlatformException {
      return '';
    }
  }

  /// 把运行记录存成文件，打开系统的分享界面；发给谁由用户选。
  Future<bool> shareCaptureLog() async {
    try {
      return await _channel.invokeMethod<bool>('shareCaptureLog') ?? false;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }

  Future<void> clearCaptureLog() async {
    try {
      await _channel.invokeMethod<void>('clearCaptureLog');
    } on MissingPluginException {
      return;
    } on PlatformException {
      return;
    }
  }

  /// 读取并清空原生侧提交的截屏（没有则返回空列表）。每次点对勾、每次分享是一组。
  Future<List<List<String>>> consumePendingCapture() async {
    try {
      final result = await _channel.invokeMethod<List<Object?>>(
        'consumePendingCapture',
      );
      if (result == null) return const [];
      List<String> paths(Iterable<Object?> raw) => [
        for (final p in raw.whereType<String>())
          if (p.isNotEmpty) p,
      ];
      return [
        for (final group in [paths(result), for (final g in result.whereType<List<Object?>>()) paths(g)])
          if (group.isNotEmpty) group,
      ];
    } on MissingPluginException {
      return const [];
    } on PlatformException {
      return const [];
    }
  }

  /// 有点过对勾、等着在后台识别的截图。
  Future<bool> isCaptureSubmitted() async => await _quiet<bool>('isCaptureSubmitted') ?? false;

  /// 告诉悬浮团子识别到哪一步；[ticket] 用户点开时会从 [takeOpenCapture] 原样拿回来。
  /// 有 [brief] 时摆成一张卡片，用户能在上面直接记下。
  Future<void> reportCapture(CaptureProgress state, {String title = '', String ticket = '', CaptureBrief? brief}) =>
      _quiet<void>('reportCapture', {'state': state.name, 'title': title, 'ticket': ticket, ...?brief?.toMap()});

  /// 用户刚在悬浮卡片上点了「记下」的是哪一次；没有就返回 null。
  Future<String?> takeConfirmCapture() => _quiet<String>('takeConfirmCapture');

  /// 告诉悬浮团子「记下」成没成。没成时给了 [brief] 就再摆一次卡片，没给就让用户点开看。
  Future<void> answerConfirm(String ticket, {required bool saved, required String title, CaptureBrief? brief}) =>
      _quiet<void>('answerConfirm', {'ticket': ticket, 'saved': saved, 'title': title, ...?brief?.toMap()});

  /// 用户刚从悬浮团子点开的是哪一次；不是从那里来的返回 null，空字符串是截图还没取走。
  Future<String?> takeOpenCapture() => _quiet<String>('takeOpenCapture');

  /// 退回刚才的应用，[message] 用系统的小字提示。没有界面可退时返回 false。
  Future<bool> returnToPreviousApp([String? message]) async =>
      await _quiet<bool>('returnToPreviousApp', message) ?? false;

  Future<T?> _quiet<T>(String method, [Object? arguments]) async {
    try {
      return await _channel.invokeMethod<T>(method, arguments);
    } on MissingPluginException {
      return null;
    } on PlatformException {
      return null;
    }
  }

  static final _signals = StreamController<CaptureSignal>.broadcast();

  /// 悬浮团子那边来的通知。切换账本时新旧两个首页会同时在，所以用可以多人听的流。
  Stream<CaptureSignal> get signals {
    _channel.setMethodCallHandler((call) async {
      final signal = CaptureSignal.values.where((s) => s.method == call.method).firstOrNull;
      if (signal != null) _signals.add(signal);
    });
    return _signals.stream;
  }
}

/// 这个 App 的无障碍服务在系统名单里叫什么，和 strings.xml 里的 accessibility_service_label 一致。
/// 换包名前的旧版叫「橙团记账 · 截屏记账」，不带「新版」。
const captureServiceName = '橙团记账（新版）· 截屏记账';

/// 无障碍现在的情况。系统设置里开着不等于在运行：后台被清掉、刚升级完，都可能开着却没连上。
class AccessibilityState {
  const AccessibilityState({
    this.enabled = false,
    this.connected = false,
    this.otherEdition = false,
    this.restricted,
    this.chosen = true,
    this.maker = '',
  });

  factory AccessibilityState.fromMap(Map<Object?, Object?> m) => AccessibilityState(
    enabled: m['enabled'] == true,
    connected: m['connected'] == true,
    otherEdition: m['other'] == true,
    restricted: m['restricted'] as bool?,
    // 老的原生层不报这一项：当作动过，不多提醒。
    chosen: m['chosen'] != false,
    maker: '${m['maker'] ?? ''}',
  );

  /// 系统设置里开着。
  final bool enabled;

  /// 服务真的在运行。
  final bool connected;

  /// 系统里开着的是另一个橙团（换包名前的旧版），两个名字一样。
  final bool otherEdition;

  /// 系统把这个安装包当成侧载应用限制着，要先放行才开得了；查不出来是 null。
  final bool? restricted;

  /// 应用里的「启用截屏记账」动过没有。换安装包以后是全新的，只在系统里开了无障碍还不够。
  final bool chosen;

  /// 手机厂商，小写；各家解除限制的叫法不一样。
  final String maker;

  /// 能用：开着，也连上了。
  bool get working => enabled && connected;

  /// 开着却没在运行。
  bool get stalled => enabled && !connected;
}

/// 「系统截图后问我」的开关和相册权限。
class ShotWatch {
  const ShotWatch({this.on = false, this.access = PhotoAccess.none});

  factory ShotWatch.fromMap(Map<Object?, Object?>? m) => ShotWatch(
    on: m?['on'] == true,
    access: PhotoAccess.values.asNameMap()[m?['access']] ?? PhotoAccess.none,
  );

  final bool on;
  final PhotoAccess access;

  bool get working => on && access == PhotoAccess.all;

  /// 没打开成时告诉用户怎么办。
  String get problem => access == PhotoAccess.some
      ? '只给了选中的几张，看不到新截图；要选「始终允许全部」'
      : '没有相册权限，看不到新截图；可以在系统的应用信息里打开';
}

/// [some] 是只给了选中的几张照片。
enum PhotoAccess { all, some, none }

const captureTileByHand = '下拉通知栏，点编辑（铅笔图标），把「截屏记账」拖进去就行';

/// [manual] 是这台手机不能代为添加，要用户自己去编辑快捷开关。
enum CaptureTileResult { added, refused, manual }

enum CaptureSignal {
  /// App 被拉到前台，有截图要处理或有一笔要确认。
  opened('onCaptureReady'),

  /// 用户点了对勾，人还在别的应用里。
  submitted('onCaptureSubmitted'),

  /// 用户在悬浮卡片上点了「记下」，人还在别的应用里。
  confirmed('onCaptureConfirmed');

  const CaptureSignal(this.method);
  final String method;
}

/// 悬浮卡片上给用户核对的内容。
class CaptureBrief {
  const CaptureBrief({this.lines = const [], this.hint = '', this.confirm = false});

  final List<String> lines;

  /// 要用户留意的，写了就不能直接记。
  final String hint;

  /// 可以直接在卡片上点「记下」；否则只能点开核对。
  final bool confirm;

  Map<String, Object> toMap() => {'lines': lines, 'hint': hint, 'confirm': confirm};

  bool sameAs(CaptureBrief o) => confirm == o.confirm && hint == o.hint && listEquals(lines, o.lines);
}

/// 悬浮团子的状态，名字和 CaptureJob.State 对应；[none] 是这次不用管了。
enum CaptureProgress { working, ready, attention, none }

const Map<String, String> _captureApps = {
  'com.eg.android.AlipayGphone': '支付宝',
  'com.tencent.mm': '微信',
  'com.unionpay': '云闪付',
  'com.sankuai.meituan': '美团',
  'com.sankuai.meituan.takeoutnew': '美团外卖',
  'com.dianping.v1': '大众点评',
  'me.ele': '饿了么',
  'com.xunmeng.pinduoduo': '拼多多',
  'com.taobao.taobao': '淘宝',
  'com.tmall.wireless': '天猫',
  'com.jingdong.app.mall': '京东',
  'com.taobao.idlefish': '闲鱼',
  'com.wudaokou.hippo': '盒马',
  'com.ss.android.ugc.aweme': '抖音',
  'com.smile.gifmaker': '快手',
  'com.xingin.xhs': '小红书',
};

/// 截屏记账支持的应用叫什么；不认识的直接写包名。
String captureAppName(String pkg) => _captureApps[pkg] ?? (pkg.isEmpty ? '—' : pkg);

/// 用户教过的页面在哪个应用里；不在支持名单里的，用系统给的应用名。
String captureRuleApp(Map<String, dynamic> rule) {
  final pkg = '${rule['pkg'] ?? ''}';
  final label = '${rule['app'] ?? ''}';
  return _captureApps[pkg] ?? (label.isEmpty ? captureAppName(pkg) : label);
}

final screenshotCaptureServiceProvider = Provider<ScreenshotCaptureService>(
  (ref) => ScreenshotCaptureService(),
);

/// 悬浮团子的样子；改过以后 invalidate。
final bubbleLookProvider = FutureProvider<BubbleLook?>((ref) => ref.watch(screenshotCaptureServiceProvider).getBubbleLook());
