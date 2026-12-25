import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:material_ui/material_ui.dart';

import '../../../ai/ai_import_job.dart';
import '../../../ai/brain/amount_check.dart';
import '../../../core/theme/app_colors.dart';
import '../../../core/theme/app_tints.dart';

/// 金额核对要给用户看的东西：结论、原图上的位置、这批图片的路径。
class AmountReview {
  const AmountReview({required this.check, this.shots = const [], this.imagePaths = const []});

  final AmountCheck check;
  final List<AmountShot> shots;
  final List<String> imagePaths;

  bool get blocks => check.level == AmountCheckLevel.block;
  bool get discountDoubt => check.issues.any((i) => i.field == 'discount');
}

/// 金额下面的核对卡：红色要点「没错」才能存，黄色只提醒，算出来的金额写出算式。
/// [confirmed] 是用户点过确认或自己改过金额。
class AmountReviewCard extends StatelessWidget {
  const AmountReviewCard({
    super.key,
    required this.review,
    required this.confirmed,
    required this.onConfirm,
    required this.onEdit,
    required this.onOpenImage,
  });

  final AmountReview review;
  final bool confirmed;
  final VoidCallback onConfirm;
  final VoidCallback onEdit;

  /// 点截图看整张，参数是第几张图。
  final void Function(int image) onOpenImage;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final check = review.check;
    if (check.issues.isEmpty) {
      if (check.formula.isEmpty || confirmed) return const SizedBox.shrink();
      return _line(c, Icons.calculate_outlined, check.formula, c.text2, 'amount-review-formula');
    }
    if (confirmed) {
      return _line(c, Icons.check_circle_rounded, '已核对', c.successInk, 'amount-review-done');
    }
    final red = review.blocks;
    final ink = red ? c.dangerInk : c.warningInk;
    final shots = [
      if (check.issues.any((i) => i.field != 'discount'))
        for (final s in review.shots.take(3))
          if (s.image < review.imagePaths.length) s,
    ];
    return Container(
      key: const ValueKey('amount-review'),
      width: double.infinity,
      margin: const EdgeInsets.symmetric(vertical: 4),
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: red ? c.dangerTint : c.warningTint,
        borderRadius: BorderRadius.circular(16),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (final (i, issue) in check.issues.indexed)
            Padding(
              padding: EdgeInsets.only(left: 2, top: i == 0 ? 0 : 4),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Icon(
                    issue.level == AmountCheckLevel.block
                        ? Icons.error_outline_rounded
                        : Icons.info_outline_rounded,
                    size: 17,
                    color: ink,
                  ),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      issue.message,
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w800,
                        color: ink,
                        height: 1.3,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          if (check.formula.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(left: 25, top: 3),
              child: Text(
                check.formula,
                style: TextStyle(fontSize: 12, fontWeight: FontWeight.w700, color: c.text2),
              ),
            ),
          if (shots.isNotEmpty) ...[
            const SizedBox(height: 8),
            // 几处拼成一块，像把截图剪下来摆在一起。
            ClipRRect(
              borderRadius: BorderRadius.circular(11),
              child: Column(
                children: [
                  for (final (i, s) in shots.indexed) ...[
                    if (i > 0) const SizedBox(height: 2),
                    Semantics(
                      button: true,
                      label: '第 ${s.image + 1} 张图：${s.text}',
                      child: GestureDetector(
                        key: ValueKey('amount-shot-$i'),
                        behavior: HitTestBehavior.opaque,
                        onTap: () => onOpenImage(s.image),
                        child: _ShotImage(path: review.imagePaths[s.image], box: s.box),
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ],
          if (red) ...[
            const SizedBox(height: 10),
            Row(
              children: [
                Expanded(
                  child: OutlinedButton(
                    key: const ValueKey('amount-edit'),
                    style: OutlinedButton.styleFrom(
                      backgroundColor: c.surface,
                      foregroundColor: c.text,
                    ),
                    onPressed: onEdit,
                    child: const Text('改金额', style: TextStyle(fontWeight: FontWeight.w800)),
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: FilledButton(
                    key: const ValueKey('amount-confirm'),
                    onPressed: onConfirm,
                    child: const Text('没错', style: TextStyle(fontWeight: FontWeight.w800)),
                  ),
                ),
              ],
            ),
          ],
        ],
      ),
    );
  }

  Widget _line(AppColors c, IconData icon, String text, Color color, String key) => Padding(
    padding: const EdgeInsets.only(top: 2, bottom: 4),
    child: Row(
      key: ValueKey(key),
      mainAxisAlignment: MainAxisAlignment.center,
      children: [
        Icon(icon, size: 14, color: color),
        const SizedBox(width: 4),
        Flexible(
          child: Text(
            text,
            style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w700, color: color),
          ),
        ),
      ],
    ),
  );
}

/// 原图上那一行，左右取满，方便看清旁边的标签；认出的位置画个框。
class _ShotImage extends StatefulWidget {
  const _ShotImage({required this.path, required this.box});

  final String path;
  final Rect box;

  @override
  State<_ShotImage> createState() => _ShotImageState();
}

class _ShotImageState extends State<_ShotImage> {
  ({ui.Image image, Rect mark})? _shot;
  bool _failed = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void didUpdateWidget(_ShotImage old) {
    super.didUpdateWidget(old);
    if (old.path != widget.path || old.box != widget.box) _load();
  }

  Future<void> _load() async {
    final (path, box) = (widget.path, widget.box);
    try {
      final shot = await cropLine(path, box);
      if (!mounted || path != widget.path || box != widget.box) {
        shot.image.dispose();
        return;
      }
      setState(() {
        _shot?.image.dispose();
        _shot = shot;
      });
    } catch (_) {
      if (mounted) setState(() => _failed = true);
    }
  }

  @override
  void dispose() {
    _shot?.image.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final shot = _shot;
    if (shot == null) {
      // 图片还没读好先占个位，读不出来就只剩下面那行字。
      return _failed ? const SizedBox.shrink() : Container(height: 44, color: c.surface2);
    }
    return AspectRatio(
      aspectRatio: shot.image.width / shot.image.height,
      child: CustomPaint(painter: _ShotPainter(shot.image, shot.mark, c.danger)),
    );
  }
}

class _ShotPainter extends CustomPainter {
  _ShotPainter(this.image, this.mark, this.color);

  final ui.Image image;
  final Rect mark;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    paintImage(canvas: canvas, rect: Offset.zero & size, image: image, fit: BoxFit.fill);
    final k = size.width / image.width;
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        Rect.fromLTRB(mark.left * k, mark.top * k, mark.right * k, mark.bottom * k).inflate(2),
        const Radius.circular(4),
      ),
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.5
        ..color = color,
    );
  }

  @override
  bool shouldRepaint(_ShotPainter old) => old.image != image || old.mark != mark;
}

/// 从原图裁出 [box] 所在的一条（上下多留一点）；[mark] 是 [box] 在裁出来的图里的位置。
/// 超长截图先缩小再解码，免得占太多内存。
Future<({ui.Image image, Rect mark})> cropLine(String path, Rect box) async {
  const maxPixels = 12e6;
  var scale = 1.0;
  final codec = await ui.instantiateImageCodecWithSize(
    await ui.ImmutableBuffer.fromFilePath(path),
    getTargetSize: (w, h) {
      scale = math.min(1, math.sqrt(maxPixels / (w * h)));
      return ui.TargetImageSize(width: (w * scale).round(), height: (h * scale).round());
    },
  );
  final full = (await codec.getNextFrame()).image;
  codec.dispose();
  try {
    final line = Rect.fromLTRB(
      box.left * scale,
      box.top * scale,
      box.right * scale,
      box.bottom * scale,
    );
    final pad = math.max(line.height * 0.6, 12.0);
    final top = (line.top - pad).clamp(0.0, full.height - 1.0).floorToDouble();
    final bottom = (line.bottom + pad).clamp(top + 1, full.height.toDouble()).ceilToDouble();
    final size = Size(full.width.toDouble(), bottom - top);
    final recorder = ui.PictureRecorder();
    Canvas(
      recorder,
    ).drawImageRect(full, Rect.fromLTRB(0, top, size.width, bottom), Offset.zero & size, Paint());
    final picture = recorder.endRecording();
    final image = await picture.toImage(size.width.toInt(), size.height.toInt());
    picture.dispose();
    return (image: image, mark: line.translate(0, -top));
  } finally {
    full.dispose();
  }
}
