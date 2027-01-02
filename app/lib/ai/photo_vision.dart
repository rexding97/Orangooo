import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../core/theme/theme_controller.dart';

/// 一张照片在本机看出来的内容。
class PhotoInsight {
  const PhotoInsight({this.group, this.name, this.sticker, this.mask});

  /// 大类，比如「饮品」；没把握时是 null。
  final String? group;

  /// 更具体的名称，比如「咖啡」；没把握时是 null。
  final String? name;

  /// 去掉背景的主体（PNG）；不适合做贴纸或抠不干净时是 null。
  final File? sticker;

  /// 抠出 [sticker] 用的蒙版：白图，透明度是保留多少，和转正后的照片对齐。有贴纸就有它。
  final File? mask;

  String get label => group == null ? '未分类' : [group, ?name].join(' · ');
}

/// 贴纸的边框。
class StickerStyle {
  const StickerStyle({this.edge = 1 / 60, this.color = 0xFFFFFFFF, this.shadow = true});

  /// 再粗，小图上就只剩边了。
  static const maxEdge = 0.06;

  /// 边的粗细，按贴纸长边的比例算；0 就是不描边。
  final double edge;
  final int color;
  final bool shadow;

  StickerStyle copyWith({double? edge, int? color, bool? shadow}) =>
      StickerStyle(edge: edge ?? this.edge, color: color ?? this.color, shadow: shadow ?? this.shadow);

  Map<String, Object> toJson() => {'edge': edge, 'color': color, 'shadow': shadow};

  static StickerStyle fromJson(Object? json) => switch (json) {
    {'edge': final num edge, 'color': final int color, 'shadow': final bool shadow} =>
      StickerStyle(edge: edge.toDouble().clamp(0, maxEdge), color: color, shadow: shadow),
    _ => const StickerStyle(),
  };

  @override
  bool operator ==(Object other) =>
      other is StickerStyle && other.edge == edge && other.color == color && other.shadow == shadow;

  @override
  int get hashCode => Object.hash(edge, color, shadow);
}

/// 本机看照片：分类、去背景（Android，图片不出手机）。
///
/// 识别组件不一定在安装包里，没有时 [version] 是 null，什么都不做，界面照常显示原照片。
/// 自动的结果放在系统缓存里，清掉了会在下次打开大图时重新看；不进账本、不同步、不备份。
/// 手动改过的贴纸不在这里，见 StickerStore。
class PhotoVision {
  PhotoVision({Future<Directory> Function()? cacheDir, StickerStyle Function()? style})
    : _cacheDir = cacheDir ?? getApplicationCacheDirectory,
      _style = style ?? StickerStyle.new;

  static const channel = MethodChannel('cn.rexding.chengtuan/vision');

  final Future<Directory> Function() _cacheDir;

  /// 自动做贴纸时用的边框。
  final StickerStyle Function() _style;

  /// 安装包里有没有识别组件。
  Future<bool> get available async => await _dir != null;

  /// 刚有了新结果的照片（内容摘要）。
  Stream<String> get ready => _ready.stream;
  final _ready = StreamController<String>.broadcast();

  final _running = <String, Future<PhotoInsight?>>{};

  late final Future<Directory?> _dir = _open();

  Future<Directory?> _open() async {
    final String? version;
    try {
      version = await channel.invokeMethod<String>('version');
    } on MissingPluginException {
      return null;
    }
    if (version == null) return null;
    final root = Directory(p.join((await _cacheDir()).path, 'photo_vision'));
    final dir = Directory(p.join(root.path, version));
    await dir.create(recursive: true);
    // 换了识别组件，旧结果不再算数。
    await for (final old in root.list()) {
      if (old.path != dir.path) await old.delete(recursive: true);
    }
    return dir;
  }

  /// 以前看过的结果；没看过返回 null，不会现去看。
  Future<PhotoInsight?> cached(String sha256) async {
    final dir = await _dir;
    return dir == null || sha256.isEmpty ? null : _read(dir, sha256);
  }

  /// 看过就直接给结果，没看过现在看。看不了返回 null，不影响照片本身。
  Future<PhotoInsight?> analyze(File photo, String sha256) =>
      _running[sha256] ??= _analyze(photo, sha256).whenComplete(() {
        // 用大括号：直接返回 remove 的结果，就成了自己等自己。
        _running.remove(sha256);
      });

  Future<PhotoInsight?> _analyze(File photo, String sha256) async {
    try {
      final dir = await _dir;
      if (dir == null || sha256.isEmpty) return null;
      final known = await _read(dir, sha256);
      if (known != null) return known;
      if (!await photo.exists()) return null;
      final raw = await channel.invokeMapMethod<String, Object?>('analyze', {
        'path': photo.path,
        'mask': _mask(dir, sha256).path,
        'sticker': _sticker(dir, sha256).path,
        ..._style().toJson(),
      });
      if (raw == null) return null;
      // 贴纸先存好，最后才写这份记录：有记录就说明结果是完整的。
      await _record(dir, sha256).writeAsString(jsonEncode(raw), flush: true);
      if (!_ready.isClosed) _ready.add(sha256);
      return await _read(dir, sha256);
    } on PlatformException {
      return null;
    } on FileSystemException {
      return null;
    }
  }

  /// 不看是什么，直接抠主体，蒙版写到 [mask]。没找到主体或出错返回 false。
  Future<bool> cutout(File photo, File mask) => _ask('cutout', {'path': photo.path, 'mask': mask.path});

  /// 按蒙版和边框画贴纸，写到 [sticker]。蒙版里什么都没留或出错返回 false。
  Future<bool> drawSticker(File photo, File mask, File sticker, StickerStyle style) =>
      _ask('draw', {'path': photo.path, 'mask': mask.path, 'sticker': sticker.path, ...style.toJson()});

  Future<bool> _ask(String method, Map<String, Object> args) async {
    try {
      return await channel.invokeMethod<bool>(method, args) ?? false;
    } on PlatformException {
      return false;
    } on MissingPluginException {
      return false;
    }
  }

  void dispose() => unawaited(_ready.close());

  File _record(Directory dir, String sha256) => File(p.join(dir.path, '$sha256.json'));
  File _mask(Directory dir, String sha256) => File(p.join(dir.path, '$sha256.mask.png'));
  File _sticker(Directory dir, String sha256) => File(p.join(dir.path, '$sha256.png'));

  Future<PhotoInsight?> _read(Directory dir, String sha256) async {
    try {
      final file = _record(dir, sha256);
      if (!await file.exists()) return null;
      final json = jsonDecode(await file.readAsString());
      if (json is! Map) return null;
      final has = json['sticker'] == true;
      final sticker = has ? _sticker(dir, sha256) : null;
      final mask = has ? _mask(dir, sha256) : null;
      // 系统清缓存可能只清掉一半。
      if (has && !(await sticker!.exists() && await mask!.exists())) return null;
      return PhotoInsight(
        group: json['group'] as String?, name: json['name'] as String?, sticker: sticker, mask: mask);
    } on FormatException {
      return null;
    } on FileSystemException {
      return null;
    }
  }
}

final photoVisionProvider = Provider<PhotoVision>((ref) {
  final vision = PhotoVision(style: () => ref.read(stickerStyleProvider));
  ref.onDispose(vision.dispose);
  return vision;
});

final _availableProvider = FutureProvider<bool>((ref) => ref.watch(photoVisionProvider).available);

/// 安装包里有没有识别组件；还没查完时先当没有。
final hasVisionProvider = Provider<bool>((ref) => ref.watch(_availableProvider).value ?? false);

/// 列表里只读看过的结果，滚动时不会触发识别。
final photoInsightProvider = FutureProvider.family<PhotoInsight?, String>((ref, sha256) {
  final vision = ref.watch(photoVisionProvider);
  final ready = vision.ready.where((done) => done == sha256).listen((_) => ref.invalidateSelf());
  ref.onDispose(ready.cancel);
  return vision.cached(sha256);
});

/// 上次选的边框，新照片自动做贴纸时沿用。只记在这部手机上，按账本分开。
final stickerStyleProvider = NotifierProvider<LastStickerStyle, StickerStyle>(LastStickerStyle.new);

class LastStickerStyle extends Notifier<StickerStyle> {
  static const _key = 'sticker_style';

  @override
  StickerStyle build() {
    try {
      return StickerStyle.fromJson(jsonDecode(ref.watch(sharedPreferencesProvider).getString(_key) ?? 'null'));
    } on FormatException {
      return const StickerStyle();
    }
  }

  void set(StickerStyle style) {
    state = style;
    unawaited(ref.read(sharedPreferencesProvider).setString(_key, jsonEncode(style.toJson())));
  }
}

/// 在时光里仍然显示原照片的图（按内容摘要）。只记在这部手机上，按账本分开。
final keepPhotoProvider = NotifierProvider<KeepPhoto, Set<String>>(KeepPhoto.new);

class KeepPhoto extends Notifier<Set<String>> {
  static const _key = 'photo_vision_keep_photo';

  @override
  Set<String> build() => {...?ref.watch(sharedPreferencesProvider).getStringList(_key)};

  void set(String sha256, {required bool keep}) {
    state = keep ? {...state, sha256} : ({...state}..remove(sha256));
    unawaited(ref.read(sharedPreferencesProvider).setStringList(_key, [...state]));
  }
}
