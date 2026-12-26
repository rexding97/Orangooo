import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:chengtuan_ledger/core/theme/theme_controller.dart';
import 'package:chengtuan_ledger/core/services/screenshot_capture_service.dart';
import 'package:chengtuan_ledger/core/theme/app_themes.dart';
import 'package:chengtuan_ledger/features/settings/screenshot_capture_settings_page.dart';

class _FakeScreenshotCaptureService extends ScreenshotCaptureService {
  _FakeScreenshotCaptureService({this.supported = true});

  final bool supported;
  bool accessibilityOn = false;
  bool captureEnabled = true;
  bool ocrOnly = false;
  bool alwaysShow = false;
  int autoHideSeconds = 15;
  bool samplingEnabled = false;
  List<Map<String, dynamic>> samples = [];
  List<Map<String, dynamic>> rules = [];
  int openSettingsCalls = 0;
  int openAppDetailsCalls = 0;
  Map<String, dynamic> diagnostics = const {
    'serviceConnected': true,
    'captureEnabled': true,
    'alwaysShow': true,
    'lastEventAt': 0,
    'lastPackage': '',
    'lastEventType': '',
    'eventCount': 0,
    'textLength': 0,
    'rootNull': false,
    'matchedKeyword': '',
    'hasMoney': false,
    'shown': false,
    'overlayShowing': false,
    'lastError': '',
  };

  @override
  bool get isSupported => supported;

  @override
  Future<bool> isScreenshotSupported() async => true;

  @override
  Future<bool> isAccessibilityEnabled() async => accessibilityOn;

  @override
  Future<bool> isCaptureEnabled() async => captureEnabled;

  @override
  Future<bool> setCaptureEnabled(bool enabled) async {
    captureEnabled = enabled;
    return enabled;
  }

  @override
  Future<bool> isOcrOnly() async => ocrOnly;

  @override
  Future<bool> setOcrOnly(bool enabled) async {
    ocrOnly = enabled;
    return enabled;
  }

  @override
  Future<bool> isAlwaysShow() async => alwaysShow;

  @override
  Future<bool> setAlwaysShow(bool value) async {
    alwaysShow = value;
    return value;
  }

  @override
  Future<int> getAutoHideSeconds() async => autoHideSeconds;

  @override
  Future<int> setAutoHideSeconds(int seconds) async {
    autoHideSeconds = seconds;
    return seconds;
  }

  @override
  Future<Map<String, dynamic>> getCaptureDiagnostics() async => diagnostics;

  @override
  Future<bool> isSamplingEnabled() async => samplingEnabled;

  @override
  Future<bool> setSamplingEnabled(bool enabled) async {
    samplingEnabled = enabled;
    return enabled;
  }

  @override
  Future<List<Map<String, dynamic>>> getPageSamples() async {
    final ruleKeys = rules
        .map((r) => '${r['pkg']}|${r['title']}')
        .toSet();
    return samples.map((s) {
      final m = Map<String, dynamic>.of(s);
      m['inRules'] = ruleKeys.contains('${s['pkg']}|${s['title']}');
      return m;
    }).toList();
  }

  @override
  Future<void> clearPageSamples() async {
    samples.clear();
  }

  @override
  Future<List<Map<String, dynamic>>> getTriggerRules() async =>
      List<Map<String, dynamic>>.of(rules);

  @override
  Future<List<Map<String, dynamic>>> addTriggerRuleFromSample(
    int sampleId,
  ) async {
    final sample = samples.firstWhere(
      (s) => (s['id'] as num).toInt() == sampleId,
    );
    rules.add({
      'id': 9001,
      'at': sample['at'],
      'pkg': sample['pkg'],
      'title': sample['title'],
      'anchors': sample['anchors'],
    });
    return List<Map<String, dynamic>>.of(rules);
  }

  @override
  Future<List<Map<String, dynamic>>> removeTriggerRule(int ruleId) async {
    rules.removeWhere((r) => (r['id'] as num).toInt() == ruleId);
    return List<Map<String, dynamic>>.of(rules);
  }

  bool tileAdded = false;

  ShotWatch shots = const ShotWatch();
  PhotoAccess grants = PhotoAccess.all;
  @override
  Future<ShotWatch> getShotWatch() async => shots;
  @override
  Future<ShotWatch> setShotWatch(bool on) async => shots = ShotWatch(on: on && grants == PhotoAccess.all, access: grants);

  List<Map<String, dynamic>> pages = [];
  @override
  Future<List<Map<String, dynamic>>> getManualPages() async => pages;
  @override
  Future<bool> autoShowManualPage(int id) async {
    pages = [for (final p in pages) p['id'] == id ? {...p, 'state': 'auto'} : p];
    return true;
  }

  @override
  Future<void> clearManualPages() async => pages = [];

  @override
  Future<bool> isCaptureTileAdded() async => tileAdded;

  @override
  Future<CaptureTileResult> addCaptureTile() async {
    tileAdded = true;
    return CaptureTileResult.added;
  }

  @override
  Future<void> openAccessibilitySettings() async {
    openSettingsCalls++;
  }

  @override
  Future<void> openAppDetailsSettings() async {
    openAppDetailsCalls++;
  }

  @override
  Future<List<String>> consumePendingCapture() async => const [];
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const channel = MethodChannel(ScreenshotCaptureService.channelName);
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  setUp(() {
    messenger.setMockMethodCallHandler(channel, null);
  });

  tearDown(() {
    messenger.setMockMethodCallHandler(channel, null);
  });

  group('ScreenshotCaptureService', () {
    test('读取无障碍状态、开关、待处理截图与原生回调', () async {
      final calls = <MethodCall>[];
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call);
        switch (call.method) {
          case 'isAccessibilityEnabled':
            return true;
          case 'isCaptureEnabled':
            return true;
          case 'setCaptureEnabled':
            return call.arguments as bool;
          case 'isScreenshotSupported':
            return true;
          case 'isAlwaysShow':
            return true;
          case 'setAlwaysShow':
            return call.arguments as bool;
          case 'getAutoHideSeconds':
            return 15;
          case 'setAutoHideSeconds':
            return call.arguments as int;
          case 'getCaptureDiagnostics':
            return <String, Object?>{
              'serviceConnected': true,
              'eventCount': 2,
              'lastPackage': 'com.eg.android.AlipayGphone',
            };
          case 'consumePendingCapture':
            return <Object?>['/cache/a.jpg', '', 3, '/cache/b.jpg'];
          case 'openAppDetailsSettings':
            return null;
          default:
            return null;
        }
      });

      final service = ScreenshotCaptureService(channel);
      expect(await service.isAccessibilityEnabled(), isTrue);
      expect(await service.isCaptureEnabled(), isTrue);
      expect(await service.setCaptureEnabled(false), isFalse);
      expect(await service.isScreenshotSupported(), isTrue);
      await service.openAppDetailsSettings();
      expect(await service.isAlwaysShow(), isTrue);
      expect(await service.setAlwaysShow(false), isFalse);
      expect(await service.getAutoHideSeconds(), 15);
      expect(await service.setAutoHideSeconds(30), 30);
      expect(
        (await service.getCaptureDiagnostics())['lastPackage'],
        'com.eg.android.AlipayGphone',
      );
      expect(await service.consumePendingCapture(), [
        '/cache/a.jpg',
        '/cache/b.jpg',
      ]);
      expect(calls.map((c) => c.method), [
        'isAccessibilityEnabled',
        'isCaptureEnabled',
        'setCaptureEnabled',
        'isScreenshotSupported',
        'openAppDetailsSettings',
        'isAlwaysShow',
        'setAlwaysShow',
        'getAutoHideSeconds',
        'setAutoHideSeconds',
        'getCaptureDiagnostics',
        'consumePendingCapture',
      ]);
      expect(calls[2].arguments, isFalse);

      var fired = 0;
      final listening = service.signals.listen((s) => fired += s == CaptureSignal.opened ? 1 : 100);
      await messenger.handlePlatformMessage(
        ScreenshotCaptureService.channelName,
        const StandardMethodCodec().encodeMethodCall(
          const MethodCall('onCaptureReady'),
        ),
        (_) {},
      );
      expect(fired, 1);
      await listening.cancel();
    });

    test('采样与触发页通道', () async {
      messenger.setMockMethodCallHandler(channel, (call) async {
        switch (call.method) {
          case 'isSamplingEnabled':
            return false;
          case 'setSamplingEnabled':
            return call.arguments as bool;
          case 'getPageSamples':
            return <Object?>[
              <String, Object?>{
                'id': 1,
                'at': 2,
                'pkg': 'com.tencent.mm',
                'title': '转账',
                'preview': '转账说明 · 转账单号',
                'anchors': <String>['转账说明', '转账单号'],
                'inRules': false,
              },
            ];
          case 'clearPageSamples':
            return null;
          case 'getTriggerRules':
            return <Object?>[
              <String, Object?>{
                'id': 9,
                'at': 10,
                'pkg': 'com.tencent.mm',
                'title': '转账',
                'anchors': <String>['转账说明'],
              },
            ];
          case 'addTriggerRuleFromSample':
            return <Object?>[
              <String, Object?>{
                'id': 11,
                'at': 12,
                'pkg': 'com.tencent.mm',
                'title': '转账',
                'anchors': <String>['转账说明'],
              },
            ];
          case 'removeTriggerRule':
            return <Object?>[];
          default:
            return null;
        }
      });

      final service = ScreenshotCaptureService(channel);
      expect(await service.isSamplingEnabled(), isFalse);
      expect(await service.setSamplingEnabled(true), isTrue);
      final samples = await service.getPageSamples();
      expect(samples.single['title'], '转账');
      expect(samples.single['anchors'], ['转账说明', '转账单号']);
      expect((await service.getTriggerRules()).single['id'], 9);
      expect((await service.addTriggerRuleFromSample(1)).single['id'], 11);
      expect(await service.removeTriggerRule(11), isEmpty);
      await service.clearPageSamples();
    });

    test('原生通道不可用时返回安全默认值', () async {
      final service = ScreenshotCaptureService(channel);
      expect(await service.isAccessibilityEnabled(), isFalse);
      expect(await service.isCaptureEnabled(), isFalse);
      expect(await service.isOcrOnly(), isFalse);
      expect(await service.isScreenshotSupported(), isTrue);
      expect(await service.consumePendingCapture(), isEmpty);
      await service.openAccessibilitySettings();
    });
  });

  group('ScreenshotCaptureSettingsPage', () {
    testWidgets('显示状态、跳转无障碍设置并切换开关', (tester) async {
      final fake = _FakeScreenshotCaptureService();
      SharedPreferences.setMockInitialValues({});
      final prefs = await SharedPreferences.getInstance();
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            screenshotCaptureServiceProvider.overrideWithValue(fake),
            sharedPreferencesProvider.overrideWithValue(prefs),
          ],
          child: MaterialApp(
            theme: buildAppTheme(themeSpecById('cream-strawberry')),
            home: const ScreenshotCaptureSettingsPage(),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('截屏记账'), findsOneWidget);
      expect(find.text('还差一步就能用了'), findsOneWidget);
      expect(find.text('需要先在系统设置里开启无障碍权限'), findsOneWidget);
      expect(find.textContaining('允许受限制的设置'), findsOneWidget);

      await tester.tap(
        find.byKey(const ValueKey('screenshot-open-accessibility')),
      );
      await tester.pump();
      expect(fake.openSettingsCalls, 1);

      final appDetailsFinder = find.byKey(
        const ValueKey('screenshot-open-app-details'),
      );
      await tester.ensureVisible(appDetailsFinder);
      await tester.tap(appDetailsFinder);
      await tester.pumpAndSettle();
      expect(fake.openAppDetailsCalls, 1);

      final switchFinder = find.byKey(
        const ValueKey('screenshot-capture-switch'),
      );
      await tester.ensureVisible(switchFinder);
      await tester.pumpAndSettle();
      await tester.tap(switchFinder);
      await tester.pumpAndSettle();
      expect(fake.captureEnabled, isFalse);

      await tester.tap(switchFinder);
      await tester.pumpAndSettle();
      expect(fake.captureEnabled, isTrue);

      final ocrSwitchFinder = find.byKey(
        const ValueKey('screenshot-ocr-only-switch'),
      );
      await tester.ensureVisible(ocrSwitchFinder);
      await tester.pumpAndSettle();
      await tester.tap(ocrSwitchFinder);
      await tester.pumpAndSettle();
      expect(fake.ocrOnly, isTrue);
      await tester.tap(ocrSwitchFinder);
      await tester.pumpAndSettle();
      expect(fake.ocrOnly, isFalse);

      expect(fake.alwaysShow, isFalse);
      expect(
        find.byKey(const ValueKey('screenshot-auto-hide-dropdown')),
        findsOneWidget,
      );
      final alwaysShowFinder = find.byKey(
        const ValueKey('screenshot-always-show-switch'),
      );
      await tester.ensureVisible(alwaysShowFinder);
      await tester.pumpAndSettle();
      await tester.tap(alwaysShowFinder);
      await tester.pumpAndSettle();
      expect(fake.alwaysShow, isTrue);

      await tester.scrollUntilVisible(
        find.text('识别状态'),
        120,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.pumpAndSettle();
      expect(find.text('已连接'), findsOneWidget);
      expect(find.textContaining('还没收到支持应用的页面事件'), findsOneWidget);

      await tester.drag(find.byType(ListView), const Offset(0, 900));
      await tester.pumpAndSettle();
      fake.accessibilityOn = true;
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pumpAndSettle();
      expect(find.text('无障碍权限已开启'), findsOneWidget);
      expect(find.text('截屏记账已就绪'), findsOneWidget);
    });

    testWidgets('非 Android 平台显示仅支持 Android 的说明', (tester) async {
      final fake = _FakeScreenshotCaptureService(supported: false);
      SharedPreferences.setMockInitialValues({});
      final prefs = await SharedPreferences.getInstance();
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            screenshotCaptureServiceProvider.overrideWithValue(fake),
            sharedPreferencesProvider.overrideWithValue(prefs),
          ],
          child: MaterialApp(
            theme: buildAppTheme(themeSpecById('cream-strawberry')),
            home: const ScreenshotCaptureSettingsPage(),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(
        find.textContaining('截屏记账目前只支持 Android 手机'),
        findsOneWidget,
      );
      expect(find.text('支持的应用'), findsNothing);
    });

    testWidgets('自己截：权限没给够不算开；截过的页面能设成自动弹', (tester) async {
      Map<String, Object?> page(int id, String title, String state, {String how = 'shot', int count = 1}) => {
        'id': id, 'at': DateTime(2026, 12, 26, 14, 20).millisecondsSinceEpoch, 'pkg': 'com.xunmeng.pinduoduo',
        'title': title, 'how': how, 'count': count, 'state': state,
      };
      final fake = _FakeScreenshotCaptureService()
        ..grants = PhotoAccess.some
        ..pages = [page(1, '订单详情', 'auto'), page(2, '退款进度', 'ask', how: 'tile', count: 2), page(3, '', 'thin')];
      SharedPreferences.setMockInitialValues({});
      final prefs = await SharedPreferences.getInstance();
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            screenshotCaptureServiceProvider.overrideWithValue(fake),
            sharedPreferencesProvider.overrideWithValue(prefs),
          ],
          child: MaterialApp(
            theme: buildAppTheme(themeSpecById('cream-strawberry')),
            home: const ScreenshotCaptureSettingsPage(),
          ),
        ),
      );
      await tester.pumpAndSettle();
      Future<void> tap(String key) async {
        await tester.scrollUntilVisible(find.byKey(ValueKey(key)), 120, scrollable: find.byType(Scrollable).first);
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(ValueKey(key)));
        await tester.pumpAndSettle();
      }

      await tap('screenshot-shots-switch');
      expect(find.textContaining('始终允许全部'), findsOneWidget);
      expect(fake.shots.on, isFalse);
      fake.grants = PhotoAccess.all;
      await tap('screenshot-shots-switch');
      expect(fake.shots.working, isTrue);

      await tap('manual-auto-2');
      expect(fake.pages[1]['state'], 'auto');
      expect(find.textContaining('下拉截的 · 2 次'), findsOneWidget);
      expect(find.text('会自动弹'), findsNWidgets(2));
      expect(find.text('文字太少，认不出'), findsOneWidget);
      await tap('screenshot-clear-manual');
      expect(fake.pages, isEmpty);
    });

    testWidgets('触发页面采样：显示记录页面、设为触发页与删除规则', (tester) async {
      final fake = _FakeScreenshotCaptureService()
        ..samples = [
          {
            'id': 1001,
            'at': DateTime(2026, 12, 20, 9, 15).millisecondsSinceEpoch,
            'pkg': 'com.eg.android.AlipayGphone',
            'title': '账单详情',
            'preview': '账单详情 · 退款成功 · 88.00',
            'fullText': '账单详情\n退款成功\n88.00\n关联记录\n查看原账单',
            'anchors': ['账单详情', '退款成功'],
            'inRules': false,
          },
        ];
      SharedPreferences.setMockInitialValues({});
      final prefs = await SharedPreferences.getInstance();
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            screenshotCaptureServiceProvider.overrideWithValue(fake),
            sharedPreferencesProvider.overrideWithValue(prefs),
          ],
          child: MaterialApp(
            theme: buildAppTheme(themeSpecById('cream-strawberry')),
            home: const ScreenshotCaptureSettingsPage(),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.scrollUntilVisible(
        find.text('触发页面（协同设置）'),
        150,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('screenshot-sample-1001')), findsOneWidget);
      expect(find.textContaining('账单详情 · 退款成功'), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('screenshot-sample-1001')));
      await tester.pumpAndSettle();
      expect(find.text('采集到的页面内容'), findsOneWidget);
      expect(find.textContaining('关联记录'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('screenshot-sample-detail-close')));
      await tester.pumpAndSettle();

      final samplingSwitch = find.byKey(
        const ValueKey('screenshot-sampling-switch'),
      );
      await tester.ensureVisible(samplingSwitch);
      await tester.pumpAndSettle();
      await tester.tap(samplingSwitch);
      await tester.pumpAndSettle();
      expect(fake.samplingEnabled, isTrue);

      final addFinder = find.byKey(const ValueKey('screenshot-sample-add-1001'));
      await tester.ensureVisible(addFinder);
      await tester.pumpAndSettle();
      await tester.tap(addFinder);
      await tester.pumpAndSettle();
      expect(fake.rules.length, 1);

      await tester.scrollUntilVisible(
        find.byKey(const ValueKey('screenshot-rule-delete-9001')),
        120,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('screenshot-rule-delete-9001')));
      await tester.pumpAndSettle();
      expect(fake.rules, isEmpty);
    });

    testWidgets('说过不弹的页面能改回来，下拉开关能添加', (tester) async {
      final fake = _FakeScreenshotCaptureService()
        ..rules = [
          {'id': 1, 'at': 0, 'pkg': 'com.tencent.mm', 'title': '停车缴费', 'anchors': ['停车缴费'], 'mute': false},
          {'id': 2, 'at': 0, 'pkg': 'com.tencent.mm', 'title': '领奖中心', 'anchors': ['领奖中心'], 'mute': true},
        ];
      SharedPreferences.setMockInitialValues({});
      final prefs = await SharedPreferences.getInstance();
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            screenshotCaptureServiceProvider.overrideWithValue(fake),
            sharedPreferencesProvider.overrideWithValue(prefs),
          ],
          child: MaterialApp(
            theme: buildAppTheme(themeSpecById('cream-strawberry')),
            home: const ScreenshotCaptureSettingsPage(),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final list = find.byType(Scrollable).first;
      final tile = find.byKey(const ValueKey('screenshot-add-tile'));
      await tester.scrollUntilVisible(tile, 100, scrollable: list);
      await tester.pumpAndSettle();
      await tester.tap(tile);
      await tester.pumpAndSettle();
      expect(find.text('已添加'), findsOneWidget);

      final back = find.byKey(const ValueKey('screenshot-rule-delete-2'));
      await tester.scrollUntilVisible(back, 150, scrollable: list);
      await tester.pumpAndSettle();
      expect(find.text('会自动弹的页面（1）'), findsOneWidget);
      expect(find.text('不弹的页面（1）'), findsOneWidget);
      await tester.tap(back);
      await tester.pumpAndSettle();
      expect(fake.rules.single['id'], 1);
      expect(find.text('好，这类页面又会弹了'), findsOneWidget);
    });
  });
}
