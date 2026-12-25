import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import '../widgets/candy_widgets.dart';

/// 识别用的选图，以及存好后把相册里的原图移到回收站。
///
/// 选到的图是复制来的；原生侧认得出是相册里哪一张的，会把编号写在文件名里（`…_m123.png`），
/// 没写编号的（云相册、悬浮球截的图）就不给「移到回收站」。
class GalleryService {
  const GalleryService();

  static const MethodChannel _channel = MethodChannel('cn.rexding.chengtuan/file_picker');
  static final RegExp _original = RegExp(r'_m(\d+)\.\w+$');

  /// 这张图在手机相册里的编号；不知道是哪一张时返回 null。
  static int? originalOf(String path) =>
      int.tryParse(_original.firstMatch(p.basename(path))?.group(1) ?? '');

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

/// 识别后的确认页上，「移到回收站」默认勾不勾。每台手机自己的设置。
abstract final class TrashOriginals {
  static const _key = 'trash_originals';

  static bool byDefault(SharedPreferences prefs) => prefs.getBool(_key) ?? false;

  static Future<void> setByDefault(SharedPreferences prefs, bool on) => prefs.setBool(_key, on);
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
