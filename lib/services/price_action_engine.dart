import 'dart:math' as math;

import '../models/price_action.dart';

/// 盘感练习的文案与结构性计算。
///
/// 这里刻意不放任何「预测」：题目只描述已经发生的事（收在哪、跌破哪），
/// 结论押在玩家自己的盘感上；结算后才用 [PaCopy.settle] 给出解释。
class PaCopy {
  const PaCopy._();

  /// 出题时的一句话：只说已经发生的事实，不给方向暗示。
  static String question(PaRound round) => switch (round.kind) {
        'breakout_up' => '这根收在前 20 根高点之上。接下来 3 根？',
        'breakout_down' => '这根收在前 20 根低点之下。接下来 3 根？',
        'pullback_up' => '上升趋势里回踩后又收了上去。接下来 3 根？',
        'pullback_down' => '下降趋势里反抽后又被打回来。接下来 3 根？',
        'range_top' => '价格又顶到区间上沿，这根留了上影。接下来 3 根？',
        'range_bottom' => '价格又踩到区间下沿，这根留了下影。接下来 3 根？',
        'exhaust_up' => '上沿这根上影很长，没站住。接下来 3 根？',
        'exhaust_down' => '下沿这根下影很长，卖压没延续。接下来 3 根？',
        _ => '这是一个关键位置。接下来 3 根？',
      };

  /// 题目上方的一行定位信息。
  static String position(PaRound round) => '第 ${round.pivot} 根 · ${PaKind.label(round.kind)}';

  /// 结算时的一句话结论。
  static String settle(PaRound round, PaChoice choice) {
    final move = round.move;
    final change = _r(round.ret);
    final head = switch (move) {
      PaMove.up => '之后 3 根往上走，$change。',
      PaMove.down => '之后 3 根往下走，$change。',
      PaMove.flat => '之后 3 根没走出方向，$change。',
    };
    final tail = switch (choice) {
      PaChoice.wait => '你没出手，这一题 0R。',
      _ when round.hitOf(choice) => '方向押对了。',
      _ when move == PaMove.flat => '关键位置缩手，这题只亏了时间。',
      _ => '方向押反了。',
    };
    return '$head$tail';
  }

  /// 结算页对整关的评语：按「出手率 × 命中率 × R」三件事说人话。
  static String verdictHeadline(PaSessionScore score) {
    final hit = (score.hitRate * 100).round();
    final bet = (score.betRate * 100).round();
    final r = _r(score.myR);
    if (score.betCount == 0) {
      return '15 个关键位置你一个都没出手，$r。价格行为学最贵的一课：关键位置要敢下判断。';
    }
    if (score.verdict == PaVerdict.win) {
      return '15 个关键位置出手 $bet%，命中 $hit%，合计 $r，赢过 AI。节奏对了。';
    }
    if (score.verdict == PaVerdict.lose) {
      if (hit < 45) {
        return '出手 $bet%、命中 $hit%，合计 $r。方向押得太随意，先把「只在高确定性位置出手」练回来。';
      }
      return '出手 $bet%、命中 $hit%，合计 $r，输在赔率不在准头：做对的时候拿得太少。';
    }
    return '出手 $bet%、命中 $hit%，合计 $r，和 AI 打平。';
  }

  /// 收益显示：+1.24R / -0.32R / 0.00R。
  static String r(double value) => _r(value);

  static String _r(double value) {
    final fixed = value.toStringAsFixed(2);
    if (value > 0.0001) return '+$fixed R';
    if (value < -0.0001) return '-${value.abs().toStringAsFixed(2)} R';
    return '0.00 R';
  }
}

/// 一道题的结构位：出题那根之前的前高 / 前低，以及 40 根的区间上下沿。
///
/// 只用来画图上的虚线，不参与计分；目的和价格行为学一样：让玩家先看清
/// 「现在站在哪」。
class PaStructure {
  const PaStructure({
    required this.priorHigh,
    required this.priorLow,
    required this.rangeHigh,
    required this.rangeLow,
  });

  final double priorHigh;
  final double priorLow;
  final double rangeHigh;
  final double rangeLow;

  factory PaStructure.of(PaLevel level, int roundIndex) {
    final pivot = level.rounds[roundIndex].pivot;
    final start = math.max(0, pivot - 20);
    final prior = level.bars.sublist(start, math.max(start + 1, pivot));
    final rangeStart = math.max(0, pivot - 39);
    final range = level.bars.sublist(rangeStart, math.max(rangeStart + 1, pivot + 1));
    return PaStructure(
      priorHigh: prior.map((b) => b.high).reduce(math.max),
      priorLow: prior.map((b) => b.low).reduce(math.min),
      rangeHigh: range.map((b) => b.high).reduce(math.max),
      rangeLow: range.map((b) => b.low).reduce(math.min),
    );
  }
}
