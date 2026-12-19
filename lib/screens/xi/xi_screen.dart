import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:image_picker/image_picker.dart';
import 'package:provider/provider.dart';

import '../../core/auth/require_login.dart';
import '../../models/xi.dart';
import '../../state/auth_state.dart';
import '../../state/xi_state.dart';
import '../../theme/app_theme.dart';
import '../../widgets/wk_kit.dart';
import 'widgets/xi_artifact_viewer.dart';
import 'widgets/xi_pair_sheet.dart';
import 'widgets/xi_session_sheet.dart';
import 'widgets/xi_turn_card.dart';
import 'widgets/xi_workspace_sheet.dart';

/// 第一页签「嘻」：手机遥控电脑的超级 Agent 主控台。
class XiScreen extends StatefulWidget {
  const XiScreen({super.key});

  @override
  State<XiScreen> createState() => _XiScreenState();
}

class _XiScreenState extends State<XiScreen> {
  final TextEditingController _input = TextEditingController();
  final FocusNode _inputFocus = FocusNode(debugLabel: 'xi-composer');
  final ScrollController _scroll = ScrollController();
  final ImagePicker _picker = ImagePicker();
  final List<XiAttachment> _pendingFiles = [];

  late final AuthState _auth;
  late final XiState _xi;
  String? _account;
  String? _sessionId;
  late int _generation;
  bool _capturingScreen = false;
  bool _uploading = false;
  int _lastTurnCount = 0;

  void _dismissKeyboard() {
    _inputFocus.unfocus();
  }

  static const _quickPrompts = <String>[
    '查看当前目录 git 状态和最近改动',
    '运行项目测试，有报错帮我定位并修复',
    '整理桌面文件并生成一份清单告诉我',
  ];

  @override
  void initState() {
    super.initState();
    _input.addListener(_onInputChanged);
    _inputFocus.addListener(_onInputChanged);
    _auth = context.read<AuthState>()..addListener(_authChanged);
    _xi = context.read<XiState>()..addListener(_viewChanged);
    _account = _auth.currentUser?.uuid;
    _sessionId = _xi.activeSession?.id;
    _generation = _xi.generation;
    _scheduleRefresh();
  }

  void _onInputChanged() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    _auth.removeListener(_authChanged);
    _xi.removeListener(_viewChanged);
    _inputFocus.removeListener(_onInputChanged);
    _inputFocus.dispose();
    _input.removeListener(_onInputChanged);
    _input.dispose();
    _scroll.dispose();
    super.dispose();
  }

  bool _isCurrent(int generation) =>
      mounted &&
      _xi.isCurrent(generation) &&
      _auth.isAuthenticated &&
      _auth.currentUser?.uuid == _account;

  void _showError(int generation, Object error, [String prefix = '']) {
    if (!_isCurrent(generation)) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
          content: Text(
              '$prefix${error.toString().replaceFirst('Exception: ', '')}')),
    );
  }

  void _scheduleRefresh() {
    final generation = _xi.generation;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_isCurrent(generation)) unawaited(_xi.refreshAll());
    });
  }

  void _authChanged() {
    final next = _auth.currentUser?.uuid;
    if (_account == next) return;
    _account = next;
    _input.clear();
    _pendingFiles.clear();
    _xi.resetOnLogout();
    _scheduleRefresh();
  }

  void _viewChanged() {
    if (_generation == _xi.generation) return;
    _generation = _xi.generation;
    _dismissKeyboard();
    _capturingScreen = _uploading = false;
    _lastTurnCount = 0;
    final next = _xi.activeSession?.id;
    if (next != _sessionId) {
      _input.clear();
      _pendingFiles.clear();
      _sessionId = next;
    }
  }

  void _scrollToBottom() {
    final generation = _xi.generation;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!_isCurrent(generation) || !_scroll.hasClients) return;
      _scroll.animateTo(
        _scroll.position.maxScrollExtent,
        duration: const Duration(milliseconds: 220),
        curve: Curves.easeOut,
      );
    });
  }

  Future<void> _send({String? preset, XiExecMode? overrideMode}) async {
    final generation = _xi.generation;
    if (!_isCurrent(generation) || !_xi.canSend || _uploading) return;
    final draft = _input.text;
    final text = (preset ?? _input.text).trim();
    if (text.isEmpty && _pendingFiles.isEmpty) return;
    _dismissKeyboard();

    final fileIds = _pendingFiles.map((e) => e.fileId).toList();

    try {
      await _xi.sendPrompt(
        text,
        overrideMode: overrideMode,
        fileIds: fileIds,
      );
      if (!_isCurrent(generation)) return;
      if (preset == null && _input.text == draft) _input.clear();
      setState(() => _pendingFiles.clear());
      _scrollToBottom();
    } catch (e) {
      _showError(generation, e);
    }
  }

  Future<void> _stopTask(int generation, String taskId) async {
    if (!_isCurrent(generation) || _xi.stopping) return;
    _dismissKeyboard();
    try {
      await _xi.stopActiveTask(expectedTaskId: taskId);
    } catch (e) {
      _showError(generation, e, '停止任务失败：');
    }
  }

  Future<void> _pickImage() async {
    var generation = _xi.generation;
    if (_uploading || !_isCurrent(generation) || !_xi.canSend) return;
    _dismissKeyboard();
    setState(() => _uploading = true);
    try {
      if (_xi.activeSession == null) {
        final created = await _xi.createNewSession();
        if (!mounted || created == null || created.id != _xi.activeSession?.id) {
          return;
        }
        generation = _xi.generation;
        setState(() => _uploading = true);
      }
      final picked = await _picker.pickImage(
        source: ImageSource.gallery,
        imageQuality: 85,
      );
      if (picked == null || !_isCurrent(generation)) return;
      final bytes = await picked.readAsBytes();
      if (!_isCurrent(generation)) return;
      final att = await _xi.uploadAttachment(picked.name, bytes);
      if (_isCurrent(generation)) setState(() => _pendingFiles.add(att));
    } catch (e) {
      _showError(generation, e, '上传图片失败：');
    } finally {
      if (_isCurrent(generation)) setState(() => _uploading = false);
    }
  }

  Future<void> _captureScreen() async {
    final generation = _xi.generation;
    if (_capturingScreen || !_isCurrent(generation)) return;
    _dismissKeyboard();
    setState(() => _capturingScreen = true);
    try {
      final bytes = await _xi.captureRemoteScreenshot();
      if (!mounted || !_isCurrent(generation)) return;
      await showDialog<void>(
        context: context,
        builder: (_) => _ScreenshotPreviewDialog(bytes: bytes),
      );
    } catch (e) {
      _showError(generation, e, '截屏失败：');
    } finally {
      if (_isCurrent(generation)) setState(() => _capturingScreen = false);
    }
  }

  Future<void> _pickWorkspace(XiState xi) async {
    final generation = xi.generation;
    final machine = xi.activeMachine;
    final session = xi.activeSession;
    if (machine == null || session == null) return;
    final selected = await showXiWorkspaceSheet(
      context,
      machine: machine,
      currentPath: session.workspacePath,
    );
    if (selected != null && selected.isNotEmpty && _isCurrent(generation)) {
      await xi.updateActiveConfig(workspacePath: selected);
    }
  }

  Future<void> _pickMode(XiState xi) async {
    final generation = xi.generation;
    final session = xi.activeSession;
    if (session == null) return;
    final chosen = await showModalBottomSheet<XiExecMode>(
      context: context,
      backgroundColor: AppColors.bgSurface,
      showDragHandle: true,
      builder: (ctx) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(
            AppSpace.lg,
            0,
            AppSpace.lg,
            AppSpace.lg,
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const Text('选择 Cursor 执行模式', style: AppType.title),
              const SizedBox(height: AppSpace.sm),
              for (final m in XiExecMode.values)
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  leading: Icon(
                    m == session.mode
                        ? Icons.radio_button_checked_rounded
                        : Icons.radio_button_off_rounded,
                    color: m == session.mode
                        ? AppColors.brand
                        : AppColors.textTertiary,
                  ),
                  title: Text(m.label),
                  subtitle: Text(
                    m.description,
                    style: AppType.caption
                        .copyWith(color: AppColors.textSecondary),
                  ),
                  onTap: () => Navigator.of(ctx).pop(m),
                ),
            ],
          ),
        ),
      ),
    );
    if (chosen != null && _isCurrent(generation)) {
      await xi.updateActiveConfig(mode: chosen);
    }
  }

  Future<void> _retryArtifact(
      int generation, String taskId, XiAttachment att) async {
    if (!_isCurrent(generation)) return;
    try {
      await _xi.retryArtifact(taskId, att);
    } catch (e) {
      _showError(generation, e, '文件重传失败：');
    }
  }

  @override
  Widget build(BuildContext context) {
    final auth = context.watch<AuthState>();
    final xi = context.watch<XiState>();
    final generation = xi.generation;
    final canSend = xi.canSend && !_uploading;

    if (!auth.isAuthenticated) {
      return _XiOnboardingView(
        title: '连接你的电脑',
        subtitle: '登录后绑定电脑桌面端，手机发消息即可调用本机 Cursor 完成任何工作。',
        actionLabel: '登录并开始',
        onAction: () => requireLogin(context),
      );
    }

    if (xi.loading && !xi.hasMachines) {
      return Scaffold(
        backgroundColor: AppColors.bgBase,
        body: const Center(child: CircularProgressIndicator()),
      );
    }

    if (!xi.hasMachines) {
      return _XiOnboardingView(
        title: '还没有绑定电脑',
        subtitle: '在电脑上运行「嘻 · 桌面端（Rust）」获取 6 位配对码，绑定后手机随时远程调度 Cursor。',
        actionLabel: '输入配对码绑定电脑',
        onAction: () => showXiPairSheet(context),
      );
    }

    final session = xi.activeSession;
    final machine = xi.activeMachine;
    final turns = xi.turns;
    if (turns.length > _lastTurnCount) {
      _lastTurnCount = turns.length;
      _scrollToBottom();
    }

    return GestureDetector(
      behavior: HitTestBehavior.translucent,
      onTap: _dismissKeyboard,
      child: Scaffold(
        key: const ValueKey('xi-screen'),
        backgroundColor: AppColors.bgBase,
        appBar: AppBar(
          leading: IconButton(
            tooltip: '会话与电脑',
            icon: const Icon(Icons.menu_rounded),
            onPressed: () => showXiSessionSheet(context),
          ),
          title: Column(
            children: [
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Container(
                    width: 8,
                    height: 8,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      color: (machine?.online ?? false)
                          ? AppColors.negative
                          : AppColors.textTertiary,
                    ),
                  ),
                  const SizedBox(width: 6),
                  Flexible(
                    child: Text(
                      machine?.name ?? '嘻',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: AppType.title,
                    ),
                  ),
                ],
              ),
              Text(
                (machine?.online ?? false)
                    ? (machine!.paused ? '已暂停接单' : '在线 · Cursor 就绪')
                    : '电脑离线',
                style: AppType.micro.copyWith(color: AppColors.textSecondary),
              ),
            ],
          ),
          actions: [
            IconButton(
              tooltip: '看一眼电脑屏幕',
              icon: _capturingScreen
                  ? const SizedBox(
                      width: 18,
                      height: 18,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Icon(Icons.screenshot_monitor_rounded),
              onPressed: (machine?.online ?? false) ? _captureScreen : null,
            ),
            IconButton(
              tooltip: '刷新状态',
              icon: const Icon(Icons.refresh_rounded),
              onPressed: xi.loading ? null : () => xi.refreshAll(),
            ),
          ],
        ),
        body: Column(
          children: [
            // 顶部操控胶囊条：工作目录 + 执行模式
            Container(
              color: AppColors.bgSurface,
              padding: const EdgeInsets.symmetric(
                horizontal: AppSpace.md,
                vertical: AppSpace.sm,
              ),
              child: Row(
                children: [
                  Expanded(
                    child: InkWell(
                      borderRadius: BorderRadius.circular(AppRadius.pill),
                      onTap: () => _pickWorkspace(xi),
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 10,
                          vertical: 6,
                        ),
                        decoration: BoxDecoration(
                          color: AppColors.bgRaised,
                          borderRadius: BorderRadius.circular(AppRadius.pill),
                        ),
                        child: Row(
                          children: [
                            Icon(
                              Icons.folder_open_rounded,
                              size: 15,
                              color: AppColors.brand,
                            ),
                            const SizedBox(width: 6),
                            Expanded(
                              child: Text(
                                _shortPath(session?.workspacePath ?? ''),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: AppType.micro.copyWith(
                                  color: AppColors.textPrimary,
                                  fontFamilyFallback: AppType.numericFallback,
                                ),
                              ),
                            ),
                            Icon(
                              Icons.keyboard_arrow_down_rounded,
                              size: 16,
                              color: AppColors.textTertiary,
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: AppSpace.sm),
                  InkWell(
                    borderRadius: BorderRadius.circular(AppRadius.pill),
                    onTap: () => _pickMode(xi),
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 6,
                      ),
                      decoration: BoxDecoration(
                        color: AppColors.brandSoft,
                        borderRadius: BorderRadius.circular(AppRadius.pill),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            Icons.bolt_rounded,
                            size: 14,
                            color: AppColors.brand,
                          ),
                          const SizedBox(width: 4),
                          Text(
                            session?.mode.label ?? XiExecMode.agent.label,
                            style: AppType.micro.copyWith(
                              color: AppColors.brandDeep,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ],
              ),
            ),
            Divider(height: 0.5, color: AppColors.borderDim),
            // 对话与执行流
            Expanded(
              child: turns.isEmpty
                  ? _EmptyCommandCenter(
                      machineName: machine?.name ?? '电脑',
                      onTapQuick: canSend
                          ? (p) {
                              if (_isCurrent(generation)) _send(preset: p);
                            }
                          : null,
                      prompts: _quickPrompts,
                    )
                  : ListView.builder(
                      controller: _scroll,
                      keyboardDismissBehavior:
                          ScrollViewKeyboardDismissBehavior.onDrag,
                      padding: const EdgeInsets.all(AppSpace.md),
                      itemCount: turns.length,
                      itemBuilder: (_, i) {
                        final turn = turns[i];
                        return XiTurnCard(
                          key: ValueKey((generation, turn.taskId)),
                          turn: turn,
                          onOpenArtifact: (att) => openXiArtifact(
                            context,
                            xi,
                            att,
                            isCurrent: () =>
                                _isCurrent(generation) &&
                                xi.activeSession?.id == session?.id,
                          ),
                          onRetryArtifact: (att) =>
                              _retryArtifact(generation, turn.taskId, att),
                          onApprovePlan: turn.canExecutePlan && canSend
                              ? () {
                                  if (!_isCurrent(generation)) return;
                                  _send(
                                    preset: '按上面确认的方案开始执行并验证结果。',
                                    overrideMode: XiExecMode.agent,
                                  );
                                }
                              : null,
                        );
                      },
                    ),
            ),
            // 底部输入与附件栏
            _ComposerBar(
              controller: _input,
              focusNode: _inputFocus,
              canSend: canSend,
              running: xi.activeRunning,
              sending: xi.sending,
              stopping: xi.stopping,
              uploading: _uploading || xi.uploading,
              pendingFiles: _pendingFiles,
              onRemoveFile: (id) => setState(
                () => _pendingFiles.removeWhere((f) => f.fileId == id),
              ),
              onPickImage: _pickImage,
              onDismissKeyboard: _dismissKeyboard,
              onSend: () {
                if (_isCurrent(generation)) _send();
              },
              onStop: () => _stopTask(generation, session?.activeTaskId ?? ''),
            ),
          ],
        ),
      ),
    );
  }

  static String _shortPath(String raw) {
    if (raw.isEmpty) return '默认工作区';
    final trimmed = raw.replaceAll(RegExp(r'[/\\]+$'), '');
    final parts = trimmed.split(RegExp(r'[/\\]'));
    if (parts.length <= 2) return trimmed;
    return '…/${parts[parts.length - 2]}/${parts.last}';
  }
}

class _XiOnboardingView extends StatelessWidget {
  const _XiOnboardingView({
    required this.title,
    required this.subtitle,
    required this.actionLabel,
    required this.onAction,
  });

  final String title;
  final String subtitle;
  final String actionLabel;
  final VoidCallback onAction;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: AppColors.bgBase,
      appBar: AppBar(title: const Text('嘻')),
      body: Center(
        child: Padding(
          padding: const EdgeInsets.all(AppSpace.xl),
          child: Container(
            padding: const EdgeInsets.all(AppSpace.xl),
            decoration: BoxDecoration(
              color: AppColors.bgSurface,
              borderRadius: BorderRadius.circular(14),
              border: Border.all(color: AppColors.borderDim),
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Align(
                  alignment: Alignment.center,
                  child: Container(
                    width: 60,
                    height: 60,
                    decoration: BoxDecoration(
                      color: AppColors.brandNavy,
                      borderRadius: BorderRadius.circular(16),
                    ),
                    child: const Icon(
                      Icons.desktop_windows_rounded,
                      color: Colors.white,
                      size: 30,
                    ),
                  ),
                ),
                const SizedBox(height: AppSpace.lg),
                Text(
                  title,
                  textAlign: TextAlign.center,
                  style: AppType.title.copyWith(fontSize: 19),
                ),
                const SizedBox(height: AppSpace.sm),
                Text(
                  subtitle,
                  textAlign: TextAlign.center,
                  style: AppType.caption.copyWith(
                    color: AppColors.textSecondary,
                    height: 1.6,
                  ),
                ),
                const SizedBox(height: AppSpace.xl),
                WkPrimaryButton(
                  label: actionLabel,
                  icon: Icons.bolt_rounded,
                  onPressed: onAction,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _EmptyCommandCenter extends StatelessWidget {
  const _EmptyCommandCenter({
    required this.machineName,
    required this.prompts,
    required this.onTapQuick,
  });

  final String machineName;
  final List<String> prompts;
  final ValueChanged<String>? onTapQuick;

  @override
  Widget build(BuildContext context) {
    return ListView(
      keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
      padding: const EdgeInsets.all(AppSpace.xl),
      children: [
        const SizedBox(height: AppSpace.xl),
        Container(
          padding: const EdgeInsets.all(AppSpace.lg),
          decoration: BoxDecoration(
            color: AppColors.brandNavy,
            borderRadius: BorderRadius.circular(12),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                '已连上 $machineName',
                style: AppType.title.copyWith(color: Colors.white),
              ),
              const SizedBox(height: 6),
              Text(
                '直接发消息即可驱动本机 Cursor 读写文件、跑命令、调 MCP 工具完成工作。',
                style: AppType.caption.copyWith(
                  color: Colors.white.withValues(alpha: 0.78),
                  height: 1.5,
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: AppSpace.lg),
        Text(
          '快捷指令',
          style: AppType.caption.copyWith(color: AppColors.textSecondary),
        ),
        const SizedBox(height: AppSpace.sm),
        for (final p in prompts)
          Padding(
            padding: const EdgeInsets.only(bottom: AppSpace.sm),
            child: InkWell(
              borderRadius: BorderRadius.circular(AppRadius.lg),
              onTap: onTapQuick == null ? null : () => onTapQuick!(p),
              child: Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: AppSpace.md,
                  vertical: AppSpace.md,
                ),
                decoration: BoxDecoration(
                  color: AppColors.bgSurface,
                  borderRadius: BorderRadius.circular(AppRadius.lg),
                  border: Border.all(color: AppColors.borderDim),
                ),
                child: Row(
                  children: [
                    Expanded(child: Text(p, style: AppType.body)),
                    Icon(
                      Icons.arrow_forward_ios_rounded,
                      size: 14,
                      color: AppColors.textTertiary,
                    ),
                  ],
                ),
              ),
            ),
          ),
      ],
    );
  }
}

class _ComposerBar extends StatelessWidget {
  const _ComposerBar({
    required this.controller,
    required this.focusNode,
    required this.canSend,
    required this.running,
    required this.sending,
    required this.stopping,
    required this.uploading,
    required this.pendingFiles,
    required this.onRemoveFile,
    required this.onPickImage,
    required this.onDismissKeyboard,
    required this.onSend,
    required this.onStop,
  });

  final TextEditingController controller;
  final FocusNode focusNode;
  final bool canSend;
  final bool running;
  final bool sending;
  final bool stopping;
  final bool uploading;
  final List<XiAttachment> pendingFiles;
  final ValueChanged<String> onRemoveFile;
  final VoidCallback onPickImage;
  final VoidCallback onDismissKeyboard;
  final VoidCallback onSend;
  final VoidCallback onStop;

  @override
  Widget build(BuildContext context) {
    final hasText =
        controller.text.trim().isNotEmpty || pendingFiles.isNotEmpty;
    final keyboardVisible = focusNode.hasFocus;
    return DecoratedBox(
      decoration: BoxDecoration(
        color: AppColors.bgSurface,
        border: Border(top: BorderSide(color: AppColors.borderDim, width: 0.5)),
      ),
      child: SafeArea(
        top: false,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(
            AppSpace.md,
            AppSpace.sm,
            AppSpace.md,
            AppSpace.sm,
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (pendingFiles.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.only(bottom: AppSpace.sm),
                  child: Wrap(
                    spacing: 6,
                    runSpacing: 4,
                    children: [
                      for (final f in pendingFiles)
                        Chip(
                          label: Text(f.filename),
                          onDeleted:
                              sending ? null : () => onRemoveFile(f.fileId),
                        ),
                    ],
                  ),
                ),
              Row(
                crossAxisAlignment: CrossAxisAlignment.end,
                children: [
                  if (keyboardVisible)
                    IconButton(
                      tooltip: '收起键盘',
                      icon: Icon(
                        Icons.keyboard_hide_rounded,
                        color: AppColors.textSecondary,
                      ),
                      onPressed: onDismissKeyboard,
                    )
                  else
                    IconButton(
                      tooltip: '发图片给电脑',
                      icon: uploading
                          ? const SizedBox(
                              width: 18,
                              height: 18,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            )
                          : Icon(
                              Icons.image_outlined,
                              color: AppColors.textSecondary,
                            ),
                      onPressed: canSend ? onPickImage : null,
                    ),
                  Expanded(
                    child: TextField(
                      key: const ValueKey('xi-composer-input'),
                      controller: controller,
                      focusNode: focusNode,
                      onTapOutside: (_) => onDismissKeyboard(),
                      minLines: 1,
                      maxLines: 4,
                      textInputAction: TextInputAction.send,
                      onSubmitted: (_) {
                        if (canSend) onSend();
                      },
                      decoration: const InputDecoration(
                        hintText: '告诉电脑上的 Cursor 要做什么…',
                        isDense: true,
                        contentPadding: EdgeInsets.symmetric(
                          horizontal: 12,
                          vertical: 10,
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: AppSpace.sm),
                  if (running)
                    FilledButton.icon(
                      style: FilledButton.styleFrom(
                        backgroundColor: AppColors.danger,
                        padding: const EdgeInsets.symmetric(
                          horizontal: 12,
                          vertical: 10,
                        ),
                      ),
                      onPressed: stopping ? null : onStop,
                      icon: stopping
                          ? const SizedBox(
                              width: 15,
                              height: 15,
                              child: CircularProgressIndicator(
                                strokeWidth: 2,
                                color: Colors.white,
                              ),
                            )
                          : const Icon(Icons.stop_rounded, size: 18),
                      label: Text(stopping ? '停止中' : '停止'),
                    )
                  else
                    FilledButton(
                      key: const ValueKey('xi-send-btn'),
                      style: FilledButton.styleFrom(
                        backgroundColor: AppColors.brand,
                        padding: const EdgeInsets.symmetric(
                          horizontal: 14,
                          vertical: 10,
                        ),
                      ),
                      onPressed: hasText && canSend ? onSend : null,
                      child: sending
                          ? const SizedBox(
                              width: 16,
                              height: 16,
                              child: CircularProgressIndicator(
                                strokeWidth: 2,
                                color: Colors.white,
                              ),
                            )
                          : const Text('发送'),
                    ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _ScreenshotPreviewDialog extends StatelessWidget {
  const _ScreenshotPreviewDialog({required this.bytes});

  final Uint8List bytes;

  @override
  Widget build(BuildContext context) {
    return Dialog(
      insetPadding: const EdgeInsets.all(AppSpace.md),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(
              AppSpace.lg,
              AppSpace.md,
              AppSpace.sm,
              AppSpace.sm,
            ),
            child: Row(
              children: [
                const Expanded(child: Text('电脑当前屏幕', style: AppType.title)),
                IconButton(
                  icon: const Icon(Icons.close_rounded),
                  onPressed: () => Navigator.of(context).pop(),
                ),
              ],
            ),
          ),
          ConstrainedBox(
            constraints: BoxConstraints(
              maxHeight: MediaQuery.of(context).size.height * 0.65,
            ),
            child: InteractiveViewer(
              child: Image.memory(bytes, fit: BoxFit.contain),
            ),
          ),
          const SizedBox(height: AppSpace.md),
        ],
      ),
    );
  }
}
