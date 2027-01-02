import 'dart:async';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

import '../../ai/photo_vision.dart';
import '../../core/theme/app_colors.dart';
import '../../core/theme/app_tints.dart';
import '../../core/widgets/candy_widgets.dart';
import '../../data/providers.dart';
import 'journal_widgets.dart';
import 'mask_canvas.dart';
import 'photo_adjust.dart';
import 'photo_sticker.dart';
import 'sticker_store.dart';

/// 改完一张照片的结果。
class PhotoEditResult {
  const PhotoEditResult({required this.asPhoto, this.photo, this.sticker});

  /// 裁剪或调色后的新照片；没动照片是 null。
  final File? photo;

  /// 改过的贴纸；没改是 null，沿用原来的。文件在调用方给的临时目录里。
  final EditedSticker? sticker;

  /// 时光里显示照片还是贴纸。
  final bool asPhoto;
}

enum _Tab {
  cutout('抠图', Icons.content_cut_rounded),
  border('边框', Icons.border_style_rounded),
  crop('裁剪', Icons.crop_rotate_rounded),
  tone('调色', Icons.tune_rounded);

  const _Tab(this.label, this.icon);
  final String label;
  final IconData icon;
}

/// 看一张照片抠得对不对，改贴纸的边框，裁剪和调色。点「完成」才把结果交回去，自己不写账本。
class PhotoEditorPage extends ConsumerStatefulWidget {
  const PhotoEditorPage({
    super.key,
    required this.photo,
    required this.workDir,
    required this.asPhoto,
    required this.style,
    required this.stickers,
    this.label,
    this.mask,
    this.sticker,
    this.reshape = true,
  });

  final File photo;

  /// 中间文件和结果放这里，由调用方清理。
  final Directory workDir;
  final bool asPhoto;
  final StickerStyle style;

  /// 有没有识别组件；没有就只能裁剪和调色。
  final bool stickers;

  /// 这是什么，比如「饮品 · 咖啡」。
  final String? label;
  final File? mask;
  final File? sticker;

  /// 能不能裁剪和调色。已经存好的照片只在写作页里换。
  final bool reshape;

  @override
  ConsumerState<PhotoEditorPage> createState() => _PhotoEditorPageState();
}

class _PhotoEditorPageState extends ConsumerState<PhotoEditorPage> {
  /// 涂抹和裁剪时看的图，够放大看清边缘。
  static const _viewSide = 1600;

  /// 裁剪后存下来的照片最长边。
  static const _photoSide = 4096;

  static const _colors = [0xFFFFFFFF, 0xFFFFF3DC, 0xFFFFD9DE, 0xFFD9ECFF, 0xFF4A3B36];
  static const _ratios = <(String, double?)>[('随意', null), ('1:1', 1), ('4:3', 4 / 3), ('3:4', 3 / 4)];

  late final _vision = ref.read(photoVisionProvider);
  late final _media = ref.read(mediaStoreProvider);
  late final List<_Tab> _tabs = [
    if (widget.stickers) ...[_Tab.cutout, _Tab.border],
    if (widget.reshape) ...[_Tab.crop, _Tab.tone],
  ];
  late _Tab _tab = _tabs.first;

  late File _photo = widget.photo;
  late File? _sticker = widget.sticker;
  late StickerStyle _style = widget.style;
  late bool _asPhoto = widget.asPhoto;
  ui.Image? _image;
  ui.Image? _mask;
  final _strokes = <MaskStroke>[];
  final _undone = <MaskStroke>[];
  PhotoAdjust _adjust = const PhotoAdjust();
  double? _ratio;
  bool _erase = true;
  double _brush = 28;

  /// 贴纸的蒙版或边框动过。
  bool _stickerChanged = false;
  bool _photoChanged = false;

  /// 正在做一件要等的事，期间不能再动。
  bool _busy = true;
  String? _error;
  int _files = 0;
  int _drawing = 0;
  Future<void> _drawn = Future.value();

  /// 算上涂抹的蒙版；[_mask] 是涂之前的。
  File? _maskFile;

  /// 又涂过或撤销过，[_maskFile] 要重写。
  bool _maskStale = false;

  bool get _changed =>
      _stickerChanged || _photoChanged || !_adjust.isIdentity || _asPhoto != widget.asPhoto;

  File _file(String name) => File(p.join(widget.workDir.path, '${identityHashCode(this)}-${_files++}-$name'));

  @override
  void initState() {
    super.initState();
    _maskFile = widget.mask;
    unawaited(_open());
  }

  @override
  void dispose() {
    _image?.dispose();
    _mask?.dispose();
    super.dispose();
  }

  Future<void> _open() async {
    try {
      final image = await decodeImage(await _photo.readAsBytes(), maxSide: _viewSide);
      final mask = _maskFile == null ? null : await decodeImage(await _maskFile!.readAsBytes(), maxSide: _viewSide);
      if (!mounted) {
        image.dispose();
        mask?.dispose();
        return;
      }
      setState(() {
        _image = image;
        _mask = mask;
        _busy = false;
      });
    } catch (_) {
      if (mounted) {
        setState(() {
          _busy = false;
          _error = '这张照片没能打开。';
        });
      }
    }
  }

  /// 做一件要等的事；出错就提示，照片和贴纸保持原样。
  Future<bool> _run(Future<void> Function() work, String failed) async {
    if (_busy) return false;
    setState(() => _busy = true);
    try {
      await work();
      return true;
    } catch (_) {
      if (mounted) showAppSnack(context, failed);
      return false;
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  void _setMask(ui.Image? mask, File? file) {
    _mask?.dispose();
    _mask = mask;
    _maskFile = file;
    _maskStale = false;
    _strokes.clear();
    _undone.clear();
  }

  /// 不管之前怎么涂的，重新自动抠一次。
  Future<void> _cutout() => _run(() async {
    final file = _file('mask.png');
    if (!await _vision.cutout(_photo, file)) {
      if (mounted) showAppSnack(context, '没找到主体。可以先裁近一点，再试一次。');
      return;
    }
    final mask = await decodeImage(await file.readAsBytes(), maxSide: _viewSide);
    if (!mounted) return mask.dispose();
    setState(() => _setMask(mask, file));
    _redraw();
    await _drawn;
  }, '没能抠出来，请稍后再试。');

  void _repaint(VoidCallback change) {
    setState(change);
    _maskStale = true;
    _redraw();
  }

  /// 按现在的蒙版和边框重画贴纸。连着改时只有最后一次算数。
  void _redraw() {
    final turn = ++_drawing;
    setState(() {
      _stickerChanged = true;
      _asPhoto = false;
    });
    _drawn = _drawn.then((_) => _draw(turn));
  }

  Future<void> _draw(int turn) async {
    final mask = _mask;
    if (!mounted || turn != _drawing || mask == null) return;
    try {
      if (_maskStale) {
        _maskStale = false;
        final baked = await bakeMask(mask, _strokes);
        final file = _file('mask.png');
        await file.writeAsBytes(await encodePng(baked));
        baked.dispose();
        _maskFile = file;
      }
      final out = _file('sticker.png');
      final ok = await _vision.drawSticker(_photo, _maskFile!, out, _style);
      if (mounted && turn == _drawing) setState(() => _sticker = ok ? out : null);
    } catch (_) {
      if (mounted && turn == _drawing) setState(() => _sticker = null);
    }
  }

  /// 把裁剪和调色落到照片上，贴纸的蒙版跟着一起裁。
  Future<void> _bake() async {
    final adjust = _adjust;
    final full = await decodeImage(await _photo.readAsBytes(), maxSide: _photoSide);
    final Uint8List png;
    try {
      final baked = await adjust.apply(full);
      png = await encodePng(baked);
      baked.dispose();
    } finally {
      full.dispose();
    }
    Uint8List bytes;
    try {
      bytes = await _media.compress(png, side: _photoSide, quality: 95);
      if (bytes.isEmpty) bytes = png;
    } catch (_) {
      bytes = png;
    }
    final photo = _file(identical(bytes, png) ? 'photo.png' : 'photo.jpg');
    await photo.writeAsBytes(bytes);

    var mask = _mask;
    File? maskFile;
    if (mask != null) {
      final now = await bakeMask(mask, _strokes);
      mask = await adjust.apply(now, recolor: false);
      now.dispose();
      maskFile = _file('mask.png');
      await maskFile.writeAsBytes(await encodePng(mask));
    }
    final image = await decodeImage(bytes, maxSide: _viewSide);
    if (!mounted) {
      image.dispose();
      mask?.dispose();
      return;
    }
    setState(() {
      _image?.dispose();
      _image = image;
      _photo = photo;
      _photoChanged = true;
      _adjust = const PhotoAdjust();
      _ratio = null;
      _setMask(mask, maskFile);
    });
    if (mask == null) return;
    final asPhoto = _asPhoto;
    _redraw();
    await _drawn;
    if (!mounted) return;
    setState(() {
      _asPhoto = asPhoto;
      // 主体全被裁掉了，等于没有贴纸，可以重新抠。
      if (_sticker == null) {
        _setMask(null, null);
        _stickerChanged = false;
      }
    });
  }

  Future<void> _go(_Tab tab) async {
    if (_busy || tab == _tab) return;
    if (!_adjust.isIdentity && !await _run(_bake, '没能改好这张照片，请再试一次。')) return;
    if (mounted) setState(() => _tab = tab);
  }

  /// 照片和贴纸都回到刚打开时的样子。
  Future<void> _restore() async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _drawing++;
      _photo = widget.photo;
      _sticker = widget.sticker;
      _style = widget.style;
      _asPhoto = widget.asPhoto;
      _adjust = const PhotoAdjust();
      _ratio = null;
      _stickerChanged = false;
      _photoChanged = false;
      _image?.dispose();
      _image = null;
      _setMask(null, widget.mask);
    });
    await _open();
  }

  Future<void> _done() async {
    if (_busy) return;
    if (!_adjust.isIdentity && !await _run(_bake, '没能改好这张照片，请再试一次。')) return;
    if (!await _run(() => _drawn, '贴纸没能画好，请再试一次。') || !mounted) return;
    if (!_asPhoto && _mask != null && _sticker == null) {
      showAppSnack(context, '贴纸里什么都没留下。补回一些，或改为显示照片。');
      return;
    }
    final sticker = _sticker, mask = _maskFile;
    Navigator.pop(context, PhotoEditResult(
      asPhoto: _asPhoto,
      photo: _photoChanged ? _photo : null,
      sticker: _stickerChanged && sticker != null && mask != null
          ? EditedSticker(mask: mask, sticker: sticker, style: _style)
          : null,
    ));
  }

  Future<void> _close() async {
    if (_changed) {
      final discard = await showDialog<bool>(
        context: context,
        builder: (dialog) => AlertDialog(
          title: const Text('放弃这次调整？'),
          content: const Text('照片和贴纸会保持调整前的样子。'),
          actions: [
            TextButton(onPressed: () => Navigator.pop(dialog), child: const Text('继续调整')),
            TextButton(onPressed: () => Navigator.pop(dialog, true), child: const Text('放弃调整')),
          ],
        ),
      );
      if (discard != true) return;
    }
    if (mounted) Navigator.pop(context);
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final ready = _image != null && !_busy;
    return PopScope<PhotoEditResult>(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) unawaited(_close());
      },
      child: Scaffold(
        backgroundColor: c.bg,
        appBar: AppBar(
          backgroundColor: c.bg,
          leading: IconButton(onPressed: _close, tooltip: '取消', icon: const Icon(Icons.close_rounded)),
          title: Text(widget.label ?? '调整照片', style: const TextStyle(fontSize: 17, fontWeight: FontWeight.w800)),
          actions: [
            if (_changed)
              IconButton(
                key: const ValueKey('photo-restore'),
                onPressed: _busy ? null : _restore,
                tooltip: '恢复到打开时的样子',
                icon: const Icon(Icons.settings_backup_restore_rounded),
              ),
            TextButton(
              key: const ValueKey('photo-done'),
              onPressed: ready ? _done : null,
              style: TextButton.styleFrom(foregroundColor: c.pInk),
              child: const Text('完成'),
            ),
            const SizedBox(width: 4),
          ],
        ),
        body: SafeArea(
          child: Column(
            children: [
              Expanded(
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(12, 4, 12, 12),
                  child: Stack(
                    fit: StackFit.expand,
                    children: [
                      if (_error != null)
                        Center(child: Text(_error!, style: TextStyle(color: c.danger)))
                      else if (_image != null)
                        AbsorbPointer(absorbing: _busy, child: _canvas(c)),
                      if (_busy) const Center(child: CircularProgressIndicator()),
                    ],
                  ),
                ),
              ),
              Container(
                color: c.surface,
                padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    AbsorbPointer(
                      absorbing: !ready,
                      // 换工具时上面的画面不跟着变大变小。
                      child: SizedBox(height: 208, child: SingleChildScrollView(child: _tools(c))),
                    ),
                    if (_tabs.length > 1) _tabBar(c),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _tabBar(AppColors c) => Row(
    children: [
      for (final tab in _tabs)
        Expanded(
          child: Semantics(
            button: true,
            selected: tab == _tab,
            child: InkWell(
              key: ValueKey('photo-tab-${tab.name}'),
              borderRadius: BorderRadius.circular(14),
              onTap: () => _go(tab),
              child: Container(
                constraints: const BoxConstraints(minHeight: 48),
                decoration: BoxDecoration(
                  color: tab == _tab ? c.pTint : null,
                  borderRadius: BorderRadius.circular(14),
                ),
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    Icon(tab.icon, size: 20, color: tab == _tab ? c.pInk : c.text2),
                    Text(tab.label, style: TextStyle(
                      fontSize: 12, fontWeight: FontWeight.w700, color: tab == _tab ? c.pInk : c.text2)),
                  ],
                ),
              ),
            ),
          ),
        ),
    ],
  );

  Widget _canvas(AppColors c) {
    final image = _image!;
    final mask = _mask;
    Widget photo() => RawImage(image: image, fit: BoxFit.contain, filterQuality: FilterQuality.medium);
    return switch (_tab) {
      _Tab.cutout when mask != null => MaskCanvas(
        photo: image,
        mask: mask,
        strokes: _strokes,
        erase: _erase,
        brush: _brush,
        paper: c.surface,
        onStroke: (stroke) => _repaint(() {
          _strokes.add(stroke);
          _undone.clear();
        }),
      ),
      _Tab.cutout => InteractiveViewer(maxScale: 8, child: Center(child: photo())),
      _Tab.border => PaperPage(
        padding: const EdgeInsets.all(28),
        child: Center(child: _sticker == null ? photo() : PhotoSticker(file: _sticker!)),
      ),
      _Tab.crop => Center(
        child: AspectRatio(
          aspectRatio: _turnedSize.aspectRatio,
          child: Stack(
            fit: StackFit.expand,
            children: [
              Transform.flip(
                flipX: _adjust.flipped,
                child: RotatedBox(quarterTurns: _adjust.turns, child: RawImage(image: image, fit: BoxFit.fill)),
              ),
              CropFrame(
                crop: _adjust.crop,
                ratio: _ratio,
                onChanged: (crop) => setState(() => _adjust = _adjust.copyWith(crop: crop)),
              ),
            ],
          ),
        ),
      ),
      _Tab.tone => Center(child: ColorFiltered(colorFilter: _adjust.colorFilter, child: photo())),
    };
  }

  Size get _turnedSize {
    final image = _image!;
    final w = image.width.toDouble(), h = image.height.toDouble();
    return _adjust.turns.isOdd ? Size(h, w) : Size(w, h);
  }

  Widget _tools(AppColors c) => switch (_tab) {
    _Tab.cutout || _Tab.border when _mask == null => _noSticker(c),
    _Tab.cutout => _cutoutTools(c),
    _Tab.border => _borderTools(c),
    _Tab.crop => _cropTools(c),
    _Tab.tone => _toneTools(c),
  };

  Widget _noSticker(AppColors c) => Column(
    children: [
      const SizedBox(height: 8),
      Text('这张照片在时光里显示原图。', style: TextStyle(color: c.text2, height: 1.5)),
      const SizedBox(height: 12),
      FilledButton.icon(
        key: const ValueKey('make-sticker'),
        onPressed: _cutout,
        icon: const Icon(Icons.content_cut_rounded, size: 18),
        label: const Text('做成贴纸'),
      ),
    ],
  );

  /// 时光里显示哪一种，两个贴纸工具页都有。
  Widget _shownAs() => Row(
    children: [
      const Expanded(child: Text('时光里显示', style: TextStyle(fontWeight: FontWeight.w700))),
      _pick('贴纸', !_asPhoto, () => setState(() => _asPhoto = false)),
      const SizedBox(width: 8),
      _pick('照片', _asPhoto, () => setState(() => _asPhoto = true)),
    ],
  );

  Widget _pick(String label, bool selected, VoidCallback onTap) => ChoiceChip(
    label: Text(label),
    selected: selected,
    showCheckmark: false,
    selectedColor: context.colors.pTint2,
    onSelected: (_) => onTap(),
  );

  Widget _slider(String label, double value, double min, double max, ValueChanged<double> onChanged,
          {ValueChanged<double>? onEnd, String? key}) =>
      Row(
        children: [
          SizedBox(width: 44, child: Text(label, style: const TextStyle(fontWeight: FontWeight.w700))),
          Expanded(
            child: Slider(
              key: key == null ? null : ValueKey(key),
              value: value, min: min, max: max, onChanged: onChanged, onChangeEnd: onEnd,
              semanticFormatterCallback: (v) => '$label ${((v - min) / (max - min) * 100).round()}%',
            ),
          ),
        ],
      );

  Widget _cutoutTools(AppColors c) => Column(
    children: [
      _shownAs(),
      const SizedBox(height: 4),
      Row(
        children: [
          // 贴到时光里差不多这么大，缩小后看着干净就行。
          Container(
            key: const ValueKey('sticker-preview'),
            width: 76, height: 76,
            padding: const EdgeInsets.all(4),
            decoration: BoxDecoration(
              color: c.bg, borderRadius: BorderRadius.circular(12), border: Border.all(color: c.lineSoft)),
            child: _sticker == null ? null : PhotoSticker(file: _sticker!),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              children: [
                Row(
                  children: [
                    _pick('擦掉', _erase, () => setState(() => _erase = true)),
                    const SizedBox(width: 8),
                    _pick('补回', !_erase, () => setState(() => _erase = false)),
                    const Spacer(),
                    IconButton(
                      key: const ValueKey('mask-undo'),
                      tooltip: '撤销',
                      onPressed: _strokes.isEmpty ? null : () => _repaint(() => _undone.add(_strokes.removeLast())),
                      icon: const Icon(Icons.undo_rounded),
                    ),
                    IconButton(
                      key: const ValueKey('mask-redo'),
                      tooltip: '重做',
                      onPressed: _undone.isEmpty ? null : () => _repaint(() => _strokes.add(_undone.removeLast())),
                      icon: const Icon(Icons.redo_rounded),
                    ),
                  ],
                ),
                _slider('笔刷', _brush, 8, 72, (v) => setState(() => _brush = v)),
              ],
            ),
          ),
        ],
      ),
      Row(
        children: [
          Expanded(
            child: Text('在图上涂抹修边，两根手指可以放大。贴纸的改动只在这部手机上，账本成员仍能看到整张照片。', style: TextStyle(color: c.text2, fontSize: 12)),
          ),
          TextButton(
            key: const ValueKey('recut'),
            onPressed: _cutout,
            style: TextButton.styleFrom(foregroundColor: c.pInk),
            child: const Text('重新抠'),
          ),
        ],
      ),
    ],
  );

  void _restyle(StickerStyle style) {
    setState(() => _style = style);
    _redraw();
  }

  Widget _borderTools(AppColors c) => Column(
    children: [
      _shownAs(),
      _slider('粗细', _style.edge, 0, StickerStyle.maxEdge,
          (v) => setState(() => _style = _style.copyWith(edge: v)), onEnd: (_) => _redraw(), key: 'sticker-edge'),
      Row(
        children: [
          const SizedBox(width: 44, child: Text('颜色', style: TextStyle(fontWeight: FontWeight.w700))),
          for (final (i, color) in _colors.indexed)
            Semantics(
              button: true,
              selected: _style.color == color,
              label: const ['白色', '奶油色', '粉色', '浅蓝', '深棕'][i],
              child: GestureDetector(
                key: ValueKey('sticker-color-$i'),
                behavior: HitTestBehavior.opaque,
                onTap: () => _restyle(_style.copyWith(color: color)),
                child: SizedBox(
                  width: 42, height: 44,
                  child: Center(
                    child: Container(
                      width: 28, height: 28,
                      decoration: BoxDecoration(
                        color: Color(color),
                        shape: BoxShape.circle,
                        border: Border.all(
                          color: _style.color == color ? c.pInk : c.border, width: _style.color == color ? 2.5 : 1),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          const Spacer(),
          _pick('影子', _style.shadow, () => _restyle(_style.copyWith(shadow: !_style.shadow))),
        ],
      ),
      Align(
        alignment: Alignment.centerLeft,
        child: Text('以后新加的照片会沿用这个边框。', style: TextStyle(color: c.text2, fontSize: 12)),
      ),
    ],
  );

  Widget _cropTools(AppColors c) => Column(
    children: [
      Row(
        children: [
          for (final (label, ratio) in _ratios)
            Padding(
              padding: const EdgeInsets.only(right: 8),
              child: _pick(label, _ratio == ratio, () => setState(() {
                _ratio = ratio;
                _adjust = _adjust.copyWith(crop: CropFrame.largest(ratio, _turnedSize));
              })),
            ),
        ],
      ),
      const SizedBox(height: 8),
      Row(
        children: [
          TextButton.icon(
            key: const ValueKey('photo-rotate'),
            style: TextButton.styleFrom(foregroundColor: c.pInk),
            onPressed: () => setState(() {
              // 翻过的图，屏幕上的顺时针在照片上是反的。
              _adjust = _adjust.copyWith(turns: (_adjust.turns + (_adjust.flipped ? 3 : 1)) % 4);
              _adjust = _adjust.copyWith(crop: CropFrame.largest(_ratio, _turnedSize));
            }),
            icon: const Icon(Icons.rotate_90_degrees_cw_outlined),
            label: const Text('旋转'),
          ),
          TextButton.icon(
            key: const ValueKey('photo-flip'),
            style: TextButton.styleFrom(foregroundColor: c.pInk),
            onPressed: () => setState(() {
              final crop = _adjust.crop;
              _adjust = _adjust.copyWith(
                flipped: !_adjust.flipped,
                crop: Rect.fromLTRB(1 - crop.right, crop.top, 1 - crop.left, crop.bottom),
              );
            }),
            icon: const Icon(Icons.flip_rounded),
            label: const Text('左右翻'),
          ),
        ],
      ),
      Align(
        alignment: Alignment.centerLeft,
        child: Text('拖动边角裁剪。手机相册里的原图不受影响。', style: TextStyle(color: c.text2, fontSize: 12)),
      ),
    ],
  );

  Widget _toneTools(AppColors c) => Column(
    children: [
      _slider('亮度', _adjust.brightness, -1, 1,
          (v) => setState(() => _adjust = _adjust.copyWith(brightness: v)), key: 'tone-brightness'),
      _slider('对比', _adjust.contrast, -1, 1,
          (v) => setState(() => _adjust = _adjust.copyWith(contrast: v)), key: 'tone-contrast'),
      _slider('鲜艳', _adjust.saturation, -1, 1,
          (v) => setState(() => _adjust = _adjust.copyWith(saturation: v)), key: 'tone-saturation'),
    ],
  );
}
