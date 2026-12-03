import 'package:flutter/material.dart';

import '../../models/price_action.dart';
import '../../services/price_action_engine.dart';
import '../../services/price_action_repository.dart';
import '../../theme/app_theme.dart';
import '../../widgets/wk_kit.dart';
import 'pa_session_screen.dart';
import 'widgets/pa_chart.dart';

/// 一关的结算：先给分数和胜负，再按位置类型拆命中率，最后逐题复盘。
class PaResultScreen extends StatelessWidget {
  const PaResultScreen({super.key, required this.score});

  final PaSessionScore score;

  void _replay(BuildContext context) {
    Navigator.of(context).pushReplacement(
      MaterialPageRoute<void>(
        builder: (_) => PaSessionScreen(level: score.level),
      ),
    );
  }

  void _nextLevel(BuildContext context) {
    final store = PriceActionStore.instance;
    final levels = store.levels;
    final index = levels.indexWhere((l) => l.id == score.level.id);
    final next = index >= 0 && index + 1 < levels.length ? levels[index + 1] : null;
    if (next == null) {
      Navigator.of(context).popUntil((route) => route.isFirst);
      return;
    }
    Navigator.of(context).pushReplacement(
      MaterialPageRoute<void>(builder: (_) => PaSessionScreen(level: next)),
    );
  }

  @override
  Widget build(BuildContext context) {
    final verdict = score.verdict;
    final verdictLabel = switch (verdict) {
      PaVerdict.win => '赢过 AI',
      PaVerdict.lose => '输给 AI',
      PaVerdict.draw => '和 AI 打平',
    };
    final verdictTone = switch (verdict) {
      PaVerdict.win => AppColors.positive,
      PaVerdict.lose => AppColors.negative,
      PaVerdict.draw => AppColors.textSecondary,
    };
    final buckets = score.byBucket;
    return Scaffold(
      backgroundColor: AppColors.bgBase,
      appBar: AppBar(
        title: Text(
          '第 ${int.tryParse(score.level.id.substring(1)) ?? score.level.id} 关 · 结算',
        ),
        leading: IconButton(
          icon: const Icon(Icons.close_rounded),
          onPressed: () => Navigator.of(context).popUntil((route) => route.isFirst),
          tooltip: '回首页',
        ),
      ),
      body: SafeArea(
        top: false,
        child: ListView(
          padding: const EdgeInsets.fromLTRB(
            AppSpace.md,
            AppSpace.md,
            AppSpace.md,
            AppSpace.xl,
          ),
          children: [
            _ScoreCard(score: score, verdictLabel: verdictLabel, tone: verdictTone),
            const SizedBox(height: AppSpace.md),
            WkGroup(
              header: '分类命中',
              children: [
                for (final bucket in PaKind.buckets)
                  WkRow(
                    title: bucket,
                    subtitle: '命中 ${buckets[bucket]!.hit}/${buckets[bucket]!.total}',
                    value: buckets[bucket]!.total == 0
                        ? '—'
                        : PaCopy.r(buckets[bucket]!.r),
                    titleColor: buckets[bucket]!.total == 0
                        ? AppColors.textSecondary
                        : null,
                  ),
              ],
            ),
            WkGroup(
              header: '逐题复盘',
              footer: '点开任意一题看当时的图和两边的选择。行情来自公开历史日线，'
                  '标的与日期已隐藏；AI 对手用同一套价格行为规则，不看未来数据。',
              children: [
                for (final result in score.results)
                  _RoundRow(
                    result: result,
                    onTap: () => _openRound(context, result),
                  ),
              ],
            ),
            const SizedBox(height: AppSpace.md),
            WkPrimaryButton(
              label: '再来一次',
              icon: Icons.replay_rounded,
              onPressed: () => _replay(context),
            ),
            const SizedBox(height: AppSpace.sm),
            OutlinedButton(
              onPressed: () => _nextLevel(context),
              style: OutlinedButton.styleFrom(
                minimumSize: const Size.fromHeight(46),
                backgroundColor: AppColors.bgSurface,
                side: BorderSide(color: AppColors.borderMed),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(AppRadius.md),
                ),
              ),
              child: const Text('下一关'),
            ),
          ],
        ),
      ),
    );
  }

  void _openRound(BuildContext context, PaRoundResult result) {
    showModalBottomSheet<void>(
      context: context,
      backgroundColor: AppColors.bgSurface,
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(12)),
      ),
      builder: (context) => _RoundSheet(score: score, result: result),
    );
  }
}

class _ScoreCard extends StatelessWidget {
  const _ScoreCard({
    required this.score,
    required this.verdictLabel,
    required this.tone,
  });

  final PaSessionScore score;
  final String verdictLabel;
  final Color tone;

  @override
  Widget build(BuildContext context) {
    return Container(
      decoration: BoxDecoration(
        color: AppColors.bgSurface,
        borderRadius: BorderRadius.circular(AppRadius.lg),
      ),
      padding: const EdgeInsets.fromLTRB(
        AppSpace.lg,
        AppSpace.lg,
        AppSpace.lg,
        AppSpace.md,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.end,
            children: [
              Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    '盘感分',
                    style: AppType.micro.copyWith(color: AppColors.textTertiary),
                  ),
                  Text(
                    '${score.score}',
                    style: AppType.display.copyWith(
                      fontSize: 44,
                      height: 1.05,
                      fontWeight: FontWeight.w700,
                      fontFeatures: const [FontFeature.tabularFigures()],
                    ),
                  ),
                ],
              ),
              const SizedBox(width: AppSpace.md),
              Padding(
                padding: const EdgeInsets.only(bottom: 6),
                child: WkTag(verdictLabel, tone: tone, filled: true),
              ),
              const Spacer(),
              Padding(
                padding: const EdgeInsets.only(bottom: 4),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.end,
                  children: [
                    Text(
                      '我 ${PaCopy.r(score.myR)}',
                      style: AppType.caption.copyWith(
                        color: AppColors.textPrimary,
                        fontWeight: FontWeight.w600,
                        fontFeatures: const [FontFeature.tabularFigures()],
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      'AI ${PaCopy.r(score.aiR)}',
                      style: AppType.micro.copyWith(
                        color: AppColors.textSecondary,
                        fontFeatures: const [FontFeature.tabularFigures()],
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: AppSpace.md),
          Text(
            PaCopy.verdictHeadline(score),
            style: AppType.caption.copyWith(
              color: AppColors.textPrimary,
              height: 1.65,
            ),
          ),
        ],
      ),
    );
  }
}

class _RoundRow extends StatelessWidget {
  const _RoundRow({required this.result, required this.onTap});

  final PaRoundResult result;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final r = result.r;
    final tone = r > 0.05
        ? AppColors.positive
        : r < -0.05
            ? AppColors.negative
            : AppColors.textSecondary;
    final mark = result.hit
        ? Icons.check_circle_rounded
        : result.choice == PaChoice.wait
            ? Icons.remove_circle_outline_rounded
            : Icons.cancel_rounded;
    return WkRow(
      leading: Icon(mark, size: 20, color: tone),
      title: '${result.index + 1}. ${PaKind.label(result.round.kind)}',
      subtitle: '我 ${result.choice.label} · AI ${result.round.ai.label} · '
          '实际 ${result.round.move.label}',
      value: PaCopy.r(r),
      onTap: onTap,
      trailing: null,
    );
  }
}

class _RoundSheet extends StatelessWidget {
  const _RoundSheet({required this.score, required this.result});

  final PaSessionScore score;
  final PaRoundResult result;

  @override
  Widget build(BuildContext context) {
    final level = score.level;
    final round = result.round;
    final start = level.windowStart(result.index);
    final bars = level.bars.sublist(start, (round.pivot + 1 + 3).clamp(0, level.bars.length));
    return Padding(
      padding: const EdgeInsets.fromLTRB(
        AppSpace.lg,
        AppSpace.md,
        AppSpace.lg,
        AppSpace.lg,
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Text(
                '第 ${result.index + 1} 题 · ${PaKind.label(round.kind)}',
                style: AppType.title.copyWith(fontSize: 16),
              ),
              const Spacer(),
              WkTag('我 ${result.choice.label}', tone: AppColors.amber),
              const SizedBox(width: AppSpace.xs),
              WkTag('AI ${round.ai.label}'),
            ],
          ),
          const SizedBox(height: AppSpace.md),
          SizedBox(
            height: 240,
            child: PaChart(
              bars: bars,
              questionIndex: round.pivot - start,
              revealedFuture: 3,
              structure: PaStructure.of(level, result.index),
            ),
          ),
          const SizedBox(height: AppSpace.md),
          Text(
            '关键位：图上两条虚线就是这题的前高与前低。${round.note}',
            style: AppType.caption.copyWith(
              color: AppColors.textSecondary,
              height: 1.65,
            ),
          ),
          const SizedBox(height: AppSpace.md),
          Text(
            PaCopy.settle(round, result.choice),
            style: AppType.caption.copyWith(
              color: AppColors.textPrimary,
              height: 1.6,
            ),
          ),
        ],
      ),
    );
  }
}
