import 'package:flutter/services.dart' show AssetBundle, rootBundle;

import '../icons/icon_catalog.dart';
import '../utils/account_kind_ui.dart';

/// 启动时把所有内置 SVG 读进内存，之后同步取用。
///
/// 之前用 FutureBuilder 每次异步读取：即使 future 早已完成，第一帧仍是空白，
/// 列表滚动时每个新出现的图标都会闪一下。预加载后图标第一帧就能画出来。
class SvgAssetCache {
  SvgAssetCache._();

  static final Map<String, String> _raw = {};
  static final Map<String, Future<String>> _pending = {};

  static const List<String> brandAssets = [
    'assets/brand/logo_chengtuan.svg',
    'assets/brand/illustration_jar.svg',
    'assets/brand/tuji.svg',
  ];

  /// 在 runApp 之前调用；测试里也可以调用，让截图不缺图标。
  static Future<void> preload([AssetBundle? bundle]) async {
    final b = bundle ?? rootBundle;
    final assets = [...builtinIcons.map((i) => i.asset), ...brandAssets, ...accountKindAssets];
    await Future.wait(assets.map((a) async => _raw[a] = await b.loadString(a)));
  }

  /// 已预加载则同步返回，否则返回 null。
  static String? get(String asset) => _raw[asset];

  /// 未预加载时的兜底：异步加载并缓存。
  static Future<String> load(String asset) {
    final hit = _raw[asset];
    if (hit != null) return Future.value(hit);
    return _pending.putIfAbsent(asset, () async {
      final s = await rootBundle.loadString(asset);
      _raw[asset] = s;
      _pending.remove(asset);
      return s;
    });
  }
}
