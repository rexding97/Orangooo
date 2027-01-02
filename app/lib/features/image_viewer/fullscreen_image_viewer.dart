import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart' show SynchronousFuture, visibleForTesting;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/theme/app_colors.dart';
import '../../sync/sync_models.dart';
import '../../sync/sync_providers.dart';
import '../../data/database/app_database.dart';
import '../../data/ledgers/ledger_providers.dart';
import '../../data/media/media_store.dart';
import '../time/photo_sticker.dart';

/// 全屏看图：这里才读取原图文件，支持双击/双指缩放、左右翻页。
Future<void> openImageViewer(
  BuildContext context, {
  required List<Attachment> attachments,
  required MediaStore mediaStore,
  int initialIndex = 0,
}) => _open(context, [for (final a in attachments) ViewerImage.attachment(a)], mediaStore, initialIndex);

/// 看记账 / 退款页里还没保存的图片（刚选的本地文件和已有附件可以混着）。
Future<void> openViewerImages(
  BuildContext context, {
  required List<ViewerImage> images,
  required MediaStore mediaStore,
  int initialIndex = 0,
}) => _open(context, images, mediaStore, initialIndex);

/// 看图时按多大解码，等比缩小、从不放大。
///
/// 整张解开的话，8192×5758 的拼图要近 190 MB 显存，有的手机可能画不出来。
/// 1600 万像素放大到 4 倍仍然够清楚，普通截图和长截图都不到这个数。
@visibleForTesting
ui.TargetImageSize viewerDecodeSize(int width, int height) {
  const maxPixels = 16000000;
  const maxSide = 16384;
  final scale = math.min(math.sqrt(maxPixels / (width * height)), maxSide / math.max(width, height));
  if (scale >= 1) return ui.TargetImageSize(width: width, height: height);
  return ui.TargetImageSize(
    width: math.max(1, (width * scale).floor()),
    height: math.max(1, (height * scale).floor()),
  );
}

/// 读图片文件，太大的按 [viewerDecodeSize] 缩小；文件本身不动。
class ViewerFileImage extends ImageProvider<ViewerFileImage> {
  const ViewerFileImage(this.file);

  final File file;

  @override
  Future<ViewerFileImage> obtainKey(ImageConfiguration configuration) => SynchronousFuture(this);

  @override
  ImageStreamCompleter loadImage(ViewerFileImage key, ImageDecoderCallback decode) => MultiFrameImageStreamCompleter(
    codec: ui.ImmutableBuffer.fromFilePath(file.path).then((b) => decode(b, getTargetSize: viewerDecodeSize)),
    scale: 1,
    debugLabel: file.path,
  );

  @override
  bool operator ==(Object other) => other is ViewerFileImage && other.file.path == file.path;

  @override
  int get hashCode => file.path.hashCode;
}

/// 看大图的一张图：已保存的附件，或还没保存的本地文件。
class ViewerImage {
  const ViewerImage.attachment(Attachment this.attachment) : path = null;
  const ViewerImage.file(String this.path) : attachment = null;

  final Attachment? attachment;
  final String? path;
}

Future<void> _open(
  BuildContext context,
  List<ViewerImage> images,
  MediaStore mediaStore,
  int initialIndex,
) {
  return Navigator.of(context).push(
    MaterialPageRoute<void>(
      fullscreenDialog: true,
      builder: (_) => ImageViewerPage(
        images: images,
        mediaStore: mediaStore,
        initialIndex: initialIndex,
      ),
    ),
  );
}

class ImageViewerPage extends ConsumerStatefulWidget {
  const ImageViewerPage({
    super.key,
    required this.images,
    required this.mediaStore,
    this.initialIndex = 0,
  });

  final List<ViewerImage> images;
  final MediaStore mediaStore;
  final int initialIndex;

  @override
  ConsumerState<ImageViewerPage> createState() => _ImageViewerPageState();
}

class _ImageViewerPageState extends ConsumerState<ImageViewerPage> {
  late final PageController _controller;
  late int _index;

  /// 当前页放大时锁住左右翻页，拖动只用来平移图片。
  bool _zoomed = false;

  /// 这次打开期间核对过的原图（按路径）是不是完好的，翻页来回不重算。
  final Map<String, Future<bool>> _checked = {};

  /// 图太多时圆点会挤出屏幕，只用顶部的「n / 总数」。
  static const int _maxDots = 15;

  @override
  void initState() {
    super.initState();
    _index = widget.images.isEmpty ? 0 : widget.initialIndex.clamp(0, widget.images.length - 1);
    _controller = PageController(initialPage: _index);
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final total = widget.images.length;
    return Scaffold(
      backgroundColor: Colors.black,
      body: SafeArea(
        child: Stack(
          children: [
            if (total == 0)
              Center(
                child: Text('没有图片', style: TextStyle(color: c.surface)),
              )
            else
              PageView.builder(
                controller: _controller,
                itemCount: total,
                physics: _zoomed ? const NeverScrollableScrollPhysics() : null,
                onPageChanged: (i) => setState(() {
                  _index = i;
                  _zoomed = false;
                }),
                itemBuilder: (context, i) {
                  final image = widget.images[i];
                  final a = image.attachment;
                  return _ZoomablePage(
                    onZoomChanged: (zoomed) {
                      if (zoomed != _zoomed) setState(() => _zoomed = zoomed);
                    },
                    child: Center(
                      child: a == null
                          ? Image(
                              image: ViewerFileImage(File(image.path!)),
                              key: ValueKey('viewer-file-$i'),
                              fit: BoxFit.contain,
                              errorBuilder: (_, _, _) => _BrokenImage(seed: image.path!),
                            )
                          : _ViewerImage(
                              key: ValueKey('viewer-image-${a.uuid}'),
                              attachment: a,
                              mediaStore: widget.mediaStore,
                              checked: _checked,
                            ),
                    ),
                  );
                },
              ),
            Positioned(
              left: 12,
              top: 8,
              child: _ViewerButton(
                icon: Icons.close_rounded,
                tooltip: '关闭',
                onTap: () => Navigator.of(context).pop(),
              ),
            ),
            if (total > 0)
              Positioned(
                top: 14,
                left: 0,
                right: 0,
                child: IgnorePointer(
                  child: Center(
                    child: Container(
                      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                      decoration: BoxDecoration(
                        color: Colors.black.withValues(alpha: 0.45),
                        borderRadius: BorderRadius.circular(999),
                      ),
                      child: Text(
                        '${_index + 1} / $total',
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 12,
                          fontWeight: FontWeight.w800,
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            if (total > 0)
              if (widget.images[_index].attachment case final a?)
                Positioned(
                  left: 0,
                  right: 0,
                  bottom: 34,
                  child: PhotoInsightBar(key: ValueKey('insight-${a.uuid}'), attachment: a),
                ),
            if (total > 1 && total <= _maxDots)
              Positioned(
                left: 0,
                right: 0,
                bottom: 14,
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    for (var i = 0; i < total; i++)
                      AnimatedContainer(
                        duration: const Duration(milliseconds: 150),
                        margin: const EdgeInsets.symmetric(horizontal: 3),
                        width: i == _index ? 16 : 6,
                        height: 6,
                        decoration: BoxDecoration(
                          color: i == _index
                              ? c.primary
                              : Colors.white.withValues(alpha: 0.45),
                          borderRadius: BorderRadius.circular(999),
                        ),
                      ),
                  ],
                ),
              ),
          ],
        ),
      ),
    );
  }
}

/// 单页缩放：双指缩放 / 双击放大到 2.5 倍，再双击还原；放大状态通过 [onZoomChanged] 告诉外层锁住翻页。
class _ZoomablePage extends StatefulWidget {
  const _ZoomablePage({required this.child, required this.onZoomChanged});

  final Widget child;
  final ValueChanged<bool> onZoomChanged;

  @override
  State<_ZoomablePage> createState() => _ZoomablePageState();
}

class _ZoomablePageState extends State<_ZoomablePage> {
  final TransformationController _transform = TransformationController();
  Offset _doubleTapAt = Offset.zero;

  @override
  void dispose() {
    _transform.dispose();
    super.dispose();
  }

  bool get _isZoomed => _transform.value.getMaxScaleOnAxis() > 1.01;

  void _onDoubleTap() {
    if (_isZoomed) {
      _transform.value = Matrix4.identity();
    } else {
      const scale = 2.5;
      final p = _doubleTapAt;
      _transform.value = Matrix4.identity()
        ..translateByDouble(-p.dx * (scale - 1), -p.dy * (scale - 1), 0, 1)
        ..scaleByDouble(scale, scale, 1, 1);
    }
    widget.onZoomChanged(_isZoomed);
  }

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onDoubleTapDown: (d) => _doubleTapAt = d.localPosition,
      onDoubleTap: _onDoubleTap,
      child: InteractiveViewer(
        transformationController: _transform,
        minScale: 1,
        maxScale: 4,
        onInteractionEnd: (_) => widget.onZoomChanged(_isZoomed),
        child: widget.child,
      ),
    );
  }
}

/// 全屏原图：有原图直接显示，同时核对内容；没有或坏了就按需下载完好的。
class _ViewerImage extends ConsumerStatefulWidget {
  const _ViewerImage({
    super.key,
    required this.attachment,
    required this.mediaStore,
    required this.checked,
  });

  final Attachment attachment;
  final MediaStore mediaStore;
  final Map<String, Future<bool>> checked;

  @override
  ConsumerState<_ViewerImage> createState() => _ViewerImageState();
}

class _ViewerImageState extends ConsumerState<_ViewerImage> {
  bool _requested = false;
  bool _loading = false;
  String? _error;

  /// 手机上有原图文件，但内容对不上。
  bool _damaged = false;

  /// 换过文件就加一：图片缓存只认路径，不换 key 会一直画旧图。
  int _version = 0;

  File get _original => widget.mediaStore.originalFile(widget.attachment.originalPath);

  @override
  void initState() {
    super.initState();
    if (_original.existsSync()) _check();
  }

  Future<void> _check() async {
    final intact = await widget.checked.putIfAbsent(
      widget.attachment.originalPath,
      () => MediaStore.isIntact(_original, widget.attachment.sha256),
    );
    if (intact || !mounted) return;
    setState(() => _damaged = true);
    _requested = true;
    await _download();
  }

  @override
  Widget build(BuildContext context) {
    final attachment = widget.attachment;
    final original = _original;
    final exists = original.existsSync();
    if (!exists && !_requested) {
      _requested = true;
      WidgetsBinding.instance.addPostFrameCallback((_) => _download());
    }
    final image = exists
        ? Image(
            image: ViewerFileImage(original),
            key: ValueKey('viewer-original-$_version'),
            fit: BoxFit.contain,
            // 原图解不开时能看到缩略图也好。
            errorBuilder: (_, _, _) => _thumb(
              context,
              fallback: _BrokenImage(seed: attachment.sha256, text: '图片文件坏了，显示不出来'),
            ),
          )
        : null;
    if (image != null && !_damaged) return image;
    // 没核对出坏、也没有原图时，缩略图垫在下载提示下面。
    final canRetry = !_damaged || ref.read(p2pLedgerServiceProvider) != null || ref.read(syncServiceProvider).loggedIn;
    return Stack(
      alignment: Alignment.center,
      children: [
        image ?? Opacity(opacity: _error == null ? 0.6 : 0.35, child: _thumb(context)),
        if (_loading)
          Container(
            padding: const EdgeInsets.all(14),
            decoration: BoxDecoration(
              color: Colors.black.withValues(alpha: 0.38),
              shape: BoxShape.circle,
            ),
            child: const SizedBox(
              width: 26,
              height: 26,
              child: CircularProgressIndicator(
                strokeWidth: 2.6,
                valueColor: AlwaysStoppedAnimation<Color>(Colors.white),
              ),
            ),
          ),
        if (_error != null)
          GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: canRetry ? _retry : null,
            child: Container(
              padding: const EdgeInsets.all(10),
              // 底下还画着坏图时，字要看得清。
              color: _damaged ? Colors.black.withValues(alpha: 0.55) : null,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    _damaged ? Icons.broken_image_outlined : Icons.cloud_off_rounded,
                    color: Colors.white70,
                    size: 44,
                  ),
                  const SizedBox(height: 8),
                  Text(
                    _error!,
                    textAlign: TextAlign.center,
                    style: const TextStyle(
                      color: Colors.white70,
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  if (canRetry) ...[
                    const SizedBox(height: 4),
                    const Text(
                      '点一下重试',
                      style: TextStyle(color: Colors.white54, fontSize: 10),
                    ),
                  ],
                ],
              ),
            ),
          ),
      ],
    );
  }

  Widget _thumb(BuildContext context, {Widget fallback = const SizedBox.shrink()}) {
    final thumb = widget.mediaStore.thumbFile(widget.attachment.thumbPath);
    if (!thumb.existsSync()) return fallback;
    return Image.file(
      thumb,
      fit: BoxFit.contain,
      alignment: Alignment.center,
      cacheWidth: (MediaQuery.sizeOf(context).width * MediaQuery.devicePixelRatioOf(context))
          .ceil()
          .clamp(64, 1440),
      errorBuilder: (_, _, _) => fallback,
    );
  }

  void _retry() {
    if (_loading) return;
    setState(() {
      _error = null;
      _requested = true;
    });
    _download();
  }

  Future<void> _fetchFromDevices() async {
    final target = _original;
    final sha = widget.attachment.sha256;
    if (await MediaStore.isIntact(target, sha)) return;
    final damaged = await target.exists();
    final backend = ref.read(syncBackendProvider);
    // 先收到系统临时目录，核对过才写进账本；中途被杀也不会在原图目录里留东西。
    final dir = await Directory.systemTemp.createTemp('fetch-');
    try {
      final file = await backend.fetchOriginal(sha, dir);
      if (file == null || !await MediaStore.isIntact(file, sha)) {
        throw SyncException(
          damaged ? '这张图片的文件坏了，现在没能从其他手机拿到完整的' : '没拿到原图：对方不在线，或对方手机上也没有。',
        );
      }
      await MediaStore.writeFile(target, await file.readAsBytes());
    } finally {
      await dir.delete(recursive: true);
    }
  }

  Future<void> _download() async {
    if (!mounted) return;
    if (_loading) return;
    if (_error != null) return;
    setState(() => _loading = true);
    try {
      // 直连账本的原图向其他设备要，不能去找服务器。
      if (ref.read(p2pLedgerServiceProvider) != null) {
        await _fetchFromDevices();
      } else {
        await ref.read(syncServiceProvider).ensureOriginal(widget.attachment);
      }
      await ViewerFileImage(_original).evict();
      widget.checked[widget.attachment.originalPath] = SynchronousFuture(true);
      if (mounted) {
        setState(() {
          _loading = false;
          _damaged = false;
          _version++;
        });
      }
    } on SyncException catch (e) {
      if (mounted) {
        setState(() {
          _loading = false;
          _error = e.message;
        });
      }
    } catch (_) {
      if (mounted) {
        setState(() {
          _loading = false;
          _error = _damaged ? '这张图片的文件坏了，重新下载没成功' : '原图下载失败，请检查网络';
        });
      }
    }
  }
}

class _ViewerButton extends StatelessWidget {
  const _ViewerButton({required this.icon, required this.onTap, this.tooltip});

  final IconData icon;
  final VoidCallback onTap;
  final String? tooltip;

  @override
  Widget build(BuildContext context) {
    final button = Material(
      color: Colors.black.withValues(alpha: 0.42),
      shape: const CircleBorder(),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        customBorder: const CircleBorder(),
        child: SizedBox(
          width: 38,
          height: 38,
          child: Icon(icon, color: Colors.white, size: 22),
        ),
      ),
    );
    return tooltip == null ? button : Tooltip(message: tooltip!, child: button);
  }
}

class _BrokenImage extends StatelessWidget {
  const _BrokenImage({required this.seed, this.text = '图片文件不在本机了'});

  final String seed;
  final String text;

  @override
  Widget build(BuildContext context) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(Icons.broken_image_outlined, color: Colors.white.withValues(alpha: 0.7), size: 56),
        const SizedBox(height: 8),
        Text(
          text,
          style: TextStyle(color: Colors.white.withValues(alpha: 0.7), fontSize: 12),
        ),
      ],
    );
  }
}
