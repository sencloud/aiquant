import 'dart:async';
import 'dart:io';

import 'package:fincept_app/models/xi.dart';
import 'package:fincept_app/screens/xi/widgets/xi_artifact_viewer.dart';
import 'package:fincept_app/state/xi_state.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

class _ArtifactFile extends Fake implements File {
  _ArtifactFile(this.path, this.bytes);

  @override
  final String path;
  final Future<Uint8List> bytes;

  @override
  Future<Uint8List> readAsBytes() => bytes;
}

class _Xi extends Fake implements XiState {
  _Xi(this.file);

  final Future<File> file;

  @override
  Future<File> downloadArtifactToTempFile(XiAttachment artifact) => file;
}

void main() {
  const preview = MethodChannel('cn.singzquant.aiquant/doc_preview');
  const share = MethodChannel('dev.fluttercommunity.plus/share');
  final calls = <MethodCall>[];
  late bool current;
  late BuildContext context;

  Future<void> setup(WidgetTester tester, {bool opens = true}) async {
    calls.clear();
    current = true;
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(preview, (call) async {
      calls.add(call);
      return opens;
    });
    messenger.setMockMethodCallHandler(share, (call) async {
      calls.add(call);
      return '';
    });
    await tester.pumpWidget(const MaterialApp(home: Scaffold()));
    context = tester.element(find.byType(Scaffold));
  }

  Future<void> open(
    String name, {
    Future<Uint8List>? bytes,
    Future<File>? download,
  }) {
    final file = _ArtifactFile(
        '/xi_artifacts/1/$name', bytes ?? Future.value(Uint8List(0)));
    return openXiArtifact(
      context,
      _Xi(download ?? Future.value(file)),
      XiAttachment(
        fileId: '1',
        filename: name,
        mimeType: 'application/octet-stream',
        sizeBytes: 1,
      ),
      isCurrent: () => current,
    );
  }

  Rect origin(MethodCall call) => Rect.fromLTWH(
        call.arguments['originX'],
        call.arguments['originY'],
        call.arguments['originWidth'],
        call.arguments['originHeight'],
      );

  testWidgets('Android Office 使用准确 MIME，预览成功不分享', (tester) async {
    await setup(tester);
    for (final ext in ['DOC', 'docx', 'xls', 'xlsx', 'ppt', 'pptx']) {
      await open('文件.$ext');
    }
    expect(calls.map((call) => call.method), everyElement('openFile'));
    expect(calls.map((call) => call.arguments['mimeType']), [
      'application/msword',
      'application/vnd.openxmlformats-officedocument.wordprocessingml.document',
      'application/vnd.ms-excel',
      'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet',
      'application/vnd.ms-powerpoint',
      'application/vnd.openxmlformats-officedocument.presentationml.presentation',
    ]);
  }, variant: TargetPlatformVariant.only(TargetPlatform.android));

  testWidgets('非 UTF-8 文本走系统预览，无阅读器时按页面位置分享原文件', (tester) async {
    await setup(tester, opens: false);
    await open('报告.txt', bytes: Future.value(Uint8List.fromList([0xff, 0xfe])));
    expect(calls.map((call) => call.method), ['openFile', 'shareFiles']);
    expect(calls.first.arguments['mimeType'], 'text/plain');
    expect(calls.last.arguments['paths'], [calls.first.arguments['path']]);
    final rect = origin(calls.last);
    expect(rect.isEmpty, isFalse);
    expect(rect.intersect(tester.getRect(find.byType(Scaffold))), rect);
  },
      variant: const TargetPlatformVariant(
          {TargetPlatform.android, TargetPlatform.iOS}));

  testWidgets('iPad 以分享按钮为锚点并提示分享异常', (tester) async {
    await setup(tester);
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(share,
        (call) async {
      calls.add(call);
      throw PlatformException(code: 'failed');
    });
    final opened =
        open('文档.txt', bytes: Future.value(Uint8List.fromList([65])));
    await tester.pumpAndSettle();
    final button = find.widgetWithIcon(IconButton, Icons.ios_share_rounded);
    await tester.tap(button);
    await tester.pumpAndSettle();
    expect(origin(calls.single), tester.getRect(button));
    expect(find.textContaining('分享文档失败'), findsOneWidget);
    Navigator.of(context).pop();
    await tester.pumpAndSettle();
    await opened;
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

  testWidgets('原生预览异常返回时会话已过期，不再分享或报错', (tester) async {
    await setup(tester);
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(preview,
        (call) async {
      calls.add(call);
      current = false;
      throw PlatformException(code: 'failed');
    });
    await open('报告.docx');
    await tester.pumpAndSettle();
    expect(calls.single.method, 'openFile');
    expect(find.byType(SnackBar), findsNothing);
  });

  testWidgets('读取中会话失效，不再打开预览', (tester) async {
    await setup(tester);
    final bytes = Completer<Uint8List>();
    final opened = open('报告.txt', bytes: bytes.future);
    await tester.pump();
    current = false;
    bytes.complete(Uint8List.fromList([65]));
    await tester.pumpAndSettle();
    expect(find.text('报告.txt'), findsNothing);
    expect(calls, isEmpty);
    await opened;
  });

  testWidgets('下载失败时会话已失效或页面已卸载，不再提示错误', (tester) async {
    for (final unmount in [false, true]) {
      await setup(tester);
      final download = Completer<File>();
      final opened = open('报告.pdf', download: download.future);
      if (unmount) {
        await tester.pumpWidget(const SizedBox());
      } else {
        current = false;
      }
      download.completeError(Exception('下载失败'));
      await opened;
      await tester.pumpAndSettle();
      expect(find.byType(SnackBar), findsNothing);
    }
  });
}
