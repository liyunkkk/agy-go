import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'agy_config_state.dart';
import 'plugin_marketplace_state.dart';

/// Risk / sensitivity tier for a plugin permission disclosure row.
enum PluginPermissionLevel {
  info,
  account,
  elevated;

  String get badge => switch (this) {
    PluginPermissionLevel.info => '常规能力',
    PluginPermissionLevel.account => '账号 / 凭据',
    PluginPermissionLevel.elevated => '高权限执行',
  };
}

class PluginPermissionItem {
  const PluginPermissionItem({
    required this.category,
    required this.title,
    required this.detail,
    this.level = PluginPermissionLevel.info,
  });

  final String category;
  final String title;
  final String detail;
  final PluginPermissionLevel level;
}

class PluginPreviewImage {
  const PluginPreviewImage({required this.url, this.alt = ''});

  final String url;
  final String alt;
}

class PluginSkillSummary {
  const PluginSkillSummary({
    required this.name,
    this.description = '',
    this.fromLocalDisk = false,
  });

  final String name;
  final String description;
  final bool fromLocalDisk;

  String get slashCommand => name.startsWith('/') ? name : '/$name';
}

class PluginMcpServerDetail {
  const PluginMcpServerDetail({
    required this.key,
    required this.namespacedKey,
    required this.isRemoteHttps,
    required this.target,
    this.requiresOAuth = false,
    this.oauthScopes = const [],
    this.variables = const [],
  });

  final String key;
  final String namespacedKey;
  final bool isRemoteHttps;
  final String target;
  final bool requiresOAuth;
  final List<String> oauthScopes;
  final List<PluginCredentialVar> variables;

  String get transportLabel => isRemoteHttps ? 'HTTPS 远程 MCP' : '本地 stdio 进程';
}

class PluginHookSummary {
  const PluginHookSummary({
    required this.event,
    this.matcher = '',
    required this.action,
    this.isShellCommand = false,
  });

  final String event;
  final String matcher;
  final String action;
  final bool isShellCommand;
}

class PluginAgentOrRuleSummary {
  const PluginAgentOrRuleSummary({
    required this.name,
    this.description = '',
    this.isAlwaysOn = false,
  });

  final String name;
  final String description;
  final bool isAlwaysOn;
}

/// Complete detail bundle shown on `PluginDetailPage` (matching Antigravity
/// Desktop's Overview / Skills / MCP & Permissions / Agents & Rules view).
class PluginDetailBundle {
  const PluginDetailBundle({
    required this.pluginId,
    this.version = '',
    this.license = '',
    this.authorName = '',
    this.authorUrl = '',
    this.homepageUrl = '',
    this.repoUrl = '',
    this.whatsIncluded = '',
    this.capabilities = const [],
    this.suggestedPrompts = const [],
    this.readmeMarkdown = '',
    this.previewImages = const [],
    this.skills = const [],
    this.mcpServers = const [],
    this.hooks = const [],
    this.agents = const [],
    this.rules = const [],
    this.permissions = const [],
    this.localIconPath,
    this.sourceMode = 'catalog',
    this.loadingRemote = false,
  });

  final String pluginId;
  final String version;
  final String license;
  final String authorName;
  final String authorUrl;
  final String homepageUrl;
  final String repoUrl;
  final String whatsIncluded;
  final List<String> capabilities;
  final List<String> suggestedPrompts;
  final String readmeMarkdown;
  final List<PluginPreviewImage> previewImages;
  final List<PluginSkillSummary> skills;
  final List<PluginMcpServerDetail> mcpServers;
  final List<PluginHookSummary> hooks;
  final List<PluginAgentOrRuleSummary> agents;
  final List<PluginAgentOrRuleSummary> rules;
  final List<PluginPermissionItem> permissions;
  final String? localIconPath;

  /// `'local'` (inspected from installed directory), `'remote'` (fetched live
  /// from GitHub repo), or `'catalog'` (offline baseline).
  final String sourceMode;
  final bool loadingRemote;

  PluginDetailBundle copyWith({bool? loadingRemote}) => PluginDetailBundle(
    pluginId: pluginId,
    version: version,
    license: license,
    authorName: authorName,
    authorUrl: authorUrl,
    homepageUrl: homepageUrl,
    repoUrl: repoUrl,
    whatsIncluded: whatsIncluded,
    capabilities: capabilities,
    suggestedPrompts: suggestedPrompts,
    readmeMarkdown: readmeMarkdown,
    previewImages: previewImages,
    skills: skills,
    mcpServers: mcpServers,
    hooks: hooks,
    agents: agents,
    rules: rules,
    permissions: permissions,
    localIconPath: localIconPath,
    sourceMode: sourceMode,
    loadingRemote: loadingRemote ?? this.loadingRemote,
  );
}

/// Converts a GitHub repository URL (optionally with `/tree/<branch>/<subdir>`
/// or `/blob/<branch>/...`) to a `raw.githubusercontent.com` base URL.
String? resolveGitHubRawBaseUrl(String repoUrl) {
  final trimmed = repoUrl.trim();
  if (trimmed.isEmpty) return null;
  final uri = Uri.tryParse(trimmed);
  if (uri == null) return null;
  final host = uri.host.toLowerCase();
  if (host != 'github.com' && host != 'www.github.com') return null;

  final segs = uri.pathSegments.where((s) => s.isNotEmpty).toList();
  if (segs.length < 2) return null;
  final owner = segs[0];
  var repo = segs[1];
  if (repo.endsWith('.git')) {
    repo = repo.substring(0, repo.length - 4);
  }
  if (owner.isEmpty || repo.isEmpty) return null;

  if (segs.length >= 4 && (segs[2] == 'tree' || segs[2] == 'blob')) {
    final branch = segs[3];
    final sub = segs.length > 4
        ? (segs[2] == 'blob' ? segs.sublist(4, segs.length - 1) : segs.sublist(4))
        : const <String>[];
    final suffix = sub.isEmpty ? '' : '/${sub.join('/')}';
    return 'https://raw.githubusercontent.com/$owner/$repo/$branch$suffix';
  }
  return 'https://raw.githubusercontent.com/$owner/$repo/HEAD';
}

/// Normalizes external image URLs found in GitHub READMEs:
/// - Converts `https://github.com/<owner>/<repo>/blob/<branch>/<path>` (with or
///   without `?raw=true`) and `/raw/<branch>/<path>` to direct
///   `https://raw.githubusercontent.com/<owner>/<repo>/<branch>/<path>` URLs.
String normalizeExternalImageUrl(String rawUrl) {
  final trimmed = rawUrl.trim();
  if (trimmed.isEmpty) return trimmed;
  final uri = Uri.tryParse(trimmed);
  if (uri == null) return trimmed;
  final host = uri.host.toLowerCase();
  if (host == 'github.com' || host == 'www.github.com') {
    final segs = uri.pathSegments.where((s) => s.isNotEmpty).toList();
    if (segs.length >= 5 && (segs[2] == 'blob' || segs[2] == 'raw')) {
      final owner = segs[0];
      final repo = segs[1];
      final branch = segs[3];
      final rest = segs.sublist(4).join('/');
      return 'https://raw.githubusercontent.com/$owner/$repo/$branch/$rest';
    }
  }
  return trimmed;
}

/// Rewrites relative Markdown & HTML image paths in [markdown] to absolute URLs
/// (or `file://` URIs when [isLocalDir] is true), normalizes GitHub `/blob/`
/// image links, unwraps HTML `<picture>` / `<source>` tags, and converts simple
/// HTML `<img>` tags to Markdown image syntax so `GptMarkdown` renders cleanly.
String rewriteReadmeImageUrls(
  String markdown, {
  required String baseUrl,
  bool isLocalDir = false,
}) {
  if (markdown.isEmpty || baseUrl.isEmpty) return markdown;
  final cleanBase = baseUrl.endsWith('/')
      ? baseUrl.substring(0, baseUrl.length - 1)
      : baseUrl;

  String resolvePath(String rawPath) {
    final p = rawPath.trim();
    if (p.isEmpty) return p;
    final lower = p.toLowerCase();
    if (lower.startsWith('http://') || lower.startsWith('https://')) {
      return normalizeExternalImageUrl(p);
    }
    if (lower.startsWith('data:') || lower.startsWith('file://')) {
      return p;
    }
    var normalized = p;
    while (normalized.startsWith('./')) {
      normalized = normalized.substring(2);
    }
    if (normalized.startsWith('/')) {
      normalized = normalized.substring(1);
    }
    if (isLocalDir) {
      return 'file://$cleanBase/$normalized';
    }
    return '$cleanBase/$normalized';
  }

  // Unwrap <picture> blocks: keep inner <img> tag and drop <source> elements.
  var out = markdown.replaceAllMapped(
    RegExp(r'<picture\b[^>]*>([\s\S]*?)</picture>', caseSensitive: false),
    (m) {
      final inner = m.group(1) ?? '';
      final imgTag = RegExp(r'<img\b[^>]*>', caseSensitive: false).firstMatch(inner);
      if (imgTag != null) return imgTag.group(0)!;
      final srcSet = RegExp(
        r'''srcset\s*=\s*(?:"([^"]+)"|'([^']+)')''',
        caseSensitive: false,
      ).firstMatch(inner);
      final firstUrl = (srcSet?.group(1) ?? srcSet?.group(2) ?? '')
          .split(',')
          .first
          .trim()
          .split(' ')
          .first;
      return firstUrl.isNotEmpty ? '![]($firstUrl)' : '';
    },
  );

  // Strip raw HTML alignment/layout wrapper tags common around GitHub README banners.
  out = out
      .replaceAll(RegExp(r'</?(?:div|p|center|span)\b[^>]*>', caseSensitive: false), '\n')
      .replaceAll(RegExp(r'<br\s*/?>', caseSensitive: false), '\n');

  // Convert standalone HTML <img ... src="..."> into Markdown ![alt](url).
  out = out.replaceAllMapped(
    RegExp(r'<img\b[^>]*>', caseSensitive: false),
    (m) {
      final tag = m.group(0)!;
      final srcM = RegExp(
        r'''src\s*=\s*(?:"([^"]+)"|'([^']+)')''',
        caseSensitive: false,
      ).firstMatch(tag);
      final src = (srcM?.group(1) ?? srcM?.group(2) ?? '').trim();
      if (src.isEmpty) return '';
      final altM = RegExp(
        r'''alt\s*=\s*(?:"([^"]*)"|'([^']*)')''',
        caseSensitive: false,
      ).firstMatch(tag);
      final alt = (altM?.group(1) ?? altM?.group(2) ?? '').trim();
      return '![$alt](${resolvePath(src)})';
    },
  );

  // Rewrite Markdown image links ![alt](relative/or/github-blob/path.png)
  out = out.replaceAllMapped(
    RegExp(r'!\[([^\]]*)\]\(([^)\s]+)(?:\s+"[^"]*")?\)'),
    (m) {
      final alt = m.group(1) ?? '';
      final url = resolvePath(m.group(2) ?? '');
      return '![$alt]($url)';
    },
  );

  return out;
}

/// Extracts real showcase images / screenshots from [markdown], filtering out
/// status badges (shields.io, CI badges, license pills, etc.).
List<PluginPreviewImage> extractPreviewImagesFromMarkdown(
  String markdown, {
  String iconUrl = '',
}) {
  if (markdown.isEmpty) return const [];
  final seen = <String>{};
  final result = <PluginPreviewImage>[];
  final iconNorm = iconUrl.trim().toLowerCase();

  final imgRe = RegExp(r'!\[([^\]]*)\]\(([^)\s]+)(?:\s+"[^"]*")?\)');
  for (final m in imgRe.allMatches(markdown)) {
    final alt = (m.group(1) ?? '').trim();
    final url = (m.group(2) ?? '').trim();
    if (url.isEmpty) continue;
    final lower = url.toLowerCase();
    if (!lower.startsWith('http://') &&
        !lower.startsWith('https://') &&
        !lower.startsWith('file://')) {
      continue;
    }
    if (iconNorm.isNotEmpty && lower == iconNorm) continue;
    if (_isLikelyBadgeOrNoiseImage(lower, alt.toLowerCase())) continue;
    if (seen.add(url)) {
      result.add(PluginPreviewImage(url: url, alt: alt));
      if (result.length >= 8) break;
    }
  }
  return result;
}

/// Returns true when [url] points to a small status/action badge image
/// (e.g., shields.io, badgen.net, OpenSSF Scorecard, GitHub workflow badges).
bool isBadgeImageUrl(String url) =>
    _isLikelyBadgeOrNoiseImage(url.trim().toLowerCase(), '');

bool _isLikelyBadgeOrNoiseImage(String lowerUrl, String lowerAlt) {
  const badgeHosts = [
    'img.shields.io',
    'shields.io',
    'badgen.net',
    'badge.fury.io',
    'codecov.io',
    'coveralls.io',
    'travis-ci.',
    'circleci.com',
    'komarev.com',
    'star-history.com',
    'buymeacoffee.com',
    'opencollective.com',
    'vercel.com/button',
    'smithery.ai/badge',
    'cursor.com/deeplink',
    'glama.ai/mcp/servers',
    'api.scorecard.dev',
  ];
  for (final host in badgeHosts) {
    if (lowerUrl.contains(host)) return true;
  }
  if (lowerUrl.contains('/actions/workflows/') ||
      lowerUrl.contains('/workflows/') ||
      lowerUrl.contains('badge.svg') ||
      lowerUrl.contains('/badge/') ||
      lowerUrl.endsWith('/badge') ||
      lowerUrl.contains('?style=flat') ||
      lowerUrl.contains('?style=for-the-badge') ||
      lowerUrl.contains('add-to-')) {
    return true;
  }
  if (lowerAlt.contains('badge') ||
      lowerAlt.contains('license') ||
      lowerAlt.contains('build status') ||
      lowerAlt.contains('npm version') ||
      lowerAlt.contains('downloads')) {
    return true;
  }
  // Skip tiny icon/logo files already shown in the header.
  if (lowerUrl.endsWith('/logo.svg') ||
      lowerUrl.endsWith('/icon.svg') ||
      lowerUrl.endsWith('/favicon.ico') ||
      lowerUrl.endsWith('/favicon.png')) {
    return true;
  }
  return false;
}

/// Parsed metadata for rendering a Shields.io / Badgen / Scorecard badge as a
/// crisp native Flutter two-tone pill (works offline and avoids SVG `<image>`
/// & font-metric quirks on Android).
class ShieldsBadgeMeta {
  const ShieldsBadgeMeta({
    required this.leftLabel,
    required this.rightLabel,
    this.leftColorHex = '555555',
    this.rightColorHex = '2563EB',
  });

  final String leftLabel;
  final String rightLabel;
  final String leftColorHex;
  final String rightColorHex;
}

/// Extracts badge text and accent colors from a live Shields/Badgen SVG body
/// or directly from its URL (`/badge/<left>-<right>-<color>`).
ShieldsBadgeMeta? parseShieldsBadgeMeta(String url, {String? svgBody}) {
  // 1. Prefer live SVG <title> / aria-label and <rect fill="#..."> colors when fetched.
  if (svgBody != null && svgBody.contains('<svg')) {
    final titleM =
        RegExp(r'<title>([^<]+)</title>', caseSensitive: false).firstMatch(svgBody) ??
        RegExp(r'aria-label="([^"]+)"', caseSensitive: false).firstMatch(svgBody);
    final rawLabel = (titleM?.group(1) ?? '').trim();
    if (rawLabel.isNotEmpty) {
      final fills = RegExp(r'<rect[^>]*fill="#([0-9a-fA-F]{3,6})"', caseSensitive: false)
          .allMatches(svgBody)
          .map((m) => _expandHexColor(m.group(1)!))
          .toList();
      final leftHex = fills.isNotEmpty ? fills.first : '555555';
      final rightHex = fills.length >= 2 ? fills[1] : leftHex;
      final colonIdx = rawLabel.indexOf(':');
      if (colonIdx > 0 && colonIdx < rawLabel.length - 1) {
        return ShieldsBadgeMeta(
          leftLabel: rawLabel.substring(0, colonIdx).trim(),
          rightLabel: rawLabel.substring(colonIdx + 1).trim(),
          leftColorHex: leftHex,
          rightColorHex: rightHex,
        );
      }
      return ShieldsBadgeMeta(
        leftLabel: '',
        rightLabel: rawLabel,
        leftColorHex: leftHex,
        rightColorHex: rightHex,
      );
    }
  }

  // 2. Fallback: parse directly from img.shields.io/badge/<left>-<right>-<color>
  final uri = Uri.tryParse(url.trim());
  if (uri == null) return null;
  final host = uri.host.toLowerCase();
  final segs = uri.pathSegments.where((s) => s.isNotEmpty).toList();

  if (host.contains('shields.io')) {
    if (segs.length >= 2 && segs[0] == 'badge') {
      final spec = Uri.decodeComponent(segs.sublist(1).join('/'));
      // Split on single '-' (keeping '--' escaped hyphens)
      final parts = spec
          .replaceAll('--', '\u0000')
          .split('-')
          .map((s) => s.replaceAll('\u0000', '-').replaceAll('_', ' ').trim())
          .where((s) => s.isNotEmpty)
          .toList();
      if (parts.length >= 3) {
        final colorHex = _resolveShieldsColor(parts.last);
        final left = parts.first;
        final right = parts.sublist(1, parts.length - 1).join('-');
        return ShieldsBadgeMeta(
          leftLabel: left,
          rightLabel: right,
          rightColorHex: colorHex,
        );
      }
      if (parts.length == 2) {
        return ShieldsBadgeMeta(
          leftLabel: '',
          rightLabel: parts.first,
          rightColorHex: _resolveShieldsColor(parts.last),
        );
      }
    }
    if (segs.length >= 3 && segs[0] == 'npm') {
      final kind = segs[1] == 'v'
          ? 'npm'
          : (segs[1] == 'l' ? 'license' : 'npm ${segs[1]}');
      final pkg = Uri.decodeComponent(segs.sublist(2).join('/'))
          .replaceAll('.svg', '');
      return ShieldsBadgeMeta(
        leftLabel: kind,
        rightLabel: pkg,
        rightColorHex: _resolveShieldsColor(uri.queryParameters['color'] ?? 'red'),
      );
    }
    if (segs.length >= 3 && segs[0] == 'github') {
      return ShieldsBadgeMeta(
        leftLabel: segs[1],
        rightLabel: segs.sublist(2).join('/').replaceAll('.svg', ''),
        rightColorHex: _resolveShieldsColor(uri.queryParameters['color'] ?? 'blue'),
      );
    }
  }

  if (host.contains('scorecard.dev')) {
    return const ShieldsBadgeMeta(
      leftLabel: 'OpenSSF Scorecard',
      rightLabel: 'Verified',
      rightColorHex: '2E7D32',
    );
  }
  return null;
}

String _expandHexColor(String hex) {
  final h = hex.trim().replaceFirst('#', '').toUpperCase();
  if (h.length == 3) {
    return '${h[0]}${h[0]}${h[1]}${h[1]}${h[2]}${h[2]}';
  }
  return h.length == 6 ? h : '2563EB';
}

String _resolveShieldsColor(String raw) {
  final clean = raw.trim().replaceFirst('#', '').toLowerCase();
  if (RegExp(r'^[0-9a-f]{6}$').hasMatch(clean) ||
      RegExp(r'^[0-9a-f]{3}$').hasMatch(clean)) {
    return _expandHexColor(clean);
  }
  return switch (clean) {
    'brightgreen' || 'success' => '22C55E',
    'green' => '16A34A',
    'yellowgreen' => '84CC16',
    'yellow' || 'warning' => 'EAB308',
    'orange' || 'important' => 'F97316',
    'red' || 'critical' => 'DC2626',
    'blue' || 'informational' => '2563EB',
    'blueviolet' || 'purple' => '7C3AED',
    'lightgrey' || 'lightgray' || 'gray' || 'grey' || 'inactive' => '6B7280',
    'black' => '1C1917',
    _ => '2563EB',
  };
}

/// Sanitizes SVG XML so `flutter_svg` (`vector_graphics_compiler`) renders
/// external GitHub README SVGs cleanly without choking on `<filter>` blocks,
/// `<script>` tags, or nested `data:image/svg+xml` `<image>` elements.
String sanitizeSvgForFlutter(String rawSvg) {
  var out = rawSvg;
  out = out.replaceAll(
    RegExp(r'<script\b[^>]*>[\s\S]*?</script>', caseSensitive: false),
    '',
  );
  out = out.replaceAll(
    RegExp(r'<filter\b[^>]*>[\s\S]*?</filter>', caseSensitive: false),
    '',
  );
  out = out.replaceAll(
    RegExp(r'''\s+filter\s*=\s*(?:"[^"]*"|'[^']*')''', caseSensitive: false),
    '',
  );
  // flutter_svg cannot recursively decode nested SVG data URIs inside <image>.
  out = out.replaceAll(
    RegExp(
      r'''<image\b[^>]*(?:href|xlink:href)\s*=\s*(?:"data:image/svg\+xml[^"]*"|'data:image/svg\+xml[^']*')[^>]*/?>''',
      caseSensitive: false,
    ),
    '',
  );
  return out;
}

/// Parses YAML frontmatter (`--- ... ---`) for `name`, `description`, and
/// `alwaysApply` fields (supports single-line and multiline `>-` / `|` scalars).
({String name, String description, bool alwaysApply}) parseYamlFrontmatter(
  String raw,
) {
  final trimmed = raw.trimLeft();
  if (!trimmed.startsWith('---')) {
    return (name: '', description: '', alwaysApply: false);
  }
  final endIdx = trimmed.indexOf('\n---', 3);
  if (endIdx < 0) return (name: '', description: '', alwaysApply: false);
  final yaml = trimmed.substring(3, endIdx);
  final lines = yaml.split('\n');

  String readKey(String key) {
    final prefix = '$key:';
    for (var i = 0; i < lines.length; i++) {
      final line = lines[i];
      if (!line.trimLeft().startsWith(prefix)) continue;
      var value = line.substring(line.indexOf(':') + 1).trim();
      if (value == '>' || value == '>-' || value == '|' || value == '|-') {
        final buf = <String>[];
        for (var j = i + 1; j < lines.length; j++) {
          final next = lines[j];
          if (next.trim().isEmpty) {
            if (buf.isNotEmpty) buf.add('');
            continue;
          }
          if (!next.startsWith(' ') && !next.startsWith('\t')) break;
          buf.add(next.trim());
        }
        value = buf.join(' ').trim();
      }
      if ((value.startsWith('"') && value.endsWith('"')) ||
          (value.startsWith("'") && value.endsWith("'"))) {
        if (value.length >= 2) value = value.substring(1, value.length - 1);
      }
      return value.trim();
    }
    return '';
  }

  final alwaysRaw = readKey('alwaysApply').toLowerCase();
  return (
    name: readKey('name'),
    description: readKey('description'),
    alwaysApply: alwaysRaw == 'true',
  );
}

/// Parses an `mcp_config.json` document into structured MCP server details
/// (transport type, endpoint/command, OAuth info, and required variables).
List<PluginMcpServerDetail> parseMcpServersFromJson(
  String rawJson, {
  required String pluginId,
}) {
  final servers = <PluginMcpServerDetail>[];
  try {
    final decoded = jsonDecode(rawJson);
    if (decoded is! Map) return const [];
    final rawServers = decoded['mcpServers'];
    if (rawServers is! Map) return const [];

    for (final entry in rawServers.entries) {
      final key = entry.key.toString();
      final cfg = entry.value;
      if (cfg is! Map) continue;

      final url =
          (cfg['serverUrl'] as String? ??
                  cfg['url'] as String? ??
                  cfg['httpUrl'] as String? ??
                  '')
              .trim();
      final command = (cfg['command'] as String? ?? '').trim();
      final args = cfg['args'] is List
          ? (cfg['args'] as List).map((e) => e.toString()).toList()
          : const <String>[];
      final isRemote = url.isNotEmpty;
      final target = isRemote
          ? url
          : [command, ...args].where((s) => s.isNotEmpty).join(' ');

      var requiresOAuth = false;
      var explicitOAuthDisabled = false;
      final scopes = <String>[];
      final oauth = cfg['oauth'];
      if (oauth == true) {
        requiresOAuth = true;
      } else if (oauth == false) {
        explicitOAuthDisabled = true;
      } else if (oauth is Map) {
        if (oauth['enabled'] == false) {
          explicitOAuthDisabled = true;
        } else {
          requiresOAuth = true;
        }
        if (oauth['scopes'] is List) {
          for (final s in oauth['scopes'] as List) {
            final str = s.toString().trim();
            if (str.isNotEmpty) scopes.add(str);
          }
        }
      }

      final vars = <PluginCredentialVar>[];
      final seenVar = <String>{};
      final rawVars = cfg['variables'];
      if (rawVars is List) {
        for (final item in rawVars) {
          if (item is! Map) continue;
          final name = (item['name'] as String? ?? '').trim();
          if (name.isEmpty || !seenVar.add(name)) continue;
          vars.add(
            PluginCredentialVar(
              name: name,
              label: (item['label'] as String? ?? name).trim(),
              description: (item['description'] as String? ?? '').trim(),
              helpUrl: (item['helpUrl'] as String? ?? '').trim(),
              defaultValue: (item['default'] as String? ?? '').trim(),
              secret: item['secret'] != false,
              required: item['required'] != false,
              serverKey: key,
            ),
          );
        }
      } else if (rawVars is Map) {
        for (final ve in rawVars.entries) {
          final name = ve.key.toString().trim();
          if (name.isEmpty || !seenVar.add(name)) continue;
          final meta = ve.value is Map ? ve.value as Map : const {};
          vars.add(
            PluginCredentialVar(
              name: name,
              label: (meta['label'] as String? ?? name).trim(),
              description: (meta['description'] as String? ?? '').trim(),
              helpUrl: (meta['helpUrl'] as String? ?? '').trim(),
              defaultValue: (meta['default'] as String? ?? '').trim(),
              secret: meta['secret'] != false,
              required: meta['required'] != false,
              serverKey: key,
            ),
          );
        }
      }

      // Also scan `${VAR}` references in headers/env/url/args.
      final encodedCfg = jsonEncode(cfg);
      for (final m in RegExp(r'\$\{([A-Z][A-Z0-9_]{1,63})\}').allMatches(encodedCfg)) {
        final vName = m.group(1)!;
        if (vName == 'PLUGIN_ROOT' || vName == 'HOME' || vName == 'WORKSPACE') {
          continue;
        }
        if (seenVar.add(vName)) {
          vars.add(
            PluginCredentialVar(
              name: vName,
              label: vName,
              secret: vName.contains('KEY') ||
                  vName.contains('TOKEN') ||
                  vName.contains('SECRET') ||
                  vName.contains('PASSWORD'),
              serverKey: key,
            ),
          );
        }
      }

      // Remote HTTPS MCP servers with no static auth headers and no required
      // variables rely on MCP OAuth 2.1 auto-discovery (e.g. Cloudflare, Linear).
      final headers = cfg['headers'];
      final hasStaticAuthHeader =
          headers is Map &&
          headers.entries.any((h) {
            final hk = h.key.toString().toLowerCase();
            final hv = (h.value?.toString() ?? '').trim();
            return hv.isNotEmpty &&
                (hk == 'authorization' ||
                    hk == 'x-api-key' ||
                    hk == 'api-key' ||
                    hk == 'apikey' ||
                    hk == 'x-auth-token');
          });
      final authProviderType = (cfg['authProviderType'] as String? ?? '')
          .trim()
          .toLowerCase();
      if (!requiresOAuth &&
          !explicitOAuthDisabled &&
          isRemote &&
          url.startsWith('https://') &&
          vars.isEmpty &&
          !hasStaticAuthHeader &&
          authProviderType != 'google_credentials') {
        requiresOAuth = true;
      }

      servers.add(
        PluginMcpServerDetail(
          key: key,
          namespacedKey: pluginMcpOverrideKey(pluginId, key),
          isRemoteHttps: isRemote,
          target: target,
          requiresOAuth: requiresOAuth,
          oauthScopes: scopes,
          variables: vars,
        ),
      );
    }
  } catch (_) {}
  return servers;
}

/// Parses a `hooks.json` manifest into readable lifecycle hook summaries.
List<PluginHookSummary> parseHooksFromJson(String rawJson) {
  final hooks = <PluginHookSummary>[];
  try {
    final decoded = jsonDecode(rawJson);
    if (decoded is! Map) return const [];
    final rawHooks = decoded['hooks'] is Map ? decoded['hooks'] as Map : decoded;
    for (final entry in rawHooks.entries) {
      final event = entry.key.toString();
      if (event.startsWith(r'$')) continue;
      final list = entry.value;
      if (list is! List) continue;
      for (final group in list) {
        if (group is! Map) continue;
        final matcher = (group['matcher'] as String? ?? '').trim();
        final subHooks = group['hooks'] is List ? group['hooks'] as List : [group];
        for (final h in subHooks) {
          if (h is! Map) continue;
          final cmd = (h['command'] as String? ?? '').trim();
          final prompt = (h['prompt'] as String? ?? '').trim();
          final action = cmd.isNotEmpty ? cmd : prompt;
          if (action.isEmpty) continue;
          hooks.add(
            PluginHookSummary(
              event: event,
              matcher: matcher,
              action: action,
              isShellCommand: cmd.isNotEmpty,
            ),
          );
        }
      }
    }
  } catch (_) {}
  return hooks;
}

/// Extracts `/skill-name` or bullet/table skill items mentioned in a README when
/// local `skills/` has not yet been installed.
List<PluginSkillSummary> extractSkillsFromReadme(String markdown) {
  if (markdown.isEmpty) return const [];
  final seen = <String>{};
  final skills = <PluginSkillSummary>[];

  // Pattern 1: `/command-name` followed by description on the same line
  final slashRe = RegExp(
    r'(?:^|\n)\s*(?:[-*]\s*|\|\s*)`(/([a-z][a-z0-9_-]{2,48}))`\s*(?:[:—–\-|]\s*|\s+)([^\n|]{8,160})',
  );
  for (final m in slashRe.allMatches(markdown)) {
    final name = m.group(2)!;
    final desc = m.group(3)!.replaceAll('`', '').trim();
    if (seen.add(name)) {
      skills.add(PluginSkillSummary(name: name, description: desc));
      if (skills.length >= 24) break;
    }
  }
  return skills;
}

/// Synthesizes transparent Chinese permission disclosures from manifest data
/// (MCP servers, variables, OAuth, hooks) + curated catalog metadata.
List<PluginPermissionItem> buildPermissionDisclosures({
  required MarketplacePluginEntry entry,
  required List<PluginMcpServerDetail> mcpServers,
  required List<PluginHookSummary> hooks,
  List<PluginAgentOrRuleSummary> rules = const [],
}) {
  final items = <PluginPermissionItem>[];
  final seenTitles = <String>{};

  void addItem(PluginPermissionItem item) {
    if (seenTitles.add('${item.category}:${item.title}')) {
      items.add(item);
    }
  }

  for (final server in mcpServers) {
    if (server.isRemoteHttps) {
      addItem(
        PluginPermissionItem(
          category: '网络 / 远程 MCP',
          title: '连接远程服务：${server.key}',
          detail: server.target.isNotEmpty
              ? '通过 HTTPS 调用远程 MCP 端点：${server.target}'
              : '通过 HTTPS 连接远程托管 MCP 工具服务。',
          level: PluginPermissionLevel.info,
        ),
      );
    } else {
      addItem(
        PluginPermissionItem(
          category: '本地进程执行',
          title: '启动本地 stdio 服务：${server.key}',
          detail: server.target.isNotEmpty
              ? '将在运行环境内执行命令：${server.target}'
              : '将在本地运行环境启动子进程以提供工具能力。',
          level: PluginPermissionLevel.elevated,
        ),
      );
    }
    if (server.requiresOAuth) {
      addItem(
        PluginPermissionItem(
          category: 'OAuth 账号授权',
          title: '需要 OAuth 授权登录 (${server.key})',
          detail: server.oauthScopes.isNotEmpty
              ? '请求授权范围：${server.oauthScopes.join(', ')}'
              : '首次调用该服务时需通过浏览器完成 OAuth 授权，授权范围可在登录页确认。',
          level: PluginPermissionLevel.account,
        ),
      );
    }
    if (server.variables.isNotEmpty) {
      final names = server.variables.map((v) => v.name).join('、');
      addItem(
        PluginPermissionItem(
          category: 'API 密钥 / 环境变量',
          title: '需要配置 ${server.variables.length} 项凭据变量',
          detail: '涉及变量：$names（仅保存在本机 ~/.gemini/config 配置文件中，可随时修改或移除）。',
          level: PluginPermissionLevel.account,
        ),
      );
    }
  }

  for (final hook in hooks) {
    addItem(
      PluginPermissionItem(
        category: '生命周期 Hook',
        title: hook.isShellCommand
            ? '拦截 ${hook.event} 并执行命令'
            : '拦截 ${hook.event} 触发提示词检查',
        detail: hook.matcher.isNotEmpty
            ? '匹配器 ${hook.matcher} → ${hook.action}'
            : hook.action,
        level: hook.isShellCommand
            ? PluginPermissionLevel.elevated
            : PluginPermissionLevel.account,
      ),
    );
  }

  for (final p in entry.permissions) {
    final parts = p.split('：');
    final title = parts.length >= 2 ? parts.first.trim() : '访问说明';
    final detail = parts.length >= 2 ? parts.sublist(1).join('：').trim() : p;
    final lower = p.toLowerCase();
    final level = lower.contains('stdio') ||
            lower.contains('进程') ||
            lower.contains('hook') ||
            lower.contains('shell')
        ? PluginPermissionLevel.elevated
        : (lower.contains('oauth') ||
                lower.contains('账号') ||
                lower.contains('密钥') ||
                lower.contains('api'))
            ? PluginPermissionLevel.account
            : PluginPermissionLevel.info;
    addItem(
      PluginPermissionItem(
        category: level == PluginPermissionLevel.account ? '账号 / 凭据' : '权限说明',
        title: title,
        detail: detail,
        level: level,
      ),
    );
  }

  if (items.isEmpty) {
    switch (entry.mobileCompat) {
      case PluginMobileCompat.oauth:
        addItem(
          const PluginPermissionItem(
            category: 'OAuth 账号授权',
            title: '远程 MCP 需要浏览器 OAuth 授权',
            detail: '安装后首次连接需在内置终端执行 /mcp 完成账号登录授权；不会向第三方暴露你的本地源码目录。',
            level: PluginPermissionLevel.account,
          ),
        );
      case PluginMobileCompat.apiKey:
        addItem(
          const PluginPermissionItem(
            category: 'API 密钥 / 凭据',
            title: '需要配置服务 API Key 或令牌',
            detail: '安装后可在 AGY Go 内通过「配置凭据」安全填入所需变量，并保存在本机配置目录。',
            level: PluginPermissionLevel.account,
          ),
        );
      case PluginMobileCompat.desktopNote:
        addItem(
          const PluginPermissionItem(
            category: '桌面 / 本地工具依赖',
            title: '部分组件依赖桌面端或本地 CLI 工具',
            detail: '插件包含本地工具链或交互式视图组件；在手机端可安全使用其 Skills 与 Rules 指导能力。',
            level: PluginPermissionLevel.elevated,
          ),
        );
      case PluginMobileCompat.full:
        addItem(
          const PluginPermissionItem(
            category: '技能与规则注入',
            title: '按需加载上下文指令（低权限）',
            detail: '主要提供专业领域 Skills、工作流指南或只读公开文档检索，无需额外敏感账号授权。',
            level: PluginPermissionLevel.info,
          ),
        );
    }
  }

  if (rules.any((r) => r.isAlwaysOn)) {
    addItem(
      const PluginPermissionItem(
        category: '常驻上下文规则',
        title: '包含常驻生效的 Rules / AGENTS.md',
        detail: '启用后会自动向会话系统指令注入编码规范或工作流约束，关闭插件开关即可停用。',
        level: PluginPermissionLevel.info,
      ),
    );
  }

  return items;
}

/// Checks whether an installed local plugin directory ships its own icon file
/// (`logo` in `plugin.json` or conventional `assets/logo.*` / `logo.*`).
String? resolveLocalPluginIconPath(String? pluginDir) {
  final dir = (pluginDir ?? '').trim();
  if (dir.isEmpty) return null;
  try {
    final candidates = <String>[];
    for (final mf in ['$dir/.antigravity-plugin/plugin.json', '$dir/plugin.json']) {
      final f = File(mf);
      if (f.existsSync()) {
        final decoded = jsonDecode(f.readAsStringSync());
        if (decoded is Map && decoded['logo'] is String) {
          final rel = (decoded['logo'] as String).trim();
          if (rel.isNotEmpty && !rel.startsWith('http')) {
            candidates.add('$dir/$rel');
          }
        }
        break;
      }
    }
    candidates.addAll([
      '$dir/assets/logo.png',
      '$dir/assets/logo.webp',
      '$dir/assets/logo.svg',
      '$dir/assets/icon.png',
      '$dir/assets/icon.svg',
      '$dir/logo.png',
      '$dir/logo.svg',
      '$dir/icon.png',
      '$dir/icon.svg',
    ]);
    for (final path in candidates) {
      if (File(path).existsSync()) return path;
    }
  } catch (_) {}
  return null;
}

/// Builds an immediate offline [PluginDetailBundle] from catalog + CLI status
/// so the detail page opens with zero spinner delay.
PluginDetailBundle buildCatalogDetailBundle(
  MarketplacePluginEntry entry, {
  AgyPluginItem? localPlugin,
  CliInstalledPlugin? cliPlugin,
}) {
  final cliSkills = (cliPlugin?.skills ?? const <String>[])
      .map((s) => PluginSkillSummary(name: s, fromLocalDisk: true))
      .toList();
  final cliMcp = (cliPlugin?.mcpServers ?? const <String>[])
      .map(
        (m) => PluginMcpServerDetail(
          key: m,
          namespacedKey: '${entry.id}_$m',
          isRemoteHttps: entry.mobileCompat != PluginMobileCompat.desktopNote,
          target: '',
          requiresOAuth: entry.mobileCompat == PluginMobileCompat.oauth,
        ),
      )
      .toList();
  final cliAgents = (cliPlugin?.agents ?? const <String>[])
      .map((a) => PluginAgentOrRuleSummary(name: a))
      .toList();
  final cliRules = (cliPlugin?.rules ?? const <String>[])
      .map((r) => PluginAgentOrRuleSummary(name: r))
      .toList();
  final cliHooks = (cliPlugin?.hooks ?? const <String>[])
      .map((h) => PluginHookSummary(event: h, action: '已注册生命周期钩子'))
      .toList();

  return PluginDetailBundle(
    pluginId: entry.id,
    version: (cliPlugin?.version.isNotEmpty == true
            ? cliPlugin!.version
            : localPlugin?.version) ??
        '',
    authorName: entry.author,
    homepageUrl: entry.homepageUrl,
    repoUrl: entry.repoUrl,
    whatsIncluded: entry.whatsIncluded,
    capabilities: entry.capabilities,
    suggestedPrompts: entry.suggestedPrompts,
    skills: cliSkills,
    mcpServers: cliMcp,
    hooks: cliHooks,
    agents: cliAgents,
    rules: cliRules,
    permissions: buildPermissionDisclosures(
      entry: entry,
      mcpServers: cliMcp,
      hooks: cliHooks,
      rules: cliRules,
    ),
    localIconPath: resolveLocalPluginIconPath(localPlugin?.dirPath),
    sourceMode: 'catalog',
    loadingRemote: true,
  );
}

final Map<String, PluginDetailBundle> _remoteDetailCache = {};

/// Inspects rich plugin details from local disk (when installed) or live from
/// GitHub raw manifests/README (before install), merging onto curated metadata.
Future<PluginDetailBundle> inspectPluginDetail(
  MarketplacePluginEntry entry, {
  AgyPluginItem? localPlugin,
  CliInstalledPlugin? cliPlugin,
  bool allowNetwork = true,
}) async {
  final dir = (localPlugin?.dirPath ?? cliPlugin?.path ?? '').trim();
  if (dir.isNotEmpty && await Directory(dir).exists()) {
    return _inspectLocalPluginDirectory(
      entry,
      dirPath: dir,
      cliPlugin: cliPlugin,
    );
  }

  final cacheKey = '${entry.id}@${entry.marketplace}|${entry.repoUrl}';
  final cached = _remoteDetailCache[cacheKey];
  if (cached != null) return cached;

  final base = buildCatalogDetailBundle(
    entry,
    localPlugin: localPlugin,
    cliPlugin: cliPlugin,
  ).copyWith(loadingRemote: false);

  if (!allowNetwork) return base;
  final rawBase = resolveGitHubRawBaseUrl(entry.repoUrl);
  if (rawBase == null) return base;

  final fetched = await _inspectRemoteGitHubPlugin(entry, rawBase, base);
  _remoteDetailCache[cacheKey] = fetched;
  return fetched;
}

Future<PluginDetailBundle> _inspectLocalPluginDirectory(
  MarketplacePluginEntry entry, {
  required String dirPath,
  CliInstalledPlugin? cliPlugin,
}) async {
  var version = cliPlugin?.version ?? '';
  var license = '';
  var authorName = entry.author;
  var authorUrl = '';
  var homepageUrl = entry.homepageUrl;
  var repoUrl = entry.repoUrl;
  final prompts = <String>[...entry.suggestedPrompts];

  // 1. plugin.json
  for (final rel in ['.antigravity-plugin/plugin.json', 'plugin.json']) {
    final f = File('$dirPath/$rel');
    if (await f.exists()) {
      try {
        final decoded = jsonDecode(await f.readAsString());
        if (decoded is Map) {
          final v = (decoded['version'] as String? ?? '').trim();
          if (v.isNotEmpty) version = v;
          license = (decoded['license'] as String? ?? '').trim();
          final hp = (decoded['homepage'] as String? ?? '').trim();
          if (hp.isNotEmpty) homepageUrl = hp;
          final rp = (decoded['repository'] as String? ?? '').trim();
          if (rp.isNotEmpty) repoUrl = rp;
          final rawAuthor = decoded['author'];
          if (rawAuthor is String && rawAuthor.trim().isNotEmpty) {
            authorName = rawAuthor.trim();
          } else if (rawAuthor is Map) {
            final an = (rawAuthor['name'] as String? ?? '').trim();
            if (an.isNotEmpty) authorName = an;
            authorUrl = (rawAuthor['url'] as String? ?? '').trim();
          }
          if (decoded['suggestedPrompts'] is List) {
            for (final p in decoded['suggestedPrompts'] as List) {
              final s = p.toString().trim();
              if (s.isNotEmpty && !prompts.contains(s)) prompts.insert(0, s);
            }
          }
        }
      } catch (_) {}
      break;
    }
  }

  // 2. README.md
  var readme = '';
  for (final rel in ['README.md', '.antigravity-plugin/README.md', 'readme.md']) {
    final f = File('$dirPath/$rel');
    if (await f.exists()) {
      try {
        readme = rewriteReadmeImageUrls(
          await f.readAsString(),
          baseUrl: dirPath,
          isLocalDir: true,
        );
      } catch (_) {}
      break;
    }
  }

  // 3. skills/*/SKILL.md
  final skills = <PluginSkillSummary>[];
  final skillsDir = Directory('$dirPath/skills');
  if (await skillsDir.exists()) {
    await for (final sub in skillsDir.list(followLinks: false)) {
      if (sub is! Directory) continue;
      final skillFile = File('${sub.path}/SKILL.md');
      if (!await skillFile.exists()) continue;
      try {
        final fm = parseYamlFrontmatter(await skillFile.readAsString());
        final fallbackName = sub.path.split('/').last;
        skills.add(
          PluginSkillSummary(
            name: fm.name.isNotEmpty ? fm.name : fallbackName,
            description: fm.description,
            fromLocalDisk: true,
          ),
        );
      } catch (_) {}
    }
  }
  skills.sort((a, b) => a.name.compareTo(b.name));

  // 4. mcp_config.json / .mcp.json / mcp.json
  final mcpServers = <PluginMcpServerDetail>[];
  final seenMcpKeys = <String>{};
  for (final rel in const ['mcp_config.json', '.mcp.json', 'mcp.json']) {
    final mcpFile = File('$dirPath/$rel');
    if (!await mcpFile.exists()) continue;
    try {
      final parsed = parseMcpServersFromJson(
        await mcpFile.readAsString(),
        pluginId: entry.id,
      );
      for (final srv in parsed) {
        if (seenMcpKeys.add(srv.key)) {
          mcpServers.add(srv);
        }
      }
    } catch (_) {}
  }

  // 5. hooks.json
  var hooks = const <PluginHookSummary>[];
  final hooksFile = File('$dirPath/hooks.json');
  if (await hooksFile.exists()) {
    try {
      hooks = parseHooksFromJson(await hooksFile.readAsString());
    } catch (_) {}
  }

  // 6. agents/*.md
  final agents = <PluginAgentOrRuleSummary>[];
  final agentsDir = Directory('$dirPath/agents');
  if (await agentsDir.exists()) {
    await for (final f in agentsDir.list(followLinks: false)) {
      if (f is! File || !f.path.toLowerCase().endsWith('.md')) continue;
      try {
        final fm = parseYamlFrontmatter(await f.readAsString());
        final fallback = f.path.split('/').last.replaceAll('.md', '');
        agents.add(
          PluginAgentOrRuleSummary(
            name: fm.name.isNotEmpty ? fm.name : fallback,
            description: fm.description,
          ),
        );
      } catch (_) {}
    }
  }

  // 7. rules/*.md
  final rules = <PluginAgentOrRuleSummary>[];
  final rulesDir = Directory('$dirPath/rules');
  if (await rulesDir.exists()) {
    await for (final f in rulesDir.list(followLinks: false)) {
      if (f is! File || !f.path.toLowerCase().endsWith('.md')) continue;
      try {
        final fileName = f.path.split('/').last;
        final fm = parseYamlFrontmatter(await f.readAsString());
        rules.add(
          PluginAgentOrRuleSummary(
            name: fm.name.isNotEmpty ? fm.name : fileName.replaceAll('.md', ''),
            description: fm.description,
            isAlwaysOn: fileName.toUpperCase() == 'AGENTS.MD' || fm.alwaysApply,
          ),
        );
      } catch (_) {}
    }
  }

  final previewImages = extractPreviewImagesFromMarkdown(
    readme,
    iconUrl: entry.iconUrl,
  );
  final effectiveSkills = skills.isNotEmpty
      ? skills
      : extractSkillsFromReadme(readme);

  return PluginDetailBundle(
    pluginId: entry.id,
    version: version,
    license: license,
    authorName: authorName,
    authorUrl: authorUrl,
    homepageUrl: homepageUrl,
    repoUrl: repoUrl,
    whatsIncluded: entry.whatsIncluded,
    capabilities: entry.capabilities,
    suggestedPrompts: prompts.take(6).toList(),
    readmeMarkdown: readme,
    previewImages: previewImages,
    skills: effectiveSkills,
    mcpServers: mcpServers,
    hooks: hooks,
    agents: agents,
    rules: rules,
    permissions: buildPermissionDisclosures(
      entry: entry,
      mcpServers: mcpServers,
      hooks: hooks,
      rules: rules,
    ),
    localIconPath: resolveLocalPluginIconPath(dirPath),
    sourceMode: 'local',
    loadingRemote: false,
  );
}

Future<PluginDetailBundle> _inspectRemoteGitHubPlugin(
  MarketplacePluginEntry entry,
  String rawBase,
  PluginDetailBundle fallback,
) async {
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 5);
  Future<String?> fetchText(String relPath) async {
    try {
      final req = await client.getUrl(Uri.parse('$rawBase/$relPath'));
      req.headers.set(HttpHeaders.userAgentHeader, 'AGY-Go/1.0');
      final resp = await req.close().timeout(const Duration(seconds: 6));
      if (resp.statusCode != 200) {
        await resp.drain<void>();
        return null;
      }
      final body = await resp.transform(utf8.decoder).join();
      // Cap very large README files to avoid UI lag.
      return body.length > 48000 ? '${body.substring(0, 48000)}\n\n…' : body;
    } catch (_) {
      return null;
    }
  }

  try {
    final results = await Future.wait<String?>([
      fetchText('.antigravity-plugin/plugin.json'),
      fetchText('plugin.json'),
      fetchText('mcp_config.json'),
      fetchText('hooks.json'),
      fetchText('README.md'),
      fetchText('.antigravity-plugin/README.md'),
    ]);

    final manifestRaw = results[0] ?? results[1];
    final mcpRaw = results[2];
    final hooksRaw = results[3];
    final readmeRaw = results[4] ?? results[5];

    var version = fallback.version;
    var license = fallback.license;
    var authorName = fallback.authorName;
    var authorUrl = fallback.authorUrl;
    var homepageUrl = fallback.homepageUrl;
    final prompts = <String>[...fallback.suggestedPrompts];

    if (manifestRaw != null && manifestRaw.trim().isNotEmpty) {
      try {
        final decoded = jsonDecode(manifestRaw);
        if (decoded is Map) {
          final v = (decoded['version'] as String? ?? '').trim();
          if (v.isNotEmpty) version = v;
          final lic = (decoded['license'] as String? ?? '').trim();
          if (lic.isNotEmpty) license = lic;
          final hp = (decoded['homepage'] as String? ?? '').trim();
          if (hp.isNotEmpty) homepageUrl = hp;
          final rawAuthor = decoded['author'];
          if (rawAuthor is String && rawAuthor.trim().isNotEmpty) {
            authorName = rawAuthor.trim();
          } else if (rawAuthor is Map) {
            final an = (rawAuthor['name'] as String? ?? '').trim();
            if (an.isNotEmpty) authorName = an;
            authorUrl = (rawAuthor['url'] as String? ?? '').trim();
          }
          if (decoded['suggestedPrompts'] is List) {
            for (final p in decoded['suggestedPrompts'] as List) {
              final s = p.toString().trim();
              if (s.isNotEmpty && !prompts.contains(s)) prompts.insert(0, s);
            }
          }
        }
      } catch (_) {}
    }

    final mcpServers = mcpRaw != null
        ? parseMcpServersFromJson(mcpRaw, pluginId: entry.id)
        : fallback.mcpServers;
    final hooks = hooksRaw != null ? parseHooksFromJson(hooksRaw) : fallback.hooks;

    final rewrittenReadme = readmeRaw != null
        ? rewriteReadmeImageUrls(readmeRaw, baseUrl: rawBase)
        : '';
    final previewImages = extractPreviewImagesFromMarkdown(
      rewrittenReadme,
      iconUrl: entry.iconUrl,
    );
    final readmeSkills = extractSkillsFromReadme(rewrittenReadme);
    final effectiveSkills = fallback.skills.isNotEmpty
        ? fallback.skills
        : readmeSkills;

    final gotRemoteData = manifestRaw != null ||
        mcpRaw != null ||
        hooksRaw != null ||
        readmeRaw != null;

    return PluginDetailBundle(
      pluginId: entry.id,
      version: version,
      license: license,
      authorName: authorName,
      authorUrl: authorUrl,
      homepageUrl: homepageUrl,
      repoUrl: entry.repoUrl,
      whatsIncluded: entry.whatsIncluded,
      capabilities: entry.capabilities,
      suggestedPrompts: prompts.take(6).toList(),
      readmeMarkdown: rewrittenReadme,
      previewImages: previewImages,
      skills: effectiveSkills,
      mcpServers: mcpServers,
      hooks: hooks,
      agents: fallback.agents,
      rules: fallback.rules,
      permissions: buildPermissionDisclosures(
        entry: entry,
        mcpServers: mcpServers,
        hooks: hooks,
        rules: fallback.rules,
      ),
      localIconPath: fallback.localIconPath,
      sourceMode: gotRemoteData ? 'remote' : 'catalog',
      loadingRemote: false,
    );
  } finally {
    client.close(force: true);
  }
}

/// Optional Riverpod toggle for tests to disable live network detail fetches.
final pluginDetailAllowNetworkProvider = Provider<bool>((ref) => true);
