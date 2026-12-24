import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import '../../core/theme/app_colors.dart';
import '../../core/theme/app_tints.dart';

/// 分类占比的系列色：固定顺序、亮/暗两套各自校验过（相邻色在色弱下也分得开），
/// 不随主题的马卡龙色走——那些糖果色太浅，做图形填充在白底上分不清。
/// 第 [maxSlices] 名之后合并成「其他」，用中性灰。
const _seriesLight = <Color>[
  Color(0xFF257DE0), // 蓝
  Color(0xFFF47230), // 橙
  Color(0xFF00B894), // 青
  Color(0xFFF2A600), // 黄
  Color(0xFFEE7FAC), // 粉
  Color(0xFF008A17), // 绿
  Color(0xFF6A4CE2), // 紫
];
const _seriesDark = <Color>[
  Color(0xFF338CED),
  Color(0xFFE76624),
  Color(0xFF00A888),
  Color(0xFFD28E05),
  Color(0xFFE24D8B),
  Color(0xFF0AAC23),
  Color(0xFF9887EF),
];

/// 环形图最多单独画几块，其余合并成「其他」。
const int maxSlices = 7;

bool _isDark(AppColors c) => c.surface.computeLuminance() < 0.3;

/// 第 [rank] 名分类的颜色；超过 [maxSlices] 的统一为「其他」灰。
Color seriesColor(AppColors c, int rank) {
  if (rank >= maxSlices) return otherSliceColor(c);
  return (_isDark(c) ? _seriesDark : _seriesLight)[rank];
}

Color otherSliceColor(AppColors c) => Color.lerp(c.surface, c.text2, 0.45)!;

/// 环形图上的一块。
class DonutSlice {
  const DonutSlice(this.value, this.color);
  final double value;
  final Color color;
}

/// 分类占比环形图：块之间留 2px 表面色缝隙，中间放总额。
class DonutChart extends StatelessWidget {
  const DonutChart({
    super.key,
    required this.slices,
    required this.center,
    this.size = 148,
    this.thickness = 20,
  });

  final List<DonutSlice> slices;
  final Widget center;
  final double size;
  final double thickness;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return SizedBox(
      width: size,
      height: size,
      child: CustomPaint(
        painter: _DonutPainter(
          slices: slices,
          thickness: thickness,
          track: c.surface2,
          gap: c.surface,
        ),
        child: Center(
          child: Padding(
            padding: EdgeInsets.all(thickness + 6),
            child: center,
          ),
        ),
      ),
    );
  }
}

class _DonutPainter extends CustomPainter {
  _DonutPainter({
    required this.slices,
    required this.thickness,
    required this.track,
    required this.gap,
  });

  final List<DonutSlice> slices;
  final double thickness;
  final Color track;
  final Color gap;

  @override
  void paint(Canvas canvas, Size size) {
    final radius = (math.min(size.width, size.height) - thickness) / 2;
    final center = size.center(Offset.zero);
    final rect = Rect.fromCircle(center: center, radius: radius);
    final total = slices.fold<double>(0, (s, e) => s + math.max(0, e.value));
    final paint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = thickness
      ..isAntiAlias = true;
    canvas.drawCircle(center, radius, paint..color = track);
    if (total <= 0) return;

    var startAngle = -math.pi / 2;
    final visible = slices.where((s) => s.value > 0).toList();
    for (final s in visible) {
      final sweep = s.value / total * math.pi * 2;
      canvas.drawArc(rect, startAngle, sweep, false, paint..color = s.color);
      startAngle += sweep;
    }
    if (visible.length < 2) return;
    // 块与块之间 2px 表面色缝隙。
    final gapPaint = Paint()
      ..color = gap
      ..strokeWidth = 2
      ..isAntiAlias = true;
    var angle = -math.pi / 2;
    final inner = radius - thickness / 2 - 1;
    final outer = radius + thickness / 2 + 1;
    for (final s in visible) {
      final dir = Offset(math.cos(angle), math.sin(angle));
      canvas.drawLine(center + dir * inner, center + dir * outer, gapPaint);
      angle += s.value / total * math.pi * 2;
    }
  }

  @override
  bool shouldRepaint(_DonutPainter old) =>
      old.thickness != thickness ||
      old.track != track ||
      old.gap != gap ||
      !_sameSlices(old.slices, slices);

  bool _sameSlices(List<DonutSlice> a, List<DonutSlice> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i].value != b[i].value || a[i].color != b[i].color) return false;
    }
    return true;
  }
}

/// 趋势柱状图：单系列；选中的柱（默认最高）用实色，其余用浅色；
/// 虚线是平均值。点按/拖动某根柱子会回调 [onSelect]。
class TrendBarChart extends StatelessWidget {
  const TrendBarChart({
    super.key,
    required this.values,
    required this.selectedIndex,
    required this.averageCents,
    required this.axisLabelOf,
    required this.color,
    this.onSelect,
    this.height = 150,
  });

  final List<int> values;
  final int? selectedIndex;
  final int averageCents;

  /// 返回 null 表示该位置不标刻度。
  final String? Function(int index) axisLabelOf;
  final Color color;
  final ValueChanged<int>? onSelect;
  final double height;

  int? _indexAt(double dx, double width) {
    if (values.isEmpty || width <= 0) return null;
    final i = (dx / width * values.length).floor();
    return i.clamp(0, values.length - 1);
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    const axisHeight = 16.0;
    return LayoutBuilder(
      builder: (context, constraints) {
        final width = constraints.maxWidth;
        void hit(Offset p) {
          final i = _indexAt(p.dx, width);
          if (i != null) onSelect?.call(i);
        }

        return GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTapDown: (d) => hit(d.localPosition),
          onHorizontalDragUpdate: (d) => hit(d.localPosition),
          child: SizedBox(
            height: height,
            width: width,
            child: CustomPaint(
              painter: _BarsPainter(
                values: values,
                selected: selectedIndex,
                average: averageCents,
                barColor: color,
                mutedColor: Color.lerp(c.surface, color, 0.32)!,
                gridColor: c.lineSoft,
                avgColor: c.text2,
                labelStyle: DefaultTextStyle.of(context).style.copyWith(
                  fontSize: 9,
                  color: c.text2,
                ),
                axisHeight: axisHeight,
                axisLabelOf: axisLabelOf,
              ),
            ),
          ),
        );
      },
    );
  }
}

class _BarsPainter extends CustomPainter {
  _BarsPainter({
    required this.values,
    required this.selected,
    required this.average,
    required this.barColor,
    required this.mutedColor,
    required this.gridColor,
    required this.avgColor,
    required this.labelStyle,
    required this.axisHeight,
    required this.axisLabelOf,
  });

  final List<int> values;
  final int? selected;
  final int average;
  final Color barColor;
  final Color mutedColor;
  final Color gridColor;
  final Color avgColor;
  final TextStyle labelStyle;
  final double axisHeight;
  final String? Function(int) axisLabelOf;

  @override
  void paint(Canvas canvas, Size size) {
    if (values.isEmpty) return;
    final plotH = size.height - axisHeight;
    final maxV = values.fold<int>(0, math.max);
    final top = math.max(maxV, average).toDouble();
    final slot = size.width / values.length;
    // 柱子之间至少 2px 缝；柱宽上限 22px，避免年模式太胖。
    final barW = math.max(2.0, math.min(22.0, slot - 2.0));
    final radius = Radius.circular(math.min(4.0, barW / 2));

    // 基线。
    canvas.drawLine(
      Offset(0, plotH + 0.5),
      Offset(size.width, plotH + 0.5),
      Paint()
        ..color = gridColor
        ..strokeWidth = 1,
    );

    if (top > 0) {
      for (var i = 0; i < values.length; i++) {
        final v = values[i];
        if (v <= 0) continue;
        final h = math.max(2.0, v / top * (plotH - 6));
        final x = i * slot + (slot - barW) / 2;
        final rect = RRect.fromRectAndCorners(
          Rect.fromLTWH(x, plotH - h, barW, h),
          topLeft: radius,
          topRight: radius,
        );
        canvas.drawRRect(
          rect,
          Paint()..color = i == selected ? barColor : mutedColor,
        );
      }

      // 平均线（虚线）。
      if (average > 0) {
        final y = plotH - average / top * (plotH - 6);
        final dash = Paint()
          ..color = avgColor.withValues(alpha: 0.75)
          ..strokeWidth = 1.2;
        for (double x = 0; x < size.width; x += 7) {
          canvas.drawLine(
            Offset(x, y),
            Offset(math.min(x + 4, size.width), y),
            dash,
          );
        }
      }
    }

    // 刻度文字（只标部分位置）。
    for (var i = 0; i < values.length; i++) {
      final label = axisLabelOf(i);
      if (label == null) continue;
      final tp = TextPainter(
        text: TextSpan(
          text: label,
          style: labelStyle.copyWith(
            fontWeight: i == selected ? FontWeight.w800 : FontWeight.w600,
          ),
        ),
        textDirection: TextDirection.ltr,
      )..layout();
      var dx = i * slot + slot / 2 - tp.width / 2;
      dx = dx.clamp(0.0, size.width - tp.width);
      tp.paint(canvas, Offset(dx, plotH + 4));
    }
  }

  @override
  bool shouldRepaint(_BarsPainter old) =>
      old.selected != selected ||
      old.average != average ||
      old.barColor != barColor ||
      old.mutedColor != mutedColor ||
      old.gridColor != gridColor ||
      old.labelStyle != labelStyle ||
      !identical(old.values, values);
}
