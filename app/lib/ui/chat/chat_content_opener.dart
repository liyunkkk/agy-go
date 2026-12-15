import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/foundation.dart'
    show compute, defaultTargetPlatform, kIsWeb;
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:gpt_markdown/gpt_markdown.dart';
import 'package:material_ui/material_ui.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../state/hosts_state.dart';
import '../../state/runtime_state.dart';
import '../../state/system_state.dart';
import '../../state/workspace_state.dart';
import '../../state/workspaces_state.dart';
import '../common/brief_notice.dart';
import '../shell/page_frame.dart';
import '../theme/theme.dart';
import '../workspace/workspace_screen.dart';
import 'rich_file_preview.dart';
import 'tool_format.dart';

enum ChatLinkKind {
  webUrl,
  mailto,
  tel,
  imageDataUri,
  imageFile,
  localFile,
  unsupported,
}

class ParsedChatTarget {
  const ParsedChatTarget({
    required this.kind,
    required this.raw,
    this.uri,
    this.resolvedPath,
    this.line,
    this.endLine,
    this.displayName = '',
  });

  final ChatLinkKind kind;
  final String raw;
  final Uri? uri;
  final String? resolvedPath;
  final int? line;
  final int? endLine;
  final String displayName;
}

const _kImageExtensions = <String>{
  'png',
  'jpg',
  'jpeg',
  'webp',
  'gif',
  'bmp',
  'heic',
  'heif',
  'avif',
};

const _kBinaryExtensions = <String>{
  'pdf',
  'apk',
  'zip',
  'tar',
  'gz',
  'tgz',
  'bz2',
  'xz',
  '7z',
  'rar',
  'mp4',
  'mov',
  'mkv',
  'avi',
  'webm',
  'mp3',
  'wav',
  'flac',
  'm4a',
  'ogg',
  'aac',
  'doc',
  'docx',
  'xls',
  'xlsx',
  'ppt',
  'pptx',
  'epub',
  'so',
  'dex',
  'jar',
  'wasm',
  'exe',
  'dmg',
  'iso',
  'bin',
  'db',
  'sqlite',
  'ttf',
  'otf',
  'woff',
  'woff2',
};

const _kMarkdownExtensions = <String>{'md', 'markdown', 'mdx'};
const _kHtmlExtensions = <String>{'html', 'htm'};
const _kCsvExtensions = <String>{'csv', 'tsv'};
const _kZipExtensions = <String>{'zip', 'jar'};

final _kSchemeRe = RegExp(r'^([a-zA-Z][a-zA-Z0-9+.-]*):');
final _kLineFragmentRe = RegExp(
  r'#L?(\d+)(?:-L?(\d+))?$',
  caseSensitive: false,
);
final _kColonLineRe = RegExp(r':(\d+)(?:-(\d+))?$');

String _extensionOf(String path) {
  final stripped = path.split('?').first.split('#').first;
  final name = stripped.split('/').last;
  final dot = name.lastIndexOf('.');
  if (dot <= 0 || dot == name.length - 1) return '';
  return name.substring(dot + 1).toLowerCase();
}

bool isImageFilePath(String path) =>
    _kImageExtensions.contains(_extensionOf(path));

bool isLikelyBinaryFilePath(String path) =>
    _kBinaryExtensions.contains(_extensionOf(path));

bool isMarkdownFilePath(String path) =>
    _kMarkdownExtensions.contains(_extensionOf(path));

bool isHtmlFilePath(String path) =>
    _kHtmlExtensions.contains(_extensionOf(path));

bool isCsvFilePath(String path) =>
    _kCsvExtensions.contains(_extensionOf(path));

bool isZipFilePath(String path) =>
    _kZipExtensions.contains(_extensionOf(path));

String _basenameOf(String path) {
  final trimmed = path.endsWith('/') && path.length > 1
      ? path.substring(0, path.length - 1)
      : path;
  final idx = trimmed.lastIndexOf('/');
  return idx >= 0 ? trimmed.substring(idx + 1) : trimmed;
}

/// Parses a chat link, file URI, or workspace path into a structured target.
ParsedChatTarget parseChatTarget(
  String rawTarget, {
  String? workspaceCwd,
  String? homePath,
}) {
  var raw = rawTarget.trim();
  if (raw.length >= 2 &&
      ((raw.startsWith('<') && raw.endsWith('>')) ||
          (raw.startsWith('"') && raw.endsWith('"')) ||
          (raw.startsWith("'") && raw.endsWith("'")) ||
          (raw.startsWith('`') && raw.endsWith('`')))) {
    raw = raw.substring(1, raw.length - 1).trim();
  }
  if (raw.isEmpty) {
    return ParsedChatTarget(kind: ChatLinkKind.unsupported, raw: rawTarget);
  }

  // Handle data:image/... URIs (e.g. inline agent images).
  if (raw.toLowerCase().startsWith('data:image/')) {
    return ParsedChatTarget(
      kind: ChatLinkKind.imageDataUri,
      raw: raw,
      displayName: '图片',
    );
  }

  // Handle bare www.* domains as https web links.
  if (raw.toLowerCase().startsWith('www.')) {
    final parsed = Uri.tryParse('https://$raw');
    if (parsed != null && parsed.host.isNotEmpty) {
      return ParsedChatTarget(
        kind: ChatLinkKind.webUrl,
        raw: raw,
        uri: parsed,
        displayName: parsed.host,
      );
    }
  }

  final schemeMatch = _kSchemeRe.firstMatch(raw);
  if (schemeMatch != null) {
    final scheme = schemeMatch.group(1)!.toLowerCase();
    if (scheme == 'http' || scheme == 'https') {
      final parsed = Uri.tryParse(raw);
      if (parsed != null && parsed.hasAuthority) {
        return ParsedChatTarget(
          kind: ChatLinkKind.webUrl,
          raw: raw,
          uri: parsed,
          displayName: parsed.host,
        );
      }
      return ParsedChatTarget(kind: ChatLinkKind.unsupported, raw: raw);
    }
    if (scheme == 'mailto') {
      final parsed = Uri.tryParse(raw);
      return parsed != null
          ? ParsedChatTarget(
              kind: ChatLinkKind.mailto,
              raw: raw,
              uri: parsed,
              displayName: parsed.path,
            )
          : ParsedChatTarget(kind: ChatLinkKind.unsupported, raw: raw);
    }
    if (scheme == 'tel') {
      final parsed = Uri.tryParse(raw);
      return parsed != null
          ? ParsedChatTarget(
              kind: ChatLinkKind.tel,
              raw: raw,
              uri: parsed,
              displayName: parsed.path,
            )
          : ParsedChatTarget(kind: ChatLinkKind.unsupported, raw: raw);
    }
    if (scheme != 'file') {
      const unsafeSchemes = <String>{
        'javascript',
        'vbscript',
        'data',
        'intent',
        'content',
        'blob',
        'about',
      };
      // Filenames with `:line` / `:start-end` suffixes (e.g. `README.md:42`,
      // `pubspec.yaml:15-20`) match RFC 3986 scheme syntax because `.` is valid
      // in scheme names; let them fall through to the file path parser.
      if (!unsafeSchemes.contains(scheme) && _kColonLineRe.hasMatch(raw)) {
        // Fall through to file path parsing below.
      } else {
        // Reject potentially unsafe schemes (javascript:, intent:, content:, etc.).
        return ParsedChatTarget(kind: ChatLinkKind.unsupported, raw: raw);
      }
    }
  }

  // File URI or local/workspace file path (optional #L10-L20 or :10-20 suffix).
  var pathPart = raw;
  int? line;
  int? endLine;

  final hashMatch = _kLineFragmentRe.firstMatch(pathPart);
  if (hashMatch != null) {
    line = int.tryParse(hashMatch.group(1) ?? '');
    endLine = int.tryParse(hashMatch.group(2) ?? '');
    pathPart = pathPart.substring(0, hashMatch.start);
  } else {
    final hashIdx = pathPart.indexOf('#');
    if (hashIdx > 0) {
      pathPart = pathPart.substring(0, hashIdx);
    }
  }

  if (pathPart.toLowerCase().startsWith('file://')) {
    pathPart = pathPart.substring('file://'.length);
    if (pathPart.toLowerCase().startsWith('localhost/')) {
      pathPart = pathPart.substring('localhost'.length);
    }
    try {
      pathPart = Uri.decodeFull(pathPart);
    } catch (_) {}
  }

  if (line == null) {
    final colonMatch = _kColonLineRe.firstMatch(pathPart);
    if (colonMatch != null) {
      line = int.tryParse(colonMatch.group(1) ?? '');
      endLine = int.tryParse(colonMatch.group(2) ?? '');
      pathPart = pathPart.substring(0, colonMatch.start);
    }
  }

  if (pathPart == '~' && homePath != null && homePath.isNotEmpty) {
    pathPart = homePath;
  } else if (pathPart.startsWith('~/') &&
      homePath != null &&
      homePath.isNotEmpty) {
    final cleanHome = homePath.endsWith('/')
        ? homePath.substring(0, homePath.length - 1)
        : homePath;
    pathPart = '$cleanHome${pathPart.substring(1)}';
  }

  var resolved = normalizeToolPath(pathPart, baseCwd: workspaceCwd);
  if (!resolved.startsWith('/') &&
      workspaceCwd != null &&
      workspaceCwd.trim().isNotEmpty) {
    resolved = normalizeToolPath(
      '${workspaceCwd.trim()}/$resolved',
      baseCwd: workspaceCwd,
    );
  }
  if (resolved.startsWith('/sdcard/')) {
    resolved = '/storage/emulated/0${resolved.substring('/sdcard'.length)}';
  } else if (resolved == '/sdcard') {
    resolved = '/storage/emulated/0';
  }

  if (resolved.isEmpty) {
    return ParsedChatTarget(kind: ChatLinkKind.unsupported, raw: raw);
  }

  final kind = isImageFilePath(resolved)
      ? ChatLinkKind.imageFile
      : ChatLinkKind.localFile;

  return ParsedChatTarget(
    kind: kind,
    raw: raw,
    resolvedPath: resolved,
    line: line,
    endLine: endLine,
    displayName: _basenameOf(resolved),
  );
}

Uint8List? decodeDataImageUri(String dataUri) {
  final comma = dataUri.indexOf(',');
  if (comma <= 0 || comma >= dataUri.length - 1) return null;
  final header = dataUri.substring(0, comma).toLowerCase();
  if (!header.startsWith('data:image/') || !header.contains(';base64')) {
    return null;
  }
  try {
    final bytes = base64Decode(dataUri.substring(comma + 1).trim());
    return bytes.isNotEmpty ? bytes : null;
  } catch (_) {
    return null;
  }
}

/// Opens any link, image, or workspace/local file tapped inside chat messages
/// or tool call cards.
Future<void> openChatTarget(
  BuildContext context,
  WidgetRef ref,
  String rawTarget, {
  String? title,
  String? workspaceCwd,
  int? line,
}) async {
  final effectiveCwd =
      workspaceCwd ?? ref.read(effectiveWorkingDirProvider);
  final homePath = ref.read(localRuntimeProvider).status.homePath;
  final target = parseChatTarget(
    rawTarget,
    workspaceCwd: effectiveCwd,
    homePath: homePath,
  );
  final effectiveLine = line ?? target.line;

  switch (target.kind) {
    case ChatLinkKind.unsupported:
      showBriefNotice(context, '暂不支持打开此链接');
      return;

    case ChatLinkKind.webUrl:
    case ChatLinkKind.mailto:
    case ChatLinkKind.tel:
      final uri = target.uri!;
      var launched = false;
      try {
        launched = await launchUrl(uri, mode: LaunchMode.externalApplication);
      } catch (_) {}
      if (!launched) {
        try {
          launched = await launchUrl(uri, mode: LaunchMode.platformDefault);
        } catch (_) {}
      }
      if (!launched && context.mounted) {
        await Clipboard.setData(ClipboardData(text: uri.toString()));
        if (context.mounted) {
          showBriefNotice(context, '无法调用浏览器，已复制链接');
        }
      }
      return;

    case ChatLinkKind.imageDataUri:
      final bytes = decodeDataImageUri(target.raw);
      if (bytes == null) {
        showBriefNotice(context, '图片数据无法解码');
        return;
      }
      await openChatImageBytes(
        context,
        bytes,
        title: title?.trim().isNotEmpty == true ? title : '图片预览',
      );
      return;

    case ChatLinkKind.imageFile:
      final path = target.resolvedPath!;
      final isRemote = !ref.read(hostsProvider).active.isLocal;
      final isSaf = !isRemote && isSafGuestPath(path);
      if (!isRemote && !isSaf) {
        if (!await File(path).exists()) {
          if (context.mounted) {
            showBriefNotice(context, '未找到图片：${target.displayName}');
          }
          return;
        }
        if (!context.mounted) return;
        await Navigator.of(context).push(
          MaterialPageRoute<void>(
            builder: (_) => ChatImageViewerPage.file(
              filePath: path,
              title: title?.trim().isNotEmpty == true
                  ? title!
                  : target.displayName,
            ),
          ),
        );
      } else {
        await Navigator.of(context).push(
          MaterialPageRoute<void>(
            builder: (_) => ChatImageViewerPage.asyncBytes(
              title: title?.trim().isNotEmpty == true
                  ? title!
                  : target.displayName,
              subtitle: path,
              loader: () =>
                  ref.read(workspaceProvider.notifier).readFileBytes(path),
            ),
          ),
        );
      }
      return;

    case ChatLinkKind.localFile:
      final path = target.resolvedPath!;
      final isRemote = !ref.read(hostsProvider).active.isLocal;
      final isSaf = !isRemote && isSafGuestPath(path);
      final label = (title != null && title.trim().isNotEmpty && title != rawTarget)
          ? title.trim()
          : target.displayName;

      if (!isRemote && !isSaf) {
        if (await Directory(path).exists()) {
          if (!context.mounted) return;
          unawaited(ref.read(workspaceProvider.notifier).openDirectory(path));
          await Navigator.of(context).push(
            MaterialPageRoute<void>(builder: (_) => const WorkspaceScreen()),
          );
          return;
        }
        if (!await File(path).exists()) {
          if (context.mounted) {
            showBriefNotice(context, '未找到文件：${target.displayName}');
          }
          return;
        }
        if (!context.mounted) return;
        if (isLikelyBinaryFilePath(path) && !isZipFilePath(path)) {
          await _openLocalExternal(context, ref, path);
          return;
        }
      } else if (isLikelyBinaryFilePath(path) && !(isSaf && isZipFilePath(path))) {
        showBriefNotice(
          context,
          '${isSaf ? "SAF 外部" : "远程"}二进制文件暂不支持内置预览：${target.displayName}',
        );
        return;
      }

      if (!context.mounted) return;
      await Navigator.of(context).push(
        MaterialPageRoute<void>(
          builder: (_) => ChatFileViewerPage(
            filePath: path,
            title: label.isNotEmpty ? label : path,
            workspaceCwd: effectiveCwd,
            highlightLine: effectiveLine,
            isRemote: isRemote || isSaf,
          ),
        ),
      );
      return;
  }
}

Future<void> _openLocalExternal(
  BuildContext context,
  WidgetRef ref,
  String path,
) async {
  if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) {
    showBriefNotice(context, '当前平台不支持调用外部应用打开');
    return;
  }
  try {
    await ref.read(systemToolsProvider.notifier).openLocalFile(path);
  } on PlatformException catch (e) {
    if (context.mounted) {
      showBriefNotice(context, e.message ?? '无法调用外部应用打开此文件');
    }
  } catch (e) {
    if (context.mounted) {
      showBriefNotice(context, '打开失败：$e');
    }
  }
}

Future<void> openChatImageBytes(
  BuildContext context,
  Uint8List bytes, {
  String? title,
  String? mimeType,
}) {
  return Navigator.of(context).push(
    MaterialPageRoute<void>(
      builder: (_) => ChatImageViewerPage.bytes(
        bytes: bytes,
        title: title?.trim().isNotEmpty == true ? title! : '图片预览',
        mimeType: mimeType ?? 'image/png',
      ),
    ),
  );
}

Future<void> openChatImageUrl(
  BuildContext context,
  String url, {
  String? title,
}) {
  return Navigator.of(context).push(
    MaterialPageRoute<void>(
      builder: (_) => ChatImageViewerPage.network(
        imageUrl: url,
        title: title?.trim().isNotEmpty == true ? title! : '图片预览',
      ),
    ),
  );
}

/// Interactive rounded image widget for [GptMarkdown.imageBuilder].
///
/// Supports `https://`/`http://`, `data:image/...;base64,...`, `file://...`,
/// local workspace paths, and remote SSH SFTP image paths — and opens the
/// fullscreen zoomable [ChatImageViewerPage] on tap.
class ChatMarkdownImage extends ConsumerStatefulWidget {
  const ChatMarkdownImage({
    super.key,
    required this.imageUrl,
    this.width,
    this.height,
    this.workspaceCwd,
  });

  final String imageUrl;
  final double? width;
  final double? height;
  final String? workspaceCwd;

  @override
  ConsumerState<ChatMarkdownImage> createState() => _ChatMarkdownImageState();
}

class _ChatMarkdownImageState extends ConsumerState<ChatMarkdownImage> {
  Future<Uint8List>? _remoteFuture;
  (bool, String)? _remoteKey;
  Uint8List? _cachedDataBytes;

  @override
  void initState() {
    super.initState();
    _prepareSource();
  }

  @override
  void didUpdateWidget(covariant ChatMarkdownImage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.imageUrl != widget.imageUrl ||
        oldWidget.workspaceCwd != widget.workspaceCwd) {
      _prepareSource();
    }
  }

  void _prepareSource() {
    _cachedDataBytes = null;
    _remoteFuture = null;
    _remoteKey = null;
    final raw = widget.imageUrl.trim();
    if (raw.toLowerCase().startsWith('data:image/')) {
      _cachedDataBytes = decodeDataImageUri(raw);
      return;
    }
    final target = parseChatTarget(
      raw,
      workspaceCwd: widget.workspaceCwd ?? ref.read(effectiveWorkingDirProvider),
      homePath: ref.read(localRuntimeProvider).status.homePath,
    );
    _syncRemoteFuture(
      target: target,
      isRemote: !ref.read(hostsProvider).active.isLocal,
    );
  }

  void _syncRemoteFuture({
    required ParsedChatTarget target,
    required bool isRemote,
  }) {
    final resolved = target.resolvedPath;
    final shouldLoadRemote =
        isRemote &&
        resolved != null &&
        (target.kind == ChatLinkKind.imageFile ||
            target.kind == ChatLinkKind.localFile);
    if (!shouldLoadRemote) {
      _remoteKey = null;
      _remoteFuture = null;
      return;
    }
    final key = (isRemote, resolved);
    if (_remoteKey == key && _remoteFuture != null) return;
    _remoteKey = key;
    _remoteFuture = ref
        .read(workspaceProvider.notifier)
        .readFileBytes(resolved);
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final dsh = DshColors.of(context);
    final cwd = widget.workspaceCwd ?? ref.watch(effectiveWorkingDirProvider);
    final homePath = ref.watch(localRuntimeProvider.select((s) => s.status.homePath));
    final isRemote = !ref.watch(hostsProvider.select((h) => h.active.isLocal));
    final target = parseChatTarget(
      widget.imageUrl,
      workspaceCwd: cwd,
      homePath: homePath,
    );
    _syncRemoteFuture(target: target, isRemote: isRemote);

    Widget buildFallback(String label) => Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerHighest.withValues(alpha: 0.6),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(
          color: scheme.outlineVariant.withValues(alpha: 0.5),
        ),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(AppIcons.imageBroken, size: 16, color: dsh.textTertiary),
          const SizedBox(width: 6),
          Flexible(
            child: Text(
              label,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: AppType.monoLabel(color: dsh.textTertiary),
            ),
          ),
        ],
      ),
    );

    Widget wrapInteractive(Widget child, VoidCallback onTap) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 6),
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: onTap,
          child: ClipRRect(
            borderRadius: BorderRadius.circular(12),
            child: ConstrainedBox(
              constraints: BoxConstraints(
                minWidth: 72,
                minHeight: 48,
                maxWidth: widget.width ?? double.infinity,
                maxHeight: widget.height ?? 280,
              ),
              child: Stack(
                alignment: Alignment.center,
                children: [
                  child,
                  Positioned(
                    right: 8,
                    bottom: 8,
                    child: IgnorePointer(
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 7,
                          vertical: 4,
                        ),
                        decoration: BoxDecoration(
                          color: Colors.black.withValues(alpha: 0.48),
                          borderRadius: BorderRadius.circular(999),
                        ),
                        child: const Icon(
                          AppIcons.preview,
                          size: 13,
                          color: Colors.white,
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      );
    }

    if (target.kind == ChatLinkKind.imageDataUri) {
      final bytes = _cachedDataBytes;
      if (bytes == null) return buildFallback('图片数据无法解码');
      return wrapInteractive(
        Image.memory(
          bytes,
          width: widget.width,
          height: widget.height,
          fit: BoxFit.contain,
          errorBuilder: (_, _, _) => buildFallback('图片无法显示'),
        ),
        () => unawaited(openChatImageBytes(context, bytes, title: '图片预览')),
      );
    }

    if (target.kind == ChatLinkKind.webUrl && target.uri != null) {
      final url = target.uri.toString();
      return wrapInteractive(
        Image.network(
          url,
          width: widget.width,
          height: widget.height,
          fit: BoxFit.contain,
          loadingBuilder: (ctx, child, progress) {
            if (progress == null) return child;
            return Container(
              height: 140,
              width: 220,
              color: scheme.surfaceContainerHighest.withValues(alpha: 0.45),
              child: const Center(
                child: SizedBox.square(
                  dimension: 20,
                  child: CircularProgressIndicator(strokeWidth: 2),
                ),
              ),
            );
          },
          errorBuilder: (_, _, _) => buildFallback(target.displayName),
        ),
        () => unawaited(openChatImageUrl(context, url, title: target.displayName)),
      );
    }

    if (target.resolvedPath case final path?) {
      if (!isRemote) {
        final file = File(path);
        if (!file.existsSync()) {
          return buildFallback('图片不存在：${target.displayName}');
        }
        return wrapInteractive(
          Image.file(
            file,
            width: widget.width,
            height: widget.height,
            fit: BoxFit.contain,
            errorBuilder: (_, _, _) => buildFallback(target.displayName),
          ),
          () => unawaited(
            Navigator.of(context).push(
              MaterialPageRoute<void>(
                builder: (_) => ChatImageViewerPage.file(
                  filePath: path,
                  title: target.displayName,
                ),
              ),
            ),
          ),
        );
      }

      return FutureBuilder<Uint8List>(
        future: _remoteFuture,
        builder: (ctx, snap) {
          if (snap.connectionState == ConnectionState.waiting) {
            return Container(
              height: 120,
              width: 200,
              decoration: BoxDecoration(
                color: scheme.surfaceContainerHighest.withValues(alpha: 0.45),
                borderRadius: BorderRadius.circular(12),
              ),
              child: const Center(
                child: SizedBox.square(
                  dimension: 20,
                  child: CircularProgressIndicator(strokeWidth: 2),
                ),
              ),
            );
          }
          final bytes = snap.data;
          if (bytes == null || bytes.isEmpty) {
            return buildFallback(target.displayName);
          }
          return wrapInteractive(
            Image.memory(
              bytes,
              width: widget.width,
              height: widget.height,
              fit: BoxFit.contain,
              errorBuilder: (_, _, _) => buildFallback(target.displayName),
            ),
            () => unawaited(
              openChatImageBytes(context, bytes, title: target.displayName),
            ),
          );
        },
      );
    }

    return buildFallback(widget.imageUrl);
  }
}

/// Full-screen zoomable lightbox viewer for chat images, tool screenshots,
/// and user image attachments.
class ChatImageViewerPage extends StatefulWidget {
  const ChatImageViewerPage._({
    required this.title,
    this.subtitle,
    this.bytes,
    this.filePath,
    this.imageUrl,
    this.loader,
    this.mimeType = 'image/png',
  });

  factory ChatImageViewerPage.bytes({
    required Uint8List bytes,
    String title = '图片预览',
    String mimeType = 'image/png',
  }) => ChatImageViewerPage._(
    title: title,
    bytes: bytes,
    mimeType: mimeType,
  );

  factory ChatImageViewerPage.file({
    required String filePath,
    String? title,
  }) => ChatImageViewerPage._(
    title: title ?? _basenameOf(filePath),
    subtitle: filePath,
    filePath: filePath,
  );

  factory ChatImageViewerPage.network({
    required String imageUrl,
    String title = '图片预览',
  }) => ChatImageViewerPage._(
    title: title,
    subtitle: imageUrl,
    imageUrl: imageUrl,
  );

  factory ChatImageViewerPage.asyncBytes({
    required Future<Uint8List> Function() loader,
    String title = '图片预览',
    String? subtitle,
  }) => ChatImageViewerPage._(
    title: title,
    subtitle: subtitle,
    loader: loader,
  );

  final String title;
  final String? subtitle;
  final Uint8List? bytes;
  final String? filePath;
  final String? imageUrl;
  final Future<Uint8List> Function()? loader;
  final String mimeType;

  @override
  State<ChatImageViewerPage> createState() => _ChatImageViewerPageState();
}

class _ChatImageViewerPageState extends State<ChatImageViewerPage> {
  final _transformCtrl = TransformationController();
  bool _chromeVisible = true;
  Uint8List? _loadedBytes;
  String? _loadError;
  bool _loading = false;
  TapDownDetails? _lastDoubleTapDetails;

  @override
  void initState() {
    super.initState();
    _loadedBytes = widget.bytes;
    if (widget.loader != null && _loadedBytes == null) {
      _loading = true;
      unawaited(_loadRemote());
    }
  }

  Future<void> _loadRemote() async {
    try {
      final data = await widget.loader!();
      if (!mounted) return;
      setState(() {
        _loadedBytes = data;
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loadError = '$e';
        _loading = false;
      });
    }
  }

  @override
  void dispose() {
    _transformCtrl.dispose();
    super.dispose();
  }

  void _toggleDoubleTapZoom(TapDownDetails details) {
    final currentScale = _transformCtrl.value.getMaxScaleOnAxis();
    if (currentScale > 1.2) {
      _transformCtrl.value = Matrix4.identity();
      return;
    }
    const targetScale = 2.6;
    final pos = details.localPosition;
    final matrix = Matrix4.identity();
    matrix.setEntry(0, 0, targetScale);
    matrix.setEntry(1, 1, targetScale);
    matrix.setEntry(0, 3, -pos.dx * (targetScale - 1));
    matrix.setEntry(1, 3, -pos.dy * (targetScale - 1));
    _transformCtrl.value = matrix;
  }

  Future<void> _shareCurrent() async {
    try {
      Uint8List? data = _loadedBytes;
      if (data == null && widget.filePath != null) {
        data = await File(widget.filePath!).readAsBytes();
      }
      if (data == null || data.isEmpty) {
        if (widget.imageUrl != null && mounted) {
          await Clipboard.setData(ClipboardData(text: widget.imageUrl!));
          if (mounted) showBriefNotice(context, '已复制图片链接');
        }
        return;
      }
      if (!mounted) return;
      final container = ProviderScope.containerOf(context, listen: false);
      final name = widget.title.contains('.')
          ? widget.title
          : '${widget.title}.png';
      await container.read(systemToolsProvider.notifier).shareBytes(
            bytes: data,
            filename: name,
            mimeType: widget.mimeType,
            title: '分享图片',
          );
    } catch (e) {
      if (mounted) showBriefNotice(context, '分享失败：$e');
    }
  }

  Future<void> _openExternal() async {
    if (widget.imageUrl != null) {
      final uri = Uri.tryParse(widget.imageUrl!);
      if (uri != null) {
        await launchUrl(uri, mode: LaunchMode.externalApplication);
      }
      return;
    }
    if (widget.filePath != null) {
      try {
        final container = ProviderScope.containerOf(context, listen: false);
        await container
            .read(systemToolsProvider.notifier)
            .openLocalFile(widget.filePath!);
      } catch (e) {
        if (mounted) showBriefNotice(context, '无法调用外部应用：$e');
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final padding = MediaQuery.paddingOf(context);
    final top = padding.top > 8 ? padding.top : 8.0;

    Widget imageBody;
    if (_loading) {
      imageBody = const Center(
        child: CircularProgressIndicator.adaptive(),
      );
    } else if (_loadError != null) {
      imageBody = Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Text(
            '无法加载图片：$_loadError',
            textAlign: TextAlign.center,
            style: const TextStyle(color: Colors.white70),
          ),
        ),
      );
    } else if (_loadedBytes != null) {
      imageBody = Image.memory(
        _loadedBytes!,
        fit: BoxFit.contain,
        errorBuilder: (_, _, _) => const Center(
          child: Text('图片数据损坏', style: TextStyle(color: Colors.white70)),
        ),
      );
    } else if (widget.filePath != null) {
      imageBody = Image.file(
        File(widget.filePath!),
        fit: BoxFit.contain,
        errorBuilder: (_, _, _) => const Center(
          child: Text('无法读取图片文件', style: TextStyle(color: Colors.white70)),
        ),
      );
    } else if (widget.imageUrl != null) {
      imageBody = Image.network(
        widget.imageUrl!,
        fit: BoxFit.contain,
        loadingBuilder: (ctx, child, progress) =>
            progress == null ? child : const Center(child: CircularProgressIndicator.adaptive()),
        errorBuilder: (_, _, _) => const Center(
          child: Text('网络图片加载失败', style: TextStyle(color: Colors.white70)),
        ),
      );
    } else {
      imageBody = const SizedBox.shrink();
    }

    final canShare = _loadedBytes != null ||
        widget.filePath != null ||
        widget.imageUrl != null;
    final canOpenExternal =
        widget.imageUrl != null ||
        (widget.filePath != null &&
            !kIsWeb &&
            defaultTargetPlatform == TargetPlatform.android);

    return AnnotatedRegion<SystemUiOverlayStyle>(
      value: SystemUiOverlayStyle.light,
      child: Scaffold(
        backgroundColor: Colors.black,
        body: Stack(
          fit: StackFit.expand,
          children: [
            GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: () => setState(() => _chromeVisible = !_chromeVisible),
              onDoubleTapDown: (d) => _lastDoubleTapDetails = d,
              onDoubleTap: () {
                final details = _lastDoubleTapDetails;
                if (details != null) {
                  _toggleDoubleTapZoom(details);
                }
              },
              child: InteractiveViewer(
                transformationController: _transformCtrl,
                minScale: 0.6,
                maxScale: 6.0,
                child: Center(child: imageBody),
              ),
            ),
            if (_chromeVisible)
              Positioned(
                top: top,
                left: 12,
                right: 12,
                height: 52,
                child: Row(
                  children: [
                    _DarkOverlayIconButton(
                      icon: AppIcons.back,
                      tooltip: '返回',
                      onTap: () => Navigator.of(context).maybePop(),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 14,
                          vertical: 8,
                        ),
                        decoration: BoxDecoration(
                          color: Colors.black.withValues(alpha: 0.54),
                          borderRadius: BorderRadius.circular(999),
                        ),
                        child: Text(
                          widget.title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            color: Colors.white,
                            fontSize: 14,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                    ),
                    if (canOpenExternal) ...[
                      const SizedBox(width: 8),
                      _DarkOverlayIconButton(
                        icon: AppIcons.openExternal,
                        tooltip: '用外部应用打开',
                        onTap: () => unawaited(_openExternal()),
                      ),
                    ],
                    if (canShare) ...[
                      const SizedBox(width: 8),
                      _DarkOverlayIconButton(
                        icon: AppIcons.share,
                        tooltip: '分享',
                        onTap: () => unawaited(_shareCurrent()),
                      ),
                    ],
                  ],
                ),
              ),
          ],
        ),
      ),
    );
  }
}

class _DarkOverlayIconButton extends StatelessWidget {
  const _DarkOverlayIconButton({
    required this.icon,
    required this.tooltip,
    required this.onTap,
  });

  final IconData icon;
  final String tooltip;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Tooltip(
      message: tooltip,
      child: Material(
        color: Colors.black.withValues(alpha: 0.54),
        shape: const CircleBorder(),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onTap,
          child: SizedBox.square(
            dimension: 42,
            child: Icon(icon, size: 20, color: Colors.white),
          ),
        ),
      ),
    );
  }
}

const int _kMaxDisplayLineChars = 2000;
const int _kIsolateLoadThresholdBytes = 32 * 1024;
const int _kMaxFullPreviewBytes = 4 * 1024 * 1024;
const int _kTruncatedPreviewBytes = 2 * 1024 * 1024;
const int _kMaxAutoMarkdownBytes = 256 * 1024;

class _LoadedFilePayload {
  const _LoadedFilePayload({
    required this.content,
    required this.lines,
    required this.maxLineChars,
    required this.totalBytes,
    required this.truncated,
  });

  final String content;
  final List<String> lines;
  final int maxLineChars;
  final int totalBytes;
  final bool truncated;
}

_LoadedFilePayload _splitTextPayload(
  String rawText, {
  int? totalBytes,
  bool truncated = false,
}) {
  final normalized = rawText.contains('\r')
      ? rawText.replaceAll('\r\n', '\n').replaceAll('\r', '\n')
      : rawText;
  final lines = normalized.split('\n');
  var maxChars = 0;
  for (final line in lines) {
    final len = line.length;
    if (len > maxChars) {
      maxChars = len;
      if (maxChars >= _kMaxDisplayLineChars) {
        maxChars = _kMaxDisplayLineChars;
        break;
      }
    }
  }
  return _LoadedFilePayload(
    content: rawText,
    lines: lines,
    maxLineChars: maxChars,
    totalBytes: totalBytes ?? rawText.length,
    truncated: truncated,
  );
}

_LoadedFilePayload _splitRemoteTextPayload((String text, int byteCount) args) =>
    _splitTextPayload(args.$1, totalBytes: args.$2);

_LoadedFilePayload _readAndSplitLocalFileSync(String path) {
  final file = File(path);
  final size = file.lengthSync();
  final truncated = size > _kMaxFullPreviewBytes;
  final Uint8List bytes;
  if (truncated) {
    final raf = file.openSync();
    try {
      bytes = raf.readSync(_kTruncatedPreviewBytes);
    } finally {
      raf.closeSync();
    }
  } else {
    bytes = file.readAsBytesSync();
  }
  final text = utf8.decode(bytes, allowMalformed: true);
  return _splitTextPayload(
    text,
    totalBytes: size,
    truncated: truncated,
  );
}

String _formatDisplayLine(String raw) {
  if (raw.isEmpty) return ' ';
  if (raw.length <= _kMaxDisplayLineChars) return raw;
  return '${raw.substring(0, _kMaxDisplayLineChars)}…（该行共 ${raw.length} 字符）';
}

String _formatCompactByteSize(int bytes) {
  if (bytes < 1024) return '$bytes B';
  if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
  return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
}

/// In-app previewer for text, code, HTML, and markdown files tapped from chat
/// links or tool call rows. Uses off-UI-thread parsing and lazy sliver
/// virtualization so multi-megabyte / 10k+ line files open and scroll smoothly
/// without stalling the route slide-in transition.
class ChatFileViewerPage extends ConsumerStatefulWidget {
  const ChatFileViewerPage({
    super.key,
    required this.filePath,
    required this.title,
    this.workspaceCwd,
    this.highlightLine,
    this.isRemote = false,
  });

  final String filePath;
  final String title;
  final String? workspaceCwd;
  final int? highlightLine;
  final bool isRemote;

  @override
  ConsumerState<ChatFileViewerPage> createState() => _ChatFileViewerPageState();
}

class _ChatFileViewerPageState extends ConsumerState<ChatFileViewerPage> {
  final ScrollController _scrollCtrl = ScrollController();
  _LoadedFilePayload? _doc;
  ParsedCsvTable? _csvTable;
  List<ZipPreviewEntry>? _zipEntries;
  int _zipTotalBytes = 0;
  String? _error;
  bool _loading = true;
  bool _wrapLines = true;
  bool _didJumpToHighlight = false;
  late bool _renderMarkdown = isMarkdownFilePath(widget.filePath);
  late bool _renderCsvTable = isCsvFilePath(widget.filePath);

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  @override
  void dispose() {
    _scrollCtrl.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      if (isZipFilePath(widget.filePath) &&
          (!widget.isRemote || isSafGuestPath(widget.filePath))) {
        final Uint8List bytes;
        if (isSafGuestPath(widget.filePath)) {
          bytes = await ref
              .read(workspaceProvider.notifier)
              .readFileBytes(widget.filePath, maxBytes: 16 * 1024 * 1024);
        } else {
          bytes = await File(widget.filePath).readAsBytes();
        }
        final entries = readZipDirectoryEntries(bytes);
        if (!mounted) return;
        setState(() {
          _zipEntries = entries;
          _zipTotalBytes = bytes.length;
          _doc = null;
          _csvTable = null;
          _loading = false;
        });
        return;
      }

      final _LoadedFilePayload payload;
      if (widget.isRemote) {
        final text = await ref
            .read(workspaceProvider.notifier)
            .readTextFile(widget.filePath);
        final byteCount = utf8.encode(text).length;
        if (!kIsWeb && text.length > _kIsolateLoadThresholdBytes) {
          payload = await compute(_splitRemoteTextPayload, (text, byteCount));
        } else {
          payload = _splitTextPayload(text, totalBytes: byteCount);
        }
      } else {
        final file = File(widget.filePath);
        final size = await file.length();
        if (!kIsWeb && size > _kIsolateLoadThresholdBytes) {
          payload = await compute(_readAndSplitLocalFileSync, widget.filePath);
        } else {
          final bytes = await file.readAsBytes();
          final text = utf8.decode(bytes, allowMalformed: true);
          payload = _splitTextPayload(text, totalBytes: size);
        }
      }
      if (!mounted) return;
      final autoMarkdown = isMarkdownFilePath(widget.filePath) &&
          !payload.truncated &&
          payload.totalBytes <= _kMaxAutoMarkdownBytes;
      final isCsv = isCsvFilePath(widget.filePath);
      ParsedCsvTable? csvTable;
      if (isCsv && !payload.truncated && payload.totalBytes <= 512 * 1024) {
        final delim = _extensionOf(widget.filePath) == 'tsv' ? '\t' : ',';
        csvTable = parseCsvTable(payload.content, delimiter: delim);
      }
      setState(() {
        _doc = payload;
        _csvTable = csvTable;
        _zipEntries = null;
        _renderMarkdown = autoMarkdown;
        _renderCsvTable = csvTable != null;
        _loading = false;
      });
      _scheduleJumpToHighlight(payload.lines.length);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = '$e';
        _loading = false;
      });
    }
  }

  void _scheduleJumpToHighlight(int lineCount) {
    final target = widget.highlightLine;
    if (_didJumpToHighlight || target == null || target <= 1 || lineCount <= 0) {
      return;
    }
    _didJumpToHighlight = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_scrollCtrl.hasClients) return;
      final estimatedOffset = ((target - 4).clamp(0, lineCount - 1)) * 22.0;
      final maxExtent = _scrollCtrl.position.maxScrollExtent;
      if (maxExtent > 0) {
        _scrollCtrl.jumpTo(estimatedOffset.clamp(0.0, maxExtent));
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final dsh = DshColors.of(context);
    final scheme = theme.colorScheme;
    final doc = _doc;
    final zipEntries = _zipEntries;
    final csvTable = _csvTable;
    final shownPath = displayToolPath(
      widget.filePath,
      workspaceCwd: widget.workspaceCwd,
    );
    final isMd = isMarkdownFilePath(widget.filePath);
    final isHtml = isHtmlFilePath(widget.filePath);
    final canOpenExternal = !widget.isRemote &&
        !kIsWeb &&
        defaultTargetPlatform == TargetPlatform.android;

    final lines = doc?.lines ?? const <String>[];
    final gutterDigits = lines.length.toString().length.clamp(2, 5);
    final gutterWidth = gutterDigits * 8.5 + 10;
    final lineTextStyle = AppType.monoSmall(
      color: dsh.codeWellFg,
    ).copyWith(fontSize: 12.5, height: 1.5);
    final gutterTextStyle = AppType.monoSmall(
      color: dsh.textTertiary.withValues(alpha: 0.65),
    ).copyWith(fontSize: 11.5);
    final highlightGutterStyle = AppType.monoSmall(
      color: scheme.primary,
    ).copyWith(fontSize: 11.5);
    final highlightBg = scheme.primary.withValues(alpha: 0.14);

    Widget buildCodeRow(int index) {
      final isHighlighted = widget.highlightLine == index + 1;
      final displayText = _formatDisplayLine(lines[index]);
      return DecoratedBox(
        decoration: isHighlighted
            ? BoxDecoration(color: highlightBg)
            : const BoxDecoration(),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 1.5),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              SelectionContainer.disabled(
                child: SizedBox(
                  width: gutterWidth,
                  child: Text(
                    '${index + 1}',
                    textAlign: TextAlign.right,
                    style: isHighlighted ? highlightGutterStyle : gutterTextStyle,
                  ),
                ),
              ),
              const SizedBox(width: 10),
              if (_wrapLines)
                Expanded(
                  child: Text(displayText, style: lineTextStyle),
                )
              else
                Expanded(
                  child: Text(
                    displayText,
                    softWrap: false,
                    maxLines: 1,
                    overflow: TextOverflow.clip,
                    style: lineTextStyle,
                  ),
                ),
            ],
          ),
        ),
      );
    }

    final viewportWidth = MediaQuery.sizeOf(context).width;
    final noWrapCanvasWidth = math.max(
      viewportWidth - 24,
      gutterWidth + 20 + (doc?.maxLineChars ?? 40).clamp(20, _kMaxDisplayLineChars) * 7.8 + 24,
    );

    return AppPage(
      title: widget.title,
      showLargeTitle: false,
      controller: _scrollCtrl,
      selectableBody:
          doc != null && !_renderMarkdown && !_renderCsvTable && _wrapLines,
      actions: [
        GlassIconButton(
          icon: AppIcons.refresh,
          tooltip: '重新读取文件',
          onPressed: _loading ? null : () => unawaited(_load()),
        ),
        if (isMd && doc != null)
          GlassIconButton(
            icon: _renderMarkdown ? AppIcons.code : AppIcons.preview,
            tooltip: _renderMarkdown ? '查看源码' : '渲染预览',
            onPressed: () =>
                setState(() => _renderMarkdown = !_renderMarkdown),
          ),
        if (csvTable != null && doc != null)
          GlassIconButton(
            icon: _renderCsvTable ? AppIcons.code : AppIcons.preview,
            tooltip: _renderCsvTable ? '查看原始文本' : '表格视图',
            onPressed: () =>
                setState(() => _renderCsvTable = !_renderCsvTable),
          ),
        if (!_renderMarkdown && !_renderCsvTable && doc != null)
          GlassIconButton(
            icon: AppIcons.wrapLines,
            tooltip: _wrapLines ? '取消自动换行' : '开启自动换行',
            onPressed: () => setState(() => _wrapLines = !_wrapLines),
          ),
        if (doc != null)
          GlassIconButton(
            icon: AppIcons.copy,
            tooltip: doc.truncated ? '复制预览内容' : '复制全文',
            onPressed: () {
              Clipboard.setData(ClipboardData(text: doc.content));
              showBriefNotice(
                context,
                doc.truncated ? '已复制已加载的预览内容' : '已复制文件内容',
              );
            },
          ),
        if (canOpenExternal)
          GlassIconButton(
            icon: AppIcons.download,
            tooltip: '保存到下载目录',
            onPressed: () async {
              try {
                await ref
                    .read(systemToolsProvider.notifier)
                    .saveFileToDownloads(widget.filePath);
                if (context.mounted) showBriefNotice(context, '已保存至 Download/AGY-Go');
              } catch (e) {
                if (context.mounted) showBriefNotice(context, '保存失败：$e');
              }
            },
          ),
        if (canOpenExternal)
          GlassIconButton(
            icon: AppIcons.share,
            tooltip: '分享文件',
            onPressed: () async {
              try {
                await ref
                    .read(systemToolsProvider.notifier)
                    .shareLocalFile(widget.filePath, title: widget.title);
              } catch (e) {
                if (context.mounted) showBriefNotice(context, '分享失败：$e');
              }
            },
          ),
        if (canOpenExternal)
          GlassIconButton(
            icon: AppIcons.openExternal,
            tooltip: isHtml ? '在浏览器中打开预览' : '用其他应用打开',
            onPressed: () =>
                unawaited(_openLocalExternal(context, ref, widget.filePath)),
          ),
      ],
      slivers: [
        if (_loading)
          const SliverFillRemaining(
            hasScrollBody: false,
            child: Center(child: CircularProgressIndicator.adaptive()),
          )
        else if (_error != null)
          SliverFillRemaining(
            hasScrollBody: false,
            child: Center(
              child: Padding(
                padding: const EdgeInsets.all(24),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(AppIcons.error, size: 32, color: dsh.danger),
                    const SizedBox(height: 10),
                    Text(
                      '无法预览此文件',
                      style: theme.textTheme.titleMedium,
                    ),
                    const SizedBox(height: 6),
                    Text(
                      _error!,
                      textAlign: TextAlign.center,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: dsh.textTertiary,
                      ),
                    ),
                    if (canOpenExternal) ...[
                      const SizedBox(height: 16),
                      FilledButton.icon(
                        onPressed: () => unawaited(
                          _openLocalExternal(context, ref, widget.filePath),
                        ),
                        icon: const Icon(AppIcons.openExternal, size: 16),
                        label: const Text('用系统应用打开'),
                      ),
                    ],
                  ],
                ),
              ),
            ),
          )
        else if (zipEntries != null) ...[
          SliverPadding(
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
            sliver: SliverToBoxAdapter(
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      shownPath,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: AppType.monoLabel(color: dsh.textTertiary),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Text(
                    _formatCompactByteSize(_zipTotalBytes),
                    style: AppType.monoLabel(
                      color: dsh.textTertiary.withValues(alpha: 0.78),
                    ),
                  ),
                ],
              ),
            ),
          ),
          SliverPadding(
            padding: const EdgeInsets.fromLTRB(12, 0, 12, 32),
            sliver: SliverToBoxAdapter(
              child: ZipDirectoryPreviewView(entries: zipEntries),
            ),
          ),
        ] else if (doc != null) ...[
          SliverPadding(
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 4),
            sliver: SliverToBoxAdapter(
              child: SelectionContainer.disabled(
                child: Row(
                  children: [
                    Expanded(
                      child: GestureDetector(
                        onTap: () {
                          Clipboard.setData(
                            ClipboardData(text: widget.filePath),
                          );
                          showBriefNotice(context, '已复制路径');
                        },
                        child: Text(
                          widget.highlightLine != null
                              ? '$shownPath:${widget.highlightLine}'
                              : shownPath,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: AppType.monoLabel(color: dsh.textTertiary),
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Text(
                      '${lines.length} 行 · ${_formatCompactByteSize(doc.totalBytes)}',
                      style: AppType.monoLabel(
                        color: dsh.textTertiary.withValues(alpha: 0.78),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
          if (isHtml && canOpenExternal)
            SliverPadding(
              padding: const EdgeInsets.fromLTRB(12, 4, 12, 6),
              sliver: SliverToBoxAdapter(
                child: SelectionContainer.disabled(
                  child: GlassSurface(
                    tier: GlassTier.card,
                    borderRadius: AppShape.radiusMd,
                    padding: const EdgeInsets.symmetric(
                      horizontal: 14,
                      vertical: 10,
                    ),
                    child: Row(
                      children: [
                        Icon(
                          AppIcons.webConsole,
                          size: 18,
                          color: scheme.primary,
                        ),
                        const SizedBox(width: 10),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                'HTML 网页文件',
                                style: theme.textTheme.labelLarge?.copyWith(
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                              const SizedBox(height: 2),
                              Text(
                                '下方为虚拟化源码预览，点击右侧可在手机浏览器查看完整交互效果',
                                style: theme.textTheme.bodySmall?.copyWith(
                                  color: dsh.textTertiary,
                                  fontSize: 11.5,
                                ),
                              ),
                            ],
                          ),
                        ),
                        const SizedBox(width: 8),
                        FilledButton.tonalIcon(
                          style: FilledButton.styleFrom(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 12,
                              vertical: 8,
                            ),
                            visualDensity: VisualDensity.compact,
                          ),
                          onPressed: () => unawaited(
                            _openLocalExternal(context, ref, widget.filePath),
                          ),
                          icon: const Icon(AppIcons.openExternal, size: 15),
                          label: const Text('浏览器预览'),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          if (doc.truncated)
            SliverPadding(
              padding: const EdgeInsets.fromLTRB(12, 2, 12, 6),
              sliver: SliverToBoxAdapter(
                child: SelectionContainer.disabled(
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 8,
                    ),
                    decoration: BoxDecoration(
                      color: dsh.warning.withValues(alpha: 0.12),
                      borderRadius: BorderRadius.circular(12),
                      border: Border.all(
                        color: dsh.warning.withValues(alpha: 0.35),
                      ),
                    ),
                    child: Row(
                      children: [
                        Icon(AppIcons.info, size: 15, color: dsh.warning),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            '原文件共 ${_formatCompactByteSize(doc.totalBytes)}，已自动截取前 2 MB 流畅预览',
                            style: theme.textTheme.bodySmall?.copyWith(
                              color: dsh.warning,
                              fontSize: 12,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          if (_renderCsvTable && csvTable != null)
            SliverPadding(
              padding: const EdgeInsets.fromLTRB(12, 4, 12, 32),
              sliver: SliverToBoxAdapter(
                child: CsvTablePreviewView(table: csvTable),
              ),
            )
          else if (_renderMarkdown)
            SliverPadding(
              padding: const EdgeInsets.fromLTRB(16, 4, 16, 32),
              sliver: SliverToBoxAdapter(
                child: GlassSurface(
                  tier: GlassTier.card,
                  borderRadius: AppShape.radiusLg,
                  padding: const EdgeInsets.all(16),
                  child: SelectionArea(
                    child: GptMarkdown(
                      doc.content,
                      style: AppType.chatBody(context, color: scheme.onSurface),
                      onLinkTap: (url, title) => unawaited(
                        openChatTarget(
                          context,
                          ref,
                          url,
                          title: title,
                          workspaceCwd: File(widget.filePath).parent.path,
                        ),
                      ),
                      imageBuilder: (ctx, imageUrl, w, h) => ChatMarkdownImage(
                        imageUrl: imageUrl,
                        width: w,
                        height: h,
                        workspaceCwd: File(widget.filePath).parent.path,
                      ),
                    ),
                  ),
                ),
              ),
            )
          else if (_wrapLines)
            SliverPadding(
              padding: const EdgeInsets.fromLTRB(12, 4, 12, 32),
              sliver: DecoratedSliver(
                decoration: ShapeDecoration(
                  color: dsh.codeWellBg,
                  shape: AppShape.outlined(
                    dsh.codeWellBorder,
                    radius: AppShape.md,
                  ),
                ),
                sliver: SliverPadding(
                  padding: const EdgeInsets.symmetric(vertical: 10),
                  sliver: SliverList.builder(
                    itemCount: lines.length,
                    itemBuilder: (_, index) => buildCodeRow(index),
                  ),
                ),
              ),
            )
          else
            SliverFillRemaining(
              hasScrollBody: true,
              child: Padding(
                padding: const EdgeInsets.fromLTRB(12, 4, 12, 16),
                child: DecoratedBox(
                  decoration: ShapeDecoration(
                    color: dsh.codeWellBg,
                    shape: AppShape.outlined(
                      dsh.codeWellBorder,
                      radius: AppShape.md,
                    ),
                  ),
                  child: ClipRRect(
                    borderRadius: AppShape.radiusMd,
                    child: SingleChildScrollView(
                      scrollDirection: Axis.horizontal,
                      child: SizedBox(
                        width: noWrapCanvasWidth,
                        child: SelectionArea(
                          child: ListView.builder(
                            padding: const EdgeInsets.symmetric(vertical: 10),
                            itemCount: lines.length,
                            itemBuilder: (_, index) => buildCodeRow(index),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
        ],
      ],
    );
  }
}
