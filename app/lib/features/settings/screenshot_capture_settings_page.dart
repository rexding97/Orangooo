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
  bool _accessibilityOn = false;
  bool _captureEnabled = false;
  bool _ocrOnly = false;
  bool _alwaysShow = false;
  late bool _trashOriginals = TrashOriginals.byDefault(ref.read(sharedPreferencesProvider));
  SilentTrash _silentTrash = SilentTrash.none;
  late bool _trashShots = TrashOriginals.shotsByDefault(ref.read(sharedPreferencesProvider));
  int _autoHideSeconds = 15;
  bool _samplingEnabled = false;
  bool _samplingBusy = false;
  List<Map<String, dynamic>> _pageSamples = const <Map<String, dynamic>>[];
  List<Map<String, dynamic>> _triggerRules = const <Map<String, dynamic>>[];
  bool _tileAdded = false;
  ShotWatch _shots = const ShotWatch();
  List<Map<String, dynamic>> _manualPages = const <Map<String, dynamic>>[];
  bool _busy = false;
  Map<String, dynamic> _diag = const <String, dynamic>{};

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
      service.isAccessibilityEnabled(),
      service.isCaptureEnabled(),
      service.isAlwaysShow(),
      service.getAutoHideSeconds(),
      service.getCaptureDiagnostics(),
      service.isSamplingEnabled(),
      service.getPageSamples(),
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
      _accessibilityOn = results[1] as bool;
      _captureEnabled = results[2] as bool;
      _ocrOnly = ocrOnly;
      _alwaysShow = results[3] as bool;
      _autoHideSeconds = results[4] as int;
      _diag = (results[5] as Map).cast<String, dynamic>();
      _samplingEnabled = results[6] as bool;
      _pageSamples = (results[7] as List).cast<Map<String, dynamic>>();
      _triggerRules = (results[8] as List).cast<Map<String, dynamic>>();
      _tileAdded = results[9] as bool;
      _shots = results[10] as ShotWatch;
      _manualPages = (results[11] as List).cast<Map<String, dynamic>>();
    });
  }

  Future<void> _openAccessibilitySettings() async {
    await ref.read(screenshotCaptureServiceProvider).openAccessibilitySettings();
    if (!mounted) return;
    showAppSnack(context, '在无障碍页面的「已下载的应用 / 已安装的服务」里找「橙团记账 · 截屏记账」');
  }

  Future<void> _openAppDetails() async {
    await ref.read(screenshotCaptureServiceProvider).openAppDetailsSettings();
    if (!mounted) return;
    showAppSnack(context, '右上角 ⋮ 里点「允许受限制的设置」，再回来开启无障碍');
  }

  Future<void> _toggleCapture(bool value) async {
    if (_busy) return;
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

  Future<void> _toggleSampling(bool value) async {
    if (_samplingBusy) return;
    setState(() {
      _samplingBusy = true;
      _samplingEnabled = value;
    });
    final applied = await ref
        .read(screenshotCaptureServiceProvider)
        .setSamplingEnabled(value);
    if (!mounted) return;
    setState(() {
      _samplingBusy = false;
      _samplingEnabled = applied;
    });
    if (applied != value) {
      showAppSnack(context, '设置失败，请重试');
      return;
    }
    showAppSnack(
      context,
      value
          ? '采样已开启：去要触发的页面各停留一下，然后回来点「刷新」'
          : '采样已关闭，记录保留在这里，可随时清空',
    );
    await _refresh();
  }

  Future<void> _clearPageSamples() async {
    await ref.read(screenshotCaptureServiceProvider).clearPageSamples();
    if (!mounted) return;
    showAppSnack(context, '已清空采样记录');
    await _refresh();
  }

  Future<void> _addTriggerRuleFromSample(int sampleId) async {
    final rules = await ref
        .read(screenshotCaptureServiceProvider)
        .addTriggerRuleFromSample(sampleId);
    if (!mounted) return;
    setState(() => _triggerRules = rules);
    showAppSnack(context, '已设为触发页，以后到这个页面会自动弹出悬浮球');
    await _refresh();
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
    if (value && !now.working) return showAppSnack(context, now.problem);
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
    showAppSnack(context, mute ? '好，这类页面又会弹了' : '已删除这个触发页');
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

  /// 团子没自己弹出来时怎么办：系统截图、下拉开关，和截过的页面。
  Widget _byHandCard(AppColors c) {
    final title = TextStyle(fontSize: 12.5, fontWeight: FontWeight.w800, color: c.text);
    final small = TextStyle(fontSize: 11, fontWeight: FontWeight.w600, color: c.text2, height: 1.5);
    Widget row(String name, String about, Widget action, {String? warning}) => Container(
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
          action,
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
              value: _shots.on,
              onChanged: _busy || !_osSupported ? null : _toggleShots,
            ),
            warning: _shots.on && !_shots.working ? _shots.problem : null,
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
              value: _trashShots,
              onChanged: !_osSupported
                  ? null
                  : (v) {
                      setState(() => _trashShots = v);
                      TrashOriginals.setShotsByDefault(ref.read(sharedPreferencesProvider), v);
                    },
            ),
          ),
          if (_trashShots && _silentTrash == SilentTrash.off)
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
              onPressed: _tileAdded || !_osSupported ? null : _addTile,
              child: Text(_tileAdded ? '已添加' : '添加', style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w800)),
            ),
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
          else
            for (final p in _manualPages) _manualRow(c, p, title, small),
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
              child: Text(
                state == 'never' ? '改成自动弹' : '以后自动弹',
                style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w800),
              ),
            ),
          },
        ],
      ),
    );
  }

  Widget _triggerPagesCard(AppColors c) {
    return _card(
      c,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(Icons.ads_click_rounded, size: 16, color: c.pInk),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  '触发页面（协同设置）',
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w800,
                    color: c.text,
                  ),
                ),
              ),
              TextButton(
                key: const ValueKey('screenshot-refresh-pages'),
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
          const SizedBox(height: 2),
          Text(
            '自己截过的页面，在上面就能设成自动弹。没截过的也可以在这里挑：打开下面的「记录最近页面」，去你希望弹悬浮球的页面各停留一下（约 1 秒），'
            '回来点刷新，再点「设为触发页」。之后到这些页面就会自动弹出悬浮球。\n'
            '采样会记录页面标题和全部页面文字（最多 6000 字），点开任意一条记录可以查看 / 复制完整内容；'
            '像微信账单这种读不到文字的 WebView 页面，可以在详情里查看读取到的情况，并按页面类（Activity）设为触发页。'
            '只保存在本机（最多 30 条），不会上传，随时可以清空。',
            style: TextStyle(
              fontSize: 10.5,
              fontWeight: FontWeight.w600,
              color: c.text2,
              height: 1.5,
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
                    '记录最近页面（采样模式）',
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w800,
                      color: c.text,
                    ),
                  ),
                ),
                Switch(
                  key: const ValueKey('screenshot-sampling-switch'),
                  value: _samplingEnabled,
                  onChanged: _samplingBusy ? null : _toggleSampling,
                ),
              ],
            ),
          ),
          const SizedBox(height: 10),
          Row(
            children: [
              Expanded(
                child: Text(
                  '最近记录的页面',
                  style: TextStyle(
                    fontSize: 11.5,
                    fontWeight: FontWeight.w800,
                    color: c.text,
                  ),
                ),
              ),
              if (_pageSamples.isNotEmpty)
                GestureDetector(
                  key: const ValueKey('screenshot-clear-samples'),
                  behavior: HitTestBehavior.opaque,
                  onTap: _clearPageSamples,
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 4,
                      vertical: 4,
                    ),
                    child: Text(
                      '清空记录',
                      style: TextStyle(
                        fontSize: 10.5,
                        fontWeight: FontWeight.w800,
                        color: c.dangerInk,
                      ),
                    ),
                  ),
                ),
            ],
          ),
          const SizedBox(height: 4),
          if (_pageSamples.isEmpty)
            Text(
              _samplingEnabled
                  ? '还没有记录到页面：去支付宝 / 微信 / 淘宝等 App 里把要触发的页面各打开一次，再回来点刷新。'
                  : '还没有记录到页面。打开上面的采样开关去支持的 App 里打开要触发的页面。',
              style: TextStyle(
                fontSize: 10.5,
                fontWeight: FontWeight.w600,
                color: c.text2,
                height: 1.5,
              ),
            )
          else
            for (final sample in _pageSamples)
              _buildSampleRow(c, sample),
          ..._ruleList(c, '会自动弹的页面', '还没有。把上面想弹出的页面点「设为触发页」就会加到这里。', mute: false),
          ..._ruleList(c, '不弹的页面', '还没有。同一类页面上把悬浮球拖走两次，会问你以后还弹不弹。', mute: true),
        ],
      ),
    );
  }

  Future<void> _showSampleDetail(
    BuildContext context,
    Map<String, dynamic> sample,
  ) async {
    final id = (sample['id'] as num?)?.toInt() ?? 0;
    final pkg = sample['pkg']?.toString() ?? '';
    final activity = sample['activity']?.toString() ?? '';
    final at = (sample['at'] as num?)?.toInt() ?? 0;
    final fullText = sample['fullText']?.toString() ?? '';
    final meta = sample['meta']?.toString() ?? '';
    final anchors = _sampleAnchors(sample);
    final inRules = sample['inRules'] == true;
    final canAdd = anchors.isNotEmpty || activity.isNotEmpty;
    final activityOnly = anchors.isEmpty && activity.isNotEmpty;
    await showDialog<void>(
      context: context,
      builder: (ctx) {
        final c = ctx.colors;
        return AlertDialog(
          backgroundColor: c.surface,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(20),
          ),
          title: Text(
            '采集到的页面内容',
            style: TextStyle(
              fontSize: 15,
              fontWeight: FontWeight.w800,
              color: c.text,
            ),
          ),
          content: SizedBox(
            width: double.maxFinite,
            child: SingleChildScrollView(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    '${captureAppName(pkg)} · ${_sampleTime(at)} · 文字 ${fullText.length} 字',
                    style: TextStyle(
                      fontSize: 10.5,
                      fontWeight: FontWeight.w700,
                      color: c.text2,
                    ),
                  ),
                  if (activity.isNotEmpty) ...[
                    const SizedBox(height: 2),
                    Text(
                      'Activity：$activity',
                      style: TextStyle(
                        fontSize: 9.5,
                        fontWeight: FontWeight.w600,
                        color: c.text2,
                      ),
                    ),
                  ],
                  const SizedBox(height: 2),
                  Text(
                    '触发词：${anchors.isEmpty ? '无' : anchors.join('、')}',
                    style: TextStyle(
                      fontSize: 9.5,
                      fontWeight: FontWeight.w600,
                      color: c.text2,
                    ),
                  ),
                  if (meta.isNotEmpty) ...[
                    const SizedBox(height: 2),
                    Text(
                      '读取情况：$meta',
                      style: TextStyle(
                        fontSize: 9.5,
                        fontWeight: FontWeight.w600,
                        color: c.text2,
                      ),
                    ),
                  ],
                  if (activityOnly) ...[
                    const SizedBox(height: 6),
                    Text(
                      '这个页面没读到文字：设为触发页后会按页面类（Activity）匹配，'
                      '同一个 App 里所有这个页面类都会弹出悬浮球。',
                      style: TextStyle(
                        fontSize: 10,
                        fontWeight: FontWeight.w700,
                        color: c.warningInk,
                        height: 1.45,
                      ),
                    ),
                  ],
                  const SizedBox(height: 8),
                  Container(
                    width: double.infinity,
                    padding: const EdgeInsets.all(10),
                    decoration: BoxDecoration(
                      color: c.surface2,
                      borderRadius: BorderRadius.circular(12),
                    ),
                    child: SelectableText(
                      fullText.isEmpty
                          ? '这个页面没有采集到任何文字。可能是该页面（WebView / 自绘界面）不允许无障碍读取文字；可以多停留一会儿再回设置页点刷新，或把页面截图发给开发者。'
                          : fullText,
                      key: const ValueKey('screenshot-sample-fulltext'),
                      style: TextStyle(
                        fontSize: 11.5,
                        fontWeight: FontWeight.w600,
                        color: c.text,
                        height: 1.5,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
          actions: [
            if (fullText.isNotEmpty)
              TextButton(
                key: const ValueKey('screenshot-sample-detail-copy'),
                onPressed: () {
                  Clipboard.setData(ClipboardData(text: fullText));
                  if (mounted) showAppSnack(context, '已复制页面文字');
                },
                child: const Text('复制全文'),
              ),
            if (!inRules && canAdd)
              TextButton(
                key: const ValueKey('screenshot-sample-detail-add'),
                onPressed: () {
                  Navigator.of(ctx).pop();
                  _addTriggerRuleFromSample(id);
                },
                child: Text(activityOnly ? '按页面类设为触发页' : '设为触发页'),
              ),
            TextButton(
              key: const ValueKey('screenshot-sample-detail-close'),
              onPressed: () => Navigator.of(ctx).pop(),
              child: const Text('关闭'),
            ),
          ],
        );
      },
    );
  }

  Widget _buildSampleRow(AppColors c, Map<String, dynamic> sample) {
    final id = (sample['id'] as num?)?.toInt() ?? 0;
    final pkg = sample['pkg']?.toString() ?? '';
    final activity = sample['activity']?.toString() ?? '';
    final title = sample['title']?.toString() ?? '未命名页面';
    final preview = sample['preview']?.toString() ?? '';
    final fullText = sample['fullText']?.toString() ?? '';
    final at = (sample['at'] as num?)?.toInt() ?? 0;
    final inRules = sample['inRules'] == true;
    final anchors = _sampleAnchors(sample);
    final canAdd = anchors.isNotEmpty || activity.isNotEmpty;
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: () => _showSampleDetail(context, sample),
      child: Container(
        key: ValueKey('screenshot-sample-$id'),
        margin: const EdgeInsets.only(bottom: 6),
        padding: const EdgeInsets.fromLTRB(9, 7, 6, 7),
        decoration: BoxDecoration(
          color: c.surface2,
          borderRadius: BorderRadius.circular(12),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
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
                            '${captureAppName(pkg)} · ${_sampleTime(at)}',
                            style: TextStyle(
                              fontSize: 9,
                              fontWeight: FontWeight.w600,
                              color: c.text2,
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 2),
                      Text(
                        preview.isEmpty
                            ? '（没有采集到文字，点开查看详情）'
                            : preview,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 9.5,
                          fontWeight: FontWeight.w600,
                          color: c.text2,
                          height: 1.4,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        '点开查看全部 ${fullText.length} 字',
                        style: TextStyle(
                          fontSize: 9,
                          fontWeight: FontWeight.w700,
                          color: c.pInk,
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 4),
                inRules
                    ? Padding(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 6,
                          vertical: 5,
                        ),
                        child: Text(
                          '已设为触发页',
                          style: TextStyle(
                            fontSize: 10,
                            fontWeight: FontWeight.w800,
                            color: c.successInk,
                          ),
                        ),
                      )
                    : TextButton(
                        key: ValueKey('screenshot-sample-add-$id'),
                        onPressed: canAdd
                            ? () => _addTriggerRuleFromSample(id)
                            : null,
                        style: TextButton.styleFrom(
                          minimumSize: const Size(0, 32),
                          padding: const EdgeInsets.symmetric(horizontal: 7),
                          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        ),
                        child: Text(
                          anchors.isNotEmpty
                              ? '设为触发页'
                              : (canAdd ? '按页面类' : '无触发词'),
                          style: TextStyle(
                            fontSize: 10.5,
                            fontWeight: FontWeight.w800,
                            color: canAdd ? c.pInk : c.text2,
                          ),
                        ),
                      ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  List<Widget> _ruleList(AppColors c, String title, String empty, {required bool mute}) {
    final rules = [for (final r in _triggerRules) if ((r['mute'] == true) == mute) r];
    return [
      const SizedBox(height: 10),
      Text(
        '$title（${rules.length}）',
        style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w800, color: c.text),
      ),
      const SizedBox(height: 4),
      if (rules.isEmpty)
        Text(
          empty,
          style: TextStyle(fontSize: 10.5, fontWeight: FontWeight.w600, color: c.text2, height: 1.5),
        )
      else
        for (final rule in rules) _buildRuleRow(c, rule),
    ];
  }

  Widget _buildRuleRow(AppColors c, Map<String, dynamic> rule) {
    final id = (rule['id'] as num?)?.toInt() ?? 0;
    final mute = rule['mute'] == true;
    final title = rule['title']?.toString() ?? '触发页';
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
            tooltip: mute ? '改回来，照常弹' : '删除触发页',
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
    final ready = _android && _osSupported && _accessibilityOn && _captureEnabled;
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
                          ? _androidChildren(context, c, ready)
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
          _DiagRow(c: c, label: '悬浮按钮', value: overlay ? '当前显示中' : '未显示'),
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
              '系统显示无障碍已开但服务未连接：去系统设置把「橙团记账 · 截屏记账」关掉再重新打开一次，或重启手机。',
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
            '诊断只显示包名、事件次数、文字长度、命中关键词和 OCR 耗时，不记录屏幕内容。',
            style: TextStyle(
              fontSize: 9.5,
              fontWeight: FontWeight.w600,
              color: c.text2,
              height: 1.45,
            ),
          ),
        ],
      ),
    );
  }

  List<Widget> _androidChildren(BuildContext context, AppColors c, bool ready) {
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
                        ready ? '截屏记账已就绪' : '还差一步就能用了',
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
                            : _accessibilityOn
                            ? '无障碍权限已开启'
                            : '需要先在系统设置里开启无障碍权限',
                        style: TextStyle(
                          fontSize: 10,
                          fontWeight: FontWeight.w600,
                          color: _accessibilityOn ? c.successInk : c.text2,
                        ),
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
            const SizedBox(height: 12),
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
                    value: _captureEnabled,
                    onChanged: _busy ? null : _toggleCapture,
                  ),
                ],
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
                    onChanged: _busy ? null : _toggleAlwaysShow,
                  ),
                ],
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
                    onChanged: _busy ? null : _setAutoHide,
                  ),
                ],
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
            const SizedBox(height: 10),
            SizedBox(
              width: double.infinity,
              child: FilledButton.icon(
                key: const ValueKey('screenshot-open-accessibility'),
                onPressed: _osSupported ? _openAccessibilitySettings : null,
                icon: Icon(
                  _accessibilityOn
                      ? Icons.check_circle_outline_rounded
                      : Icons.accessibility_new_rounded,
                  size: 18,
                ),
                label: Text(
                  _accessibilityOn ? '无障碍已开启 · 去系统设置查看' : '去系统设置开启无障碍权限',
                  style: const TextStyle(fontWeight: FontWeight.w800),
                ),
              ),
            ),
            const SizedBox(height: 8),
            SizedBox(
              width: double.infinity,
              child: OutlinedButton.icon(
                key: const ValueKey('screenshot-open-app-details'),
                onPressed: _openAppDetails,
                icon: const Icon(Icons.settings_applications_rounded, size: 17),
                label: const Text('找不到？打开橙团记账的应用信息'),
              ),
            ),
            if (_accessibilityOn) ...[
              const SizedBox(height: 8),
              Text(
                '如果悬浮球没有出现：在系统设置里把「橙团记账 · 截屏记账」关掉再重新打开一次；'
                '部分手机还需要允许橙团记账自启动 / 关闭电池优化。',
                style: TextStyle(
                  fontSize: 10,
                  fontWeight: FontWeight.w600,
                  color: c.text2,
                  height: 1.5,
                ),
              ),
            ] else ...[
              const SizedBox(height: 8),
              Text(
                '在无障碍页面里点「已下载的应用 / 已安装的服务」，找「橙团记账 · 截屏记账」。\n'
                '如果列表里看不到：Android 13 及以上从文件或微信安装的 APK 会被系统限制，'
                '打开「橙团记账的应用信息」→ 右上角 ⋮ → 允许受限制的设置（有的手机叫「解除限制」），'
                '再回来开启；部分手机需要重启一次。',
                style: TextStyle(
                  fontSize: 10,
                  fontWeight: FontWeight.w600,
                  color: c.text2,
                  height: 1.5,
                ),
              ),
            ],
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

      // 触发页面（协同设置）
      _triggerPagesCard(c),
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
              text: '点对勾，人不用离开，团子在后台记；记好了点开核对，确认后才保存',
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
                '只有你点对勾后，截图才会像「图记」一样去识别；图片保留在缓存里，24 小时后自动清理。\n'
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
