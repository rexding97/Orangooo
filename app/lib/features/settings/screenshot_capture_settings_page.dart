import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/router/app_router.dart';
import '../../core/services/gallery_service.dart';
import '../../core/services/screenshot_capture_service.dart';
import '../../core/theme/app_colors.dart';
import '../../core/theme/app_tints.dart';
import '../../core/theme/theme_controller.dart';
import '../../core/widgets/candy_widgets.dart';

const List<String> _supportedApps = [
  '微信',
  '支付宝',
  '云闪付',
  '美团',
  '美团外卖',
  '大众点评',
  '饿了么',
  '拼多多',
  '淘宝',
  '天猫',
  '京东',
  '闲鱼',
  '盒马',
  '抖音',
  '快手',
  '小红书',
  '华为钱包',
  '工商银行',
  '招商银行',
  '农业银行',
  '建设银行',
  '中国银行',
  '交通银行',
];

/// 「我的 › 截屏记账」设置页：开启无障碍、总开关、使用说明与支持的 App。
class ScreenshotCaptureSettingsPage extends ConsumerStatefulWidget {
  const ScreenshotCaptureSettingsPage({super.key});

  @override
  ConsumerState<ScreenshotCaptureSettingsPage> createState() =>
      _ScreenshotCaptureSettingsPageState();
}

class _ScreenshotCaptureSettingsPageState
    extends ConsumerState<ScreenshotCaptureSettingsPage>
    with WidgetsBindingObserver {
  bool _loading = true;
  bool _android = true;
  bool _osSupported = true;
  AccessibilityState _a11y = const AccessibilityState();
  bool _captureEnabled = false;
  bool _ocrOnly = false;
  bool _alwaysShow = false;
  late bool _trashOriginals = TrashOriginals.byDefault(ref.read(sharedPreferencesProvider));
  SilentTrash _silentTrash = SilentTrash.none;
  late bool _trashShots = TrashOriginals.shotsByDefault(ref.read(sharedPreferencesProvider));
  int _autoHideSeconds = 15;
  List<Map<String, dynamic>> _triggerRules = const <Map<String, dynamic>>[];
  bool _tileAdded = false;
  ShotWatch _shots = const ShotWatch();
  List<Map<String, dynamic>> _manualPages = const <Map<String, dynamic>>[];
  bool _busy = false;
  Map<String, dynamic> _diag = const <String, dynamic>{};

  bool get _accessibilityOn => _a11y.enabled;

  /// 真正在用：系统里关了无障碍，开关留着也没用，按关着显示。
  bool get _capturing => _osSupported && _accessibilityOn && _captureEnabled;

  /// 都开着，服务却没在运行：后台被系统清掉了，或者刚装完还没连上。这时团子不会弹。
  bool get _stalled => _capturing && !_a11y.connected;

  /// 用户打开过，后来无障碍被系统或用户关掉了；重新开启就恢复。
  bool get _stopped => _osSupported && _captureEnabled && !_accessibilityOn;

  bool get _watchingShots => _capturing && _shots.working;

  static const List<int> _autoHideOptions = <int>[5, 10, 15, 30, 60, 0];

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _refresh();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) _refresh();
  }

  Future<void> _refresh() async {
    final service = ref.read(screenshotCaptureServiceProvider);
    final android = service.isSupported;
    if (!android) {
      if (mounted) {
        setState(() {
          _loading = false;
          _android = false;
        });
      }
      return;
    }
    final results = await Future.wait<Object>([
      service.isScreenshotSupported(),
      _readAccessibility(service),
      service.isCaptureEnabled(),
      service.isAlwaysShow(),
      service.getAutoHideSeconds(),
      service.getCaptureDiagnostics(),
      service.getTriggerRules(),
      service.isCaptureTileAdded(),
      service.getShotWatch(),
      service.getManualPages(),
    ]);
    final ocrOnly = await service.isOcrOnly();
    if (!mounted) return;
    final silentTrash = await ref.read(galleryServiceProvider).getSilentTrash();
    if (!mounted) return;
    setState(() {
      _silentTrash = silentTrash;
      _loading = false;
      _android = true;
      _osSupported = results[0] as bool;
      _a11y = results[1] as AccessibilityState;
      _captureEnabled = results[2] as bool;
      _ocrOnly = ocrOnly;
      _alwaysShow = results[3] as bool;
      _autoHideSeconds = results[4] as int;
      _diag = (results[5] as Map).cast<String, dynamic>();
      _triggerRules = (results[6] as List).cast<Map<String, dynamic>>();
      _tileAdded = results[7] as bool;
      _shots = results[8] as ShotWatch;
      _manualPages = (results[9] as List).cast<Map<String, dynamic>>();
    });
  }

  /// 刚在系统里打开的那一两秒服务还在连：先别说它没在运行，等一下再看一次。
  static Future<AccessibilityState> _readAccessibility(ScreenshotCaptureService service) async {
    final now = await service.getAccessibilityState();
    if (!now.stalled) return now;
    await Future<void>.delayed(const Duration(milliseconds: 1200));
    return service.getAccessibilityState();
  }

  Future<void> _openAccessibilitySettings() async {
    await ref.read(screenshotCaptureServiceProvider).openAccessibilitySettings();
    if (!mounted) return;
    showAppSnack(context, '在无障碍页面的「已下载的应用 / 已安装的服务」里找「$captureServiceName」');
  }

  /// 团子弹了，但被手机藏起来，又还没允许换一种悬浮窗。
  bool get _bubbleHidden => _capturing && _diag['overlayHidden'] == true && _diag['canDrawOverlays'] != true;

  Future<void> _openOverlaySettings() async {
    final ok = await ref.read(screenshotCaptureServiceProvider).openOverlaySettings();
    if (!ok && mounted) showAppSnack(context, '打不开，请到系统设置里搜「显示在其他应用的上层」或「悬浮窗」');
  }

  Widget _bubbleHiddenBlock(AppColors c) => Container(
    key: const ValueKey('screenshot-bubble-hidden'),
    padding: const EdgeInsets.fromLTRB(12, 6, 8, 8),
    decoration: BoxDecoration(color: c.warningTint, borderRadius: BorderRadius.circular(12)),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Icon(Icons.visibility_off_rounded, size: 17, color: c.warningInk),
            const SizedBox(width: 6),
            Expanded(
              child: Text(
                '团子弹了，但被手机藏起来了',
                style: TextStyle(fontSize: 12, fontWeight: FontWeight.w800, color: c.warningInk),
              ),
            ),
            FilledButton(
              key: const ValueKey('screenshot-open-overlay'),
              onPressed: _openOverlaySettings,
              child: const Text('去允许', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w800)),
            ),
          ],
        ),
        const SizedBox(height: 2),
        Text(
          '点「去允许」，在列表里找到「橙团记账」，打开「显示在其他应用的上层」（有的手机叫「悬浮窗」），再回到要记账的页面，团子会换一种方式显示。',
          style: TextStyle(fontSize: 10, fontWeight: FontWeight.w600, color: c.text2, height: 1.5),
        ),
      ],
    ),
  );

  Future<void> _openAppDetails() async {
    await ref.read(screenshotCaptureServiceProvider).openAppDetailsSettings();
    if (!mounted) return;
    showAppSnack(
      context,
      _accessibilityOn
          ? '在这里允许自启动、后台运行不受限制，再回来把无障碍关掉重开一次'
          : '右上角 ⋮ 里点「允许受限制的设置」，再回来开启无障碍',
    );
  }

  Future<void> _toggleCapture(bool value) async {
    if (_busy || (value && !_accessibilityOn)) return;
    setState(() {
      _busy = true;
      _captureEnabled = value;
    });
    final applied = await ref
        .read(screenshotCaptureServiceProvider)
        .setCaptureEnabled(value);
    if (!mounted) return;
    setState(() {
      _busy = false;
      _captureEnabled = applied;
    });
    if (applied != value) {
      showAppSnack(context, '设置失败，请重试');
    }
  }

  Future<void> _toggleOcrOnly(bool value) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _ocrOnly = value;
    });
    final applied = await ref
        .read(screenshotCaptureServiceProvider)
        .setOcrOnly(value);
    if (!mounted) return;
    setState(() {
      _busy = false;
      _ocrOnly = applied;
    });
    if (applied != value) {
      showAppSnack(context, '设置失败，请重试');
    } else {
      showAppSnack(
        context,
        applied
            ? '已切换为仅本地 OCR：不读取页面节点文字'
            : '已切换为页面文字优先，页面文字读不到时仍用本机 OCR 兜底',
      );
      await _refresh();
    }
  }

  Future<void> _toggleAlwaysShow(bool value) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _alwaysShow = value;
    });
    final applied = await ref
        .read(screenshotCaptureServiceProvider)
        .setAlwaysShow(value);
    if (!mounted) return;
    setState(() {
      _busy = false;
      _alwaysShow = applied;
    });
    if (applied != value) {
      showAppSnack(context, '设置失败，请重试');
    } else {
      await _refresh();
    }
  }

  Future<void> _setAutoHide(int? value) async {
    if (value == null || _busy) return;
    setState(() {
      _busy = true;
      _autoHideSeconds = value;
    });
    final applied = await ref
        .read(screenshotCaptureServiceProvider)
        .setAutoHideSeconds(value);
    if (!mounted) return;
    setState(() {
      _busy = false;
      _autoHideSeconds = applied >= 0 ? applied : _autoHideSeconds;
    });
    if (applied < 0) {
      showAppSnack(context, '设置失败，请重试');
      await _refresh();
    }
  }

  Future<void> _toggleShots(bool value) async {
    if (_busy) return;
    setState(() => _busy = true);
    final now = await ref.read(screenshotCaptureServiceProvider).setShotWatch(value);
    if (!mounted) return;
    setState(() {
      _busy = false;
      _shots = now;
    });
    if (value && !now.working) {
      return showAppSnack(
        context,
        now.problem,
        actionLabel: '去打开',
        onAction: ref.read(screenshotCaptureServiceProvider).openAppDetailsSettings,
      );
    }
    if (value && _trashShots) {
      try {
        await TrashOriginals.offerSilent(ref.read(galleryServiceProvider), Navigator.of(context), ref.read(sharedPreferencesProvider));
      } on PlatformException {
        // 打不开系统设置：照旧每次弹窗。
      }
      if (mounted) await _refresh();
    }
  }

  Future<void> _askSilentTrash() async {
    try {
      final now = await ref.read(galleryServiceProvider).askSilentTrash();
      if (mounted) setState(() => _silentTrash = now);
    } on PlatformException {
      if (mounted) showAppSnack(context, '打不开，请到系统设置里给橙团记账「媒体管理」权限');
    }
  }

  Future<void> _autoShowManual(int id) async {
    final service = ref.read(screenshotCaptureServiceProvider);
    final done = await service.autoShowManualPage(id);
    if (!mounted) return;
    showAppSnack(context, done ? '好，下次到这类页面会自动弹出来' : '这一页的文字太少，认不出来');
    await _refresh();
  }

  Future<void> _clearManual() async {
    await ref.read(screenshotCaptureServiceProvider).clearManualPages();
    if (!mounted) return;
    await _refresh();
  }

  Future<void> _addTile() async {
    final result = await ref.read(screenshotCaptureServiceProvider).addCaptureTile();
    if (!mounted) return;
    if (result == CaptureTileResult.manual) {
      showAppSnack(context, captureTileByHand);
    } else {
      setState(() => _tileAdded = result == CaptureTileResult.added);
    }
  }

  Future<void> _removeTriggerRule(int ruleId, {bool mute = false}) async {
    final rules = await ref
        .read(screenshotCaptureServiceProvider)
        .removeTriggerRule(ruleId);
    if (!mounted) return;
    setState(() => _triggerRules = rules);
    showAppSnack(context, mute ? '好，这类页面又会弹了' : '好，这类页面不再自动弹');
    await _refresh();
  }

  String _sampleTime(int millis) {
    if (millis <= 0) return '';
    final t = DateTime.fromMillisecondsSinceEpoch(millis);
    String two(int v) => v.toString().padLeft(2, '0');
    return '${t.month}月${t.day}日 ${two(t.hour)}:${two(t.minute)}';
  }

  List<String> _sampleAnchors(Map<String, dynamic> m) {
    final v = m['anchors'];
    if (v is List) return v.map((e) => e.toString()).toList();
    return const <String>[];
  }

  /// 团子没自己弹出来时怎么办：系统截图、下拉开关；截过的页面，和用户定下弹或不弹的页面。
  Widget _byHandCard(AppColors c) {
    final title = TextStyle(fontSize: 12.5, fontWeight: FontWeight.w800, color: c.text);
    final small = TextStyle(fontSize: 11, fontWeight: FontWeight.w600, color: c.text2, height: 1.5);
    Widget row(String name, String about, Widget action, {String? warning, bool usable = true}) => Container(
      padding: const EdgeInsets.fromLTRB(12, 8, 8, 8),
      decoration: BoxDecoration(color: c.surface2, borderRadius: BorderRadius.circular(12)),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(name, style: title),
                const SizedBox(height: 2),
                Text(about, style: small),
                if (warning != null) Text(warning, style: small.copyWith(color: c.warningInk, fontWeight: FontWeight.w700)),
              ],
            ),
          ),
          const SizedBox(width: 6),
          _dim(usable, action),
        ],
      ),
    );
    return _card(
      c,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(Icons.screenshot_rounded, size: 16, color: c.pInk),
              const SizedBox(width: 6),
              Text('团子没弹时，自己截', style: TextStyle(fontSize: 13, fontWeight: FontWeight.w800, color: c.text)),
            ],
          ),
          const SizedBox(height: 10),
          row(
            '系统截图后问我要不要记',
            '平时怎么截图就怎么截，长截图也行，截完点对勾就记。支付、购物类应用里都问；别的应用先在手机上认字，像账单才问。',
            Switch(
              key: const ValueKey('screenshot-shots-switch'),
              value: _watchingShots,
              onChanged: _busy || !_capturing ? null : _toggleShots,
            ),
            usable: _capturing,
            warning: !_capturing ? _needsCapture : (_shots.on && !_shots.working ? _shots.problem : null),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(4, 4, 4, 0),
            child: Text('要「所有照片」权限，只看新出现的截图。不点对勾，图片不会离开手机。', style: small),
          ),
          const SizedBox(height: 10),
          row(
            '记好后删掉这张截图',
            '确认页上默认勾好，不想删就点掉。${_silentTrash == SilentTrash.on ? '直接移到相册回收站，不再弹窗。' : '移到相册回收站，系统每次会弹窗问。'}',
            Switch(
              key: const ValueKey('trash-shots-switch'),
              value: _watchingShots && _trashShots,
              onChanged: !_watchingShots
                  ? null
                  : (v) {
                      setState(() => _trashShots = v);
                      TrashOriginals.setShotsByDefault(ref.read(sharedPreferencesProvider), v);
                    },
            ),
            usable: _watchingShots,
            warning: _capturing && !_watchingShots ? '要先打开上面的「系统截图后问我」' : null,
          ),
          if (_watchingShots && _trashShots && _silentTrash == SilentTrash.off)
            Align(
              alignment: Alignment.centerRight,
              child: TextButton(
                key: const ValueKey('silent-trash-ask'),
                onPressed: _askSilentTrash,
                child: Text('不再弹窗', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w800, color: c.pInk)),
              ),
            ),
          const SizedBox(height: 10),
          row(
            '下拉开关「截屏记账」',
            '不想给相册权限就用它：下拉点一下，截下当前这一页。',
            TextButton(
              key: const ValueKey('screenshot-add-tile'),
              onPressed: _tileAdded || !_capturing ? null : _addTile,
              child: Text(_tileAdded ? '已添加' : '添加', style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w800)),
            ),
            usable: _tileAdded || _capturing,
            warning: _capturing || _tileAdded ? null : _needsCapture,
          ),
          const SizedBox(height: 14),
          Row(
            children: [
              Expanded(child: Text('自己截过的页面', style: title)),
              if (_manualPages.isNotEmpty)
                TextButton(
                  key: const ValueKey('screenshot-clear-manual'),
                  onPressed: _clearManual,
                  child: Text('清空', style: TextStyle(fontSize: 11, fontWeight: FontWeight.w800, color: c.dangerInk)),
                ),
            ],
          ),
          if (_manualPages.isEmpty)
            Text('还没有。用上面两种方式记过账，这里会记下是哪种页面，可以设成以后自动弹。', style: small)
          else ...[
            if (_manualPages.every((p) => p['listed'] == true)) Text('都设过了，在下面的名单里。', style: small),
            for (final p in _manualPages)
              if (p['listed'] != true) _manualRow(c, p, title, small),
          ],
          ..._ruleList(c, '会自动弹的页面', mute: false),
          ..._ruleList(c, '不弹的页面', mute: true),
          const SizedBox(height: 8),
          Text(
            '从 0.6 或更早的旧版换到这个新版时，旧版里教过的页面规则和截屏开关不会自动带过来；以前靠这些才弹的，重新教一次，或打开上面的「系统截图后问我」。',
            key: const ValueKey('screenshot-rules-migration-note'),
            style: small,
          ),
          const SizedBox(height: 8),
          Text('不想弹的页面：在那类页面上把悬浮球拖到底部两次，会问你以后还弹不弹。', style: small),
        ],
      ),
    );
  }

  Widget _manualRow(AppColors c, Map<String, dynamic> p, TextStyle title, TextStyle small) {
    final id = (p['id'] as num?)?.toInt() ?? 0;
    final count = (p['count'] as num?)?.toInt() ?? 1;
    final name = p['title']?.toString() ?? '';
    final state = p['state'];
    final status = TextStyle(fontSize: 11, fontWeight: FontWeight.w700, color: c.text2);
    return Padding(
      key: ValueKey('manual-page-$id'),
      padding: const EdgeInsets.only(top: 6),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text([captureRuleApp(p), if (name.isNotEmpty) name].join(' · '), style: title.copyWith(fontSize: 12)),
                Text(
                  '${_sampleTime((p['at'] as num?)?.toInt() ?? 0)} · ${p['how'] == 'tile' ? '下拉截的' : '系统截图'}${count > 1 ? ' · $count 次' : ''}',
                  style: small,
                ),
              ],
            ),
          ),
          switch (state) {
            'auto' => Text('会自动弹', style: status.copyWith(color: c.successInk)),
            'thin' => Text('文字太少，认不出', style: status),
            _ => TextButton(
              key: ValueKey('manual-auto-$id'),
              onPressed: () => _autoShowManual(id),
              child: const Text('以后自动弹', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w800)),
            ),
          },
        ],
      ),
    );
  }

  List<Widget> _ruleList(AppColors c, String title, {required bool mute}) {
    final rules = [for (final r in _triggerRules) if ((r['mute'] == true) == mute) r];
    if (rules.isEmpty) return const [];
    return [
      const SizedBox(height: 10),
      Text(
        '$title（${rules.length}）',
        style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w800, color: c.text),
      ),
      const SizedBox(height: 4),
      for (final rule in rules) _buildRuleRow(c, rule),
    ];
  }

  Widget _buildRuleRow(AppColors c, Map<String, dynamic> rule) {
    final id = (rule['id'] as num?)?.toInt() ?? 0;
    final mute = rule['mute'] == true;
    final title = rule['title']?.toString() ?? '页面';
    final at = (rule['at'] as num?)?.toInt() ?? 0;
    final anchors = _sampleAnchors(rule);
    return Container(
      key: ValueKey('screenshot-rule-$id'),
      margin: const EdgeInsets.only(bottom: 6),
      padding: const EdgeInsets.fromLTRB(9, 7, 4, 7),
      decoration: BoxDecoration(
        color: c.pTint,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: c.pLine.withValues(alpha: 0.5)),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Flexible(
                      child: Text(
                        title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 11.5,
                          fontWeight: FontWeight.w800,
                          color: c.text,
                        ),
                      ),
                    ),
                    const SizedBox(width: 5),
                    Text(
                      '${captureRuleApp(rule)} · ${_sampleTime(at)}',
                      style: TextStyle(
                        fontSize: 9,
                        fontWeight: FontWeight.w600,
                        color: c.text2,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 4),
                Wrap(
                  spacing: 4,
                  runSpacing: 4,
                  children: [
                    if (anchors.isEmpty)
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 6,
                          vertical: 2,
                        ),
                        decoration: BoxDecoration(
                          color: c.surface,
                          borderRadius: BorderRadius.circular(999),
                        ),
                        child: Text(
                          '按页面类匹配',
                          style: TextStyle(
                            fontSize: 9,
                            fontWeight: FontWeight.w700,
                            color: c.pInk,
                          ),
                        ),
                      )
                    else
                      for (final a in anchors.take(8))
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 6,
                            vertical: 2,
                          ),
                          decoration: BoxDecoration(
                            color: c.surface,
                            borderRadius: BorderRadius.circular(999),
                          ),
                          child: Text(
                            a,
                            style: TextStyle(
                              fontSize: 9,
                              fontWeight: FontWeight.w700,
                              color: c.pInk,
                            ),
                          ),
                        ),
                  ],
                ),
              ],
            ),
          ),
          IconButton(
            key: ValueKey('screenshot-rule-delete-$id'),
            tooltip: mute ? '改回来，照常弹' : '不再自动弹',
            onPressed: () => _removeTriggerRule(id, mute: mute),
            iconSize: 16,
            visualDensity: VisualDensity.compact,
            icon: Icon(mute ? Icons.undo_rounded : Icons.delete_outline_rounded, color: mute ? c.pInk : c.dangerInk),
          ),
        ],
      ),
    );
  }

  String _clock(int millis) {
    if (millis <= 0) return '';
    final t = DateTime.fromMillisecondsSinceEpoch(millis);
    String two(int v) => v.toString().padLeft(2, '0');
    return '${two(t.hour)}:${two(t.minute)}:${two(t.second)}';
  }

  void _back() {
    if (context.canPop()) {
      context.pop();
    } else {
      context.go(AppRoutes.settings);
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Scaffold(
      backgroundColor: c.bg,
      body: SafeArea(
        bottom: false,
        child: Column(
          children: [
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 14),
              child: SizedBox(
                height: 46,
                child: Row(
                  children: [
                    CandyIconButton(
                      icon: Icons.chevron_left_rounded,
                      tooltip: '返回',
                      onTap: _back,
                    ),
                    Expanded(
                      child: Center(
                        child: Text(
                          '截屏记账',
                          style: TextStyle(
                            fontSize: 17,
                            fontWeight: FontWeight.w800,
                            color: c.text,
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(width: 36),
                  ],
                ),
              ),
            ),
            Expanded(
              child: _loading
                  ? Center(
                      child: SizedBox(
                        width: 22,
                        height: 22,
                        child: CircularProgressIndicator(
                          strokeWidth: 2.4,
                          color: c.primary,
                        ),
                      ),
                    )
                  : ListView(
                      padding: const EdgeInsets.fromLTRB(16, 4, 16, 24),
                      children: _android
                          ? _androidChildren(context, c)
                          : _unsupportedChildren(context, c),
                    ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _card(AppColors c, {required Widget child, EdgeInsets? padding}) {
    return Container(
      padding: padding ?? const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: c.surface,
        borderRadius: BorderRadius.circular(18),
        border: Border.all(color: c.border),
        boxShadow: c.shadow1,
      ),
      child: child,
    );
  }

  List<Widget> _unsupportedChildren(BuildContext context, AppColors c) {
    return [
      _card(
        c,
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Icon(Icons.phone_android_rounded, size: 20, color: c.text2),
            const SizedBox(width: 10),
            Expanded(
              child: Text(
                '截屏记账目前只支持 Android 手机（需要 Android 11 及以上）。\n'
                'iPhone 可以继续用「图记」选图识别。',
                style: TextStyle(
                  fontSize: 12,
                  height: 1.55,
                  fontWeight: FontWeight.w600,
                  color: c.text2,
                ),
              ),
            ),
          ],
        ),
      ),
    ];
  }

  Future<void> _copyLog() async {
    final text = await ref.read(screenshotCaptureServiceProvider).getCaptureLog();
    if (text.isEmpty) {
      if (mounted) showAppSnack(context, '没读到记录，请重试');
      return;
    }
    await Clipboard.setData(ClipboardData(text: text));
    if (mounted) showAppSnack(context, '运行记录已复制');
  }

  Future<void> _shareLog() async {
    final ok = await ref.read(screenshotCaptureServiceProvider).shareCaptureLog();
    if (!ok && mounted) showAppSnack(context, '打不开分享，可以点「复制」');
  }

  Future<void> _clearLog() async {
    await ref.read(screenshotCaptureServiceProvider).clearCaptureLog();
    if (mounted) showAppSnack(context, '运行记录已清空');
  }

  Widget _diagnosticsCard(AppColors c) {
    final connected = _diag['serviceConnected'] == true;
    final eventCount = (_diag['eventCount'] as num?)?.toInt() ?? 0;
    final lastPkg = _diag['lastPackage']?.toString() ?? '';
    final lastType = _diag['lastEventType']?.toString() ?? '';
    final lastAt = (_diag['lastEventAt'] as num?)?.toInt() ?? 0;
    final textLength = (_diag['textLength'] as num?)?.toInt() ?? 0;
    final keyword = _diag['matchedKeyword']?.toString() ?? '';
    final shown = _diag['shown'] == true;
    final overlay = _diag['overlayShowing'] == true;
    final error = _diag['lastError']?.toString() ?? '';
    final shownAt = (_diag['shownAt'] as num?)?.toInt() ?? 0;
    final shownCount = (_diag['shownCount'] as num?)?.toInt() ?? 0;
    final skipped = _diag['skipped']?.toString() ?? '';
    // 看这一页时团子本来就会收起来，只写「未显示」会让人以为从没弹过。
    final overlayText = [
      if (overlay)
        '当前显示中'
      else if (shownCount > 0)
        '上次弹出 ${_clock(shownAt)}（共 $shownCount 次）'
      else
        '还没弹出过',
      if (_diag['overlayHidden'] == true)
        _diag['canDrawOverlays'] == true ? '无障碍悬浮窗被手机藏了，已换一种显示' : '弹了但被手机藏了',
      if (skipped.isNotEmpty) '最近没弹：$skipped',
    ].join(' · ');
    final ocrCount = (_diag['ocrCount'] as num?)?.toInt() ?? 0;
    final ocrShot = (_diag['ocrLastShotMs'] as num?)?.toInt() ?? 0;
    final ocrPrep = (_diag['ocrLastPrepMs'] as num?)?.toInt() ?? 0;
    final ocrRecognize = (_diag['ocrLastRecognizeMs'] as num?)?.toInt() ?? 0;
    final ocrTotal = (_diag['ocrLastTotalMs'] as num?)?.toInt() ?? 0;
    final ocrTextLength = (_diag['ocrLastTextLength'] as num?)?.toInt() ?? 0;
    final ocrKeyword = _diag['ocrLastMatched']?.toString() ?? '';
    final ocrMoney = _diag['ocrLastHasMoney'] == true;
    final ocrError = _diag['ocrLastError']?.toString() ?? '';

    final eventText = eventCount == 0
        ? '还没收到支持应用的页面事件'
        : '${_clock(lastAt)} · ${captureAppName(lastPkg)} · $lastType（累计 $eventCount 次）';
    final detectText = _alwaysShow
        ? '始终显示模式（不读取页面文字）'
        : '文字 $textLength 字 · 认出「${keyword.isEmpty ? '无' : keyword}」· ${shown ? '已命中' : '未命中'}';
    final ocrText = ocrCount == 0
        ? '未触发（页面文字足够时不走 OCR）'
        : '最近：截图 ${ocrShot}ms · 缩放 ${ocrPrep}ms · 识别 ${ocrRecognize}ms · 总 ${ocrTotal}ms · $ocrTextLength 字'
            '${ocrKeyword.isEmpty ? ' · 不像账单' : ' · 认出「$ocrKeyword」'}${ocrMoney ? ' · 含金额' : ''}'
            '${ocrError.isEmpty ? '' : ' · $ocrError'}';

    return _card(
      c,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(Icons.troubleshoot_rounded, size: 16, color: c.pInk),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  '识别状态',
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w800,
                    color: c.text,
                  ),
                ),
              ),
              TextButton(
                key: const ValueKey('screenshot-refresh-diagnostics'),
                onPressed: _refresh,
                style: TextButton.styleFrom(
                  minimumSize: const Size(0, 32),
                  padding: const EdgeInsets.symmetric(horizontal: 8),
                ),
                child: const Text(
                  '刷新',
                  style: TextStyle(fontSize: 11, fontWeight: FontWeight.w800),
                ),
              ),
            ],
          ),
          const SizedBox(height: 4),
          _DiagRow(c: c, label: '无障碍服务', value: connected ? '已连接' : '未连接'),
          _DiagRow(c: c, label: '最近事件', value: eventText),
          if (eventCount > 0)
            _DiagRow(c: c, label: '页面检测', value: detectText),
          _DiagRow(c: c, label: '页面识别方式', value: _ocrOnly ? '仅本地 OCR（不读页面节点）' : '文字优先 + OCR 兜底（默认）'),
          _DiagRow(c: c, label: '本机 OCR', value: ocrText),
          _DiagRow(c: c, label: '悬浮按钮', value: overlayText),
          _DiagRow(
            c: c,
            label: '自动隐藏',
            value: _autoHideSeconds == 0 ? '不自动隐藏' : '无操作 $_autoHideSeconds 秒收起',
          ),
          if (error.isNotEmpty) ...[
            const SizedBox(height: 4),
            Container(
              width: double.infinity,
              padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 7),
              decoration: BoxDecoration(
                color: c.dangerTint,
                borderRadius: BorderRadius.circular(10),
              ),
              child: Text(
                '错误：$error',
                style: TextStyle(
                  fontSize: 10.5,
                  fontWeight: FontWeight.w700,
                  color: c.dangerInk,
                  height: 1.45,
                ),
              ),
            ),
          ],
          if (_accessibilityOn && eventCount == 0) ...[
            const SizedBox(height: 6),
            Text(
              '还没收到事件：确认无障碍开关是打开的；部分手机需要在最近任务里锁定橙团记账、允许自启动；'
              '再切到支付宝 / 微信打开账单页面看一次（操作后点「刷新」）。',
              style: TextStyle(
                fontSize: 10.5,
                fontWeight: FontWeight.w600,
                color: c.warningInk,
                height: 1.5,
              ),
            ),
          ],
          if (!connected && _accessibilityOn) ...[
            const SizedBox(height: 6),
            Text(
              '系统显示无障碍已开但服务未连接：去系统设置把「$captureServiceName」关掉再重新打开一次，或重启手机；'
              '还不行就允许橙团记账自启动、关闭电池优化。',
              style: TextStyle(
                fontSize: 10.5,
                fontWeight: FontWeight.w600,
                color: c.warningInk,
                height: 1.5,
              ),
            ),
          ],
          const SizedBox(height: 6),
          Text(
            '团子不弹时：先去要记账的页面停几秒，再回来点「发送运行记录」。'
            '里面有手机型号、相关设置、应用包名、窗口、时间和原因，没有屏幕上的文字；只存在本机，你发送才会出去。',
            style: TextStyle(
              fontSize: 9.5,
              fontWeight: FontWeight.w600,
              color: c.text2,
              height: 1.45,
            ),
          ),
          Wrap(
            spacing: 4,
            children: [
              for (final (key, label, onTap) in [
                ('share', '发送运行记录', _shareLog),
                ('copy', '复制', _copyLog),
                ('clear', '清空', _clearLog),
              ])
                TextButton(
                  key: ValueKey('screenshot-log-$key'),
                  onPressed: onTap,
                  style: TextButton.styleFrom(
                    minimumSize: const Size(0, 36),
                    padding: const EdgeInsets.symmetric(horizontal: 8),
                  ),
                  child: Text(label, style: const TextStyle(fontSize: 11, fontWeight: FontWeight.w800)),
                ),
            ],
          ),
        ],
      ),
    );
  }

  static const _needsCapture = '要先启用截屏记账';

  /// 现在点不了的整行变淡，一眼看得出和「关着」不一样。
  static Widget _dim(bool usable, Widget child) => usable ? child : Opacity(opacity: 0.5, child: child);

  /// 没开、或者开着却没在运行时该怎么办，照这台手机现在的情况说。
  String get _accessibilityHelp {
    final vivo = _a11y.maker.contains('vivo') || _a11y.maker.contains('iqoo');
    if (_accessibilityOn) {
      return '系统里无障碍还开着，服务却没在运行：多半是橙团被清理后台或强行停止了'
          '${vivo ? '（i 管家的清理、最近任务的一键清理都会强行停止橙团）' : '（安卓在应用被强行停止后会把它的无障碍关掉）'}。\n'
          '到系统设置里把「$captureServiceName」关掉，再打开一次；老是这样就允许自启动、后台运行不受限制，并在最近任务里把橙团锁住。';
    }
    if (_a11y.restricted == true) {
      return [
        if (_a11y.otherEdition)
          '系统里开着的是旧版橙团的无障碍，新版要另外开：到列表里打开「$captureServiceName」；不带「新版」两个字的那个是旧版的，可以关掉。'
        else
          '在「已下载的应用 / 已安装的服务」里打开「$captureServiceName」。',
        vivo
            ? '这台手机把橙团当成受限应用：先点下面的「打开应用信息」，在右上角 ⋮ 里选「解除限制」（也可能叫「允许受限制的设置」），再回来开启。'
            : '这台手机把橙团当成「受限制」的应用，直接开会被系统拦下：先点下面的「打开应用信息」，在右上角 ⋮ 里选「允许受限制的设置」（有的手机叫「解除限制」），再回来开启。',
        '⋮ 里没有这一项时，先去无障碍里点一次橙团，被拦下以后就有了。',
      ].join('\n');
    }
    return [
      if (_a11y.otherEdition)
        '系统里开着的是旧版橙团的无障碍，新版要另外开：到列表里打开「$captureServiceName」；不带「新版」两个字的那个是旧版的，可以关掉。'
      else
        '在「已下载的应用 / 已安装的服务」里打开「$captureServiceName」。',
      if (vivo) ...[
        '开的时候系统可能弹出风险提示：要选「解除限制」并验证锁屏密码，选「保持限制」就开不了。',
        '打开以后过一会儿又自己关上，先看是哪种：马上弹回、或一退到后台就关，有 vivo 真机记录是系统后台清理把非商店安装的应用清出了名单，'
            '可以试试允许自启动、允许后台高耗电，并在最近任务里把橙团锁住，还是留不住就用下面的办法记。',
        '如果是隔一阵、或清理后台之后才关：i 管家的「清理 / 优化」和最近任务「一键清理」会把橙团强行停止，安卓随后会把它的无障碍关掉。'
            '别用清理功能清掉橙团、锁好后台，再回来重开一次。',
      ] else
        '打不开或列表里没有：到应用信息页，点右上角 ⋮ →「允许受限制的设置」（有的手机叫「解除限制」），再回来开启。',
    ].join('\n');
  }

  /// 无障碍开不了、留不住的手机上也有路可走：分享和图记都不经过无障碍。
  static const _withoutAccessibility = '不靠无障碍也能记：照平时那样截图，在截图预览或相册里点「分享」，选「橙团记账」，'
      '核对完会回到刚才的应用；或者在橙团里点底栏中间的团子「图记」选图。';

  /// 无障碍开没开、在不在运行；没弄好时在这里就能去弄。
  Widget _accessibilityBlock(AppColors c) {
    final on = _accessibilityOn;
    final running = on && _a11y.connected;
    final small = TextStyle(fontSize: 10, fontWeight: FontWeight.w600, color: c.text2, height: 1.5);
    return Container(
      key: const ValueKey('screenshot-accessibility'),
      padding: const EdgeInsets.fromLTRB(12, 6, 8, 8),
      decoration: BoxDecoration(color: running ? c.surface2 : c.warningTint, borderRadius: BorderRadius.circular(12)),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(
                running ? Icons.check_circle_rounded : Icons.error_outline_rounded,
                size: 17,
                color: running ? c.successInk : c.warningInk,
              ),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  running ? '无障碍已开启' : on ? '无障碍开着，但没在运行' : '无障碍没开启',
                  style: TextStyle(fontSize: 12, fontWeight: FontWeight.w800, color: running ? c.text : c.warningInk),
                ),
              ),
              if (running)
                TextButton(
                  key: const ValueKey('screenshot-open-accessibility'),
                  onPressed: _openAccessibilitySettings,
                  child: Text('去系统设置', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w800, color: c.pInk)),
                )
              else
                FilledButton(
                  key: const ValueKey('screenshot-open-accessibility'),
                  onPressed: _openAccessibilitySettings,
                  child: Text(on ? '去重开' : '去开启', style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w800)),
                ),
            ],
          ),
          if (running && _a11y.otherEdition) ...[
            const SizedBox(height: 2),
            Text(
              '旧版橙团的无障碍也还开着（名单里不带「新版」两个字的那个）。旧版的团子记不进这里，到系统设置里把它关掉，免得点到的是它。',
              key: const ValueKey('screenshot-other-edition'),
              style: small,
            ),
          ],
          if (!running) ...[
            const SizedBox(height: 2),
            Text(_accessibilityHelp, key: const ValueKey('screenshot-accessibility-help'), style: small),
            const SizedBox(height: 4),
            Text(_withoutAccessibility, key: const ValueKey('screenshot-without-accessibility'), style: small),
            Wrap(
              spacing: 4,
              children: [
                TextButton(
                  key: const ValueKey('screenshot-open-app-details'),
                  onPressed: _openAppDetails,
                  child: Text('打开应用信息', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w800, color: c.pInk)),
                ),
                if (_stopped)
                  TextButton(
                    key: const ValueKey('screenshot-capture-give-up'),
                    onPressed: _busy ? null : () => _toggleCapture(false),
                    child: Text('不用截屏记账了', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w800, color: c.text2)),
                  ),
              ],
            ),
          ],
        ],
      ),
    );
  }

  List<Widget> _androidChildren(BuildContext context, AppColors c) {
    return [
      // 状态与开关
      _card(
        c,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Container(
                  width: 38,
                  height: 38,
                  decoration: BoxDecoration(
                    color: c.pTint,
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: Icon(
                    Icons.screenshot_monitor_rounded,
                    size: 20,
                    color: c.pInk,
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        !_osSupported
                            ? '这台手机用不了截屏记账'
                            : _stalled
                            ? '截屏记账没在运行'
                            : _bubbleHidden
                            ? '团子被手机藏起来了'
                            : _capturing
                            ? '截屏记账已就绪'
                            : _stopped
                            ? '截屏记账停了'
                            : '还差一步就能用了',
                        style: TextStyle(
                          fontSize: 14,
                          fontWeight: FontWeight.w800,
                          color: c.text,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        !_osSupported
                            ? '系统低于 Android 11，无法悬浮截屏'
                            : _stalled
                            ? '无障碍开着，服务却没连上，照下面的办法重新连一次'
                            : _bubbleHidden
                            ? '再允许一个权限就能看见'
                            : _capturing
                            ? '到支持的应用里打开账单页就会出现悬浮球'
                            : _stopped
                            ? '无障碍被关掉了，重新开启后自动恢复'
                            : _accessibilityOn
                            ? '打开下面的「启用截屏记账」就行'
                            : '先开启无障碍，才能启用截屏记账',
                        style: TextStyle(fontSize: 10, fontWeight: FontWeight.w600, color: c.text2),
                      ),
                    ],
                  ),
                ),
              ],
            ),
            if (!_osSupported) ...[
              const SizedBox(height: 10),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                decoration: BoxDecoration(
                  color: c.warningTint,
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Icon(Icons.info_outline_rounded, size: 15, color: c.warningInk),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        '无障碍悬浮截屏需要 Android 11 及以上版本。',
                        style: TextStyle(
                          fontSize: 10.5,
                          fontWeight: FontWeight.w700,
                          color: c.warningInk,
                          height: 1.4,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ],
            if (_osSupported) ...[const SizedBox(height: 12), _accessibilityBlock(c)],
            if (_bubbleHidden) ...[const SizedBox(height: 8), _bubbleHiddenBlock(c)],
            const SizedBox(height: 8),
            _dim(
              _osSupported && _accessibilityOn,
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
                decoration: BoxDecoration(
                  color: c.surface2,
                  borderRadius: BorderRadius.circular(12),
                ),
                child: Row(
                  children: [
                    Expanded(
                      child: Text(
                        '启用截屏记账',
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w800,
                          color: c.text,
                        ),
                      ),
                    ),
                    Switch(
                      key: const ValueKey('screenshot-capture-switch'),
                      value: _capturing,
                      onChanged: _busy || !_osSupported || !_accessibilityOn ? null : _toggleCapture,
                    ),
                  ],
                ),
              ),
            ),
            const SizedBox(height: 8),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
              decoration: BoxDecoration(
                color: c.surface2,
                borderRadius: BorderRadius.circular(12),
              ),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      '仅用本地 OCR 识别页面（不读页面节点）',
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w800,
                        color: c.text,
                      ),
                    ),
                  ),
                  Switch(
                    key: const ValueKey('screenshot-ocr-only-switch'),
                    value: _ocrOnly,
                    onChanged: _busy ? null : _toggleOcrOnly,
                  ),
                ],
              ),
            ),
            Padding(
              padding: const EdgeInsets.only(left: 4, top: 4),
              child: Text(
                _ocrOnly
                    ? '不读取其他应用的页面节点文字，只接收窗口变化事件，用本机无障碍截屏 + 本机文字识别判断是否账单页面。更保护隐私，审核风险更低。'
                    : '默认：文字优先，读取支持应用的页面文字来加快触发；页面文字读不到时自动用本机 OCR 兜底。',
                style: TextStyle(
                  fontSize: 10,
                  fontWeight: FontWeight.w600,
                  color: c.text2,
                  height: 1.5,
                ),
              ),
            ),
            const SizedBox(height: 8),
            _dim(
              _capturing,
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
                decoration: BoxDecoration(
                  color: c.surface2,
                  borderRadius: BorderRadius.circular(12),
                ),
                child: Row(
                  children: [
                    Expanded(
                      child: Text(
                        '在支持的应用里始终显示悬浮按钮',
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w800,
                          color: c.text,
                        ),
                      ),
                    ),
                    Switch(
                      key: const ValueKey('screenshot-always-show-switch'),
                      value: _alwaysShow,
                      onChanged: _busy || !_capturing ? null : _toggleAlwaysShow,
                    ),
                  ],
                ),
              ),
            ),
            Padding(
              padding: const EdgeInsets.only(left: 4, top: 4),
              child: Text(
                _alwaysShow
                    ? '进入微信、支付宝等支持的应用就会显示「图记」团子悬浮球，不依赖识别页面文字。'
                    : '只在识别到「支付成功 / 账单详情 / 订单详情 / 转账详情」等账单页面时出现；'
                          '同一个应用里换页面不会立刻消失，到自动隐藏时间才收起；离开这个应用就收起。',
                style: TextStyle(
                  fontSize: 10,
                  fontWeight: FontWeight.w600,
                  color: c.text2,
                  height: 1.5,
                ),
              ),
            ),
            const SizedBox(height: 8),
            _dim(
              _capturing,
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
                decoration: BoxDecoration(
                  color: c.surface2,
                  borderRadius: BorderRadius.circular(12),
                ),
                child: Row(
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            '无操作自动隐藏',
                            style: TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.w800,
                              color: c.text,
                            ),
                          ),
                          Text(
                            '悬浮球出现后无操作自动收起；开始截屏后不自动消失',
                            style: TextStyle(
                              fontSize: 9.5,
                              fontWeight: FontWeight.w600,
                              color: c.text2,
                            ),
                          ),
                        ],
                      ),
                    ),
                    DropdownButton<int>(
                      key: const ValueKey('screenshot-auto-hide-dropdown'),
                      value: _autoHideOptions.contains(_autoHideSeconds)
                          ? _autoHideSeconds
                          : 15,
                      underline: const SizedBox.shrink(),
                      borderRadius: BorderRadius.circular(12),
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w800,
                        color: c.text,
                      ),
                      items: [
                        for (final s in _autoHideOptions)
                          DropdownMenuItem<int>(
                            value: s,
                            child: Text(s == 0 ? '不自动隐藏' : '$s 秒'),
                          ),
                      ],
                      onChanged: _busy || !_capturing ? null : _setAutoHide,
                    ),
                  ],
                ),
              ),
            ),
            const SizedBox(height: 6),
            Padding(
              padding: const EdgeInsets.only(left: 4),
              child: Text(
                '按住悬浮球可以拖动位置；拖到屏幕底部松手就收起，记过、收起过的那一笔不会马上再弹。'
                '调整后的位置会自动记住，下次出现还在你放的地方。',
                style: TextStyle(
                  fontSize: 10,
                  fontWeight: FontWeight.w600,
                  color: c.text2,
                  height: 1.5,
                ),
              ),
            ),
          ],
        ),
      ),
      const SizedBox(height: 14),

      _byHandCard(c),
      const SizedBox(height: 14),

      if (_osSupported) ...[
        _card(
          c,
          padding: const EdgeInsets.fromLTRB(14, 6, 8, 6),
          child: Material(
            type: MaterialType.transparency,
            child: SwitchListTile(
              key: const ValueKey('trash-originals-switch'),
              contentPadding: EdgeInsets.zero,
              title: Text(
                '存好后把相册原图移到回收站',
                style: TextStyle(fontSize: 12, fontWeight: FontWeight.w800, color: c.text),
              ),
              subtitle: Text(
                '从相册选的、从别处分享进来的图，确认页上默认勾好；系统每次还会再问一次。',
                style: TextStyle(fontSize: 10, fontWeight: FontWeight.w600, color: c.text2, height: 1.5),
              ),
              value: _trashOriginals,
              onChanged: (v) {
                setState(() => _trashOriginals = v);
                TrashOriginals.setByDefault(ref.read(sharedPreferencesProvider), v);
              },
            ),
          ),
        ),
        const SizedBox(height: 14),
      ],

      // 识别状态（诊断）
      _diagnosticsCard(c),
      const SizedBox(height: 14),

      // 使用步骤
      _card(
        c,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              '怎么用',
              style: TextStyle(
                fontSize: 13,
                fontWeight: FontWeight.w800,
                color: c.text,
              ),
            ),
            const SizedBox(height: 10),
            _StepRow(c: c, index: 1, text: '在支持的 App 里完成支付，或打开账单详情 / 订单详情页'),
            _StepRow(c: c, index: 2, text: '页面出现「图记」团子悬浮球时，点一下截下当前页；没出现就下拉点「截屏记账」'),
            _StepRow(
              c: c,
              index: 3,
              text: '可以点「继续截」多截几张（比如支付成功页 + 订单详情页，或几笔不同的账单）',
            ),
            _StepRow(
              c: c,
              index: 4,
              text: '点对勾，人不用离开，团子在后台识别；认好了弹出一张小卡片，核对没错点「记下」就入账，想改就点开，先不管就点叉',
            ),
          ],
        ),
      ),
      const SizedBox(height: 14),

      // 支持的 App
      _card(
        c,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              '支持的应用',
              style: TextStyle(
                fontSize: 13,
                fontWeight: FontWeight.w800,
                color: c.text,
              ),
            ),
            const SizedBox(height: 4),
            Text(
              '只在下面这些应用，和你教过要自动弹出的应用里判断页面，其他应用不读取。',
              style: TextStyle(
                fontSize: 10,
                fontWeight: FontWeight.w600,
                color: c.text2,
                height: 1.45,
              ),
            ),
            const SizedBox(height: 10),
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                for (final app in _supportedApps)
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 9,
                      vertical: 5,
                    ),
                    decoration: BoxDecoration(
                      color: c.surface2,
                      borderRadius: BorderRadius.circular(999),
                      border: Border.all(color: c.border),
                    ),
                    child: Text(
                      app,
                      style: TextStyle(
                        fontSize: 10.5,
                        fontWeight: FontWeight.w700,
                        color: c.text,
                      ),
                    ),
                  ),
              ],
            ),
          ],
        ),
      ),
      const SizedBox(height: 14),

      // 隐私说明
      _card(
        c,
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Icon(Icons.privacy_tip_outlined, size: 17, color: c.text2),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                '是不是账单页面，只在本机判断，屏幕文字不会上传；页面读不到文字时用本机离线认字兜底，不联网。\n'
                '你教过弹或不弹的页面、拖走过悬浮球的页面，会在本机记下页面上的短文字（不含数字），用来认出同一类页面。\n'
                '只有你点对勾后，截图才会像「图记」一样去识别；认好的内容点了「记下」或在 App 里确认才入账。图片保留在缓存里，24 小时后自动清理。\n'
                '支付密码页等系统禁止截屏的页面会提示截不了，请换到账单页面再截。',
                style: TextStyle(
                  fontSize: 10.5,
                  height: 1.6,
                  fontWeight: FontWeight.w600,
                  color: c.text2,
                ),
              ),
            ),
          ],
        ),
      ),
    ];
  }
}

class _DiagRow extends StatelessWidget {
  const _DiagRow({required this.c, required this.label, required this.value});

  final AppColors c;
  final String label;
  final String value;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 3),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 62,
            child: Text(
              label,
              style: TextStyle(
                fontSize: 10.5,
                fontWeight: FontWeight.w700,
                color: c.text2,
              ),
            ),
          ),
          Expanded(
            child: Text(
              value,
              style: TextStyle(
                fontSize: 10.5,
                fontWeight: FontWeight.w700,
                color: c.text,
                height: 1.4,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _StepRow extends StatelessWidget {
  const _StepRow({required this.c, required this.index, required this.text});

  final AppColors c;
  final int index;
  final String text;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Container(
            width: 18,
            height: 18,
            alignment: Alignment.center,
            decoration: BoxDecoration(color: c.pTint, shape: BoxShape.circle),
            child: Text(
              '$index',
              style: TextStyle(
                fontSize: 10,
                fontWeight: FontWeight.w800,
                color: c.pInk,
              ),
            ),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              text,
              style: TextStyle(
                fontSize: 11,
                height: 1.5,
                fontWeight: FontWeight.w600,
                color: c.text,
              ),
            ),
          ),
        ],
      ),
    );
  }
}
