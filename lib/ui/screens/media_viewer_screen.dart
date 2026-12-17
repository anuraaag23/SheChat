import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../app/shechat_controller.dart';
import '../../core/mesh/mesh_router.dart';

String formatAttachmentSize(int? bytes) {
  if (bytes == null || bytes < 0) return '';
  if (bytes < 1024) return '$bytes B';
  if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
  return '${(bytes / (1024 * 1024)).toStringAsFixed(2)} MB';
}

Future<void> openAttachmentMessageViewer(
  BuildContext context,
  SheChatController controller,
  ChatMessage message,
) async {
  if (message.mediaKind == ChatMediaKind.image) {
    await Navigator.of(context).push<void>(
      MaterialPageRoute<void>(
        builder: (_) => FullscreenImageViewerScreen(
          controller: controller,
          message: message,
        ),
      ),
    );
    return;
  }
  await Navigator.of(context).push<void>(
    MaterialPageRoute<void>(
      builder: (_) => DocumentViewerScreen(
        controller: controller,
        message: message,
      ),
    ),
  );
}

class FullscreenImageViewerScreen extends StatefulWidget {
  const FullscreenImageViewerScreen({
    super.key,
    required this.controller,
    required this.message,
  });

  final SheChatController controller;
  final ChatMessage message;

  @override
  State<FullscreenImageViewerScreen> createState() =>
      _FullscreenImageViewerScreenState();
}

class _FullscreenImageViewerScreenState
    extends State<FullscreenImageViewerScreen> {
  final TransformationController _transform = TransformationController();
  bool _showChrome = true;
  bool _saving = false;

  @override
  void dispose() {
    _transform.dispose();
    super.dispose();
  }

  void _handleDoubleTap() {
    if (_transform.value != Matrix4.identity()) {
      _transform.value = Matrix4.identity();
    } else {
      _transform.value = Matrix4.diagonal3Values(2.2, 2.2, 1.0);
    }
  }

  Future<void> _saveToGallery() async {
    if (_saving) return;
    setState(() => _saving = true);
    final saved = await widget.controller.saveAttachmentToDevice(widget.message);
    if (!mounted) return;
    setState(() => _saving = false);
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          saved != null
              ? 'Saved to $saved'
              : 'Could not save image to device gallery.',
        ),
      ),
    );
  }

  Future<void> _openExternal() async {
    final res = await widget.controller.openAttachmentExternally(widget.message);
    if (!mounted) return;
    if (res != 'OK') {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            res == 'NO_APP'
                ? 'No external gallery app available on this device.'
                : 'Could not open image externally ($res).',
          ),
        ),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final path = widget.message.attachmentPath;
    final file = path != null && path.isNotEmpty ? File(path) : null;
    final exists = file != null && file.existsSync();
    final sizeLabel = formatAttachmentSize(
      widget.message.attachmentBytes ?? (exists ? file.lengthSync() : null),
    );
    final title = widget.message.fileName ?? 'Photo';

    return Scaffold(
      backgroundColor: Colors.black,
      body: Stack(
        children: [
          Positioned.fill(
            child: GestureDetector(
              onTap: () => setState(() => _showChrome = !_showChrome),
              onDoubleTap: _handleDoubleTap,
              child: exists
                  ? InteractiveViewer(
                      transformationController: _transform,
                      minScale: 0.8,
                      maxScale: 5.0,
                      child: Center(
                        child: Hero(
                          tag: 'media-${widget.message.id}',
                          child: Image.file(
                            file,
                            fit: BoxFit.contain,
                          ),
                        ),
                      ),
                    )
                  : const Center(
                      child: Padding(
                        padding: EdgeInsets.all(24),
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(
                              Icons.broken_image_outlined,
                              color: Colors.white54,
                              size: 56,
                            ),
                            SizedBox(height: 12),
                            Text(
                              'Image file is no longer cached on disk.',
                              textAlign: TextAlign.center,
                              style: TextStyle(color: Colors.white70, fontSize: 15),
                            ),
                          ],
                        ),
                      ),
                    ),
            ),
          ),
          if (_showChrome)
            Positioned(
              top: 0,
              left: 0,
              right: 0,
              child: Container(
                padding: EdgeInsets.fromLTRB(
                  12,
                  MediaQuery.paddingOf(context).top + 8,
                  12,
                  12,
                ),
                decoration: const BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.topCenter,
                    end: Alignment.bottomCenter,
                    colors: <Color>[Color(0xCC000000), Color(0x00000000)],
                  ),
                ),
                child: Row(
                  children: [
                    _DarkGlassCircleButton(
                      icon: Icons.close_rounded,
                      semanticLabel: 'Close image viewer',
                      onTap: () => Navigator.of(context).pop(),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              color: Colors.white,
                              fontSize: 16,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                          if (sizeLabel.isNotEmpty)
                            Text(
                              sizeLabel,
                              style: const TextStyle(
                                color: Colors.white70,
                                fontSize: 12,
                              ),
                            ),
                        ],
                      ),
                    ),
                    if (exists) ...[
                      const SizedBox(width: 8),
                      _DarkGlassCircleButton(
                        icon: _saving
                            ? Icons.hourglass_top_rounded
                            : Icons.download_rounded,
                        semanticLabel: 'Save image',
                        onTap: () => unawaited(_saveToGallery()),
                      ),
                      const SizedBox(width: 8),
                      _DarkGlassCircleButton(
                        icon: Icons.open_in_new_rounded,
                        semanticLabel: 'Open image in app',
                        onTap: () => unawaited(_openExternal()),
                      ),
                    ],
                  ],
                ),
              ),
            ),
        ],
      ),
    );
  }
}

class DocumentViewerScreen extends StatefulWidget {
  const DocumentViewerScreen({
    super.key,
    required this.controller,
    required this.message,
  });

  final SheChatController controller;
  final ChatMessage message;

  @override
  State<DocumentViewerScreen> createState() => _DocumentViewerScreenState();
}

class _DocumentViewerScreenState extends State<DocumentViewerScreen> {
  static const Set<String> _textExtensions = <String>{
    'txt',
    'md',
    'json',
    'csv',
    'log',
    'xml',
    'yaml',
    'yml',
    'ini',
    'conf',
    'html',
    'htm',
    'css',
    'js',
    'ts',
    'dart',
    'kt',
    'swift',
    'py',
    'java',
  };

  String? _textPreview;
  bool _textLoaded = false;
  bool _saving = false;

  @override
  void initState() {
    super.initState();
    _loadPreviewIfText();
  }

  void _loadPreviewIfText() {
    final path = widget.message.attachmentPath;
    if (path == null || path.isEmpty) {
      _textLoaded = true;
      return;
    }
    final file = File(path);
    if (!file.existsSync()) {
      _textLoaded = true;
      return;
    }
    final length = file.lengthSync();
    final name = (widget.message.fileName ?? file.path).toLowerCase();
    final ext = name.contains('.') ? name.split('.').last : '';
    final mime = (widget.message.mimeType ?? '').toLowerCase();
    final maybeText = mime.startsWith('text/') ||
        mime.contains('json') ||
        mime.contains('xml') ||
        mime.contains('csv') ||
        _textExtensions.contains(ext);

    if (length <= 512 * 1024 && (maybeText || length <= 32768)) {
      try {
        final bytes = file.readAsBytesSync();
        final hasNull = bytes.any((b) => b == 0);
        if (!hasNull) {
          _textPreview = utf8.decode(bytes);
        }
      } catch (_) {
        // Binary or non-UTF8 file -> skip text preview cleanly.
      }
    }
    _textLoaded = true;
  }

  Future<void> _openWithSystemApp({bool allowExecutable = false}) async {
    final status = await widget.controller.openAttachmentExternally(
      widget.message,
      allowExecutable: allowExecutable,
    );
    if (!mounted) return;

    if (status == 'BLOCKED_EXECUTABLE') {
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          backgroundColor: Colors.white,
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(24)),
          title: const Text(
            'Security Warning',
            style: TextStyle(fontWeight: FontWeight.w700, color: Colors.black),
          ),
          content: const Text(
            'This file is an app installer or executable received over the mesh. '
            'Only open installers from peers whose QR identity you trust.',
            style: TextStyle(color: Colors.black87, height: 1.35),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(false),
              child: const Text('Cancel'),
            ),
            FilledButton(
              style: FilledButton.styleFrom(backgroundColor: const Color(0xFFFF3B30)),
              onPressed: () => Navigator.of(ctx).pop(true),
              child: const Text('Open Anyway'),
            ),
          ],
        ),
      );
      if (confirmed == true && mounted) {
        await _openWithSystemApp(allowExecutable: true);
      }
      return;
    }

    if (status != 'OK') {
      final msg = switch (status) {
        'NO_APP' =>
          'No app on this device is registered to open this file type. Save to Downloads to view or transfer.',
        'NOT_FOUND' => 'Local file is no longer present on disk.',
        _ => 'Unable to open document ($status).',
      };
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(msg)));
    }
  }

  Future<void> _saveToDownloads() async {
    if (_saving) return;
    setState(() => _saving = true);
    final saved = await widget.controller.saveAttachmentToDevice(widget.message);
    if (!mounted) return;
    setState(() => _saving = false);
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          saved != null
              ? 'Saved to $saved'
              : 'Could not save document to Downloads.',
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final path = widget.message.attachmentPath;
    final file = path != null && path.isNotEmpty ? File(path) : null;
    final exists = file != null && file.existsSync();
    final fileName = widget.message.fileName ?? 'Document';
    final ext = fileName.contains('.')
        ? fileName.split('.').last.toUpperCase()
        : 'FILE';
    final sizeText = formatAttachmentSize(
      widget.message.attachmentBytes ?? (exists ? file.lengthSync() : null),
    );

    return Scaffold(
      backgroundColor: const Color(0xFFF2F2F7),
      appBar: AppBar(
        backgroundColor: Colors.white,
        foregroundColor: Colors.black,
        elevation: 0,
        title: const Text(
          'Document Viewer',
          style: TextStyle(fontWeight: FontWeight.w600, fontSize: 17),
        ),
        actions: [
          if (_textPreview != null)
            IconButton(
              tooltip: 'Copy text',
              icon: const Icon(Icons.copy_rounded, color: Color(0xFF007AFF)),
              onPressed: () {
                Clipboard.setData(ClipboardData(text: _textPreview!));
                ScaffoldMessenger.of(context).showSnackBar(
                  const SnackBar(content: Text('Document text copied')),
                );
              },
            ),
        ],
      ),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(16, 16, 16, 32),
        children: [
          Container(
            padding: const EdgeInsets.all(18),
            decoration: BoxDecoration(
              color: Colors.white,
              borderRadius: BorderRadius.circular(24),
            ),
            child: Row(
              children: [
                Container(
                  width: 54,
                  height: 62,
                  decoration: BoxDecoration(
                    gradient: const LinearGradient(
                      begin: Alignment.topLeft,
                      end: Alignment.bottomRight,
                      colors: <Color>[Color(0xFF409CFF), Color(0xFF007AFF)],
                    ),
                    borderRadius: BorderRadius.circular(14),
                  ),
                  child: Center(
                    child: Text(
                      ext.length > 5 ? ext.substring(0, 5) : ext,
                      style: const TextStyle(
                        color: Colors.white,
                        fontWeight: FontWeight.w700,
                        fontSize: 13,
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: 14),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        fileName,
                        style: const TextStyle(
                          fontSize: 17,
                          fontWeight: FontWeight.w600,
                          color: Colors.black,
                        ),
                      ),
                      const SizedBox(height: 4),
                      Text(
                        [
                          if (sizeText.isNotEmpty) sizeText,
                          if (widget.message.mimeType != null)
                            widget.message.mimeType!,
                        ].join(' · '),
                        style: const TextStyle(
                          fontSize: 13,
                          color: Color(0xBF3C3C43),
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 14),
          if (!exists)
            Container(
              padding: const EdgeInsets.all(18),
              decoration: BoxDecoration(
                color: Colors.white,
                borderRadius: BorderRadius.circular(24),
              ),
              child: const Text(
                'This attachment file is no longer cached on disk (cleared by Stealth mode or storage cleanup).',
                style: TextStyle(fontSize: 15, color: Color(0xBF3C3C43), height: 1.4),
              ),
            )
          else ...[
            Row(
              children: [
                Expanded(
                  child: FilledButton.icon(
                    style: FilledButton.styleFrom(
                      backgroundColor: const Color(0xFF007AFF),
                      padding: const EdgeInsets.symmetric(vertical: 14),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(20),
                      ),
                    ),
                    onPressed: () => unawaited(_openWithSystemApp()),
                    icon: const Icon(Icons.open_in_new_rounded, size: 19),
                    label: const Text(
                      'Open with App',
                      style: TextStyle(fontWeight: FontWeight.w600),
                    ),
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: OutlinedButton.icon(
                    style: OutlinedButton.styleFrom(
                      foregroundColor: const Color(0xFF007AFF),
                      side: const BorderSide(color: Color(0x4D007AFF)),
                      padding: const EdgeInsets.symmetric(vertical: 14),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(20),
                      ),
                    ),
                    onPressed: _saving ? null : () => unawaited(_saveToDownloads()),
                    icon: Icon(
                      _saving ? Icons.hourglass_top_rounded : Icons.download_rounded,
                      size: 19,
                    ),
                    label: Text(
                      _saving ? 'Saving…' : 'Save File',
                      style: const TextStyle(fontWeight: FontWeight.w600),
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 14),
            Container(
              padding: const EdgeInsets.all(16),
              decoration: BoxDecoration(
                color: Colors.white,
                borderRadius: BorderRadius.circular(24),
              ),
              child: !_textLoaded
                  ? const Center(
                      child: Padding(
                        padding: EdgeInsets.all(24),
                        child: CircularProgressIndicator(color: Color(0xFF007AFF)),
                      ),
                    )
                  : (_textPreview != null
                      ? Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            const Text(
                              'IN-APP PREVIEW',
                              style: TextStyle(
                                fontSize: 12,
                                fontWeight: FontWeight.w600,
                                color: Color(0xBF3C3C43),
                              ),
                            ),
                            const SizedBox(height: 8),
                            SelectableText(
                              _textPreview!,
                              style: const TextStyle(
                                fontFamily: 'monospace',
                                fontSize: 13,
                                color: Colors.black87,
                                height: 1.42,
                              ),
                            ),
                          ],
                        )
                      : const Text(
                          'Binary document ready. Tap "Open with App" to view it with your device PDF, Office, or document reader, or tap "Save File" to export it to Downloads.',
                          style: TextStyle(
                            fontSize: 14.5,
                            color: Color(0xBF3C3C43),
                            height: 1.45,
                          ),
                        )),
            ),
          ],
        ],
      ),
    );
  }
}

class _DarkGlassCircleButton extends StatelessWidget {
  const _DarkGlassCircleButton({
    required this.icon,
    required this.semanticLabel,
    required this.onTap,
  });

  final IconData icon;
  final String semanticLabel;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Semantics(
      button: true,
      label: semanticLabel,
      child: GestureDetector(
        onTap: onTap,
        child: Container(
          width: 40,
          height: 40,
          decoration: BoxDecoration(
            color: Colors.white.withValues(alpha: 0.16),
            shape: BoxShape.circle,
            border: Border.all(
              color: Colors.white.withValues(alpha: 0.22),
              width: 0.8,
            ),
          ),
          child: Icon(icon, color: Colors.white, size: 20),
        ),
      ),
    );
  }
}
