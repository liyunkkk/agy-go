import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_svg/flutter_svg.dart';
import 'package:material_ui/material_ui.dart';

import '../../state/plugin_detail_state.dart';
import '../chat/chat_content_opener.dart';
import '../theme/theme.dart';

class _CachedReadmeMedia {
  const _CachedReadmeMedia({
    required this.bytes,
    required this.isSvg,
    this.svgString,
    this.badgeMeta,
  });

  final Uint8List bytes;
  final bool isSvg;
  final String? svgString;
  final ShieldsBadgeMeta? badgeMeta;
}

final Map<String, _CachedReadmeMedia> _readmeMediaCache = {};
final Set<String> _failedMediaUrls = {};

/// Clears previously failed README image URLs so tapping Refresh retries them.
void clearPluginReadmeImageFailedCache() => _failedMediaUrls.clear();

/// Opens a fullscreen zoomable viewer for a README / gallery image, reusing
/// already-cached bytes when available.
Future<void> openPluginImagePreview(
  BuildContext context,
  String url, {
  String? title,
}) async {
  final norm = normalizeExternalImageUrl(url);
  final cached = _readmeMediaCache[norm];
  if (cached != null && !cached.isSvg && cached.bytes.isNotEmpty) {
    await openChatImageBytes(context, cached.bytes, title: title);
    return;
  }
  if (norm.toLowerCase().startsWith('file://')) {
    final path = Uri.tryParse(norm)?.toFilePath() ?? norm.substring(7);
    final file = File(path);
    if (file.existsSync() && !path.toLowerCase().endsWith('.svg')) {
      final bytes = await file.readAsBytes();
      if (context.mounted) {
        await openChatImageBytes(context, bytes, title: title);
      }
      return;
    }
  }
  if (norm.startsWith('http://') || norm.startsWith('https://')) {
    await openChatImageUrl(context, norm, title: title);
  }
}

void _putMediaCache(String url, _CachedReadmeMedia media) {
  if (_readmeMediaCache.length >= 80) {
    _readmeMediaCache.remove(_readmeMediaCache.keys.first);
  }
  _readmeMediaCache[url] = media;
}

/// Universal image renderer for [PluginDetailPage] README markdown and preview
/// screenshot galleries.
///
/// Unlike plain `Image.network`, this widget:
/// - Automatically normalizes `github.com/.../blob/...` URLs to raw content
/// - Sniffs `Content-Type` and magic bytes so SVG images without `.svg`
///   extensions (e.g. `img.shields.io`, `contrib.rocks`, `scorecard.dev`)
///   render properly via `flutter_svg` instead of failing with broken icons
/// - Renders Shields.io / Badgen / Scorecard status badges as crisp native
///   two-tone Flutter pills (working immediately even offline)
/// - Supports `file://` local images (both raster and SVG) and `data:image/`
/// - Caches downloaded bytes in memory so scrolling never flickers and tapping
///   opens instant fullscreen zoom via [openChatImageBytes]
class PluginReadmeImage extends ConsumerStatefulWidget {
  const PluginReadmeImage({
    super.key,
    required this.imageUrl,
    this.alt = '',
    this.width,
    this.height,
    this.galleryMode = false,
  });

  final String imageUrl;
  final String alt;
  final double? width;
  final double? height;
  final bool galleryMode;

  @override
  ConsumerState<PluginReadmeImage> createState() => _PluginReadmeImageState();
}

class _PluginReadmeImageState extends ConsumerState<PluginReadmeImage> {
  late String _normalizedUrl;
  late bool _isBadge;
  ShieldsBadgeMeta? _instantBadge;
  _CachedReadmeMedia? _media;
  bool _loading = false;

  @override
  void initState() {
    super.initState();
    _initAndFetch();
  }

  @override
  void didUpdateWidget(covariant PluginReadmeImage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.imageUrl != widget.imageUrl) {
      _initAndFetch();
    }
  }

  void _initAndFetch() {
    _normalizedUrl = normalizeExternalImageUrl(widget.imageUrl);
    _isBadge = !widget.galleryMode && isBadgeImageUrl(_normalizedUrl);
    _instantBadge = _isBadge ? parseShieldsBadgeMeta(_normalizedUrl) : null;
    _media = null;
    _loading = false;

    if (_normalizedUrl.isEmpty) {
      return;
    }

    // Handle data:image/* synchronously
    if (_normalizedUrl.toLowerCase().startsWith('data:image/')) {
      final commaIdx = _normalizedUrl.indexOf(',');
      if (commaIdx > 0) {
        final header = _normalizedUrl.substring(0, commaIdx).toLowerCase();
        final payload = _normalizedUrl.substring(commaIdx + 1);
        try {
          if (header.contains('svg')) {
            final svg = header.contains(';base64')
                ? utf8.decode(base64Decode(payload), allowMalformed: true)
                : Uri.decodeComponent(payload);
            final sanitized = sanitizeSvgForFlutter(svg);
            _media = _CachedReadmeMedia(
              bytes: Uint8List.fromList(utf8.encode(sanitized)),
              isSvg: true,
              svgString: sanitized,
            );
            return;
          }
          if (header.contains(';base64')) {
            final bytes = base64Decode(payload);
            _media = _CachedReadmeMedia(bytes: bytes, isSvg: false);
            return;
          }
        } catch (_) {}
      }
      return;
    }

    // Handle local file:// images synchronously/locally
    if (_normalizedUrl.toLowerCase().startsWith('file://')) {
      final path = Uri.tryParse(_normalizedUrl)?.toFilePath() ??
          _normalizedUrl.substring(7);
      final file = File(path);
      if (!file.existsSync()) {
        return;
      }
      try {
        final bytes = file.readAsBytesSync();
        final isSvg = path.toLowerCase().endsWith('.svg') || _looksLikeSvg(bytes);
        if (isSvg) {
          final svg = sanitizeSvgForFlutter(
            utf8.decode(bytes, allowMalformed: true),
          );
          _media = _CachedReadmeMedia(
            bytes: bytes,
            isSvg: true,
            svgString: svg,
          );
        } else {
          _media = _CachedReadmeMedia(bytes: bytes, isSvg: false);
        }
      } catch (_) {}
      return;
    }

    // Network URL: check memory cache first
    final cached = _readmeMediaCache[_normalizedUrl];
    if (cached != null) {
      _media = cached;
      return;
    }
    if (_failedMediaUrls.contains(_normalizedUrl)) {
      return;
    }

    if (!ref.read(pluginDetailAllowNetworkProvider)) {
      return;
    }

    // For static /badge/<left>-<right>-<color> shields.io badges, instant native
    // pill already has complete data — only fetch live SVG for dynamic endpoints
    // (e.g. /npm/v/, /github/, scorecard.dev, or non-shields badges).
    if (_instantBadge != null && _isStaticShieldsBadgeUrl(_normalizedUrl)) {
      return;
    }

    _loading = true;
    unawaited(_fetchNetworkMedia(_normalizedUrl));
  }

  bool _isStaticShieldsBadgeUrl(String url) {
    final uri = Uri.tryParse(url);
    if (uri == null) return false;
    return uri.host.toLowerCase().contains('shields.io') &&
        uri.pathSegments.isNotEmpty &&
        uri.pathSegments.first == 'badge';
  }

  Future<void> _fetchNetworkMedia(String url) async {
    HttpClient? client;
    try {
      final uri = Uri.tryParse(url);
      if (uri == null || (uri.scheme != 'https' && uri.scheme != 'http')) {
        throw const FormatException('Invalid URL');
      }
      client = HttpClient()..connectionTimeout = const Duration(seconds: 8);
      final req = await client.getUrl(uri);
      req.followRedirects = true;
      req.maxRedirects = 5;
      req.headers.set(
        HttpHeaders.userAgentHeader,
        'Mozilla/5.0 (Linux; Android 14) AppleWebKit/537.36 Chrome/131.0.0.0 Mobile Safari/537.36',
      );
      req.headers.set(
        HttpHeaders.acceptHeader,
        'image/webp,image/png,image/jpeg,image/gif,image/svg+xml,*/*;q=0.8',
      );
      final resp = await req.close().timeout(const Duration(seconds: 12));
      if (resp.statusCode != 200) {
        await resp.drain<void>();
        throw HttpException('HTTP ${resp.statusCode}');
      }
      final ctype = (resp.headers.contentType?.mimeType ?? '').toLowerCase();
      final builder = BytesBuilder(copy: false);
      var total = 0;
      const maxBytes = 8 * 1024 * 1024; // 8 MB safety cap
      await for (final chunk in resp) {
        total += chunk.length;
        if (total > maxBytes) throw const FormatException('Image too large');
        builder.add(chunk);
      }
      final bytes = builder.takeBytes();
      if (bytes.isEmpty) throw const FormatException('Empty response');

      // Reject HTML error/login pages masquerading as images.
      final head = utf8
          .decode(bytes.sublist(0, bytes.length < 512 ? bytes.length : 512), allowMalformed: true)
          .trimLeft()
          .toLowerCase();
      if (ctype.contains('text/html') ||
          head.startsWith('<!doctype html') ||
          head.startsWith('<html')) {
        throw const FormatException('HTML response instead of image');
      }

      final isSvg =
          ctype.contains('svg') ||
          url.split('?').first.toLowerCase().endsWith('.svg') ||
          _looksLikeSvg(bytes);

      _CachedReadmeMedia result;
      if (isSvg) {
        final rawSvg = utf8.decode(bytes, allowMalformed: true);
        final badge = _isBadge
            ? parseShieldsBadgeMeta(url, svgBody: rawSvg)
            : null;
        final sanitized = sanitizeSvgForFlutter(rawSvg);
        result = _CachedReadmeMedia(
          bytes: bytes,
          isSvg: true,
          svgString: sanitized,
          badgeMeta: badge,
        );
      } else {
        result = _CachedReadmeMedia(bytes: bytes, isSvg: false);
      }
      _putMediaCache(url, result);
      if (mounted && _normalizedUrl == url) {
        setState(() {
          _media = result;
          _loading = false;
        });
      }
    } catch (_) {
      _failedMediaUrls.add(url);
      if (mounted && _normalizedUrl == url) {
        setState(() {
          _loading = false;
        });
      }
    } finally {
      client?.close(force: true);
    }
  }

  static bool _looksLikeSvg(Uint8List bytes) {
    if (bytes.length < 4) return false;
    final sample = utf8
        .decode(bytes.sublist(0, bytes.length < 512 ? bytes.length : 512), allowMalformed: true)
        .trimLeft()
        .toLowerCase();
    return sample.startsWith('<svg') ||
        (sample.startsWith('<?xml') && sample.contains('<svg'));
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final dsh = DshColors.of(context);

    // 1. Native crisp badge pill (for Shields.io / Badgen / Scorecard)
    final resolvedBadge = _media?.badgeMeta ?? _instantBadge;
    if (_isBadge && resolvedBadge != null) {
      return _NativeShieldsBadge(meta: resolvedBadge);
    }

    // 2. Loading shimmer placeholder
    if (_loading && _media == null) {
      if (_isBadge) {
        return Container(
          height: 22,
          width: 84,
          margin: const EdgeInsets.only(right: 6, bottom: 4),
          decoration: BoxDecoration(
            color: scheme.surfaceContainerHighest.withValues(alpha: 0.45),
            borderRadius: BorderRadius.circular(5),
          ),
        );
      }
      return Container(
        width: widget.galleryMode ? double.infinity : (widget.width ?? 220),
        height: widget.galleryMode ? double.infinity : (widget.height ?? 132),
        margin: widget.galleryMode ? null : const EdgeInsets.symmetric(vertical: 6),
        decoration: BoxDecoration(
          color: scheme.surfaceContainerHighest.withValues(alpha: 0.4),
          borderRadius: BorderRadius.circular(widget.galleryMode ? 0 : 12),
        ),
        child: const Center(
          child: SizedBox.square(
            dimension: 18,
            child: CircularProgressIndicator(strokeWidth: 2),
          ),
        ),
      );
    }

    // 3. Rendered media (SVG or Raster)
    final media = _media;
    if (media != null) {
      if (media.isSvg && media.svgString != null) {
        return _buildSvgWidget(context, media.svgString!, scheme);
      }
      return _buildRasterWidget(context, media.bytes, scheme, dsh);
    }

    // 4. Graceful failure: badges collapse quietly instead of showing ugly boxes
    if (_isBadge) {
      if (widget.alt.trim().isNotEmpty) {
        return _NativeShieldsBadge(
          meta: ShieldsBadgeMeta(
            leftLabel: '',
            rightLabel: widget.alt.trim(),
            rightColorHex: '475569',
          ),
        );
      }
      return const SizedBox.shrink();
    }

    return _buildErrorPlaceholder(context, scheme, dsh);
  }

  Widget _buildSvgWidget(
    BuildContext context,
    String svgString,
    ColorScheme scheme,
  ) {
    final dims = _parseSvgDimensions(svgString);
    final double maxH = widget.galleryMode
        ? (widget.height ?? 164)
        : (_isBadge ? 28.0 : (widget.height ?? 200.0));
    final double? targetW = widget.width ??
        (dims != null && dims.$1 > 0 && dims.$2 > 0
            ? (dims.$1 * (maxH / dims.$2)).clamp(24.0, 320.0)
            : null);
    final double targetH = dims != null && dims.$2 > 0
        ? dims.$2.clamp(18.0, maxH)
        : (_isBadge ? 24.0 : 96.0);

    final svgWidget = SvgPicture.string(
      svgString,
      width: widget.galleryMode ? double.infinity : targetW,
      height: widget.galleryMode ? double.infinity : targetH,
      fit: BoxFit.contain,
      placeholderBuilder: (_) => const SizedBox.shrink(),
    );

    if (widget.galleryMode) {
      return Container(
        color: Colors.white.withValues(alpha: 0.92),
        padding: const EdgeInsets.all(14),
        alignment: Alignment.center,
        child: svgWidget,
      );
    }

    if (_isBadge) {
      return Padding(
        padding: const EdgeInsets.only(right: 6, top: 2, bottom: 2),
        child: ClipRRect(
          borderRadius: BorderRadius.circular(5),
          child: svgWidget,
        ),
      );
    }

    // Non-badge README SVG (e.g. Firebase logo / diagram): subtle surface so
    // dark lines remain legible on dark theme.
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 6),
      child: Container(
        padding: const EdgeInsets.all(10),
        decoration: BoxDecoration(
          color: Theme.of(context).brightness == Brightness.dark
              ? Colors.white.withValues(alpha: 0.08)
              : scheme.surfaceContainerHighest.withValues(alpha: 0.4),
          borderRadius: BorderRadius.circular(12),
        ),
        child: ConstrainedBox(
          constraints: BoxConstraints(
            maxWidth: widget.width ?? double.infinity,
            maxHeight: maxH,
          ),
          child: svgWidget,
        ),
      ),
    );
  }

  Widget _buildRasterWidget(
    BuildContext context,
    Uint8List bytes,
    ColorScheme scheme,
    DshColors dsh,
  ) {
    final img = Image.memory(
      bytes,
      width: widget.galleryMode ? double.infinity : widget.width,
      height: widget.galleryMode ? double.infinity : widget.height,
      fit: widget.galleryMode ? BoxFit.cover : BoxFit.contain,
      filterQuality: FilterQuality.medium,
      errorBuilder: (_, _, _) => _buildErrorPlaceholder(context, scheme, dsh),
    );

    if (widget.galleryMode) {
      return img;
    }

    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 6),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: () => unawaited(
          openChatImageBytes(
            context,
            bytes,
            title: widget.alt.isNotEmpty ? widget.alt : '图片预览',
          ),
        ),
        child: ClipRRect(
          borderRadius: BorderRadius.circular(12),
          child: ConstrainedBox(
            constraints: BoxConstraints(
              maxWidth: widget.width ?? double.infinity,
              maxHeight: widget.height ?? 280,
            ),
            child: img,
          ),
        ),
      ),
    );
  }

  Widget _buildErrorPlaceholder(
    BuildContext context,
    ColorScheme scheme,
    DshColors dsh,
  ) {
    if (widget.galleryMode) {
      return Container(
        color: scheme.surfaceContainerHighest.withValues(alpha: 0.45),
        alignment: Alignment.center,
        padding: const EdgeInsets.all(12),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(AppIcons.gallery, size: 22, color: dsh.textTertiary),
            const SizedBox(height: 6),
            Text(
              widget.alt.isNotEmpty ? widget.alt : '图片加载受限',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: Theme.of(context).textTheme.labelSmall?.copyWith(
                color: dsh.textTertiary,
              ),
            ),
          ],
        ),
      );
    }
    return Container(
      margin: const EdgeInsets.symmetric(vertical: 4),
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerHighest.withValues(alpha: 0.4),
        borderRadius: BorderRadius.circular(8),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(AppIcons.gallery, size: 14, color: dsh.textTertiary),
          const SizedBox(width: 6),
          Flexible(
            child: Text(
              widget.alt.isNotEmpty ? widget.alt : '图片暂不可用',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: Theme.of(context).textTheme.labelSmall?.copyWith(
                color: dsh.textTertiary,
              ),
            ),
          ),
        ],
      ),
    );
  }

  (double, double)? _parseSvgDimensions(String svg) {
    final openTag = RegExp(r'<svg\b[^>]*>', caseSensitive: false).firstMatch(svg)?.group(0);
    if (openTag == null) return null;
    final vb = RegExp(
      r'''viewBox\s*=\s*["']\s*[\d.-]+[\s,]+[\d.-]+[\s,]+([\d.]+)[\s,]+([\d.]+)\s*["']''',
      caseSensitive: false,
    ).firstMatch(openTag);
    if (vb != null) {
      final w = double.tryParse(vb.group(1)!);
      final h = double.tryParse(vb.group(2)!);
      if (w != null && h != null && w > 0 && h > 0) return (w, h);
    }
    final wM = RegExp(r'''\bwidth\s*=\s*["']([\d.]+)''', caseSensitive: false).firstMatch(openTag);
    final hM = RegExp(r'''\bheight\s*=\s*["']([\d.]+)''', caseSensitive: false).firstMatch(openTag);
    final w = wM != null ? double.tryParse(wM.group(1)!) : null;
    final h = hM != null ? double.tryParse(hM.group(1)!) : null;
    if (w != null && h != null && w > 0 && h > 0) return (w, h);
    return null;
  }
}

class _NativeShieldsBadge extends StatelessWidget {
  const _NativeShieldsBadge({required this.meta});

  final ShieldsBadgeMeta meta;

  Color _parseColor(String hex, Color fallback) {
    final clean = hex.trim().replaceFirst('#', '');
    final parsed = int.tryParse('FF$clean', radix: 16);
    return parsed != null ? Color(parsed) : fallback;
  }

  @override
  Widget build(BuildContext context) {
    final leftColor = _parseColor(meta.leftColorHex, const Color(0xFF4B5563));
    final rightColor = _parseColor(meta.rightColorHex, const Color(0xFF2563EB));
    final hasLeft = meta.leftLabel.trim().isNotEmpty;

    return Padding(
      padding: const EdgeInsets.only(right: 6, top: 3, bottom: 3),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(5),
        child: IntrinsicHeight(
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (hasLeft)
                Container(
                  color: leftColor,
                  padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3.5),
                  child: Text(
                    meta.leftLabel,
                    style: const TextStyle(
                      color: Colors.white,
                      fontSize: 11,
                      fontWeight: FontWeight.w500,
                      height: 1.15,
                      decoration: TextDecoration.none,
                    ),
                  ),
                ),
              Container(
                color: rightColor,
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3.5),
                child: Text(
                  meta.rightLabel,
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: 11,
                    fontWeight: FontWeight.w600,
                    height: 1.15,
                    decoration: TextDecoration.none,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
