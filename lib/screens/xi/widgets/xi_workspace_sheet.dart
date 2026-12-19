import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../../models/xi.dart';
import '../../../state/xi_state.dart';
import '../../../theme/app_theme.dart';

/// 远程浏览电脑工作目录，选择当前会话的工作区。
Future<String?> showXiWorkspaceSheet(
  BuildContext context, {
  required XiMachine machine,
  required String currentPath,
}) {
  return showModalBottomSheet<String>(
    context: context,
    isScrollControlled: true,
    backgroundColor: AppColors.bgSurface,
    showDragHandle: true,
    builder: (_) => _XiWorkspaceSheet(
      machine: machine,
      initialPath: currentPath,
    ),
  );
}

class _XiWorkspaceSheet extends StatefulWidget {
  const _XiWorkspaceSheet({
    required this.machine,
    required this.initialPath,
  });

  final XiMachine machine;
  final String initialPath;

  @override
  State<_XiWorkspaceSheet> createState() => _XiWorkspaceSheetState();
}

class _XiWorkspaceSheetState extends State<_XiWorkspaceSheet> {
  XiDirListing? _listing;
  bool _loading = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    if (widget.machine.online) {
      _browse(widget.initialPath);
    }
  }

  Future<void> _browse(String path) async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final res = await context.read<XiState>().browseRemoteDir(
            widget.machine.id,
            path: path,
          );
      if (mounted) setState(() => _listing = res);
    } catch (e) {
      if (mounted) {
        setState(() => _error = e.toString().replaceFirst('Exception: ', ''));
      }
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final current = _listing?.path ?? widget.initialPath;
    final roots = _listing?.workspaces ?? widget.machine.workspaces;
    final directoryStyle = AppType.body.copyWith(color: AppColors.textPrimary);

    return SafeArea(
      child: SizedBox(
        height: MediaQuery.of(context).size.height * 0.68,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: AppSpace.lg),
              child: Row(
                children: [
                  const Expanded(child: Text('选择电脑工作目录', style: AppType.title)),
                  TextButton(
                    onPressed: current.isEmpty
                        ? null
                        : () => Navigator.of(context).pop(current),
                    child: const Text('使用此目录'),
                  ),
                ],
              ),
            ),
            if (roots.isNotEmpty)
              SizedBox(
                height: 40,
                child: ListView.separated(
                  scrollDirection: Axis.horizontal,
                  padding: const EdgeInsets.symmetric(horizontal: AppSpace.lg),
                  itemCount: roots.length,
                  separatorBuilder: (_, __) =>
                      const SizedBox(width: AppSpace.sm),
                  itemBuilder: (_, i) {
                    final r = roots[i];
                    final selected = current == r;
                    return ChoiceChip(
                      label: Text(_shortName(r)),
                      labelStyle: AppType.caption.copyWith(
                        color: selected
                            ? AppColors.brandDeep
                            : AppColors.textPrimary,
                      ),
                      checkmarkColor: AppColors.brandDeep,
                      selected: selected,
                      onSelected: (_) {
                        if (widget.machine.online) {
                          _browse(r);
                        } else {
                          Navigator.of(context).pop(r);
                        }
                      },
                    );
                  },
                ),
              ),
            Padding(
              padding: const EdgeInsets.fromLTRB(
                AppSpace.lg,
                AppSpace.sm,
                AppSpace.lg,
                AppSpace.sm,
              ),
              child: Container(
                padding: const EdgeInsets.all(AppSpace.sm),
                decoration: BoxDecoration(
                  color: AppColors.bgRaised,
                  borderRadius: BorderRadius.circular(AppRadius.md),
                ),
                child: Text(
                  current.isEmpty ? '未指定目录' : current,
                  style: AppType.caption.copyWith(
                    color: AppColors.textSecondary,
                    fontFamilyFallback: AppType.numericFallback,
                  ),
                ),
              ),
            ),
            if (_error != null)
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: AppSpace.lg),
                child: Text(
                  _error!,
                  style: AppType.caption.copyWith(color: AppColors.danger),
                ),
              ),
            Expanded(
              child: _loading
                  ? const Center(child: CircularProgressIndicator())
                  : !widget.machine.online
                      ? Center(
                          child: Text(
                            '电脑离线，可直接点上方白名单工作区切换',
                            style: AppType.caption
                                .copyWith(color: AppColors.textSecondary),
                          ),
                        )
                      : ListView(
                          children: [
                            if (_listing?.parent != null &&
                                _listing!.parent!.isNotEmpty)
                              ListTile(
                                leading: const Icon(Icons.arrow_upward_rounded),
                                title: Text('返回上级目录', style: directoryStyle),
                                onTap: () => _browse(_listing!.parent!),
                              ),
                            for (final entry
                                in _listing?.entries ?? const <XiDirEntry>[])
                              ListTile(
                                leading: Icon(
                                  Icons.folder_outlined,
                                  color: AppColors.brand,
                                ),
                                title: Text(
                                  entry.name.trim().isEmpty
                                      ? _shortName(entry.path)
                                      : entry.name,
                                  style: directoryStyle,
                                  maxLines: 2,
                                  overflow: TextOverflow.ellipsis,
                                ),
                                trailing: TextButton(
                                  onPressed: () =>
                                      Navigator.of(context).pop(entry.path),
                                  child: const Text('选定'),
                                ),
                                onTap: () => _browse(entry.path),
                              ),
                          ],
                        ),
            ),
          ],
        ),
      ),
    );
  }

  static String _shortName(String path) {
    final cleaned = path.replaceAll(RegExp(r'[/\\]+$'), '');
    final parts = cleaned.split(RegExp(r'[/\\]'));
    return parts.isEmpty || parts.last.isEmpty ? path : parts.last;
  }
}
