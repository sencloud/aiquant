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
    meta: const PaMeta(
      mask: 'SZ · 30••••',
      board: '创业板',
      industry: '电力设备',
      mktcap: '800–1200 亿',
      pe: '28–35 倍',
      turnover: '1–3%',
    ),
    bars: bars,
    mins: [for (var i = 0; i < bars.length; i++) <PaBar>[bars[i]]],
    rounds: const [
      PaRound(
        pivot: 70,
        move: PaMove.up,
        ret: 1.2,
        kind: 'breakout_up',
        note: '收在前高之上，方向延续。',
        ai: PaChoice.up,
        macro: PaMacro(cpi: '2.1', pmi: '50.8', m2: '9.4', shibor: '2.30', us10y: '0.74'),
        news: [PaNewsItem(when: 'D-2', title: '央行开展逆回购操作', src: '新华网')],
      ),
      PaRound(
        pivot: 78,
        move: PaMove.down,
        ret: -0.8,
        kind: 'range_top',
        note: '上沿留了上影，价格没站住。',
        ai: PaChoice.wait,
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
  group('单题结算', () {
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

  group('一场对战', () {
    test('R 合计、伤害、胜负与盘感分都在合理区间', () {
      final level = _level();
      final results = [
        PaRoundResult(round: level.rounds[0], choice: PaChoice.up, index: 0),
        PaRoundResult(round: level.rounds[1], choice: PaChoice.up, index: 1),
        PaRoundResult(round: level.rounds[2], choice: PaChoice.wait, index: 2),
      ];
      final score = PaSessionScore(
        level: level,
        results: results,
        myHp: 64,
        aiHp: 38,
      );

      expect(score.myR, closeTo(1.2 - 0.8, 1e-9));
      expect(score.aiR, closeTo(1.2, 1e-9));
      expect(score.verdict, PaVerdict.lose);
      expect(score.score, inInclusiveRange(0, 100));
      expect(score.stars, inInclusiveRange(0, 3));
      expect(score.betCount, 2);
      expect(score.hitCount, 1);
      expect(score.hitRate, 0.5);
      // 第 2 题押反（我做多 -0.8R、AI 观望 0R）：这一回合我掉血。
      expect(results[1].damageTaken, greaterThan(0));
      expect(results[1].damageDealt, 0);
      // 第 1 题我和 AI 同向：平分秋色，不掉血。
      expect(results[0].damageTaken, 0);
      expect(results[0].damageDealt, 0);
    });

    test('一题都没出手：判平，不记胜场', () {
      final level = _level();
      final results = [
        for (var i = 0; i < level.rounds.length; i++)
          PaRoundResult(round: level.rounds[i], choice: PaChoice.wait, index: i),
      ];
      final score = PaSessionScore(
        level: level,
        results: results,
        myHp: 100,
        aiHp: 100,
      );
      expect(score.myR, 0);
      expect(score.betCount, 0);
      expect(score.score, 50);
      expect(score.verdict, PaVerdict.draw);
      expect(PaCopy.verdictHeadline(score), contains('一个都没出手'));
    });

    test('血条空了就是被击倒，不管比分', () {
      final level = _level();
      final score = PaSessionScore(
        level: level,
        results: [
          PaRoundResult(round: level.rounds[0], choice: PaChoice.up, index: 0),
        ],
        myHp: 0,
        aiHp: 70,
      );
      expect(score.verdict, PaVerdict.lose);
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
        myHp: 80,
        aiHp: 90,
      );
      final buckets = score.byBucket;
      expect(buckets['突破']!.total, 1);
      expect(buckets['突破']!.hit, 1);
      expect(buckets['边界']!.total, 2);
      expect(buckets['边界']!.hit, 1);
    });
  });

  group('周期与段位', () {
    test('周线按 5 个交易日聚合，60 分线按分钟展开', () {
      final level = _level();
      final week = level.seriesFor(PaPeriod.week, 20);
      expect(week.length, 4);
      expect(week.first.open, level.bars.first.open);
      expect(week.first.close, level.bars[4].close);
      final hour = level.seriesFor(PaPeriod.hour, 20);
      expect(hour.length, 20);
      expect(level.markerIndexFor(PaPeriod.week, 20), 3);
    });

    test('段位随积分上升，同段分三档', () {
      expect(PaRank.of(0), PaRank.bronze);
      expect(PaRank.of(300), PaRank.gold);
      expect(PaRank.tierLabel(PaRank.bronze, 0), '青铜 Ⅲ');
      expect(PaRank.tierLabel(PaRank.gold, 500), contains('黄金'));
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
        rankPoints: 180,
        totalR: 12.5,
      );
      final back = PaProgress.fromJson(progress.toJson());
      expect(back.cleared, {'L01', 'L02'});
      expect(back.bestScores, {'L01': 72, 'L02': 88});
      expect(back.plays, 5);
      expect(back.wins, 3);
      expect(back.losses, 2);
      expect(back.streak, 2);
      expect(back.bestStreak, 3);
      expect(back.rankPoints, 180);
      expect(back.totalR, 12.5);
      expect(back.topScore, 88);
      expect(back.starsOf('L02'), 3);
    });
  });

  group('对战页', () {
    setUp(() {
      PriceActionStore.instance
          .setLevelsForTesting([_level()], progress: PaProgress.empty());
    });

    testWidgets('推进一根后才出题，作答后揭晓 R 与伤害', (tester) async {
      await tester.binding.setSurfaceSize(const Size(390, 844));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.build(),
          home: PaSessionScreen(level: _level()),
        ),
      );
      await tester.pump();

      expect(find.text('ROUND 1/3'), findsOneWidget);
      expect(find.text('推进一根'), findsOneWidget);
      expect(find.text('做多'), findsNothing);

      await tester.tap(find.byKey(const ValueKey('pa-advance-button')));
      await tester.pump(const Duration(milliseconds: 250));

      expect(find.text('做多'), findsOneWidget);
      expect(find.text('观望'), findsOneWidget);
      expect(find.text('做空'), findsOneWidget);
      expect(find.textContaining('接下来 3 根？'), findsOneWidget);

      await tester.tap(find.text('做多'));
      await tester.pump(const Duration(milliseconds: 250));

      expect(find.text('+1.20 R'), findsWidgets);
      expect(find.text('押对方向'), findsOneWidget);
      expect(find.text('平分秋色'), findsOneWidget);
      expect(find.text('下一回合'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });
}
