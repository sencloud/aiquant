import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../../models/price_action.dart';
import '../../../services/price_action_engine.dart';
import '../../../theme/app_theme.dart';

/// 盘感练习的 K 线：只画「已经能看到的部分」。
///
/// 和看盘页的交互式 K 线不同，这里刻意不可缩放、不可拖动——出题要的是同一
/// 个视角，玩家不能靠放大缩小给自己找答案。图上只放三样东西：
/// 前高/前低两条虚线、出题那根的标记、揭晓后的未来区间。
class PaChart extends StatelessWidget {
  const PaChart({
    super.key,
    required this.bars,
    required this.questionIndex,
    required this.revealedFuture,
    this.structure,
  });

  final List<PaBar> bars;

  /// 关键那根在 [bars] 里的下标。
  final int questionIndex;

  /// 已经揭晓的未来根数（0 表示还在答题）。
  final int revealedFuture;
  final PaStructure? structure;

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) => CustomPaint(
        size: Size(constraints.maxWidth, constraints.maxHeight),
        painter: _PaChartPainter(
          bars: bars,
          questionIndex: questionIndex,
          revealedFuture: revealedFuture,
          structure: structure,
        ),
      ),
    );
  }
}

class _PaChartPainter extends CustomPainter {
  _PaChartPainter({
    required this.bars,
    required this.questionIndex,
    required this.revealedFuture,
    required this.structure,
  });

  final List<PaBar> bars;
  final int questionIndex;
  final int revealedFuture;
  final PaStructure? structure;

  static const _axisWidth = 46.0;
  static const _topPad = 12.0;
  static const _bottomPad = 10.0;

  @override
  void paint(Canvas canvas, Size size) {
    if (bars.isEmpty) return;
    final plotW = size.width - _axisWidth;
    final plotH = size.height - _topPad - _bottomPad;
    if (plotW <= 0 || plotH <= 0) return;

    final count = bars.length;
    final barW = plotW / count;
    final bodyW = (barW * 0.62).clamp(1.0, 11.0);
    // questionIndex 可能等于 bars.length：那一根还没推进来，图上不画标记。
    final markerIndex = questionIndex >= 0 && questionIndex < count ? questionIndex : null;

    // y 轴范围：可见 K 线 + 两条结构线，留 8% 余量。
    var lo = bars.first.low;
    var hi = bars.first.high;
    for (final bar in bars) {
      lo = math.min(lo, bar.low);
      hi = math.max(hi, bar.high);
    }
    final s = structure;
    if (s != null) {
      lo = math.min(lo, s.priorLow);
      hi = math.max(hi, s.priorHigh);
    }
    final span = math.max(hi - lo, 1e-6);
    lo -= span * 0.08;
    hi += span * 0.08;
    final priceSpan = hi - lo;

    double yOf(double price) => _topPad + (hi - price) / priceSpan * plotH;
    double xOf(int index) => (index + 0.5) * barW;

    // 网格 + 右侧价格。
    final gridPaint = Paint()
      ..color = const Color(0xFFF0F0F0)
      ..strokeWidth = 0.5;
    for (var i = 0; i <= 3; i++) {
      final price = lo + priceSpan * i / 3;
      final y = yOf(price);
      canvas.drawLine(Offset(0, y), Offset(plotW, y), gridPaint);
      _text(
        canvas,
        _price(price),
        Offset(plotW + 5, y - 6),
        color: AppColors.textTertiary,
        size: 9.5,
        align: TextAlign.left,
        maxWidth: _axisWidth - 8,
      );
    }

    // 未来区间底纹：揭晓后才知道的那几根，用浅金底标记出来。
    if (revealedFuture > 0 && markerIndex != null) {
      final startX = xOf(markerIndex) + barW / 2;
      final band = Rect.fromLTRB(
        startX,
        _topPad - 6,
        plotW,
        _topPad + plotH + 6,
      );
      canvas.drawRect(
        band,
        Paint()..color = AppColors.accentSoft.withValues(alpha: 0.55),
      );
      canvas.drawLine(
        Offset(startX, _topPad - 6),
        Offset(startX, _topPad + plotH + 6),
        Paint()
          ..color = AppColors.amber.withValues(alpha: 0.45)
          ..strokeWidth = 0.8,
      );
    }

    // 结构线：前高、前低。
    if (s != null) {
      _dashed(canvas, s.priorHigh, yOf, plotW, '前高', AppColors.warning);
      _dashed(canvas, s.priorLow, yOf, plotW, '前低', AppColors.info);
    }

    // K 线本体。
    for (var i = 0; i < count; i++) {
      final bar = bars[i];
      final future = i > questionIndex;
      final color = bar.rising ? AppColors.positive : AppColors.negative;
      final paint = Paint()
        ..color = future ? color.withValues(alpha: 0.85) : color
        ..strokeWidth = math.max(0.8, bodyW * 0.16);
      final x = xOf(i);
      canvas.drawLine(Offset(x, yOf(bar.high)), Offset(x, yOf(bar.low)), paint);
      final top = yOf(math.max(bar.open, bar.close));
      final bottom = yOf(math.min(bar.open, bar.close));
      final rect = Rect.fromLTRB(
        x - bodyW / 2,
        top,
        x + bodyW / 2,
        math.max(top + 0.8, bottom),
      );
      canvas.drawRect(rect, Paint()..color = paint.color);
    }

    // 出题那根：金圈 + 小箭头，让人一眼知道现在站在哪。
    if (markerIndex != null) {
      final qx = xOf(markerIndex);
      final qTop = math.max(_topPad + 8, yOf(bars[markerIndex].high) - 7);
      canvas.drawCircle(
        Offset(qx, yOf(bars[markerIndex].close)),
        5.5,
        Paint()
          ..color = AppColors.amber
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1.4,
      );
      final arrow = Path()
        ..moveTo(qx, qTop)
        ..lineTo(qx - 3.5, qTop - 6)
        ..lineTo(qx + 3.5, qTop - 6)
        ..close();
      canvas.drawPath(arrow, Paint()..color = AppColors.amber);
    }

    // 底部一行小字：提醒这段行情没有名字也没有日期。
    _text(
      canvas,
      '标的与日期已隐藏',
      Offset(6, _topPad + plotH - 11),
      color: AppColors.textTertiary,
      size: 9,
      maxWidth: plotW * 0.5,
    );
  }

  void _dashed(
    Canvas canvas,
    double price,
    double Function(double) yOf,
    double plotW,
    String label,
    Color color,
  ) {
    final y = yOf(price);
    final paint = Paint()
      ..color = color.withValues(alpha: 0.55)
      ..strokeWidth = 0.8;
    const dash = 4.0;
    const gap = 3.0;
    var x = 0.0;
    while (x < plotW) {
      canvas.drawLine(Offset(x, y), Offset(math.min(x + dash, plotW), y), paint);
      x += dash + gap;
    }
    _text(
      canvas,
      label,
      Offset(4, y - 11),
      color: color.withValues(alpha: 0.9),
      size: 9,
      maxWidth: 40,
    );
  }

  void _text(
    Canvas canvas,
    String text,
    Offset offset, {
    required Color color,
    required double size,
    double maxWidth = 200,
    TextAlign align = TextAlign.left,
  }) {
    final painter = TextPainter(
      text: TextSpan(
        text: text,
        style: TextStyle(
          color: color,
          fontSize: size,
          height: 1.1,
          fontFamilyFallback: AppType.sansFallback,
        ),
      ),
      textDirection: TextDirection.ltr,
      textAlign: align,
      maxLines: 1,
    )..layout(maxWidth: maxWidth);
    painter.paint(canvas, offset);
  }

  String _price(double value) {
    if (value >= 1000) return value.toStringAsFixed(0);
    if (value >= 100) return value.toStringAsFixed(1);
    return value.toStringAsFixed(2);
  }

  @override
  bool shouldRepaint(_PaChartPainter old) =>
      old.bars.length != bars.length ||
      old.questionIndex != questionIndex ||
      old.revealedFuture != revealedFuture;
}
