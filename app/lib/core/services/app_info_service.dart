import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

/// 项目在 GitHub 上的地址。自己改版发布时换成自己的仓库。
abstract final class ProjectLinks {
  static const _slug = 'rexding97/orangooo';
  static const repo = 'https://github.com/$_slug';
  static const releases = '$repo/releases';
  static const issues = '$repo/issues';
  static const changelog = '$repo/blob/main/CHANGELOG.md';
  static const guide = '$repo/blob/main/docs/how-it-works.md';
  static const privacy = '$repo/blob/main/docs/privacy.md';
  static const license = '$repo/blob/main/LICENSE';
  static const latestRelease = '$releases/latest';

  static const site = 'https://orangooo.rexding.cn';

  /// 官网上两个安装包各自的下载位置：新版，和从 v0.6.x 换过来要先装的旧版过渡包。
  static const siteDownload = '$site/#download';
  static const siteUpgrade = '$site/#upgrade';

  /// 官网上给 App 看的文件：最新版本、更新内容和公告，由 site/build.py 生成。
  /// 换包名以前的 App 读的是 app.json，那里永远指向过渡包；过渡包构建时也用它，免得跳过交接直接装新版。
  static const appFeed = String.fromEnvironment('APP_FEED_URL', defaultValue: '$site/orangooo.json');
}

class AppInfo {
  const AppInfo({this.version = '', this.build = '', this.packageName = ''});

  final String version;
  final String build;
  final String packageName;

  String get versionLabel => version.isEmpty ? '开发版' : 'v$version';
  String get fullLabel => build.isEmpty ? versionLabel : '$versionLabel（$build）';
}

class AppPackageInfo {
  const AppPackageInfo({
    required this.packageName,
    this.version = '',
    this.build = '',
  });

  final String packageName;
  final String version;
  final String build;
}

class AppRelease {
  const AppRelease({required this.version, required this.url, this.date = '', this.size = 0, this.sha256 = ''});

  final String version;

  /// 有 [sha256] 时是安装包，没有时是下载页面。
  final String url;
  final String date;
  final int size;
  final String sha256;

  /// 能在 App 里下载；GitHub 上查到的只有版本号，要用浏览器打开。
  bool get hasPackage => size > 0 && sha256.length == 64;

  String get sizeLabel => '${(size / 1e6).round()} MB';

  /// 从「最新版本」网页的跳转地址里读版本号；还没有发布过时，它跳到发布列表，返回 null。
  static AppRelease? fromRedirect(String location) {
    if (location == ProjectLinks.releases) return null;
    const prefix = '${ProjectLinks.releases}/tag/';
    if (!location.startsWith(prefix)) throw FormatException('认不出的发布地址', location);
    final tag = Uri.decodeComponent(location.substring(prefix.length));
    return AppRelease(version: tag.replaceFirst(RegExp('^[vV]'), ''), url: location);
  }

  bool isNewerThan(String current) => (compareVersions(version, current) ?? 0) > 0;
}

/// 大于 0 是 [a] 更新；有一个认不出来就返回 null。
int? compareVersions(String a, String b) {
  List<int>? parts(String v) {
    final m = RegExp(r'^(\d+)\.(\d+)\.(\d+)').firstMatch(v);
    return m == null ? null : [for (var i = 1; i <= 3; i++) int.parse(m.group(i)!)];
  }

  final x = parts(a), y = parts(b);
  if (x == null || y == null) return null;
  for (var i = 0; i < 3; i++) {
    if (x[i] != y[i]) return x[i] - y[i];
  }
  return 0;
}

enum InstallStart {
  started,

  /// 要先在系统设置里允许橙团记账安装应用，已经带用户过去了。
  needsPermission,
  failed,
}

/// 桌面图标。装在安装包里的几个，和 AndroidManifest、LauncherIcon.kt 对应。
enum LauncherIcon {
  standard('default', '默认'),
  night('night', '夜里'),
  line('line', '线条'),
  book('book', '账本');

  const LauncherIcon(this.id, this.label);
  final String id;
  final String label;
  String get asset => 'assets/launcher/$id.png';
}

class AppInfoService {
  const AppInfoService();

  static const _channel = MethodChannel('cn.rexding.chengtuan/app_info');

  Future<AppInfo> load() async {
    try {
      final info = await _channel.invokeMapMethod<String, String>('getAppInfo');
      return AppInfo(
        version: info?['version'] ?? '',
        build: info?['build'] ?? '',
        packageName: info?['package'] ?? '',
      );
    } on MissingPluginException {
      return const AppInfo();
    } on PlatformException {
      return const AppInfo();
    }
  }

  /// 用浏览器打开网页；手机上没有浏览器时返回 false。
  Future<bool> openUrl(String url) async {
    try {
      return await _channel.invokeMethod<bool>('openUrl', url) ?? false;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }

  /// 桌面上现在是哪个图标；不能换的平台返回 null。
  Future<LauncherIcon?> launcherIcon() => _launcher('getLauncherIcon');

  /// 返回实际换成的那个。
  Future<LauncherIcon?> setLauncherIcon(LauncherIcon icon) => _launcher('setLauncherIcon', icon.id);

  Future<LauncherIcon?> _launcher(String method, [String? icon]) async {
    try {
      final id = await _channel.invokeMethod<String>(method, icon);
      return LauncherIcon.values.where((i) => i.id == id).firstOrNull;
    } on MissingPluginException {
      return null;
    } on PlatformException {
      return null;
    }
  }

  /// 把 [asset] 存进系统相册；Android 9 及更早、没有原生实现或保存失败时返回 false。
  Future<bool> saveImageToAlbum(String asset, String fileName) async {
    try {
      final data = await rootBundle.load(asset);
      return await _channel.invokeMethod<bool>('saveImageToAlbum', {
            'name': fileName,
            'bytes': data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes),
          }) ??
          false;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }

  /// 打开系统的安装界面；装不装由用户在那里决定。
  Future<InstallStart> installPackage(String path) async {
    try {
      final r = await _channel.invokeMethod<String>('installPackage', path);
      return InstallStart.values.asNameMap()[r] ?? InstallStart.failed;
    } on MissingPluginException {
      return InstallStart.failed;
    } on PlatformException {
      return InstallStart.failed;
    }
  }

  /// 系统允不允许橙团记账安装应用。
  Future<bool> canInstall() async {
    try {
      return await _channel.invokeMethod<bool>('canInstall') ?? false;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }

  /// 看一个安装包文件自己的包名和版本，不安装也不改当前版本。
  Future<AppPackageInfo?> inspectPackage(String path) async {
    try {
      final info = await _channel.invokeMapMethod<String, String>(
        'inspectPackage',
        path,
      );
      final package = info?['package'] ?? '';
      if (package.isEmpty) return null;
      return AppPackageInfo(
        packageName: package,
        version: info?['version'] ?? '',
        build: info?['build'] ?? '',
      );
    } on MissingPluginException {
      return null;
    } on PlatformException {
      return null;
    }
  }

  Future<bool> isPackageInstalled(String packageName) async {
    try {
      return await _channel.invokeMethod<bool>(
            'isPackageInstalled',
            packageName,
          ) ??
          false;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }

  Future<bool> openPackage(String packageName) async {
    try {
      return await _channel.invokeMethod<bool>('openPackage', packageName) ??
          false;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }

  /// 装好的新版有没有叫我们打开迁移页；取过一次就清掉。
  Future<bool> takeMigrationRequest() async {
    try {
      return await _channel.invokeMethod<bool>('takeMigrationRequest') ?? false;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }

  /// 手机上有没有能接收迁移包的新版；传了 [packageName] 就只看它。
  Future<bool> canReceiveMigration([String? packageName]) async {
    try {
      return await _channel.invokeMethod<bool>('canReceiveMigration', packageName) ?? false;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }

  /// 把迁移包交给新版，不会出现在普通的分享列表里。
  Future<bool> sendMigration({required String path, String? packageName}) async {
    try {
      return await _channel.invokeMethod<bool>('sendMigration', {
            'path': path,
            if (packageName != null && packageName.isNotEmpty) 'package': packageName,
          }) ??
          false;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }

  /// 查 GitHub 上最新的正式版本，还没有发布过时返回 null。只在用户点「检查更新」、又连不上官网时用。
  Future<AppRelease?> latestRelease() async {
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 10);
    try {
      return await _fetchLatest(client).timeout(const Duration(seconds: 15));
    } finally {
      client.close(force: true);
    }
  }

  /// 用网页跳转而不是 GitHub API：API 按网络出口限次数，走代理或共用网络时经常查不到。
  Future<AppRelease?> _fetchLatest(HttpClient client) async {
    final request = await client.headUrl(Uri.parse(ProjectLinks.latestRelease));
    request.followRedirects = false;
    request.headers.set(HttpHeaders.userAgentHeader, 'orangooo');
    final response = await request.close();
    await response.drain<void>();
    final location = response.headers.value(HttpHeaders.locationHeader);
    if (!response.isRedirect || location == null) {
      throw HttpException('HTTP ${response.statusCode}');
    }
    return AppRelease.fromRedirect(location);
  }
}

final appInfoServiceProvider = Provider<AppInfoService>((ref) => const AppInfoService());

/// 能接收迁移包的新版装好了没有；每次进「我的」重新看一遍。
final migrationReadyProvider = FutureProvider.autoDispose<bool>(
  (ref) => ref.watch(appInfoServiceProvider).canReceiveMigration(),
);

final appInfoProvider = FutureProvider<AppInfo>((ref) => ref.watch(appInfoServiceProvider).load());

/// 桌面图标；换过以后 invalidate。
final launcherIconProvider = FutureProvider<LauncherIcon?>((ref) => ref.watch(appInfoServiceProvider).launcherIcon());

/// 旧版只交给新版一个有临时读权限的文件。选择导入前不写账本。
abstract final class LegacyHandoff {
  static const _channel = MethodChannel('cn.rexding.chengtuan/app_info');

  static Future<bool> _request(String action) async {
    if (!Platform.isAndroid) return false;
    try {
      return await _channel.invokeMethod<bool>(action) ?? false;
    } on PlatformException {
      return false;
    } on MissingPluginException {
      return false;
    }
  }

  static Future<bool> openOldApp() => _request('openLegacyMigration');
  static Future<bool> pending() => _request('hasIncomingMigration');

  static Future<String?> takeFile() async {
    if (!Platform.isAndroid) return null;
    final file = await _channel.invokeMapMethod<String, String>('takeIncomingMigration');
    return file?['path'];
  }
}

final legacyInstalledProvider = FutureProvider.autoDispose<bool>((ref) async {
  if (!Platform.isAndroid) return false;
  return ref.watch(appInfoServiceProvider).isPackageInstalled('cn.rexding.tuantuan');
});
