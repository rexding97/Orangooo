import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter_image_compress/flutter_image_compress.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import 'fit_image.dart';

/// 已落盘的图片信息。路径均为相对 [MediaStore.rootDir] 的相对路径。
class StoredMedia {
  const StoredMedia({
    required this.sha256,
    required this.originalPath,
    required this.thumbPath,
    required this.width,
    required this.height,
    this.kind = 'other',
  });

  final String sha256;
  final String originalPath;
  final String thumbPath;
  final int? width;
  final int? height;
  final String kind;
}

/// 图片文件存储：
/// - 原图：`media/originals/<sha前2位>/<sha>.<ext>`（按内容寻址，同图自动去重）
/// - 缩略图：`media/thumbs/<sha>.jpg`（720px 宽，长图只保留顶部 1.25 高宽比，列表只加载它）
class MediaStore {
  MediaStore(this.rootDir, {this.compress = nativeJpeg});

  final JpegCompressor compress;

  final Directory rootDir;

  /// 缩略图宽度。高度超过 [thumbMaxAspect] 倍宽度时从顶部裁掉。
  static const int thumbWidth = 720;
  static const int thumbQuality = 85;

  /// 缩略图允许的最大高宽比；长截图只保留顶部这一段（通常包含金额和商户）。
  static const double thumbMaxAspect = 1.25;

  /// 缩略图版本：旧版 256px 为 1，本版（720px 顶部裁剪）为 2。
  static const int thumbVersion = 2;

  static Future<MediaStore> open() async {
    final support = await getApplicationSupportDirectory();
    final store = MediaStore(support);
    await store.ensureDirectories();
    return store;
  }

  Directory get originalsDir =>
      Directory(p.join(rootDir.path, 'media', 'originals'));
  Directory get thumbsDir => Directory(p.join(rootDir.path, 'media', 'thumbs'));

  /// 自定义分类图标：`media/icons/<sha256>.png`（256×256，内容寻址）。
  Directory get iconsDir => Directory(p.join(rootDir.path, 'media', 'icons'));

  Future<void> ensureDirectories() async {
    await originalsDir.create(recursive: true);
    await thumbsDir.create(recursive: true);
    await iconsDir.create(recursive: true);
  }

  static final _random = math.Random();

  /// 文件在、内容的 sha256 也对得上。边读边算，不把整张图放进内存。
  static Future<bool> hasDigest(File file, String digest) async {
    try {
      if (!await file.exists()) return false;
      return (await sha256.bind(file.openRead()).first).toString() == digest;
    } on FileSystemException {
      return false;
    }
  }

  /// 原图在、内容也完好。很早的记录可能没有摘要，那就只能看在不在。
  static Future<bool> isIntact(File file, String digest) =>
      digest.isEmpty ? file.exists() : hasDigest(file, digest.toLowerCase());

  /// 手头有正确内容时，逐字节比对就行，不用再算一遍摘要。文件不超过 2MB，直接同步读。
  static bool _holds(File file, Uint8List bytes) =>
      file.existsSync() && file.lengthSync() == bytes.length && listEquals(file.readAsBytesSync(), bytes);

  /// 先写到旁边再改名：写到一半被杀不会留下半张图。临时文件名各不相同，同一张图并发写也互不影响。
  static Future<void> writeFile(File target, List<int> bytes) async {
    await target.parent.create(recursive: true);
    final part = File(
      '${target.path}.${DateTime.now().microsecondsSinceEpoch}-${_random.nextInt(1 << 32)}.tmp',
    );
    try {
      await part.writeAsBytes(bytes, flush: true);
      await part.rename(target.path);
    } catch (_) {
      try {
        await part.delete();
      } catch (_) {}
      rethrow;
    }
  }

  /// 自定义图标的绝对路径（[relativePath] 例如 `media/icons/<sha256>.png`）。
  File iconFile(String relativePath) => File(p.join(rootDir.path, relativePath));

  /// 保存 256×256 的自定义图标 PNG，文件名取内容 sha256，返回相对路径。
  Future<String> saveIconPng(Uint8List bytes) async {
    await ensureDirectories();
    final digest = sha256.convert(bytes).toString();
    final relativePath = 'media/icons/$digest.png';
    final file = iconFile(relativePath);
    if (!_holds(file, bytes)) await writeFile(file, bytes);
    return relativePath;
  }

  /// 列出「我的上传」里可用的自定义图标（相对路径，新上传的在前）。
  Future<List<String>> listCustomIcons() async {
    await ensureDirectories();
    final entries = await iconsDir
        .list()
        .where((e) => e is File && e.path.toLowerCase().endsWith('.png'))
        .cast<File>()
        .toList();
    entries.sort((a, b) {
      final byTime = b.lastModifiedSync().compareTo(a.lastModifiedSync());
      return byTime != 0 ? byTime : a.path.compareTo(b.path);
    });
    return entries
        .map((f) => 'media/icons/${p.basename(f.path)}')
        .toList(growable: false);
  }

  /// 原图绝对路径。
  File originalFile(String relativePath) =>
      File(p.join(rootDir.path, relativePath));

  /// 缩略图绝对路径。
  File thumbFile(String relativePath) =>
      File(p.join(rootDir.path, relativePath));

  String _originalRelPath(String sha256, String extension) =>
      'media/originals/${sha256.substring(0, 2)}/$sha256$extension';

  String _thumbRelPath(String sha256) => 'media/thumbs/$sha256.jpg';

  /// 这张图存进来后的 sha256：判断是不是已经记过的截图时用。
  Future<String?> storedSha256(String path) async {
    try {
      final bytes = await fitStoredImage(await File(path).readAsBytes(), compress: compress);
      return sha256.convert(bytes).toString();
    } catch (_) {
      return null;
    }
  }

  /// 导入相册/相机选中的文件，返回存储信息（同 sha256 复用已有文件）。
  Future<StoredMedia> importFile(File source, {String kind = 'other'}) async {
    final bytes = await source.readAsBytes();
    var extension = p.extension(source.path).toLowerCase();
    if (extension.isEmpty || extension.length > 5) extension = '.jpg';
    return importBytes(bytes, extension: extension, kind: kind);
  }

  /// 超过 2MB 的先压到 2MB 以内再存；所有图片都从这里进账本。
  Future<StoredMedia> importBytes(
    Uint8List source, {
    String extension = '.jpg',
    String kind = 'other',
  }) async {
    await ensureDirectories();
    final bytes = await fitStoredImage(source, compress: compress);
    if (!identical(bytes, source)) extension = '.jpg';
    final digest = sha256.convert(bytes).toString();
    final originalPath = _originalRelPath(digest, extension);
    final thumbPath = _thumbRelPath(digest);

    // 只看文件在不在的话，坏掉的同名文件会一直留着。
    final original = originalFile(originalPath);
    if (!_holds(original, bytes)) await writeFile(original, bytes);

    final thumb = thumbFile(thumbPath);
    if (!_readableThumb(thumb)) {
      await _writeThumbnail(bytes, thumb);
    }

    final size = await _readDimensions(bytes);
    return StoredMedia(
      sha256: digest,
      originalPath: originalPath,
      thumbPath: thumbPath,
      width: size?.$1,
      height: size?.$2,
      kind: kind,
    );
  }

  /// 缩略图没有摘要可核对：认得出宽高、结尾也在（没被截断）就算好的。
  static bool _readableThumb(File thumb) {
    if (!thumb.existsSync()) return false;
    return validThumbBytes(thumb.readAsBytesSync());
  }

  static bool validThumbBytes(Uint8List bytes, {bool upgraded = false}) {
    final size = parseImageSize(bytes);
    return size != null && size.$1 >= (upgraded ? thumbWidth : 1) && size.$2 > 0 &&
        _hasImageEnd(bytes[0], bytes);
  }

  // PNG 以 IEND 块收尾，JPEG 以 FFD9 收尾。
  static bool _hasImageEnd(int first, Uint8List bytes) {
    final tail = first == 0x89
        ? const [0x49, 0x45, 0x4E, 0x44, 0xAE, 0x42, 0x60, 0x82]
        : const [0xFF, 0xD9];
    return bytes.length >= tail.length && listEquals(bytes.sublist(bytes.length - tail.length), tail);
  }

  Future<void> _writeThumbnail(Uint8List bytes, File target) async {
    try {
      final thumbBytes = await buildThumbnailBytes(bytes);
      if (thumbBytes != null && thumbBytes.isNotEmpty) {
        await writeFile(target, thumbBytes);
        return;
      }
    } catch (_) {}
    // 极端格式压缩失败时退回原图字节，保证列表仍能显示。
    await writeFile(target, bytes);
  }

  /// 生成 720px 宽、顶部最多保留 1.25 高宽比的缩略图。
  ///
  /// 设备上用 flutter_image_compress 压成 JPEG；测试环境没有原生插件时退回 PNG。
  /// 完全无法解码时返回 null。
  Future<Uint8List?> buildThumbnailBytes(Uint8List bytes) async {
    final codec = await ui.instantiateImageCodec(bytes);
    ui.Image? image;
    try {
      final frame = await codec.getNextFrame();
      image = frame.image;
      final srcW = image.width;
      final srcH = image.height;
      if (srcW <= 0 || srcH <= 0) return null;
      const dstW = thumbWidth;
      final maxSrcH = srcW * thumbMaxAspect;
      final cropH = srcH > maxSrcH ? maxSrcH : srcH.toDouble();
      final dstH = math.max(1, (dstW * cropH / srcW).round());
      final recorder = ui.PictureRecorder();
      final canvas = ui.Canvas(recorder);
      final paint = ui.Paint()..filterQuality = ui.FilterQuality.high;
      canvas.drawImageRect(
        image,
        ui.Rect.fromLTWH(0, 0, srcW.toDouble(), cropH),
        ui.Rect.fromLTWH(0, 0, dstW.toDouble(), dstH.toDouble()),
        paint,
      );
      final picture = recorder.endRecording();
      final out = await picture.toImage(dstW, dstH);
      final data = await out.toByteData(format: ui.ImageByteFormat.png);
      out.dispose();
      picture.dispose();
      if (data == null) return null;
      final png = data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes);
      try {
        final jpeg = await FlutterImageCompress.compressWithList(
          png,
          minWidth: dstW,
          minHeight: dstH,
          quality: thumbQuality,
          format: CompressFormat.jpeg,
        );
        if (jpeg.isNotEmpty) return Uint8List.fromList(jpeg);
      } catch (_) {}
      return png;
    } finally {
      image?.dispose();
      codec.dispose();
    }
  }

  /// 用已有原图重新生成缩略图（覆盖旧文件）。原图不存在时返回 false。
  Future<bool> regenerateThumbFromOriginal(
    String originalPath,
    String thumbPath,
  ) async {
    final original = originalFile(originalPath);
    if (!await original.exists()) return false;
    final bytes = await original.readAsBytes();
    final thumb = thumbFile(thumbPath);
    await thumb.parent.create(recursive: true);
    await _writeThumbnail(bytes, thumb);
    return thumb.exists();
  }

  static const int _sizeProbeBytes = 64 * 1024;

  /// 读取图片文件的宽高：只解析 PNG / JPEG 文件头，不解码整张图。
  Future<(int, int)?> readImageSize(File file, {bool checkEnd = false}) async {
    if (!await file.exists()) return null;
    RandomAccessFile? raf;
    try {
      raf = await file.open();
      final length = await raf.length();
      final n = length < _sizeProbeBytes ? length : _sizeProbeBytes;
      final bytes = await raf.read(n);
      final size = parseImageSize(bytes);
      if (size == null || !checkEnd) return size;
      // 小图通常已读到结尾。大图只再读取末尾 8 字节。
      var end = bytes;
      if (length > bytes.length) {
        await raf.setPosition(length - 8);
        end = await raf.read(8);
      }
      return _hasImageEnd(bytes.first, end) ? size : null;
    } catch (_) {
      return null;
    } finally {
      await raf?.close();
    }
  }

  /// 解析 PNG / JPEG 文件头里的宽高；其他格式返回 null。
  static (int, int)? parseImageSize(Uint8List b) {
    if (b.length >= 24 &&
        b[0] == 0x89 &&
        b[1] == 0x50 &&
        b[2] == 0x4E &&
        b[3] == 0x47) {
      final w = (b[16] << 24) | (b[17] << 16) | (b[18] << 8) | b[19];
      final h = (b[20] << 24) | (b[21] << 16) | (b[22] << 8) | b[23];
      return (w, h);
    }
    if (b.length > 4 && b[0] == 0xFF && b[1] == 0xD8) {
      var i = 2;
      while (i + 1 < b.length) {
        if (b[i] != 0xFF) {
          i++;
          continue;
        }
        var marker = b[i + 1];
        while (marker == 0xFF && i + 2 < b.length) {
          i++;
          marker = b[i + 1];
        }
        i += 2;
        if (marker == 0xD8 || marker == 0x01 || (marker >= 0xD0 && marker <= 0xD7)) {
          continue;
        }
        if (i + 1 >= b.length) break;
        final len = (b[i] << 8) | b[i + 1];
        if (len < 2) break;
        final isSof = (marker >= 0xC0 && marker <= 0xC3) ||
            (marker >= 0xC5 && marker <= 0xC7) ||
            (marker >= 0xC9 && marker <= 0xCB) ||
            (marker >= 0xCD && marker <= 0xCF);
        if (isSof) {
          if (i + 6 >= b.length) break;
          final h = (b[i + 3] << 8) | b[i + 4];
          final w = (b[i + 5] << 8) | b[i + 6];
          return (w, h);
        }
        i += len;
      }
    }
    return null;
  }

  /// 本次运行里已经确认完好的缩略图；同步每次都要核对全部图片，不必反复读文件头。
  final Set<String> _verifiedThumbs = {};

  /// 只缓存规格，不缓存“文件还在”。大批量时一次列目录，避免每张图一次文件查询。
  /// 旧路径不一定在标准目录内，仍单独检查。
  Future<Set<String>> missingThumbs(Iterable<String> paths) async {
    final pending = paths.toSet();
    final missing = <String>{};
    final check = <String>[];
    Set<String>? files;
    if (pending.length >= 32) {
      try {
        files = await thumbsDir.list(followLinks: false).where((f) => f is File).map((f) => f.path).toSet();
      } on FileSystemException {
        // 目录在同步中被替换，回退到单文件检查。
      }
    }
    final directory = thumbsDir.path;
    for (final path in pending) {
      final file = thumbFile(path);
      if (files == null || file.parent.path != directory) {
        check.add(path);
      } else if (!files.contains(file.path)) {
        _verifiedThumbs.remove(path);
        missing.add(path);
      } else if (!_verifiedThumbs.contains(path)) {
        check.add(path);
      }
    }
    // 只并行读本地文件头，控制打开的文件数量。下载顺序仍由同步引擎决定。
    for (var i = 0; i < check.length; i += 8) {
      await Future.wait(check.skip(i).take(8).map((path) async {
        if (!await hasFreshThumb(path)) missing.add(path);
      }));
    }
    return missing;
  }

  Future<bool> hasFreshThumb(String relativePath) async {
    final file = thumbFile(relativePath);
    if (!await file.exists()) {
      _verifiedThumbs.remove(relativePath);
      return false;
    }
    if (_verifiedThumbs.contains(relativePath)) return true;
    if (await isThumbOutdated(file)) return false;
    _verifiedThumbs.add(relativePath);
    return true;
  }

  /// 本机图片被整体清空（恢复备份）后调用。
  void forgetVerifiedThumbs() => _verifiedThumbs.clear();

  /// 旧规格、空文件及首尾不完整的缩略图均需要补图。
  Future<bool> isThumbOutdated(File thumb) async {
    final size = await readImageSize(thumb, checkEnd: true);
    return size == null || size.$1 < thumbWidth || size.$2 <= 0;
  }

  Future<(int, int)?> _readDimensions(Uint8List bytes) async {
    try {
      final codec = await ui.instantiateImageCodec(bytes);
      final frame = await codec.getNextFrame();
      final width = frame.image.width;
      final height = frame.image.height;
      frame.image.dispose();
      codec.dispose();
      return (width, height);
    } catch (_) {
      return null;
    }
  }
}
