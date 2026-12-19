import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import '../../../state/xi_state.dart';
import '../../../theme/app_theme.dart';
import '../../../widgets/wk_kit.dart';

/// 绑定电脑弹层：输入桌面应用展示的 6 位配对码完成绑定。
Future<bool> showXiPairSheet(BuildContext context) async {
  final ok = await showModalBottomSheet<bool>(
    context: context,
    isScrollControlled: true,
    backgroundColor: AppColors.bgSurface,
    showDragHandle: true,
    builder: (_) => const _XiPairSheet(),
  );
  return ok == true;
}

class _XiPairSheet extends StatefulWidget {
  const _XiPairSheet();

  @override
  State<_XiPairSheet> createState() => _XiPairSheetState();
}

class _XiPairSheetState extends State<_XiPairSheet> {
  final _codeCtl = TextEditingController();
  final _nameCtl = TextEditingController();
  bool _submitting = false;
  String? _error;

  @override
  void dispose() {
    _codeCtl.dispose();
    _nameCtl.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    final code = _codeCtl.text.trim().toUpperCase().replaceAll('-', '');
    if (code.length != 6) {
      setState(() => _error = '请输入电脑端显示的 6 位配对码');
      return;
    }
    setState(() {
      _submitting = true;
      _error = null;
    });
    try {
      await context.read<XiState>().pairMachine(
            code,
            name: _nameCtl.text.trim().isEmpty ? null : _nameCtl.text.trim(),
          );
      if (mounted) Navigator.of(context).pop(true);
    } catch (e) {
      if (mounted) {
        setState(() => _error = e.toString().replaceFirst('Exception: ', ''));
      }
    } finally {
      if (mounted) setState(() => _submitting = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final bottom = MediaQuery.of(context).viewInsets.bottom;
    return SafeArea(
      child: Padding(
        padding: EdgeInsets.fromLTRB(
          AppSpace.xl,
          0,
          AppSpace.xl,
          AppSpace.xl + bottom,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const Text('连接我的电脑', style: AppType.title),
            const SizedBox(height: AppSpace.sm),
            Text(
              '在电脑上启动「嘻 · 桌面端」，输入窗口上显示的 6 位配对码。',
              style: AppType.caption.copyWith(color: AppColors.textSecondary),
            ),
            const SizedBox(height: AppSpace.lg),
            TextField(
              key: const ValueKey('xi-pair-code-input'),
              controller: _codeCtl,
              autofocus: true,
              textCapitalization: TextCapitalization.characters,
              inputFormatters: [
                LengthLimitingTextInputFormatter(6),
                FilteringTextInputFormatter.allow(RegExp(r'[a-zA-Z0-9]')),
              ],
              style: const TextStyle(
                fontSize: 22,
                letterSpacing: 6,
                fontWeight: FontWeight.w600,
                fontFamilyFallback: AppType.numericFallback,
              ),
              textAlign: TextAlign.center,
              decoration: const InputDecoration(
                hintText: '输入 6 位配对码',
              ),
              onSubmitted: (_) => _submit(),
            ),
            const SizedBox(height: AppSpace.md),
            TextField(
              controller: _nameCtl,
              decoration: const InputDecoration(
                hintText: '给这台电脑起个名字（可选，例如：家里台式机）',
              ),
            ),
            if (_error != null) ...[
              const SizedBox(height: AppSpace.sm),
              Text(
                _error!,
                style: AppType.caption.copyWith(color: AppColors.danger),
              ),
            ],
            const SizedBox(height: AppSpace.lg),
            WkPrimaryButton(
              label: _submitting ? '正在连接…' : '立即绑定',
              icon: Icons.link_rounded,
              onPressed: _submitting ? null : _submit,
            ),
          ],
        ),
      ),
    );
  }
}
