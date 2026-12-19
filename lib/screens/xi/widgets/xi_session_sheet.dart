import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../../state/xi_state.dart';
import '../../../theme/app_theme.dart';
import 'xi_pair_sheet.dart';

/// 会话切换与电脑管理抽屉弹层。
Future<void> showXiSessionSheet(BuildContext context) {
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    backgroundColor: AppColors.bgSurface,
    showDragHandle: true,
    builder: (_) => const _XiSessionSheet(),
  );
}

class _XiSessionSheet extends StatelessWidget {
  const _XiSessionSheet();

  @override
  Widget build(BuildContext context) {
    final xi = context.watch<XiState>();
    return SafeArea(
      child: SizedBox(
        height: MediaQuery.of(context).size.height * 0.72,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: AppSpace.lg),
              child: Row(
                children: [
                  const Expanded(child: Text('任务会话与电脑', style: AppType.title)),
                  TextButton.icon(
                    onPressed: xi.hasMachines
                        ? () async {
                            await xi.createNewSession();
                            if (context.mounted) Navigator.of(context).pop();
                          }
                        : null,
                    icon: const Icon(Icons.add_rounded, size: 18),
                    label: const Text('新任务'),
                  ),
                ],
              ),
            ),
            Expanded(
              child: ListView(
                padding: const EdgeInsets.symmetric(horizontal: AppSpace.lg),
                children: [
                  Row(
                    children: [
                      Text(
                        '我的电脑',
                        style: AppType.caption
                            .copyWith(color: AppColors.textSecondary),
                      ),
                      const Spacer(),
                      TextButton(
                        onPressed: () async {
                          Navigator.of(context).pop();
                          await showXiPairSheet(context);
                        },
                        child: const Text('绑定新电脑'),
                      ),
                    ],
                  ),
                  for (final m in xi.machines)
                    Container(
                      margin: const EdgeInsets.only(bottom: AppSpace.sm),
                      padding: const EdgeInsets.symmetric(
                        horizontal: AppSpace.md,
                        vertical: AppSpace.sm,
                      ),
                      decoration: BoxDecoration(
                        color: AppColors.bgRaised,
                        borderRadius: BorderRadius.circular(AppRadius.lg),
                      ),
                      child: Row(
                        children: [
                          Container(
                            width: 8,
                            height: 8,
                            decoration: BoxDecoration(
                              shape: BoxShape.circle,
                              color: m.online
                                  ? AppColors.negative
                                  : AppColors.textTertiary,
                            ),
                          ),
                          const SizedBox(width: AppSpace.sm),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(m.name, style: AppType.body),
                                Text(
                                  '${m.os} · ${m.online ? (m.paused ? "已暂停" : "在线") : "离线"}',
                                  style: AppType.micro.copyWith(
                                    color: AppColors.textSecondary,
                                  ),
                                ),
                              ],
                            ),
                          ),
                          IconButton(
                            tooltip: '解除绑定',
                            icon: Icon(
                              Icons.link_off_rounded,
                              size: 18,
                              color: AppColors.textSecondary,
                            ),
                            onPressed: () => xi.unbindMachine(m.id),
                          ),
                        ],
                      ),
                    ),
                  const SizedBox(height: AppSpace.md),
                  Text(
                    '历史会话',
                    style: AppType.caption
                        .copyWith(color: AppColors.textSecondary),
                  ),
                  const SizedBox(height: AppSpace.sm),
                  if (xi.sessions.isEmpty)
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: AppSpace.xl),
                      child: Center(
                        child: Text(
                          '暂无会话',
                          style: AppType.caption
                              .copyWith(color: AppColors.textTertiary),
                        ),
                      ),
                    ),
                  for (final s in xi.sessions)
                    ListTile(
                      contentPadding: const EdgeInsets.symmetric(
                        horizontal: AppSpace.sm,
                      ),
                      selected: s.id == xi.activeSession?.id,
                      selectedTileColor: AppColors.brandSoft,
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(AppRadius.lg),
                      ),
                      title: Text(
                        s.title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                      subtitle: Text(
                        '${s.machineName.isEmpty ? "电脑" : s.machineName} · ${s.mode.label}',
                        style: AppType.micro
                            .copyWith(color: AppColors.textSecondary),
                      ),
                      trailing: IconButton(
                        icon: Icon(
                          Icons.delete_outline_rounded,
                          size: 18,
                          color: AppColors.textTertiary,
                        ),
                        onPressed: () => xi.deleteSession(s.id),
                      ),
                      onTap: () async {
                        await xi.selectSession(s.id);
                        if (context.mounted) Navigator.of(context).pop();
                      },
                    ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}
