import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_markdown/flutter_markdown.dart';
import 'package:printing/printing.dart';
import 'package:share_plus/share_plus.dart';
import 'package:webview_flutter/webview_flutter.dart';

import '../../../models/xi.dart';
import '../../../state/xi_state.dart';
import '../../../theme/app_theme.dart';

const _docPreviewChannel = MethodChannel('cn.singzquant.aiquant/doc_preview');

/// 统一打开电脑自动推送过来的文档/图片产物：
/// - Markdown / 纯文本 / JSON / CSV：App 内精美排版阅读器（支持复制与系统分享）
/// - HTML：App 内 WebView 直接渲染
/// - PDF：App 内原生高清翻页阅读器
/// - 图片：App 内全屏双指缩放查看
/// - Word / Excel / PPT 等办公文档：iOS 直接唤起系统 QuickLook 原生预览，Android 唤起系统应用打开
Future<void> openXiArtifact(
  BuildContext context,
  XiState xi,
  XiAttachment artifact,
) async {
  final messenger = ScaffoldMessenger.of(context);
  final navigator = Navigator.of(context);

  try {
    final file = await xi.downloadArtifactToTempFile(artifact);
    if (!context.mounted) return;

    final ext = _extOf(artifact.filename);

    if (_isImageExt(ext) || artifact.isImage) {
      await navigator.push(
        MaterialPageRoute<void>(
          builder: (_) => _XiImageArtifactScreen(
            title: artifact.filename,
            file: file,
          ),
        ),
      );
      return;
    }

    if (ext == 'pdf') {
      final bytes = await file.readAsBytes();
      if (!context.mounted) return;
      await navigator.push(
        MaterialPageRoute<void>(
          builder: (_) => _XiPdfArtifactScreen(
            title: artifact.filename,
            file: file,
            bytes: bytes,
          ),
        ),
      );
      return;
    }

    if (ext == 'html' || ext == 'htm') {
      await navigator.push(
        MaterialPageRoute<void>(
          builder: (_) => _XiHtmlArtifactScreen(
            title: artifact.filename,
            file: file,
          ),
        ),
      );
      return;
    }

    if (_isTextExt(ext)) {
      final content = await file.readAsString();
      if (!context.mounted) return;
      await navigator.push(
        MaterialPageRoute<void>(
          builder: (_) => _XiTextArtifactScreen(
            title: artifact.filename,
            file: file,
            content: content,
            isMarkdown: ext == 'md' || ext == 'markdown',
          ),
        ),
      );
      return;
    }

    // Office 文档（.docx / .xlsx / .pptx）及通用二进制：iOS 优先原生 QuickLook 直接预览。
    if (Platform.isIOS) {
      try {
        final opened = await _docPreviewChannel.invokeMethod<bool>(
          'openFile',
          {'path': file.path},
        );
        if (opened == true) return;
      } catch (_) {
        // 降级到系统分享/其他 App 打开
      }
    }

    await Share.shareXFiles(
      [XFile(file.path, name: artifact.filename)],
      subject: artifact.filename,
    );
  } catch (e) {
    messenger.showSnackBar(
      SnackBar(
        content: Text('打开文档失败：${e.toString().replaceFirst('Exception: ', '')}'),
      ),
    );
  }
}

String _extOf(String filename) {
  final idx = filename.lastIndexOf('.');
  if (idx < 0 || idx == filename.length - 1) return '';
  return filename.substring(idx + 1).toLowerCase();
}

bool _isImageExt(String ext) =>
    const {'png', 'jpg', 'jpeg', 'webp', 'gif', 'bmp'}.contains(ext);

bool _isTextExt(String ext) => const {
      'md',
      'markdown',
      'txt',
      'csv',
      'json',
      'yaml',
      'yml',
      'log',
      'xml',
      'dart',
      'go',
      'rs',
      'py',
      'ts',
      'tsx',
      'js',
      'sql',
    }.contains(ext);

/// 构造统一的精美 Markdown 排版样式（用于聊天正文与 Markdown 文档阅读页）。
MarkdownStyleSheet buildXiMarkdownStyleSheet(BuildContext context) {
  return MarkdownStyleSheet(
    p: AppType.read.copyWith(
      color: AppColors.textPrimary,
      fontSize: 15,
      height: 1.65,
    ),
    pPadding: const EdgeInsets.only(bottom: 8),
    blockSpacing: 10,
    h1: AppType.title.copyWith(
      fontSize: 20,
      height: 1.4,
      color: AppColors.textPrimary,
    ),
    h1Padding: const EdgeInsets.only(top: 10, bottom: 6),
    h2: AppType.title.copyWith(
      fontSize: 17,
      height: 1.4,
      color: AppColors.textPrimary,
    ),
    h2Padding: const EdgeInsets.only(top: 10, bottom: 4),
    h3: AppType.title.copyWith(
      fontSize: 15.5,
      height: 1.4,
      color: AppColors.textPrimary,
    ),
    h3Padding: const EdgeInsets.only(top: 8, bottom: 4),
    strong: TextStyle(
      fontWeight: FontWeight.w700,
      color: AppColors.textPrimary,
    ),
    listIndent: 20,
    listBulletPadding: const EdgeInsets.only(right: 6),
    listBullet: AppType.read.copyWith(
      color: AppColors.brand,
      fontWeight: FontWeight.w600,
    ),
    blockquote: AppType.caption.copyWith(
      color: AppColors.textSecondary,
      fontSize: 14,
      height: 1.55,
    ),
    blockquotePadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
    blockquoteDecoration: BoxDecoration(
      color: AppColors.brandSoft.withValues(alpha: 0.45),
      border: Border(
        left: BorderSide(color: AppColors.brand, width: 3),
      ),
      borderRadius: const BorderRadius.only(
        topRight: Radius.circular(6),
        bottomRight: Radius.circular(6),
      ),
    ),
    code: TextStyle(
      fontSize: 13,
      color: AppColors.brandDeep,
      backgroundColor: AppColors.bgRaised,
      fontFamilyFallback: AppType.numericFallback,
    ),
    codeblockPadding: const EdgeInsets.all(12),
    codeblockDecoration: BoxDecoration(
      color: AppColors.bgRaised,
      borderRadius: BorderRadius.circular(AppRadius.md),
      border: Border.all(color: AppColors.borderDim, width: 0.6),
    ),
    tableHead: AppType.micro.copyWith(
      fontWeight: FontWeight.w700,
      color: AppColors.textPrimary,
      fontSize: 13,
    ),
    tableBody: AppType.caption.copyWith(
      color: AppColors.textPrimary,
      fontSize: 13,
      height: 1.45,
    ),
    tableBorder: TableBorder.all(
      color: AppColors.borderDim,
      width: 0.8,
      borderRadius: BorderRadius.circular(6),
    ),
    tableHeadAlign: TextAlign.left,
    tableCellsPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
    horizontalRuleDecoration: BoxDecoration(
      border: Border(
        top: BorderSide(color: AppColors.borderDim, width: 1),
      ),
    ),
  );
}

class _XiTextArtifactScreen extends StatelessWidget {
  const _XiTextArtifactScreen({
    required this.title,
    required this.file,
    required this.content,
    required this.isMarkdown,
  });

  final String title;
  final File file;
  final String content;
  final bool isMarkdown;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: AppColors.bgSurface,
      appBar: AppBar(
        title: Text(title, maxLines: 1, overflow: TextOverflow.ellipsis),
        actions: [
          IconButton(
            tooltip: '复制全文',
            icon: const Icon(Icons.copy_rounded),
            onPressed: () {
              Clipboard.setData(ClipboardData(text: content));
              ScaffoldMessenger.of(context).showSnackBar(
                const SnackBar(content: Text('已复制文档全文')),
              );
            },
          ),
          IconButton(
            tooltip: '用其他应用打开 / 分享',
            icon: const Icon(Icons.ios_share_rounded),
            onPressed: () => Share.shareXFiles(
              [XFile(file.path, name: title)],
              subject: title,
            ),
          ),
        ],
      ),
      body: SafeArea(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(AppSpace.lg),
          child: isMarkdown
              ? MarkdownBody(
                  data: content,
                  selectable: true,
                  styleSheet: buildXiMarkdownStyleSheet(context),
                )
              : SelectableText(
                  content,
                  style: AppType.caption.copyWith(
                    color: AppColors.textPrimary,
                    fontSize: 13.5,
                    height: 1.6,
                    fontFamilyFallback: AppType.numericFallback,
                  ),
                ),
        ),
      ),
    );
  }
}

class _XiHtmlArtifactScreen extends StatefulWidget {
  const _XiHtmlArtifactScreen({
    required this.title,
    required this.file,
  });

  final String title;
  final File file;

  @override
  State<_XiHtmlArtifactScreen> createState() => _XiHtmlArtifactScreenState();
}

class _XiHtmlArtifactScreenState extends State<_XiHtmlArtifactScreen> {
  late final WebViewController _controller;

  @override
  void initState() {
    super.initState();
    _controller = WebViewController()
      ..setJavaScriptMode(JavaScriptMode.unrestricted)
      ..loadFile(widget.file.path);
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: Text(widget.title, maxLines: 1, overflow: TextOverflow.ellipsis),
        actions: [
          IconButton(
            tooltip: '分享文档',
            icon: const Icon(Icons.ios_share_rounded),
            onPressed: () => Share.shareXFiles(
              [XFile(widget.file.path, name: widget.title)],
              subject: widget.title,
            ),
          ),
        ],
      ),
      body: WebViewWidget(controller: _controller),
    );
  }
}

class _XiPdfArtifactScreen extends StatelessWidget {
  const _XiPdfArtifactScreen({
    required this.title,
    required this.file,
    required this.bytes,
  });

  final String title;
  final File file;
  final Uint8List bytes;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: Text(title, maxLines: 1, overflow: TextOverflow.ellipsis),
        actions: [
          IconButton(
            tooltip: '分享 / 导出',
            icon: const Icon(Icons.ios_share_rounded),
            onPressed: () => Share.shareXFiles(
              [XFile(file.path, name: title)],
              subject: title,
            ),
          ),
        ],
      ),
      body: PdfPreview(
        build: (_) async => bytes,
        canChangeOrientation: false,
        canChangePageFormat: false,
        canDebug: false,
        pdfFileName: title,
      ),
    );
  }
}

class _XiImageArtifactScreen extends StatelessWidget {
  const _XiImageArtifactScreen({
    required this.title,
    required this.file,
  });

  final String title;
  final File file;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        backgroundColor: Colors.black,
        foregroundColor: Colors.white,
        title: Text(title, maxLines: 1, overflow: TextOverflow.ellipsis),
        actions: [
          IconButton(
            tooltip: '分享 / 保存',
            icon: const Icon(Icons.ios_share_rounded),
            onPressed: () => Share.shareXFiles(
              [XFile(file.path, name: title)],
              subject: title,
            ),
          ),
        ],
      ),
      body: Center(
        child: InteractiveViewer(
          minScale: 0.5,
          maxScale: 5.0,
          child: Image.file(file, fit: BoxFit.contain),
        ),
      ),
    );
  }
}
