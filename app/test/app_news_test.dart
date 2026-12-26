// 在 App 里看新版本和公告、下载并安装。
import 'dart:convert';
import 'dart:io';

import 'package:chengtuan_ledger/core/router/app_router.dart';
import 'package:chengtuan_ledger/core/services/app_info_service.dart';
import 'package:chengtuan_ledger/core/services/app_news.dart';
import 'package:chengtuan_ledger/core/theme/app_colors.dart';
import 'package:chengtuan_ledger/core/theme/app_themes.dart';
import 'package:chengtuan_ledger/core/widgets/candy_widgets.dart';
import 'package:chengtuan_ledger/features/about/news_strip.dart';
import 'package:chengtuan_ledger/features/about/note_body.dart';
import 'package:chengtuan_ledger/features/about/notices_page.dart';
import 'package:chengtuan_ledger/features/about/update_page.dart';
import 'package:crypto/crypto.dart' show sha256;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'test_fonts.dart';

class _Info extends AppInfoService {
  String version = '0.6.3';
  String package = 'cn.rexding.tuantuan';
  bool allowed = true;
  AppRelease? github;
  final installed = <String>[];
  final opened = <String>[];
  final installedPackages = <String>{};
  final openedPackages = <String>[];
  AppPackageInfo? inspected;

  @override
  Future<AppInfo> load() async =>
      AppInfo(version: version, build: '1', packageName: package);
  @override
  Future<bool> canInstall() async => allowed;
  @override
  Future<InstallStart> installPackage(String path) async {
    if (!allowed) return InstallStart.needsPermission;
    installed.add(path);
    return InstallStart.started;
  }

  @override
  Future<AppPackageInfo?> inspectPackage(String path) async => inspected;
  @override
  Future<bool> isPackageInstalled(String packageName) async =>
      installedPackages.contains(packageName);
  @override
  Future<bool> openPackage(String packageName) async {
    openedPackages.add(packageName);
    return installedPackages.contains(packageName);
  }

  @override
  Future<AppRelease?> latestRelease() async =>
      github ?? (throw const SocketException('断网'));
  @override
  Future<bool> openUrl(String url) async {
    opened.add(url);
    return true;
  }
}

/// 假的官网：给 app.json 和安装包，记下每次请求。
class _Site {
  _Site(this.server, this.apk);

  static Future<_Site> start() async {
    final site = _Site(
      await HttpServer.bind(InternetAddress.loopbackIPv4, 0),
      List.generate(300000, (i) => (i * 7) % 251),
    );
    site.server.listen(site._handle);
    return site;
  }

  final HttpServer server;
  final List<int> apk;
  Object feed = const {};
  bool down = false;

  /// 发了这么多字节就断开。
  int? cutAt;
  final requests = <String>[];

  Uri get url => Uri.parse('http://127.0.0.1:${server.port}/app.json');

  Map<String, dynamic> latest(String version) => {
    'version': version,
    'date': '2026-12-28',
    'url': 'download/a.apk',
    'size': apk.length,
    'sha256': '${sha256.convert(apk)}',
  };

  Future<void> _handle(HttpRequest r) async {
    final range = r.headers.value('range');
    requests.add('${r.uri.path}${range == null ? '' : ' $range'}');
    if (down) {
      r.response.statusCode = 503;
      return r.response.close();
    }
    if (r.uri.path == '/app.json') {
      r.response.add(utf8.encode(feed is String ? feed as String : jsonEncode(feed)));
      return r.response.close();
    }
    var body = apk;
    if (range != null) {
      final from = int.parse(RegExp(r'\d+').firstMatch(range)![0]!);
      r.response.statusCode = 206;
      body = apk.sublist(from);
    }
    if (cutAt case final n?) {
      cutAt = null;
      final socket = await r.response.detachSocket(writeHeaders: false);
      socket.write('HTTP/1.1 200 OK\r\ncontent-length: ${body.length}\r\n\r\n');
      socket.add(body.sublist(0, n));
      await socket.flush();
      return socket.destroy();
    }
    r.response.contentLength = body.length;
    r.response.add(body);
    await r.response.close();
  }
}

const _notes = [
  {'version': '0.6.5', 'date': '2026-12-30', 'body': '- **更快**：打开快了一倍\n  - 小字也快'},
  {'version': '0.6.4', 'date': '2026-12-28', 'body': '- 修了几处小问题'},
  {'version': '0.6.3', 'date': '2026-12-26', 'body': '- 现在这一版'},
  {'version': '0.6.2', 'date': '2026-12-25', 'body': '- 上一版'},
];
const _notices = [
  {'id': 'n3', 'date': '2026-12-29', 'title': '只给老版本看的', 'body': '…', 'max_version': '0.6.0'},
  {'id': 'n2', 'date': '2026-12-28', 'title': '元旦当天服务器维护', 'body': '上午 8 点到 9 点，**账本照常能用**。'},
  {'id': 'n1', 'date': '2026-12-20', 'title': '以前的公告', 'body': '早就发过了'},
];

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  late _Site site;
  late _Info info;
  late Directory cache;
  late SharedPreferences prefs;
  var now = DateTime(2026, 12, 30, 9);

  AppNews make() => AppNews(prefs: prefs, info: info, feedUrl: site.url, cacheDir: () async => cache, now: () => now);

  Future<void> begin([Map<String, Object> saved = const {}]) async {
    SharedPreferences.setMockInitialValues(saved);
    prefs = await SharedPreferences.getInstance();
    site = await _Site.start();
    site.feed = {'latest': site.latest('0.6.5'), 'changelog': _notes, 'notices': _notices};
    info = _Info();
    cache = await Directory.systemTemp.createTemp('app_news');
    now = DateTime(2026, 12, 30, 9);
  }

  Future<void> end() async {
    await site.server.close(force: true);
    if (cache.existsSync()) await cache.delete(recursive: true);
  }

  group('检查', () {
    setUp(begin);
    tearDown(end);

    test('打开 App 时一天最多查一次；关了就不查；断网不留提示', () async {
      final news = make();
      await news.onResumed();
      expect(news.newer!.version, '0.6.5');
      expect(news.newerNotes.map((n) => n.version), ['0.6.5', '0.6.4']);
      await news.onResumed();
      now = now.add(const Duration(hours: 5));
      await news.onResumed();
      expect(site.requests, ['/app.json']);

      now = now.add(const Duration(hours: 20));
      site.down = true;
      await news.onResumed();
      expect(site.requests, hasLength(2));
      expect(news.checkError, isEmpty);
      expect(news.newer!.version, '0.6.5', reason: '上次取到的还在');

      await news.setAuto(false);
      now = now.add(const Duration(days: 3));
      await news.onResumed();
      expect(site.requests, hasLength(2));
      // 重新打开 App，不联网也看得到上次的内容。
      expect(make().changelog, hasLength(4));
    });

    test('开发版不自动联网', () async {
      info.version = '';
      await make().onResumed();
      expect(site.requests, isEmpty);
    });

    test('自己点检查：官网连不上就问 GitHub，都连不上才说没连上', () async {
      final news = make();
      site.down = true;
      await news.check();
      expect(news.checkError, '没连上，等会儿再试');
      info.github = const AppRelease(version: '0.6.9', url: 'https://github.com/x');
      await news.check();
      expect(news.checkError, isEmpty);
      expect((news.newer!.version, news.newer!.hasPackage), ('0.6.9', false));
    });

    test('写坏的文件不影响用；安装包地址不能指到别的网站', () async {
      final news = make();
      site.feed = '<html>停电了';
      await news.onResumed();
      expect(news.newer, isNull);
      site.feed = {
        'latest': {...site.latest('9.9.9'), 'url': 'https://evil.example/a.apk'},
        'changelog': ['不是对象', {'version': '0.6.3', 'body': '- 好的'}],
        'notices': [{'title': '没有编号'}],
      };
      await news.check();
      expect(news.newer, isNull);
      expect(news.changelog, hasLength(1));
      expect(news.notices, isEmpty);
    });

    test('公告：第一次只提醒最近一条，按版本筛选，看过就不再提醒', () async {
      final news = make();
      await news.onResumed();
      expect(news.notices.map((n) => n.id), ['n2', 'n1']);
      expect(news.unread.map((n) => n.id), ['n2'], reason: '更早的算看过');
      await news.markNoticesRead();
      site.feed = {'notices': [{'id': 'n4', 'date': '2026-12-31', 'title': '新的', 'body': '…'}, ..._notices]};
      await news.check();
      expect(news.unread.single.id, 'n4');
      await news.markNoticesRead();
      expect(make().unread, isEmpty);
    });

    test('更新完第一次打开会提醒看改了什么；第一次安装不提醒', () async {
      await make().load();
      expect(make().updatedTo, isNull);
      final old = File('${cache.path}/updates/orangooo-v0.6.4.apk')..createSync(recursive: true);
      info.version = '0.6.4';
      final news = make();
      await news.load();
      expect(news.updatedTo, '0.6.4');
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(old.existsSync(), isFalse, reason: '装好了，安装包就没用了');
      await news.markUpdateSeen();
      expect(make().updatedTo, isNull);
    });

    test('这一版先不提醒：首页不说，更新页还能装；再出新版又会说', () async {
      final news = make();
      await news.check();
      await news.skipNewer();
      expect(news.toAnnounce, isNull);
      expect(news.newer, isNotNull);
      site.feed = {'latest': site.latest('0.6.6')};
      await news.check();
      expect(news.toAnnounce!.version, '0.6.6');
    });
  });

  group('下载', () {
    setUp(begin);
    tearDown(end);

    test('下好核对过就打开安装；再点一次不重新下', () async {
      final news = make();
      await news.check();
      await news.download();
      expect(news.step, UpdateStep.ready);
      expect(File(info.installed.single).readAsBytesSync(), site.apk);
      await news.download();
      expect(info.installed, hasLength(2));
      expect(site.requests.where((r) => r.startsWith('/download')), hasLength(1));
    });

    test('记着的已经不是最新：点更新时先查一次，直接装最新的；没查到就照原来的下', () async {
      final news = make();
      await news.check();
      now = now.add(const Duration(hours: 3));
      site.feed = {'latest': {...site.latest('0.6.6'), 'url': 'download/b.apk'}};
      await news.download();
      expect(news.step, UpdateStep.ready);
      expect(info.installed.single, endsWith('orangooo-v0.6.6.apk'));
      expect(site.requests, ['/app.json', '/app.json', '/download/b.apk']);

      now = now.add(const Duration(hours: 3));
      site.feed = '坏了';
      await news.download();
      expect(news.step, UpdateStep.ready);
      expect(news.checkError, isEmpty);
    });

    test('断了再点接着下', () async {
      final news = make();
      await news.check();
      site.cutAt = 100000;
      await news.download();
      expect((news.step, news.failure), (UpdateStep.failed, '下载断了，再点会接着下'));
      await news.download();
      expect(news.step, UpdateStep.ready);
      expect(site.requests.last, startsWith('/download/a.apk bytes='));
      expect(File(info.installed.single).readAsBytesSync(), site.apk);
    });

    test('内容对不上就不装，也不留着', () async {
      final news = make();
      site.feed = {'latest': {...site.latest('0.6.5'), 'sha256': 'a' * 64}};
      await news.check();
      await news.download();
      expect(news.step, UpdateStep.failed);
      expect(info.installed, isEmpty);
      expect(Directory('${cache.path}/updates').listSync(), isEmpty);
    });

    test('没允许安装应用：去系统设置，回来接着装；没允许就停在能再点的地方', () async {
      final news = make();
      await news.check();
      info.allowed = false;
      await news.download();
      expect(news.step, UpdateStep.waitingPermission);
      await news.onResumed();
      expect(news.step, UpdateStep.ready);
      await news.install();
      info.allowed = true;
      await news.onResumed();
      expect(info.installed, hasLength(1));
    });

    test('下载到的 APK 是独立新包时，装好后提示打开新版并迁移数据', () async {
      final news = make();
      info.inspected = const AppPackageInfo(
        packageName: 'cn.rexding.orangooo',
        version: '0.7.0',
        build: '1',
      );
      await news.check();
      await news.download();
      expect(news.nextPackage, 'cn.rexding.orangooo');
      expect(news.isCrossPackage, isTrue);
      expect(news.step, UpdateStep.ready);
      expect(info.installed, hasLength(1));

      info.installedPackages.add('cn.rexding.orangooo');
      await news.onResumed();
      expect(news.step, UpdateStep.newAppInstalled);
      expect(await news.openNewApp(), isTrue);
      expect(info.openedPackages, ['cn.rexding.orangooo']);

      // 重启旧版也记得新包名，不用重新下载；新版被卸载后回到可重新安装的状态。
      final again = make();
      await again.load();
      expect(again.nextPackage, 'cn.rexding.orangooo');
      info.installedPackages.remove('cn.rexding.orangooo');
      await again.onResumed();
      expect(again.step, isNot(UpdateStep.newAppInstalled));

      // 后来又下到同包名的普通更新：不再当成独立新版。
      info.inspected = const AppPackageInfo(packageName: 'cn.rexding.tuantuan');
      await again.check();
      await again.download();
      expect(again.isCrossPackage, isFalse);
      expect(prefs.getString('app_news_next_package_v1'), isNull);
    });
  });

  group('页面', () {
    late AppNews news;

    Future<void> pump(WidgetTester tester, {double scale = 1}) async {
      tester.view.physicalSize = const Size(720, 2400);
      tester.view.devicePixelRatio = 2;
      addTearDown(tester.view.reset);
      final router = GoRouter(
        routes: [
          GoRoute(path: '/', builder: (_, _) => const Scaffold(body: NewsStrip())),
          GoRoute(path: AppRoutes.settingsUpdate, builder: (_, _) => const UpdatePage()),
          GoRoute(path: AppRoutes.settingsNotices, builder: (_, _) => const NoticesPage()),
        ],
      );
      await tester.pumpWidget(
        ProviderScope(
          overrides: [appNewsProvider.overrideWithValue(news), appInfoServiceProvider.overrideWithValue(info)],
          child: MaterialApp.router(
            theme: buildAppTheme(appThemes.first),
            routerConfig: router,
            builder: (context, child) => MediaQuery(
              data: MediaQuery.of(context).copyWith(textScaler: TextScaler.linear(scale)),
              child: child!,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
    }

    Future<void> real(WidgetTester tester, Future<void> Function() work) async {
      await tester.runAsync(work);
      await tester.pumpAndSettle();
    }

    setUpAll(loadTestFonts);

    testWidgets('首页一行 → 更新页看改了什么 → 下载安装', (tester) async {
      await tester.runAsync(() async {
        await begin();
        news = make();
        await news.check();
      });
      await pump(tester);
      await tester.tap(find.text('有新版本 v0.6.5，看看改了什么'));
      await tester.pumpAndSettle();
      expect(find.text('新版本 v0.6.5'), findsOneWidget);
      expect(find.textContaining('打开快了一倍', findRichText: true), findsOneWidget);
      expect(find.textContaining('修了几处小问题', findRichText: true), findsOneWidget);
      expect(find.textContaining('现在这一版', findRichText: true), findsOneWidget);
      expect(find.textContaining('上一版', findRichText: true), findsNothing);
      await tester.tap(find.byKey(const ValueKey('update-note-0.6.2')));
      await tester.pumpAndSettle();
      expect(find.textContaining('上一版', findRichText: true), findsOneWidget);
      await real(tester, news.download);
      expect(info.installed, hasLength(1));
      expect(find.byKey(const ValueKey('update-install')), findsOneWidget);
      await tester.runAsync(end);
    });

    testWidgets('公告：首页一行 → 公告页，看过就收起来；大字号不溢出', (tester) async {
      await tester.runAsync(() async {
        await begin({'app_news_read_v1': <String>[]});
        site.feed = {'notices': _notices};
        news = make();
        await news.check();
      });
      await pump(tester, scale: 1.8);
      await tester.tap(find.text('元旦当天服务器维护'));
      await tester.pumpAndSettle();
      await real(tester, () => Future<void>.delayed(const Duration(milliseconds: 50)));
      expect(find.byType(CandyTag), findsNWidgets(2));
      expect(find.text('只给老版本看的'), findsNothing);
      await tester.tap(find.byTooltip('返回'));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('news-strip')), findsNothing);
      await tester.runAsync(end);
    });

    testWidgets('已经最新：能关掉自动检查', (tester) async {
      await tester.runAsync(() async {
        await begin();
        site.feed = {'latest': site.latest('0.6.5')};
        info.version = '0.6.5';
        news = make();
        await news.check();
      });
      await pump(tester);
      expect(find.byKey(const ValueKey('news-strip')), findsNothing);
      GoRouter.of(tester.element(find.byType(NewsStrip))).push(AppRoutes.settingsUpdate).ignore();
      await tester.pumpAndSettle();
      expect(find.text('已经是最新版本 v0.6.5'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('update-auto')));
      await tester.pumpAndSettle();
      expect(news.auto, isFalse);
      await tester.runAsync(end);
    });

    testWidgets('独立新版装好后：首页提示，更新页给迁移入口', (tester) async {
      await tester.runAsync(() async {
        await begin({'app_news_next_package_v1': 'cn.rexding.orangooo'});
        info.installedPackages.add('cn.rexding.orangooo');
        news = make();
        await news.check();
        await news.onResumed();
      });
      await pump(tester);
      expect(find.textContaining('已安装，点这里迁移账本'), findsOneWidget);
      await tester.tap(find.textContaining('已安装，点这里迁移账本'));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('update-migrate')), findsOneWidget);
      expect(find.byKey(const ValueKey('update-open-new')), findsOneWidget);
      await tester.runAsync(end);
    });
  });

  test('正文：粗体成对才算，链接只留文字', () {
    final c = buildAppTheme(appThemes.first).extension<AppColors>()!;
    expect([for (final s in noteSpans('a **b** `c` [d](e)', c)) (s.text, s.style != null)], [
      ('a ', false),
      ('b', true),
      (' c d', false),
    ]);
    expect(noteSpans('有头 **没尾', c).every((s) => s.style == null), isTrue);
  });
}
