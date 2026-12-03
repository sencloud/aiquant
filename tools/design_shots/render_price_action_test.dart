import 'dart:io';

import 'package:fincept_app/core/storage/hive_setup.dart';
import 'package:fincept_app/models/price_action.dart';
import 'package:fincept_app/models/trade_review.dart';
import 'package:fincept_app/screens/price_action/pa_home_screen.dart';
import 'package:fincept_app/screens/price_action/pa_result_screen.dart';
import 'package:fincept_app/screens/price_action/pa_session_screen.dart';
import 'package:fincept_app/screens/trade_review/trade_review_history.dart';
import 'package:fincept_app/services/price_action_repository.dart';
import 'package:fincept_app/services/trade_review_repository.dart';
import 'package:fincept_app/theme/app_theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_dotenv/flutter_dotenv.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';

/// 只用来出设计走查图：`flutter test --update-goldens test/render_price_action_test.dart`。
/// 不是断言测试——所有 golden 都是给人看的 390x844 截图。
const _shotKey = ValueKey('shot');

Future<void> _loadCjkFont() async {
  final file = File(r'C:\Windows\Fonts\simhei.ttf');
  if (!file.existsSync()) return;
  final bytes = file.readAsBytesSync();
  // 测试环境默认字体是 Ahem（所有字都是方块），要在截图里看到真字，
  // 得把中文字体同时注册成默认族名和主题里的 fallback 族名。
  for (final family in const ['Roboto', 'Ahem', 'Microsoft YaHei']) {
    final loader = FontLoader(family)
      ..addFont(Future.value(ByteData.view(bytes.buffer)));
    await loader.load();
  }
}

Widget _frame(Widget child) {
  final base = AppTheme.build();
  // 截图专用主题：把默认族名钉在加载进来的中文字体上，否则测试环境会用
  // Ahem 把所有字画成方块。产品主题不动。
  final theme = base.copyWith(
    textTheme: base.textTheme.apply(
      fontFamily: 'Microsoft YaHei',
      fontFamilyFallback: AppType.sansFallback,
    ),
  );
  return RepaintBoundary(
    key: _shotKey,
    child: MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: theme,
      home: child,
    ),
  );
}

void main() {
  late Directory tempDir;

  setUpAll(() async {
    dotenv.testLoad(fileInput: 'API_BASE_URL=http://127.0.0.1:9');
    tempDir = await Directory.systemTemp.createTemp('pa-shot-');
    Hive.init(tempDir.path);
    await Hive.openBox(kBoxPrefs);
    await _loadCjkFont();
  });

  tearDownAll(() async {
    await Hive.close();
    await tempDir.delete(recursive: true);
  });

  Future<void> pumpScreen(WidgetTester tester, Widget child) async {
    await tester.binding.setSurfaceSize(const Size(390, 844));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(_frame(child));
    await tester.pump();
  }

  Future<void> shot(WidgetTester tester, String name) async {
    await expectLater(
      find.byKey(_shotKey),
      matchesGoldenFile('screens/$name.png'),
    );
  }

  testWidgets('盘感首页', (tester) async {
    await tester.runAsync(() => PriceActionStore.instance.load());
    await pumpScreen(tester, const PaHomeScreen());
    await tester.pump(const Duration(milliseconds: 400));
    await shot(tester, '01-home');
  });

  testWidgets('对局三态', (tester) async {
    await tester.runAsync(() => PriceActionStore.instance.load());
    final level = PriceActionStore.instance.levels.first;
    await pumpScreen(tester, PaSessionScreen(level: level));
    await shot(tester, '02-level-advance');

    await tester.tap(find.byKey(const ValueKey('pa-advance-button')));
    await tester.pump(const Duration(milliseconds: 300));
    await shot(tester, '03-level-question');

    await tester.tap(find.byKey(const ValueKey('pa-choice-up')));
    await tester.pump(const Duration(milliseconds: 300));
    await shot(tester, '04-level-settle');
  });

  testWidgets('结算与逐题复盘', (tester) async {
    await tester.runAsync(() => PriceActionStore.instance.load());
    final level = PriceActionStore.instance.levels[2];
    final results = <PaRoundResult>[
      for (var i = 0; i < level.rounds.length; i++)
        PaRoundResult(
          round: level.rounds[i],
          choice: i % 5 == 4 ? PaChoice.wait : (i.isEven ? PaChoice.up : PaChoice.down),
          index: i,
        ),
    ];
    final score = PaSessionScore(
      level: level,
      results: results,
      myHp: 46,
      aiHp: 12,
    );
    await pumpScreen(tester, PaResultScreen(score: score));
    await tester.pump(const Duration(milliseconds: 300));
    await shot(tester, '05-result');

    await tester.tap(find.text('1. ${_kindLabel(level.rounds.first)}'));
    await tester.pumpAndSettle();
    await shot(tester, '06-round-sheet');
  });

  testWidgets('交易记录（含新增）', (tester) async {
    await tester.runAsync(() => TradeReviewStore.instance.save(_reportFixture()));
    await pumpScreen(tester, const TradeReviewHistoryScreen());
    await tester.pump(const Duration(milliseconds: 300));
    await shot(tester, '07-trade-history');

    await tester.runAsync(() => TradeReviewStore.instance.clear());
    await tester.pump(const Duration(milliseconds: 300));
    await shot(tester, '08-trade-empty');
  });
}

String _kindLabel(PaRound round) => PaKind.label(round.kind);

TradeReviewReport _reportFixture() {
  const insight = TradeInsight(
    kind: TradeInsightKind.logic,
    title: '先小仓试探，确认强势后加仓',
    body: '你把更有延续性的持仓留在账户里，但卖出时机仍然依赖盘中情绪。',
    evidence: ['样本里有 2 次同日换股。'],
  );
  return TradeReviewReport(
    id: 'shot-report',
    createdAt: DateTime(2026, 11, 22, 19, 30),
    title: '强势股加仓有效，但盈利单退出偏早',
    brokerHint: '东方财富',
    currency: 'CNY',
    trades: [
      ParsedTrade(
        occurredAt: DateTime(2026, 11, 21, 9, 48),
        symbol: '300308',
        name: '中际旭创',
        side: TradeSide.buy,
        quantity: 200,
        price: 158.6,
      ),
      ParsedTrade(
        occurredAt: DateTime(2026, 11, 22, 14, 17),
        symbol: '300059',
        name: '东方财富',
        side: TradeSide.sell,
        quantity: 500,
        price: 24.36,
      ),
    ],
    metrics: const TradeMetrics(
      realizedPnl: 1286.4,
      grossProfit: 2350,
      grossLoss: -1063.6,
      matchedSellCount: 2,
      winningSellCount: 1,
      losingSellCount: 1,
      winRate: 0.5,
      averageWin: 2350,
      averageLoss: -1063.6,
      profitLossRatio: 2.21,
      expectancy: 643.2,
      averageHoldingHours: 20.5,
      averageWinningHoldingHours: 18,
      averageLosingHoldingHours: 23,
      maxWinStreak: 1,
      maxLossStreak: 1,
      sameDayRoundTrips: 2,
      totalFees: 21.4,
      turnover: 48260,
      feeRatio: 0.0004,
      concentrationRatio: 0.58,
      maxSymbolsInDay: 2,
      averageSymbolsPerDay: 1.5,
      maxTradesInDay: 3,
      averageTradesPerTradingDay: 2.5,
      tradingDayCount: 2,
      openLotCount: 1,
      bestTradePnl: 2350,
      worstTradePnl: -1063.6,
    ),
    logic: const [insight],
    problems: const [
      TradeInsight(
        kind: TradeInsightKind.problem,
        title: '盈利单退出过早',
        body: '卖出过早，缺少可验证的退出条件。',
        evidence: ['样本里有 2 次同日换股。'],
      ),
    ],
    improvements: const [
      TradeInsight(
        kind: TradeInsightKind.improvement,
        title: '先写下退出条件',
        body: '下单前写下止盈、止损和再次加仓各自的触发条件。',
      ),
    ],
    warnings: const [],
  );
}
