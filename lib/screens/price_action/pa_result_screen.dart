import 'package:flutter/material.dart';

import '../../models/price_action.dart';
import '../../services/price_action_engine.dart';
import '../../services/price_action_repository.dart';
import '../../theme/app_theme.dart';
import '../../widgets/wk_kit.dart';
import 'pa_session_screen.dart';
import 'widgets/pa_chart.dart';

/// 战报：先给胜负与血量，再给盘感分、段位进度、分类命中，最后逐题复盘。
class PaResultScreen extends StatelessWidget {
  const PaResultScreen({super.key, required this.score});

  final PaSessionScore score;

  void _replay(BuildContext context) {
    Navigator.of(context).pushReplacement(
      MaterialPageRoute<void>(builder: (_) => PaSessionScreen(level: score.level)),
    );
  }

  void _nextLevel(BuildContext context) {
    final levels = PriceActionStore.instance.levels;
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
    final buckets = score.byBucket;
    return Scaffold(
      backgroundColor: AppColors.bgBase,
      appBar: AppBar(
        title: Text(
          '战报 · 第 ${int.tryParse(score.level.id.substring(1)) ?? score.level.id} 关',
        ),
        leading: IconButton(
          icon: const Icon(Icons.close_rounded),
          onPressed: () => Navigator.of(context).popUntil((route) => route.isFirst),
          tooltip: '回大厅',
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
            _verdictCard(verdict),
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
              header: '逐回合',
              footer: '点开任意一回合看当时的图、两边的选择和这句解释。行情来自公开历史数据，'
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
              label: '再战一次',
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

  Widget _verdictCard(PaVerdict verdict) {
    final (label, tone) = switch (verdict) {
      PaVerdict.win => ('胜利', AppColors.gold),
      PaVerdict.lose => ('失败', const Color(0xFF7C8798)),
      PaVerdict.draw => ('平局', AppColors.textSecondary),
    };
    final store = PriceActionStore.instance;
    final next = store.nextRank;
    return Container(
      clipBehavior: Clip.antiAlias,
      decoration: BoxDecoration(
        gradient: const LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [Color(0xFF16294F), Color(0xFF0A1938)],
        ),
        borderRadius: BorderRadius.circular(AppRadius.lg),
        border: Border.all(
          color: (verdict == PaVerdict.win ? AppColors.gold : Colors.white24)
              .withValues(alpha: 0.4),
        ),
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
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              _seal(label, tone),
              const SizedBox(width: AppSpace.md),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '盘感分 ${score.score}',
                      style: AppType.title.copyWith(
                        color: Colors.white,
                        fontSize: 20,
                        fontFeatures: const [FontFeature.tabularFigures()],
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      '我 ${PaCopy.r(score.myR)} · AI ${PaCopy.r(score.aiR)}',
                      style: AppType.caption.copyWith(
                        color: Colors.white70,
                        fontFeatures: const [FontFeature.tabularFigures()],
                      ),
                    ),
                    const SizedBox(height: 4),
                    Row(
                      children: [
                        for (var i = 0; i < 3; i++)
                          Icon(
                            i < score.stars
                                ? Icons.star_rounded
                                : Icons.star_border_rounded,
                            size: 15,
                            color: i < score.stars ? AppColors.gold : Colors.white24,
                          ),
                        const SizedBox(width: 6),
                        Text(
                          '${store.rankLabel} · +${score.rankPoints} 分',
                          style: AppType.micro.copyWith(color: Colors.white54),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: AppSpace.md),
          _hpBar('我', score.myHp, AppColors.gold),
          const SizedBox(height: 6),
          _hpBar('AI', score.aiHp, const Color(0xFF6FA8FF)),
          const SizedBox(height: AppSpace.md),
          Text(
            PaCopy.verdictHeadline(score),
            style: AppType.caption.copyWith(
              color: Colors.white,
              height: 1.6,
            ),
          ),
          if (next != null)
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Text(
                '离 ${next.$1.label} 还差 ${next.$2} 分',
                style: AppType.micro.copyWith(color: Colors.white38),
              ),
            ),
          const SizedBox(height: 2),
        ],
      ),
    );
  }

  Widget _seal(String label, Color tone) {
    return Container(
      width: 72,
      height: 72,
      alignment: Alignment.center,
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        border: Border.all(color: tone, width: 2),
        color: tone.withValues(alpha: 0.12),
      ),
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Text(
            label,
            style: TextStyle(
              color: tone,
              fontSize: 20,
              fontWeight: FontWeight.w700,
              height: 1.1,
              fontFamilyFallback: AppType.sansFallback,
            ),
          ),
          Text(
            'VS AI',
            style: TextStyle(
              color: tone.withValues(alpha: 0.7),
              fontSize: 8.5,
              letterSpacing: 1,
              fontFamilyFallback: AppType.sansFallback,
            ),
          ),
        ],
      ),
    );
  }

  Widget _hpBar(String name, int hp, Color color) {
    return Row(
      children: [
        SizedBox(
          width: 22,
          child: Text(
            name,
            style: AppType.micro.copyWith(color: Colors.white54),
          ),
        ),
        Expanded(
          child: ClipRRect(
            borderRadius: BorderRadius.circular(2),
            child: LinearProgressIndicator(
              value: (hp / 100).clamp(0.0, 1.0),
              minHeight: 5,
              backgroundColor: Colors.white12,
              color: color,
            ),
          ),
        ),
        const SizedBox(width: 6),
        Text(
          '$hp',
          style: AppType.micro.copyWith(
            color: Colors.white70,
            fontFeatures: const [FontFeature.tabularFigures()],
          ),
        ),
      ],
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

class _RoundRow extends StatelessWidget {
  const _RoundRow({required this.result, required this.onTap});

  final PaRoundResult result;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final r = result.r;
    final tone = r > 0.05
        ? AppColors.positive
        : (r < -0.05 ? AppColors.negative : AppColors.textSecondary);
    final mark = result.hit
        ? Icons.check_circle_rounded
        : (result.choice == PaChoice.wait
            ? Icons.remove_circle_outline_rounded
            : Icons.cancel_rounded);
    final damage = result.damageDealt - result.damageTaken;
    return WkRow(
      leading: Icon(mark, size: 20, color: tone),
      title: '${result.index + 1}. ${PaKind.label(result.round.kind)}',
      subtitle: '我 ${result.choice.label} · AI ${result.round.ai.label} · '
          '实际 ${result.round.move.label}'
          '${damage == 0 ? '' : (damage > 0 ? ' · 伤害 +$damage' : ' · 伤害 $damage')}',
      value: PaCopy.r(r),
      onTap: onTap,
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
    final structure = PaStructure.of(level, result.index);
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
                '第 ${result.index + 1} 回合 · ${PaKind.label(round.kind)}',
                style: AppType.title.copyWith(fontSize: 16),
              ),
              const Spacer(),
              WkTag('我 ${result.choice.label}', tone: AppColors.brand),
              const SizedBox(width: AppSpace.xs),
              WkTag('AI ${round.ai.label}'),
            ],
          ),
          const SizedBox(height: AppSpace.sm),
          Row(
            children: [
              Text(
                '前高 ${structure.priorHigh.toStringAsFixed(2)} · '
                '前低 ${structure.priorLow.toStringAsFixed(2)}',
                style: AppType.micro.copyWith(color: AppColors.textSecondary),
              ),
              const Spacer(),
              Text(
                '之后 3 根：${round.move.label} ${PaCopy.r(round.ret)}',
                style: AppType.micro.copyWith(
                  color: AppColors.textSecondary,
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
            ],
          ),
          const SizedBox(height: AppSpace.md),
          SizedBox(
            height: 210,
            child: PaChart(
              bars: level.bars.sublist(
                level.windowStart(result.index),
                (round.pivot + 4).clamp(0, level.bars.length),
              ),
              questionIndex: round.pivot - level.windowStart(result.index),
              revealedFuture: 3,
              structure: structure,
            ),
          ),
          const SizedBox(height: AppSpace.md),
          Text(
            round.note,
            style: AppType.caption.copyWith(
              color: AppColors.textPrimary,
              height: 1.6,
            ),
          ),
          const SizedBox(height: AppSpace.sm),
          Text(
            PaCopy.settle(round, result.choice),
            style: AppType.caption.copyWith(
              color: AppColors.textSecondary,
              height: 1.55,
            ),
          ),
        ],
      ),
    );
  }
}
