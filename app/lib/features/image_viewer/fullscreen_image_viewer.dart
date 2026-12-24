import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/theme/app_colors.dart';
import '../../sync/sync_models.dart';
import '../../sync/sync_providers.dart';
import '../../data/database/app_database.dart';
import '../../data/ledgers/ledger_providers.dart';
import '../../data/media/media_store.dart';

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
                          ? Image.file(
                              File(image.path!),
                              key: ValueKey('viewer-file-$i'),
                              fit: BoxFit.contain,
                              errorBuilder: (_, _, _) => _BrokenImage(seed: image.path!),
                            )
                          : _ViewerImage(
                              key: ValueKey('viewer-image-${a.uuid}'),
                              attachment: a,
                              mediaStore: widget.mediaStore,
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

/// 全屏原图：有原图直接显示；没有时先显示缩略图 + 转圈，按需从服务器下载原图。
class _ViewerImage extends ConsumerStatefulWidget {
  const _ViewerImage({
    super.key,
    required this.attachment,
    required this.mediaStore,
  });

  final Attachment attachment;
  final MediaStore mediaStore;

  @override
  ConsumerState<_ViewerImage> createState() => _ViewerImageState();
}

class _ViewerImageState extends ConsumerState<_ViewerImage> {
  bool _requested = false;
  bool _loading = false;
  String? _error;

  @override
  Widget build(BuildContext context) {
    final attachment = widget.attachment;
    final original = widget.mediaStore.originalFile(attachment.originalPath);
    if (original.existsSync()) {
      return Image.file(
        original,
        fit: BoxFit.contain,
        errorBuilder: (_, _, _) => _BrokenImage(seed: attachment.sha256),
      );
    }
    if (!_requested) {
      _requested = true;
      WidgetsBinding.instance.addPostFrameCallback((_) => _download());
    }
    final thumb = widget.mediaStore.thumbFile(attachment.thumbPath);
    final hasThumb = thumb.existsSync();
    final thumbCacheWidth = (MediaQuery.sizeOf(context).width *
            MediaQuery.devicePixelRatioOf(context))
        .ceil()
        .clamp(64, 1440);
    return Stack(
      alignment: Alignment.center,
      children: [
        if (hasThumb)
          Opacity(
            opacity: _error == null ? 0.6 : 0.35,
            child: Image.file(
              thumb,
              fit: BoxFit.contain,
              alignment: Alignment.center,
              cacheWidth: thumbCacheWidth,
              errorBuilder: (_, _, _) => const SizedBox.shrink(),
            ),
          ),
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
            onTap: _retry,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const Icon(Icons.cloud_off_rounded, color: Colors.white70, size: 44),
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
                const SizedBox(height: 4),
                const Text(
                  '点一下重试',
                  style: TextStyle(color: Colors.white54, fontSize: 10),
                ),
              ],
            ),
          ),
      ],
    );
  }

  void _retry() {
    if (_loading) return;
    setState(() {
      _error = null;
      _requested = false;
    });
  }

  Future<void> _fetchFromDevices() async {
    final target = widget.mediaStore.originalFile(widget.attachment.originalPath);
    if (await target.exists()) return;
    final backend = ref.read(syncBackendProvider);
    await target.parent.create(recursive: true);
    final file = await backend.fetchOriginal(widget.attachment.sha256, target.parent);
    if (file == null) {
      throw const SyncException('没拿到原图：对方不在线，或对方手机上也没有。');
    }
    if (file.path != target.path) await file.rename(target.path);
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
      if (mounted) setState(() => _loading = false);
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
          _error = '原图下载失败，请检查网络';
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
  const _BrokenImage({required this.seed});

  final String seed;

  @override
  Widget build(BuildContext context) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(Icons.broken_image_outlined, color: Colors.white.withValues(alpha: 0.7), size: 56),
        const SizedBox(height: 8),
        Text(
          '图片文件不在本机了',
          style: TextStyle(color: Colors.white.withValues(alpha: 0.7), fontSize: 12),
        ),
      ],
    );
  }
}
