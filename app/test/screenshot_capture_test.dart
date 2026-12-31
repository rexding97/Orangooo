import 'dart:io';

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

  /// 不设就照 [accessibilityOn]：开着就算在运行。
  AccessibilityState? state;
  @override
  Future<AccessibilityState> getAccessibilityState() async =>
      state ?? AccessibilityState(enabled: accessibilityOn, connected: accessibilityOn);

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

  int overlayOpens = 0;
  @override
  Future<bool> openOverlaySettings() async => ++overlayOpens > 0;

  int logShares = 0;
  bool logCleared = false;
  @override
  Future<String> getCaptureLog() async => '没弹：刚收起';
  @override
  Future<bool> shareCaptureLog() async => ++logShares > 0;
  @override
  Future<void> clearCaptureLog() async => logCleared = true;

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

  test('界面上说的服务名字和系统名单里显示的是同一个', () {
    final strings = File('android/app/src/main/res/values/strings.xml').readAsStringSync();
    expect(strings, contains('<string name="accessibility_service_label">$captureServiceName</string>'));
    // 旧版在系统里叫「橙团记账 · 截屏记账」，新版的名字要和它分得开。
    expect(captureServiceName, isNot('橙团记账 · 截屏记账'));
  });

  group('无障碍到底是什么情况', () {
    test('开着、在不在运行、是不是旧版、有没有被限制，都分得清', () async {
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method != 'getAccessibilityState') return null;
        return <String, Object?>{'enabled': true, 'connected': false, 'other': true, 'restricted': true, 'maker': 'vivo'};
      });
      final state = await ScreenshotCaptureService(channel).getAccessibilityState();
      expect((state.enabled, state.connected, state.otherEdition, state.restricted, state.maker), (true, false, true, true, 'vivo'));
      expect(state.stalled, isTrue);
      expect(state.working, isFalse);
    });

    test('查不出有没有被限制时不乱说', () async {
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method != 'getAccessibilityState') return null;
        return <String, Object?>{'enabled': false, 'connected': false, 'other': false, 'maker': 'google'};
      });
      final state = await ScreenshotCaptureService(channel).getAccessibilityState();
      expect(state.restricted, isNull);
      expect(state.stalled, isFalse);
    });

    test('原生层没有这个方法时，照旧只看开没开', () async {
      var on = true;
      messenger.setMockMethodCallHandler(channel, (call) async => call.method == 'isAccessibilityEnabled' ? on : null);
      final service = ScreenshotCaptureService(channel);
      expect((await service.getAccessibilityState()).working, isTrue);
      on = false;
      final off = await service.getAccessibilityState();
      expect((off.enabled, off.stalled), (false, false));
    });
  });

  group('ScreenshotCaptureSettingsPage', () {
    Future<_FakeScreenshotCaptureService> open(WidgetTester tester, _FakeScreenshotCaptureService fake) async {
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
      // 开着却没连上时，页面会等一下再看一次。
      await tester.pump(const Duration(milliseconds: 1300));
      await tester.pumpAndSettle();
      return fake;
    }

    String help(WidgetTester tester) =>
        tester.widget<Text>(find.byKey(const ValueKey('screenshot-accessibility-help'))).data!;

    testWidgets('权限都开了却用不了：无障碍开着但服务没在运行，要说出来', (tester) async {
      final fake = await open(
        tester,
        _FakeScreenshotCaptureService()
          ..accessibilityOn = true
          ..state = const AccessibilityState(enabled: true, connected: false),
      );

      expect(find.text('截屏记账已就绪'), findsNothing, reason: '团子不会弹，不能说就绪');
      expect(find.text('截屏记账没在运行'), findsOneWidget);
      expect(find.text('无障碍开着，但没在运行'), findsOneWidget);
      expect(help(tester), contains('关掉，再打开一次'));
      expect(help(tester), contains('自启动'));
      expect(find.text('去重开'), findsOneWidget);

      // 开关记的是用户要不要用，照样能关能开。
      final sw = find.byKey(const ValueKey('screenshot-capture-switch'));
      expect(tester.widget<Switch>(sw).value, isTrue);
      expect(tester.widget<Switch>(sw).onChanged, isNotNull);

      await tester.tap(find.byKey(const ValueKey('screenshot-open-app-details')));
      await tester.pumpAndSettle();
      expect(fake.openAppDetailsCalls, 1);
      expect(find.textContaining('再回来把无障碍关掉重开一次'), findsOneWidget);

      // 在系统里关掉重开，服务连上了。
      fake.state = const AccessibilityState(enabled: true, connected: true);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pumpAndSettle();
      expect(find.text('截屏记账已就绪'), findsOneWidget);
      expect(find.text('无障碍已开启'), findsOneWidget);
      expect(find.byKey(const ValueKey('screenshot-accessibility-help')), findsNothing);
    });

    testWidgets('刚开好的那一两秒服务还在连：不吓人', (tester) async {
      final fake = _FakeScreenshotCaptureService()
        ..accessibilityOn = true
        ..state = const AccessibilityState(enabled: true, connected: false);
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
      await tester.pump(const Duration(milliseconds: 300));
      fake.state = const AccessibilityState(enabled: true, connected: true);
      await tester.pump(const Duration(milliseconds: 1000));
      await tester.pumpAndSettle();
      expect(find.text('无障碍开着，但没在运行'), findsNothing);
      expect(find.text('截屏记账已就绪'), findsOneWidget);
    });

    testWidgets('换包名后开着的是旧版的无障碍：说清楚要开哪一个', (tester) async {
      final fake = await open(
        tester,
        _FakeScreenshotCaptureService()
          ..captureEnabled = false
          ..state = const AccessibilityState(otherEdition: true),
      );
      expect(find.text('无障碍没开启'), findsOneWidget);
      expect(help(tester), contains('开着的是旧版橙团的无障碍'));
      expect(help(tester), contains('不带「新版」两个字的那个是旧版的'));
      expect(help(tester), contains(captureServiceName));

      // 新版的也开好了，旧版的还开着：提醒一句。
      fake
        ..accessibilityOn = true
        ..state = const AccessibilityState(enabled: true, connected: true, otherEdition: true);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pumpAndSettle();
      expect(find.text('无障碍已开启'), findsOneWidget);
      expect(find.byKey(const ValueKey('screenshot-other-edition')), findsOneWidget);
    });

    testWidgets('被系统当成受限制的应用：先说怎么放行；vivo 说它自己的叫法', (tester) async {
      await open(
        tester,
        _FakeScreenshotCaptureService()
          ..captureEnabled = false
          ..state = const AccessibilityState(restricted: true, maker: 'xiaomi'),
      );
      expect(help(tester), contains('直接开会被系统拦下'));
      expect(help(tester), contains('先去无障碍里点一次橙团'));

      await tester.pumpWidget(const SizedBox());
      await open(
        tester,
        _FakeScreenshotCaptureService()
          ..captureEnabled = false
          ..state = const AccessibilityState(maker: 'vivo'),
      );
      expect(help(tester), contains('解除限制'));
      expect(help(tester), contains('保持限制'));
    });

    testWidgets('无障碍开不了、开了又被系统关上：说明白，并告诉用户不靠它也能记', (tester) async {
      final way = find.byKey(const ValueKey('screenshot-without-accessibility'));
      final fake = await open(
        tester,
        _FakeScreenshotCaptureService()
          ..captureEnabled = false
          ..state = const AccessibilityState(maker: 'vivo'),
      );
      expect(help(tester), contains('又自己关上'));
      expect(help(tester), contains('在最近任务里把橙团锁住'));
      expect(tester.widget<Text>(way).data, allOf(contains('分享'), contains('回到刚才的应用'), contains('图记')));

      // 别家手机不说 vivo 的事，但另一条路照样写着。
      await tester.pumpWidget(const SizedBox());
      await open(
        tester,
        _FakeScreenshotCaptureService()
          ..captureEnabled = false
          ..state = const AccessibilityState(maker: 'google'),
      );
      expect(help(tester), isNot(contains('又自己关上')));
      expect(way, findsOneWidget);

      // 开好、连上了就不用再提。
      await tester.pumpWidget(const SizedBox());
      await open(
        tester,
        _FakeScreenshotCaptureService()
          ..accessibilityOn = true
          ..state = const AccessibilityState(enabled: true, connected: true),
      );
      expect(way, findsNothing);
      expect(fake.openAppDetailsCalls, 0);
    });

    testWidgets('团子弹了却被手机藏起来：说清楚并带去开权限，允许以后不再提', (tester) async {
      _FakeScreenshotCaptureService hidden({required bool allowed}) => _FakeScreenshotCaptureService()
        ..accessibilityOn = true
        ..diagnostics = {'serviceConnected': true, 'eventCount': 3, 'shownCount': 7, 'shownAt': 1, 'overlayHidden': true, 'canDrawOverlays': allowed};
      final fake = await open(tester, hidden(allowed: false));
      expect(find.text('团子弹了，但被手机藏起来了'), findsOneWidget);
      expect(find.text('截屏记账已就绪'), findsNothing);
      await tester.tap(find.byKey(const ValueKey('screenshot-open-overlay')));
      await tester.pumpAndSettle();
      expect(fake.overlayOpens, 1);

      await tester.pumpWidget(const SizedBox());
      await open(tester, hidden(allowed: true));
      expect(find.byKey(const ValueKey('screenshot-bubble-hidden')), findsNothing);
      expect(find.text('截屏记账已就绪'), findsOneWidget);
    });

    testWidgets('vivo 上同时是受限应用时先教放行，不被通用提示盖住', (tester) async {
      final fake = await open(
        tester,
        _FakeScreenshotCaptureService()
          ..captureEnabled = false
          ..state = const AccessibilityState(restricted: true, maker: 'vivo'),
      );
      expect(help(tester), contains('这台手机把橙团当成受限应用'));
      expect(help(tester), contains('「解除限制」'));
      expect(help(tester), contains('先去无障碍里点一次橙团'));
      expect(help(tester), isNot(contains('保持限制')));

      await tester.tap(find.byKey(const ValueKey('screenshot-open-app-details')));
      await tester.pumpAndSettle();
      expect(fake.openAppDetailsCalls, 1);
    });

    testWidgets('无障碍开着却没运行时，vivo 点明 i 管家和一键清理会强行停止', (tester) async {
      await open(
        tester,
        _FakeScreenshotCaptureService()
          ..state = const AccessibilityState(enabled: true, connected: false, maker: 'iqoo'),
      );
      expect(help(tester), contains('i 管家'));
      expect(help(tester), contains('强行停止'));
      expect(help(tester), contains('关掉，再打开一次'));

      await tester.pumpWidget(const SizedBox());
      await open(
        tester,
        _FakeScreenshotCaptureService()
          ..state = const AccessibilityState(enabled: true, connected: false, maker: 'google'),
      );
      expect(help(tester), contains('强行停止'));
      expect(help(tester), isNot(contains('i 管家')));
    });

    testWidgets('vivo 自己关上时分清马上弹回和清理后才关', (tester) async {
      await open(
        tester,
        _FakeScreenshotCaptureService()
          ..captureEnabled = false
          ..state = const AccessibilityState(maker: 'vivo', restricted: false),
      );
      expect(help(tester), contains('马上弹回'));
      expect(help(tester), contains('又自己关上'));
      expect(help(tester), contains('一键清理'));
      expect(help(tester), contains('在最近任务里把橙团锁住'));
    });

    testWidgets('说明旧版教过的页面规则和截屏开关不随换包名带过来', (tester) async {
      await open(tester, _FakeScreenshotCaptureService());
      final note = find.byKey(const ValueKey('screenshot-rules-migration-note'));
      await tester.scrollUntilVisible(note, 150, scrollable: find.byType(Scrollable).first);
      await tester.pumpAndSettle();
      expect(
        tester.widget<Text>(note).data,
        allOf(contains('教过的页面规则'), contains('不会自动带过来'), contains('系统截图后问我')),
      );
    });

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
      expect(find.text('还没弹出过'), findsOneWidget);

      String? copied;
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.setData') copied = (call.arguments as Map)['text'] as String;
        return null;
      });
      addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, null));
      for (final key in ['share', 'copy', 'clear']) {
        final button = find.byKey(ValueKey('screenshot-log-$key'));
        await tester.ensureVisible(button);
        await tester.pumpAndSettle();
        await tester.tap(button);
        await tester.pumpAndSettle();
      }
      expect(fake.logShares, 1);
      expect(copied, '没弹：刚收起');
      expect(fake.logCleared, isTrue);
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
