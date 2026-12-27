import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

import '../../data/media/media_store.dart';
import 'frames.dart';

/// 补图片的先后顺序就是这里的顺序。
enum BlobPart {
  thumb(10 * 1024 * 1024),
  icon(5 * 1024 * 1024),
  original(maxBlobBytes);

  const BlobPart(this.maxBytes);
  final int maxBytes;

  static BlobPart? fromWire(Object? value) {
    for (final part in values) {
      if (part.name == value) return part;
    }
    return null;
  }
}

final RegExp _shaPattern = RegExp(r'^[0-9a-f]{64}$');
bool isSha256Hex(Object? value) => value is String && _shaPattern.hasMatch(value);

@immutable
class BlobKey {
  const BlobKey(this.sha256, this.part);

  /// 缩略图用的也是**原图**的 sha256。
  final String sha256;
  final BlobPart part;

  @override
  bool operator ==(Object other) =>
      other is BlobKey && other.sha256 == sha256 && other.part == part;
  @override
  int get hashCode => Object.hash(sha256, part);
}

/// 本账本引用到的图片。
class BlobReferences {
  const BlobReferences({this.attachments = const {}, this.icons = const {}});

  /// 附件原图 sha256 → 原图扩展名（带点）。
  final Map<String, String> attachments;
  final Set<String> icons;
}

/// 会话读写图片的地方。
abstract interface class BlobStore {
  /// 本账本引用到、本机还没有的图片，已按下载顺序排好。
  Future<List<BlobKey>> missing({required bool originals});

  /// 对方要的图片；本账本没引用、或本机没有时返回 null。
  Future<File?> open(BlobKey key);

  /// 上次没收完的部分；没有时 length 为 0。
  Future<PartialBlob> partial(BlobKey key);

  /// 校验通过后放到正式位置。
  Future<void> commit(BlobKey key, PartialBlob partial);
}

/// 没收完的图片，和它对应的内容摘要：对方的图变了就不能接着续。
class PartialBlob {
  PartialBlob(this.file, this._digestFile);

  final File file;
  final File _digestFile;

  Future<int> length() async => await file.exists() ? await file.length() : 0;
  Future<String?> digest() async =>
      await _digestFile.exists() ? (await _digestFile.readAsString()).trim() : null;

  Future<void> begin(String digest) async {
    await file.parent.create(recursive: true);
    await file.writeAsBytes(const [], flush: true);
    await _digestFile.writeAsString(digest, flush: true);
  }

  Future<void> discard() async {
    for (final f in [file, _digestFile]) {
      if (await f.exists()) await f.delete();
    }
  }
}

Future<String> digestOfFile(File file) async =>
    (await sha256.bind(file.openRead()).first).toString();

/// 按 [MediaStore] 的目录规则存取。路径只由校验过的 sha256 拼出。
class FileBlobStore implements BlobStore {
  FileBlobStore(this._media, {required this._references, this._lookup});

  final Future<BlobReferences> Function(BlobKey)? _lookup;
  Future<BlobReferences> _one(BlobKey key) => _lookup?.call(key) ?? _references();

  final MediaStore _media;

  /// 查账本库得到引用清单；由装配方提供，这里不直接碰数据库。
  final Future<BlobReferences> Function() _references;

  static final RegExp _extension = RegExp(r'^\.[a-z0-9]{1,5}$');

  String _path(BlobKey key, BlobReferences refs) => switch (key.part) {
        BlobPart.thumb => 'media/thumbs/${key.sha256}.jpg',
        BlobPart.icon => 'media/icons/${key.sha256}.png',
        BlobPart.original => 'media/originals/${key.sha256.substring(0, 2)}/${key.sha256}'
            '${_safeExtension(refs.attachments[key.sha256])}',
      };

  String _safeExtension(String? value) =>
      value != null && _extension.hasMatch(value) ? value : '.jpg';

  File _file(String relative) => File(p.join(_media.rootDir.path, relative));

  bool _referenced(BlobKey key, BlobReferences refs) => key.part == BlobPart.icon
      ? refs.icons.contains(key.sha256)
      : refs.attachments.containsKey(key.sha256);

  @override
  Future<List<BlobKey>> missing({required bool originals}) async {
    final refs = await _references();
    final wanted = [
      for (final sha in refs.attachments.keys) BlobKey(sha, BlobPart.thumb),
      for (final sha in refs.icons) BlobKey(sha, BlobPart.icon),
      if (originals)
        for (final sha in refs.attachments.keys) BlobKey(sha, BlobPart.original),
    ];
    final result = <BlobKey>[];
    for (final key in wanted) {
      if (isSha256Hex(key.sha256) && !await _file(_path(key, refs)).exists()) result.add(key);
    }
    return result;
  }

  @override
  Future<File?> open(BlobKey key) async {
    if (!isSha256Hex(key.sha256)) return null;
    final refs = await _one(key);
    if (!_referenced(key, refs)) return null;
    final file = _file(_path(key, refs));
    return await file.exists() ? file : null;
  }

  @override
  Future<PartialBlob> partial(BlobKey key) async {
    if (!isSha256Hex(key.sha256)) throw const FormatException('图片编号不正确');
    final base = p.join(_media.rootDir.path, 'p2p_partial', '${key.part.name}-${key.sha256}');
    return PartialBlob(File('$base.part'), File('$base.digest'));
  }

  @override
  Future<void> commit(BlobKey key, PartialBlob partial) async {
    final target = _file(_path(key, await _one(key)));
    await target.parent.create(recursive: true);
    await partial.file.rename(target.path);
    await partial.discard();
  }
}

/// 缩略图没有可比对的编号，至少确认它是图片。
bool looksLikeImage(Uint8List head) {
  bool starts(List<int> magic) =>
      head.length >= magic.length &&
      Iterable<int>.generate(magic.length).every((i) => head[i] == magic[i]);
  return starts(const [0xFF, 0xD8, 0xFF]) || // JPEG
      starts(const [0x89, 0x50, 0x4E, 0x47]) || // PNG
      starts(const [0x47, 0x49, 0x46, 0x38]) || // GIF
      starts(const [0x42, 0x4D]) || // BMP
      (head.length >= 12 && // WebP
          starts(const [0x52, 0x49, 0x46, 0x46]) &&
          head[8] == 0x57 &&
          head[9] == 0x45) ||
      (head.length >= 12 && // HEIC / AVIF
          head[4] == 0x66 &&
          head[5] == 0x74 &&
          head[6] == 0x79 &&
          head[7] == 0x70);
}
