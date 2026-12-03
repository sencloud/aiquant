/// 盘感对战的数据模型。
///
/// 关卡数据来自 `assets/price_action/levels_v2.json`，由
/// `tools/price_action/build_levels_v2.py` 用 Tushare 公开数据生成：
/// 标的名、真实代码、日期在生成阶段就被丢掉，只留「板块 / 行业 / 市值区间」
/// 这种不指名的画像；新闻只保留宏观与市场层面、且时间被压成 D-n。
///
/// 一关 = 280 根日线 + 同日历的 60 分钟线 + 15 个关键位置（含当期宏观与新闻）。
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

/// 一根 K 线。只留价量，没有日期和标的。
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

  double get body => (close - open).abs();
}

/// 一行新闻。时间只给相对位置（D-1 = 出题前一个交易日）。
class PaNewsItem {
  const PaNewsItem({required this.when, required this.title, required this.src});

  final String when;
  final String title;
  final String src;
}

/// 出题当期的宏观快照 + 上一期，用来看环比。
class PaMacro {
  const PaMacro({
    this.cpi,
    this.cpiPrev,
    this.pmi,
    this.pmiPrev,
    this.m2,
    this.m2Prev,
    this.shibor,
    this.shiborPrev,
    this.us10y,
    this.us10yPrev,
  });

  factory PaMacro.fromJson(Map<String, dynamic>? json) {
    if (json == null) return const PaMacro();
    String? fmt(Object? v, int digits) {
      if (v == null) return null;
      final d = (v as num).toDouble();
      return d.toStringAsFixed(digits);
    }

    return PaMacro(
      cpi: fmt(json['cpi'], 1),
      cpiPrev: fmt(json['cpiPrev'], 1),
      pmi: fmt(json['pmi'], 1),
      pmiPrev: fmt(json['pmiPrev'], 1),
      m2: fmt(json['m2'], 1),
      m2Prev: fmt(json['m2Prev'], 1),
      shibor: fmt(json['shibor'], 2),
      shiborPrev: fmt(json['shiborPrev'], 2),
      us10y: fmt(json['us10y'], 2),
      us10yPrev: fmt(json['us10yPrev'], 2),
    );
  }

  final String? cpi;
  final String? cpiPrev;
  final String? pmi;
  final String? pmiPrev;
  final String? m2;
  final String? m2Prev;
  final String? shibor;
  final String? shiborPrev;
  final String? us10y;
  final String? us10yPrev;

  bool get isEmpty =>
      cpi == null && pmi == null && m2 == null && shibor == null && us10y == null;

  /// 一行宏观摘要，给盘面上的小条用。
  List<(String, String)> get items => [
        if (cpi != null) ('CPI', '$cpi%'),
        if (pmi != null) ('PMI', pmi!),
        if (m2 != null) ('M2', '$m2%'),
        if (shibor != null) ('Shibor3M', '$shibor%'),
        if (us10y != null) ('美债10Y', '$us10y%'),
      ];

  /// 当期数据发布：值 + 相对上一期的变化。
  List<({String label, String value, String? delta})> get releases {
    ({String label, String value, String? delta})? row(
      String label,
      String? now,
      String? prev,
      String suffix,
      int digits,
    ) {
      if (now == null) return null;
      String? delta;
      if (prev != null) {
        final diff = double.parse(now) - double.parse(prev);
        if (diff.abs() >= 0.005) {
          delta = '${diff > 0 ? '+' : ''}${diff.toStringAsFixed(digits)}';
        } else {
          delta = '持平';
        }
      }
      return (label: label, value: '$now$suffix', delta: delta);
    }

    return [
      if (row('CPI 同比', cpi, cpiPrev, '%', 1) case final r?) r,
      if (row('PMI', pmi, pmiPrev, '', 1) case final r?) r,
      if (row('M2 同比', m2, m2Prev, '%', 1) case final r?) r,
      if (row('Shibor 3M', shibor, shiborPrev, '%', 2) case final r?) r,
      if (row('美债 10Y', us10y, us10yPrev, '%', 2) case final r?) r,
    ];
  }
}

/// 标的画像：不指名，但足够让盘面像一个真实的终端。
class PaMeta {
  const PaMeta({
    required this.mask,
    required this.board,
    required this.industry,
    required this.mktcap,
    required this.pe,
    required this.turnover,
  });

  factory PaMeta.fromJson(Map<String, dynamic> json) => PaMeta(
        mask: json['mask'] as String? ?? '·· · ··••••',
        board: json['board'] as String? ?? '主板',
        industry: json['industry'] as String? ?? '综合',
        mktcap: json['mktcap'] as String? ?? '—',
        pe: json['pe'] as String? ?? '—',
        turnover: json['turnover'] as String? ?? '—',
      );

  /// 打码后的代码，例如 `SZ · 30••••`。
  final String mask;
  final String board;
  final String industry;
  final String mktcap;
  final String pe;
  final String turnover;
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
    this.macro = const PaMacro(),
    this.news = const [],
  });

  /// 关键那根在本关 bars 里的下标。
  final int pivot;
  final PaMove move;

  /// 之后 3 根涨跌幅的 ATR 倍数。做多拿正、做空拿反。
  final double ret;
  final String kind;
  final String note;
  final PaChoice ai;
  final PaMacro macro;
  final List<PaNewsItem> news;

  double rOf(PaChoice choice) => switch (choice) {
        PaChoice.up => ret,
        PaChoice.down => -ret,
        PaChoice.wait => 0,
      };

  bool hitOf(PaChoice choice) =>
      choice != PaChoice.wait &&
      move != PaMove.flat &&
      choice.direction == (move == PaMove.up ? 1 : -1);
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

  static String bucket(String kind) {
    if (kind.startsWith('breakout')) return '突破';
    if (kind.startsWith('pullback')) return '回踩';
    return '边界';
  }

  static const buckets = ['突破', '回踩', '边界'];
}

/// 盘面的时间维度。
enum PaPeriod {
  hour,
  day,
  week,
  month;

  String get label => switch (this) {
        PaPeriod.hour => '60分',
        PaPeriod.day => '日',
        PaPeriod.week => '周',
        PaPeriod.month => '月',
      };

  /// 聚合粒度（以交易日计）。60 分线直接在分钟数据上取。
  int get groupBars => switch (this) {
        PaPeriod.hour => 1,
        PaPeriod.day => 1,
        PaPeriod.week => 5,
        PaPeriod.month => 21,
      };
}

/// 一关。
class PaLevel {
  const PaLevel({
    required this.id,
    required this.title,
    required this.meta,
    required this.bars,
    required this.mins,
    required this.rounds,
  });

  final String id;
  final String title;
  final PaMeta meta;

  /// 日线，长度 280。
  final List<PaBar> bars;

  /// 与 [bars] 逐日对齐的 60 分钟线（每天最多 4 根）。
  final List<List<PaBar>> mins;
  final List<PaRound> rounds;

  int get roundCount => rounds.length;

  /// 出题时展示的上下文根数。
  static const contextBars = 59;

  int windowStart(int roundIndex) {
    final pivot = rounds[roundIndex].pivot;
    return math.max(0, pivot - contextBars);
  }

  /// 把已经走出来的 [revealedDays] 根日线按 [period] 折成当前周期的序列。
  ///
  /// 60 分：把每天的 4 根摊平；周 / 月：按 5 / 21 个交易日聚合（我们没有日期，
  /// 只能用交易日数量近似，界面上也这么写）。
  List<PaBar> seriesFor(PaPeriod period, int revealedDays) {
    final end = revealedDays.clamp(0, bars.length);
    if (period == PaPeriod.hour) {
      final out = <PaBar>[];
      for (var i = 0; i < end; i++) {
        final day = i < mins.length ? mins[i] : const <PaBar>[];
        if (day.isEmpty) {
          // 缺 60 分数据的日子用日线兜底，避免图上出现空洞。
          out.add(bars[i]);
        } else {
          out.addAll(day);
        }
      }
      return out;
    }
    if (period == PaPeriod.day) return bars.sublist(0, end);
    final group = period.groupBars;
    final out = <PaBar>[];
    for (var start = 0; start < end; start += group) {
      final chunk = bars.sublist(start, math.min(start + group, end));
      if (chunk.isEmpty) continue;
      var high = chunk.first.high;
      var low = chunk.first.low;
      var volume = 0;
      for (final b in chunk) {
        high = math.max(high, b.high);
        low = math.min(low, b.low);
        volume += b.volume;
      }
      out.add(
        PaBar(
          open: chunk.first.open,
          high: high,
          low: low,
          close: chunk.last.close,
          volume: volume,
        ),
      );
    }
    return out;
  }

  /// 当前周期下，「关键那根」落在序列里的下标（也就是最后一根已揭示的 K）。
  int markerIndexFor(PaPeriod period, int revealedDays) {
    if (period == PaPeriod.hour) {
      var count = 0;
      for (var i = 0; i < revealedDays && i < bars.length; i++) {
        final day = i < mins.length ? mins[i] : const <PaBar>[];
        count += day.isEmpty ? 1 : day.length;
      }
      return math.max(0, count - 1);
    }
    final consumed = (revealedDays / period.groupBars).ceil();
    return math.max(0, consumed - 1);
  }
}

/// 一关里玩家的一道作答。
class PaRoundResult {
  const PaRoundResult({
    required this.round,
    required this.choice,
    required this.index,
    this.timedOut = false,
  });

  final PaRound round;
  final PaChoice choice;
  final int index;

  /// 超时未作答按观望处理。
  final bool timedOut;

  double get r => round.rOf(choice);
  bool get hit => round.hitOf(choice);
  double get aiR => round.rOf(round.ai);

  /// 这一回合的 R 差：我比 AI 多赚（少亏）为正。
  double get exchange => r - aiR;

  /// 我打到 AI 身上的伤害（R 差 × 3，封顶 20）。
  int get damageDealt =>
      exchange > 0.05 ? (exchange * 3).round().clamp(0, 20) : 0;

  /// AI 打到我身上的伤害。
  int get damageTaken =>
      exchange < -0.05 ? (-exchange * 3).round().clamp(0, 20) : 0;
}

/// 一关结束后的成绩。
class PaSessionScore {
  const PaSessionScore({
    required this.level,
    required this.results,
    required this.myHp,
    required this.aiHp,
  });

  final PaLevel level;
  final List<PaRoundResult> results;

  /// 结算后的剩余血量（0 表示被击倒）。
  final int myHp;
  final int aiHp;

  double get myR => results.fold<double>(0, (s, r) => s + r.r);
  double get aiR => results.fold<double>(0, (s, r) => s + r.aiR);

  int get hitCount => results.where((r) => r.hit).length;

  int get betCount => results
      .where((r) => r.choice != PaChoice.wait && r.round.move != PaMove.flat)
      .length;

  double get hitRate => betCount == 0 ? 0 : hitCount / betCount;

  double get betRate => results.isEmpty
      ? 0
      : results.where((r) => r.choice != PaChoice.wait).length / results.length;

  int get maxStreak {
    var best = 0;
    var run = 0;
    for (final r in results) {
      if (r.r > 0.05) {
        run += 1;
        best = math.max(best, run);
      } else {
        run = 0;
      }
    }
    return best;
  }

  /// 盘感分：0~100，50 分是「与市场打平」。
  int get score => (50 + 50 * _tanh(myR / 8)).round().clamp(0, 100);

  /// 三星评级：60 / 75 / 88 分三档。
  int get stars => score >= 88 ? 3 : (score >= 75 ? 2 : (score >= 60 ? 1 : 0));

  PaVerdict get verdict {
    if (myHp <= 0) return PaVerdict.lose;
    if (aiHp <= 0) return PaVerdict.win;
    if (betCount == 0) return PaVerdict.draw;
    final gap = myR - aiR;
    if (gap.abs() < 0.5) return PaVerdict.draw;
    return gap > 0 ? PaVerdict.win : PaVerdict.lose;
  }

  /// 这一场给段位加的积分。
  int get rankPoints => switch (verdict) {
        PaVerdict.win => 30 + (score - 50).clamp(0, 30),
        PaVerdict.draw => 10 + (score - 50).clamp(0, 15),
        PaVerdict.lose => 0,
      };

  Map<String, ({int hit, int total, double r})> get byBucket {
    final out = <String, ({int hit, int total, double r})>{};
    for (final b in PaKind.buckets) {
      out[b] = (hit: 0, total: 0, r: 0);
    }
    for (final r in results) {
      final key = PaKind.bucket(r.round.kind);
      final cur = out[key]!;
      out[key] = (
        hit: cur.hit + (r.hit ? 1 : 0),
        total: cur.total + 1,
        r: cur.r + r.r,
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

/// 段位：靠累计积分，不靠单场运气。
enum PaRank {
  bronze('青铜', 0),
  silver('白银', 120),
  gold('黄金', 300),
  platinum('铂金', 540),
  diamond('钻石', 840),
  king('王者', 1200);

  const PaRank(this.label, this.floor);

  final String label;
  final int floor;

  static PaRank of(int points) {
    var current = PaRank.bronze;
    for (final rank in PaRank.values) {
      if (points >= rank.floor) current = rank;
    }
    return current;
  }

  static PaRank? next(PaRank rank) {
    final i = PaRank.values.indexOf(rank);
    return i + 1 < PaRank.values.length ? PaRank.values[i + 1] : null;
  }

  /// 同段位内的三档：Ⅲ → Ⅱ → Ⅰ。
  static String tierLabel(PaRank rank, int points) {
    final next = PaRank.next(rank);
    if (next == null) return '${rank.label} Ⅰ';
    final span = next.floor - rank.floor;
    final ratio = ((points - rank.floor) / span).clamp(0.0, 1.0);
    final tier = ratio < 0.34 ? 'Ⅲ' : (ratio < 0.67 ? 'Ⅱ' : 'Ⅰ');
    return '${rank.label} $tier';
  }
}
