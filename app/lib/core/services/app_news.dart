import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart' show sha256;
import 'package:flutter/widgets.dart' show AppLifecycleState, ChangeNotifier, WidgetsBinding;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../theme/theme_controller.dart';
import 'app_info_service.dart';

/// 某个版本改了什么；[body] 是 CHANGELOG 里的原文。
class ReleaseNote {
  const ReleaseNote({required this.version, required this.date, required this.body});

  final String version;
  final String date;
  final String body;
}

class AppNotice {
  const AppNotice({
    required this.id,
    required this.date,
    required this.title,
    required this.body,
    this.minVersion = '',
    this.maxVersion = '',
  });

  final String id;
  final String date;
  final String title;
  final String body;

  /// 只给这个范围内的版本看，空的不限。
  final String minVersion;
  final String maxVersion;

  bool isFor(String version) =>
      (minVersion.isEmpty || (compareVersions(version, minVersion) ?? -1) >= 0) &&
      (maxVersion.isEmpty || (compareVersions(version, maxVersion) ?? 1) <= 0);
}

/// 官网上 app.json 的内容。缺的、认不出的跳过，不影响其他的。
class AppFeed {
  const AppFeed({this.latest, this.changelog = const [], this.notices = const []});

  final AppRelease? latest;
  final List<ReleaseNote> changelog;
  final List<AppNotice> notices;

  factory AppFeed.parse(String text, Uri source) {
    final json = jsonDecode(text) as Map<String, dynamic>;
    Iterable<Map<String, dynamic>> list(String key) =>
        (json[key] as List? ?? const []).whereType<Map<String, dynamic>>();
    String at(Map<String, dynamic> m, String key) => m[key] is String ? (m[key] as String).trim() : '';
    AppRelease? latest;
    if (json['latest'] case final Map<String, dynamic> m) {
      final url = source.resolve(at(m, 'url'));
      // 安装包只从官网自己下，不跟着文件里的地址跑到别处。
      if (url.origin == source.origin && at(m, 'version').isNotEmpty) {
        latest = AppRelease(
          version: at(m, 'version'),
          url: '$url',
          date: at(m, 'date'),
          size: m['size'] is int ? m['size'] as int : 0,
          sha256: at(m, 'sha256').toLowerCase(),
        );
      }
    }
    return AppFeed(
      latest: latest,
      changelog: [
        for (final m in list('changelog'))
          if (at(m, 'version').isNotEmpty)
            ReleaseNote(version: at(m, 'version'), date: at(m, 'date'), body: at(m, 'body')),
      ],
      notices: [
        for (final m in list('notices'))
          if (at(m, 'id').isNotEmpty && at(m, 'title').isNotEmpty)
            AppNotice(
              id: at(m, 'id'),
              date: at(m, 'date'),
              title: at(m, 'title'),
              body: at(m, 'body'),
              minVersion: at(m, 'min_version'),
              maxVersion: at(m, 'max_version'),
            ),
      ],
    );
  }
}

enum UpdateStep {
  idle,
  downloading,
  ready,
  waitingPermission,
  failed,
  newAppInstalled,
}

/// 新版本和公告：打开 App 时最多一天取一次，下载、核对、交给系统安装都在这里。
///
/// 整个 App 只有一份，换账本、离开页面都不打断下载。
class AppNews extends ChangeNotifier {
  AppNews({
    required this.prefs,
    required this.info,
    Uri? feedUrl,
    Future<Directory> Function()? cacheDir,
    DateTime Function()? now,
  }) : feedUrl = feedUrl ?? Uri.parse(ProjectLinks.appFeed),
       _cacheDir = cacheDir ?? getTemporaryDirectory,
       _now = now ?? DateTime.now {
    final cached = prefs.getString(_feedKey);
    if (cached == null) return;
    try {
      feed = AppFeed.parse(cached, this.feedUrl);
    } catch (_) {
      // 存的那份读不出来，等下次取新的。
    }
  }

  static const autoKey = 'app_news_auto_v1';
  static const _feedKey = 'app_news_feed_v1';
  static const _checkedKey = 'app_news_checked_at_v1';
  static const _readKey = 'app_news_read_v1';
  static const _skipKey = 'app_news_skipped_v1';
  static const _versionKey = 'app_news_last_version_v1';
  static const _updatedKey = 'app_news_updated_to_v1';
  static const _nextPackageKey = 'app_news_next_package_v1';
  static const _interval = Duration(hours: 20);
  static const _staleAfter = Duration(minutes: 10);

  final SharedPreferences prefs;
  final AppInfoService info;
  final Uri feedUrl;
  final Future<Directory> Function() _cacheDir;
  final DateTime Function() _now;

  AppFeed? feed;

  /// 现在装的版本；开发版是空的。
  String version = '';
  String _currentPackage = '';

  /// 下载到的更新如果是另一个包名（独立的新版 App），记下来。
  /// 它不会覆盖旧版，而是和旧版并存；装好后旧版用它打开新版并提示迁移数据。
  String? nextPackage;

  bool get isCrossPackage => nextPackage != null && nextPackage!.isNotEmpty;
  bool get newAppInstalled => step == UpdateStep.newAppInstalled;

  Future<void>? _loading;

  Future<void> load() => _loading ??= () async {
    final loaded = await info.load();
    version = loaded.version;
    _currentPackage = loaded.packageName;
    nextPackage = prefs.getString(_nextPackageKey);
    if (version.isEmpty) return;
    final last = prefs.getString(_versionKey);
    if (last != null && (compareVersions(version, last) ?? 0) > 0) await prefs.setString(_updatedKey, version);
    if (last != version) {
      await prefs.setString(_versionKey, version);
      unawaited(_cleanUp());
    }
    notifyListeners();
  }();

  // --- 检查 -----------------------------------------------------------------

  bool get auto => prefs.getBool(autoKey) ?? true;

  Future<void> setAuto(bool on) async {
    await prefs.setBool(autoKey, on);
    notifyListeners();
  }

  bool checking = false;

  /// 上次检查为什么没成；成了是空的。
  String checkError = '';

  DateTime? get checkedAt {
    final ms = prefs.getInt(_checkedKey);
    return ms == null ? null : DateTime.fromMillisecondsSinceEpoch(ms);
  }

  /// 打开 App 时调用。关了自动检查、今天查过、开发版都不联网。
  Future<void> onResumed() async {
    await load();
    if (step == UpdateStep.waitingPermission) {
      if (await info.canInstall()) return install();
      _go(UpdateStep.ready);
    }
    await _refreshNewAppInstalled();
    // 独立新版本已经装好：首页提醒迁移数据，不再重复提示下载。
    if (step == UpdateStep.newAppInstalled) return;
    final last = checkedAt;
    if (!auto || version.isEmpty) return;
    // 手机时间被往回拨过的，也算该查了。
    if (last != null && !last.isAfter(_now()) && _now().difference(last) < _interval) return;
    await check(quiet: true);
  }

  /// 独立新版本装好了没有；装好了就切到「已安装，去迁移」。
  Future<void> _refreshNewAppInstalled() async {
    final pkg = nextPackage;
    if (pkg == null || pkg.isEmpty) return;
    final installed = await info.isPackageInstalled(pkg);
    if (installed) {
      if (step != UpdateStep.newAppInstalled) _go(UpdateStep.newAppInstalled);
    } else if (step == UpdateStep.newAppInstalled) {
      _go(UpdateStep.idle);
    }
  }

  Future<bool> openNewApp() async {
    final pkg = nextPackage;
    if (pkg == null || pkg.isEmpty) return false;
    return info.openPackage(pkg);
  }

  Future<void>? _checking;

  /// [quiet] 是自动检查：连不上不留提示，也不去问 GitHub。
  Future<void> check({bool quiet = false}) => _checking ??= _check(quiet).whenComplete(() => _checking = null);

  Future<void> _check(bool quiet) async {
    checking = true;
    notifyListeners();
    try {
      await load();
      final text = await _get(feedUrl);
      final fresh = AppFeed.parse(text, feedUrl);
      // 第一次取到：以前的公告不算没看过的，只提醒最近一条。
      if (prefs.getStringList(_readKey) == null) {
        await prefs.setStringList(_readKey, [for (final n in fresh.notices.where((n) => n.isFor(version)).skip(1)) n.id]);
      }
      feed = fresh;
      _github = null;
      await prefs.setString(_feedKey, text);
      await prefs.setInt(_checkedKey, _now().millisecondsSinceEpoch);
      checkError = '';
    } catch (_) {
      if (!quiet) checkError = await _askGitHub() ? '' : '没连上，等会儿再试';
    } finally {
      checking = false;
      notifyListeners();
    }
  }

  /// 官网连不上时至少知道有没有新版本。
  AppRelease? _github;

  Future<bool> _askGitHub() async {
    try {
      _github = await info.latestRelease();
      return true;
    } catch (_) {
      return false;
    }
  }

  Future<String> _get(Uri url) async {
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 10);
    try {
      return await () async {
        final request = await client.getUrl(url);
        request.headers.set(HttpHeaders.userAgentHeader, 'orangooo');
        final response = await request.close();
        if (response.statusCode != HttpStatus.ok) throw HttpException('HTTP ${response.statusCode}');
        return utf8.decodeStream(response);
      }().timeout(const Duration(seconds: 20));
    } finally {
      client.close(force: true);
    }
  }

  // --- 新版本和公告 ------------------------------------------------------------

  /// 比现在新的版本，没有就是 null。
  AppRelease? get newer {
    final latest = _github ?? feed?.latest;
    return latest != null && latest.isNewerThan(version) ? latest : null;
  }

  /// 要在首页提醒的新版本：点过「这版不提醒」的不算。
  AppRelease? get toAnnounce => newer?.version == prefs.getString(_skipKey) ? null : newer;

  Future<void> skipNewer() async {
    if (newer case final r?) await prefs.setString(_skipKey, r.version);
    notifyListeners();
  }

  List<ReleaseNote> get changelog => feed?.changelog ?? const [];

  /// 新版本比现在多了哪些内容；隔了几个版本就都列出来。
  List<ReleaseNote> get newerNotes => [
    for (final n in changelog)
      if ((compareVersions(n.version, version) ?? 0) > 0) n,
  ];

  List<AppNotice> get notices => [
    for (final n in feed?.notices ?? const <AppNotice>[])
      if (n.isFor(version)) n,
  ];

  Set<String> get _read => {...?prefs.getStringList(_readKey)};
  List<AppNotice> get unread => [
    for (final n in notices)
      if (!_read.contains(n.id)) n,
  ];

  Future<void> markNoticesRead() async {
    if (unread.isEmpty) return;
    await prefs.setStringList(_readKey, {..._read, for (final n in notices) n.id}.toList());
    notifyListeners();
  }

  /// 刚更新到的版本，还没看过改了什么；看过或关掉后是 null。
  String? get updatedTo => prefs.getString(_updatedKey);

  Future<void> markUpdateSeen() async {
    if (updatedTo == null) return;
    await prefs.remove(_updatedKey);
    notifyListeners();
  }

  // --- 下载和安装 --------------------------------------------------------------

  UpdateStep step = UpdateStep.idle;
  double progress = 0;
  String failure = '';
  File? _package;
  HttpClient? _downloading;

  void _go(UpdateStep next, {String failure = ''}) {
    step = next;
    this.failure = failure;
    notifyListeners();
  }

  /// 下载新版本，核对后打开安装界面。下到一半断了，再点会接着下。
  Future<void> download() async {
    var release = newer;
    if (release == null || !release.hasPackage || step == UpdateStep.downloading) return;
    if (step == UpdateStep.newAppInstalled) return;
    progress = 0;
    _go(UpdateStep.downloading);
    final client = _downloading = HttpClient()..connectionTimeout = const Duration(seconds: 15);
    try {
      // 一天才自动查一次，记着的可能已经不是最新的：先问一声，直接下最新的。没问到就照原来的下。
      final last = checkedAt;
      if (last == null || _now().difference(last).abs() > _staleAfter) {
        await check(quiet: true);
        if (_downloading != client) return;
        if (newer case final latest? when latest.hasPackage) release = latest;
      }
      final dir = await _folder();
      final file = File(p.join(dir.path, 'orangooo-v${release.version}.apk'));
      if (!await _intact(file, release)) {
        final part = File('${file.path}.part');
        await _fetch(client, release, part);
        if (!await _intact(part, release)) {
          if (part.existsSync()) part.deleteSync();
          return _go(UpdateStep.failed, failure: '安装包没下完整，请重新下载');
        }
        part.renameSync(file.path);
      }
      _package = file;
      await _rememberPackage(file);
      _go(UpdateStep.ready);
    } catch (_) {
      if (_downloading != client) return; // 自己取消的。
      return _go(UpdateStep.failed, failure: '下载断了，再点会接着下');
    } finally {
      client.close(force: true);
      if (_downloading == client) _downloading = null;
    }
    // 人不在 App 里时不弹出来打断，回来再点安装。
    if (WidgetsBinding.instance.lifecycleState case null || AppLifecycleState.resumed) await install();
  }

  /// 记住下载到的 APK 是不是另一个包名（独立新版）。
  Future<void> _rememberPackage(File file) async {
    final inspected = await info.inspectPackage(file.path);
    final pkg = inspected?.packageName ?? '';
    if (pkg.isEmpty || _currentPackage.isEmpty) return;
    if (pkg == _currentPackage) {
      // 这次是普通更新，以前记下的独立新版不再算数。
      nextPackage = null;
      await prefs.remove(_nextPackageKey);
      return;
    }
    nextPackage = pkg;
    await prefs.setString(_nextPackageKey, pkg);
  }

  void cancelDownload() {
    final client = _downloading;
    if (client == null) return;
    _downloading = null;
    client.close(force: true);
    _go(UpdateStep.idle);
  }

  Future<void> install() async {
    final file = _package;
    if (file == null || !file.existsSync()) return _go(UpdateStep.failed, failure: '安装包不见了，请重新下载');
    switch (await info.installPackage(file.path)) {
      case InstallStart.started:
        _go(UpdateStep.ready);
      case InstallStart.needsPermission:
        _go(UpdateStep.waitingPermission);
      case InstallStart.failed:
        _go(UpdateStep.failed, failure: '没能打开安装界面，可以到官网下载');
    }
  }

  Future<Directory> _folder() async => Directory(p.join((await _cacheDir()).path, 'updates')).create(recursive: true);

  Future<bool> _intact(File file, AppRelease release) async =>
      file.existsSync() &&
      file.lengthSync() == release.size &&
      '${await sha256.bind(file.openRead()).first}' == release.sha256;

  Future<void> _fetch(HttpClient client, AppRelease release, File part) async {
    var have = part.existsSync() ? part.lengthSync() : 0;
    if (have >= release.size) {
      part.deleteSync();
      have = 0;
    }
    final request = await client.getUrl(Uri.parse(release.url));
    request.headers.set(HttpHeaders.userAgentHeader, 'orangooo');
    if (have > 0) request.headers.set(HttpHeaders.rangeHeader, 'bytes=$have-');
    final response = await request.close();
    final resumed = response.statusCode == HttpStatus.partialContent;
    if (!resumed && response.statusCode != HttpStatus.ok) throw HttpException('HTTP ${response.statusCode}');
    if (!resumed) have = 0;
    final out = await part.open(mode: resumed ? FileMode.append : FileMode.write);
    try {
      await for (final chunk in response.timeout(const Duration(seconds: 30))) {
        have += chunk.length;
        if (have > release.size) throw const HttpException('比说好的大');
        await out.writeFrom(chunk);
        final now = have / release.size;
        if (now - progress >= 0.01 || now == 1) {
          progress = now;
          notifyListeners();
        }
      }
    } finally {
      await out.close();
    }
  }

  /// 装好新版本后，下载的安装包没用了。
  Future<void> _cleanUp() async {
    try {
      final dir = Directory(p.join((await _cacheDir()).path, 'updates'));
      if (dir.existsSync()) await dir.delete(recursive: true);
    } catch (_) {
      // 在缓存目录里，系统也会清。
    }
  }
}

final appNewsProvider = Provider<AppNews>((ref) {
  final news = AppNews(prefs: ref.watch(sharedPreferencesProvider), info: ref.watch(appInfoServiceProvider));
  ref.onDispose(news.dispose);
  return news;
});
