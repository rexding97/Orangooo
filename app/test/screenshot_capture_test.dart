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
  Future<List<Map<String, dynamic>>> getTriggerRules() async =>
      List<Map<String, dynamic>>.of(rules);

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
    pages = [for (final p in pages) p['id'] == id ? {...p, 'state': 'auto', 'listed': true} : p];
    rules = [...rules, {...pages.firstWhere((p) => p['id'] == id), 'anchors': <String>[]}];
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
  Future<List<List<String>>> consumePendingCapture() async => const [];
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
      // 旧版本原生侧给的一层路径，整个算一组。
      expect(await service.consumePendingCapture(), [
        ['/cache/a.jpg', '/cache/b.jpg'],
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

    test('触发页通道', () async {
      messenger.setMockMethodCallHandler(channel, (call) async {
        switch (call.method) {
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
          case 'removeTriggerRule':
            return <Object?>[];
          default:
            return null;
        }
      });

      final service = ScreenshotCaptureService(channel);
      expect((await service.getTriggerRules()).single['id'], 9);
      expect(await service.removeTriggerRule(11), isEmpty);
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
      expect(find.text('无障碍没开启'), findsOneWidget);
      expect(find.textContaining('允许受限制的设置'), findsOneWidget);
      final switchFinder = find.byKey(const ValueKey('screenshot-capture-switch'));
      Switch capture() => tester.widget<Switch>(switchFinder);
      Future<void> back() async {
        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
        await tester.pumpAndSettle();
      }

      // 无障碍状态在开关上面，不用往下翻。
      expect(
        tester.getTopLeft(find.byKey(const ValueKey('screenshot-accessibility'))).dy,
        lessThan(tester.getTopLeft(switchFinder).dy),
      );
      await tester.tap(find.byKey(const ValueKey('screenshot-open-accessibility')));
      await tester.pump();
      expect(fake.openSettingsCalls, 1);
      await tester.tap(find.byKey(const ValueKey('screenshot-open-app-details')));
      await tester.pumpAndSettle();
      expect(fake.openAppDetailsCalls, 1);

      // 用过、后来无障碍被关掉：按关着显示，也打不开；能说不用了。
      expect(find.text('截屏记账停了'), findsOneWidget);
      expect((capture().value, capture().onChanged), (false, null));
      await tester.tap(find.byKey(const ValueKey('screenshot-capture-give-up')));
      await tester.pumpAndSettle();
      expect(fake.captureEnabled, isFalse);
      expect(find.text('还差一步就能用了'), findsOneWidget);
      expect(find.byKey(const ValueKey('screenshot-capture-give-up')), findsNothing);
      await tester.tap(switchFinder, warnIfMissed: false);
      await tester.pumpAndSettle();
      expect(fake.captureEnabled, isFalse, reason: '没开无障碍打不开');
      expect(tester.widget<Switch>(find.byKey(const ValueKey('screenshot-always-show-switch'))).onChanged, isNull);

      // 从系统设置开好回来，就能打开了。
      fake.accessibilityOn = true;
      await back();
      expect(find.text('无障碍已开启'), findsOneWidget);
      expect(find.byKey(const ValueKey('screenshot-open-app-details')), findsNothing);
      await tester.tap(switchFinder);
      await tester.pumpAndSettle();
      expect(fake.captureEnabled, isTrue);
      expect(find.text('截屏记账已就绪'), findsOneWidget);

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
        ..accessibilityOn = true
        ..captureEnabled = false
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

      Switch sw(String key) => tester.widget<Switch>(find.byKey(ValueKey(key)));
      await tester.scrollUntilVisible(find.byKey(const ValueKey('trash-shots-switch')), 120, scrollable: find.byType(Scrollable).first);
      expect(find.text('要先启用截屏记账'), findsWidgets);
      expect(sw('screenshot-shots-switch').onChanged, isNull);
      fake.captureEnabled = true;
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pumpAndSettle();
      expect(sw('trash-shots-switch').onChanged, isNull, reason: '没有系统截图可删');

      await tap('screenshot-shots-switch');
      expect(find.textContaining('始终允许全部'), findsOneWidget);
      expect(fake.shots.on, isFalse);
      await tester.tap(find.text('去打开'));
      await tester.pumpAndSettle();
      expect(fake.openAppDetailsCalls, 1);
      fake.grants = PhotoAccess.all;
      await tap('screenshot-shots-switch');
      expect(fake.shots.working, isTrue);
      expect(sw('trash-shots-switch').value, isTrue);
      expect(sw('trash-shots-switch').onChanged, isNotNull);

      // 打开以后又在系统里收回了相册权限：不能还显示开着。
      fake.shots = const ShotWatch(on: true, access: PhotoAccess.none);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pumpAndSettle();
      expect(sw('screenshot-shots-switch').value, isFalse);
      expect(find.textContaining('没有相册权限'), findsOneWidget);
      fake.shots = const ShotWatch(on: true, access: PhotoAccess.all);

      await tap('manual-auto-2');
      expect(fake.pages[1]['state'], 'auto');
      expect(find.textContaining('下拉截的 · 2 次'), findsNothing, reason: '挪到会弹的名单里，不列两遍');
      expect(find.text('会自动弹的页面（1）'), findsOneWidget);
      expect(find.text('会自动弹'), findsOneWidget);
      expect(find.text('文字太少，认不出'), findsOneWidget);
      await tap('screenshot-clear-manual');
      expect(fake.pages, isEmpty);
    });

    testWidgets('说过不弹的页面能改回来，下拉开关能添加', (tester) async {
      final fake = _FakeScreenshotCaptureService()
        ..accessibilityOn = true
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
