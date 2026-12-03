import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../models/price_action.dart';
import '../../services/price_action_engine.dart';
import '../../services/price_action_repository.dart';
import '../../theme/app_theme.dart';
import '../../widgets/wk_kit.dart';
import 'pa_result_screen.dart';
import 'widgets/pa_chart.dart';

/// 一关：逐根推进，只在关键位置停下来出题。
///
/// 三次状态变化都在一个页面上完成，不做页面跳转：
/// 1. 推进：把关键那根推出来（图上出现金圈）；
/// 2. 作答：三个选项，点哪个算哪个，不设确认；
/// 3. 揭晓：往后放出 3 根，给出这一题的解释和 AI 的选择。
class PaSessionScreen extends StatefulWidget {
  const PaSessionScreen({super.key, required this.level});

  final PaLevel level;

  @override
  State<PaSessionScreen> createState() => _PaSessionScreenState();
}

class _PaSessionScreenState extends State<PaSessionScreen> {
  int _index = 0;

  /// 0 = 还没推进；1 = 已出题待作答；2 = 已揭晓。
  int _phase = 0;
  PaChoice? _choice;
  final List<PaRoundResult> _results = [];

  PaLevel get _level => widget.level;
  PaRound get _round => _level.rounds[_index];
  int get _roundCount => _level.roundCount;

  double get _myR => _results.fold<double>(0, (sum, r) => sum + r.r);
  double get _aiR => _results.fold<double>(0, (sum, r) => sum + r.aiR);

  void _advance() {
    HapticFeedback.selectionClick();
    setState(() => _phase = 1);
  }

  void _answer(PaChoice choice) {
    if (_phase != 1) return;
    HapticFeedback.lightImpact();
    setState(() {
      _choice = choice;
      _phase = 2;
      _results.add(
        PaRoundResult(round: _round, choice: choice, index: _index),
      );
    });
  }

  void _next() {
    if (_index + 1 >= _roundCount) {
      _finish();
      return;
    }
    HapticFeedback.selectionClick();
    setState(() {
      _index += 1;
      _phase = 0;
      _choice = null;
    });
  }

  Future<void> _finish() async {
    final score = PaSessionScore(level: _level, results: List.of(_results));
    await PriceActionStore.instance.record(score);
    if (!mounted) return;
    Navigator.of(context).pushReplacement(
      MaterialPageRoute<void>(builder: (_) => PaResultScreen(score: score)),
    );
  }

  Future<void> _exit() async {
    if (_results.isEmpty) {
      Navigator.of(context).pop();
      return;
    }
    final leave = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('退出这一关？'),
        content: const Text('已经答过的题不会记成绩，下次从第 1 题重新开始。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('继续练'),
          ),
          TextButton(
            onPressed: () => Navigator.of(context).pop(true),
            style: TextButton.styleFrom(foregroundColor: AppColors.danger),
            child: const Text('退出'),
          ),
        ],
      ),
    );
    if (leave == true && mounted) Navigator.of(context).pop();
  }

  @override
  Widget build(BuildContext context) {
    final progress = (_index + (_phase == 2 ? 1 : 0)) / _roundCount;
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) _exit();
      },
      child: Scaffold(
        backgroundColor: AppColors.bgSurface,
        body: SafeArea(
          bottom: false,
          child: Column(
            children: [
              _header(),
              LinearProgressIndicator(
                value: progress,
                minHeight: 2,
                backgroundColor: AppColors.bgRaised,
                color: AppColors.amber,
              ),
              _scoreBar(),
              Expanded(child: _chartArea()),
              _panel(),
            ],
          ),
        ),
      ),
    );
  }

  Widget _header() {
    return Padding(
      padding: const EdgeInsets.fromLTRB(
        AppSpace.sm,
        AppSpace.xs,
        AppSpace.lg,
        AppSpace.xs,
      ),
      child: Row(
        children: [
          IconButton(
            onPressed: _exit,
            icon: const Icon(Icons.close_rounded, size: 21),
            color: AppColors.textSecondary,
            tooltip: '退出',
          ),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '第 ${int.tryParse(_level.id.substring(1)) ?? _level.id} 关 · ${_level.title}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: AppType.title.copyWith(fontSize: 16),
                ),
                Text(
                  '真实历史行情 · 标的与日期已隐藏',
                  style: AppType.micro.copyWith(color: AppColors.textTertiary),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _scoreBar() {
    final leading = _myR >= _aiR;
    return Padding(
      padding: const EdgeInsets.fromLTRB(
        AppSpace.lg,
        AppSpace.sm,
        AppSpace.lg,
        AppSpace.sm,
      ),
      child: Row(
        children: [
          Text(
            '第 ${_index + 1}/$_roundCount 题',
            style: AppType.caption.copyWith(color: AppColors.textSecondary),
          ),
          const Spacer(),
          _scoreToken('我', _myR, leading ? AppColors.amber : AppColors.textSecondary),
          const SizedBox(width: AppSpace.md),
          _scoreToken('AI', _aiR, leading ? AppColors.textSecondary : AppColors.positive),
        ],
      ),
    );
  }

  Widget _scoreToken(String name, double r, Color color) {
    return Row(
      children: [
        Text(
          name,
          style: AppType.micro.copyWith(color: AppColors.textTertiary),
        ),
        const SizedBox(width: 3),
        Text(
          PaCopy.r(r),
          style: AppType.caption.copyWith(
            color: color,
            fontWeight: FontWeight.w600,
            fontFeatures: const [FontFeature.tabularFigures()],
          ),
        ),
      ],
    );
  }

  Widget _chartArea() {
    final start = _level.windowStart(_index);
    final pivot = _round.pivot;
    final visibleEnd = switch (_phase) {
      0 => pivot,
      1 => pivot + 1,
      _ => pivot + 1 + 3,
    };
    final bars = _level.bars.sublist(start, visibleEnd);
    return Padding(
      padding: const EdgeInsets.fromLTRB(AppSpace.md, 0, AppSpace.sm, 0),
      child: PaChart(
        bars: bars,
        questionIndex: pivot - start,
        revealedFuture: _phase == 2 ? 3 : 0,
        structure: _phase == 0 ? null : PaStructure.of(_level, _index),
      ),
    );
  }

  /// 底部面板固定高度：三个状态的文案长短不同，但按钮始终贴底，位置不变。
  /// 图上不会因为面板收放而忽高忽低，手指也不用每次找按钮。
  Widget _panel() {
    final caption = switch (_phase) {
      0 => '一次只走一根，收完这根就出题。',
      1 => '红为做多、绿为做空，和 A 股涨跌色一致。',
      _ => '按之后 3 根结算；观望不站队，也不扣分。',
    };
    return Container(
      width: double.infinity,
      height: 248,
      decoration: BoxDecoration(
        color: AppColors.bgSurface,
        border: Border(
          top: BorderSide(color: AppColors.borderDim, width: 0.5),
        ),
      ),
      padding: const EdgeInsets.fromLTRB(
        AppSpace.lg,
        AppSpace.lg,
        AppSpace.lg,
        AppSpace.md,
      ),
      child: Column(
        mainAxisAlignment: MainAxisAlignment.end,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          AnimatedSwitcher(
            duration: const Duration(milliseconds: 160),
            child: switch (_phase) {
              0 => _advanceContent(),
              1 => _questionContent(),
              _ => _settleContent(),
            },
          ),
          const SizedBox(height: AppSpace.md),
          switch (_phase) {
            1 => _choiceRow(),
            _ => _primaryAction(),
          },
          const SizedBox(height: AppSpace.sm),
          Text(
            caption,
            textAlign: TextAlign.center,
            style: AppType.micro.copyWith(color: AppColors.textTertiary),
          ),
        ],
      ),
    );
  }

  Widget _primaryAction() {
    final isLast = _index + 1 >= _roundCount;
    if (_phase == 2) {
      return WkPrimaryButton(
        key: const ValueKey('pa-next-button'),
        label: isLast ? '看结算' : '下一题',
        icon: isLast ? Icons.flag_outlined : Icons.arrow_forward_rounded,
        onPressed: _next,
      );
    }
    return WkPrimaryButton(
      key: const ValueKey('pa-advance-button'),
      label: '推进一根',
      icon: Icons.play_arrow_rounded,
      onPressed: _advance,
    );
  }

  Widget _advanceContent() {
    return Column(
      key: const ValueKey('pa-advance'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            WkTag('已走 ${_round.pivot} 根', tone: AppColors.textSecondary),
            const Spacer(),
            Text(
              '关键位置就在下一根',
              style: AppType.micro.copyWith(color: AppColors.textTertiary),
            ),
          ],
        ),
        const SizedBox(height: AppSpace.md),
        Text(
          '先把这一段看明白，再推进一根。收完这一根就要你表态——'
          '看太快会漏掉位置，看太慢会错过节奏。',
          style: AppType.caption.copyWith(
            color: AppColors.textSecondary,
            height: 1.6,
          ),
        ),
      ],
    );
  }

  Widget _questionContent() {
    return Column(
      key: const ValueKey('pa-question'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            WkTag(PaKind.label(_round.kind), tone: AppColors.amber, filled: true),
            const Spacer(),
            Text(
              '这一根已经收完',
              style: AppType.micro.copyWith(color: AppColors.textTertiary),
            ),
          ],
        ),
        const SizedBox(height: AppSpace.md),
        Text(
          PaCopy.question(_round),
          style: AppType.read.copyWith(fontSize: 16, height: 1.5),
        ),
      ],
    );
  }

  Widget _settleContent() {
    final choice = _choice ?? PaChoice.wait;
    final r = _round.rOf(choice);
    final tone = r > 0.05
        ? AppColors.positive
        : r < -0.05
            ? AppColors.negative
            : AppColors.textSecondary;
    final badge = _round.hitOf(choice)
        ? '押对方向'
        : choice == PaChoice.wait
            ? '你没出手'
            : '押反了';
    return Column(
      key: const ValueKey('pa-settle'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          crossAxisAlignment: CrossAxisAlignment.end,
          children: [
            Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '这一题',
                  style: AppType.micro.copyWith(color: AppColors.textTertiary),
                ),
                Text(
                  PaCopy.r(r),
                  style: AppType.display.copyWith(
                    color: tone,
                    fontSize: 26,
                    fontWeight: FontWeight.w700,
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                ),
              ],
            ),
            const SizedBox(width: AppSpace.md),
            Padding(
              padding: const EdgeInsets.only(bottom: 4),
              child: WkTag(badge, tone: tone, filled: true),
            ),
            const Spacer(),
            Column(
              crossAxisAlignment: CrossAxisAlignment.end,
              children: [
                Text(
                  '我 ${choice.label} · AI ${_round.ai.label}',
                  style: AppType.micro.copyWith(color: AppColors.textSecondary),
                ),
                const SizedBox(height: 2),
                Text(
                  '实际 ${_round.move.label}',
                  style: AppType.micro.copyWith(color: AppColors.textTertiary),
                ),
              ],
            ),
          ],
        ),
        const SizedBox(height: AppSpace.sm),
        Text(
          PaCopy.settle(_round, choice),
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
          style: AppType.caption.copyWith(
            color: AppColors.textPrimary,
            height: 1.5,
          ),
        ),
        const SizedBox(height: AppSpace.xs),
        Text(
          _round.note,
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
          style: AppType.micro.copyWith(
            color: AppColors.textSecondary,
            height: 1.55,
          ),
        ),
      ],
    );
  }

  Widget _choiceRow() {
    return Row(
      children: [
        _choiceButton(PaChoice.up),
        const SizedBox(width: AppSpace.sm),
        _choiceButton(PaChoice.wait),
        const SizedBox(width: AppSpace.sm),
        _choiceButton(PaChoice.down),
      ],
    );
  }

  Widget _choiceButton(PaChoice choice) {
    final color = switch (choice) {
      PaChoice.up => AppColors.positive,
      PaChoice.down => AppColors.negative,
      PaChoice.wait => AppColors.textSecondary,
    };
    return Expanded(
      child: SizedBox(
        height: 54,
        child: OutlinedButton(
          key: ValueKey('pa-choice-${choice.name}'),
          onPressed: () => _answer(choice),
          style: OutlinedButton.styleFrom(
            foregroundColor: color,
            backgroundColor: color.withValues(alpha: 0.04),
            side: BorderSide(color: color.withValues(alpha: 0.55)),
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(AppRadius.md),
            ),
            padding: EdgeInsets.zero,
            textStyle: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
          ),
          child: Text(choice.label),
        ),
      ),
    );
  }

}
