/// 「嘻」远程超级 Agent 领域模型与事件流归约器（Reducer / Projection Pattern）。
///
/// 后端将每个会话的所有过程以追加日志 `XiEvent(seq, kind, data)` 持久化。
/// 前端通过纯函数 [XiTimelineProjector.project] 把事件流折叠为可渲染的
/// [XiTaskTurn] 列表，使历史回放、断线续传与实时流式更新共用同一条逻辑。
library;

enum XiExecMode {
  agent('agent', '全权执行', '可自动读写文件、跑命令与调用 MCP'),
  plan('plan', '先规划方案', '只分析并输出方案，确认后再动手'),
  ask('ask', '只读问答', '只回答问题，不修改任何文件');

  const XiExecMode(this.wire, this.label, this.description);

  final String wire;
  final String label;
  final String description;

  static XiExecMode parse(String? raw) {
    for (final m in values) {
      if (m.wire == raw) return m;
    }
    return XiExecMode.agent;
  }
}

class XiMachine {
  const XiMachine({
    required this.id,
    required this.name,
    required this.os,
    required this.arch,
    required this.defaultCwd,
    required this.workspaces,
    required this.models,
    required this.agentVersion,
    required this.paused,
    required this.online,
    required this.lastSeenAt,
  });

  final String id;
  final String name;
  final String os;
  final String arch;
  final String defaultCwd;
  final List<String> workspaces;
  final List<String> models;
  final String agentVersion;
  final bool paused;
  final bool online;
  final int lastSeenAt;

  factory XiMachine.fromJson(Map<String, dynamic> j) => XiMachine(
        id: (j['id'] ?? '').toString(),
        name: (j['name'] ?? '我的电脑').toString(),
        os: (j['os'] ?? '').toString(),
        arch: (j['arch'] ?? '').toString(),
        defaultCwd: (j['default_cwd'] ?? '').toString(),
        workspaces: (j['workspaces'] as List? ?? const [])
            .map((e) => e.toString())
            .toList(),
        models: (j['models'] as List? ?? const [])
            .map((e) => e.toString())
            .toList(),
        agentVersion: (j['agent_version'] ?? '').toString(),
        paused: j['paused'] == true,
        online: j['online'] == true,
        lastSeenAt: (j['last_seen_at'] as num?)?.toInt() ?? 0,
      );
}

class XiSession {
  const XiSession({
    required this.id,
    required this.machineId,
    required this.machineName,
    required this.machineOnline,
    required this.title,
    required this.workspacePath,
    required this.engine,
    required this.model,
    required this.mode,
    required this.status,
    required this.activeTaskId,
    required this.updatedAt,
  });

  final String id;
  final String machineId;
  final String machineName;
  final bool machineOnline;
  final String title;
  final String workspacePath;
  final String engine;
  final String model;
  final XiExecMode mode;
  final String status; // idle | running | error
  final String activeTaskId;
  final int updatedAt;

  bool get isRunning => status == 'running';

  XiSession copyWith({
    String? title,
    String? workspacePath,
    String? model,
    XiExecMode? mode,
    String? status,
    String? activeTaskId,
    bool? machineOnline,
  }) =>
      XiSession(
        id: id,
        machineId: machineId,
        machineName: machineName,
        machineOnline: machineOnline ?? this.machineOnline,
        title: title ?? this.title,
        workspacePath: workspacePath ?? this.workspacePath,
        engine: engine,
        model: model ?? this.model,
        mode: mode ?? this.mode,
        status: status ?? this.status,
        activeTaskId: activeTaskId ?? this.activeTaskId,
        updatedAt: updatedAt,
      );

  factory XiSession.fromJson(Map<String, dynamic> j) => XiSession(
        id: (j['id'] ?? '').toString(),
        machineId: (j['machine_id'] ?? '').toString(),
        machineName: (j['machine_name'] ?? '').toString(),
        machineOnline: j['machine_online'] == true,
        title: (j['title'] ?? '新任务').toString(),
        workspacePath: (j['workspace_path'] ?? '').toString(),
        engine: (j['engine'] ?? 'cursor').toString(),
        model: (j['model'] ?? 'auto').toString(),
        mode: XiExecMode.parse(j['mode']?.toString()),
        status: (j['status'] ?? 'idle').toString(),
        activeTaskId: (j['active_task_id'] ?? '').toString(),
        updatedAt: (j['updated_at'] as num?)?.toInt() ?? 0,
      );
}

class XiAttachment {
  const XiAttachment({
    required this.fileId,
    required this.filename,
    required this.mimeType,
    required this.sizeBytes,
    this.deliveryError = '',
    this.retryId = '',
  });

  final String fileId;
  final String filename;
  final String mimeType;
  final int sizeBytes;
  final String deliveryError;
  final String retryId;

  bool get isImage => mimeType.startsWith('image/');
  bool get failed => fileId.isEmpty || deliveryError.isNotEmpty;
  bool get canRetry => failed && retryId.isNotEmpty;

  factory XiAttachment.fromJson(Map<String, dynamic> j) => XiAttachment(
        fileId: (j['file_id'] ?? j['id'] ?? '').toString(),
        filename: (j['filename'] ?? 'file').toString(),
        mimeType: (j['mime_type'] ?? 'application/octet-stream').toString(),
        sizeBytes: (j['size_bytes'] as num?)?.toInt() ?? 0,
        deliveryError: (j['delivery_error'] ?? '').toString().trim(),
        retryId: (j['retry_id'] ?? '').toString().trim(),
      );
}

class XiEvent {
  const XiEvent({
    required this.seq,
    required this.sessionId,
    required this.taskId,
    required this.kind,
    required this.data,
    required this.createdAt,
  });

  final int seq;
  final String sessionId;
  final String taskId;
  final String kind;
  final Map<String, dynamic> data;
  final int createdAt;

  bool get isTerminal =>
      kind == 'task_done' || kind == 'task_error' || kind == 'task_cancelled';

  factory XiEvent.fromJson(Map<String, dynamic> j) {
    final rawData = j['data'];
    return XiEvent(
      seq: (j['seq'] as num?)?.toInt() ?? 0,
      sessionId: (j['session_id'] ?? '').toString(),
      taskId: (j['task_id'] ?? '').toString(),
      kind: (j['kind'] ?? '').toString(),
      data: rawData is Map<String, dynamic>
          ? rawData
          : rawData is Map
              ? Map<String, dynamic>.from(rawData)
              : const <String, dynamic>{},
      createdAt: (j['created_at'] as num?)?.toInt() ?? 0,
    );
  }
}

class XiToolStep {
  const XiToolStep({
    required this.callId,
    required this.name,
    required this.detail,
    required this.done,
    required this.ok,
    this.summary = '',
  });

  final String callId;
  final String name;
  final String detail;
  final bool done;
  final bool ok;
  final String summary;

  XiToolStep copyWith({
    bool? done,
    bool? ok,
    String? summary,
  }) =>
      XiToolStep(
        callId: callId,
        name: name,
        detail: detail,
        done: done ?? this.done,
        ok: ok ?? this.ok,
        summary: summary ?? this.summary,
      );
}

enum XiTurnStatus { running, done, error, cancelled }

/// 归约后的单轮交互视图模型。
class XiTaskTurn {
  const XiTaskTurn({
    required this.taskId,
    required this.userText,
    required this.mode,
    required this.attachments,
    required this.thinking,
    required this.tools,
    required this.replyText,
    required this.artifacts,
    required this.status,
    this.errorMessage,
    this.durationMs,
  });

  final String taskId;
  final String userText;
  final XiExecMode mode;
  final List<XiAttachment> attachments;
  final String thinking;
  final List<XiToolStep> tools;
  final String replyText;
  final List<XiAttachment> artifacts;
  final XiTurnStatus status;
  final String? errorMessage;
  final int? durationMs;

  bool get isRunning => status == XiTurnStatus.running;
  bool get canExecutePlan =>
      mode == XiExecMode.plan &&
      status == XiTurnStatus.done &&
      replyText.trim().isNotEmpty;
}

/// 纯函数事件流归约器：把原始事件列表折叠为有序的 [XiTaskTurn] 列表。
class XiTimelineProjector {
  static List<XiTaskTurn> project(
    List<XiEvent> events, {
    Set<String> locallyStopped = const {},
  }) {
    final builders = <String, _TurnBuilder>{};
    final order = <String>[];

    _TurnBuilder ensure(String taskId) {
      return builders.putIfAbsent(taskId, () {
        order.add(taskId);
        return _TurnBuilder(taskId);
      });
    }

    for (final ev in events) {
      if (ev.taskId.isEmpty) continue;
      final b = ensure(ev.taskId);
      // 终态不可被迟到的工具/文本或另一终态覆盖；产物可能稍后才送达。
      if (b.status != XiTurnStatus.running && ev.kind != 'artifact') continue;
      switch (ev.kind) {
        case 'user_msg':
          b.userText = (ev.data['text'] ?? '').toString();
          b.mode = XiExecMode.parse(ev.data['mode']?.toString());
          final rawAtts = ev.data['attachments'];
          if (rawAtts is List) {
            b.attachments = rawAtts
                .whereType<Map>()
                .map((m) => XiAttachment.fromJson(Map<String, dynamic>.from(m)))
                .toList();
          }
          break;
        case 'thinking':
          final t = (ev.data['text'] ?? '').toString();
          if (t.isNotEmpty) b.thinking.write(t);
          break;
        case 'text_delta':
          final t = (ev.data['text'] ?? '').toString();
          if (ev.data['replace'] == true) b.reply.clear();
          if (t.isNotEmpty) b.reply.write(t);
          break;
        case 'tool_start':
          final cid =
              (ev.data['call_id'] ?? 'tool_${b.tools.length}').toString();
          final name = (ev.data['name'] ?? '执行工具').toString();
          final detail = (ev.data['detail'] ?? '').toString();
          b.tools.add(XiToolStep(
            callId: cid,
            name: name,
            detail: detail,
            done: false,
            ok: true,
          ));
          break;
        case 'tool_end':
          final cid = (ev.data['call_id'] ?? '').toString();
          final ok = ev.data['ok'] != false;
          final summary = (ev.data['summary'] ?? '').toString();
          final idx = b.tools.lastIndexWhere((s) => s.callId == cid);
          if (idx >= 0) {
            b.tools[idx] = b.tools[idx].copyWith(
              done: true,
              ok: ok,
              summary: summary,
            );
          } else {
            b.tools.add(XiToolStep(
              callId: cid,
              name: (ev.data['name'] ?? '执行工具').toString(),
              detail: '',
              done: true,
              ok: ok,
              summary: summary,
            ));
          }
          break;
        case 'artifact':
          b.artifacts.add(XiAttachment.fromJson(ev.data));
          break;
        case 'task_done':
          b.status = XiTurnStatus.done;
          b.durationMs = (ev.data['duration_ms'] as num?)?.toInt();
          break;
        case 'task_error':
          b.status = XiTurnStatus.error;
          b.errorMessage = (ev.data['message'] ?? '任务执行失败').toString();
          break;
        case 'task_cancelled':
          b.status = XiTurnStatus.cancelled;
          b.errorMessage = (ev.data['reason'] ?? '已停止').toString();
          break;
      }
    }

    return [
      for (final id in order)
        builders[id]!.build(locallyStopped: locallyStopped.contains(id)),
    ];
  }
}

class _TurnBuilder {
  _TurnBuilder(this.taskId);

  final String taskId;
  String userText = '';
  XiExecMode mode = XiExecMode.agent;
  List<XiAttachment> attachments = const [];
  final StringBuffer thinking = StringBuffer();
  final List<XiToolStep> tools = [];
  final StringBuffer reply = StringBuffer();
  final List<XiAttachment> artifacts = [];
  XiTurnStatus status = XiTurnStatus.running;
  String? errorMessage;
  int? durationMs;

  XiTaskTurn build({required bool locallyStopped}) {
    if (locallyStopped && status == XiTurnStatus.running) {
      status = XiTurnStatus.cancelled;
      errorMessage = '已停止';
    }
    if (status != XiTurnStatus.running) {
      for (var i = 0; i < tools.length; i++) {
        if (!tools[i].done) {
          tools[i] = tools[i].copyWith(
            done: true,
            ok: false,
            summary: status == XiTurnStatus.cancelled ? '已停止' : '未返回结果',
          );
        }
      }
    }
    return XiTaskTurn(
      taskId: taskId,
      userText: userText,
      mode: mode,
      attachments: attachments,
      thinking: thinking.toString(),
      tools: List.unmodifiable(tools),
      replyText: reply.toString(),
      artifacts: List.unmodifiable(artifacts),
      status: status,
      errorMessage: errorMessage,
      durationMs: durationMs,
    );
  }
}

class XiDirListing {
  const XiDirListing({
    required this.path,
    required this.parent,
    required this.entries,
    required this.workspaces,
  });

  final String path;
  final String? parent;
  final List<XiDirEntry> entries;
  final List<String> workspaces;

  factory XiDirListing.fromJson(Map<String, dynamic> j) => XiDirListing(
        path: (j['path'] ?? '').toString(),
        parent: j['parent']?.toString(),
        entries: (j['entries'] as List? ?? const [])
            .whereType<Map>()
            .map((e) => XiDirEntry(
                  name: (e['name'] ?? '').toString(),
                  path: (e['path'] ?? '').toString(),
                ))
            .toList(),
        workspaces: (j['workspaces'] as List? ?? const [])
            .map((e) => e.toString())
            .toList(),
      );
}

class XiDirEntry {
  const XiDirEntry({required this.name, required this.path});
  final String name;
  final String path;
}
