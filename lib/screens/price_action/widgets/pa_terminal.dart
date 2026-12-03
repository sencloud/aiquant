import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../../models/price_action.dart';
import '../../../services/price_action_engine.dart';
import '../../../theme/app_theme.dart';

/// 盘感盘面：像终端一样给出标的画像、周期、指标、K 线、量能与新闻。
///
/// 只画「已经走出来」的部分：关键那根之后要等作答完才放出来（浅色底纹），
/// 周期切换与指标开关都不影响判定口径——判定永远落在日线的关键那根上。
class PaTerminal extends StatelessWidget {
  const PaTerminal({
    super.key,
    required this.level,
    required this.roundIndex,
    required this.revealedDays,
    required this.period,
    required this.onPeriod,
    required this.indicator,
    required this.onIndicator,
    required this.structure,
    required this.showMarker,
    required this.revealedFuture,
  });

  final PaLevel level;
  final int roundIndex;
  final int revealedDays;
  final PaPeriod period;
  final ValueChanged<PaPeriod> onPeriod;
  final PaIndicator indicator;
  final ValueChanged<PaIndicator> onIndicator;
  final PaStructure? structure;
  final bool showMarker;
  final int revealedFuture;

  @override
  Widget build(BuildContext context) {
    // 只留最近一段：日/周/月最多 96 根，60 分最多 180 根，够看清结构又不糊成一片。
    final raw = level.seriesFor(period, revealedDays);
    final limit = period == PaPeriod.hour ? 180 : 96;
    final keep = math.min(raw.length, limit);
    final series = keep <= 0 ? raw : raw.sublist(raw.length - keep);
    final markerAbs = showMarker ? level.markerIndexFor(period, revealedDays) : -1;
    final marker = markerAbs < 0 ? -1 : markerAbs - (raw.length - series.length);
    final lastBar = series.isEmpty ? null : series.last;
    final prevClose = series.length > 1 ? series[series.length - 2].close : null;
    final change = (lastBar != null && prevClose != null && prevClose != 0)
        ? (lastBar.close - prevClose) / prevClose * 100
        : null;
    return Container(
      color: AppColors.bgSurface,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _metaStrip(
            context,
            lastClose: series.isEmpty ? null : series.last.close,
            change: change,
          ),
          _toolbar(),
          Expanded(
            child: CustomPaint(
              painter: _TerminalPainter(
                bars: series,
                markerIndex: marker,
                futureCount: revealedFuture,
                indicator: indicator,
                structure: structure,
                showMarker: showMarker,
              ),
              size: Size.infinite,
            ),
          ),
          _NewsStrip(round: level.rounds[roundIndex], level: level),
        ],
      ),
    );
  }

  Widget _metaStrip(
    BuildContext context, {
    required double? lastClose,
    required double? change,
  }) {
    final tone = change == null
        ? AppColors.textSecondary
        : (change >= 0 ? AppColors.positive : AppColors.negative);
    return Padding(
      padding: const EdgeInsets.fromLTRB(AppSpace.md, AppSpace.sm, AppSpace.md, 4),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          Container(
            width: 34,
            height: 34,
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: AppColors.brandNavy,
              borderRadius: BorderRadius.circular(AppSpace.sm),
            ),
            child: Text(
              level.meta.industry.substring(0, 1),
              style: TextStyle(
                color: AppColors.gold,
                fontSize: 15,
                fontWeight: FontWeight.w700,
                fontFamilyFallback: AppType.sansFallback,
              ),
            ),
          ),
          const SizedBox(width: AppSpace.sm),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Flexible(
                      child: Text(
                        level.meta.mask,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: AppType.caption.copyWith(
                          fontWeight: FontWeight.w600,
                          letterSpacing: 0.4,
                          fontFeatures: const [FontFeature.tabularFigures()],
                        ),
                      ),
                    ),
                    const SizedBox(width: 6),
                    _chip(level.meta.board),
                    const SizedBox(width: 4),
                    _chip(level.meta.industry),
                  ],
                ),
                const SizedBox(height: 2),
                Text(
                  '市值 ${level.meta.mktcap} · PE ${level.meta.pe} · 换手 ${level.meta.turnover}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: AppType.micro.copyWith(color: AppColors.textSecondary),
                ),
              ],
            ),
          ),
          const SizedBox(width: AppSpace.sm),
          Flexible(
            child: Column(
            crossAxisAlignment: CrossAxisAlignment.end,
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                lastClose == null ? '—' : _price(lastClose),
                style: AppType.title.copyWith(
                  fontSize: 16,
                  color: tone,
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
              Text(
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                change == null ? '—' : '${change >= 0 ? '+' : ''}${change.toStringAsFixed(2)}%',
                style: AppType.micro.copyWith(
                  color: tone,
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
            ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _chip(String text) => Container(
        padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 1),
        decoration: BoxDecoration(
          color: AppColors.brandSoft,
          borderRadius: BorderRadius.circular(3),
        ),
        child: Text(
          text,
          style: AppType.micro.copyWith(
            color: AppColors.brandDeep,
            fontSize: 10,
            height: 1.3,
          ),
        ),
      );

  Widget _toolbar() {
    return SizedBox(
      height: 34,
      child: ListView(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.symmetric(horizontal: AppSpace.md),
        children: [
          for (final p in PaPeriod.values)
            Padding(
              padding: const EdgeInsets.only(right: 6),
              child: _pill(
                p.label,
                selected: p == period,
                onTap: () => onPeriod(p),
              ),
            ),
          Container(
            width: 0.5,
            height: 16,
            margin: const EdgeInsets.symmetric(horizontal: 6, vertical: 9),
            color: AppColors.borderDim,
          ),
          for (final i in PaIndicator.values)
            Padding(
              padding: const EdgeInsets.only(right: 6),
              child: _pill(
                i.label,
                selected: i == indicator,
                onTap: () => onIndicator(i),
              ),
            ),
        ],
      ),
    );
  }

  Widget _pill(String label, {required bool selected, required VoidCallback onTap}) {
    return GestureDetector(
      onTap: onTap,
      behavior: HitTestBehavior.opaque,
      child: Container(
        alignment: Alignment.center,
        padding: const EdgeInsets.symmetric(horizontal: 10),
        height: 24,
        margin: const EdgeInsets.symmetric(vertical: 5),
        decoration: BoxDecoration(
          color: selected ? AppColors.brandNavy : AppColors.bgRaised,
          borderRadius: BorderRadius.circular(AppRadius.sm),
        ),
        child: Text(
          label,
          style: AppType.micro.copyWith(
            color: selected ? Colors.white : AppColors.textSecondary,
            fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
          ),
        ),
      ),
    );
  }

  static String _price(double v) {
    if (v >= 1000) return v.toStringAsFixed(0);
    if (v >= 100) return v.toStringAsFixed(1);
    return v.toStringAsFixed(2);
  }
}

/// 副图指标。主图永远画 MA/BOLL 里选中的那条，副图在下面。
enum PaIndicator {
  ma('MA'),
  boll('BOLL'),
  vol('量'),
  macd('MACD'),
  kdj('KDJ'),
  rsi('RSI');

  const PaIndicator(this.label);
  final String label;

  bool get isMain => this == PaIndicator.ma || this == PaIndicator.boll;
}

class _NewsStrip extends StatelessWidget {
  const _NewsStrip({required this.round, required this.level});

  final PaRound round;
  final PaLevel level;

  @override
  Widget build(BuildContext context) {
    final releases = round.macro.releases;
    final first = round.news.isEmpty ? null : round.news.first;
    final summary = releases.isEmpty
        ? '当期没有可展示的宏观数据'
        : releases
            .take(2)
            .map((r) => '${r.label} ${r.value}${r.delta == null ? '' : '（${r.delta}）'}')
            .join(' · ');
    return InkWell(
      onTap: () => _open(context),
      child: Container(
        height: 56,
        padding: const EdgeInsets.fromLTRB(AppSpace.md, 6, AppSpace.md, 6),
        decoration: BoxDecoration(
          color: AppColors.bgRaised,
          border: Border(top: BorderSide(color: AppColors.borderDim, width: 0.5)),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Row(
              children: [
                Text(
                  '当期数据',
                  style: AppType.micro.copyWith(
                    color: AppColors.textSecondary,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    summary,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: AppType.micro.copyWith(
                      color: AppColors.textSecondary,
                      fontFeatures: const [FontFeature.tabularFigures()],
                    ),
                  ),
                ),
                Icon(
                  Icons.keyboard_arrow_up_rounded,
                  size: 16,
                  color: AppColors.textTertiary,
                ),
              ],
            ),
            const SizedBox(height: 3),
            Text(
              first == null
                  ? '出题那根之前的宏观发布与市场要闻'
                  : '${first.when} ${first.title}',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: AppType.caption.copyWith(color: AppColors.textPrimary),
            ),
          ],
        ),
      ),
    );
  }

  void _open(BuildContext context) {
    showModalBottomSheet<void>(
      context: context,
      backgroundColor: AppColors.bgSurface,
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(12)),
      ),
      builder: (context) => SafeArea(
        top: false,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(
            AppSpace.lg,
            AppSpace.md,
            AppSpace.lg,
            AppSpace.lg,
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text('当期数据与要闻', style: AppType.title.copyWith(fontSize: 17)),
              const SizedBox(height: 4),
              Text(
                '只给到出题那根之前的宏观发布；日期与标的名都不出现。',
                style: AppType.micro.copyWith(color: AppColors.textTertiary),
              ),
              const SizedBox(height: AppSpace.md),
              for (final r in round.macro.releases)
                Padding(
                  padding: const EdgeInsets.only(bottom: 6),
                  child: Row(
                    children: [
                      SizedBox(
                        width: 76,
                        child: Text(
                          r.label,
                          style: AppType.caption.copyWith(
                            color: AppColors.textSecondary,
                          ),
                        ),
                      ),
                      Text(
                        r.value,
                        style: AppType.caption.copyWith(
                          color: AppColors.textPrimary,
                          fontWeight: FontWeight.w600,
                          fontFeatures: const [FontFeature.tabularFigures()],
                        ),
                      ),
                      const SizedBox(width: 6),
                      if (r.delta != null)
                        Text(
                          '较上期 ${r.delta}',
                          style: AppType.micro.copyWith(
                            color: r.delta!.startsWith('-')
                                ? AppColors.negative
                                : (r.delta == '持平'
                                    ? AppColors.textTertiary
                                    : AppColors.positive),
                          ),
                        ),
                    ],
                  ),
                ),
              if (round.news.isNotEmpty) ...[
                const SizedBox(height: AppSpace.sm),
                Text(
                  '区间要闻 · ${level.meta.industry}',
                  style: AppType.section.copyWith(color: AppColors.textSecondary),
                ),
                const SizedBox(height: AppSpace.sm),
                for (final n in round.news) ...[
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      SizedBox(
                        width: 34,
                        child: Text(
                          n.when,
                          style: AppType.micro.copyWith(
                            color: AppColors.textTertiary,
                            fontFeatures: const [FontFeature.tabularFigures()],
                          ),
                        ),
                      ),
                      Expanded(
                        child: Text(
                          n.title,
                          style: AppType.caption.copyWith(
                            color: AppColors.textPrimary,
                            height: 1.5,
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 6),
                ],
              ] else ...[
                const SizedBox(height: AppSpace.sm),
                Text(
                  '这一版只收录宏观发布：个股与市场新闻会让标的可被反推，'
                  '等新闻源接通后再补进这里。',
                  style: AppType.micro.copyWith(
                    color: AppColors.textTertiary,
                    height: 1.6,
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

class _TerminalPainter extends CustomPainter {
  _TerminalPainter({
    required this.bars,
    required this.markerIndex,
    required this.futureCount,
    required this.indicator,
    required this.structure,
    required this.showMarker,
  });

  final List<PaBar> bars;
  final int markerIndex;
  final int futureCount;
  final PaIndicator indicator;
  final PaStructure? structure;
  final bool showMarker;

  static const _axisWidth = 42.0;
  static const _pad = 8.0;
  static const _mainRatio = 0.76;

  @override
  void paint(Canvas canvas, Size size) {
    if (bars.isEmpty) return;
    final plotW = size.width - _axisWidth;
    final mainH = (size.height - _pad) * _mainRatio;
    if (plotW <= 0 || mainH <= 0) return;

    final count = bars.length;
    final barW = plotW / count;
    final bodyW = (barW * 0.62).clamp(1.0, 10.0);
    final marker = showMarker && markerIndex >= 0 && markerIndex < count ? markerIndex : null;

    var lo = bars.first.low;
    var hi = bars.first.high;
    for (final b in bars) {
      lo = math.min(lo, b.low);
      hi = math.max(hi, b.high);
    }
    if (indicator == PaIndicator.boll) {
      final boll = _boll(bars);
      for (var i = 0; i < count; i++) {
        final u = boll.upper[i];
        final l = boll.lower[i];
        if (u != null) hi = math.max(hi, u);
        if (l != null) lo = math.min(lo, l);
      }
    }
    final s = structure;
    if (s != null) {
      lo = math.min(lo, s.priorLow);
      hi = math.max(hi, s.priorHigh);
    }
    final span = math.max(hi - lo, 1e-6);
    lo -= span * 0.06;
    hi += span * 0.06;
    final priceSpan = hi - lo;
    double yOf(double p) => _pad + (hi - p) / priceSpan * (mainH - _pad);
    double xOf(int i) => (i + 0.5) * barW;

    // 网格 + 右侧价格
    final grid = Paint()
      ..color = const Color(0xFFF1F3F8)
      ..strokeWidth = 0.5;
    for (var i = 0; i <= 2; i++) {
      final price = lo + priceSpan * i / 2;
      final y = yOf(price);
      canvas.drawLine(Offset(0, y), Offset(plotW, y), grid);
      _text(canvas, _price(price), Offset(plotW + 4, y - 6), AppColors.textTertiary, 9,
          maxWidth: _axisWidth - 6);
    }

    // 未来区间底纹
    if (futureCount > 0 && marker != null) {
      final startX = xOf(marker) + barW / 2;
      canvas.drawRect(
        Rect.fromLTRB(startX, 0, plotW, mainH),
        Paint()..color = AppColors.brandSoft.withValues(alpha: 0.75),
      );
      canvas.drawLine(
        Offset(startX, 0),
        Offset(startX, mainH),
        Paint()
          ..color = AppColors.brand.withValues(alpha: 0.35)
          ..strokeWidth = 0.8,
      );
    }

    // 结构线
    if (s != null) {
      _dashed(canvas, yOf(s.priorHigh), plotW, '前高', AppColors.warning.withValues(alpha: 0.7));
      _dashed(canvas, yOf(s.priorLow), plotW, '前低', AppColors.info.withValues(alpha: 0.7));
    }

    // 指标线
    final closes = bars.map((b) => b.close).toList();
    if (indicator == PaIndicator.ma) {
      for (final (n, color) in const [
        (5, Color(0xFFE0B25C)),
        (10, Color(0xFF1C49C9)),
        (20, Color(0xFF8E24AA)),
      ]) {
        _line(canvas, _sma(closes, n), xOf, yOf, color, 0.9);
      }
    } else if (indicator == PaIndicator.boll) {
      final boll = _boll(bars);
      _line(canvas, boll.upper, xOf, yOf, AppColors.textTertiary, 0.8);
      _line(canvas, boll.mid, xOf, yOf, AppColors.brand, 0.9);
      _line(canvas, boll.lower, xOf, yOf, AppColors.textTertiary, 0.8);
    }

    // K 线
    for (var i = 0; i < count; i++) {
      final b = bars[i];
      final future = i > (marker ?? count);
      final color = b.rising ? AppColors.positive : AppColors.negative;
      final paint = Paint()
        ..color = future ? color.withValues(alpha: 0.8) : color
        ..strokeWidth = math.max(0.8, bodyW * 0.16);
      final x = xOf(i);
      canvas.drawLine(Offset(x, yOf(b.high)), Offset(x, yOf(b.low)), paint);
      final top = yOf(math.max(b.open, b.close));
      final bottom = yOf(math.min(b.open, b.close));
      canvas.drawRect(
        Rect.fromLTRB(x - bodyW / 2, top, x + bodyW / 2, math.max(top + 0.8, bottom)),
        Paint()..color = paint.color,
      );
    }

    // 关键那根的标记
    if (marker != null) {
      final qx = xOf(marker);
      final qTop = math.max(_pad + 6, yOf(bars[marker].high) - 5);
      canvas.drawCircle(
        Offset(qx, yOf(bars[marker].close)),
        5,
        Paint()
          ..color = AppColors.gold
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1.6,
      );
      final arrow = Path()
        ..moveTo(qx, qTop)
        ..lineTo(qx - 3.5, qTop - 6)
        ..lineTo(qx + 3.5, qTop - 6)
        ..close();
      canvas.drawPath(arrow, Paint()..color = AppColors.gold);
    }

    // 副图
    _paintSub(canvas, Size(plotW, size.height - mainH - _pad), mainH + _pad, barW, bodyW);
  }

  void _paintSub(Canvas canvas, Size area, double top, double barW, double bodyW) {
    if (area.height <= 6) return;
    final rect = Rect.fromLTWH(0, top, area.width, area.height);
    canvas.drawRect(rect, Paint()..color = const Color(0xFFFAFBFD));
    canvas.drawLine(
      Offset(0, top),
      Offset(area.width, top),
      Paint()
        ..color = AppColors.borderDim
        ..strokeWidth = 0.5,
    );
    switch (indicator) {
      case PaIndicator.macd:
        _paintMacd(canvas, rect, barW);
      case PaIndicator.kdj:
        _paintKdj(canvas, rect);
      case PaIndicator.rsi:
        _paintRsi(canvas, rect);
      default:
        _paintVolume(canvas, rect, barW, bodyW);
    }
  }

  void _paintVolume(Canvas canvas, Rect rect, double barW, double bodyW) {
    final maxV = bars.map((b) => b.volume).fold<int>(1, math.max);
    for (var i = 0; i < bars.length; i++) {
      final h = bars[i].volume / maxV * (rect.height - 6);
      if (h <= 0) continue;
      final color = (bars[i].rising ? AppColors.positive : AppColors.negative)
          .withValues(alpha: 0.55);
      canvas.drawRect(
        Rect.fromLTRB(
          (i + 0.5) * barW - bodyW / 2,
          rect.bottom - h,
          (i + 0.5) * barW + bodyW / 2,
          rect.bottom,
        ),
        Paint()..color = color,
      );
    }
    _text(canvas, 'VOL', Offset(4, rect.top + 2), AppColors.textTertiary, 8.5, maxWidth: 40);
  }

  void _paintMacd(Canvas canvas, Rect rect, double barW) {
    final (dif, dea, hist) = _macd(bars.map((b) => b.close).toList());
    final values = <double>[
      ...dif.whereType<double>(),
      ...dea.whereType<double>(),
      ...hist.whereType<double>(),
      0,
    ];
    if (values.isEmpty) return;
    final lo = values.reduce(math.min);
    final hi = values.reduce(math.max);
    final span = math.max(hi - lo, 1e-6);
    double yOf(double v) => rect.top + 4 + (hi - v) / span * (rect.height - 8);
    canvas.drawLine(
      Offset(0, yOf(0)),
      Offset(rect.width, yOf(0)),
      Paint()
        ..color = AppColors.borderDim
        ..strokeWidth = 0.5,
    );
    for (var i = 0; i < hist.length; i++) {
      final v = hist[i];
      if (v == null) continue;
      final y = yOf(v);
      final zero = yOf(0);
      canvas.drawRect(
        Rect.fromLTRB(
          (i + 0.5) * barW - barW * 0.28,
          math.min(y, zero),
          (i + 0.5) * barW + barW * 0.28,
          math.max(y, zero),
        ),
        Paint()..color = v >= 0 ? AppColors.positive : AppColors.negative,
      );
    }
    _line(canvas, dif, (i) => (i + 0.5) * barW, yOf, const Color(0xFFE0B25C), 0.9);
    _line(canvas, dea, (i) => (i + 0.5) * barW, yOf, const Color(0xFF1C49C9), 0.9);
    _text(canvas, 'MACD', Offset(4, rect.top + 2), AppColors.textTertiary, 8.5, maxWidth: 40);
  }

  void _paintKdj(Canvas canvas, Rect rect) {
    final (k, d, j) = _kdj(bars);
    double yOf(double v) => rect.top + 4 + (100 - v.clamp(0, 100)) / 100 * (rect.height - 8);
    _line(canvas, k, (i) => (i + 0.5) * (rect.width / bars.length), yOf,
        const Color(0xFFE0B25C), 0.9);
    _line(canvas, d, (i) => (i + 0.5) * (rect.width / bars.length), yOf,
        const Color(0xFF1C49C9), 0.9);
    _line(canvas, j, (i) => (i + 0.5) * (rect.width / bars.length), yOf,
        const Color(0xFF8E24AA), 0.7);
    _text(canvas, 'KDJ', Offset(4, rect.top + 2), AppColors.textTertiary, 8.5, maxWidth: 40);
  }

  void _paintRsi(Canvas canvas, Rect rect) {
    final rsi = _rsi(bars.map((b) => b.close).toList(), 6);
    double yOf(double v) => rect.top + 4 + (100 - v.clamp(0, 100)) / 100 * (rect.height - 8);
    _line(canvas, rsi, (i) => (i + 0.5) * (rect.width / bars.length), yOf,
        AppColors.brand, 0.9);
    _text(canvas, 'RSI6', Offset(4, rect.top + 2), AppColors.textTertiary, 8.5, maxWidth: 40);
  }

  void _line(
    Canvas canvas,
    List<double?> series,
    double Function(int) xOf,
    double Function(double) yOf,
    Color color,
    double width,
  ) {
    final path = Path();
    var started = false;
    for (var i = 0; i < series.length; i++) {
      final v = series[i];
      if (v == null) {
        started = false;
        continue;
      }
      final p = Offset(xOf(i), yOf(v));
      if (!started) {
        path.moveTo(p.dx, p.dy);
        started = true;
      } else {
        path.lineTo(p.dx, p.dy);
      }
    }
    canvas.drawPath(
      path,
      Paint()
        ..color = color
        ..style = PaintingStyle.stroke
        ..strokeWidth = width,
    );
  }

  void _dashed(Canvas canvas, double y, double plotW, String label, Color color) {
    final paint = Paint()
      ..color = color
      ..strokeWidth = 0.7;
    var x = 0.0;
    while (x < plotW) {
      canvas.drawLine(Offset(x, y), Offset(math.min(x + 4, plotW), y), paint);
      x += 7;
    }
    _text(canvas, label, Offset(4, y - 10), color, 8.5, maxWidth: 34);
  }

  void _text(Canvas canvas, String text, Offset at, Color color, double size,
      {double maxWidth = 200}) {
    final tp = TextPainter(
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
      maxLines: 1,
    )..layout(maxWidth: maxWidth);
    tp.paint(canvas, at);
  }

  static String _price(double v) {
    if (v >= 1000) return v.toStringAsFixed(0);
    if (v >= 100) return v.toStringAsFixed(1);
    return v.toStringAsFixed(2);
  }

  @override
  bool shouldRepaint(_TerminalPainter old) =>
      old.bars.length != bars.length ||
      old.markerIndex != markerIndex ||
      old.indicator != indicator ||
      old.futureCount != futureCount ||
      old.bars.last.close != bars.last.close ||
      old.bars.first.open != bars.first.open;

  // ---- 指标（纯函数，输入是当前可见序列） ----

  static List<double?> _sma(List<double> closes, int n) {
    final out = List<double?>.filled(closes.length, null);
    var sum = 0.0;
    for (var i = 0; i < closes.length; i++) {
      sum += closes[i];
      if (i >= n) sum -= closes[i - n];
      if (i >= n - 1) out[i] = sum / n;
    }
    return out;
  }

  static ({List<double?> upper, List<double?> mid, List<double?> lower}) _boll(
      List<PaBar> bars,
      {int n = 20, double k = 2}) {
    final closes = bars.map((b) => b.close).toList();
    final mid = _sma(closes, n);
    final upper = List<double?>.filled(bars.length, null);
    final lower = List<double?>.filled(bars.length, null);
    for (var i = n - 1; i < bars.length; i++) {
      final m = mid[i];
      if (m == null) continue;
      var acc = 0.0;
      for (var j = i - n + 1; j <= i; j++) {
        final d = closes[j] - m;
        acc += d * d;
      }
      final sd = math.sqrt(acc / n);
      upper[i] = m + k * sd;
      lower[i] = m - k * sd;
    }
    return (upper: upper, mid: mid, lower: lower);
  }

  static (List<double?>, List<double?>, List<double?>) _macd(
    List<double> closes, {
    int fast = 12,
    int slow = 26,
    int signal = 9,
  }) {
    List<double> ema(List<double> xs, int n) {
      final k = 2 / (n + 1);
      var prev = xs.first;
      final out = <double>[];
      for (final x in xs) {
        prev = x * k + prev * (1 - k);
        out.add(prev);
      }
      return out;
    }

    if (closes.length < 2) {
      return (
        List<double?>.filled(closes.length, null),
        List<double?>.filled(closes.length, null),
        List<double?>.filled(closes.length, null),
      );
    }
    final e1 = ema(closes, fast);
    final e2 = ema(closes, slow);
    final dif = List<double>.generate(closes.length, (i) => e1[i] - e2[i]);
    final dea = ema(dif, signal);
    final hist = List<double?>.generate(closes.length, (i) => (dif[i] - dea[i]) * 2);
    return (
      dif.map<double?>((v) => v).toList(),
      dea.map<double?>((v) => v).toList(),
      hist,
    );
  }

  static (List<double?>, List<double?>, List<double?>) _kdj(List<PaBar> bars,
      {int n = 9}) {
    final k = List<double?>.filled(bars.length, null);
    final d = List<double?>.filled(bars.length, null);
    final j = List<double?>.filled(bars.length, null);
    var prevK = 50.0;
    var prevD = 50.0;
    for (var i = 0; i < bars.length; i++) {
      final start = math.max(0, i - n + 1);
      var hi = bars[start].high;
      var lo = bars[start].low;
      for (var x = start; x <= i; x++) {
        hi = math.max(hi, bars[x].high);
        lo = math.min(lo, bars[x].low);
      }
      final rsv = hi - lo < 1e-9 ? 50.0 : (bars[i].close - lo) / (hi - lo) * 100;
      prevK = prevK * 2 / 3 + rsv / 3;
      prevD = prevD * 2 / 3 + prevK / 3;
      k[i] = prevK;
      d[i] = prevD;
      j[i] = 3 * prevK - 2 * prevD;
    }
    return (k, d, j);
  }

  static List<double?> _rsi(List<double> closes, int n) {
    final out = List<double?>.filled(closes.length, null);
    if (closes.length <= n) return out;
    var gain = 0.0;
    var loss = 0.0;
    for (var i = 1; i <= n; i++) {
      final ch = closes[i] - closes[i - 1];
      if (ch >= 0) {
        gain += ch;
      } else {
        loss -= ch;
      }
    }
    double rsiOf(double g, double l) =>
        l == 0 ? 100 : 100 - 100 / (1 + g / l);
    out[n] = rsiOf(gain / n, loss / n);
    for (var i = n + 1; i < closes.length; i++) {
      final ch = closes[i] - closes[i - 1];
      gain = (gain * (n - 1) + (ch > 0 ? ch : 0)) / n;
      loss = (loss * (n - 1) + (ch < 0 ? -ch : 0)) / n;
      out[i] = rsiOf(gain, loss);
    }
    return out;
  }
}
