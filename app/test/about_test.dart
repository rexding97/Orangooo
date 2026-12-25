import 'package:chengtuan_ledger/core/services/app_info_service.dart';
import 'package:chengtuan_ledger/core/theme/app_themes.dart';
import 'package:chengtuan_ledger/core/widgets/svg_asset_cache.dart';
import 'package:chengtuan_ledger/features/about/about_page.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'test_fonts.dart';

class _FakeInfo extends AppInfoService {
  _FakeInfo(this.latest);

  Future<AppRelease?> Function() latest;
  bool canOpen = true;
  final opened = <String>[];

  @override
  Future<AppInfo> load() async => const AppInfo(version: '0.1.0', build: '4043');

  @override
  Future<bool> openUrl(String url) async {
    opened.add(url);
    return canOpen;
  }

  bool canSave = true;
  final saved = <String>[];

  @override
  Future<bool> saveImageToAlbum(String asset, String fileName) async {
    saved.add(asset);
    return canSave;
  }

  @override
  Future<AppRelease?> latestRelease() => latest();
}

Future<void> _pump(WidgetTester tester, _FakeInfo fake, {double textScale = 1}) async {
  tester.view.physicalSize = const Size(720, 2400);
  tester.view.devicePixelRatio = 2;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    ProviderScope(
      overrides: [appInfoServiceProvider.overrideWithValue(fake)],
      child: MaterialApp(
        theme: buildAppTheme(appThemes.first),
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context).copyWith(textScaler: TextScaler.linear(textScale)),
          child: child!,
        ),
        home: const AboutPage(),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() async {
    await loadTestFonts();
    await SvgAssetCache.preload();
  });

  test('版本比较：按数字比，认不出来的不算新版本', () {
    bool newer(String a, String b) => AppRelease(version: a, url: '').isNewerThan(b);
    expect(newer('0.2.0', '0.1.9'), isTrue);
    expect(newer('0.10.0', '0.9.0'), isTrue);
    expect(newer('0.1.0', '0.1.0'), isFalse);
    expect(newer('0.1.0', '0.2.0'), isFalse);
    expect(newer('nightly', '0.1.0'), isFalse);
    expect(newer('0.2.0', ''), isFalse);
  });

  test('最新版本：从跳转地址读版本号，没发布过返回 null，跳到别处就报错', () {
    const tag = '${ProjectLinks.repo}/releases/tag/v0.2.0';
    final r = AppRelease.fromRedirect(tag)!;
    expect((r.version, r.url), ('0.2.0', tag));
    expect(AppRelease.fromRedirect(ProjectLinks.releases), isNull);
    for (final bad in ['https://example.com/releases/tag/v9.9.9', 'https://github.com/login']) {
      expect(() => AppRelease.fromRedirect(bad), throwsFormatException);
    }
  });

  testWidgets('显示真实版本号，链接能打开；打不开时复制网址', (tester) async {
    final fake = _FakeInfo(() async => null);
    await _pump(tester, fake);
    expect(find.text('v0.1.0（4043）'), findsOneWidget);
    for (final (key, url) in [
      ('about-changelog', ProjectLinks.changelog),
      ('about-privacy', ProjectLinks.privacy),
      ('about-guide', ProjectLinks.guide),
      ('about-repo', ProjectLinks.repo),
      ('about-issues', ProjectLinks.issues),
      ('about-license', ProjectLinks.license),
    ]) {
      await tester.ensureVisible(find.byKey(ValueKey(key)));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(ValueKey(key)));
      expect(fake.opened.last, url);
    }

    String? copied;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') copied = (call.arguments as Map)['text'] as String;
      return null;
    });
    addTearDown(
      () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, null),
    );
    fake.canOpen = false;
    await tester.ensureVisible(find.byKey(const ValueKey('about-repo')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('about-repo')));
    await tester.pumpAndSettle();
    expect(copied, ProjectLinks.repo);
    expect(find.text('打不开浏览器，网址已复制'), findsOneWidget);
  });

  testWidgets('检查更新：没发布过、断网、已是最新、有新版本', (tester) async {
    final fake = _FakeInfo(() async => null);
    await _pump(tester, fake);
    final row = find.byKey(const ValueKey('about-check-update'));
    Future<void> check() async {
      await tester.tap(row);
      await tester.pumpAndSettle();
    }

    await check();
    expect(find.text('还没有发布过安装包'), findsOneWidget);
    fake.latest = () async => throw Exception('offline');
    await check();
    expect(find.text('没连上 GitHub，点这里再试一次'), findsOneWidget);
    fake.latest = () async => const AppRelease(version: '0.1.0', url: 'u');
    await check();
    expect(find.text('已经是最新版本'), findsOneWidget);
    expect(fake.opened, isEmpty);
    fake.latest = () async => const AppRelease(version: '0.2.0', url: 'https://new');
    await check();
    expect(find.text('有新版本 v0.2.0，点这里去下载'), findsOneWidget);
    await check();
    expect(fake.opened, ['https://new']);
  });

  testWidgets('联系和捐赠：各自的二维码，能存到相册，存不了就提示截屏', (tester) async {
    final fake = _FakeInfo(() async => null);
    await _pump(tester, fake);
    for (final (key, asset, ok, hint) in [
      ('about-contact', 'assets/about/wechat_contact.jpg', true, '已存到相册'),
      ('about-donate', 'assets/about/wechat_donate.jpg', false, '请截屏'),
    ]) {
      fake.canSave = ok;
      await tester.ensureVisible(find.byKey(ValueKey(key)));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(ValueKey(key)));
      await tester.pumpAndSettle();
      expect(
        find.byWidgetPredicate(
          (w) => w is Image && w.image is AssetImage && (w.image as AssetImage).assetName == asset,
        ),
        findsOneWidget,
      );
      await tester.tap(find.byKey(const ValueKey('about-save-qr')));
      await tester.pumpAndSettle();
      expect(fake.saved.last, asset);
      expect(find.textContaining(hint), findsOneWidget);
      await tester.tapAt(const Offset(10, 10));
      await tester.pumpAndSettle();
    }
  });

  testWidgets('大字号不溢出；第三方组件能打开许可列表', (tester) async {
    await _pump(tester, _FakeInfo(() async => null), textScale: 1.6);
    final row = find.byKey(const ValueKey('about-third-party'));
    await tester.scrollUntilVisible(row, 200, scrollable: find.byType(Scrollable).first);
    await tester.ensureVisible(row);
    await tester.pumpAndSettle();
    await tester.tap(row);
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    expect(find.byType(LicensePage), findsOneWidget);
    expect(find.textContaining('PP-OCRv6'), findsWidgets);
  });
}
