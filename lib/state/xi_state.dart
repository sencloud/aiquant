import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

import '../models/xi.dart';
import '../services/xi_service.dart';

/// 「嘻」全局状态控制器（State + Observer + Facade Pattern）。
///
/// 统一协调电脑绑定、会话切换、SSE 断线重连（按 `lastSeq` 续传）、
/// 附件上传、任务下发与中途取消。
class XiState extends ChangeNotifier {
  XiState({XiGateway? gateway}) : _gateway = gateway ?? HttpXiGateway();

  final XiGateway _gateway;

  List<XiMachine> _machines = const [];
  List<XiSession> _sessions = const [];
  String? _activeSessionId;
  final Map<String, List<XiEvent>> _eventsBySession = {};
  final Map<String, Uint8List> _fileCache = {};

  bool _loading = false;
  bool _sending = false;
  String? _error;

  StreamSubscription<XiEvent>? _sseSub;
  Timer? _reconnectTimer;
  String? _subscribedSessionId;
  bool _disposed = false;

  List<XiMachine> get machines => List.unmodifiable(_machines);
  List<XiSession> get sessions => List.unmodifiable(_sessions);
  bool get loading => _loading;
  bool get sending => _sending;
  String? get error => _error;
  bool get hasMachines => _machines.isNotEmpty;

  XiSession? get activeSession {
    if (_activeSessionId == null) return null;
    for (final s in _sessions) {
      if (s.id == _activeSessionId) return s;
    }
    return null;
  }

  XiMachine? get activeMachine {
    final s = activeSession;
    if (s != null) {
      for (final m in _machines) {
        if (m.id == s.machineId) return m;
      }
    }
    return _machines.isNotEmpty ? _machines.first : null;
  }

  List<XiTaskTurn> get turns {
    final id = _activeSessionId;
    if (id == null) return const [];
    final raw = _eventsBySession[id] ?? const [];
    return XiTimelineProjector.project(raw);
  }

  bool get activeRunning {
    final s = activeSession;
    if (s == null) return false;
    if (s.isRunning) return true;
    final list = turns;
    return list.isNotEmpty && list.last.isRunning;
  }

  void clearError() {
    if (_error == null) return;
    _error = null;
    notifyListeners();
  }

  /// 登录后加载电脑与会话列表；如已有电脑但尚无会话则自动创建一个默认会话。
  Future<void> refreshAll() async {
    _loading = true;
    _error = null;
    notifyListeners();
    try {
      final results = await Future.wait<dynamic>([
        _gateway.listMachines(),
        _gateway.listSessions(),
      ]);
      _machines = results[0] as List<XiMachine>;
      _sessions = results[1] as List<XiSession>;

      if (_machines.isNotEmpty && _sessions.isEmpty) {
        final m = _machines.first;
        final created = await _gateway.createSession(
          machineId: m.id,
          workspacePath: m.defaultCwd,
          mode: XiExecMode.agent,
        );
        _sessions = [created];
      }

      if (_activeSessionId == null ||
          !_sessions.any((s) => s.id == _activeSessionId)) {
        _activeSessionId = _sessions.isNotEmpty ? _sessions.first.id : null;
      }

      if (_activeSessionId != null) {
        await _openSessionStream(_activeSessionId!);
      } else {
        _stopStream();
      }
    } catch (e) {
      _error = e.toString();
    } finally {
      _loading = false;
      _safeNotify();
    }
  }

  Future<XiMachine> pairMachine(String code, {String? name}) async {
    _error = null;
    final m = await _gateway.claimPair(code, name: name);
    await refreshAll();
    return m;
  }

  Future<void> unbindMachine(String machineId) async {
    await _gateway.deleteMachine(machineId);
    await refreshAll();
  }

  Future<void> selectSession(String sessionId) async {
    if (_activeSessionId == sessionId && _subscribedSessionId == sessionId) {
      return;
    }
    _activeSessionId = sessionId;
    _safeNotify();
    await _openSessionStream(sessionId);
  }

  Future<XiSession?> createNewSession({
    String? machineId,
    String? workspacePath,
    XiExecMode mode = XiExecMode.agent,
  }) async {
    final targetMachine = machineId ?? activeMachine?.id;
    if (targetMachine == null) return null;
    final machine = _machines.firstWhere(
      (m) => m.id == targetMachine,
      orElse: () => _machines.first,
    );
    final created = await _gateway.createSession(
      machineId: machine.id,
      workspacePath: workspacePath ?? machine.defaultCwd,
      mode: mode,
    );
    _sessions = [created, ..._sessions];
    _activeSessionId = created.id;
    _eventsBySession[created.id] = [];
    _safeNotify();
    await _openSessionStream(created.id);
    return created;
  }

  Future<void> deleteSession(String sessionId) async {
    await _gateway.deleteSession(sessionId);
    _sessions = _sessions.where((s) => s.id != sessionId).toList();
    _eventsBySession.remove(sessionId);
    if (_activeSessionId == sessionId) {
      _activeSessionId = _sessions.isNotEmpty ? _sessions.first.id : null;
      if (_activeSessionId != null) {
        await _openSessionStream(_activeSessionId!);
      } else {
        _stopStream();
      }
    }
    _safeNotify();
  }

  Future<void> updateActiveConfig({
    String? workspacePath,
    String? model,
    XiExecMode? mode,
  }) async {
    final s = activeSession;
    if (s == null) return;
    final updated = await _gateway.updateSession(
      s.id,
      workspacePath: workspacePath,
      model: model,
      mode: mode,
    );
    _replaceSession(updated);
    _safeNotify();
  }

  Future<void> sendPrompt(
    String prompt, {
    XiExecMode? overrideMode,
    List<String> fileIds = const [],
  }) async {
    final text = prompt.trim();
    if (text.isEmpty && fileIds.isEmpty) return;

    var s = activeSession;
    if (s == null) {
      s = await createNewSession();
      if (s == null) return;
    }

    _sending = true;
    _error = null;
    _safeNotify();
    try {
      final taskId = await _gateway.dispatchTask(
        s.id,
        prompt: text,
        mode: overrideMode ?? s.mode,
        model: s.model,
        fileIds: fileIds,
      );
      _replaceSession(s.copyWith(
        status: 'running',
        activeTaskId: taskId,
        mode: overrideMode ?? s.mode,
      ));
      // 确保 SSE 正在监听该会话
      if (_subscribedSessionId != s.id) {
        await _openSessionStream(s.id);
      }
    } catch (e) {
      _error = e.toString();
      rethrow;
    } finally {
      _sending = false;
      _safeNotify();
    }
  }

  Future<void> stopActiveTask() async {
    final s = activeSession;
    if (s == null) return;
    final runningTurnId =
        turns.isNotEmpty && turns.last.isRunning ? turns.last.taskId : '';
    final targetTaskId =
        s.activeTaskId.isNotEmpty ? s.activeTaskId : runningTurnId;

    await _gateway.cancelTask(s.id, taskId: targetTaskId);

    // 后端已同步落库 task_cancelled 并释放会话锁；此处立即拉一次增量历史确保 UI 瞬时解除转圈。
    _replaceSession(s.copyWith(status: 'idle', activeTaskId: ''));
    try {
      final existing = _eventsBySession.putIfAbsent(s.id, () => []);
      final afterSeq = existing.isEmpty ? 0 : existing.last.seq;
      final delta = await _gateway.listHistory(s.id, afterSeq: afterSeq);
      for (final ev in delta) {
        _ingestEvent(s.id, ev);
      }
    } catch (_) {
      // 忽略补拉异常，SSE 会继续同步
    }
    _safeNotify();
  }

  Future<XiDirListing> browseRemoteDir(String machineId, {String? path}) async {
    final res = await _gateway.callMachineRpc(
      machineId,
      'list_dir',
      params: {if (path != null && path.isNotEmpty) 'path': path},
    );
    return XiDirListing.fromJson(res);
  }

  /// 一键请求电脑截屏并拿到预览字节。
  Future<Uint8List> captureRemoteScreenshot() async {
    final m = activeMachine;
    if (m == null) throw Exception('尚未绑定电脑');
    final res = await _gateway.callMachineRpc(
      m.id,
      'screenshot',
      params: {if (_activeSessionId != null) 'session_id': _activeSessionId},
    );
    final fileMap = res['file'] as Map? ?? const {};
    final fileId = (fileMap['id'] ?? '').toString();
    if (fileId.isEmpty) throw Exception('截屏返回缺少文件 ID');
    return loadFileBytes(fileId);
  }

  Future<XiAttachment> uploadAttachment(String filename, Uint8List bytes) async {
    var s = activeSession;
    s ??= await createNewSession();
    if (s == null) throw Exception('尚未绑定电脑');
    return _gateway.uploadFile(
      sessionId: s.id,
      filename: filename,
      bytes: bytes,
    );
  }

  Future<Uint8List> loadFileBytes(String fileId) async {
    final cached = _fileCache[fileId];
    if (cached != null) return cached;
    final bytes = await _gateway.downloadFileBytes(fileId);
    _fileCache[fileId] = bytes;
    return bytes;
  }

  /// 下载文档/产物到本地临时缓存目录并保留原始文件名，供原生预览器与系统分享直接打开。
  Future<File> downloadArtifactToTempFile(XiAttachment artifact) async {
    final baseDir = await getTemporaryDirectory();
    final safeName = artifact.filename
        .replaceAll(RegExp(r'[/\\:*?"<>|]'), '_')
        .trim();
    final dir = Directory('${baseDir.path}/xi_artifacts/${artifact.fileId}');
    if (!await dir.exists()) {
      await dir.create(recursive: true);
    }
    final target = File('${dir.path}/${safeName.isEmpty ? 'document.bin' : safeName}');
    if (await target.exists() && await target.length() > 0) {
      return target;
    }
    final bytes = await loadFileBytes(artifact.fileId);
    await target.writeAsBytes(bytes, flush: true);
    return target;
  }

  /// 登出时清空本地内存态与长连接。
  void resetOnLogout() {
    _stopStream();
    _machines = const [];
    _sessions = const [];
    _activeSessionId = null;
    _eventsBySession.clear();
    _fileCache.clear();
    _error = null;
    _safeNotify();
  }

  Future<void> _openSessionStream(String sessionId) async {
    _stopStream();
    _subscribedSessionId = sessionId;

    final existing = _eventsBySession.putIfAbsent(sessionId, () => []);
    final afterSeq = existing.isEmpty ? 0 : existing.last.seq;

    try {
      final history = await _gateway.listHistory(sessionId, afterSeq: afterSeq);
      for (final ev in history) {
        _ingestEvent(sessionId, ev);
      }
      _safeNotify();
    } catch (_) {
      // 交由 SSE 直接补拉
    }

    final resumeSeq = existing.isEmpty ? 0 : existing.last.seq;
    _sseSub = _gateway.subscribeEvents(sessionId, afterSeq: resumeSeq).listen(
      (ev) {
        _ingestEvent(sessionId, ev);
        _safeNotify();
      },
      onError: (_) => _scheduleReconnect(sessionId),
      onDone: () => _scheduleReconnect(sessionId),
    );
  }

  void _ingestEvent(String sessionId, XiEvent ev) {
    final list = _eventsBySession.putIfAbsent(sessionId, () => []);
    if (list.isNotEmpty && ev.seq <= list.last.seq) return;
    list.add(ev);

    // 根据终态事件即时更新本地会话状态，避免多等一次轮询。
    final idx = _sessions.indexWhere((s) => s.id == sessionId);
    if (idx >= 0) {
      if (ev.kind == 'task_done' || ev.kind == 'task_cancelled') {
        _sessions[idx] = _sessions[idx].copyWith(status: 'idle', activeTaskId: '');
      } else if (ev.kind == 'task_error') {
        _sessions[idx] = _sessions[idx].copyWith(status: 'error', activeTaskId: '');
      }
    }
  }

  void _scheduleReconnect(String sessionId) {
    if (_disposed || _activeSessionId != sessionId) return;
    _reconnectTimer?.cancel();
    _reconnectTimer = Timer(const Duration(seconds: 3), () {
      if (!_disposed && _activeSessionId == sessionId) {
        unawaited(_openSessionStream(sessionId));
      }
    });
  }

  void _stopStream() {
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    _sseSub?.cancel();
    _sseSub = null;
    _subscribedSessionId = null;
  }

  void _replaceSession(XiSession updated) {
    _sessions = [
      for (final s in _sessions) s.id == updated.id ? updated : s,
    ];
  }

  void _safeNotify() {
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _stopStream();
    super.dispose();
  }
}
