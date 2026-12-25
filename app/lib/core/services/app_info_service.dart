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
}

class AppInfo {
  const AppInfo({this.version = '', this.build = ''});

  final String version;
  final String build;

  String get versionLabel => version.isEmpty ? '开发版' : 'v$version';
  String get fullLabel => build.isEmpty ? versionLabel : '$versionLabel（$build）';
}

class AppRelease {
  const AppRelease({required this.version, required this.url});

  final String version;
  final String url;

  /// 从「最新版本」网页的跳转地址里读版本号；还没有发布过时，它跳到发布列表，返回 null。
  static AppRelease? fromRedirect(String location) {
    if (location == ProjectLinks.releases) return null;
    const prefix = '${ProjectLinks.releases}/tag/';
    if (!location.startsWith(prefix)) throw FormatException('认不出的发布地址', location);
    final tag = Uri.decodeComponent(location.substring(prefix.length));
    return AppRelease(version: tag.replaceFirst(RegExp('^[vV]'), ''), url: location);
  }

  bool isNewerThan(String current) {
    final a = _parts(version), b = _parts(current);
    if (a == null || b == null) return false;
    for (var i = 0; i < 3; i++) {
      if (a[i] != b[i]) return a[i] > b[i];
    }
    return false;
  }

  static List<int>? _parts(String v) {
    final m = RegExp(r'^(\d+)\.(\d+)\.(\d+)').firstMatch(v);
    return m == null ? null : [for (var i = 1; i <= 3; i++) int.parse(m.group(i)!)];
  }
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
      return AppInfo(version: info?['version'] ?? '', build: info?['build'] ?? '');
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

  /// 查 GitHub 上最新的正式版本，还没有发布过时返回 null。只在用户点「检查更新」时调用。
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

final appInfoProvider = FutureProvider<AppInfo>((ref) => ref.watch(appInfoServiceProvider).load());

/// 桌面图标；换过以后 invalidate。
final launcherIconProvider = FutureProvider<LauncherIcon?>((ref) => ref.watch(appInfoServiceProvider).launcherIcon());
