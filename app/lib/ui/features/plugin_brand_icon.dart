import 'dart:io';

import 'package:flutter_svg/flutter_svg.dart';
import 'package:material_ui/material_ui.dart';

import '../../state/plugin_marketplace_state.dart';
import '../theme/app_icons.dart';

/// Renders the real brand icon for a Google Antigravity plugin, matching the
/// official Antigravity Marketplace `.mp-logo-box` aesthetic (crisp white
/// rounded squircle with subtle border so dark, monochrome, and full-color
/// brand marks all render cleanly in both dark and light themes).
///
/// Resolution priority:
/// 1. Installed local plugin icon file on disk ([localIconPath])
/// 2. Bundled offline 96x96 WebP brand asset (`assets/plugin_icons/<id>.webp`)
/// 3. Live network [iconUrl] (supports both `.svg` via `flutter_svg` and raster)
/// 4. Clean shelf/monogram fallback only when no real brand asset exists
class PluginBrandIcon extends StatelessWidget {
  const PluginBrandIcon({
    super.key,
    required this.pluginId,
    this.displayName = '',
    this.iconUrl = '',
    this.localIconPath,
    this.shelf,
    this.publisher = MarketplacePublisher.google,
    this.size = 40,
    this.borderRadius,
    this.framed = true,
  });

  final String pluginId;
  final String displayName;
  final String iconUrl;
  final String? localIconPath;
  final MarketplaceShelf? shelf;
  final MarketplacePublisher publisher;
  final double size;
  final double? borderRadius;
  final bool framed;

  String? get _bundledAssetPath {
    final normalized = pluginId.trim();
    if (normalized.isEmpty) return null;
    if (kBundledPluginIconIds.contains(normalized)) {
      return 'assets/plugin_icons/$normalized.webp';
    }
    final lower = normalized.toLowerCase();
    if (kBundledPluginIconIds.contains(lower)) {
      return 'assets/plugin_icons/$lower.webp';
    }
    return null;
  }

  bool get _hasRealGraphic =>
      (localIconPath != null && localIconPath!.isNotEmpty) ||
      _bundledAssetPath != null ||
      iconUrl.trim().isNotEmpty;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final radius = borderRadius ?? (size >= 48 ? 14.0 : (size >= 34 ? 10.5 : 6.0));
    final innerSize = framed ? (size * 0.64).clamp(12.0, size - 6.0) : size;

    final Widget? realGraphic = _buildRealGraphic(innerSize, context);

    if (!framed) {
      return SizedBox(
        width: size,
        height: size,
        child: Center(
          child: realGraphic ?? _buildFallbackGlyph(context, size * 0.8),
        ),
      );
    }

    if (realGraphic != null && _hasRealGraphic) {
      return Container(
        key: ValueKey('plugin-brand-icon-$pluginId'),
        width: size,
        height: size,
        decoration: BoxDecoration(
          color: Colors.white,
          borderRadius: BorderRadius.circular(radius),
          border: Border.all(
            color: isDark
                ? Colors.white.withValues(alpha: 0.16)
                : Colors.black.withValues(alpha: 0.08),
          ),
          boxShadow: isDark
              ? null
              : [
                  BoxShadow(
                    color: Colors.black.withValues(alpha: 0.04),
                    blurRadius: 4,
                    offset: const Offset(0, 1),
                  ),
                ],
        ),
        alignment: Alignment.center,
        child: ClipRRect(
          borderRadius: BorderRadius.circular((radius - 3).clamp(2.0, 12.0)),
          child: SizedBox(
            width: innerSize,
            height: innerSize,
            child: realGraphic,
          ),
        ),
      );
    }

    final accent = publisher == MarketplacePublisher.google
        ? scheme.primary
        : const Color(0xFF7B61FF);
    return Container(
      key: ValueKey('plugin-brand-icon-$pluginId'),
      width: size,
      height: size,
      decoration: BoxDecoration(
        color: accent.withValues(alpha: 0.13),
        borderRadius: BorderRadius.circular(radius),
        border: Border.all(color: accent.withValues(alpha: 0.22)),
      ),
      alignment: Alignment.center,
      child: _buildFallbackGlyph(context, size * 0.48),
    );
  }

  Widget? _buildRealGraphic(double innerSize, BuildContext context) {
    // 1. Installed local icon on disk
    final local = localIconPath?.trim() ?? '';
    if (local.isNotEmpty) {
      final file = File(local);
      if (file.existsSync()) {
        if (local.toLowerCase().endsWith('.svg')) {
          return SvgPicture.file(
            file,
            width: innerSize,
            height: innerSize,
            fit: BoxFit.contain,
            placeholderBuilder: (_) => _buildFallbackGlyph(context, innerSize * 0.7),
          );
        }
        return Image.file(
          file,
          width: innerSize,
          height: innerSize,
          fit: BoxFit.contain,
          filterQuality: FilterQuality.medium,
          errorBuilder: (_, _, _) => _buildBundledOrNetwork(innerSize, context) ??
              _buildFallbackGlyph(context, innerSize * 0.7),
        );
      }
    }

    return _buildBundledOrNetwork(innerSize, context);
  }

  Widget? _buildBundledOrNetwork(double innerSize, BuildContext context) {
    // 2. Bundled offline WebP brand logo (instant, works offline & in China)
    final asset = _bundledAssetPath;
    if (asset != null) {
      return Image.asset(
        asset,
        width: innerSize,
        height: innerSize,
        fit: BoxFit.contain,
        filterQuality: FilterQuality.medium,
        errorBuilder: (_, _, _) =>
            _buildNetworkIcon(innerSize, context) ??
            _buildFallbackGlyph(context, innerSize * 0.7),
      );
    }

    // 3. Live network official icon URL (for newly synced plugins)
    return _buildNetworkIcon(innerSize, context);
  }

  Widget? _buildNetworkIcon(double innerSize, BuildContext context) {
    final url = iconUrl.trim();
    if (url.isEmpty ||
        (!url.startsWith('https://') && !url.startsWith('http://'))) {
      return null;
    }
    final pathNoQuery = url.split('?').first.toLowerCase();
    if (pathNoQuery.endsWith('.svg')) {
      return SvgPicture.network(
        url,
        width: innerSize,
        height: innerSize,
        fit: BoxFit.contain,
        placeholderBuilder: (_) => _buildFallbackGlyph(context, innerSize * 0.65),
        errorBuilder: (_, _, _) => _buildFallbackGlyph(context, innerSize * 0.65),
      );
    }
    return Image.network(
      url,
      width: innerSize,
      height: innerSize,
      fit: BoxFit.contain,
      filterQuality: FilterQuality.medium,
      errorBuilder: (_, _, _) => _buildFallbackGlyph(context, innerSize * 0.65),
    );
  }

  Widget _buildFallbackGlyph(BuildContext context, double iconSize) {
    final scheme = Theme.of(context).colorScheme;
    final accent = publisher == MarketplacePublisher.google
        ? scheme.primary
        : const Color(0xFF7B61FF);
    if (shelf != null) {
      final glyph = switch (shelf!) {
        MarketplaceShelf.buildWithGoogle => AppIcons.plugin,
        MarketplaceShelf.workspace => AppIcons.shareFile,
        MarketplaceShelf.devTools => AppIcons.command,
        MarketplaceShelf.cloudHosting => AppIcons.cloud,
        MarketplaceShelf.productivity => AppIcons.allRead,
        MarketplaceShelf.designMedia => AppIcons.gallery,
        MarketplaceShelf.science => AppIcons.running,
        MarketplaceShelf.business => AppIcons.verified,
      };
      return Icon(glyph, size: iconSize, color: accent);
    }
    final label = (displayName.isNotEmpty ? displayName : pluginId).trim();
    final letter = label.isNotEmpty ? label[0].toUpperCase() : 'P';
    return Text(
      letter,
      style: TextStyle(
        color: accent,
        fontWeight: FontWeight.w700,
        fontSize: iconSize * 0.9,
      ),
    );
  }
}
