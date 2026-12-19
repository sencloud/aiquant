import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:fincept_app/core/api/auth_models.dart';
import 'package:fincept_app/models/xi.dart';
import 'package:fincept_app/screens/xi/widgets/xi_workspace_sheet.dart';
import 'package:fincept_app/screens/xi/xi_screen.dart';
import 'package:fincept_app/services/xi_service.dart';
import 'package:fincept_app/state/auth_state.dart';
import 'package:fincept_app/state/xi_state.dart';
import 'package:fincept_app/theme/app_theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter_dotenv/flutter_dotenv.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';

class _FakeXiGateway implements XiGateway {
  final StreamController<XiEvent> streamCtl = StreamController.broadcast();
  final List<XiEvent> history = [];
  final List<int> cursors = [];
  final List<(String, int)> subscriptions = [];
  final List<String?> cancellations = [];
  final otherSession = XiSession.fromJson({'id': 's2', 'machine_id': 'm1'});
  Completer<List<XiEvent>>? pendingHistory;
  Completer<String>? dispatch;
  Completer<XiAttachment>? upload;
  Completer<XiSession>? create;
  Completer<Map<String, dynamic>>? rpc;
  int dispatches = 0;
  int rpcCalls = 0;
  String? rpcMethod;
  Map<String, dynamic>? rpcParams;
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
  }) async {
    rpcCalls++;
    rpcMethod = method;
    rpcParams = params;
    return rpc?.future ?? const <String, dynamic>{};
  }

  @override
  Future<List<XiSession>> listSessions() async => [session, otherSession];

  @override
  Future<XiSession> createSession({
    required String machineId,
    String? title,
    String? workspacePath,
    String? model,
    XiExecMode mode = XiExecMode.agent,
  }) async =>
      create?.future ?? session;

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
    dispatches++;
    if (dispatch != null) return dispatch!.future;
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
  Future<void> cancelTask(String sessionId, {String? taskId}) async {
    cancellations.add(taskId);
  }

  @override
  Future<List<XiEvent>> listHistory(String sessionId,
      {int afterSeq = 0}) async {
    cursors.add(afterSeq);
    final pending = pendingHistory;
    pendingHistory = null;
    if (pending != null) return pending.future;
    return history
        .where((e) => e.sessionId == sessionId && e.seq > afterSeq)
        .take(500)
        .toList();
  }

  @override
  Stream<XiEvent> subscribeEvents(String sessionId, {int afterSeq = 0}) {
    subscriptions.add((sessionId, afterSeq));
    return streamCtl.stream;
  }

  @override
  Future<XiAttachment> uploadFile({
    required String sessionId,
    required String filename,
    required Uint8List bytes,
  }) async =>
      upload?.future ??
      XiAttachment(
        fileId: 'f1',
        filename: filename,
        mimeType: 'image/png',
        sizeBytes: bytes.length,
      );

  @override
  Future<Uint8List> downloadFileBytes(String fileId) async => Uint8List(0);
}

class _CancelGateway extends _FakeXiGateway implements XiCancelGateway {
  final response = Completer<XiCancelResult>();
  @override
  Future<XiCancelResult> cancelWithResult(String sessionId, String taskId) {
    cancellations.add(taskId);
    return response.future;
  }
}

class _StreamGateway extends _FakeXiGateway implements XiFileStreamGateway {
  final downloads = <String>[];
  Stream<Uint8List> Function()? stream;

  @override
  Stream<Uint8List> downloadFileStream(String fileId) {
    downloads.add(fileId);
    return stream?.call() ?? Stream.value(Uint8List.fromList([1, 2, 3]));
  }

  @override
  Future<Uint8List> downloadFileBytes(String fileId) =>
      throw StateError('文件下载应使用流');
}

class _Auth extends AuthState {
  String? account = 'a';
  @override
  bool get isAuthenticated => account != null;
  @override
  UserPublic? get currentUser => account == null
      ? null
      : UserPublic(
          uuid: account!,
          nickname: '',
          status: 'active',
          creditBalance: 0,
          hasPhone: false,
          hasApple: false,
          createdAt: DateTime(2026),
        );

  void switchTo(String? next) {
    account = next;
    notifyListeners();
  }
}

XiEvent _event(
  int seq,
  String kind, {
  String task = 't',
  String session = 's1',
  Map<String, dynamic> data = const {},
}) =>
    XiEvent(
        seq: seq,
        sessionId: session,
        taskId: task,
        kind: kind,
        data: data,
        createdAt: seq);

const _failed = {
  'filename': 'report.pdf',
  'mime_type': 'application/pdf',
  'size_bytes': 3,
  'delivery_error': '网络不可用',
  'retry_id': 'retry-1',
};
const _file = {
  'file': {
    'id': 'f1',
    'filename': 'report.pdf',
    'mime_type': 'application/pdf',
    'size_bytes': 3
  },
};

XiState _state(_FakeXiGateway fake, {Directory? dir}) {
  final state = XiState(
      gateway: fake, temporaryDirectory: dir == null ? null : () async => dir);
  addTearDown(() async {
    state.dispose();
    await fake.streamCtl.close();
  });
  return state;
}

Future<void> _tick() => Future<void>.delayed(Duration.zero);

void main() {
  test('按任务应用首个终态，停止后不再有执行中的工具', () {
    final turns = XiTimelineProjector.project([
      _event(1, 'user_msg'),
      _event(2, 'tool_start'),
      _event(3, 'user_msg', task: 'next'),
      _event(4, 'task_cancelled'),
      _event(5, 'tool_start'),
      _event(6, 'task_done'),
      _event(7, 'artifact', data: _failed),
    ]);
    expect(turns.first.status, XiTurnStatus.cancelled);
    expect(turns.first.tools.single.done, isTrue);
    expect(turns.first.tools.single.ok, isFalse);
    expect(turns.first.artifacts.single.canRetry, isTrue);
    expect(turns.last.isRunning, isTrue);
  });

  test('分页追完 500 条以上历史再订阅，旧任务终态不影响新任务', () async {
    final fake = _FakeXiGateway();
    fake.history.addAll([
      _event(1, 'user_msg'),
      for (var i = 2; i <= 1000; i++)
        _event(i * 2, 'text_delta', data: {'text': 'x'}),
      _event(2001, 'user_msg', task: 'next'),
      _event(2002, 'task_done'),
    ]);
    final xi = _state(fake);
    await xi.refreshAll();
    expect(fake.cursors, [0, 1000, 2000]);
    expect(fake.subscriptions.single, ('s1', 2002));
    expect(xi.turns.first.replyText.length, 999);
    expect(xi.activeSession?.activeTaskId, 'next');
    fake.streamCtl.add(_event(2003, 'task_cancelled'));
    fake.streamCtl
        .add(_event(2004, 'task_done', task: 'next', session: 'wrong'));
    await _tick();
    expect(xi.activeRunning, isTrue);
    await xi.stopActiveTask(expectedTaskId: 't');
    expect(fake.cancellations, isEmpty);
  });

  test('派发未回包不重复提交，SSE 已结束不被 HTTP 恢复成运行中', () async {
    final fake = _FakeXiGateway()..dispatch = Completer();
    final xi = _state(fake);
    await xi.refreshAll();
    final first = xi.sendPrompt('first');
    await xi.sendPrompt('second');
    expect(fake.dispatches, 1);
    fake.streamCtl.add(_event(1, 'user_msg'));
    fake.streamCtl.add(_event(2, 'task_done'));
    await _tick();
    fake.dispatch!.complete('t');
    await first;
    expect(xi.activeRunning, isFalse);
    expect(xi.sending, isFalse);
    await xi.stopActiveTask();
    expect(fake.cancellations, isEmpty);
  });

  test('旧网关停止成功立即收尾，不等历史；补拉后采用真实终态', () async {
    final fake = _FakeXiGateway();
    fake.history.addAll([_event(1, 'user_msg'), _event(2, 'tool_start')]);
    final xi = _state(fake);
    await xi.refreshAll();
    final pending = fake.pendingHistory = Completer();
    await xi.stopActiveTask();
    expect(xi.activeRunning, isFalse);
    expect(xi.turns.single.status, XiTurnStatus.cancelled);
    expect(xi.turns.single.tools.single.done, isTrue);
    pending.complete([_event(3, 'task_done')]);
    await _tick();
    expect(xi.turns.single.status, XiTurnStatus.done);
  });

  test('取消响应不越过小 seq，历史与 SSE 重叠只显示一次', () async {
    final fake = _CancelGateway()..history.add(_event(1, 'user_msg'));
    final xi = _state(fake);
    await xi.refreshAll();
    final pending = fake.pendingHistory = Completer();
    final stop = xi.stopActiveTask();
    await xi.stopActiveTask();
    expect(fake.cancellations, ['t']);
    final end = _event(9, 'task_cancelled');
    fake.response.complete((event: end, cancelSent: false));
    await stop;
    expect(fake.cursors.last, 1);
    expect(xi.turns.single.status, XiTurnStatus.cancelled);
    final delta = _event(5, 'text_delta', data: {'text': 'b'});
    fake.streamCtl.add(delta);
    pending.complete([
      _event(3, 'text_delta', data: {'text': 'a'}),
      delta,
      end
    ]);
    await _tick();
    expect(xi.turns.single.replyText, 'ab');
    expect(xi.activeRunning, isFalse);
  });

  test('旧任务取消回包不得清空后继任务', () async {
    final fake = _CancelGateway()..history.add(_event(1, 'user_msg'));
    final xi = _state(fake);
    await xi.refreshAll();
    final stop = xi.stopActiveTask();
    fake.streamCtl.add(_event(2, 'task_done'));
    fake.streamCtl.add(_event(3, 'user_msg', task: 'b'));
    await _tick();
    expect(xi.stopping, isFalse);
    fake.response.complete((event: _event(2, 'task_done'), cancelSent: false));
    await stop;
    expect(xi.activeSession?.activeTaskId, 'b');
    expect(xi.turns.first.status, XiTurnStatus.done);
    expect(xi.activeRunning, isTrue);
  });

  test('切换会话拒绝旧历史和旧派发，离开页签释放流，返回重新订阅', () async {
    final fake = _FakeXiGateway();
    final xi = _state(fake);
    await xi.refreshAll();
    final pending = fake.pendingHistory = Completer();
    final switching = xi.selectSession('s2');
    await xi.selectSession('s1');
    pending.complete([_event(1, 'user_msg', session: 's2')]);
    await switching;
    expect(fake.subscriptions, [('s1', 0), ('s1', 0)]);
    fake.dispatch = Completer();
    final sending = xi.sendPrompt('a');
    final generation = xi.generation;
    xi.setPageActive(false);
    expect(fake.streamCtl.hasListener, isFalse);
    xi.setPageActive(true);
    await _tick();
    fake.dispatch!.complete('old');
    await sending;
    expect(xi.isCurrent(generation), isFalse);
    expect(fake.streamCtl.hasListener, isTrue);
    expect(xi.activeRunning, isFalse);
    expect(xi.sending, isFalse);
  });

  test('上传时禁止发送，登出后迟到的上传和新建会话不能回写', () async {
    final fake = _FakeXiGateway()
      ..upload = Completer()
      ..create = Completer();
    final xi = _state(fake);
    await xi.refreshAll();
    final sending = xi.uploadAttachment('f', Uint8List(1));
    await xi.sendPrompt('不能发送');
    expect(fake.dispatches, 0);
    final creating = xi.createNewSession();
    xi.resetOnLogout();
    fake.create!.complete(fake.session);
    fake.upload!.complete(XiAttachment.fromJson({'id': 'a'}));
    await expectLater(sending, throwsStateError);
    expect(await creating, isNull);
    expect(xi.sessions, isEmpty);
    expect(xi.uploading, isFalse);
    expect(fake.streamCtl.hasListener, isFalse);
  });

  test('文件重传按任务替换且不派发新任务，重复点击只请求一次', () async {
    final fake = _FakeXiGateway()..rpc = Completer();
    fake.history.addAll([
      _event(1, 'artifact', data: _failed),
      _event(2, 'task_done'),
      _event(3, 'artifact', task: 'other', data: _failed),
    ]);
    final xi = _state(fake);
    await xi.refreshAll();
    final failed = xi.turns.first.artifacts.single;
    final retry = xi.retryArtifact('t', failed);
    await xi.retryArtifact('t', failed);
    expect(fake.rpcCalls, 1);
    expect(fake.rpcMethod, 'retry_artifact');
    expect(fake.rpcParams,
        {'session_id': 's1', 'task_id': 't', 'retry_id': 'retry-1'});
    fake.rpc!.complete(_file);
    await retry;
    expect(xi.turns.first.artifacts.single.fileId, 'f1');
    expect(xi.turns.last.artifacts.single.failed, isTrue);
    expect(fake.dispatches, 0);
  });

  test('文件缓存合并并发流式下载，拒绝截断、空文件和目录穿越', () async {
    final dir = await Directory.systemTemp.createTemp('xi_test_');
    addTearDown(() async {
      if (await dir.exists()) await dir.delete(recursive: true);
    });
    final fake = _StreamGateway();
    final xi = _state(fake, dir: dir);
    final att = XiAttachment.fromJson(
        {'id': 'f1', 'filename': '../a.pdf', 'size_bytes': 3});
    final files = await Future.wait([
      xi.downloadArtifactToTempFile(att),
      xi.downloadArtifactToTempFile(att)
    ]);
    expect(files[0].path, files[1].path);
    expect(await files.first.readAsBytes(), [1, 2, 3]);
    expect(fake.downloads, ['f1']);
    await files.first.writeAsBytes([1]);
    fake.stream = () => Stream.value(Uint8List(2));
    await expectLater(xi.downloadArtifactToTempFile(att), throwsException);
    expect(await files.first.exists(), isFalse);
    fake.stream = () => Stream.value(Uint8List(0));
    await expectLater(xi.downloadArtifactToTempFile(att), throwsException);
    expect(await dir.list(recursive: true).where((f) => f is File).isEmpty,
        isTrue);
    await expectLater(
        xi.downloadArtifactToTempFile(XiAttachment.fromJson({'id': '../bad'})),
        throwsException);
  });

  test('登出废弃下载，字节缓存有上限且不跨账号', () async {
    final fake = _StreamGateway();
    final xi = _state(fake);
    final first = Completer<Uint8List>();
    fake.stream = () => Stream.fromFuture(first.future);
    final loading = xi.loadFileBytes('old');
    xi.resetOnLogout();
    first.complete(Uint8List(5));
    await expectLater(loading, throwsStateError);
    fake.stream = null;
    expect(await xi.loadFileBytes('old'), [1, 2, 3]);
    for (var i = 0; i < 32; i++) {
      await xi.loadFileBytes('f$i');
    }
    await xi.loadFileBytes('old');
    expect(fake.downloads.where((f) => f == 'old').length, 3);
  });

  Future<(_Auth, XiState)> pumpScreen(
      WidgetTester tester, _FakeXiGateway fake) async {
    dotenv.testLoad(fileInput: 'API_BASE_URL=http://127.0.0.1:9');
    final auth = _Auth();
    addTearDown(auth.dispose);
    final xi = _state(fake);
    await tester.pumpWidget(MultiProvider(
      providers: [
        ChangeNotifierProvider<AuthState>.value(value: auth),
        ChangeNotifierProvider<XiState>.value(value: xi),
      ],
      child: const MaterialApp(home: XiScreen()),
    ));
    await tester.pumpAndSettle();
    return (auth, xi);
  }

  testWidgets('工作目录弹窗显示深色子目录名，缺名时从路径取名并保留选定路径', (tester) async {
    final fake = _FakeXiGateway()..rpc = Completer();
    fake.rpc!.complete({
      'path': 'D:\\',
      'workspaces': ['D:\\'],
      'entries': [
        {'name': 'GitHub', 'path': r'D:\GitHub'},
        {'name': ' ', 'path': 'D:\\项目文档\\'},
      ],
    });
    await tester.pumpWidget(ChangeNotifierProvider.value(
      value: _state(fake),
      child: MaterialApp(
        theme: AppTheme.build().copyWith(platform: TargetPlatform.iOS),
        home: const Scaffold(body: Text('打开目录')),
      ),
    ));
    final selected = showXiWorkspaceSheet(
      tester.element(find.text('打开目录')),
      machine: fake.machine,
      currentPath: 'D:\\',
    );
    await tester.pumpAndSettle();

    Color? textColor(String label) => tester
        .widget<RichText>(find.descendant(
          of: find.text(label),
          matching: find.byType(RichText),
        ))
        .text
        .style
        ?.color;
    expect(textColor('GitHub'), AppColors.textPrimary);
    expect(textColor('D:'), AppColors.brandDeep);
    expect(textColor('项目文档'), AppColors.textPrimary);
    await tester.tap(find.text('选定').last);
    await tester.pumpAndSettle();
    expect(await selected, 'D:\\项目文档\\');
  });

  testWidgets('零键盘高度也可主动收键盘，切会话清空草稿并失焦', (tester) async {
    final fake = _FakeXiGateway();
    final (auth, xi) = await pumpScreen(tester, fake);
    final field = find.byKey(const ValueKey('xi-composer-input'));
    await tester.enterText(field, '草稿');
    await tester.pump();
    final focus = tester.widget<TextField>(field).focusNode!;
    expect(focus.hasFocus, isTrue);
    await tester.tap(find.byTooltip('收起键盘'));
    await tester.pump();
    expect(focus.hasFocus, isFalse);
    await tester.tap(field);
    await tester.pump();
    await xi.selectSession('s2');
    await tester.pump();
    expect(focus.hasFocus, isFalse);
    expect(find.text('草稿'), findsNothing);
    await tester.enterText(field, '账号私有');
    auth.switchTo('b');
    await tester.pumpAndSettle();
    expect(find.text('账号私有'), findsNothing);
    expect(fake.subscriptions.last, ('s1', 0));
  });

  testWidgets('附件失败显示原因和重传，成功后可打开，不再显示执行中', (tester) async {
    final fake = _FakeXiGateway()..rpc = Completer();
    fake.history.addAll([
      _event(1, 'user_msg'),
      _event(2, 'tool_start'),
      _event(3, 'artifact', data: _failed),
      _event(4, 'task_cancelled'),
    ]);
    await pumpScreen(tester, fake);
    expect(find.textContaining('网络不可用'), findsOneWidget);
    expect(find.textContaining('正在'), findsNothing);
    await tester.tap(find.text('重传'));
    await tester.pump();
    fake.rpc!.complete(_file);
    await tester.pumpAndSettle();
    expect(find.text('打开'), findsOneWidget);
    expect(find.text('重传'), findsNothing);
    expect(fake.dispatches, 0);
  });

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
