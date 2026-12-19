import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:http/http.dart' as http;

import '../core/api/api_client.dart';
import '../core/config/app_config.dart';
import '../models/xi.dart';

/// 面向接口的后端网关抽象（Dependency Inversion / Repository Pattern），
/// 便于单元测试注入内存 Fake，而不耦合真实网络。
abstract class XiGateway {
  Future<XiMachine> claimPair(String code, {String? name});
  Future<List<XiMachine>> listMachines();
  Future<void> deleteMachine(String machineId);
  Future<Map<String, dynamic>> callMachineRpc(
    String machineId,
    String method, {
    Map<String, dynamic>? params,
  });

  Future<List<XiSession>> listSessions();
  Future<XiSession> createSession({
    required String machineId,
    String? title,
    String? workspacePath,
    String? model,
    XiExecMode mode = XiExecMode.agent,
  });
  Future<XiSession> updateSession(
    String sessionId, {
    String? title,
    String? workspacePath,
    String? model,
    XiExecMode? mode,
  });
  Future<void> deleteSession(String sessionId);

  Future<String> dispatchTask(
    String sessionId, {
    required String prompt,
    XiExecMode? mode,
    String? model,
    List<String> fileIds = const [],
  });
  Future<void> cancelTask(String sessionId, {String? taskId});
  Future<List<XiEvent>> listHistory(String sessionId, {int afterSeq = 0});
  Stream<XiEvent> subscribeEvents(String sessionId, {int afterSeq = 0});

  Future<XiAttachment> uploadFile({
    required String sessionId,
    required String filename,
    required Uint8List bytes,
  });
  Future<Uint8List> downloadFileBytes(String fileId);
}

/// 基于 Finme Backend `/v1/xi/*` 的默认实现。
class HttpXiGateway implements XiGateway {
  HttpXiGateway({ApiClient? api}) : _api = api ?? ApiClient.instance;

  final ApiClient _api;

  @override
  Future<XiMachine> claimPair(String code, {String? name}) async {
    final resp = await _api.dio.post<Map<String, dynamic>>(
      '/v1/xi/pair/claim',
      data: {
        'code': code,
        if (name != null && name.trim().isNotEmpty) 'name': name.trim(),
      },
    );
    final raw = resp.data?['machine'] as Map<String, dynamic>? ?? const {};
    return XiMachine.fromJson(raw);
  }

  @override
  Future<List<XiMachine>> listMachines() async {
    final resp = await _api.dio.get<Map<String, dynamic>>('/v1/xi/machines');
    final list = resp.data?['machines'] as List? ?? const [];
    return list
        .whereType<Map>()
        .map((e) => XiMachine.fromJson(Map<String, dynamic>.from(e)))
        .toList();
  }

  @override
  Future<void> deleteMachine(String machineId) async {
    await _api.dio.delete<void>('/v1/xi/machines/$machineId');
  }

  @override
  Future<Map<String, dynamic>> callMachineRpc(
    String machineId,
    String method, {
    Map<String, dynamic>? params,
  }) async {
    final resp = await _api.dio.post<Map<String, dynamic>>(
      '/v1/xi/machines/$machineId/rpc',
      data: {
        'method': method,
        if (params != null) 'params': params,
      },
    );
    final data = resp.data ?? const <String, dynamic>{};
    if (data['ok'] != true) {
      throw Exception(data['error']?.toString() ?? '电脑 RPC 执行失败');
    }
    final res = data['result'];
    return res is Map<String, dynamic>
        ? res
        : res is Map
            ? Map<String, dynamic>.from(res)
            : const <String, dynamic>{};
  }

  @override
  Future<List<XiSession>> listSessions() async {
    final resp = await _api.dio.get<Map<String, dynamic>>('/v1/xi/sessions');
    final list = resp.data?['sessions'] as List? ?? const [];
    return list
        .whereType<Map>()
        .map((e) => XiSession.fromJson(Map<String, dynamic>.from(e)))
        .toList();
  }

  @override
  Future<XiSession> createSession({
    required String machineId,
    String? title,
    String? workspacePath,
    String? model,
    XiExecMode mode = XiExecMode.agent,
  }) async {
    final resp = await _api.dio.post<Map<String, dynamic>>(
      '/v1/xi/sessions',
      data: {
        'machine_id': machineId,
        if (title != null) 'title': title,
        if (workspacePath != null) 'workspace_path': workspacePath,
        if (model != null) 'model': model,
        'mode': mode.wire,
      },
    );
    final raw = resp.data?['session'] as Map<String, dynamic>? ?? const {};
    return XiSession.fromJson(raw);
  }

  @override
  Future<XiSession> updateSession(
    String sessionId, {
    String? title,
    String? workspacePath,
    String? model,
    XiExecMode? mode,
  }) async {
    final resp = await _api.dio.patch<Map<String, dynamic>>(
      '/v1/xi/sessions/$sessionId',
      data: {
        if (title != null) 'title': title,
        if (workspacePath != null) 'workspace_path': workspacePath,
        if (model != null) 'model': model,
        if (mode != null) 'mode': mode.wire,
      },
    );
    final raw = resp.data?['session'] as Map<String, dynamic>? ?? const {};
    return XiSession.fromJson(raw);
  }

  @override
  Future<void> deleteSession(String sessionId) async {
    await _api.dio.delete<void>('/v1/xi/sessions/$sessionId');
  }

  @override
  Future<String> dispatchTask(
    String sessionId, {
    required String prompt,
    XiExecMode? mode,
    String? model,
    List<String> fileIds = const [],
  }) async {
    final resp = await _api.dio.post<Map<String, dynamic>>(
      '/v1/xi/sessions/$sessionId/tasks',
      data: {
        'prompt': prompt,
        if (mode != null) 'mode': mode.wire,
        if (model != null) 'model': model,
        if (fileIds.isNotEmpty) 'file_ids': fileIds,
      },
    );
    return (resp.data?['task_id'] ?? '').toString();
  }

  @override
  Future<void> cancelTask(String sessionId, {String? taskId}) async {
    await _api.dio.post<void>(
      '/v1/xi/sessions/$sessionId/cancel',
      data: {if (taskId != null && taskId.isNotEmpty) 'task_id': taskId},
    );
  }

  @override
  Future<List<XiEvent>> listHistory(String sessionId, {int afterSeq = 0}) async {
    final resp = await _api.dio.get<Map<String, dynamic>>(
      '/v1/xi/sessions/$sessionId/history',
      queryParameters: {'after_seq': afterSeq},
    );
    final list = resp.data?['events'] as List? ?? const [];
    return list
        .whereType<Map>()
        .map((e) => XiEvent.fromJson(Map<String, dynamic>.from(e)))
        .toList();
  }

  @override
  Stream<XiEvent> subscribeEvents(String sessionId, {int afterSeq = 0}) {
    final controller = StreamController<XiEvent>();
    final client = http.Client();
    var closed = false;

    Future<void> pump() async {
      try {
        final pair = await _api.storage.loadTokens();
        final token = pair?.accessToken ?? '';
        final uri = Uri.parse(
          '${AppConfig.instance.apiBaseUrl}/v1/xi/sessions/$sessionId/events?after_seq=$afterSeq',
        );
        final req = http.Request('GET', uri)
          ..headers['Accept'] = 'text/event-stream'
          ..headers['Cache-Control'] = 'no-cache';
        if (token.isNotEmpty) {
          req.headers['Authorization'] = 'Bearer $token';
        }

        final streamed = await client.send(req);
        if (streamed.statusCode != 200) {
          throw Exception('SSE 连接失败 (${streamed.statusCode})');
        }

        final lines =
            streamed.stream.transform(utf8.decoder).transform(const LineSplitter());
        final dataBuf = StringBuffer();

        await for (final line in lines) {
          if (closed) break;
          if (line.isEmpty) {
            if (dataBuf.isNotEmpty) {
              final raw = dataBuf.toString().trim();
              dataBuf.clear();
              try {
                final decoded = jsonDecode(raw);
                if (decoded is Map<String, dynamic>) {
                  controller.add(XiEvent.fromJson(decoded));
                }
              } catch (_) {
                // 忽略无法解析的帧，避免中断整条流
              }
            }
            continue;
          }
          if (line.startsWith(':')) continue;
          if (line.startsWith('data:')) {
            dataBuf.writeln(line.substring(5).trimLeft());
          }
        }
      } catch (e, st) {
        if (!closed && !controller.isClosed) {
          controller.addError(e, st);
        }
      } finally {
        client.close();
        if (!controller.isClosed) {
          await controller.close();
        }
      }
    }

    unawaited(pump());
    controller.onCancel = () {
      closed = true;
      client.close();
    };
    return controller.stream;
  }

  @override
  Future<XiAttachment> uploadFile({
    required String sessionId,
    required String filename,
    required Uint8List bytes,
  }) async {
    final form = FormData.fromMap({
      'session_id': sessionId,
      'file': MultipartFile.fromBytes(bytes, filename: filename),
    });
    final resp = await _api.dio.post<Map<String, dynamic>>(
      '/v1/xi/files',
      data: form,
      options: Options(contentType: 'multipart/form-data'),
    );
    final raw = resp.data?['file'] as Map<String, dynamic>? ?? const {};
    return XiAttachment.fromJson(raw);
  }

  @override
  Future<Uint8List> downloadFileBytes(String fileId) async {
    final resp = await _api.dio.get<List<int>>(
      '/v1/xi/files/$fileId',
      options: Options(responseType: ResponseType.bytes),
    );
    return Uint8List.fromList(resp.data ?? const []);
  }
}
