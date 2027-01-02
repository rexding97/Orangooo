import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;

import '../../ai/photo_vision.dart';
import '../../data/ledgers/ledger_storage.dart';
import '../../data/media/media_store.dart';
import '../../data/providers.dart';

/// 一枚手动改过的贴纸：蒙版留着，以后还能接着改。
class EditedSticker {
  const EditedSticker({required this.mask, required this.sticker, required this.style});

  final File mask;
  final File sticker;
  final StickerStyle style;
}

/// 手动改过的贴纸，按照片内容摘要存在账本自己的目录里。
///
/// 和自动的结果不同，这些重算不出来，所以不放系统缓存。只在这部手机上，不同步、不备份。
class StickerStore {
  StickerStore(MediaStore media) : _dir = Directory(p.join(media.rootDir.path, stickersFolder));

  final Directory _dir;

  /// 刚改过的照片（内容摘要）。
  Stream<String> get changed => _changed.stream;
  final _changed = StreamController<String>.broadcast();

  File _record(String sha256) => File(p.join(_dir.path, '$sha256.json'));

  Future<EditedSticker?> read(String sha256) async {
    if (sha256.isEmpty) return null;
    try {
      final record = _record(sha256);
      if (!await record.exists()) return null;
      final json = jsonDecode(await record.readAsString());
      if (json case {'mask': final String mask, 'sticker': final String sticker}) {
        final edited = EditedSticker(
          mask: File(p.join(_dir.path, p.basename(mask))),
          sticker: File(p.join(_dir.path, p.basename(sticker))),
          style: StickerStyle.fromJson(json['style']),
        );
        if (await edited.mask.exists() && await edited.sticker.exists()) return edited;
      }
    } on FormatException {
      // 记录坏了就当没改过，回到自动的结果。
    } on FileSystemException {
      // 同上。
    }
    return null;
  }

  /// 每次换新文件名：图片缓存只认路径，沿用旧名会一直画旧图。记录最后写，写到一半旧的仍然可用。
  Future<void> save(String sha256, EditedSticker edited) async {
    final old = await read(sha256);
    final stamp = DateTime.now().microsecondsSinceEpoch;
    final mask = File(p.join(_dir.path, '$sha256-$stamp.mask.png'));
    final sticker = File(p.join(_dir.path, '$sha256-$stamp.png'));
    await MediaStore.writeFile(mask, await edited.mask.readAsBytes());
    await MediaStore.writeFile(sticker, await edited.sticker.readAsBytes());
    await MediaStore.writeFile(_record(sha256), utf8.encode(jsonEncode({
      'mask': p.basename(mask.path), 'sticker': p.basename(sticker.path), 'style': edited.style.toJson(),
    })));
    if (!_changed.isClosed) _changed.add(sha256);
    for (final file in [?old?.mask, ?old?.sticker]) {
      try {
        await file.delete();
      } on FileSystemException {
        // 多占一点地方，不影响显示。
      }
    }
  }

  void dispose() => unawaited(_changed.close());
}

final stickerStoreProvider = Provider<StickerStore>((ref) {
  final store = StickerStore(ref.watch(mediaStoreProvider));
  ref.onDispose(store.dispose);
  return store;
});

final editedStickerProvider = FutureProvider.family<EditedSticker?, String>((ref, sha256) {
  final store = ref.watch(stickerStoreProvider);
  final changed = store.changed.where((done) => done == sha256).listen((_) => ref.invalidateSelf());
  ref.onDispose(changed.cancel);
  return store.read(sha256);
});

/// 这张照片在时光里显示的贴纸：先用手动改过的，再用自动的；选了显示照片或没有贴纸时是 null。
final shownStickerProvider = Provider.family<File?, String>((ref, sha256) {
  if (ref.watch(keepPhotoProvider).contains(sha256)) return null;
  final edited = ref.watch(editedStickerProvider(sha256));
  // 还没查完有没有改过，先别闪一下自动的。
  if (edited.isLoading && !edited.hasValue) return null;
  return edited.value?.sticker ?? ref.watch(photoInsightProvider(sha256)).value?.sticker;
});
