import 'package:fincept_app/models/price_action.dart';
import 'package:fincept_app/screens/price_action/pa_session_screen.dart';
import 'package:fincept_app/services/price_action_engine.dart';
import 'package:fincept_app/services/price_action_repository.dart';
import 'package:fincept_app/theme/app_theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

/// 一段合成行情：价格单调上行，长度够一关的最小上下文（60 根）。
PaLevel _level() {
  final bars = <PaBar>[];
  var price = 10.0;
  for (var i = 0; i < 90; i++) {
    final open = price;
    price += 0.1;
    bars.add(
      PaBar(
        open: open,
        high: price + 0.05,
        low: open - 0.05,
        close: price,
        volume: 1000,
      ),
    );
  }
  return PaLevel(
    id: 'L99',
    title: '趋势段',
    bars: bars,
    rounds: const [
      PaRound(
        pivot: 70,
        move: PaMove.up,
        ret: 1.2,
        kind: 'breakout_up',
        note: '收在前高之上，方向延续。',
        ai: PaChoice.up,
      ),
      PaRound(
        pivot: 78,
        move: PaMove.down,
        ret: -0.8,
        kind: 'range_top',
        note: '上沿留了上影，价格没站住。',
        ai: PaChoice.down,
      ),
      PaRound(
        pivot: 86,
        move: PaMove.flat,
        ret: 0.1,
        kind: 'exhaust_up',
        note: '上影很长，追多的胜率不高。',
        ai: PaChoice.wait,
      ),
    ],
  );
}

void main() {
  group('PaRound 结算', () {
    test('做多拿正 R、做空拿反 R、观望是 0', () {
      const round = PaRound(
        pivot: 10,
        move: PaMove.up,
        ret: 1.4,
        kind: 'breakout_up',
        note: '',
        ai: PaChoice.up,
      );
      expect(round.rOf(PaChoice.up), 1.4);
      expect(round.rOf(PaChoice.down), -1.4);
      expect(round.rOf(PaChoice.wait), 0);
    });

    test('观望不算押对也不算押错', () {
      const round = PaRound(
        pivot: 10,
        move: PaMove.down,
        ret: -0.9,
        kind: 'range_top',
        note: '',
        ai: PaChoice.down,
      );
      expect(round.hitOf(PaChoice.down), isTrue);
      expect(round.hitOf(PaChoice.up), isFalse);
      expect(round.hitOf(PaChoice.wait), isFalse);
    });
  });

  group('一关成绩', () {
    test('R 合计、胜负与盘感分都在合理区间', () {
      final level = _level();
      final results = [
        PaRoundResult(round: level.rounds[0], choice: PaChoice.up, index: 0),
        PaRoundResult(round: level.rounds[1], choice: PaChoice.up, index: 1),
        PaRoundResult(round: level.rounds[2], choice: PaChoice.wait, index: 2),
      ];
      final score = PaSessionScore(level: level, results: results);

      expect(score.myR, closeTo(1.2 - 0.8, 1e-9));
      expect(score.aiR, closeTo(1.2 + 0.8, 1e-9));
      expect(score.verdict, PaVerdict.lose);
      expect(score.score, inInclusiveRange(0, 100));
      // 只算出手且真正走出方向的题：第 1 题押对，第 2 题押反。
      expect(score.betCount, 2);
      expect(score.hitCount, 1);
      expect(score.hitRate, 0.5);
    });

    test('全观望时没有命中率，分数如实标在 50 分', () {
      final level = _level();
      final results = [
        for (var i = 0; i < level.rounds.length; i++)
          PaRoundResult(round: level.rounds[i], choice: PaChoice.wait, index: i),
      ];
      final score = PaSessionScore(level: level, results: results);
      expect(score.myR, 0);
      expect(score.betCount, 0);
      expect(score.score, 50);
      expect(PaCopy.verdictHeadline(score), contains('一个都没出手'));
    });

    test('分类命中按突破 / 回踩 / 边界归组', () {
      final level = _level();
      final score = PaSessionScore(
        level: level,
        results: [
          PaRoundResult(round: level.rounds[0], choice: PaChoice.up, index: 0),
          PaRoundResult(round: level.rounds[1], choice: PaChoice.down, index: 1),
          PaRoundResult(round: level.rounds[2], choice: PaChoice.wait, index: 2),
        ],
      );
      final buckets = score.byBucket;
      expect(buckets['突破']!.total, 1);
      expect(buckets['突破']!.hit, 1);
      expect(buckets['边界']!.total, 2);
      expect(buckets['边界']!.hit, 1);
    });
  });

  group('进度', () {
    test('JSON 往返不丢字段', () {
      final progress = PaProgress.empty().copyWith(
        cleared: {'L01', 'L02'},
        bestScores: {'L01': 72, 'L02': 88},
        plays: 5,
        wins: 3,
        streak: 2,
        bestStreak: 3,
      );
      final back = PaProgress.fromJson(progress.toJson());
      expect(back.cleared, {'L01', 'L02'});
      expect(back.bestScores, {'L01': 72, 'L02': 88});
      expect(back.plays, 5);
      expect(back.wins, 3);
      expect(back.losses, 2);
      expect(back.streak, 2);
      expect(back.bestStreak, 3);
      expect(back.topScore, 88);
    });
  });

  group('关卡页', () {
    setUp(() {
      PriceActionStore.instance
          .setLevelsForTesting([_level()], progress: PaProgress.empty());
    });

    testWidgets('推进一根后才出题，作答后揭晓 R 与 AI 的选择', (tester) async {
      await tester.binding.setSurfaceSize(const Size(390, 844));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.build(),
          home: PaSessionScreen(level: _level()),
        ),
      );
      await tester.pump();

      expect(find.text('推进一根'), findsOneWidget);
      expect(find.text('做多'), findsNothing);

      await tester.tap(find.text('推进一根'));
      await tester.pump(const Duration(milliseconds: 250));

      expect(find.text('做多'), findsOneWidget);
      expect(find.text('观望'), findsOneWidget);
      expect(find.text('做空'), findsOneWidget);
      expect(find.textContaining('接下来 3 根？'), findsOneWidget);

      await tester.tap(find.text('做多'));
      await tester.pump(const Duration(milliseconds: 250));

      expect(find.text('+1.20 R'), findsWidgets);
      expect(find.text('押对方向'), findsOneWidget);
      expect(find.textContaining('AI 做多'), findsOneWidget);
      expect(find.text('下一题'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });
}
