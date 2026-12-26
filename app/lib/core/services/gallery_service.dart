import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import '../widgets/candy_widgets.dart';

/// 一张图对应手机相册里的哪一张。
class OriginalImage {
  const OriginalImage(this.id, {this.shot = false, this.also = const []});

  final int id;

  /// 用手机自带的截图截的；从相册选的、分享进来的是 false。
  final bool shot;

  /// 同一页先截的几张，被这张长图替掉了，移走时跟着一起。
  final List<int> also;

  static final RegExp _shot = RegExp(r'^s(\d+(?:-\d+)*)$');

  /// 草稿里存的样子：选的图是编号，系统截图是 `s43`，带着替掉的是 `s43-42`。
  static OriginalImage? fromJson(Object? raw) {
    if (raw is int) return OriginalImage(raw);
    final ids = _shot.firstMatch('$raw')?.group(1)?.split('-').map(int.parse).toList();
    return ids == null ? null : OriginalImage(ids.first, shot: true, also: ids.sublist(1));
  }

  Object toJson() => shot ? 's${[id, ...also].join('-')}' : id;

  @override
  bool operator ==(Object other) => other is OriginalImage && other.id == id;

  @override
  int get hashCode => id.hashCode;
}

/// 识别用的选图，以及存好后把相册里的原图移到回收站。
///
/// 选到的图是复制来的；原生侧认得出是相册里哪一张的，会把编号写在文件名里
/// （`…_m123.png`，系统截图是 `…_s123.png`），没写编号的（云相册、悬浮球截的图）就不给「移到回收站」。
class GalleryService {
  const GalleryService();

  static const MethodChannel _channel = MethodChannel('cn.rexding.chengtuan/file_picker');
  static final RegExp _original = RegExp(r'_(?:m(\d+)|(s\d+(?:-\d+)*))\.\w+$');

  /// 这张图是手机相册里的哪一张；不知道时返回 null。
  static OriginalImage? originalOf(String path) {
    final m = _original.firstMatch(p.basename(path));
    return OriginalImage.fromJson(m?.group(2) ?? int.tryParse(m?.group(1) ?? ''));
  }

  /// 打开系统的选图界面。没选返回空；手机没有这个界面时返回 null。
  Future<({List<String> paths, int skipped})?> pick({required int limit}) async {
    if (!Platform.isAndroid) return null;
    try {
      final r = await _channel.invokeMethod<Map<Object?, Object?>>('pickGalleryImages', limit);
      if (r == null) return null;
      return (paths: [...(r['paths'] as List).cast<String>()], skipped: r['skipped'] as int? ?? 0);
    } on PlatformException catch (e) {
      if (e.code == 'pick_failed') return null;
      rethrow;
    }
  }

  Future<bool> canTrash() async =>
      Platform.isAndroid && (await _channel.invokeMethod<bool>('canTrashOriginals') ?? false);

  /// 系统弹窗问过用户才会移；用户不同意返回 false。
  Future<bool> trash(List<int> ids) async =>
      await _channel.invokeMethod<bool>('trashOriginals', ids) ?? false;
}

final galleryServiceProvider = Provider<GalleryService>((ref) => const GalleryService());

/// 识别后的确认页上，「移到回收站」默认勾不勾。每台手机自己的设置，系统截图和自己选的图分开设。
abstract final class TrashOriginals {
  static const _key = 'trash_originals';

  static bool byDefault(SharedPreferences prefs) => prefs.getBool(_key) ?? false;

  static Future<void> setByDefault(SharedPreferences prefs, bool on) => prefs.setBool(_key, on);

  static const _shotsKey = 'trash_system_shots';

  /// 系统截图是为了记账才截的，记好就没用了，所以默认移走。
  static bool shotsByDefault(SharedPreferences prefs) => prefs.getBool(_shotsKey) ?? true;

  static Future<void> setShotsByDefault(SharedPreferences prefs, bool on) => prefs.setBool(_shotsKey, on);

  /// 要移走哪几张。[chosen] 是用户在这一页点的，没点过就各按各的默认，不会顺带移走自己选的图。
  static Set<int> pick(SharedPreferences prefs, Iterable<OriginalImage> all, bool? chosen) => {
    for (final o in all)
      if (chosen ?? (o.shot ? shotsByDefault(prefs) : byDefault(prefs))) ...[o.id, ...o.also],
  };

  /// 那一行勾没勾、写几张。没勾时写勾上以后会移走几张。
  static ({bool on, int count}) row(SharedPreferences prefs, Iterable<OriginalImage> all, bool? chosen) {
    final now = pick(prefs, all, chosen);
    return (on: now.isNotEmpty, count: (now.isEmpty ? pick(prefs, all, true) : now).length);
  }
}

/// 账已经存好、页面关掉之后调用；没做成也不影响记账，只提示一句。
Future<void> trashOriginals(GalleryService gallery, NavigatorState navigator, Iterable<int> ids) async {
  if (ids.isEmpty) return;
  try {
    await gallery.trash(ids.toSet().toList());
  } on PlatformException {
    if (navigator.mounted) showAppSnack(navigator.context, '账单已保存，相册里的原图没能移到回收站');
  }
}
