import 'dart:async';
import 'dart:typed_data';

import 'package:fincept_app/models/xi.dart';
import 'package:fincept_app/services/xi_service.dart';
import 'package:fincept_app/state/xi_state.dart';
import 'package:flutter_test/flutter_test.dart';

class _FakeXiGateway implements XiGateway {
  final StreamController<XiEvent> streamCtl = StreamController.broadcast();
  final List<XiEvent> history = [];
  int seq = 0;

  XiMachine machine = const XiMachine(
    id: 'm1',
    name: 'Plan9-Win',
    os: 'windows',
    arch: 'x86_64',
    defaultCwd: r'D:\GitHub\aiquant',
    workspaces: [r'D:\GitHub\aiquant'],
    models: ['auto', 'composer-2.5'],
    agentVersion: '1.0.0',
    paused: false,
    online: true,
    lastSeenAt: 1000,
  );

  XiSession session = const XiSession(
    id: 's1',
    machineId: 'm1',
    machineName: 'Plan9-Win',
    machineOnline: true,
    title: '新任务',
    workspacePath: r'D:\GitHub\aiquant',
    engine: 'cursor',
    model: 'auto',
    mode: XiExecMode.plan,
    status: 'idle',
    activeTaskId: '',
    updatedAt: 1000,
  );

  @override
  Future<XiMachine> claimPair(String code, {String? name}) async => machine;

  @override
  Future<List<XiMachine>> listMachines() async => [machine];

  @override
  Future<void> deleteMachine(String machineId) async {}

  @override
  Future<Map<String, dynamic>> callMachineRpc(
    String machineId,
    String method, {
    Map<String, dynamic>? params,
  }) async =>
      const {};

  @override
  Future<List<XiSession>> listSessions() async => [session];

  @override
  Future<XiSession> createSession({
    required String machineId,
    String? title,
    String? workspacePath,
    String? model,
    XiExecMode mode = XiExecMode.agent,
  }) async =>
      session;

  @override
  Future<XiSession> updateSession(
    String sessionId, {
    String? title,
    String? workspacePath,
    String? model,
    XiExecMode? mode,
  }) async {
    session = session.copyWith(
      title: title,
      workspacePath: workspacePath,
      model: model,
      mode: mode,
    );
    return session;
  }

  @override
  Future<void> deleteSession(String sessionId) async {}

  @override
  Future<String> dispatchTask(
    String sessionId, {
    required String prompt,
    XiExecMode? mode,
    String? model,
    List<String> fileIds = const [],
  }) async {
    final tid = 't_${++seq}';
    streamCtl.add(XiEvent(
      seq: seq,
      sessionId: sessionId,
      taskId: tid,
      kind: 'user_msg',
      data: {'text': prompt, 'mode': (mode ?? XiExecMode.agent).wire},
      createdAt: 1000,
    ));
    return tid;
  }

  @override
  Future<void> cancelTask(String sessionId, {String? taskId}) async {}

  @override
  Future<List<XiEvent>> listHistory(String sessionId, {int afterSeq = 0}) async =>
      history.where((e) => e.seq > afterSeq).toList();

  @override
  Stream<XiEvent> subscribeEvents(String sessionId, {int afterSeq = 0}) =>
      streamCtl.stream;

  @override
  Future<XiAttachment> uploadFile({
    required String sessionId,
    required String filename,
    required Uint8List bytes,
  }) async =>
      XiAttachment(
        fileId: 'f1',
        filename: filename,
        mimeType: 'image/png',
        sizeBytes: bytes.length,
      );

  @override
  Future<Uint8List> downloadFileBytes(String fileId) async => Uint8List(0);
}

void main() {
  test('XiTimelineProjector 正确折叠流式思考、工具与 Plan 执行状态', () {
    final events = [
      const XiEvent(
        seq: 1,
        sessionId: 's1',
        taskId: 't1',
        kind: 'user_msg',
        data: {'text': '重构登录模块', 'mode': 'plan'},
        createdAt: 1,
      ),
      const XiEvent(
        seq: 2,
        sessionId: 's1',
        taskId: 't1',
        kind: 'thinking',
        data: {'text': '先读现有代码'},
        createdAt: 2,
      ),
      const XiEvent(
        seq: 3,
        sessionId: 's1',
        taskId: 't1',
        kind: 'tool_start',
        data: {'call_id': 'c1', 'name': '读取文件', 'detail': 'auth.dart'},
        createdAt: 3,
      ),
      const XiEvent(
        seq: 4,
        sessionId: 's1',
        taskId: 't1',
        kind: 'tool_end',
        data: {'call_id': 'c1', 'name': '读取文件', 'ok': true, 'summary': 'ok'},
        createdAt: 4,
      ),
      const XiEvent(
        seq: 5,
        sessionId: 's1',
        taskId: 't1',
        kind: 'text_delta',
        data: {'text': '方案如下：'},
        createdAt: 5,
      ),
      const XiEvent(
        seq: 6,
        sessionId: 's1',
        taskId: 't1',
        kind: 'text_delta',
        data: {'text': '1. 拆出接口'},
        createdAt: 6,
      ),
      const XiEvent(
        seq: 7,
        sessionId: 's1',
        taskId: 't1',
        kind: 'task_done',
        data: {'duration_ms': 2400},
        createdAt: 7,
      ),
    ];

    final turns = XiTimelineProjector.project(events);
    expect(turns.length, 1);
    final t = turns.first;
    expect(t.userText, '重构登录模块');
    expect(t.thinking, '先读现有代码');
    expect(t.tools.length, 1);
    expect(t.tools.first.done, isTrue);
    expect(t.tools.first.ok, isTrue);
    expect(t.replyText, '方案如下：1. 拆出接口');
    expect(t.status, XiTurnStatus.done);
    expect(t.canExecutePlan, isTrue);
  });

  test('XiState 端到端加载、发任务并接收 SSE 流更新', () async {
    final fake = _FakeXiGateway();
    final state = XiState(gateway: fake);
    addTearDown(() async {
      state.dispose();
      await fake.streamCtl.close();
    });

    await state.refreshAll();
    expect(state.hasMachines, isTrue);
    expect(state.activeSession?.id, 's1');

    await state.sendPrompt('帮我跑单测');
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(state.turns.length, 1);
    expect(state.turns.first.userText, '帮我跑单测');
    expect(state.activeRunning, isTrue);

    fake.streamCtl.add(const XiEvent(
      seq: 2,
      sessionId: 's1',
      taskId: 't_1',
      kind: 'task_done',
      data: {'duration_ms': 1200},
      createdAt: 2000,
    ));
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(state.activeRunning, isFalse);
    expect(state.turns.first.status, XiTurnStatus.done);
  });
}
