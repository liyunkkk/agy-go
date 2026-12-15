import 'dart:convert';

import 'package:acp_client/acp_client.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../state/system_state.dart';
import '../common/app_sheet.dart';
import '../common/brief_notice.dart';
import '../common/expand_reveal.dart';
import '../common/list_page_row.dart';
import '../theme/theme.dart';

/// A single file explicitly delivered by the agent via `phone_deliver_file`.
class DeliveredFileItem {
  const DeliveredFileItem({
    required this.filename,
    required this.hostPath,
    this.originalPath = '',
    this.downloadPath,
    this.description = '',
    this.sizeBytes = 0,
    this.mimeType = '',
    this.sha256,
  });

  final String filename;
  final String hostPath;
  final String originalPath;
  final String? downloadPath;
  final String description;
  final int sizeBytes;
  final String mimeType;
  final String? sha256;

  String get effectivePath => hostPath.isNotEmpty
      ? hostPath
      : (downloadPath != null && downloadPath!.isNotEmpty)
      ? downloadPath!
      : originalPath;

  String get displayPath =>
      (downloadPath != null && downloadPath!.isNotEmpty)
      ? downloadPath!
      : (originalPath.isNotEmpty ? originalPath : hostPath);

  String get extension {
    final dot = filename.lastIndexOf('.');
    if (dot < 0 || dot == filename.length - 1) return '';
    return filename.substring(dot + 1).toLowerCase();
  }

  bool get isApk =>
      extension == 'apk' || mimeType == 'application/vnd.android.package-archive';

  bool get isImage => const {
    'png',
    'jpg',
    'jpeg',
    'webp',
    'gif',
    'bmp',
  }.contains(extension);

  bool get isTextPreviewable => const {
    'md',
    'markdown',
    'txt',
    'log',
    'json',
    'yaml',
    'yml',
    'xml',
    'html',
    'htm',
    'csv',
    'dart',
    'kt',
    'py',
    'sh',
    'js',
    'ts',
  }.contains(extension);

  String get badgeLabel {
    if (isApk) return 'APK';
    if (isImage) return 'IMG';
    return switch (extension) {
      'zip' || 'gz' || 'tar' || '7z' || 'rar' => 'ZIP',
      'pdf' => 'PDF',
      'md' || 'markdown' => 'MD',
      'txt' || 'log' => 'TXT',
      'json' => 'JSON',
      'html' || 'htm' => 'HTML',
      'mp4' || 'mov' || 'mkv' => 'MP4',
      'mp3' || 'wav' || 'flac' => 'AUDIO',
      'doc' || 'docx' => 'DOC',
      'xls' || 'xlsx' || 'csv' => 'XLS',
      'ppt' || 'pptx' => 'PPT',
      '' => 'FILE',
      final ext => ext.length <= 4 ? ext.toUpperCase() : 'FILE',
    };
  }

  String get typeSummary {
    final kind = switch (extension) {
      'apk' => '安装包',
      'zip' || 'gz' || 'tar' || '7z' || 'rar' => '压缩包',
      'pdf' => '文档',
      'png' || 'jpg' || 'jpeg' || 'webp' || 'gif' => '图片',
      'mp4' || 'mov' || 'mkv' => '视频',
      'mp3' || 'wav' || 'flac' => '音频',
      'md' || 'markdown' || 'txt' || 'log' => '文本',
      _ => '文件',
    };
    final parts = <String>[kind];
    if (extension.isNotEmpty) parts.add(extension.toUpperCase());
    if (sizeBytes > 0) parts.add(formatDeliveredBytes(sizeBytes));
    return parts.join(' · ');
  }

  String get subtitle {
    if (description.isNotEmpty) {
      if (sizeBytes > 0 && !description.contains('MB') && !description.contains('KB')) {
        return '$description · ${formatDeliveredBytes(sizeBytes)}';
      }
      return description;
    }
    return typeSummary;
  }
}

String formatDeliveredBytes(int bytes) {
  if (bytes < 1024) return '$bytes B';
  if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
  if (bytes < 1024 * 1024 * 1024) {
    return '${(bytes / (1024 * 1024)).toStringAsFixed(2)} MB';
  }
  return '${(bytes / (1024 * 1024 * 1024)).toStringAsFixed(2)} GB';
}

/// Extracts all successfully delivered files from an assistant turn's tool calls.
List<DeliveredFileItem> extractDeliveredFiles(List<AcpToolCall> toolCalls) {
  final out = <DeliveredFileItem>[];
  final seen = <String, int>{};

  void addParsed(Map<String, dynamic> map) {
    if (map['delivered'] != true) return;
    final filename = (map['filename'] as String?)?.trim() ?? '';
    final hostPath = (map['hostPath'] as String?)?.trim() ?? '';
    final originalPath = (map['path'] as String?)?.trim() ?? '';
    final downloadPath = (map['downloadPath'] as String?)?.trim();
    if (filename.isEmpty && hostPath.isEmpty && originalPath.isEmpty) return;
    final resolvedName = filename.isNotEmpty
        ? filename
        : (hostPath.isNotEmpty ? hostPath : originalPath).split('/').last;
    final sizeRaw = map['sizeBytes'];
    final sizeBytes = sizeRaw is int
        ? sizeRaw
        : sizeRaw is num
        ? sizeRaw.toInt()
        : int.tryParse(sizeRaw?.toString() ?? '') ?? 0;
    final item = DeliveredFileItem(
      filename: resolvedName,
      hostPath: hostPath,
      originalPath: originalPath,
      downloadPath: downloadPath?.isNotEmpty == true ? downloadPath : null,
      description: (map['description'] as String?)?.trim() ?? '',
      sizeBytes: sizeBytes,
      mimeType: (map['mimeType'] as String?)?.trim() ?? '',
      sha256: (map['sha256'] as String?)?.trim(),
    );
    final key = hostPath.isNotEmpty ? hostPath : resolvedName;
    final existingIdx = seen[key];
    if (existingIdx != null) {
      out[existingIdx] = item;
    } else {
      seen[key] = out.length;
      out.add(item);
    }
  }

  void tryParseText(String text) {
    final trimmed = text.trim();
    if (!trimmed.startsWith('{') || !trimmed.contains('"delivered"')) return;
    try {
      final decoded = jsonDecode(trimmed);
      if (decoded is Map) {
        addParsed(Map<String, dynamic>.from(decoded));
      }
    } catch (_) {}
  }

  void inspectObject(Object? obj) {
    if (obj == null) return;
    if (obj is Map) {
      final map = Map<String, dynamic>.from(obj);
      if (map['delivered'] == true) {
        addParsed(map);
        return;
      }
      final content = map['content'];
      if (content is List) {
        for (final entry in content) {
          inspectObject(entry);
        }
      }
      final text = map['text'];
      if (text is String) tryParseText(text);
    } else if (obj is List) {
      for (final entry in obj) {
        inspectObject(entry);
      }
    } else if (obj is String) {
      tryParseText(obj);
    }
  }

  for (final tc in toolCalls) {
    if (tc.status == AcpToolStatus.failed) continue;
    final hint = '${tc.name ?? ''} ${tc.title}'.toLowerCase();
    final isDeliverCall = hint.contains('phone_deliver_file') ||
        hint.contains('deliver_file');
    if (!isDeliverCall && tc.rawOutput == null && tc.content.isEmpty) continue;

    inspectObject(tc.rawOutput);
    for (final item in tc.content) {
      if (item is AcpBlockToolContent && item.block is AcpTextBlock) {
        tryParseText((item.block as AcpTextBlock).text);
      }
    }
  }

  return out;
}

/// DSH Go-style deliverable card shown below a turn when the agent calls `phone_deliver_file`:
///
/// ```
/// ┌──────────────────────────────────────┐
/// │ 📦 交付了 1 个文件                    │
/// │ [APK] agy-go-arm64.apk           ··· │
/// │       AGY Go Droidspaces 版 · 14.7MB │
/// └──────────────────────────────────────┘
/// ```
class DeliveredFilesCard extends StatefulWidget {
  const DeliveredFilesCard({
    super.key,
    required this.files,
    this.onOpenTarget,
    this.onPreviewFile,
  });

  final List<DeliveredFileItem> files;
  final void Function(String target, {String? title})? onOpenTarget;
  final void Function(String target, {String? title})? onPreviewFile;

  static const int shownCount = 4;

  @override
  State<DeliveredFilesCard> createState() => _DeliveredFilesCardState();
}

class _DeliveredFilesCardState extends State<DeliveredFilesCard> {
  bool _expanded = false;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final dsh = DshColors.of(context);
    final files = widget.files;
    if (files.isEmpty) return const SizedBox.shrink();

    final collapsible = files.length > DeliveredFilesCard.shownCount;
    final shown = collapsible
        ? files.sublist(0, DeliveredFilesCard.shownCount)
        : files;
    final more = collapsible
        ? files.sublist(DeliveredFilesCard.shownCount)
        : const <DeliveredFileItem>[];

    return GlassSurface(
      tier: GlassTier.card,
      borderRadius: AppShape.radiusMd,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 10, 12, 8),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            Row(
              children: [
                Icon(
                  Icons.inventory_2_outlined,
                  size: 16,
                  color: scheme.onSurface,
                ),
                const SizedBox(width: 7),
                Expanded(
                  child: Text(
                    '交付了 ${files.length} 个文件',
                    style: theme.textTheme.labelLarge?.copyWith(
                      color: scheme.onSurface,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
            for (final file in shown)
              _DeliveredFileRow(
                key: ValueKey(file.effectivePath),
                file: file,
                onOpenTarget: widget.onOpenTarget,
              ),
            if (collapsible) ...[
              ExpandReveal(
                open: _expanded,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    for (final file in more)
                      _DeliveredFileRow(
                        key: ValueKey(file.effectivePath),
                        file: file,
                        onOpenTarget: widget.onOpenTarget,
                      ),
                  ],
                ),
              ),
              InkWell(
                onTap: () => setState(() => _expanded = !_expanded),
                borderRadius: AppShape.radiusSm,
                child: Padding(
                  padding: const EdgeInsets.symmetric(vertical: 6),
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      Text(
                        _expanded ? '收起' : '全部 ${files.length} 个文件',
                        style: theme.textTheme.labelMedium?.copyWith(
                          color: dsh.textTertiary,
                        ),
                      ),
                      const SizedBox(width: 4),
                      AnimatedRotation(
                        turns: _expanded ? 0.5 : 0,
                        duration: const Duration(milliseconds: 180),
                        child: Icon(
                          Icons.keyboard_arrow_down_rounded,
                          size: 16,
                          color: dsh.textTertiary,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _DeliveredFileRow extends ConsumerStatefulWidget {
  const _DeliveredFileRow({
    super.key,
    required this.file,
    this.onOpenTarget,
  });

  final DeliveredFileItem file;
  final void Function(String target, {String? title})? onOpenTarget;

  @override
  ConsumerState<_DeliveredFileRow> createState() => _DeliveredFileRowState();
}

class _DeliveredFileRowState extends ConsumerState<_DeliveredFileRow> {
  String? _statusMessage;
  bool _busy = false;

  Future<void> _openPrimary() async {
    if (_busy) return;
    final file = widget.file;
    final path = file.effectivePath;
    if (path.isEmpty) {
      showBriefNotice(context, '文件路径不可用');
      return;
    }
    if ((file.isImage || file.isTextPreviewable) &&
        widget.onOpenTarget != null) {
      widget.onOpenTarget!(path, title: file.filename);
      return;
    }
    await _openExternal(chooser: false);
  }

  Future<void> _openExternal({required bool chooser}) async {
    if (_busy) return;
    final file = widget.file;
    final path = file.effectivePath;
    if (path.isEmpty) return;
    setState(() {
      _busy = true;
      _statusMessage = file.isApk && !chooser ? '正在调起安装…' : '正在打开…';
    });
    try {
      await ref.read(systemToolsProvider.notifier).openLocalFile(
        path,
        mimeType: file.mimeType.isNotEmpty ? file.mimeType : null,
        chooser: chooser,
      );
      if (!mounted) return;
      setState(() {
        _busy = false;
        _statusMessage = null;
      });
    } catch (e) {
      if (!mounted) return;
      final msg = e is PlatformException
          ? (e.message ?? e.code)
          : e.toString();
      setState(() {
        _busy = false;
        _statusMessage = msg;
      });
      showBriefNotice(context, msg);
    }
  }

  Future<void> _shareFile() async {
    if (_busy) return;
    final file = widget.file;
    final path = file.effectivePath;
    if (path.isEmpty) return;
    setState(() {
      _busy = true;
      _statusMessage = '正在准备分享…';
    });
    try {
      await ref.read(systemToolsProvider.notifier).shareLocalFile(
        path,
        title: file.filename,
        mimeType: file.mimeType.isNotEmpty ? file.mimeType : null,
      );
      if (!mounted) return;
      setState(() {
        _busy = false;
        _statusMessage = null;
      });
    } catch (e) {
      if (!mounted) return;
      final msg = e is PlatformException
          ? (e.message ?? e.code)
          : e.toString();
      setState(() {
        _busy = false;
        _statusMessage = msg;
      });
      showBriefNotice(context, msg);
    }
  }

  Future<void> _saveToDownloads() async {
    if (_busy) return;
    final file = widget.file;
    final path = file.effectivePath;
    if (path.isEmpty) return;
    setState(() {
      _busy = true;
      _statusMessage = '正在保存到「下载」…';
    });
    try {
      final saved = await ref
          .read(systemToolsProvider.notifier)
          .saveFileToDownloads(path, filename: file.filename);
      if (!mounted) return;
      final notice = saved != null && saved.isNotEmpty
          ? '已保存：$saved'
          : '已保存到 Download/agy-worker';
      setState(() {
        _busy = false;
        _statusMessage = '已保存到「下载」';
      });
      showBriefNotice(context, notice);
    } catch (e) {
      if (!mounted) return;
      final msg = e is PlatformException
          ? (e.message ?? e.code)
          : e.toString();
      setState(() {
        _busy = false;
        _statusMessage = msg;
      });
      showBriefNotice(context, msg);
    }
  }

  Future<void> _copyPath() async {
    await Clipboard.setData(ClipboardData(text: widget.file.displayPath));
    if (!mounted) return;
    showBriefNotice(context, '已复制路径');
  }

  Future<void> _openActionsMenu() async {
    final file = widget.file;
    final action = await showAppSheet<String>(
      context,
      isScrollControlled: true,
      builder: (sheet) => SafeArea(
        top: false,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 4, 16, 10),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    file.filename,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: Theme.of(sheet).textTheme.titleSmall?.copyWith(
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    file.typeSummary,
                    style: Theme.of(sheet).textTheme.bodySmall?.copyWith(
                      color: Theme.of(sheet).colorScheme.onSurfaceVariant,
                    ),
                  ),
                ],
              ),
            ),
            SheetGroup(
              children: [
                ListPageRow(
                  icon: file.isApk
                      ? Icons.system_update_alt_rounded
                      : Icons.open_in_new_rounded,
                  title: file.isApk ? '安装应用' : '打开',
                  chevron: false,
                  onTap: () => Navigator.of(sheet).pop('open'),
                ),
                ListPageRow(
                  icon: Icons.apps_rounded,
                  title: '用其他应用打开',
                  chevron: false,
                  onTap: () => Navigator.of(sheet).pop('open_with'),
                ),
                ListPageRow(
                  icon: AppIcons.share,
                  title: '分享',
                  chevron: false,
                  onTap: () => Navigator.of(sheet).pop('share'),
                ),
                ListPageRow(
                  icon: Icons.download_rounded,
                  title: '存到「下载」',
                  chevron: false,
                  onTap: () => Navigator.of(sheet).pop('save'),
                ),
                ListPageRow(
                  icon: AppIcons.copy,
                  title: '复制路径',
                  chevron: false,
                  onTap: () => Navigator.of(sheet).pop('copy'),
                ),
              ],
            ),
          ],
        ),
      ),
    );
    if (!mounted || action == null) return;
    switch (action) {
      case 'open':
        await _openPrimary();
      case 'open_with':
        await _openExternal(chooser: true);
      case 'share':
        await _shareFile();
      case 'save':
        await _saveToDownloads();
      case 'copy':
        await _copyPath();
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final dsh = DshColors.of(context);
    final file = widget.file;
    final dark = theme.brightness == Brightness.dark;

    final badgeBg = file.isApk
        ? scheme.primaryContainer.withValues(alpha: dark ? 0.55 : 0.75)
        : scheme.surfaceContainerHighest.withValues(alpha: dark ? 0.65 : 0.9);
    final badgeFg = file.isApk
        ? scheme.onPrimaryContainer
        : scheme.onSurfaceVariant;

    return Material(
      type: MaterialType.transparency,
      child: InkWell(
        onTap: _openPrimary,
        onLongPress: _openActionsMenu,
        borderRadius: AppShape.radiusSm,
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 6, horizontal: 2),
          child: Row(
            children: [
              SizedBox.square(
                dimension: 40,
                child: DecoratedBox(
                  decoration: ShapeDecoration(
                    color: badgeBg,
                    shape: Squircle.border(10),
                  ),
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      Icon(
                        file.isApk
                            ? Icons.android_rounded
                            : file.isImage
                            ? Icons.image_outlined
                            : Icons.insert_drive_file_outlined,
                        size: 16,
                        color: badgeFg,
                      ),
                      const SizedBox(height: 1),
                      Text(
                        file.badgeLabel,
                        style: theme.textTheme.labelSmall?.copyWith(
                          fontSize: 9,
                          fontWeight: FontWeight.w700,
                          color: badgeFg,
                          height: 1.0,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      file.filename,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.bodyMedium?.copyWith(
                        fontWeight: FontWeight.w600,
                        color: scheme.onSurface,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      _statusMessage ?? file.subtitle,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: _busy ? scheme.primary : dsh.textTertiary,
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 4),
              if (_busy)
                SizedBox.square(
                  dimension: 18,
                  child: CircularProgressIndicator(
                    strokeWidth: 2,
                    color: scheme.primary,
                  ),
                )
              else
                IconButton(
                  icon: Icon(
                    Icons.more_horiz_rounded,
                    size: 20,
                    color: dsh.textTertiary,
                  ),
                  visualDensity: VisualDensity.compact,
                  tooltip: '更多操作',
                  onPressed: _openActionsMenu,
                ),
            ],
          ),
        ),
      ),
    );
  }
}
