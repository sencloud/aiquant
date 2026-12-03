import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show rootBundle;

import '../core/storage/hive_setup.dart' show prefsBox;
import '../models/price_action.dart';

/// 盘感对战的关卡仓库 + 本机战绩。
///
/// 关卡随包离线（约 2 MB：日线 + 60 分钟线 + 宏观 + 新闻），不联网、不查账号。
/// 战绩与段位积分写在 Hive 的偏好箱里，换账号不影响。
class PriceActionStore extends ChangeNotifier {
  PriceActionStore._();
  static final PriceActionStore instance = PriceActionStore._();

  static const assetPath = 'assets/price_action/levels_v2.json';
  static const _progressKey = 'price_action.progress.v2';

  List<PaLevel>? _levels;
  bool _loading = false;
  String? _error;
  PaProgress _progress = PaProgress.empty();

  List<PaLevel> get levels => List.unmodifiable(_levels ?? const <PaLevel>[]);
  bool get loading => _loading;
  String? get error => _error;
  PaProgress get progress => _progress;
  bool get ready => (_levels?.isNotEmpty ?? false);

  PaLevel? get nextLevel {
    if (!ready) return null;
    for (final level in levels) {
      if (!_progress.cleared.contains(level.id)) return level;
    }
    return levels.first;
  }

  int get clearedCount => _progress.cleared.length;

  /// 段位（按累计积分）。
  PaRank get rank => PaRank.of(_progress.rankPoints);

  String get rankLabel => PaRank.tierLabel(rank, _progress.rankPoints);

  /// 离下一段还差多少分；已到王者返回 null。
  (PaRank, int)? get nextRank {
    final next = PaRank.next(rank);
    if (next == null) return null;
    return (next, (next.floor - _progress.rankPoints).clamp(0, next.floor));
  }

  Future<void> load() async {
    if (ready || _loading) return;
    _loading = true;
    _error = null;
    notifyListeners();
    try {
      final raw = await rootBundle.loadString(assetPath);
      _levels = _parse(raw);
      _progress = _readProgress();
      _error = _levels!.isEmpty ? '关卡数据是空的，请重新安装 App。' : null;
    } catch (error, stack) {
      debugPrint('price action levels failed: $error\n$stack');
      _error = '关卡数据读取失败。';
    } finally {
      _loading = false;
      notifyListeners();
    }
  }

  Future<void> record(PaSessionScore score) async {
    final id = score.level.id;
    final next = _progress.copyWith(
      cleared: {..._progress.cleared, id},
      bestScores: {
        ..._progress.bestScores,
        id: _max(_progress.bestScores[id] ?? 0, score.score),
      },
      plays: _progress.plays + 1,
      wins: _progress.wins + (score.verdict == PaVerdict.win ? 1 : 0),
      streak: score.verdict == PaVerdict.win ? _progress.streak + 1 : 0,
      bestStreak: _max(
        _progress.bestStreak,
        score.verdict == PaVerdict.win ? _progress.streak + 1 : 0,
      ),
      rankPoints: _progress.rankPoints + score.rankPoints,
      totalR: _progress.totalR + score.myR,
    );
    _progress = next;
    notifyListeners();
    await _writeProgress(next);
  }

  @visibleForTesting
  void setLevelsForTesting(List<PaLevel> levels, {PaProgress? progress}) {
    _levels = levels;
    _progress = progress ?? PaProgress.empty();
    _loading = false;
    _error = null;
    notifyListeners();
  }

  static int _max(int a, int b) => a > b ? a : b;

  static List<PaLevel> _parse(String raw) {
    final root = jsonDecode(raw) as Map<String, dynamic>;
    final list = (root['levels'] as List).cast<Map<String, dynamic>>();
    return [
      for (final level in list)
        PaLevel(
          id: level['id'] as String,
          title: level['title'] as String,
          meta: PaMeta.fromJson(
            (level['meta'] as Map?)?.cast<String, dynamic>() ?? const {},
          ),
          bars: _bars(level['bars'] as List),
          mins: [
            for (final day in (level['mins'] as List? ?? const []))
              _bars(day as List),
          ],
          rounds: [
            for (final r in (level['rounds'] as List).cast<Map<String, dynamic>>())
              PaRound(
                pivot: (r['pivot'] as num).toInt(),
                move: PaMove.parse(r['answer'] as String),
                ret: (r['ret'] as num).toDouble(),
                kind: r['kind'] as String,
                note: r['note'] as String,
                ai: _choice(r['ai'] as String),
                macro: PaMacro.fromJson(
                  (r['macro'] as Map?)?.cast<String, dynamic>(),
                ),
                news: [
                  for (final n in (r['news'] as List? ?? const []))
                    PaNewsItem(
                      when: (n as Map)['t'] as String? ?? 'D-1',
                      title: n['title'] as String? ?? '',
                      src: n['src'] as String? ?? '',
                    ),
                ],
              ),
          ],
        ),
    ];
  }

  static List<PaBar> _bars(List raw) => [
        for (final b in raw.cast<List>())
          PaBar(
            open: (b[0] as num).toDouble(),
            high: (b[1] as num).toDouble(),
            low: (b[2] as num).toDouble(),
            close: (b[3] as num).toDouble(),
            volume: (b[4] as num).toInt(),
          ),
      ];

  static PaChoice _choice(String raw) => switch (raw) {
        'up' => PaChoice.up,
        'down' => PaChoice.down,
        _ => PaChoice.wait,
      };

  PaProgress _readProgress() {
    try {
      final raw = prefsBox.get(_progressKey);
      if (raw is String && raw.isNotEmpty) {
        return PaProgress.fromJson(jsonDecode(raw) as Map<String, dynamic>);
      }
    } catch (error, stack) {
      debugPrint('price action progress read failed: $error\n$stack');
    }
    return PaProgress.empty();
  }

  Future<void> _writeProgress(PaProgress progress) async {
    try {
      final box = prefsBox;
      await box.put(_progressKey, jsonEncode(progress.toJson()));
    } catch (error, stack) {
      debugPrint('price action progress write failed: $error\n$stack');
    }
  }
}

/// 本机战绩：通关、最高分、胜负、连胜、段位积分、累计 R。
class PaProgress {
  const PaProgress({
    required this.cleared,
    required this.bestScores,
    required this.plays,
    required this.wins,
    required this.streak,
    required this.bestStreak,
    required this.rankPoints,
    required this.totalR,
  });

  factory PaProgress.empty() => const PaProgress(
        cleared: <String>{},
        bestScores: <String, int>{},
        plays: 0,
        wins: 0,
        streak: 0,
        bestStreak: 0,
        rankPoints: 0,
        totalR: 0,
      );

  factory PaProgress.fromJson(Map<String, dynamic> json) => PaProgress(
        cleared: {...(json['cleared'] as List? ?? const []).cast<String>()},
        bestScores: {
          for (final e in (json['best'] as Map? ?? const {}).entries)
            e.key as String: (e.value as num).toInt(),
        },
        plays: (json['plays'] as num? ?? 0).toInt(),
        wins: (json['wins'] as num? ?? 0).toInt(),
        streak: (json['streak'] as num? ?? 0).toInt(),
        bestStreak: (json['bestStreak'] as num? ?? 0).toInt(),
        rankPoints: (json['rankPoints'] as num? ?? 0).toInt(),
        totalR: (json['totalR'] as num? ?? 0).toDouble(),
      );

  final Set<String> cleared;
  final Map<String, int> bestScores;
  final int plays;
  final int wins;
  final int streak;
  final int bestStreak;
  final int rankPoints;
  final double totalR;

  int get losses => (plays - wins).clamp(0, plays);

  int? bestScoreOf(String levelId) => bestScores[levelId];

  int get topScore =>
      bestScores.isEmpty ? 0 : bestScores.values.reduce((a, b) => a > b ? a : b);

  int get winRate => plays == 0 ? 0 : (wins / plays * 100).round();

  /// 关卡星级：按最高盘感分换算。
  int starsOf(String levelId) {
    final best = bestScores[levelId];
    if (best == null) return 0;
    return best >= 88 ? 3 : (best >= 75 ? 2 : (best >= 60 ? 1 : 0));
  }

  PaProgress copyWith({
    Set<String>? cleared,
    Map<String, int>? bestScores,
    int? plays,
    int? wins,
    int? streak,
    int? bestStreak,
    int? rankPoints,
    double? totalR,
  }) =>
      PaProgress(
        cleared: cleared ?? this.cleared,
        bestScores: bestScores ?? this.bestScores,
        plays: plays ?? this.plays,
        wins: wins ?? this.wins,
        streak: streak ?? this.streak,
        bestStreak: bestStreak ?? this.bestStreak,
        rankPoints: rankPoints ?? this.rankPoints,
        totalR: totalR ?? this.totalR,
      );

  Map<String, dynamic> toJson() => {
        'cleared': cleared.toList()..sort(),
        'best': bestScores,
        'plays': plays,
        'wins': wins,
        'streak': streak,
        'bestStreak': bestStreak,
        'rankPoints': rankPoints,
        'totalR': totalR,
      };
}
