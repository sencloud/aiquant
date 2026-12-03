import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../models/price_action.dart';
import '../../services/price_action_engine.dart';
import '../../services/price_action_repository.dart';
import '../../theme/app_theme.dart';
import '../../widgets/wk_kit.dart';
import 'pa_result_screen.dart';
import 'widgets/pa_terminal.dart';

/// 一关对战：15 个回合，每回合推进一根、三选一、按 R 互相扣血。
///
/// 盘面是终端：标的画像、周期切换、技术指标、量能、当期宏观与新闻都在上面；
/// 判定永远落在日线的关键那根上，切周期只是换个看法。
class PaSessionScreen extends StatefulWidget {
  const PaSessionScreen({super.key, required this.level});

  final PaLevel level;

  @override
  State<PaSessionScreen> createState() => _PaSessionScreenState();
}

class _PaSessionScreenState extends State<PaSessionScreen> {
  static const _maxHp = 100;
  static const _turnSeconds = 20;

  int _index = 0;
  int _phase = 0; // 0 推进前 / 1 出题 / 2 已揭晓
  PaChoice? _choice;
  bool _timedOut = false;
  final List<PaRoundResult> _results = [];
  int _myHp = _maxHp;
  int _aiHp = _maxHp;
  int _streak = 0;
  int _bestStreak = 0;
  int _secondsLeft = _turnSeconds;
  Timer? _ticker;
  PaPeriod _period = PaPeriod.day;
  PaIndicator _indicator = PaIndicator.ma;

  PaLevel get _level => widget.level;
  PaRound get _round => _level.rounds[_index];
  int get _roundCount => _level.roundCount;

  double get _myR => _results.fold<double>(0, (s, r) => s + r.r);
  double get _aiR => _results.fold<double>(0, (s, r) => s + r.aiR);

  int get _revealedDays => switch (_phase) {
        0 => _round.pivot,
        1 => _round.pivot + 1,
        _ => _round.pivot + 1 + 3,
      };

  @override
  void dispose() {
    _ticker?.cancel();
    super.dispose();
  }

  void _startTimer() {
    _ticker?.cancel();
    _secondsLeft = _turnSeconds;
    _ticker = Timer.periodic(const Duration(seconds: 1), (timer) {
      if (!mounted) return;
      if (_secondsLeft <= 1) {
        timer.cancel();
        _answer(PaChoice.wait, timedOut: true);
        return;
      }
      setState(() => _secondsLeft -= 1);
    });
  }

  void _advance() {
    HapticFeedback.selectionClick();
    setState(() => _phase = 1);
    _startTimer();
  }

  void _answer(PaChoice choice, {bool timedOut = false}) {
    if (_phase != 1) return;
    _ticker?.cancel();
    if (!timedOut) HapticFeedback.lightImpact();
    final myR = _round.rOf(choice);
    final aiR = _round.rOf(_round.ai);
    // 这一回合谁多赚（少亏），谁就把差额打到对方血条上。
    final gap = myR - aiR;
    final damage = (gap.abs() * 3).round().clamp(0, 20);
    setState(() {
      _choice = choice;
      _timedOut = timedOut;
      _phase = 2;
      if (gap > 0.05) {
        _aiHp = (_aiHp - damage).clamp(0, _maxHp);
      } else if (gap < -0.05) {
        _myHp = (_myHp - damage).clamp(0, _maxHp);
      }
      if (myR > 0.05) {
        _streak += 1;
        _bestStreak = _bestStreak > _streak ? _bestStreak : _streak;
      } else {
        _streak = 0;
      }
      _results.add(
        PaRoundResult(round: _round, choice: choice, index: _index, timedOut: timedOut),
      );
    });
  }

  void _next() {
    final knockedOut = _myHp <= 0 || _aiHp <= 0;
    if (_index + 1 >= _roundCount || knockedOut) {
      _finish();
      return;
    }
    HapticFeedback.selectionClick();
    setState(() {
      _index += 1;
      _phase = 0;
      _choice = null;
      _timedOut = false;
      _secondsLeft = _turnSeconds;
    });
  }

  Future<void> _finish() async {
    _ticker?.cancel();
    final score = PaSessionScore(
      level: _level,
      results: List.of(_results),
      myHp: _myHp,
      aiHp: _aiHp,
    );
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
        title: const Text('退出这场对战？'),
        content: const Text('已经打完的回合不记战绩，下次从第 1 回合重新开始。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('继续打'),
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
              _battleBar(),
              Expanded(
                child: PaTerminal(
                  level: _level,
                  roundIndex: _index,
                  revealedDays: _revealedDays,
                  period: _period,
                  onPeriod: (p) => setState(() => _period = p),
                  indicator: _indicator,
                  onIndicator: (i) => setState(() => _indicator = i),
                  structure: _phase == 0 ? null : PaStructure.of(_level, _index),
                  showMarker: _phase > 0,
                  revealedFuture: _phase == 2 ? 3 : 0,
                ),
              ),
              _panel(),
            ],
          ),
        ),
      ),
    );
  }

  Widget _battleBar() {
    return Container(
      padding: const EdgeInsets.fromLTRB(AppSpace.sm, AppSpace.xs, AppSpace.md, AppSpace.xs),
      decoration: BoxDecoration(
        color: AppColors.brandNavy,
        border: Border(bottom: BorderSide(color: AppColors.gold.withValues(alpha: 0.25))),
      ),
      child: Row(
        children: [
          IconButton(
            onPressed: _exit,
            icon: const Icon(Icons.close_rounded, size: 19),
            color: Colors.white70,
            tooltip: '退出',
          ),
          Expanded(
            child: Column(
              children: [
                Row(
                  children: [
                    _hp('我', _myHp, AppColors.gold),
                    const SizedBox(width: AppSpace.md),
                    _hp('AI', _aiHp, const Color(0xFF6FA8FF), alignEnd: true),
                  ],
                ),
                const SizedBox(height: 4),
                Row(
                  children: [
                    Text(
                      'ROUND ${_index + 1}/$_roundCount',
                      style: const TextStyle(
                        color: Colors.white,
                        fontSize: 10.5,
                        letterSpacing: 0.8,
                        fontWeight: FontWeight.w700,
                        fontFamilyFallback: AppType.sansFallback,
                      ),
                    ),
                    const SizedBox(width: AppSpace.sm),
                    if (_streak >= 2)
                      Text(
                        '连击 ×$_streak',
                        style: TextStyle(
                          color: AppColors.gold,
                          fontSize: 10.5,
                          fontWeight: FontWeight.w700,
                          fontFamilyFallback: AppType.sansFallback,
                        ),
                      ),
                    const SizedBox(width: AppSpace.sm),
                    Flexible(
                      child: Text(
                      _phase == 1 ? '⏱ $_secondsLeft s' : 'R ${PaCopy.r(_myR)} : ${PaCopy.r(_aiR)}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        color: _phase == 1 && _secondsLeft <= 5
                            ? AppColors.positive
                            : Colors.white70,
                        fontSize: 10.5,
                        fontFeatures: const [FontFeature.tabularFigures()],
                        fontFamilyFallback: AppType.sansFallback,
                      ),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _hp(String name, int hp, Color color, {bool alignEnd = false}) {
    final ratio = (hp / _maxHp).clamp(0.0, 1.0);
    return Expanded(
      child: Column(
        crossAxisAlignment: alignEnd ? CrossAxisAlignment.end : CrossAxisAlignment.start,
        children: [
          Row(
            mainAxisAlignment:
                alignEnd ? MainAxisAlignment.end : MainAxisAlignment.start,
            children: [
              Text(
                name,
                style: const TextStyle(
                  color: Colors.white70,
                  fontSize: 10,
                  fontFamilyFallback: AppType.sansFallback,
                ),
              ),
              const SizedBox(width: 4),
              Text(
                '$hp',
                style: const TextStyle(
                  color: Colors.white,
                  fontSize: 11,
                  fontWeight: FontWeight.w700,
                  fontFeatures: [FontFeature.tabularFigures()],
                  fontFamilyFallback: AppType.sansFallback,
                ),
              ),
            ],
          ),
          const SizedBox(height: 2),
          ClipRRect(
            borderRadius: BorderRadius.circular(2),
            child: LinearProgressIndicator(
              value: ratio,
              minHeight: 4,
              backgroundColor: Colors.white24,
              color: color,
            ),
          ),
        ],
      ),
    );
  }

  Widget _panel() {
    final caption = switch (_phase) {
      0 => '一次只走一根，收完这根就出题。',
      1 => '20 秒内表态，超时按观望算。',
      _ => 'R 差多少就扣多少血：赢的那一方把差额打到对方身上。',
    };
    return Container(
      // 固定最小高度而不是死高度：真机字体下就停在 204，换字体/放大字号时
      // 面板自己长高，不会把按钮挤出屏幕。
      constraints: const BoxConstraints(minHeight: 204),
      decoration: BoxDecoration(
        color: AppColors.bgSurface,
        border: Border(top: BorderSide(color: AppColors.borderDim, width: 0.5)),
      ),
      padding: const EdgeInsets.fromLTRB(
        AppSpace.lg,
        AppSpace.md,
        AppSpace.lg,
        AppSpace.md,
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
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
          const SizedBox(height: AppSpace.sm),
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
    final last = _index + 1 >= _roundCount || _myHp <= 0 || _aiHp <= 0;
    if (_phase == 2) {
      return WkPrimaryButton(
        key: const ValueKey('pa-next-button'),
        label: last ? ( _aiHp <= 0 || _myHp <= 0 ? '看战报' : '看战报') : '下一回合',
        icon: last ? Icons.flag_outlined : Icons.arrow_forward_rounded,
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
            WkTag(PaKind.label(_round.kind), tone: AppColors.brand, filled: true),
            const Spacer(),
            Text(
              '第 ${_round.pivot} 根之后',
              style: AppType.micro.copyWith(color: AppColors.textTertiary),
            ),
          ],
        ),
        const SizedBox(height: AppSpace.sm),
        Text(
          '前高、前低已经画在图上。${_level.meta.industry} · ${_level.meta.board}，'
          '当期宏观和新闻在盘面底部。',
          style: AppType.caption.copyWith(
            color: AppColors.textSecondary,
            height: 1.55,
          ),
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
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
            WkTag(PaKind.label(_round.kind), tone: AppColors.brand, filled: true),
            const Spacer(),
            Text(
              '标的不公开 · 只凭盘面',
              style: AppType.micro.copyWith(color: AppColors.textTertiary),
            ),
          ],
        ),
        const SizedBox(height: AppSpace.sm),
        Text(
          PaCopy.question(_round),
          style: AppType.read.copyWith(fontSize: 15.5, height: 1.45),
        ),
      ],
    );
  }

  Widget _settleContent() {
    final choice = _choice ?? PaChoice.wait;
    final r = _round.rOf(choice);
    final aiR = _round.rOf(_round.ai);
    final gap = r - aiR;
    final damage = (gap.abs() * 3).round().clamp(0, 20);
    final won = gap > 0.05;
    final tone = r > 0.05
        ? AppColors.positive
        : (r < -0.05 ? AppColors.negative : AppColors.textSecondary);
    final badge = _timedOut
        ? '超时·观望'
        : (_round.hitOf(choice)
            ? '押对方向'
            : (choice == PaChoice.wait ? '你没出手' : '押反了'));
    return Column(
      key: const ValueKey('pa-settle'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          crossAxisAlignment: CrossAxisAlignment.end,
          children: [
            Flexible(
              child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '本回合',
                  style: AppType.micro.copyWith(color: AppColors.textTertiary),
                ),
                Text(
                  PaCopy.r(r),
                  style: AppType.display.copyWith(
                    color: tone,
                    fontSize: 24,
                    fontWeight: FontWeight.w700,
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                ),
              ],
              ),
            ),
            const SizedBox(width: AppSpace.sm),
            Padding(
              padding: const EdgeInsets.only(bottom: 3),
              child: WkTag(badge, tone: tone, filled: true),
            ),
            const SizedBox(width: AppSpace.sm),
            Flexible(
              child: Column(
              crossAxisAlignment: CrossAxisAlignment.end,
              children: [
                Text(
                  'AI ${PaCopy.r(aiR)}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: AppType.micro.copyWith(color: AppColors.textSecondary),
                ),
                const SizedBox(height: 2),
                Text(
                  damage == 0
                      ? '平分秋色'
                      : (won ? '对 AI 造成 $damage 伤害' : 'AI 对你造成 $damage 伤害'),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: AppType.micro.copyWith(
                    color: damage == 0
                        ? AppColors.textTertiary
                        : (won ? AppColors.gold : AppColors.positive),
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ],
              ),
            ),
          ],
        ),
        const SizedBox(height: 4),
        Text(
          '我 ${choice.label} · AI ${_round.ai.label} · 实际 ${_round.move.label}',
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: AppType.micro.copyWith(color: AppColors.textSecondary),
        ),
        const SizedBox(height: 2),
        Text(
          _round.note,
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
          style: AppType.micro.copyWith(
            color: AppColors.textTertiary,
            height: 1.45,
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
        height: 50,
        child: OutlinedButton(
          key: ValueKey('pa-choice-${choice.name}'),
          onPressed: () => _answer(choice),
          style: OutlinedButton.styleFrom(
            foregroundColor: color,
            backgroundColor: color.withValues(alpha: 0.05),
            side: BorderSide(color: color.withValues(alpha: 0.5)),
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(AppRadius.md),
            ),
            padding: EdgeInsets.zero,
            textStyle: const TextStyle(fontSize: 15.5, fontWeight: FontWeight.w600),
          ),
          child: Text(choice.label),
        ),
      ),
    );
  }
}
