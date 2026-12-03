import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show rootBundle;

import '../core/storage/hive_setup.dart' show prefsBox;
import '../models/price_action.dart';

/// 盘感练习的关卡仓库 + 本地进度。
///
/// 关卡数据随包打进来（288 KB），不联网：24 关都是脱敏后的历史行情，
/// 每次启动解析一次就缓存住；进度写在 Hive 的偏好箱里，换账号不动它
/// —— 盘感是练给自己的，和登录账号无关。
class PriceActionStore extends ChangeNotifier {
  PriceActionStore._();
  static final PriceActionStore instance = PriceActionStore._();

  static const assetPath = 'assets/price_action/levels_v1.json';
  static const _progressKey = 'price_action.progress.v1';

  List<PaLevel>? _levels;
  bool _loading = false;
  String? _error;
  PaProgress _progress = PaProgress.empty();

  List<PaLevel> get levels => List.unmodifiable(_levels ?? const <PaLevel>[]);
  bool get loading => _loading;
  String? get error => _error;
  PaProgress get progress => _progress;
  bool get ready => (_levels?.isNotEmpty ?? false);

  /// 下一关：第一关没通关的；全通了就回到最差的一关重新练。
  PaLevel? get nextLevel {
    if (!ready) return null;
    for (final level in levels) {
      if (!_progress.cleared.contains(level.id)) return level;
    }
    return levels.first;
  }

  int get clearedCount => _progress.cleared.length;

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

  /// 记一场：写最高分、通关标记、战绩与连胜。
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
          bars: [
            for (final bar in (level['bars'] as List).cast<List>())
              PaBar(
                open: (bar[0] as num).toDouble(),
                high: (bar[1] as num).toDouble(),
                low: (bar[2] as num).toDouble(),
                close: (bar[3] as num).toDouble(),
                volume: (bar[4] as num).toInt(),
              ),
          ],
          rounds: [
            for (final round in (level['rounds'] as List).cast<Map<String, dynamic>>())
              PaRound(
                pivot: (round['pivot'] as num).toInt(),
                move: PaMove.parse(round['answer'] as String),
                ret: (round['ret'] as num).toDouble(),
                kind: round['kind'] as String,
                note: round['note'] as String,
                ai: _choice(round['ai'] as String),
              ),
          ],
        ),
    ];
  }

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
      // 进度坏了不该挡住玩：按空白进度重新开始，下一次保存自然覆盖。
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

/// 本地进度：哪关通了、每关最高分、总战绩和连胜。
class PaProgress {
  const PaProgress({
    required this.cleared,
    required this.bestScores,
    required this.plays,
    required this.wins,
    required this.streak,
    required this.bestStreak,
  });

  factory PaProgress.empty() => const PaProgress(
        cleared: <String>{},
        bestScores: <String, int>{},
        plays: 0,
        wins: 0,
        streak: 0,
        bestStreak: 0,
      );

  factory PaProgress.fromJson(Map<String, dynamic> json) => PaProgress(
        cleared: {...(json['cleared'] as List? ?? const []).cast<String>()},
        bestScores: {
          for (final entry in (json['best'] as Map? ?? const {}).entries)
            entry.key as String: (entry.value as num).toInt(),
        },
        plays: (json['plays'] as num? ?? 0).toInt(),
        wins: (json['wins'] as num? ?? 0).toInt(),
        streak: (json['streak'] as num? ?? 0).toInt(),
        bestStreak: (json['bestStreak'] as num? ?? 0).toInt(),
      );

  final Set<String> cleared;
  final Map<String, int> bestScores;
  final int plays;
  final int wins;
  final int streak;
  final int bestStreak;

  int get losses => (plays - wins).clamp(0, plays);

  int? bestScoreOf(String levelId) => bestScores[levelId];

  int get topScore => bestScores.isEmpty
      ? 0
      : bestScores.values.reduce((a, b) => a > b ? a : b);

  PaProgress copyWith({
    Set<String>? cleared,
    Map<String, int>? bestScores,
    int? plays,
    int? wins,
    int? streak,
    int? bestStreak,
  }) =>
      PaProgress(
        cleared: cleared ?? this.cleared,
        bestScores: bestScores ?? this.bestScores,
        plays: plays ?? this.plays,
        wins: wins ?? this.wins,
        streak: streak ?? this.streak,
        bestStreak: bestStreak ?? this.bestStreak,
      );

  Map<String, dynamic> toJson() => {
        'cleared': cleared.toList()..sort(),
        'best': bestScores,
        'plays': plays,
        'wins': wins,
        'streak': streak,
        'bestStreak': bestStreak,
      };
}
