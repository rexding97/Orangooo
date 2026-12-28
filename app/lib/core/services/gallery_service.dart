import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import '../theme/app_colors.dart';
import '../theme/app_tints.dart';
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

  /// 移到回收站时系统还弹不弹窗问。
  Future<SilentTrash> getSilentTrash() async =>
      Platform.isAndroid ? SilentTrash.of(await _channel.invokeMethod<String>('getSilentTrash')) : SilentTrash.none;

  /// 打开系统的「媒体管理」权限页，回来时告诉打开了没有。
  Future<SilentTrash> askSilentTrash() async =>
      SilentTrash.of(await _channel.invokeMethod<String>('askSilentTrash'));

  /// 有「媒体管理」权限的直接移走，没有的由系统弹窗问；用户不同意返回 false。
  Future<bool> trash(List<int> ids) async =>
      await _channel.invokeMethod<bool>('trashOriginals', ids) ?? false;
}

final galleryServiceProvider = Provider<GalleryService>((ref) => const GalleryService());

/// [on] 直接移走；[off] 每次弹窗，可以去打开权限；[none] 这台手机或现在的权限做不到。
enum SilentTrash {
  on,
  off,
  none;

  static SilentTrash of(String? name) => values.asNameMap()[name] ?? none;
}

/// 识别后的确认页上，「移到回收站」默认勾不勾。每台手机自己的设置，系统截图和自己选的图分开设。
abstract final class TrashOriginals {
  static const _key = 'trash_originals';

  static bool byDefault(SharedPreferences prefs) => prefs.getBool(_key) ?? false;

  static Future<void> setByDefault(SharedPreferences prefs, bool on) => prefs.setBool(_key, on);

  static const _shotsKey = 'trash_system_shots';

  /// 系统截图是为了记账才截的，记好就没用了，所以默认移走。
  static bool shotsByDefault(SharedPreferences prefs) => prefs.getBool(_shotsKey) ?? true;

  static Future<void> setShotsByDefault(SharedPreferences prefs, bool on) => prefs.setBool(_shotsKey, on);

  static const _askedKey = 'trash_silent_asked';

  static bool _askedSilent(SharedPreferences prefs) => prefs.getBool(_askedKey) ?? false;

  /// 正在移的那一次；要退回别的应用时先等它，不然系统的弹窗会跟着一起被收到后台。
  static Future<void> running = Future.value();

  /// 头一次要删截图时说清楚，带用户去打开「不再弹窗」；只问一次，以后在设置里改。
  static Future<void> offerSilent(GalleryService gallery, NavigatorState navigator, SharedPreferences prefs) async {
    if (_askedSilent(prefs) || !navigator.mounted || await gallery.getSilentTrash() != SilentTrash.off) return;
    if (!navigator.mounted) return;
    await prefs.setBool(_askedKey, true);
    if (!navigator.mounted) return;
    final c = navigator.context.colors;
    final go = await showDialog<bool>(
      context: navigator.context,
      builder: (ctx) => AlertDialog(
        backgroundColor: c.surface,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
        title: Text('打了勾就直接删，不再问', style: TextStyle(fontSize: 17, fontWeight: FontWeight.w800, color: c.text)),
        content: Text(
          '安卓规定要你先允许一次：在下一个页面打开「媒体管理」，以后记好账，截图直接移到相册回收站，不再弹窗。\n\n'
          '只会移走你打了勾的，一般 30 天内能从回收站找回。',
          style: TextStyle(fontSize: 13, height: 1.6, color: c.text2),
        ),
        actions: [
          TextButton(
            key: const ValueKey('silent-trash-later'),
            onPressed: () => Navigator.of(ctx).pop(false),
            child: Text('每次都问我', style: TextStyle(color: c.text2)),
          ),
          TextButton(
            key: const ValueKey('silent-trash-go'),
            onPressed: () => Navigator.of(ctx).pop(true),
            child: Text('去打开', style: TextStyle(color: c.pInk, fontWeight: FontWeight.w800)),
          ),
        ],
      ),
    );
    if (go == true) await gallery.askSilentTrash();
  }

  /// 要移走哪几张。[chosen] 是用户在这一页点的，没点过就各按各的默认，不会顺带移走自己选的图。
  static Set<int> pick(SharedPreferences prefs, Iterable<OriginalImage> all, bool? chosen) => {
    for (final o in all)
      if (chosen ?? (o.shot ? shotsByDefault(prefs) : byDefault(prefs))) ...[o.id, ...o.also],
  };

  static const _laterKey = 'trash_later';

  /// 在悬浮卡片上直接记下的：系统只让有界面的时候移，先记着，下次打开 App 再移。
  static Future<void> later(SharedPreferences prefs, Set<int> ids) async {
    if (ids.isEmpty) return;
    await prefs.setStringList(_laterKey, {...?prefs.getStringList(_laterKey), for (final id in ids) '$id'}.toList());
  }

  /// 把上次记着的一起移走。先清掉再移：用户在系统弹窗里不同意，以后就不再问这几张。
  static Future<void> flushLater(GalleryService gallery, NavigatorState navigator, SharedPreferences prefs) async {
    final ids = [for (final id in prefs.getStringList(_laterKey) ?? const <String>[]) ?int.tryParse(id)];
    if (ids.isEmpty) return;
    await prefs.remove(_laterKey);
    await trashOriginals(gallery, navigator, prefs, ids);
  }

  /// 那一行勾没勾、写几张。没勾时写勾上以后会移走几张。
  static ({bool on, int count}) row(SharedPreferences prefs, Iterable<OriginalImage> all, bool? chosen) {
    final now = pick(prefs, all, chosen);
    return (on: now.isNotEmpty, count: (now.isEmpty ? pick(prefs, all, true) : now).length);
  }
}

/// 账已经存好、页面关掉之后调用；没做成也不影响记账，只提示一句。
Future<void> trashOriginals(GalleryService gallery, NavigatorState navigator, SharedPreferences prefs, Iterable<int> ids) =>
    TrashOriginals.running = _trash(gallery, navigator, prefs, ids);

Future<void> _trash(GalleryService gallery, NavigatorState navigator, SharedPreferences prefs, Iterable<int> ids) async {
  if (ids.isEmpty) return;
  try {
    await TrashOriginals.offerSilent(gallery, navigator, prefs);
  } on PlatformException {
    // 打不开系统设置：照旧每次弹窗。
  }
  try {
    await gallery.trash(ids.toSet().toList());
  } on PlatformException {
    if (navigator.mounted) showAppSnack(navigator.context, '账单已保存，相册里的原图没能移到回收站');
  }
}
