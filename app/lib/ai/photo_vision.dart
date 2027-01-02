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
  const PhotoInsight({this.group, this.name, this.sticker});

  /// 大类，比如「饮品」；没把握时是 null。
  final String? group;

  /// 更具体的名称，比如「咖啡」；没把握时是 null。
  final String? name;

  /// 去掉背景的主体（PNG）；不适合做贴纸或抠不干净时是 null。
  final File? sticker;

  String get label => group == null ? '未分类' : [group, ?name].join(' · ');
}

/// 本机看照片：分类、去背景（Android，图片不出手机）。
///
/// 识别组件不一定在安装包里，没有时 [version] 是 null，什么都不做，界面照常显示原照片。
/// 结果放在系统缓存里，清掉了会在下次打开大图时重新看；不进账本、不同步、不备份。
class PhotoVision {
  PhotoVision({Future<Directory> Function()? cacheDir}) : _cacheDir = cacheDir ?? getApplicationCacheDirectory;

  static const channel = MethodChannel('cn.rexding.chengtuan/vision');

  final Future<Directory> Function() _cacheDir;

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
        'sticker': _sticker(dir, sha256).path,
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

  void dispose() => unawaited(_ready.close());

  File _record(Directory dir, String sha256) => File(p.join(dir.path, '$sha256.json'));
  File _sticker(Directory dir, String sha256) => File(p.join(dir.path, '$sha256.png'));

  Future<PhotoInsight?> _read(Directory dir, String sha256) async {
    try {
      final file = _record(dir, sha256);
      if (!await file.exists()) return null;
      final json = jsonDecode(await file.readAsString());
      if (json is! Map) return null;
      final sticker = json['sticker'] == true ? _sticker(dir, sha256) : null;
      // 系统清缓存可能只清掉一半。
      if (sticker != null && !await sticker.exists()) return null;
      return PhotoInsight(group: json['group'] as String?, name: json['name'] as String?, sticker: sticker);
    } on FormatException {
      return null;
    } on FileSystemException {
      return null;
    }
  }
}

final photoVisionProvider = Provider<PhotoVision>((ref) {
  final vision = PhotoVision();
  ref.onDispose(vision.dispose);
  return vision;
});

/// 列表里只读看过的结果，滚动时不会触发识别。
final photoInsightProvider = FutureProvider.family<PhotoInsight?, String>((ref, sha256) {
  final vision = ref.watch(photoVisionProvider);
  final ready = vision.ready.where((done) => done == sha256).listen((_) => ref.invalidateSelf());
  ref.onDispose(ready.cancel);
  return vision.cached(sha256);
});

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
