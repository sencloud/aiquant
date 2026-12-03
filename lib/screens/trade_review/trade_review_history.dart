import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../core/api/auth_models.dart';
import '../../core/auth/require_login.dart';
import '../../models/trade_review.dart';
import '../../services/trade_review_repository.dart';
import '../../services/trade_screenshot_parser.dart';
import '../../state/auth_state.dart';
import '../../theme/app_theme.dart';
import '../../widgets/wk_kit.dart';
import 'trade_import_screen.dart';
import 'trade_report_screen.dart';
import 'trade_review_widgets.dart';

/// 交易记录：一份份复盘档案，加上「新增」这个唯一入口。
///
/// 原来在首页的上传入口全部收进这里：右上角「新增」和空态里的主按钮都直接
/// 进导入流程（选截图 → 核对成交 → 生成报告），生成完回到列表，新的复盘
/// 就在最上面。原图仍然只在本次识别里用，不落盘。
class TradeReviewHistoryScreen extends StatelessWidget {
  const TradeReviewHistoryScreen({
    super.key,
    this.screenshotPicker,
    this.screenshotParser,
  });

  final TradeScreenshotPicker? screenshotPicker;
  final TradeScreenshotParser? screenshotParser;

  Future<void> _add(BuildContext context) async {
    if (!await requireLogin(context) || !context.mounted) return;
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => TradeImportScreen(
          screenshotPicker: screenshotPicker ?? TradeScreenshotPicker(),
          screenshotParser: screenshotParser ?? TradeScreenshotParser(),
        ),
      ),
    );
  }

  void _open(BuildContext context, TradeReviewReport report) {
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => TradeReportScreen(report: report),
      ),
    );
  }

  Future<void> _delete(BuildContext context, TradeReviewReport report) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('删除这份复盘？'),
        content: const Text(
          '会从本机和你的喜爱账号中删除这份分析结果，不会影响券商里的原始成交记录。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () => Navigator.of(context).pop(true),
            style: TextButton.styleFrom(foregroundColor: AppColors.danger),
            child: const Text('删除'),
          ),
        ],
      ),
    );
    if (confirmed != true) return;
    try {
      await TradeReviewStore.instance.delete(report.id);
      if (!context.mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('已从本机和账号云同步中删除这份复盘。')),
      );
    } on ApiException catch (error) {
      if (!context.mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(error.message)),
      );
    }
  }

  Future<void> _refresh(BuildContext context) async {
    if (!context.read<AuthState>().isAuthenticated) return;
    await TradeReviewStore.instance.refresh();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: AppColors.bgBase,
      appBar: AppBar(
        title: const Text('交易记录'),
        actions: [
          TextButton(
            key: const ValueKey('trade-history-add'),
            onPressed: () => _add(context),
            style: TextButton.styleFrom(
              foregroundColor: AppColors.amber,
              textStyle: const TextStyle(
                fontSize: 15,
                fontWeight: FontWeight.w600,
              ),
            ),
            child: const Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(Icons.add_rounded, size: 18),
                SizedBox(width: 2),
                Text('新增'),
              ],
            ),
          ),
          const SizedBox(width: AppSpace.sm),
        ],
      ),
      body: AnimatedBuilder(
        animation: TradeReviewStore.instance,
        builder: (context, _) {
          final reports = TradeReviewStore.instance.reports;
          if (reports.isEmpty) {
            return WkEmpty(
              icon: Icons.receipt_long_outlined,
              title: '还没有保存过交易复盘',
              hint: '点「新增」上传一张或多张成交记录截图，'
                  '核对成交后就能拿到交易逻辑、问题和下一步。',
              action: SizedBox(
                width: 220,
                child: WkPrimaryButton(
                  key: const ValueKey('trade-history-add-empty'),
                  label: '新增一份复盘',
                  icon: Icons.add_photo_alternate_outlined,
                  onPressed: () => _add(context),
                ),
              ),
            );
          }
          return RefreshIndicator(
            color: AppColors.amber,
            backgroundColor: AppColors.bgSurface,
            onRefresh: () => _refresh(context),
            child: ListView(
              physics: const AlwaysScrollableScrollPhysics(),
              padding: const EdgeInsets.only(top: AppSpace.md),
              children: [
                WkGroup(
                  children: [
                    for (final report in reports)
                      _HistoryRow(
                        report: report,
                        onTap: () => _open(context, report),
                        onDelete: () => _delete(context, report),
                      ),
                  ],
                ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(
                    AppSpace.lg,
                    AppSpace.xs,
                    AppSpace.lg,
                    AppSpace.xl,
                  ),
                  child: Text(
                    '复盘按登录账号同步，手机和电脑查看同一份结果；'
                    '最多保留 20 份，不保存上传的原图。',
                    textAlign: TextAlign.center,
                    style: AppType.micro.copyWith(
                      color: AppColors.textTertiary,
                      height: 1.6,
                    ),
                  ),
                ),
              ],
            ),
          );
        },
      ),
    );
  }
}

class _HistoryRow extends StatelessWidget {
  const _HistoryRow({
    required this.report,
    required this.onTap,
    required this.onDelete,
  });

  final TradeReviewReport report;
  final VoidCallback onTap;
  final VoidCallback onDelete;

  @override
  Widget build(BuildContext context) {
    final pnl = report.metrics.realizedPnl;
    return Material(
      color: Colors.transparent,
      child: InkWell(
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(
            AppSpace.lg,
            AppSpace.md,
            AppSpace.xs,
            AppSpace.md,
          ),
          child: Row(
            children: [
              Container(
                width: 40,
                height: 40,
                decoration: BoxDecoration(
                  color: AppColors.accentSoft,
                  borderRadius: BorderRadius.circular(AppRadius.md),
                ),
                child: Icon(
                  Icons.auto_graph_rounded,
                  color: AppColors.amber,
                  size: 21,
                ),
              ),
              const SizedBox(width: AppSpace.md),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      report.title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: AppType.body.copyWith(
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                    const SizedBox(height: AppSpace.xs),
                    Row(
                      children: [
                        Expanded(
                          child: Text(
                            '${report.brokerHint.isEmpty ? '成交记录' : report.brokerHint}'
                            ' · ${formatTradeDate(report.createdAt)}',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: AppType.micro.copyWith(
                              color: AppColors.textSecondary,
                            ),
                          ),
                        ),
                        const SizedBox(width: AppSpace.sm),
                        Text(
                          formatTradeMoney(pnl, currency: report.currency),
                          style: AppType.caption.copyWith(
                            color: tradeResultColor(pnl),
                            fontWeight: FontWeight.w600,
                            fontFeatures: const [FontFeature.tabularFigures()],
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
              IconButton(
                key: ValueKey('delete-review-${report.id}'),
                tooltip: '删除复盘',
                onPressed: onDelete,
                color: AppColors.textTertiary,
                constraints: const BoxConstraints.tightFor(
                  width: 40,
                  height: 40,
                ),
                icon: const Icon(Icons.delete_outline_rounded, size: 19),
              ),
              Icon(
                Icons.chevron_right_rounded,
                size: 20,
                color: AppColors.textTertiary,
              ),
            ],
          ),
        ),
      ),
    );
  }
}
