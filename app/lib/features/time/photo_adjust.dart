import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

/// 对照片的一次裁剪、旋转和调色。
class PhotoAdjust {
  const PhotoAdjust({
    this.turns = 0, this.flipped = false, this.crop = full,
    this.brightness = 0, this.contrast = 0, this.saturation = 0,
  });

  static const full = ui.Rect.fromLTWH(0, 0, 1, 1);

  /// 顺时针转了几个 90 度，先转再左右翻。
  final int turns;
  final bool flipped;

  /// 转和翻之后留下的部分，按宽高的比例算。
  final ui.Rect crop;

  /// 都是 -1 到 1，0 是不变。
  final double brightness;
  final double contrast;
  final double saturation;

  bool get recolors => brightness != 0 || contrast != 0 || saturation != 0;
  bool get reshapes => turns % 4 != 0 || flipped || crop != full;
  bool get isIdentity => !recolors && !reshapes;

  PhotoAdjust copyWith({
    int? turns, bool? flipped, ui.Rect? crop, double? brightness, double? contrast, double? saturation,
  }) => PhotoAdjust(
    turns: turns ?? this.turns,
    flipped: flipped ?? this.flipped,
    crop: crop ?? this.crop,
    brightness: brightness ?? this.brightness,
    contrast: contrast ?? this.contrast,
    saturation: saturation ?? this.saturation,
  );

  ui.ColorFilter get colorFilter {
    final gain = 1 + contrast * 0.5;
    final s = 1 + saturation;
    final shift = 127.5 * (1 - gain) + brightness * 80;
    final r = 0.2126 * (1 - s), g = 0.7152 * (1 - s), b = 0.0722 * (1 - s);
    return ui.ColorFilter.matrix([
      gain * (r + s), gain * g, gain * b, 0, shift,
      gain * r, gain * (g + s), gain * b, 0, shift,
      gain * r, gain * g, gain * (b + s), 0, shift,
      0, 0, 0, 1, 0,
    ]);
  }

  /// 画成新图。蒙版跟着照片一起裁和转，但不调色，用 [recolor] 关掉。
  Future<ui.Image> apply(ui.Image source, {bool recolor = true}) async {
    final w = source.width.toDouble(), h = source.height.toDouble();
    final sideways = turns.isOdd;
    final tw = sideways ? h : w, th = sideways ? w : h;
    final outW = math.max(1, (crop.width * tw).round()), outH = math.max(1, (crop.height * th).round());
    final recorder = ui.PictureRecorder();
    final canvas = ui.Canvas(recorder)
      ..translate(-crop.left * tw, -crop.top * th)
      ..translate(tw / 2, th / 2)
      ..scale(flipped ? -1 : 1, 1)
      ..rotate(turns % 4 * math.pi / 2);
    final paint = ui.Paint()..filterQuality = ui.FilterQuality.high;
    if (recolor && recolors) paint.colorFilter = colorFilter;
    canvas.drawImage(source, ui.Offset(-w / 2, -h / 2), paint);
    final picture = recorder.endRecording();
    try {
      return await picture.toImage(outW, outH);
    } finally {
      picture.dispose();
    }
  }
}

/// 解码图片文件，长边不超过 [maxSide]；相机照片会自动转正。
Future<ui.Image> decodeImage(Uint8List bytes, {required int maxSide}) async {
  final buffer = await ui.ImmutableBuffer.fromUint8List(bytes);
  final codec = await ui.instantiateImageCodecWithSize(buffer, getTargetSize: (w, h) {
    final scale = math.min(1.0, maxSide / math.max(w, h));
    return ui.TargetImageSize(width: math.max(1, (w * scale).round()), height: math.max(1, (h * scale).round()));
  });
  try {
    return (await codec.getNextFrame()).image;
  } finally {
    codec.dispose();
  }
}

Future<Uint8List> encodePng(ui.Image image) async {
  final data = await image.toByteData(format: ui.ImageByteFormat.png);
  if (data == null) throw StateError('图片没能导出');
  return data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes);
}
