/// 盘感练习的数据模型。
///
/// 关卡数据来自 `assets/price_action/levels_v1.json`，由
/// `tools/price_action/build_levels.py` 用 Tushare 公开历史日线生成：
/// 标的和日期在生成阶段就被丢掉，App 里只剩数值，因此没人能从数据反推标的名。
///
/// 一关 = 一段 280 根的日线 + 15 个「关键位置」。每个位置给玩家看它之前的
/// 60 根，让玩家在关键那根上做一次选择，再揭晓之后 3 根的走势。
library;

import 'dart:math' as math;

/// 玩家（和 AI）能做的三种选择。
enum PaChoice {
  up,
  down,
  wait;

  String get label => switch (this) {
        PaChoice.up => '做多',
        PaChoice.down => '做空',
        PaChoice.wait => '观望',
      };

  /// 结算时的涨跌方向；观望不站队。
  int get direction => switch (this) {
        PaChoice.up => 1,
        PaChoice.down => -1,
        PaChoice.wait => 0,
      };
}

/// 未来 3 根实际走出来的方向。
enum PaMove {
  up,
  down,
  flat;

  static PaMove parse(String raw) => switch (raw) {
        'up' => PaMove.up,
        'down' => PaMove.down,
        _ => PaMove.flat,
      };

  String get label => switch (this) {
        PaMove.up => '向上',
        PaMove.down => '向下',
        PaMove.flat => '没走出方向',
      };
}

/// 一根日线。只留价量，没有日期和标的。
class PaBar {
  const PaBar({
    required this.open,
    required this.high,
    required this.low,
    required this.close,
    required this.volume,
  });

  final double open;
  final double high;
  final double low;
  final double close;
  final int volume;

  bool get rising => close >= open;

  /// 实体长度（开收差的绝对值）。
  double get body => (close - open).abs();
}

/// 一道题：落在一个关键位置上。
class PaRound {
  const PaRound({
    required this.pivot,
    required this.move,
    required this.ret,
    required this.kind,
    required this.note,
    required this.ai,
  });

  /// 关键那根在本关 bars 里的下标。
  final int pivot;

  /// 之后 3 根实际走出来的方向。
  final PaMove move;

  /// 之后 3 根的涨跌幅，换算成 ATR 倍数。做多拿正数、做空拿负数。
  final double ret;

  /// 关键位置类型（breakout_up / pullback_up / range_top …），见 [PaKind]。
  final String kind;

  /// 一句价格行为的解释，结算后给玩家看。
  final String note;

  /// 同一套规则下 AI 对手的选择。
  final PaChoice ai;

  /// 如果玩家选了 [choice]，这一题的盈亏（R）。
  double rOf(PaChoice choice) => switch (choice) {
        PaChoice.up => ret,
        PaChoice.down => -ret,
        PaChoice.wait => 0,
      };

  /// 方向是否押对。观望不算押对也不算押错。
  bool hitOf(PaChoice choice) =>
      choice != PaChoice.wait && move != PaMove.flat && choice.direction == (move == PaMove.up ? 1 : -1);
}

/// 关键位置类型的中文名与归类。
class PaKind {
  const PaKind._();

  static const _labels = <String, String>{
    'breakout_up': '向上突破',
    'breakout_down': '向下突破',
    'pullback_up': '上涨回踩',
    'pullback_down': '下跌反抽',
    'range_top': '区间上沿',
    'range_bottom': '区间下沿',
    'exhaust_up': '上沿衰竭',
    'exhaust_down': '下沿衰竭',
  };

  static String label(String kind) => _labels[kind] ?? '关键位置';

  /// 归成三类，结算页按这三类给命中率。
  static String bucket(String kind) {
    if (kind.startsWith('breakout')) return '突破';
    if (kind.startsWith('pullback')) return '回踩';
    return '边界';
  }

  static const buckets = ['突破', '回踩', '边界'];
}

/// 一关。
class PaLevel {
  const PaLevel({
    required this.id,
    required this.title,
    required this.bars,
    required this.rounds,
  });

  final String id;

  /// 关卡性格：趋势段 / 区间段 / 转折段。
  final String title;
  final List<PaBar> bars;
  final List<PaRound> rounds;

  int get roundCount => rounds.length;

  /// 出题时展示的上下文根数：关键那根之前看 59 根，加上关键那根本身是 60。
  static const contextBars = 59;

  /// 第 [roundIndex] 题在整段行情里的可见区间（含关键那根）。
  int windowStart(int roundIndex) {
    final pivot = rounds[roundIndex].pivot;
    return math.max(0, pivot - contextBars);
  }
}

/// 一关里玩家的一道作答。
class PaRoundResult {
  const PaRoundResult({
    required this.round,
    required this.choice,
    required this.index,
  });

  final PaRound round;
  final PaChoice choice;

  /// 第几题（0 起）。
  final int index;

  double get r => round.rOf(choice);

  bool get hit => round.hitOf(choice);

  /// AI 在这一题拿到多少 R。
  double get aiR => round.rOf(round.ai);
}

/// 一关结束后的成绩。
class PaSessionScore {
  const PaSessionScore({
    required this.level,
    required this.results,
  });

  final PaLevel level;
  final List<PaRoundResult> results;

  double get myR => results.fold<double>(0, (sum, r) => sum + r.r);

  double get aiR => results.fold<double>(0, (sum, r) => sum + r.aiR);

  int get hitCount => results.where((r) => r.hit).length;

  /// 只有出手的题才进入命中率分母。
  int get betCount =>
      results.where((r) => r.choice != PaChoice.wait && r.round.move != PaMove.flat).length;

  /// 押对方向 / 出手次数。观望和没走出方向的题都不算。
  double get hitRate => betCount == 0 ? 0 : hitCount / betCount;

  /// 出手率：15 题里主动做方向的次数。
  double get betRate => results.isEmpty ? 0 : results.where((r) => r.choice != PaChoice.wait).length / results.length;

  /// 盘感分：0~100。50 分是「与市场打平」，R 越多分越高，用 tanh 收口，
  /// 免得一关打出 20R 就顶到 100。
  int get score => (50 + 50 * _tanh(myR / 8)).round().clamp(0, 100);

  PaVerdict get verdict {
    // 一题都没出手就没有胜负可言：0R 只是在旁边看，不能算赢。
    if (betCount == 0) return PaVerdict.draw;
    final gap = myR - aiR;
    if (gap.abs() < 0.5) return PaVerdict.draw;
    return gap > 0 ? PaVerdict.win : PaVerdict.lose;
  }

  /// 按位置类型分组的命中情况，结算页用来回答「我在哪类位置上更准」。
  Map<String, ({int hit, int total, double r})> get byBucket {
    final out = <String, ({int hit, int total, double r})>{};
    for (final bucket in PaKind.buckets) {
      out[bucket] = (hit: 0, total: 0, r: 0);
    }
    for (final result in results) {
      final key = PaKind.bucket(result.round.kind);
      final cur = out[key]!;
      out[key] = (
        hit: cur.hit + (result.hit ? 1 : 0),
        total: cur.total + 1,
        r: cur.r + result.r,
      );
    }
    return out;
  }

  static double _tanh(double x) {
    final e = math.exp(2 * x);
    return (e - 1) / (e + 1);
  }
}

enum PaVerdict { win, lose, draw }
