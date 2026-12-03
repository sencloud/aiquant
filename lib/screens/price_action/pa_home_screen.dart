import 'package:flutter/material.dart';

import '../../models/price_action.dart';
import '../../services/price_action_repository.dart';
import '../../theme/app_theme.dart';
import '../../widgets/wk_kit.dart';
import 'pa_session_screen.dart';

/// 盘感练习首页：一关一场，和同规则的 AI 对手同盘竞技。
///
/// 页面沿用「我的」那套微信式秩序（灰底、整宽白面、发丝线），只在最上面
/// 放一张金色主卡承担「开始练」这一个动作；下面全是可扫读的战绩与关卡列表，
/// 不做卡片墙。
class PaHomeScreen extends StatefulWidget {
  const PaHomeScreen({super.key});

  @override
  State<PaHomeScreen> createState() => _PaHomeScreenState();
}

class _PaHomeScreenState extends State<PaHomeScreen> {
  PriceActionStore get _store => PriceActionStore.instance;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _store.load());
  }

  void _start(PaLevel level) {
    Navigator.of(context).push(
      MaterialPageRoute<void>(builder: (_) => PaSessionScreen(level: level)),
    );
  }

  @override
  Widget build(BuildContext context) {
    return ColoredBox(
      key: const ValueKey('pa-home-top-white'),
      color: AppColors.bgSurface,
      child: SafeArea(
        bottom: false,
        child: ColoredBox(
          key: const ValueKey('pa-home-surface'),
          color: AppColors.bgBase,
          child: AnimatedBuilder(
            animation: _store,
            builder: (context, _) {
              final progress = _store.progress;
              return ListView(
                key: const ValueKey('pa-home'),
                physics: const AlwaysScrollableScrollPhysics(),
                padding: const EdgeInsets.only(bottom: AppSpace.xxl),
                children: [
                  _Header(cleared: _store.clearedCount, total: _store.levels.length),
                  Padding(
                    padding: const EdgeInsets.fromLTRB(
                      AppSpace.md,
                      AppSpace.md,
                      AppSpace.md,
                      AppSpace.md,
                    ),
                    child: _entryCard(context, progress),
                  ),
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: AppSpace.md),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        WkGroup(
                          header: '战绩',
                          children: [
                            WkRow(
                              title: '已通关',
                              value: '${_store.clearedCount}/${_store.levels.length}',
                            ),
                            WkRow(
                              title: '最好盘感分',
                              value: progress.topScore == 0 ? '—' : '${progress.topScore}',
                            ),
                            WkRow(
                              title: '与 AI 交手',
                              value: '胜 ${progress.wins} · 负 ${progress.losses}',
                            ),
                            WkRow(
                              title: '当前连胜',
                              value: progress.streak == 0
                                  ? '—'
                                  : '${progress.streak} 场（最好 ${progress.bestStreak}）',
                            ),
                          ],
                        ),
                        WkGroup(
                          header: '玩法',
                          footer: '行情是公开历史日线，标的与日期在打包前就被丢掉；'
                              'AI 对手用同一套价格行为规则，不看未来数据。练习不构成任何投资建议。',
                          children: [
                            WkRow(
                              key: const ValueKey('pa-howto'),
                              icon: Icons.menu_book_outlined,
                              iconColor: AppColors.amber,
                              title: '怎么玩',
                              subtitle: '三选一、按 R 结算、和 AI 比总账',
                              onTap: () => _openHowTo(context),
                            ),
                          ],
                        ),
                        _levelList(context),
                      ],
                    ),
                  ),
                ],
              );
            },
          ),
        ),
      ),
    );
  }

  Widget _entryCard(BuildContext context, PaProgress progress) {
    final loading = _store.loading && _store.levels.isEmpty;
    final error = _store.error;
    if (error != null) {
      return _ErrorCard(message: error, onRetry: _store.load);
    }
    final level = _store.nextLevel;
    if (loading || level == null) {
      return Container(
        height: 220,
        decoration: BoxDecoration(
          color: AppColors.bgSurface,
          borderRadius: BorderRadius.circular(AppRadius.lg),
        ),
        child: const Center(child: CircularProgressIndicator()),
      );
    }
    final index = _store.levels.indexOf(level);
    final best = progress.bestScoreOf(level.id);
    return Container(
      clipBehavior: Clip.antiAlias,
      decoration: BoxDecoration(
        gradient: const LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [Color(0xFFFDFBF6), Color(0xFFF7F1E7)],
        ),
        borderRadius: BorderRadius.circular(18),
        border: Border.all(color: const Color(0xFFE9DFCF)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(
              AppSpace.xl,
              AppSpace.lg,
              AppSpace.xl,
              AppSpace.lg,
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Container(
                      width: 6,
                      height: 6,
                      decoration: BoxDecoration(
                        color: AppColors.amber,
                        shape: BoxShape.circle,
                      ),
                    ),
                    const SizedBox(width: 6),
                    Text(
                      '第 ${index + 1} 关/${_store.levels.length} · ${level.title}',
                      style: AppType.caption.copyWith(
                        color: AppColors.textSecondary,
                      ),
                    ),
                    const Spacer(),
                    if (best != null)
                      WkTag('最高 $best 分', tone: AppColors.amber)
                    else
                      Text(
                        '还没打过',
                        style: AppType.micro.copyWith(
                          color: AppColors.textTertiary,
                        ),
                      ),
                  ],
                ),
                const SizedBox(height: AppSpace.md),
                Text(
                  '和 AI 同盘竞技',
                  style: AppType.display.copyWith(
                    fontSize: 26,
                    height: 1.2,
                    fontWeight: FontWeight.w700,
                  ),
                ),
                const SizedBox(height: AppSpace.xs),
                Text(
                  '${level.roundCount} 个关键位置，一根一根推。'
                  '你选做多、做空还是观望，AI 在同一根上做同样的选择，'
                  '打完比 R 的总账。',
                  style: AppType.caption.copyWith(
                    color: AppColors.textSecondary,
                    fontSize: 14,
                    height: 1.65,
                  ),
                ),
                const SizedBox(height: AppSpace.md),
                Row(
                  children: [
                    _MetaChip(
                      icon: Icons.candlestick_chart_rounded,
                      label: '${level.bars.length} 根真实日线',
                    ),
                    const SizedBox(width: AppSpace.sm),
                    const _MetaChip(
                      icon: Icons.visibility_off_outlined,
                      label: '标的与日期已隐藏',
                    ),
                  ],
                ),
              ],
            ),
          ),
          Container(
            decoration: const BoxDecoration(
              color: Color(0xFFF5EEE1),
              border: Border(
                top: BorderSide(color: Color(0xFFE9DFCF), width: 0.5),
              ),
            ),
            padding: const EdgeInsets.fromLTRB(
              AppSpace.lg,
              AppSpace.lg,
              AppSpace.lg,
              AppSpace.md,
            ),
            child: Column(
              children: [
                WkPrimaryButton(
                  key: const ValueKey('pa-start-level'),
                  label: '开始第 ${index + 1} 关',
                  icon: Icons.play_arrow_rounded,
                  onPressed: () => _start(level),
                ),
                const SizedBox(height: AppSpace.sm),
                Text(
                  '一关约 5 分钟 · 不影响你的交易记录',
                  style: AppType.micro.copyWith(
                    color: AppColors.textTertiary,
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _levelList(BuildContext context) {
    final levels = _store.levels;
    if (levels.isEmpty) return const SizedBox.shrink();
    final progress = _store.progress;
    return WkGroup(
      header: '全部关卡',
      footer: '关卡按行情性格分：趋势段练跟随，区间段练边界，转折段练不进则退。',
      children: [
        for (var i = 0; i < levels.length; i++)
          WkRow(
            key: ValueKey('pa-level-${levels[i].id}'),
            icon: Icons.insights_rounded,
            iconColor: progress.cleared.contains(levels[i].id)
                ? AppColors.negative
                : AppColors.textTertiary,
            title: '第 ${i + 1} 关 · ${levels[i].title}',
            subtitle: '${levels[i].roundCount} 个关键位置 · ${levels[i].bars.length} 根日线',
            value: progress.bestScoreOf(levels[i].id) == null
                ? '未通关'
                : '最高 ${progress.bestScoreOf(levels[i].id)}',
            onTap: () => _start(levels[i]),
          ),
      ],
    );
  }

  void _openHowTo(BuildContext context) {
    showModalBottomSheet<void>(
      context: context,
      backgroundColor: AppColors.bgSurface,
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(12)),
      ),
      builder: (context) => const _HowToSheet(),
    );
  }
}

class _Header extends StatelessWidget {
  const _Header({required this.cleared, required this.total});

  final int cleared;
  final int total;

  @override
  Widget build(BuildContext context) {
    return ColoredBox(
      color: AppColors.bgSurface,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(
          AppSpace.lg,
          AppSpace.lg,
          AppSpace.lg,
          AppSpace.md,
        ),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    '盘感',
                    style: TextStyle(
                      color: AppColors.textPrimary,
                      fontSize: 30,
                      height: 1.15,
                      fontWeight: FontWeight.w700,
                      letterSpacing: -0.8,
                      fontFamilyFallback: AppType.sansFallback,
                    ),
                  ),
                  const SizedBox(height: AppSpace.xs),
                  Text(
                    '价格行为学的动态练习场：图和位置是真的，名字和日子是假的。',
                    style: AppType.caption.copyWith(
                      color: AppColors.textSecondary,
                      height: 1.5,
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(width: AppSpace.md),
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: WkTag('已通 $cleared/$total', tone: AppColors.amber),
            ),
          ],
        ),
      ),
    );
  }
}

class _MetaChip extends StatelessWidget {
  const _MetaChip({required this.icon, required this.label});

  final IconData icon;
  final String label;

  @override
  Widget build(BuildContext context) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(icon, size: 14, color: AppColors.textSecondary),
        const SizedBox(width: 4),
        Text(
          label,
          style: AppType.micro.copyWith(color: AppColors.textSecondary),
        ),
      ],
    );
  }
}

class _ErrorCard extends StatelessWidget {
  const _ErrorCard({required this.message, required this.onRetry});

  final String message;
  final Future<void> Function() onRetry;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.all(AppSpace.lg),
      decoration: BoxDecoration(
        color: AppColors.bgSurface,
        borderRadius: BorderRadius.circular(AppRadius.lg),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Icon(Icons.error_outline_rounded,
                  size: 19, color: AppColors.danger),
              const SizedBox(width: AppSpace.sm),
              Expanded(
                child: Text(
                  message,
                  style: AppType.body.copyWith(fontSize: 15),
                ),
              ),
            ],
          ),
          const SizedBox(height: AppSpace.md),
          WkPrimaryButton(label: '重新读一次', onPressed: () => onRetry()),
        ],
      ),
    );
  }
}

class _HowToSheet extends StatelessWidget {
  const _HowToSheet();

  static const _steps = <(String, String)>[
    ('一关一段真实行情', '280 根日线，标的和日期在打包前就被删掉了，你只能看价格和成交量。'),
    ('逐根推进，只在关键位置停下', '突破、回踩、区间上下沿、长影线衰竭——行情走到这些位置，才轮到你做判断。'),
    ('三个选择，按 R 结算', '做多、做空、观望。之后 3 根的实际涨跌换算成 ATR 倍数（R），做多拿正、做空拿反，观望是 0。'),
    ('和 AI 比总账', '每一根上 AI 也做同样的选择，15 题后比 R 的合计。赢过 AI 才算赢。'),
    ('盘感分 50 分是打平市场', '50 分以下说明这段时间的手感是在给市场交学费；80 分以上说明节奏跟上了。'),
  ];

  @override
  Widget build(BuildContext context) {
    return SafeArea(
      top: false,
      child: Padding(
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
            Text('怎么玩', style: AppType.title.copyWith(fontSize: 18)),
            const SizedBox(height: AppSpace.md),
            for (var i = 0; i < _steps.length; i++) ...[
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Container(
                    width: 22,
                    height: 22,
                    alignment: Alignment.center,
                    decoration: BoxDecoration(
                      color: AppColors.accentSoft,
                      borderRadius: BorderRadius.circular(6),
                    ),
                    child: Text(
                      '${i + 1}',
                      style: AppType.micro.copyWith(
                        color: AppColors.amber,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                  const SizedBox(width: AppSpace.sm),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          _steps[i].$1,
                          style: AppType.body.copyWith(
                            fontSize: 14.5,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          _steps[i].$2,
                          style: AppType.caption.copyWith(
                            color: AppColors.textSecondary,
                            height: 1.6,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
              if (i != _steps.length - 1) const SizedBox(height: AppSpace.md),
            ],
            const SizedBox(height: AppSpace.lg),
            Text(
              '这是练手感的游戏，不是行情建议；AI 对手也只有价格行为规则，没有内幕，也不看未来。',
              style: AppType.micro.copyWith(
                color: AppColors.textTertiary,
                height: 1.6,
              ),
            ),
          ],
        ),
      ),
    );
  }
}
