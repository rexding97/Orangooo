import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart' show RenderRepaintBoundary;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/services/image_picker_service.dart';
import '../../core/theme/app_colors.dart';
import '../../core/widgets/candy_widgets.dart';
import '../../data/providers.dart';

/// 自定义图标编辑结果：`media/icons/<sha256>.png` 相对路径 + 选中的底色槽位。
class CustomIconResult {
  const CustomIconResult({required this.relativePath, required this.colorSlot});

  final String relativePath;
  final int colorSlot;
}

/// 自定义图标裁剪页：圆形取景框（拖动 / 双指缩放）→ 选糖果底色 → 导出 256×256 PNG。
/// 裁剪完全用 Flutter 的 RepaintBoundary 导出，不依赖原生裁剪库。
class CustomIconEditorPage extends ConsumerStatefulWidget {
  const CustomIconEditorPage({super.key, required this.imagePath});

  final String imagePath;

  @override
  ConsumerState<CustomIconEditorPage> createState() =>
      _CustomIconEditorPageState();
}

class _CustomIconEditorPageState extends ConsumerState<CustomIconEditorPage> {
  static const double _previewSize = 256;

  final GlobalKey _boundaryKey = GlobalKey();
  late String _imagePath;
  int _colorSlot = 1;
  bool _saving = false;
  bool _precached = false;

  @override
  void initState() {
    super.initState();
    _imagePath = widget.imagePath;
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (!_precached) {
      _precached = true;
      precacheImage(FileImage(File(_imagePath)), context);
    }
  }

  Future<void> _rePick() async {
    try {
      final files =
          await ref.read(imagePickerServiceProvider).pickMultiple(limit: 1);
      if (!mounted || files.isEmpty) return;
      setState(() => _imagePath = files.first.path);
      precacheImage(FileImage(File(_imagePath)), context);
    } catch (e) {
      if (mounted) showAppSnack(context, '重新选图失败：$e');
    }
  }

  Future<void> _save() async {
    if (_saving) return;
    setState(() => _saving = true);
    try {
      await precacheImage(FileImage(File(_imagePath)), context);
      if (!mounted) return;
      await WidgetsBinding.instance.endOfFrame;
      final boundary =
          _boundaryKey.currentContext!.findRenderObject()! as RenderRepaintBoundary;
      // 取景框逻辑尺寸就是 256×256 → pixelRatio 1.0 导出正好 256×256。
      final image = await boundary.toImage(pixelRatio: 1.0);
      final data = await image.toByteData(format: ui.ImageByteFormat.png);
      image.dispose();
      if (data == null) throw StateError('导出 PNG 失败');
      final bytes = data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes);
      final path = await ref.read(mediaStoreProvider).saveIconPng(bytes);
      if (!mounted) return;
      Navigator.of(context).pop(
        CustomIconResult(relativePath: path, colorSlot: _colorSlot),
      );
    } catch (e) {
      if (mounted) showAppSnack(context, '保存图标失败：$e');
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Widget _buildPreview(AppColors c) {
    final bg = c.candy(_colorSlot);
    return RepaintBoundary(
      key: _boundaryKey,
      child: SizedBox(
        width: _previewSize,
        height: _previewSize,
        child: ClipOval(
          child: ColoredBox(
            color: bg,
            child: Stack(
              fit: StackFit.expand,
              children: [
                Padding(
                  padding: const EdgeInsets.all(18),
                  child: ClipOval(
                    child: InteractiveViewer(
                      key: ValueKey(_imagePath),
                      minScale: 1.0,
                      maxScale: 4.0,
                      boundaryMargin: const EdgeInsets.all(90),
                      clipBehavior: Clip.none,
                      child: SizedBox.expand(
                        child: Image.file(
                          File(_imagePath),
                          fit: BoxFit.cover,
                          cacheWidth: 640,
                          gaplessPlayback: true,
                          errorBuilder: (_, _, _) => ColoredBox(
                            color: c.surface2,
                            child: Icon(
                              Icons.broken_image_outlined,
                              size: 40,
                              color: c.text2,
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
                IgnorePointer(
                  child: Padding(
                    padding: const EdgeInsets.all(18),
                    child: DecoratedBox(
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        border: Border.all(
                          color: c.surface.withValues(alpha: 0.55),
                          width: 2,
                        ),
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Scaffold(
      backgroundColor: c.bg,
      body: SafeArea(
        bottom: false,
        child: Column(
          children: [
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 14),
              child: SizedBox(
                height: 46,
                child: Row(
                  children: [
                    CandyIconButton(
                      icon: Icons.close_rounded,
                      tooltip: '关闭',
                      onTap: () => Navigator.of(context).pop(),
                    ),
                    Expanded(
                      child: Center(
                        child: Text(
                          '自定义图标',
                          style: TextStyle(
                            fontSize: 17,
                            fontWeight: FontWeight.w800,
                            color: c.text,
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(width: 36),
                  ],
                ),
              ),
            ),
            Expanded(
              child: SingleChildScrollView(
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Center(
                      child: Text(
                        '拖动调整位置 · 双指缩放，让图案落在圆圈里',
                        style: TextStyle(
                          fontSize: 10.5,
                          fontWeight: FontWeight.w600,
                          color: c.text2,
                        ),
                      ),
                    ),
                    const SizedBox(height: 12),
                    Center(child: _buildPreview(c)),
                    const SizedBox(height: 14),
                    Center(
                      child: Text(
                        '选一个底色',
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w800,
                          color: c.text,
                        ),
                      ),
                    ),
                    const SizedBox(height: 8),
                    Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        for (var i = 0; i < 4; i++)
                          GestureDetector(
                            key: ValueKey('icon-bg-$i'),
                            behavior: HitTestBehavior.opaque,
                            onTap: () => setState(() => _colorSlot = i),
                            child: AnimatedContainer(
                              duration: const Duration(milliseconds: 140),
                              width: 40,
                              height: 40,
                              margin: const EdgeInsets.symmetric(horizontal: 6),
                              decoration: BoxDecoration(
                                color: c.candy(i),
                                shape: BoxShape.circle,
                                border: Border.all(
                                  color: _colorSlot == i ? c.text : c.surface,
                                  width: _colorSlot == i ? 2.5 : 2,
                                ),
                                boxShadow: [
                                  BoxShadow(
                                    color: c.text.withValues(alpha: 0.14),
                                    blurRadius: 5,
                                    offset: const Offset(0, 2),
                                  ),
                                ],
                              ),
                              child: _colorSlot == i
                                  ? Icon(Icons.check_rounded, size: 18, color: c.text)
                                  : null,
                            ),
                          ),
                      ],
                    ),
                    const SizedBox(height: 10),
                    Center(
                      child: Text(
                        '导出为 256 × 256 圆形图标，放进「我的上传」；登录服务器同步后对方也能看到',
                        textAlign: TextAlign.center,
                        style: TextStyle(
                          fontSize: 9.5,
                          fontWeight: FontWeight.w600,
                          color: c.text2,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
            SafeArea(
              top: false,
              child: Padding(
                padding: const EdgeInsets.fromLTRB(16, 4, 16, 10),
                child: Row(
                  children: [
                    Expanded(
                      child: _EditorButton(
                        label: '重新选图',
                        icon: Icons.photo_library_outlined,
                        onTap: _rePick,
                      ),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: _EditorButton(
                        label: _saving ? '保存中…' : '保存图标',
                        icon: Icons.check_rounded,
                        primary: true,
                        onTap: _saving ? null : _save,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _EditorButton extends StatelessWidget {
  const _EditorButton({
    required this.label,
    required this.icon,
    required this.onTap,
    this.primary = false,
  });

  final String label;
  final IconData icon;
  final VoidCallback? onTap;
  final bool primary;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Material(
      color: primary ? c.primary : c.surface,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(14),
        side: primary ? BorderSide.none : BorderSide(color: c.border, width: 1.5),
      ),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: SizedBox(
          height: 46,
          child: Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(icon, size: 17, color: primary ? c.onPrimary : c.text),
              const SizedBox(width: 5),
              Text(
                label,
                style: TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w800,
                  color: primary ? c.onPrimary : c.text,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
