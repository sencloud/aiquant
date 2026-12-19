import 'dart:async';
import 'dart:io';
import 'dart:typed_data' show BytesBuilder;

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

import '../models/xi.dart';
import '../services/xi_service.dart';

/// 「嘻」全局状态控制器（State + Observer + Facade Pattern）。
///
/// 统一协调电脑绑定、会话切换、SSE 断线重连（按 `lastSeq` 续传）、
/// 附件上传、任务下发与中途取消。
class XiState extends ChangeNotifier {
  XiState(
      {XiGateway? gateway, Future<Directory> Function()? temporaryDirectory})
      : _gateway = gateway ?? HttpXiGateway(),
        _temporaryDirectory = temporaryDirectory ?? getTemporaryDirectory;

  final XiGateway _gateway;
  final Future<Directory> Function() _temporaryDirectory;

  List<XiMachine> _machines = const [];
  List<XiSession> _sessions = const [];
  String? _activeSessionId;
  final Map<String, _Timeline> _timelines = {};
  final Map<String, Uint8List> _fileCache = {};
  final Map<String, Future<Uint8List>> _byteLoads = {};
  final Map<(String, String, int), Future<File>> _downloads = {};
  Future<Directory>? _artifactRoot;
  static const _memoryLimit = 16 << 20;
  int _cacheBytes = 0;

  bool _loading = false;
  bool _syncing = false;
  bool _sending = false;
  bool _uploading = false;
  String? _stoppingTask;
  final Set<(String, String)> _retrying = {};
  String? _error;

  int _generation = 0;
  int _refreshVersion = 0;
  int _configVersion = 0;
  int _streamVersion = 0;
  int _createVersion = 0;
  bool _pageActive = true;
  StreamSubscription<XiEvent>? _sseSub;
  Timer? _reconnectTimer;
  String? _subscribedSessionId;
  bool _disposed = false;

  List<XiMachine> get machines => List.unmodifiable(_machines);
  List<XiSession> get sessions => List.unmodifiable(_sessions);
  bool get loading => _loading;
  bool get sending => _sending;
  bool get uploading => _uploading;
  bool get stopping =>
      _stoppingTask != null && _stoppingTask == activeSession?.activeTaskId;
  bool get pageActive => _pageActive;
  int get generation => _generation;
  bool isCurrent(int generation) =>
      !_disposed && _pageActive && generation == _generation;

  void _checkCurrent(int generation) {
    if (!isCurrent(generation)) throw StateError('页面或会话已切换');
  }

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
      return null;
    }
    return _machines.isNotEmpty ? _machines.first : null;
  }

  List<XiTaskTurn> get turns {
    final id = _activeSessionId;
    if (id == null) return const [];
    return _timelines[id]?.turns ?? const [];
  }

  bool get activeRunning => activeSession?.isRunning ?? false;
  bool get canSend =>
      !_disposed &&
      _pageActive &&
      !_loading &&
      !_syncing &&
      !_sending &&
      !_uploading &&
      !stopping &&
      !activeRunning &&
      hasMachines;

  void clearError() {
    if (_error == null) return;
    _error = null;
    notifyListeners();
  }

  /// 登录后加载电脑与会话列表；如已有电脑但尚无会话则自动创建一个默认会话。
  Future<void> refreshAll() async {
    if (_disposed || !_pageActive) return;
    final version = ++_refreshVersion;
    bool current() => version == _refreshVersion && !_disposed && _pageActive;
    _loading = true;
    _error = null;
    notifyListeners();
    try {
      final results = await Future.wait<dynamic>([
        _gateway.listMachines(),
        _gateway.listSessions(),
      ]);
      if (!current()) return;
      final machines = results[0] as List<XiMachine>;
      var sessions = results[1] as List<XiSession>;

      if (machines.isNotEmpty && sessions.isEmpty) {
        final m = machines.first;
        final created = await _gateway.createSession(
          machineId: m.id,
          workspacePath: m.defaultCwd,
          mode: XiExecMode.agent,
        );
        if (!current()) return;
        sessions = [created];
      }

      _machines = machines;
      _sessions = [
        for (final session in sessions)
          _timelines[session.id]?.reconcile(session) ?? session,
      ];
      final ids = sessions.map((s) => s.id).toSet();
      _timelines.removeWhere((id, _) => !ids.contains(id));
      final id = ids.contains(_activeSessionId)
          ? _activeSessionId
          : sessions.firstOrNull?.id;
      if (id != _activeSessionId) _switchTo(id, refreshing: true);
      _safeNotify();
      if (current() && id != null) await _openSessionStream(id);
    } catch (e) {
      if (current()) _error = e.toString();
    } finally {
      if (current()) {
        _loading = false;
        _safeNotify();
      }
    }
  }

  Future<XiMachine> pairMachine(String code, {String? name}) async {
    final generation = _generation;
    _error = null;
    final m = await _gateway.claimPair(code, name: name);
    _checkCurrent(generation);
    await refreshAll();
    return m;
  }

  Future<void> unbindMachine(String machineId) async {
    final generation = _generation;
    await _gateway.deleteMachine(machineId);
    if (isCurrent(generation)) await refreshAll();
  }

  Future<void> selectSession(String sessionId) async {
    if (!isCurrent(_generation) || !_sessions.any((s) => s.id == sessionId)) {
      return;
    }
    if (_activeSessionId == sessionId && _subscribedSessionId == sessionId) {
      return;
    }
    _switchTo(sessionId);
    _safeNotify();
    await _openSessionStream(sessionId);
  }

  Future<XiSession?> createNewSession({
    String? machineId,
    String? workspacePath,
    XiExecMode mode = XiExecMode.agent,
  }) async {
    if (!isCurrent(_generation) || !hasMachines) return null;
    final version = ++_createVersion;
    final targetMachine = machineId ?? activeMachine?.id;
    if (targetMachine == null) return null;
    final machine = _machines.where((m) => m.id == targetMachine).firstOrNull;
    if (machine == null) return null;
    final created = await _gateway.createSession(
      machineId: machine.id,
      workspacePath: workspacePath ?? machine.defaultCwd,
      mode: mode,
    );
    if (version != _createVersion || _disposed) return null;
    _sessions = [created, ..._sessions.where((s) => s.id != created.id)];
    _switchTo(created.id);
    final generation = _generation;
    _safeNotify();
    await _openSessionStream(created.id);
    return isCurrent(generation) ? created : null;
  }

  Future<void> deleteSession(String sessionId) async {
    final generation = _generation;
    await _gateway.deleteSession(sessionId);
    if (!isCurrent(generation)) return;
    _invalidateRefresh();
    _sessions = _sessions.where((s) => s.id != sessionId).toList();
    _timelines.remove(sessionId);
    if (_activeSessionId == sessionId) {
      final next = _sessions.firstOrNull?.id;
      _switchTo(next);
      _safeNotify();
      if (next != null) await _openSessionStream(next);
      return;
    }
    _safeNotify();
  }

  Future<void> updateActiveConfig({
    String? workspacePath,
    String? model,
    XiExecMode? mode,
  }) async {
    final s = activeSession;
    if (s == null || !isCurrent(_generation)) return;
    final version = ++_configVersion;
    final updated = await _gateway.updateSession(
      s.id,
      workspacePath: workspacePath,
      model: model,
      mode: mode,
    );
    if (version != _configVersion || updated.id != s.id || _disposed) return;
    final current = activeSession!;
    _replaceSession(updated.copyWith(
      status: current.status,
      activeTaskId: current.activeTaskId,
    ));
    _safeNotify();
  }

  Future<void> sendPrompt(
    String prompt, {
    XiExecMode? overrideMode,
    List<String> fileIds = const [],
  }) async {
    final text = prompt.trim();
    if (!canSend || (text.isEmpty && fileIds.isEmpty)) return;
    var generation = _generation;
    _sending = true;
    _error = null;
    _safeNotify();
    try {
      var s = activeSession;
      if (s == null) {
        s = await createNewSession();
        if (s == null || activeSession?.id != s.id || !canSend) return;
        generation = _generation;
        _sending = true;
        _safeNotify();
      }
      final timeline = _timelines.putIfAbsent(s.id, _Timeline.new);
      final start = timeline.latestStart;
      final taskId = await _gateway.dispatchTask(
        s.id,
        prompt: text,
        mode: overrideMode ?? s.mode,
        model: s.model,
        fileIds: fileIds,
      );
      if (!isCurrent(generation)) return;
      if (taskId.isEmpty) throw Exception('派发任务未返回任务 ID');
      // SSE 可能已把本轮完整推完，甚至已经开始下一轮。
      if (timeline.latestStart == start || timeline.latestStart == taskId) {
        final current = activeSession!;
        _replaceSession(timeline.reconcile(current.copyWith(
          status: 'running',
          activeTaskId: taskId,
          mode: overrideMode ?? current.mode,
        )));
      }
      if (_subscribedSessionId != s.id) {
        await _openSessionStream(s.id);
      }
    } catch (e) {
      if (!isCurrent(generation)) return;
      _error = e.toString();
      rethrow;
    } finally {
      if (isCurrent(generation)) {
        _sending = false;
        _safeNotify();
      }
    }
  }

  Future<void> stopActiveTask({String? expectedTaskId}) async {
    final s = activeSession;
    if (!isCurrent(_generation) || s == null || !s.isRunning || stopping) {
      return;
    }
    final taskId = s.activeTaskId;
    if (taskId.isEmpty || (expectedTaskId != null && expectedTaskId != taskId)) {
      return;
    }
    final generation = _generation;
    _stoppingTask = taskId;
    final afterSeq = _timelines[s.id]?.cursor ?? 0;
    _safeNotify();
    try {
      XiEvent? event;
      final gateway = _gateway;
      if (gateway is XiCancelGateway) {
        event =
            (await (gateway as XiCancelGateway).cancelWithResult(s.id, taskId))
                .event;
      } else {
        await gateway.cancelTask(s.id, taskId: taskId);
      }
      if (!isCurrent(generation)) return;
      final timeline = _timelines.putIfAbsent(s.id, _Timeline.new);
      if (event != null &&
          event.isTerminal &&
          event.taskId == taskId &&
          event.sessionId == s.id &&
          event.seq > 0) {
        // HTTP 回包不是有序流，不能用它推进续传游标。
        timeline.add(event, ordered: false);
      } else {
        timeline.stopLocally(taskId);
      }
      _replaceSession(timeline.reconcile(activeSession!));
      // 旧服务也立即解除转圈，增量历史只负责补齐权威结果。
      unawaited(_catchUp(s.id, _streamVersion, afterSeq: afterSeq));
    } catch (_) {
      if (isCurrent(generation) && activeSession?.activeTaskId == taskId) {
        rethrow;
      }
    } finally {
      if (isCurrent(generation) && _stoppingTask == taskId) {
        _stoppingTask = null;
        _safeNotify();
      }
    }
  }

  Future<XiDirListing> browseRemoteDir(String machineId, {String? path}) async {
    final generation = _generation;
    final res = await _gateway.callMachineRpc(
      machineId,
      'list_dir',
      params: {if (path != null && path.isNotEmpty) 'path': path},
    );
    _checkCurrent(generation);
    return XiDirListing.fromJson(res);
  }

  /// 一键请求电脑截屏并拿到预览字节。
  Future<Uint8List> captureRemoteScreenshot() async {
    final generation = _generation;
    final m = activeMachine;
    if (m == null) throw Exception('尚未绑定电脑');
    final res = await _gateway.callMachineRpc(
      m.id,
      'screenshot',
      params: {if (_activeSessionId != null) 'session_id': _activeSessionId},
    );
    _checkCurrent(generation);
    final fileMap = res['file'] as Map? ?? const {};
    final fileId = (fileMap['id'] ?? '').toString();
    if (fileId.isEmpty) throw Exception('截屏返回缺少文件 ID');
    return loadFileBytes(fileId);
  }

  Future<XiAttachment> uploadAttachment(
      String filename, Uint8List bytes) async {
    if (!canSend) throw Exception('当前无法上传附件');
    var generation = _generation;
    _uploading = true;
    _safeNotify();
    try {
      var s = activeSession;
      if (s == null) {
        s = await createNewSession();
        if (s == null || activeSession?.id != s.id || !canSend) {
          throw Exception('无法创建会话');
        }
        generation = _generation;
        _uploading = true;
        _safeNotify();
      }
      final attachment = await _gateway.uploadFile(
        sessionId: s.id,
        filename: filename,
        bytes: bytes,
      );
      _checkCurrent(generation);
      if (attachment.failed) throw Exception('上传未返回文件 ID');
      return attachment;
    } finally {
      if (isCurrent(generation)) {
        _uploading = false;
        _safeNotify();
      }
    }
  }

  Future<void> retryArtifact(String taskId, XiAttachment artifact) async {
    final s = activeSession;
    final timeline = _timelines[s?.id];
    final generation = _generation;
    final key = (taskId, artifact.retryId);
    if (s == null ||
        timeline == null ||
        !artifact.canRetry ||
        !isCurrent(generation) ||
        !timeline.hasFailure(taskId, artifact.retryId) ||
        !_retrying.add(key)) {
      return;
    }
    try {
      final result = await _gateway.callMachineRpc(
        s.machineId,
        'retry_artifact',
        params: {
          'retry_id': artifact.retryId,
          'session_id': s.id,
          'task_id': taskId
        },
      );
      if (!isCurrent(generation)) return;
      final file = result['file'];
      if (file is! Map || (file['id'] ?? '').toString().trim().isEmpty) {
        throw Exception('重传未返回文件 ID');
      }
      timeline.replaceFailure(
          taskId, artifact.retryId, Map<String, dynamic>.from(file));
      _safeNotify();
    } finally {
      if (isCurrent(generation)) _retrying.remove(key);
    }
  }

  Stream<Uint8List> _chunks(String fileId) {
    if (!RegExp(r'^[a-zA-Z0-9_-]+$').hasMatch(fileId)) {
      throw Exception('文件 ID 无效');
    }
    final gateway = _gateway;
    if (gateway is XiFileStreamGateway) {
      return (gateway as XiFileStreamGateway).downloadFileStream(fileId);
    }
    return Stream.fromFuture(gateway.downloadFileBytes(fileId));
  }

  Future<Uint8List> loadFileBytes(String fileId) async {
    _checkCurrent(_generation);
    final cached = _fileCache.remove(fileId);
    if (cached != null) {
      _fileCache[fileId] = cached;
      return cached;
    }
    final generation = _generation;
    return _byteLoads.putIfAbsent(fileId, () async {
      try {
        final buffer = BytesBuilder(copy: false);
        await for (final chunk in _chunks(fileId)) {
          _checkCurrent(generation);
          if (buffer.length + chunk.length > 20 << 20) throw Exception('图片过大');
          buffer.add(chunk);
        }
        _checkCurrent(generation);
        final bytes = buffer.takeBytes();
        if (bytes.isEmpty) throw Exception('下载文件为空');
        if (bytes.length <= _memoryLimit) {
          while (_cacheBytes + bytes.length > _memoryLimit ||
              _fileCache.length >= 32) {
            _cacheBytes -= _fileCache.remove(_fileCache.keys.first)!.length;
          }
          _fileCache[fileId] = bytes;
          _cacheBytes += bytes.length;
        }
        return bytes;
      } finally {
        if (isCurrent(generation)) _byteLoads.remove(fileId);
      }
    });
  }

  /// 同一页面内复用下载；缓存目录按登录/会话隔离，路径不接受外部目录段。
  Future<File> downloadArtifactToTempFile(XiAttachment artifact) async {
    final generation = _generation;
    _checkCurrent(generation);
    if (artifact.failed ||
        !RegExp(r'^[a-zA-Z0-9_-]+$').hasMatch(artifact.fileId)) {
      throw Exception('文件不可用');
    }
    final name = artifact.filename
        .replaceAll(RegExp(r'[\x00-\x1f/\\:*?"<>|]'), '_')
        .trim()
        .replaceFirst(RegExp(r'[. ]+$'), '');
    final safeName = name.isEmpty ? 'document.bin' : name;
    final key = (artifact.fileId, safeName, artifact.sizeBytes);
    return _downloads.putIfAbsent(key, () async {
      try {
        return await _download(artifact, safeName, generation);
      } finally {
        if (isCurrent(generation)) _downloads.remove(key);
      }
    });
  }

  Future<File> _download(
      XiAttachment artifact, String name, int generation) async {
    // Android FileProvider 仅导出 cache/xi_artifacts/ 下的文件。
    final root =
        await (_artifactRoot ??= _temporaryDirectory().then((dir) async {
      final root = Directory('${dir.path}/xi_artifacts');
      await root.create(recursive: true);
      return root.createTemp('session_');
    }));
    _checkCurrent(generation);
    final dir = Directory('${root.path}/${artifact.fileId}');
    await dir.create(recursive: true);
    final target = File('${dir.path}/$name');
    bool valid(int n) =>
        n > 0 && (artifact.sizeBytes == 0 || n == artifact.sizeBytes);
    if (await target.exists()) {
      if (valid(await target.length())) {
        _checkCurrent(generation);
        return target;
      }
      await target.delete();
    }
    _checkCurrent(generation);
    final staging = await dir.createTemp('.part_');
    final partial = File('${staging.path}/download');
    try {
      _checkCurrent(generation);
      var length = 0;
      final chunks = _chunks(artifact.fileId).map((chunk) {
        _checkCurrent(generation);
        length += chunk.length;
        if (artifact.sizeBytes > 0 && length > artifact.sizeBytes) {
          throw Exception('下载文件超过预期大小');
        }
        return chunk;
      });
      final sink = partial.openWrite();
      try {
        await sink.addStream(chunks);
        await sink.flush();
      } finally {
        await sink.close();
      }
      if (!valid(await partial.length())) throw Exception('文件不完整，请重新下载');
      _checkCurrent(generation);
      await partial.rename(target.path);
      _checkCurrent(generation);
      return target;
    } finally {
      await _removeDirectory(staging);
    }
  }

  static Future<void> _removeDirectory(Directory dir) async {
    try {
      await dir.delete(recursive: true);
    } on FileSystemException {
      // 系统已回收临时目录或原生查看器仍在使用它。
    }
  }

  void _invalidateRefresh() {
    ++_refreshVersion;
    _loading = false;
  }

  void _switchTo(String? id, {bool refreshing = false}) {
    _stopStream();
    ++_generation;
    ++_configVersion;
    ++_createVersion;
    if (!refreshing) _invalidateRefresh();
    _activeSessionId = id;
    _sending = _uploading = false;
    _stoppingTask = null;
    _retrying.clear();
    _error = null;
    _byteLoads.clear();
    _downloads.clear();
    final root = _artifactRoot;
    _artifactRoot = null;
    if (root != null) {
      unawaited(root.then(_removeDirectory, onError: (Object _) {}));
    }
  }

  void setPageActive(bool active, {bool refresh = true}) {
    if (_disposed || _pageActive == active) return;
    _pageActive = active;
    _switchTo(_activeSessionId);
    if (active && refresh) {
      unawaited(refreshAll());
    } else {
      _safeNotify();
    }
  }

  /// 登出时清空本地内存态与长连接。
  void resetOnLogout() {
    _switchTo(null);
    _machines = const [];
    _sessions = const [];
    _timelines.clear();
    _fileCache.clear();
    _cacheBytes = 0;
    _safeNotify();
  }

  bool _currentStream(String id, int version) =>
      !_disposed &&
      _pageActive &&
      _activeSessionId == id &&
      _streamVersion == version;

  Future<void> _catchUp(String id, int version, {int? afterSeq}) async {
    final timeline = _timelines.putIfAbsent(id, _Timeline.new);
    var cursor = afterSeq ?? timeline.cursor;
    try {
      while (_currentStream(id, version)) {
        final page = await _gateway.listHistory(id, afterSeq: cursor);
        if (!_currentStream(id, version)) return;
        final previous = cursor;
        for (final ev in page) {
          if (ev.sessionId != id || ev.seq <= previous) continue;
          timeline.add(ev);
          if (ev.seq > cursor) cursor = ev.seq;
        }
        _replaceSession(timeline.reconcile(activeSession!));
        if (page.length < 500 || cursor == previous) break;
      }
      if (_currentStream(id, version)) _safeNotify();
    } catch (_) {
      // SSE 从最后成功的一页继续，补拉失败不回滚已确认的终态。
    }
  }

  Future<void> _openSessionStream(String sessionId) async {
    if (!isCurrent(_generation) || _activeSessionId != sessionId) return;
    _stopStream();
    final version = _streamVersion;
    _subscribedSessionId = sessionId;
    _syncing = true;
    await _catchUp(sessionId, version);
    if (!_currentStream(sessionId, version)) return;
    _syncing = false;
    final timeline = _timelines[sessionId]!;
    void reconnect() {
      if (!_currentStream(sessionId, version)) return;
      _stopStream();
      final next = _streamVersion;
      _reconnectTimer = Timer(const Duration(seconds: 3), () {
        if (_currentStream(sessionId, next)) {
          unawaited(_openSessionStream(sessionId));
        }
      });
    }

    try {
      _sseSub =
          _gateway.subscribeEvents(sessionId, afterSeq: timeline.cursor).listen(
        (ev) {
          if (!_currentStream(sessionId, version) ||
              ev.sessionId != sessionId ||
              !timeline.add(ev)) {
            return;
          }
          _replaceSession(timeline.reconcile(activeSession!));
          _safeNotify();
        },
        onError: (Object _) => reconnect(),
        onDone: reconnect,
        cancelOnError: true,
      );
    } catch (_) {
      reconnect();
    }
    _safeNotify();
  }

  void _stopStream() {
    ++_streamVersion;
    _syncing = false;
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    unawaited(_sseSub?.cancel());
    _sseSub = null;
    _subscribedSessionId = null;
  }

  void _replaceSession(XiSession updated) {
    if (identical(activeSession, updated)) return;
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
    resetOnLogout();
    super.dispose();
  }
}

/// seq 在所有会话中全局递增，不能假设相邻。HTTP 终态可先显示，但只由
/// 历史/SSE 推进 cursor；后到的小 seq 仍须插入正确位置。
class _Timeline {
  final _events = <XiEvent>[];
  final _started = <String>{};
  final _terminal = <String, XiEvent>{};
  final _localStops = <String>{};
  XiEvent? _latest;
  int cursor = 0;
  String? get latestStart => _latest?.taskId;
  List<XiTaskTurn>? _projected;
  List<XiTaskTurn> get turns => _projected ??= List.unmodifiable(
        XiTimelineProjector.project(_events, locallyStopped: _localStops),
      );

  bool add(XiEvent event, {bool ordered = true}) {
    if (event.seq <= 0) return false;
    if (ordered && event.seq > cursor) cursor = event.seq;
    var lo = 0;
    var hi = _events.length;
    while (lo < hi) {
      final mid = (lo + hi) ~/ 2;
      if (_events[mid].seq < event.seq) {
        lo = mid + 1;
      } else {
        hi = mid;
      }
    }
    if (lo < _events.length && _events[lo].seq == event.seq) return false;
    _events.insert(lo, event);
    _projected = null;
    if (event.taskId.isEmpty) return true;
    if (event.kind == 'user_msg') {
      _started.add(event.taskId);
      if (event.seq > (_latest?.seq ?? 0)) _latest = event;
    } else if (event.isTerminal) {
      _localStops.remove(event.taskId);
      final existing = _terminal[event.taskId];
      if (existing == null || event.seq < existing.seq) {
        _terminal[event.taskId] = event;
      }
    }
    return true;
  }

  void stopLocally(String taskId) {
    if (!_terminal.containsKey(taskId)) _localStops.add(taskId);
    _projected = null;
  }

  XiSession reconcile(XiSession session) {
    var id = session.activeTaskId;
    // 快照/派发已指向新任务而历史还未追上时，旧轮次不可释放新任务的锁。
    if (id.isEmpty || _started.contains(id)) id = latestStart ?? id;
    if (id.isEmpty) return session;
    final terminal = _terminal[id];
    final finished = terminal != null || _localStops.contains(id);
    final status = !finished
        ? 'running'
        : terminal?.kind == 'task_error'
            ? 'error'
            : 'idle';
    final active = finished ? '' : id;
    if (session.status == status && session.activeTaskId == active) {
      return session;
    }
    return session.copyWith(status: status, activeTaskId: active);
  }

  int _failureIndex(String taskId, String retryId) => _events.indexWhere(
        (e) =>
            e.kind == 'artifact' &&
            e.taskId == taskId &&
            e.data['retry_id'] == retryId &&
            XiAttachment.fromJson(e.data).failed,
      );

  bool hasFailure(String taskId, String retryId) =>
      _failureIndex(taskId, retryId) >= 0;

  void replaceFailure(
      String taskId, String retryId, Map<String, dynamic> file) {
    final index = _failureIndex(taskId, retryId);
    if (index < 0) return;
    final old = _events[index];
    _events[index] = XiEvent(
      seq: old.seq,
      sessionId: old.sessionId,
      taskId: taskId,
      kind: old.kind,
      data: file,
      createdAt: old.createdAt,
    );
    _projected = null;
  }
}
