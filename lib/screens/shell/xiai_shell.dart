import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import '../../state/chat_state.dart';
import '../../theme/app_theme.dart';
import '../assistant/assistant_screen.dart';
import '../my/my_screen.dart';
import '../price_action/pa_home_screen.dart';
import '../watch/watch_screen.dart';

/// Three-tab application shell: 盘感 / 对话 / 我的.
///
/// 第一页是价格行为学的盘感练习场：逐根推演、和 AI 对手同盘竞技。
/// 交易复盘的入口收进了「我的 → 交易记录」，那一页自己带「新增」按钮，
/// 不再占用一级页签。IndexedStack keeps every page warm while switching tabs.
class XiaiShell extends StatefulWidget {
  const XiaiShell({
    super.key,
    this.chatPageBuilder,
    this.watchPageBuilder,
    this.historyPageBuilder,
    this.homePageBuilder,
  });

  final WidgetBuilder? chatPageBuilder;
  final WidgetBuilder? watchPageBuilder;
  final WidgetBuilder? historyPageBuilder;
  final WidgetBuilder? homePageBuilder;

  @override
  State<XiaiShell> createState() => _XiaiShellState();
}

class _XiaiShellState extends State<XiaiShell> {
  int _index = 0;

  void _select(int index) {
    if (_index == index) return;
    // 「对话」页签只跟投资助理聊：伴侣会话（旧产品方向留下的）不能被选中。
    // 测试里 shell 可能没有 ChatState（用 chatPageBuilder 注入假页面），
    // 所以按可空类型读取。
    if (index == 1) {
      context.read<ChatState?>()?.ensureInvestmentSession();
    }
    HapticFeedback.selectionClick();
    setState(() => _index = index);
  }

  @override
  Widget build(BuildContext context) {
    final watchPageBuilder =
        widget.watchPageBuilder ?? (_) => const WatchScreen();
    final pages = <Widget>[
      (widget.homePageBuilder ?? (_) => const PaHomeScreen())(context),
      (widget.chatPageBuilder ?? (_) => const AssistantScreen())(context),
      MyScreen(
        watchPageBuilder: watchPageBuilder,
        historyPageBuilder: widget.historyPageBuilder,
      ),
    ];

    return Scaffold(
      backgroundColor: AppColors.bgSurface,
      body: IndexedStack(
        index: _index,
        children: [
          for (var i = 0; i < pages.length; i++)
            TickerMode(enabled: i == _index, child: pages[i]),
        ],
      ),
      bottomNavigationBar: _XiaiTabBar(
        index: _index,
        onSelect: _select,
      ),
    );
  }
}

class _XiaiTabBar extends StatelessWidget {
  const _XiaiTabBar({
    required this.index,
    required this.onSelect,
  });

  final int index;
  final ValueChanged<int> onSelect;

  static const _items = <(String, IconData, IconData)>[
    ('盘感', Icons.insights_outlined, Icons.insights_rounded),
    ('对话', Icons.chat_bubble_outline_rounded, Icons.chat_bubble_rounded),
    ('我的', Icons.person_outline_rounded, Icons.person_rounded),
  ];

  @override
  Widget build(BuildContext context) {
    return DecoratedBox(
      decoration: BoxDecoration(
        color: const Color(0xFFF8F8F8),
        border: Border(
          top: BorderSide(color: AppColors.borderDim, width: 0.5),
        ),
      ),
      child: SafeArea(
        top: false,
        child: SizedBox(
          height: 52,
          child: Row(
            children: [
              for (var i = 0; i < _items.length; i++)
                Expanded(
                  child: _TabButton(
                    label: _items[i].$1,
                    icon: _items[i].$2,
                    activeIcon: _items[i].$3,
                    active: index == i,
                    onTap: () => onSelect(i),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

class _TabButton extends StatelessWidget {
  const _TabButton({
    required this.label,
    required this.icon,
    required this.activeIcon,
    required this.active,
    required this.onTap,
  });

  final String label;
  final IconData icon;
  final IconData activeIcon;
  final bool active;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final color = active ? AppColors.brand : AppColors.textSecondary;
    return Semantics(
      selected: active,
      button: true,
      label: label,
      child: InkWell(
        onTap: onTap,
        splashColor: Colors.transparent,
        highlightColor: Colors.transparent,
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(active ? activeIcon : icon, size: 24, color: color),
            const SizedBox(height: 2),
            Text(
              label,
              style: TextStyle(
                color: color,
                fontSize: 11,
                height: 1.1,
                fontWeight: active ? FontWeight.w600 : FontWeight.w400,
                fontFamilyFallback: AppType.sansFallback,
              ),
            ),
          ],
        ),
      ),
    );
  }
}
