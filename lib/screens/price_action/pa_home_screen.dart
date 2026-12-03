import 'package:flutter/material.dart';

import '../../models/price_action.dart';
import '../../services/price_action_repository.dart';
import '../../theme/app_theme.dart';
import '../../widgets/wk_kit.dart';
import 'pa_session_screen.dart';

/// 盘感大厅：段位、连胜、今天的对手、全部关卡。
///
/// 视觉是「深海军蓝的竞技卡 + 灰底白面的战绩与关卡」：卡片承担开战这一个动作，
/// 列表仍然按微信式整宽白面排，不堆卡片墙。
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
                  _header(progress),
                  Padding(
                    padding: const EdgeInsets.fromLTRB(
                      AppSpace.md,
                      AppSpace.md,
                      AppSpace.md,
                      AppSpace.md,
                    ),
                    child: _arenaCard(progress),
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
                              value: '胜 ${progress.wins} · 负 ${progress.losses}'
                                  '${progress.plays == 0 ? '' : ' · 胜率 ${progress.winRate}%'}',
                            ),
                            WkRow(
                              title: '最长连胜',
                              value: progress.bestStreak == 0 ? '—' : '${progress.bestStreak} 场',
                            ),
                          ],
                        ),
                        WkGroup(
                          header: '玩法',
                          footer: '行情是公开历史数据，标的、代码与日期在打包前就被丢掉；'
                              'AI 对手用同一套价格行为规则，只看得到同一根。练习不构成任何投资建议。',
                          children: [
                            WkRow(
                              key: const ValueKey('pa-howto'),
                              icon: Icons.menu_book_outlined,
                              iconColor: AppColors.brand,
                              title: '怎么打',
                              subtitle: '回合、血量、R 结算、周期与指标',
                              onTap: () => _openHowTo(context),
                            ),
                          ],
                        ),
                        _levelList(progress),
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

  Widget _header(PaProgress progress) {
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
                    '价格行为学对战：看得见的盘面，看不见的标的。',
                    style: AppType.caption.copyWith(
                      color: AppColors.textSecondary,
                      height: 1.5,
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(width: AppSpace.md),
            _RankChip(label: _store.rankLabel, points: progress.rankPoints),
          ],
        ),
      ),
    );
  }

  Widget _arenaCard(PaProgress progress) {
    final loading = _store.loading && _store.levels.isEmpty;
    final error = _store.error;
    if (error != null) {
      return _ErrorCard(message: error, onRetry: _store.load);
    }
    final level = _store.nextLevel;
    if (loading || level == null) {
      return Container(
        height: 260,
        decoration: BoxDecoration(
          color: AppColors.bgSurface,
          borderRadius: BorderRadius.circular(AppRadius.lg),
        ),
        child: const Center(child: CircularProgressIndicator()),
      );
    }
    final index = _store.levels.indexOf(level);
    final rank = _store.rank;
    final next = _store.nextRank;
    final ratio = next == null
        ? 1.0
        : ((progress.rankPoints - rank.floor) / (next.$1.floor - rank.floor))
            .clamp(0.0, 1.0);
    final opponent = _Opponent.forLevel(index);
    return Container(
      clipBehavior: Clip.antiAlias,
      decoration: BoxDecoration(
        gradient: const LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [Color(0xFF12244F), Color(0xFF0A1938)],
        ),
        borderRadius: BorderRadius.circular(18),
        border: Border.all(color: AppColors.gold.withValues(alpha: 0.28)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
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
                  children: [
                    Container(
                      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                      decoration: BoxDecoration(
                        color: AppColors.gold.withValues(alpha: 0.16),
                        borderRadius: BorderRadius.circular(AppRadius.sm),
                        border: Border.all(
                          color: AppColors.gold.withValues(alpha: 0.5),
                        ),
                      ),
                      child: Text(
                        _store.rankLabel,
                        style: AppType.micro.copyWith(
                          color: AppColors.gold,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ),
                    const SizedBox(width: AppSpace.sm),
                    Text(
                      next == null ? '已到顶段' : '距 ${next.$1.label} 还差 ${next.$2} 分',
                      style: AppType.micro.copyWith(color: Colors.white54),
                    ),
                    const Spacer(),
                    Text(
                      '连胜 ${progress.streak}',
                      style: AppType.micro.copyWith(
                        color: progress.streak > 0 ? AppColors.gold : Colors.white38,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 6),
                ClipRRect(
                  borderRadius: BorderRadius.circular(2),
                  child: LinearProgressIndicator(
                    value: ratio,
                    minHeight: 4,
                    backgroundColor: Colors.white24,
                    color: AppColors.gold,
                  ),
                ),
                const SizedBox(height: AppSpace.lg),
                Row(
                  children: [
                    Container(
                      width: 40,
                      height: 40,
                      alignment: Alignment.center,
                      decoration: BoxDecoration(
                        color: Colors.white.withValues(alpha: 0.08),
                        borderRadius: BorderRadius.circular(10),
                        border: Border.all(color: Colors.white24),
                      ),
                      child: Icon(
                        Icons.smart_toy_outlined,
                        size: 20,
                        color: AppColors.gold,
                      ),
                    ),
                    const SizedBox(width: AppSpace.sm),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            opponent.name,
                            style: AppType.title.copyWith(
                              color: Colors.white,
                              fontSize: 17,
                            ),
                          ),
                          const SizedBox(height: 2),
                          Row(
                            children: [
                              _stars(opponent.difficulty),
                              const SizedBox(width: 6),
                              Text(
                                '历史胜率 ${opponent.winRate}% · ${opponent.style}',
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
                Text(
                  '第 ${index + 1} 关 · ${level.title} · ${level.roundCount} 回合',
                  style: AppType.caption.copyWith(color: Colors.white70),
                ),
                const SizedBox(height: 2),
                Text(
                  '${level.meta.industry} · ${level.meta.board} · '
                  '${level.meta.mask}（标的与日期已隐藏）',
                  style: AppType.micro.copyWith(color: Colors.white38),
                ),
              ],
            ),
          ),
          Container(
            decoration: BoxDecoration(
              color: Colors.black.withValues(alpha: 0.22),
              border: Border(
                top: BorderSide(color: Colors.white.withValues(alpha: 0.08)),
              ),
            ),
            padding: const EdgeInsets.fromLTRB(
              AppSpace.lg,
              AppSpace.md,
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
                const SizedBox(height: 6),
                Text(
                  '15 回合 · 每回合 20 秒 · 不影响你的交易记录',
                  style: AppType.micro.copyWith(color: Colors.white38),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _stars(int count) => Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          for (var i = 0; i < 5; i++)
            Icon(
              i < count ? Icons.star_rounded : Icons.star_border_rounded,
              size: 13,
              color: i < count ? AppColors.gold : Colors.white24,
            ),
        ],
      );

  Widget _levelList(PaProgress progress) {
    final levels = _store.levels;
    if (levels.isEmpty) return const SizedBox.shrink();
    return WkGroup(
      header: '全部关卡',
      footer: '三星 = 盘感分 88 以上。关卡按行情性格分：趋势段练跟随，区间段练边界，转折段练不进则退。',
      children: [
        for (var i = 0; i < levels.length; i++)
          WkRow(
            key: ValueKey('pa-level-${levels[i].id}'),
            leading: _LevelBadge(
              index: i + 1,
              stars: progress.starsOf(levels[i].id),
            ),
            title: '第 ${i + 1} 关 · ${levels[i].title}',
            subtitle: '${levels[i].meta.industry} · ${levels[i].meta.board} · '
                '${levels[i].roundCount} 回合',
            value: progress.bestScoreOf(levels[i].id) == null
                ? '未通关'
                : '${progress.bestScoreOf(levels[i].id)} 分',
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

class _RankChip extends StatelessWidget {
  const _RankChip({required this.label, required this.points});

  final String label;
  final int points;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
      decoration: BoxDecoration(
        color: AppColors.goldSoft,
        borderRadius: BorderRadius.circular(AppRadius.sm),
        border: Border.all(color: AppColors.gold.withValues(alpha: 0.55)),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            label,
            style: AppType.micro.copyWith(
              color: const Color(0xFF8A6520),
              fontWeight: FontWeight.w700,
            ),
          ),
          Text(
            '$points 分',
            style: AppType.micro.copyWith(
              color: const Color(0xFF8A6520).withValues(alpha: 0.75),
              fontSize: 9.5,
              fontFeatures: const [FontFeature.tabularFigures()],
            ),
          ),
        ],
      ),
    );
  }
}

class _LevelBadge extends StatelessWidget {
  const _LevelBadge({required this.index, required this.stars});

  final int index;
  final int stars;

  @override
  Widget build(BuildContext context) {
    final cleared = stars > 0;
    return Container(
      width: 34,
      height: 34,
      alignment: Alignment.center,
      decoration: BoxDecoration(
        color: cleared ? AppColors.brandNavy : AppColors.bgRaised,
        borderRadius: BorderRadius.circular(AppRadius.sm),
      ),
      child: Text(
        '$index',
        style: AppType.caption.copyWith(
          color: cleared ? AppColors.gold : AppColors.textTertiary,
          fontWeight: FontWeight.w700,
          fontFeatures: const [FontFeature.tabularFigures()],
        ),
      ),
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
                child: Text(message, style: AppType.body.copyWith(fontSize: 15)),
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

/// 关卡对应的对手：名字与风格按关卡轮换，难度随关卡递增。
class _Opponent {
  const _Opponent({
    required this.name,
    required this.style,
    required this.difficulty,
    required this.winRate,
  });

  final String name;
  final String style;
  final int difficulty;
  final int winRate;

  static const _names = [
    ('规则之影', '只看收盘价'),
    ('区间猎手', '专等边界'),
    ('趋势跟随者', '不猜顶底'),
    ('影线读者', '读上下影'),
    ('量能观察员', '看量不看价'),
  ];

  static _Opponent forLevel(int index) {
    final entry = _names[index % _names.length];
    return _Opponent(
      name: entry.$1,
      style: entry.$2,
      difficulty: (1 + index ~/ 4).clamp(1, 5),
      winRate: 46 + (index % 5) * 4,
    );
  }
}

class _HowToSheet extends StatelessWidget {
  const _HowToSheet();

  static const _steps = <(String, String)>[
    ('一关一段真实行情', '280 根日线 + 同期的 60 分钟线，标的名称、代码和日期在打包前就被删掉。'),
    ('盘面像终端', '板块、行业、市值区间、PE 区间都在；周期可切 60 分 / 日 / 周 / 月，'
        '指标可切 MA / BOLL / 量 / MACD / KDJ / RSI。'),
    ('只在关键位置停下', '突破、回踩、区间上下沿、长影线衰竭——走到这些位置才轮到你表态。'),
    ('15 回合，三选一', '做多 / 观望 / 做空。之后 3 根的涨跌按 ATR 折成 R，做多拿正、做空拿反、观望 0。'),
    ('按 R 互相扣血', '每回合谁多赚谁就把差额打到对方血条上，血条空了直接结束；15 回合打完比剩余血与总 R。'),
    ('每回合 20 秒', '超时按观望算，不扣血但也不得分。'),
    ('段位靠累计积分', '赢一场加 30 分左右，输一场不加；青铜 → 白银 → 黄金 → 铂金 → 钻石 → 王者。'),
    ('当期宏观与新闻', '盘面底部给到出题那根之前的宏观（CPI / PMI / M2 / Shibor / 美债）与市场新闻，'
        '日期压成 D-n，只留宏观与市场层面。'),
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
            Text('怎么打', style: AppType.title.copyWith(fontSize: 18)),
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
                      color: AppColors.brandNavy,
                      borderRadius: BorderRadius.circular(6),
                    ),
                    child: Text(
                      '${i + 1}',
                      style: AppType.micro.copyWith(
                        color: AppColors.gold,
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
                            height: 1.55,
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
              '这是练手感的游戏，不是行情建议；对手只有价格行为规则，没有内幕，也不看未来。',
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
