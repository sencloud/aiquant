import 'package:flutter/material.dart';
import 'package:flutter_markdown/flutter_markdown.dart';

import '../../../models/xi.dart';
import '../../../theme/app_theme.dart';
import 'xi_artifact_viewer.dart';

/// 单轮任务渲染组件：用户指令气泡 + Cursor 执行过程（思考/工具步骤/精美排版正文/生成文档卡片/方案执行按钮）。
class XiTurnCard extends StatefulWidget {
  const XiTurnCard({
    super.key,
    required this.turn,
    this.onApprovePlan,
    this.onOpenArtifact,
    this.onRetryArtifact,
  });

  final XiTaskTurn turn;
  final VoidCallback? onApprovePlan;
  final Future<void> Function(XiAttachment artifact)? onOpenArtifact;
  final Future<void> Function(XiAttachment artifact)? onRetryArtifact;

  @override
  State<XiTurnCard> createState() => _XiTurnCardState();
}

class _XiTurnCardState extends State<XiTurnCard> {
  bool _toolsExpanded = false;
  bool _thinkingExpanded = false;
  String? _openingFileId;

  Future<void> _handleOpenArtifact(XiAttachment att) async {
    final cb = att.failed ? widget.onRetryArtifact : widget.onOpenArtifact;
    if (att.failed && !att.canRetry) return;
    if (cb == null || _openingFileId != null) return;
    setState(() => _openingFileId = att.failed ? att.retryId : att.fileId);
    try {
      await cb(att);
    } finally {
      if (mounted) setState(() => _openingFileId = null);
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = widget.turn;
    return Padding(
      padding: const EdgeInsets.only(bottom: AppSpace.lg),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (t.userText.isNotEmpty || t.attachments.isNotEmpty)
            Align(
              alignment: Alignment.centerRight,
              child: Container(
                constraints: BoxConstraints(
                  maxWidth: MediaQuery.of(context).size.width * 0.82,
                ),
                padding: const EdgeInsets.symmetric(
                  horizontal: AppSpace.md,
                  vertical: AppSpace.sm + 2,
                ),
                decoration: BoxDecoration(
                  color: AppColors.bubbleSelf,
                  borderRadius: const BorderRadius.only(
                    topLeft: Radius.circular(14),
                    topRight: Radius.circular(14),
                    bottomLeft: Radius.circular(14),
                    bottomRight: Radius.circular(4),
                  ),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    if (t.userText.isNotEmpty)
                      Text(
                        t.userText,
                        style: AppType.body.copyWith(color: AppColors.onAccent),
                      ),
                    if (t.attachments.isNotEmpty) ...[
                      const SizedBox(height: AppSpace.xs),
                      Wrap(
                        spacing: 6,
                        runSpacing: 4,
                        children: [
                          for (final a in t.attachments)
                            Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 8,
                                vertical: 3,
                              ),
                              decoration: BoxDecoration(
                                color: Colors.white.withValues(alpha: 0.18),
                                borderRadius:
                                    BorderRadius.circular(AppRadius.sm),
                              ),
                              child: Text(
                                '📎 ${a.filename}',
                                style: AppType.micro
                                    .copyWith(color: AppColors.onAccent),
                              ),
                            ),
                        ],
                      ),
                    ],
                  ],
                ),
              ),
            ),
          const SizedBox(height: AppSpace.sm),
          Container(
            padding: const EdgeInsets.all(AppSpace.md),
            decoration: BoxDecoration(
              color: AppColors.bgSurface,
              borderRadius: BorderRadius.circular(AppRadius.lg),
              border: Border.all(color: AppColors.borderDim, width: 0.8),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                _StatusHeader(turn: t),
                if (t.thinking.isNotEmpty) ...[
                  const SizedBox(height: AppSpace.sm),
                  InkWell(
                    borderRadius: BorderRadius.circular(AppRadius.md),
                    onTap: () =>
                        setState(() => _thinkingExpanded = !_thinkingExpanded),
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: AppSpace.sm,
                        vertical: 6,
                      ),
                      decoration: BoxDecoration(
                        color: AppColors.bgRaised,
                        borderRadius: BorderRadius.circular(AppRadius.md),
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            children: [
                              Icon(
                                Icons.psychology_outlined,
                                size: 15,
                                color: AppColors.textSecondary,
                              ),
                              const SizedBox(width: 6),
                              Text(
                                '思考过程',
                                style: AppType.micro
                                    .copyWith(color: AppColors.textSecondary),
                              ),
                              const Spacer(),
                              Icon(
                                _thinkingExpanded
                                    ? Icons.expand_less_rounded
                                    : Icons.expand_more_rounded,
                                size: 16,
                                color: AppColors.textTertiary,
                              ),
                            ],
                          ),
                          if (_thinkingExpanded) ...[
                            const SizedBox(height: 6),
                            Text(
                              t.thinking,
                              style: AppType.caption.copyWith(
                                color: AppColors.textSecondary,
                                height: 1.5,
                              ),
                            ),
                          ],
                        ],
                      ),
                    ),
                  ),
                ],
                if (t.tools.isNotEmpty) ...[
                  const SizedBox(height: AppSpace.sm),
                  InkWell(
                    borderRadius: BorderRadius.circular(AppRadius.md),
                    onTap: () =>
                        setState(() => _toolsExpanded = !_toolsExpanded),
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: AppSpace.sm,
                        vertical: 6,
                      ),
                      decoration: BoxDecoration(
                        color: AppColors.brandSoft.withValues(alpha: 0.6),
                        borderRadius: BorderRadius.circular(AppRadius.md),
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            children: [
                              Icon(
                                Icons.terminal_rounded,
                                size: 15,
                                color: AppColors.brand,
                              ),
                              const SizedBox(width: 6),
                              Expanded(
                                child: Text(
                                  _toolsHeadline(t),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: AppType.micro.copyWith(
                                    color: AppColors.brandDeep,
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                              ),
                              Icon(
                                _toolsExpanded
                                    ? Icons.expand_less_rounded
                                    : Icons.expand_more_rounded,
                                size: 16,
                                color: AppColors.brandDeep,
                              ),
                            ],
                          ),
                          if (_toolsExpanded) ...[
                            const SizedBox(height: 6),
                            for (final step in t.tools)
                              Padding(
                                padding: const EdgeInsets.only(bottom: 4),
                                child: Row(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Icon(
                                      !step.done && t.isRunning
                                          ? Icons.sync_rounded
                                          : step.summary == '已停止'
                                              ? Icons.stop_circle_outlined
                                              : step.ok
                                                  ? Icons
                                                      .check_circle_outline_rounded
                                                  : Icons.error_outline_rounded,
                                      size: 14,
                                      color: !step.done && t.isRunning
                                          ? AppColors.brand
                                          : step.summary == '已停止'
                                              ? AppColors.warning
                                              : step.ok
                                                  ? AppColors.negative
                                                  : AppColors.danger,
                                    ),
                                    const SizedBox(width: 6),
                                    Expanded(
                                      child: Text(
                                        step.detail.isEmpty
                                            ? step.name
                                            : '${step.name} · ${step.detail}',
                                        style: AppType.micro.copyWith(
                                          color: AppColors.textPrimary,
                                          fontFamilyFallback:
                                              AppType.numericFallback,
                                        ),
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                          ],
                        ],
                      ),
                    ),
                  ),
                ],
                if (t.replyText.isNotEmpty) ...[
                  const SizedBox(height: AppSpace.md),
                  MarkdownBody(
                    data: t.replyText,
                    selectable: true,
                    softLineBreak: true,
                    styleSheet: buildXiMarkdownStyleSheet(context),
                  ),
                ] else if (t.isRunning) ...[
                  const SizedBox(height: AppSpace.sm),
                  Text(
                    '电脑正在通过 Cursor 执行中…',
                    style: AppType.caption
                        .copyWith(color: AppColors.textSecondary),
                  ),
                ],
                if (t.artifacts.isNotEmpty) ...[
                  const SizedBox(height: AppSpace.md),
                  Text(
                    '已生成的文档 / 文件',
                    style: AppType.micro.copyWith(
                      color: AppColors.textSecondary,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  const SizedBox(height: AppSpace.xs + 2),
                  for (final att in t.artifacts)
                    Padding(
                      padding: const EdgeInsets.only(bottom: AppSpace.xs + 2),
                      child: _ArtifactTile(
                        artifact: att,
                        opening: _openingFileId ==
                            (att.failed ? att.retryId : att.fileId),
                        onTap: _openingFileId != null ||
                                (att.failed
                                    ? !att.canRetry ||
                                        widget.onRetryArtifact == null
                                    : widget.onOpenArtifact == null)
                            ? null
                            : () => _handleOpenArtifact(att),
                      ),
                    ),
                ],
                if (t.errorMessage != null && t.errorMessage!.isNotEmpty) ...[
                  const SizedBox(height: AppSpace.sm),
                  Container(
                    padding: const EdgeInsets.all(AppSpace.sm),
                    decoration: BoxDecoration(
                      color: (t.status == XiTurnStatus.cancelled
                              ? AppColors.warning
                              : AppColors.danger)
                          .withValues(alpha: 0.08),
                      borderRadius: BorderRadius.circular(AppRadius.md),
                    ),
                    child: Text(
                      t.errorMessage!,
                      style: AppType.caption.copyWith(
                        color: t.status == XiTurnStatus.cancelled
                            ? AppColors.warning
                            : AppColors.danger,
                      ),
                    ),
                  ),
                ],
                if (t.canExecutePlan && widget.onApprovePlan != null) ...[
                  const SizedBox(height: AppSpace.md),
                  Align(
                    alignment: Alignment.centerLeft,
                    child: ElevatedButton.icon(
                      onPressed: widget.onApprovePlan,
                      icon: const Icon(Icons.play_arrow_rounded, size: 18),
                      label: const Text('按此方案立即执行'),
                    ),
                  ),
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }

  static String _toolsHeadline(XiTaskTurn turn) {
    final tools = turn.tools;
    if (turn.status == XiTurnStatus.cancelled) {
      return '工具调用已停止（共 ${tools.length} 步）';
    }
    final running = tools.where((s) => !s.done).toList();
    if (turn.isRunning && running.isNotEmpty) {
      final cur = running.last;
      return cur.detail.isEmpty
          ? '正在${cur.name}（共 ${tools.length} 步）'
          : '正在${cur.name}：${cur.detail}';
    }
    return '已执行 ${tools.length} 个电脑工具步骤';
  }
}

class _ArtifactTile extends StatelessWidget {
  const _ArtifactTile({
    required this.artifact,
    required this.opening,
    required this.onTap,
  });

  final XiAttachment artifact;
  final bool opening;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final (icon, tint) = _iconForFile(artifact.filename);
    return InkWell(
      borderRadius: BorderRadius.circular(AppRadius.md),
      onTap: opening ? null : onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(
          horizontal: AppSpace.sm + 2,
          vertical: AppSpace.sm + 2,
        ),
        decoration: BoxDecoration(
          color: AppColors.bgRaised,
          borderRadius: BorderRadius.circular(AppRadius.md),
          border: Border.all(color: AppColors.borderDim, width: 0.8),
        ),
        child: Row(
          children: [
            Container(
              width: 36,
              height: 36,
              decoration: BoxDecoration(
                color: tint.withValues(alpha: 0.12),
                borderRadius: BorderRadius.circular(8),
              ),
              child: Icon(icon, size: 20, color: tint),
            ),
            const SizedBox(width: AppSpace.sm + 2),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    artifact.filename,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: AppType.body.copyWith(
                      fontSize: 13.5,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    artifact.failed
                        ? '传送失败：${artifact.deliveryError.isEmpty ? '文件不可用' : artifact.deliveryError}'
                        : _formatBytes(artifact.sizeBytes),
                    style: AppType.micro.copyWith(
                      color: artifact.failed
                          ? AppColors.danger
                          : AppColors.textSecondary,
                      fontFamilyFallback: AppType.numericFallback,
                    ),
                  ),
                ],
              ),
            ),
            if (!artifact.failed || artifact.canRetry) ...[
              const SizedBox(width: AppSpace.sm),
              Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                decoration: BoxDecoration(
                  color: onTap == null && !opening
                      ? AppColors.textTertiary
                      : AppColors.brand,
                  borderRadius: BorderRadius.circular(AppRadius.pill),
                ),
                child: opening
                    ? const SizedBox(
                        width: 14,
                        height: 14,
                        child: CircularProgressIndicator(
                          strokeWidth: 2,
                          color: Colors.white,
                        ),
                      )
                    : Text(
                        artifact.failed ? '重传' : '打开',
                        style: AppType.micro.copyWith(
                          color: Colors.white,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
              ),
            ],
          ],
        ),
      ),
    );
  }

  static (IconData, Color) _iconForFile(String filename) {
    final lower = filename.toLowerCase();
    if (lower.endsWith('.docx') || lower.endsWith('.doc')) {
      return (Icons.description_rounded, const Color(0xFF1C49C9));
    }
    if (lower.endsWith('.pdf')) {
      return (Icons.picture_as_pdf_rounded, const Color(0xFFDC2626));
    }
    if (lower.endsWith('.xlsx') ||
        lower.endsWith('.xls') ||
        lower.endsWith('.csv')) {
      return (Icons.table_chart_rounded, const Color(0xFF15803D));
    }
    if (lower.endsWith('.pptx') || lower.endsWith('.ppt')) {
      return (Icons.slideshow_rounded, const Color(0xFFD97706));
    }
    if (lower.endsWith('.md') ||
        lower.endsWith('.markdown') ||
        lower.endsWith('.txt')) {
      return (Icons.article_rounded, const Color(0xFF0A1938));
    }
    if (lower.endsWith('.html') || lower.endsWith('.htm')) {
      return (Icons.public_rounded, const Color(0xFF0284C7));
    }
    if (lower.endsWith('.png') ||
        lower.endsWith('.jpg') ||
        lower.endsWith('.jpeg') ||
        lower.endsWith('.webp')) {
      return (Icons.image_rounded, const Color(0xFF7C3AED));
    }
    return (Icons.insert_drive_file_rounded, const Color(0xFF475569));
  }

  static String _formatBytes(int bytes) {
    if (bytes <= 0) return '点击查看文档';
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
    return '${(bytes / (1024 * 1024)).toStringAsFixed(2)} MB';
  }
}

class _StatusHeader extends StatelessWidget {
  const _StatusHeader({required this.turn});

  final XiTaskTurn turn;

  @override
  Widget build(BuildContext context) {
    final (label, color) = switch (turn.status) {
      XiTurnStatus.running => ('Cursor 执行中', AppColors.brand),
      XiTurnStatus.done => (
          turn.durationMs != null && turn.durationMs! > 0
              ? '已完成 · ${(turn.durationMs! / 1000).toStringAsFixed(1)}s'
              : '已完成',
          AppColors.negative,
        ),
      XiTurnStatus.cancelled => ('已停止', AppColors.warning),
      XiTurnStatus.error => ('执行失败', AppColors.danger),
    };

    return Row(
      children: [
        if (turn.isRunning)
          SizedBox(
            width: 13,
            height: 13,
            child: CircularProgressIndicator(
              strokeWidth: 1.8,
              color: AppColors.brand,
            ),
          )
        else
          Icon(
            turn.status == XiTurnStatus.done
                ? Icons.check_circle_rounded
                : turn.status == XiTurnStatus.cancelled
                    ? Icons.stop_circle_outlined
                    : Icons.error_rounded,
            size: 15,
            color: color,
          ),
        const SizedBox(width: 6),
        Text(
          label,
          style: AppType.micro.copyWith(
            color: color,
            fontWeight: FontWeight.w600,
          ),
        ),
        const Spacer(),
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
          decoration: BoxDecoration(
            color: AppColors.bgRaised,
            borderRadius: BorderRadius.circular(AppRadius.sm),
          ),
          child: Text(
            turn.mode.label,
            style: AppType.micro.copyWith(color: AppColors.textSecondary),
          ),
        ),
      ],
    );
  }
}
