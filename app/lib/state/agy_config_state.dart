import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:acp_client/acp_client.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'hosts_state.dart';
import 'plugin_marketplace_state.dart';
import 'plugin_preflight.dart';
import 'runtime_state.dart';
import 'workspaces_state.dart';

/// User-configured MCP server entry stored in `~/.gemini/config/mcp_config.json`
/// (with legacy fallback to `~/.gemini/antigravity-cli/settings.json`).
class AgyMcpServerEntry {
  const AgyMcpServerEntry({
    required this.name,
    required this.transport, // 'stdio' | 'http' | 'sse'
    this.command = '',
    this.args = const [],
    this.url = '',
    this.headers = const {},
    this.env = const {},
    this.enabled = true,
  });

  factory AgyMcpServerEntry.fromJson(String name, Map<String, Object?> json) {
    final url =
        json['serverUrl'] as String? ??
        json['url'] as String? ??
        json['httpUrl'] as String? ??
        '';
    final typeRaw = (json['type'] as String? ?? '').toLowerCase();
    final transport = url.isNotEmpty
        ? (typeRaw == 'sse' ? 'sse' : 'http')
        : 'stdio';
    return AgyMcpServerEntry(
      name: name,
      transport: transport,
      command: json['command'] as String? ?? '',
      args: (json['args'] as List?)?.whereType<String>().toList() ?? const [],
      url: url,
      headers: _stringMap(json['headers']),
      env: _stringMap(json['env']),
      enabled: json['disabled'] != true,
    );
  }

  final String name;
  final String transport;
  final String command;
  final List<String> args;
  final String url;
  final Map<String, String> headers;
  final Map<String, String> env;
  final bool enabled;

  bool get isRemote => transport == 'http' || transport == 'sse';

  Map<String, Object?> toJson() => <String, Object?>{
    if (isRemote) ...{
      'serverUrl': url,
      if (transport == 'sse') 'type': 'sse',
      if (headers.isNotEmpty) 'headers': headers,
    } else ...{
      'command': command,
      if (args.isNotEmpty) 'args': args,
      if (env.isNotEmpty) 'env': env,
    },
    if (!enabled) 'disabled': true,
  };

  AcpMcpServerConfig? toAcpConfig() {
    if (!enabled) return null;
    if (isRemote) {
      if (url.trim().isEmpty) return null;
      return HttpMcpServerConfig(
        name: name,
        url: url.trim(),
        headers: headers,
        transportType: transport,
      );
    }
    if (command.trim().isEmpty) return null;
    return StdioMcpServerConfig(
      name: name,
      command: command.trim(),
      args: args,
      env: env,
    );
  }

  AgyMcpServerEntry copyWith({
    String? name,
    String? transport,
    String? command,
    List<String>? args,
    String? url,
    Map<String, String>? headers,
    Map<String, String>? env,
    bool? enabled,
  }) => AgyMcpServerEntry(
    name: name ?? this.name,
    transport: transport ?? this.transport,
    command: command ?? this.command,
    args: args ?? this.args,
    url: url ?? this.url,
    headers: headers ?? this.headers,
    env: env ?? this.env,
    enabled: enabled ?? this.enabled,
  );

  static Map<String, String> _stringMap(Object? raw) {
    if (raw is! Map) return const {};
    return {
      for (final e in raw.entries)
        if (e.key is String && e.value != null)
          e.key as String: '${e.value}',
    };
  }
}

/// Discovered Agent Skill (`SKILL.md` under `~/.gemini/skills`, `.agents/skills`, or `.gemini/skills`).
class AgySkillItem {
  const AgySkillItem({
    required this.name,
    required this.description,
    required this.filePath,
    required this.scope, // 'global' | 'workspace'
  });

  final String name;
  final String description;
  final String filePath;
  final String scope;
}

/// Discovered Antigravity Custom Agent (`~/.gemini/config/agents/` or `<workspace>/.agents/agents/`).
class AgyCustomAgentItem {
  const AgyCustomAgentItem({
    required this.name,
    required this.description,
    required this.body,
    required this.filePath,
    required this.scope, // 'global' | 'workspace'
    this.mainAgent = true,
    this.subagent = true,
  });

  final String name;
  final String description;
  final String body;
  final String filePath;
  final String scope;
  final bool mainAgent;
  final bool subagent;

  static AgyCustomAgentItem parseMarkdown({
    required String content,
    required String filePath,
    required String scope,
    required String fallbackName,
  }) {
    var name = fallbackName;
    var description = '';
    var mainAgent = true;
    var subagent = true;
    var body = content.trim();

    final normalized = content.replaceAll('\r\n', '\n');
    final fm = RegExp(r'^---\s*\n([\s\S]*?)\n---\s*\n?').firstMatch(normalized);
    if (fm != null) {
      final yaml = fm.group(1)!;
      body = normalized.substring(fm.end).trim();

      final nameMatch = RegExp(r'^name:\s*(.+)$', multiLine: true).firstMatch(yaml);
      final descMatch = RegExp(r'^description:\s*(.+)$', multiLine: true).firstMatch(yaml);
      final mainMatch = RegExp(r'^mainAgent:\s*(.+)$', multiLine: true).firstMatch(yaml);
      final subMatch = RegExp(r'^subagent:\s*(.+)$', multiLine: true).firstMatch(yaml);

      if (nameMatch != null) {
        final raw = nameMatch.group(1)!.trim().replaceAll(RegExp(r'^["\x27]|["\x27]$'), '');
        if (raw.isNotEmpty) name = raw;
      }
      if (descMatch != null) {
        description = descMatch.group(1)!.trim().replaceAll(RegExp(r'^["\x27]|["\x27]$'), '');
      }
      if (mainMatch != null) {
        mainAgent = mainMatch.group(1)!.trim().toLowerCase() != 'false';
      }
      if (subMatch != null) {
        subagent = subMatch.group(1)!.trim().toLowerCase() != 'false';
      }
    }

    if (description.isEmpty) {
      description = body
          .split('\n')
          .map((l) => l.trim())
          .firstWhere(
            (l) => l.isNotEmpty && !l.startsWith('#') && !l.startsWith('---'),
            orElse: () => '自定义 Antigravity Agent',
          );
    }

    return AgyCustomAgentItem(
      name: name,
      description: description,
      body: body,
      filePath: filePath,
      scope: scope,
      mainAgent: mainAgent,
      subagent: subagent,
    );
  }

  static String formatMarkdown({
    required String name,
    required String description,
    required String body,
    bool mainAgent = true,
    bool subagent = true,
  }) {
    final safeDesc = description.trim().replaceAll('\n', ' ');
    return '''---
name: ${name.trim()}
description: ${safeDesc.isEmpty ? '自定义 Antigravity Agent' : safeDesc}
mainAgent: $mainAgent
subagent: $subagent
---

${body.trim()}
''';
  }
}

/// Official Antigravity Hook handler (`type: "command"`, `command`, `timeout`).
class AgyHookHandler {
  const AgyHookHandler({
    required this.command,
    this.type = 'command',
    this.timeout = 30,
  });

  factory AgyHookHandler.fromJson(Map<String, Object?> json) => AgyHookHandler(
    type: (json['type'] as String? ?? 'command').trim(),
    command: (json['command'] as String? ?? '').trim(),
    timeout: (json['timeout'] as num?)?.toInt() ?? 30,
  );

  final String type;
  final String command;
  final int timeout;

  Map<String, Object?> toJson() => <String, Object?>{
    'type': type.isEmpty ? 'command' : type,
    'command': command,
    if (timeout != 30) 'timeout': timeout,
  };
}

/// One event binding inside a named hook (`PreToolUse`, `PostToolUse`, `SessionStart`, etc.).
class AgyHookEventRule {
  const AgyHookEventRule({
    required this.event,
    required this.handlers,
    this.matcher,
  });

  final String event;
  final String? matcher;
  final List<AgyHookHandler> handlers;

  bool get isToolEvent => AgyHookEntry.toolEvents.contains(event);
}

/// Named hook entry declared in `~/.gemini/config/hooks.json` or `<workspace>/.agents/hooks.json`.
class AgyHookEntry {
  const AgyHookEntry({
    required this.name,
    required this.enabled,
    required this.scope, // 'global' | 'workspace'
    required this.filePath,
    required this.rules,
  });

  static const toolEvents = <String>['PreToolUse', 'PostToolUse'];
  static const lifecycleEvents = <String>[
    'SessionStart',
    'PreInvocation',
    'PostInvocation',
    'Stop',
  ];
  static const allEvents = <String>[...toolEvents, ...lifecycleEvents];

  final String name;
  final bool enabled;
  final String scope;
  final String filePath;
  final List<AgyHookEventRule> rules;

  String get eventLabel {
    final names = rules.map((r) => r.event).toSet().toList();
    return names.isEmpty ? '未配置事件' : names.join(' · ');
  }

  String get primaryCommand {
    for (final r in rules) {
      for (final h in r.handlers) {
        if (h.command.isNotEmpty) return h.command;
      }
    }
    return '';
  }

  String? get primaryMatcher {
    for (final r in rules) {
      if (r.matcher != null && r.matcher!.isNotEmpty) return r.matcher;
    }
    return null;
  }

  String get summary {
    final parts = <String>[];
    final matcher = primaryMatcher;
    if (matcher != null) parts.add('matcher: $matcher');
    final cmd = primaryCommand;
    if (cmd.isNotEmpty) parts.add(cmd);
    return parts.isEmpty ? '无执行命令' : parts.join(' · ');
  }

  static List<AgyHookEntry> parseHooksMap(
    Map<String, Object?> root, {
    required String scope,
    required String filePath,
  }) {
    final out = <AgyHookEntry>[];
    for (final entry in root.entries) {
      final spec = entry.value;
      if (spec is! Map) continue;
      final specMap = Map<String, Object?>.from(spec);
      final enabled = specMap['enabled'] != false;
      final rules = <AgyHookEventRule>[];

      for (final ev in allEvents) {
        final rawList = specMap[ev];
        if (rawList is! List) continue;
        if (toolEvents.contains(ev)) {
          for (final item in rawList) {
            if (item is! Map) continue;
            final group = Map<String, Object?>.from(item);
            final matcher = (group['matcher'] as String?)?.trim();
            final rawHooks = group['hooks'];
            final handlers = <AgyHookHandler>[];
            if (rawHooks is List) {
              for (final h in rawHooks) {
                if (h is Map) {
                  handlers.add(
                    AgyHookHandler.fromJson(Map<String, Object?>.from(h)),
                  );
                }
              }
            }
            if (handlers.isNotEmpty) {
              rules.add(
                AgyHookEventRule(
                  event: ev,
                  matcher: matcher,
                  handlers: handlers,
                ),
              );
            }
          }
        } else {
          final handlers = <AgyHookHandler>[];
          for (final h in rawList) {
            if (h is Map) {
              handlers.add(
                AgyHookHandler.fromJson(Map<String, Object?>.from(h)),
              );
            }
          }
          if (handlers.isNotEmpty) {
            rules.add(AgyHookEventRule(event: ev, handlers: handlers));
          }
        }
      }

      out.add(
        AgyHookEntry(
          name: entry.key,
          enabled: enabled,
          scope: scope,
          filePath: filePath,
          rules: rules,
        ),
      );
    }
    out.sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
    return out;
  }

  static Map<String, Object?> buildSpecJson({
    required bool enabled,
    required String event,
    required String command,
    String? matcher,
    int timeout = 30,
  }) {
    final handler = AgyHookHandler(
      command: command.trim(),
      timeout: timeout.clamp(1, 600),
    ).toJson();
    final spec = <String, Object?>{
      if (!enabled) 'enabled': false,
    };
    if (toolEvents.contains(event)) {
      spec[event] = <Object?>[
        <String, Object?>{
          'matcher': (matcher == null || matcher.trim().isEmpty)
              ? '*'
              : matcher.trim(),
          'hooks': <Object?>[handler],
        },
      ];
    } else {
      spec[event] = <Object?>[handler];
    }
    return spec;
  }
}

/// Discovered Antigravity Plugin (`plugins/<id>/plugin.json`, enabled state in `~/.gemini/config/config.json`).
class AgyPluginItem {
  const AgyPluginItem({
    required this.id,
    required this.name,
    required this.dirPath,
    required this.manifestPath,
    required this.scope, // 'global' | 'workspace' | 'external'
    required this.enabled,
    this.description = '',
    this.version = '',
    this.author = '',
    this.homepage = '',
    this.repository = '',
    this.skillCount = 0,
    this.ruleCount = 0,
    this.agentCount = 0,
    this.hasHooks = false,
    this.hasMcp = false,
  });

  final String id;
  final String name;
  final String description;
  final String version;
  final String author;
  final String homepage;
  final String repository;
  final String dirPath;
  final String manifestPath;
  final String scope;
  final bool enabled;
  final int skillCount;
  final int ruleCount;
  final int agentCount;
  final bool hasHooks;
  final bool hasMcp;

  List<String> get componentBadges => <String>[
    if (skillCount > 0) '$skillCount Skills',
    if (ruleCount > 0) '$ruleCount Rules',
    if (agentCount > 0) '$agentCount Agents',
    if (hasHooks) 'Hooks',
    if (hasMcp) 'MCP',
  ];

  /// Precedence per official `plugins.md`:
  /// `config.json` explicit override wins > `plugin.json` `disabled: true` > enabled by default.
  static bool resolveEnabled({
    required String pluginId,
    required bool manifestDisabled,
    required Map<String, bool> configOverrides,
  }) {
    final override = configOverrides[pluginId];
    if (override != null) return override;
    return !manifestDisabled;
  }
}

/// Permission rule lists in `~/.gemini/antigravity-cli/settings.json` (`permissions.{allow,ask,deny}`).
class AgyPermissionRules {
  const AgyPermissionRules({
    this.allow = const [],
    this.ask = const [],
    this.deny = const [],
  });

  factory AgyPermissionRules.fromJson(Object? raw) {
    if (raw is! Map) return const AgyPermissionRules();
    return AgyPermissionRules(
      allow: (raw['allow'] as List?)?.whereType<String>().toList() ?? const [],
      ask: (raw['ask'] as List?)?.whereType<String>().toList() ?? const [],
      deny: (raw['deny'] as List?)?.whereType<String>().toList() ?? const [],
    );
  }

  final List<String> allow;
  final List<String> ask;
  final List<String> deny;

  bool get isEmpty => allow.isEmpty && ask.isEmpty && deny.isEmpty;

  Map<String, Object?> toJson() => <String, Object?>{
    'allow': allow,
    'ask': ask,
    'deny': deny,
  };

  AgyPermissionRules copyWith({
    List<String>? allow,
    List<String>? ask,
    List<String>? deny,
  }) => AgyPermissionRules(
    allow: allow ?? this.allow,
    ask: ask ?? this.ask,
    deny: deny ?? this.deny,
  );
}

class AgyConfigState {
  const AgyConfigState({
    this.loaded = false,
    this.settingsPath = '',
    this.rawSettingsJson = '{}',
    this.permissionRules = const AgyPermissionRules(),
    this.mcpServers = const [],
    this.skills = const [],
    this.customAgents = const [],
    this.hooks = const [],
    this.plugins = const [],
    this.globalMemoryPath = '',
    this.globalMemoryText = '',
    this.workspaceMemoryPath = '',
    this.workspaceMemoryText = '',
    this.globalHooksPath = '',
    this.globalHooksJson = '{}',
    this.workspaceHooksPath = '',
    this.workspaceHooksJson = '{}',
    this.globalPluginsJsonPath = '',
    this.globalPluginsJson = '{}',
    this.workspacePluginsJsonPath = '',
    this.workspacePluginsJson = '{}',
    this.globalConfigJsonPath = '',
    this.error,
  });

  final bool loaded;
  final String settingsPath;
  final String rawSettingsJson;
  final AgyPermissionRules permissionRules;
  final List<AgyMcpServerEntry> mcpServers;
  final List<AgySkillItem> skills;
  final List<AgyCustomAgentItem> customAgents;
  final List<AgyHookEntry> hooks;
  final List<AgyPluginItem> plugins;
  final String globalMemoryPath;
  final String globalMemoryText;
  final String workspaceMemoryPath;
  final String workspaceMemoryText;
  final String globalHooksPath;
  final String globalHooksJson;
  final String workspaceHooksPath;
  final String workspaceHooksJson;
  final String globalPluginsJsonPath;
  final String globalPluginsJson;
  final String workspacePluginsJsonPath;
  final String workspacePluginsJson;
  final String globalConfigJsonPath;
  final String? error;

  AgyConfigState copyWith({
    bool? loaded,
    String? settingsPath,
    String? rawSettingsJson,
    AgyPermissionRules? permissionRules,
    List<AgyMcpServerEntry>? mcpServers,
    List<AgySkillItem>? skills,
    List<AgyCustomAgentItem>? customAgents,
    List<AgyHookEntry>? hooks,
    List<AgyPluginItem>? plugins,
    String? globalMemoryPath,
    String? globalMemoryText,
    String? workspaceMemoryPath,
    String? workspaceMemoryText,
    String? globalHooksPath,
    String? globalHooksJson,
    String? workspaceHooksPath,
    String? workspaceHooksJson,
    String? globalPluginsJsonPath,
    String? globalPluginsJson,
    String? workspacePluginsJsonPath,
    String? workspacePluginsJson,
    String? globalConfigJsonPath,
    String? error,
    bool clearError = false,
  }) => AgyConfigState(
    loaded: loaded ?? this.loaded,
    settingsPath: settingsPath ?? this.settingsPath,
    rawSettingsJson: rawSettingsJson ?? this.rawSettingsJson,
    permissionRules: permissionRules ?? this.permissionRules,
    mcpServers: mcpServers ?? this.mcpServers,
    skills: skills ?? this.skills,
    customAgents: customAgents ?? this.customAgents,
    hooks: hooks ?? this.hooks,
    plugins: plugins ?? this.plugins,
    globalMemoryPath: globalMemoryPath ?? this.globalMemoryPath,
    globalMemoryText: globalMemoryText ?? this.globalMemoryText,
    workspaceMemoryPath: workspaceMemoryPath ?? this.workspaceMemoryPath,
    workspaceMemoryText: workspaceMemoryText ?? this.workspaceMemoryText,
    globalHooksPath: globalHooksPath ?? this.globalHooksPath,
    globalHooksJson: globalHooksJson ?? this.globalHooksJson,
    workspaceHooksPath: workspaceHooksPath ?? this.workspaceHooksPath,
    workspaceHooksJson: workspaceHooksJson ?? this.workspaceHooksJson,
    globalPluginsJsonPath: globalPluginsJsonPath ?? this.globalPluginsJsonPath,
    globalPluginsJson: globalPluginsJson ?? this.globalPluginsJson,
    workspacePluginsJsonPath:
        workspacePluginsJsonPath ?? this.workspacePluginsJsonPath,
    workspacePluginsJson: workspacePluginsJson ?? this.workspacePluginsJson,
    globalConfigJsonPath: globalConfigJsonPath ?? this.globalConfigJsonPath,
    error: clearError ? null : (error ?? this.error),
  );
}

/// Manages Antigravity CLI native customization files on device:
/// - `~/.gemini/antigravity-cli/settings.json` (`permissions`, raw editor)
/// - `~/.gemini/config/mcp_config.json` (MCP servers)
/// - `~/.gemini/GEMINI.md` & `<workspace>/GEMINI.md` (Memory & Rules)
/// - Agent Skills (`~/.gemini/skills`, `~/.gemini/config/skills`, `<workspace>/.agents/skills`)
/// - Custom Agents (`~/.gemini/config/agents`, `<workspace>/.agents/agents`)
/// - Lifecycle Hooks (`~/.gemini/config/hooks.json`, `<workspace>/.agents/hooks.json`)
/// - Plugins (`~/.gemini/config/plugins`, `<workspace>/.agents/plugins`, `plugins.json`, `config.json`)
class AgyConfigController extends Notifier<AgyConfigState> {
  int _reloadGen = 0;

  @override
  AgyConfigState build() {
    final home = ref.watch(
      localRuntimeProvider.select((s) => s.status.homePath),
    );
    final isLocal = ref.watch(hostsProvider.select((h) => h.active.isLocal));
    final cwd = isLocal ? ref.watch(effectiveWorkingDirProvider) : '';
    ref.listen(
      localRuntimeProvider.select(
        (s) => (
          s.status.executionMode,
          s.status.phase,
          s.status.phoneStorageMounted,
          s.status.safMounts.length,
        ),
      ),
      (prev, next) {
        if (prev != next) {
          unawaited(refresh());
        }
      },
    );
    ref.listen(
      runtimeToolchainProvider.select((t) => (t.probed, t.available.length)),
      (prev, next) {
        if (prev != next && next.$1) {
          unawaited(refresh());
        }
      },
    );
    unawaited(_reload(home, cwd, isLocal: isLocal));
    return AgyConfigState(
      settingsPath: _settingsPathFor(home),
      globalMemoryPath: _globalMemoryPathFor(home),
      workspaceMemoryPath: cwd.isNotEmpty ? _workspaceMemoryPathFor(cwd) : '',
      globalHooksPath: _globalHooksPathFor(home),
      workspaceHooksPath: cwd.isNotEmpty ? _workspaceHooksPathFor(cwd) : '',
      globalPluginsJsonPath: _globalPluginsJsonPathFor(home),
      workspacePluginsJsonPath:
          cwd.isNotEmpty ? _workspacePluginsJsonPathFor(cwd) : '',
      globalConfigJsonPath: _globalConfigJsonPathFor(home),
    );
  }

  Future<void>? _inFlightReload;

  static String _resolveHome(String? home) => (home != null && home.isNotEmpty)
      ? home
      : (Platform.environment['HOME'] ?? Directory.current.path);

  static String _trimSlash(String path) =>
      path.endsWith('/') && path.length > 1
          ? path.substring(0, path.length - 1)
          : path;

  static String _settingsPathFor(String? home) =>
      '${_resolveHome(home)}/.gemini/antigravity-cli/settings.json';

  static String _mcpConfigPathFor(String? home) =>
      '${_resolveHome(home)}/.gemini/config/mcp_config.json';

  static String _globalConfigJsonPathFor(String? home) =>
      '${_resolveHome(home)}/.gemini/config/config.json';

  static String _globalMemoryPathFor(String? home) =>
      '${_resolveHome(home)}/.gemini/GEMINI.md';

  static String _workspaceMemoryPathFor(String cwd) =>
      '${_trimSlash(cwd)}/GEMINI.md';

  static String _globalHooksPathFor(String? home) =>
      '${_resolveHome(home)}/.gemini/config/hooks.json';

  static String _workspaceHooksPathFor(String cwd) =>
      '${_trimSlash(cwd)}/.agents/hooks.json';

  static String _globalPluginsJsonPathFor(String? home) =>
      '${_resolveHome(home)}/.gemini/config/plugins.json';

  static String _workspacePluginsJsonPathFor(String cwd) =>
      '${_trimSlash(cwd)}/.agents/plugins.json';

  Future<void> refresh() async {
    if (!ref.mounted) return;
    final home = ref.read(localRuntimeProvider).status.homePath;
    final isLocal = ref.read(hostsProvider).active.isLocal;
    final cwd = isLocal ? ref.read(effectiveWorkingDirProvider) : '';
    final future = _reload(home, cwd, isLocal: isLocal);
    _inFlightReload = future;
    await future;
    while (ref.mounted && _inFlightReload != null && _inFlightReload != future) {
      final latest = _inFlightReload!;
      await latest;
      if (_inFlightReload == latest) break;
    }
  }

  Future<void> _reload(String? home, String cwd, {required bool isLocal}) async {
    final gen = ++_reloadGen;
    final root = _resolveHome(home);
    final cleanCwd = isLocal && cwd.trim().isNotEmpty ? _trimSlash(cwd) : '';
    final settingsPath = _settingsPathFor(home);
    final mcpConfigPath = _mcpConfigPathFor(home);
    final globalConfigPath = _globalConfigJsonPathFor(home);
    final globalMemPath = _globalMemoryPathFor(home);
    final wsMemPath =
        cleanCwd.isNotEmpty ? _workspaceMemoryPathFor(cleanCwd) : '';
    final globalHooksPath = _globalHooksPathFor(home);
    final wsHooksPath =
        cleanCwd.isNotEmpty ? _workspaceHooksPathFor(cleanCwd) : '';
    final globalPluginsJsonPath = _globalPluginsJsonPathFor(home);
    final wsPluginsJsonPath =
        cleanCwd.isNotEmpty ? _workspacePluginsJsonPathFor(cleanCwd) : '';

    final map = await _readJsonMapAt(settingsPath);
    if (!ref.mounted || _reloadGen != gen) return;
    final permRules = AgyPermissionRules.fromJson(map['permissions']);
    final mcpsByName = <String, AgyMcpServerEntry>{};

    void ingestServers(Object? raw) {
      if (raw is! Map) return;
      for (final entry in raw.entries) {
        if (entry.key is String && entry.value is Map) {
          final name = entry.key as String;
          if (name == 'phone') continue;
          mcpsByName[name] = AgyMcpServerEntry.fromJson(
            name,
            Map<String, Object?>.from(entry.value as Map),
          );
        }
      }
    }

    // Legacy settings.json entries first, overridden by official ~/.gemini/config/mcp_config.json.
    ingestServers(map['mcpServers']);
    final mcpConfigMap = await _readJsonMapAt(mcpConfigPath);
    ingestServers(mcpConfigMap['mcpServers']);

    final globalMem = await _safeReadText(globalMemPath);
    final wsMem = wsMemPath.isNotEmpty ? await _safeReadText(wsMemPath) : '';
    final skills = await _scanSkills(root, cleanCwd);
    final customAgents = await _scanCustomAgents(root, cleanCwd);

    final globalHooksMap = await _readJsonMapAt(globalHooksPath);
    final wsHooksMap = wsHooksPath.isNotEmpty
        ? await _readJsonMapAt(wsHooksPath)
        : const <String, Object?>{};
    final hooks = <AgyHookEntry>[
      if (wsHooksPath.isNotEmpty)
        ...AgyHookEntry.parseHooksMap(
          wsHooksMap,
          scope: 'workspace',
          filePath: wsHooksPath,
        ),
      ...AgyHookEntry.parseHooksMap(
        globalHooksMap,
        scope: 'global',
        filePath: globalHooksPath,
      ),
    ];

    final globalConfigMap = await _readJsonMapAt(globalConfigPath);
    final pluginOverrides = _readPluginOverrides(globalConfigMap);
    final globalPluginsJsonMap = await _readJsonMapAt(globalPluginsJsonPath);
    final wsPluginsJsonMap = wsPluginsJsonPath.isNotEmpty
        ? await _readJsonMapAt(wsPluginsJsonPath)
        : const <String, Object?>{};
    final plugins = await _scanPlugins(
      homeRoot: root,
      cwd: cleanCwd,
      configOverrides: pluginOverrides,
      globalPluginsManifest: globalPluginsJsonMap,
      workspacePluginsManifest: wsPluginsJsonMap,
    );

    // Bridge ALL ready enabled plugin MCP servers into `mcpServers`:
    // - OAuth-authenticated remote MCPs (via mcp_oauth_tokens.json)
    // - Variable-configured remote MCPs (via config.json plugins.<id>.variables)
    // - Keyless / public / static-header remote MCPs (e.g. context7, gemini-api)
    // - Local stdio MCPs whose command binary is confirmed available in runtime
    final oauthTokens = await readMcpOAuthTokens(root);
    if (!ref.mounted || _reloadGen != gen) return;
    final runtimeMode = ref.read(localRuntimeProvider).status.executionMode;
    final toolchain = ref.read(runtimeToolchainProvider);
    final bridged = await bridgeEnabledPluginMcpServers(
      plugins: plugins,
      globalConfigMap: globalConfigMap,
      oauthTokens: oauthTokens,
      existingByName: mcpsByName,
      homeRoot: root,
      isLinuxContainer: runtimeMode == 'appine' || runtimeMode == 'proot',
      availableCommands: toolchain.probed ? toolchain.available : null,
    );
    mcpsByName.addAll(bridged);
    final mcps = mcpsByName.values.toList();

    const encoder = JsonEncoder.withIndent('  ');
    if (!ref.mounted || _reloadGen != gen) return;
    state = AgyConfigState(
      loaded: true,
      settingsPath: settingsPath,
      rawSettingsJson: encoder.convert(map),
      permissionRules: permRules,
      mcpServers: mcps,
      skills: skills,
      customAgents: customAgents,
      hooks: hooks,
      plugins: plugins,
      globalMemoryPath: globalMemPath,
      globalMemoryText: globalMem,
      workspaceMemoryPath: wsMemPath,
      workspaceMemoryText: wsMem,
      globalHooksPath: globalHooksPath,
      globalHooksJson: encoder.convert(globalHooksMap),
      workspaceHooksPath: wsHooksPath,
      workspaceHooksJson: encoder.convert(wsHooksMap),
      globalPluginsJsonPath: globalPluginsJsonPath,
      globalPluginsJson: encoder.convert(globalPluginsJsonMap),
      workspacePluginsJsonPath: wsPluginsJsonPath,
      workspacePluginsJson: encoder.convert(wsPluginsJsonMap),
      globalConfigJsonPath: globalConfigPath,
    );
  }

  Future<Map<String, Object?>> _readJsonMapAt(String path) async {
    try {
      final f = File(path);
      if (await f.exists()) {
        final decoded = jsonDecode(await f.readAsString());
        if (decoded is Map) return Map<String, Object?>.from(decoded);
      }
    } catch (_) {}
    return <String, Object?>{};
  }

  Future<void> _writeJsonMapAt(String path, Map<String, Object?> map) async {
    final f = File(path);
    await f.parent.create(recursive: true);
    final pretty = const JsonEncoder.withIndent('  ').convert(map);
    await f.writeAsString('$pretty\n');
  }

  Future<String> _safeReadText(String path) async {
    try {
      final f = File(path);
      if (await f.exists()) return await f.readAsString();
    } catch (_) {}
    return '';
  }

  Map<String, bool> _readPluginOverrides(Map<String, Object?> configMap) {
    final out = <String, bool>{};
    final raw = configMap['plugins'];
    if (raw is! Map) return out;
    for (final entry in raw.entries) {
      if (entry.key is! String || entry.value is! Map) continue;
      final enabled = (entry.value as Map)['enabled'];
      if (enabled is bool) {
        out[entry.key as String] = enabled;
      }
    }
    return out;
  }

  Future<List<AgySkillItem>> _scanSkills(String root, String cwd) async {
    final searchDirs = <(String, String)>[
      if (cwd.isNotEmpty) ('$cwd/.agents/skills', 'workspace'),
      if (cwd.isNotEmpty) ('$cwd/.gemini/skills', 'workspace'),
      if (root.isNotEmpty) ('$root/.gemini/config/skills', 'global'),
      if (root.isNotEmpty) ('$root/.gemini/skills', 'global'),
      if (root.isNotEmpty) ('$root/.agents/skills', 'global'),
    ];
    final seen = <String>{};
    final out = <AgySkillItem>[];

    for (final (dirPath, scope) in searchDirs) {
      final dir = Directory(dirPath);
      if (!await dir.exists()) continue;
      try {
        await for (final entity in dir.list(followLinks: false)) {
          if (entity is! Directory) continue;
          final skillFile = File('${entity.path}/SKILL.md');
          if (!await skillFile.exists()) continue;
          final parsed = await _parseSkillFile(skillFile, entity.path, scope);
          if (parsed != null && seen.add(parsed.name)) {
            out.add(parsed);
          }
        }
      } catch (_) {}
    }
    out.sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
    return out;
  }

  Future<AgySkillItem?> _parseSkillFile(
    File file,
    String dirPath,
    String scope,
  ) async {
    try {
      final content = await file.readAsString();
      var name = dirPath.split('/').where((s) => s.isNotEmpty).lastOrNull ?? 'skill';
      var description = '';
      final fm = RegExp(r'^---\s*\n([\s\S]*?)\n---').firstMatch(content);
      if (fm != null) {
        final yaml = fm.group(1)!;
        final nameMatch = RegExp(r'^name:\s*(.+)$', multiLine: true).firstMatch(yaml);
        final descMatch = RegExp(r'^description:\s*(.+)$', multiLine: true).firstMatch(yaml);
        if (nameMatch != null) {
          name = nameMatch.group(1)!.trim().replaceAll(RegExp(r'^["\x27]|["\x27]$'), '');
        }
        if (descMatch != null) {
          description = descMatch.group(1)!.trim().replaceAll(RegExp(r'^["\x27]|["\x27]$'), '');
        }
      }
      if (description.isEmpty) {
        final firstLine = content
            .split('\n')
            .map((l) => l.trim())
            .firstWhere(
              (l) => l.isNotEmpty && !l.startsWith('---') && !l.startsWith('#'),
              orElse: () => 'Agent Skill',
            );
        description = firstLine;
      }
      return AgySkillItem(
        name: name,
        description: description,
        filePath: file.path,
        scope: scope,
      );
    } catch (_) {
      return null;
    }
  }

  Future<List<AgyCustomAgentItem>> _scanCustomAgents(
    String root,
    String cwd,
  ) async {
    final searchDirs = <(String, String)>[
      if (cwd.isNotEmpty) ('$cwd/.agents/agents', 'workspace'),
      if (cwd.isNotEmpty) ('$cwd/.gemini/agents', 'workspace'),
      if (root.isNotEmpty) ('$root/.gemini/config/agents', 'global'),
      if (root.isNotEmpty) ('$root/.gemini/agents', 'global'),
    ];
    final seenPaths = <String>{};
    final out = <AgyCustomAgentItem>[];

    for (final (dirPath, scope) in searchDirs) {
      final dir = Directory(dirPath);
      if (!await dir.exists()) continue;
      try {
        await for (final entity in dir.list(followLinks: false)) {
          File? target;
          String fallbackName = 'agent';
          if (entity is File && entity.path.toLowerCase().endsWith('.md')) {
            target = entity;
            final base = entity.path.split(Platform.pathSeparator).last;
            fallbackName = base.substring(0, base.length - 3);
          } else if (entity is Directory) {
            final lower = File('${entity.path}/agent.md');
            final upper = File('${entity.path}/AGENT.md');
            if (await lower.exists()) {
              target = lower;
            } else if (await upper.exists()) {
              target = upper;
            }
            fallbackName = entity.path
                    .split(Platform.pathSeparator)
                    .where((s) => s.isNotEmpty)
                    .lastOrNull ??
                'agent';
          }
          if (target == null || !seenPaths.add(target.path)) continue;
          try {
            final content = await target.readAsString();
            out.add(
              AgyCustomAgentItem.parseMarkdown(
                content: content,
                filePath: target.path,
                scope: scope,
                fallbackName: fallbackName,
              ),
            );
          } catch (_) {}
        }
      } catch (_) {}
    }
    out.sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
    return out;
  }

  Future<List<AgyPluginItem>> _scanPlugins({
    required String homeRoot,
    required String cwd,
    required Map<String, bool> configOverrides,
    required Map<String, Object?> globalPluginsManifest,
    required Map<String, Object?> workspacePluginsManifest,
  }) async {
    final roots = <(String, String)>[
      if (cwd.isNotEmpty) ('$cwd/.agents/plugins', 'workspace'),
      if (homeRoot.isNotEmpty) ('$homeRoot/.gemini/config/plugins', 'global'),
    ];

    void addDeclaredEntries(Map<String, Object?> manifest, String baseDir) {
      final entries = manifest['entries'];
      if (entries is! List) return;
      for (final item in entries) {
        if (item is! Map) continue;
        final rawPath = (item['path'] as String? ?? '').trim();
        if (rawPath.isEmpty) continue;
        final resolved = _resolveConfiguredPath(
          rawPath,
          homeRoot: homeRoot,
          baseDir: baseDir,
        );
        if (resolved.isNotEmpty) {
          roots.add((resolved, 'external'));
        }
      }
    }

    addDeclaredEntries(workspacePluginsManifest, cwd);
    addDeclaredEntries(globalPluginsManifest, homeRoot);

    final seenDirs = <String>{};
    final out = <AgyPluginItem>[];

    for (final (pluginsDirPath, scope) in roots) {
      final dir = Directory(pluginsDirPath);
      if (!await dir.exists()) continue;
      try {
        await for (final entity in dir.list(followLinks: false)) {
          if (entity is! Directory) continue;
          if (!seenDirs.add(entity.path)) continue;
          final parsed = await _parsePluginDirectory(
            entity,
            scope: scope,
            configOverrides: configOverrides,
          );
          if (parsed != null) out.add(parsed);
        }
      } catch (_) {}
    }
    out.sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
    return out;
  }

  String _resolveConfiguredPath(
    String raw, {
    required String homeRoot,
    required String baseDir,
  }) {
    if (raw.startsWith('/')) return raw;
    if (raw.startsWith('~/')) return '$homeRoot/${raw.substring(2)}';
    if (baseDir.isEmpty) return raw;
    return '${_trimSlash(baseDir)}/$raw';
  }

  Future<AgyPluginItem?> _parsePluginDirectory(
    Directory dir, {
    required String scope,
    required Map<String, bool> configOverrides,
  }) async {
    final manifestCandidates = <File>[
      File('${dir.path}/.antigravity-plugin/plugin.json'),
      File('${dir.path}/plugin.json'),
      File('${dir.path}/.gemini-plugin/plugin.json'),
    ];
    File? manifestFile;
    for (final candidate in manifestCandidates) {
      if (await candidate.exists()) {
        manifestFile = candidate;
        break;
      }
    }
    if (manifestFile == null) return null;

    final dirId = dir.path
            .split(Platform.pathSeparator)
            .where((s) => s.isNotEmpty)
            .lastOrNull ??
        'plugin';
    final json = await _readJsonMapAt(manifestFile.path);
    final rawDisplay = (json['displayName'] as String? ?? '').trim();
    final rawName = (json['name'] as String? ?? '').trim();
    final displayName = rawDisplay.isNotEmpty ? rawDisplay : rawName;
    final description = (json['description'] as String? ?? '').trim();
    final version = (json['version'] as String? ?? '').trim();
    final authorRaw = json['author'];
    final author = authorRaw is String
        ? authorRaw.trim()
        : (authorRaw is Map ? (authorRaw['name'] as String? ?? '').trim() : '');
    final homepage = (json['homepage'] as String? ?? '').trim();
    final repoRaw = json['repository'];
    final repository = repoRaw is String
        ? repoRaw.trim()
        : (repoRaw is Map ? (repoRaw['url'] as String? ?? '').trim() : '');
    final manifestDisabled = json['disabled'] == true;

    final skillCount = await _countSubdirFiles(
      Directory('${dir.path}/skills'),
      childFileName: 'SKILL.md',
    );
    final ruleCount = await _countMarkdownEntries(Directory('${dir.path}/rules'));
    final agentCount = await _countAgentEntries(Directory('${dir.path}/agents'));
    final hasHooks = await File('${dir.path}/hooks.json').exists();
    final hasMcp = await File('${dir.path}/mcp_config.json').exists();

    return AgyPluginItem(
      id: dirId,
      name: displayName.isNotEmpty ? displayName : dirId,
      description: description,
      version: version,
      author: author,
      homepage: homepage,
      repository: repository,
      dirPath: dir.path,
      manifestPath: manifestFile.path,
      scope: scope,
      enabled: AgyPluginItem.resolveEnabled(
        pluginId: dirId,
        manifestDisabled: manifestDisabled,
        configOverrides: configOverrides,
      ),
      skillCount: skillCount,
      ruleCount: ruleCount,
      agentCount: agentCount,
      hasHooks: hasHooks,
      hasMcp: hasMcp,
    );
  }

  Future<int> _countSubdirFiles(
    Directory dir, {
    required String childFileName,
  }) async {
    if (!await dir.exists()) return 0;
    var count = 0;
    try {
      await for (final entity in dir.list(followLinks: false)) {
        if (entity is Directory &&
            await File('${entity.path}/$childFileName').exists()) {
          count++;
        }
      }
    } catch (_) {}
    return count;
  }

  Future<int> _countMarkdownEntries(Directory dir) async {
    if (!await dir.exists()) return 0;
    var count = 0;
    try {
      await for (final entity in dir.list(followLinks: false)) {
        if (entity is File && entity.path.toLowerCase().endsWith('.md')) {
          count++;
        }
      }
    } catch (_) {}
    return count;
  }

  Future<int> _countAgentEntries(Directory dir) async {
    if (!await dir.exists()) return 0;
    var count = 0;
    try {
      await for (final entity in dir.list(followLinks: false)) {
        if (entity is File && entity.path.toLowerCase().endsWith('.md')) {
          count++;
        } else if (entity is Directory &&
            (await File('${entity.path}/agent.md').exists() ||
                await File('${entity.path}/AGENT.md').exists())) {
          count++;
        }
      }
    } catch (_) {}
    return count;
  }

  Future<Map<String, Object?>> _readSettingsMap() =>
      _readJsonMapAt(state.settingsPath);

  Future<void> _writeSettingsMap(Map<String, Object?> map) async {
    await _writeJsonMapAt(state.settingsPath, map);
    await refresh();
  }

  Future<void> addPermissionRule(String listName, String rule) async {
    final clean = rule.trim();
    if (clean.isEmpty) return;
    final map = await _readSettingsMap();
    final current = AgyPermissionRules.fromJson(map['permissions']);
    final next = switch (listName) {
      'allow' => current.copyWith(
        allow: {...current.allow, clean}.toList(),
      ),
      'ask' => current.copyWith(
        ask: {...current.ask, clean}.toList(),
      ),
      'deny' => current.copyWith(
        deny: {...current.deny, clean}.toList(),
      ),
      _ => current,
    };
    map['permissions'] = next.toJson();
    await _writeSettingsMap(map);
  }

  Future<void> removePermissionRule(String listName, String rule) async {
    final map = await _readSettingsMap();
    final current = AgyPermissionRules.fromJson(map['permissions']);
    final next = switch (listName) {
      'allow' => current.copyWith(
        allow: current.allow.where((r) => r != rule).toList(),
      ),
      'ask' => current.copyWith(
        ask: current.ask.where((r) => r != rule).toList(),
      ),
      'deny' => current.copyWith(
        deny: current.deny.where((r) => r != rule).toList(),
      ),
      _ => current,
    };
    map['permissions'] = next.toJson();
    await _writeSettingsMap(map);
  }

  Future<Map<String, Object?>> _readMcpConfigMap() async {
    final home = ref.read(localRuntimeProvider).status.homePath;
    return _readJsonMapAt(_mcpConfigPathFor(home));
  }

  Future<void> _writeMcpConfigMap(Map<String, Object?> map) async {
    final home = ref.read(localRuntimeProvider).status.homePath;
    await _writeJsonMapAt(_mcpConfigPathFor(home), map);
  }

  Future<void> upsertMcpServer(AgyMcpServerEntry entry) async {
    final name = entry.name.trim();
    if (name.isEmpty) return;
    final mcpMap = await _readMcpConfigMap();
    final servers = mcpMap['mcpServers'] is Map
        ? Map<String, Object?>.from(mcpMap['mcpServers'] as Map)
        : <String, Object?>{};
    servers[name] = entry.toJson();
    mcpMap['mcpServers'] = servers;
    await _writeMcpConfigMap(mcpMap);
    await refresh();
  }

  Future<void> deleteMcpServer(String name) async {
    final mcpMap = await _readMcpConfigMap();
    if (mcpMap['mcpServers'] is Map) {
      final servers = Map<String, Object?>.from(mcpMap['mcpServers'] as Map)
        ..remove(name);
      mcpMap['mcpServers'] = servers;
      await _writeMcpConfigMap(mcpMap);
    }
    final legacyMap = await _readSettingsMap();
    if (legacyMap['mcpServers'] is Map &&
        (legacyMap['mcpServers'] as Map).containsKey(name)) {
      final servers = Map<String, Object?>.from(legacyMap['mcpServers'] as Map)
        ..remove(name);
      legacyMap['mcpServers'] = servers;
      await _writeSettingsMap(legacyMap);
      return;
    }
    await refresh();
  }

  Future<String?> saveRawSettingsJson(String raw) async {
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return '根对象必须是 JSON Object ({...})';
      await _writeSettingsMap(Map<String, Object?>.from(decoded));
      return null;
    } catch (e) {
      return 'JSON 格式错误：$e';
    }
  }

  Future<void> saveMemoryFile({
    required bool global,
    required String content,
  }) async {
    final path = global ? state.globalMemoryPath : state.workspaceMemoryPath;
    if (path.isEmpty) return;
    final f = File(path);
    await f.parent.create(recursive: true);
    await f.writeAsString(content);
    await refresh();
  }

  Future<void> createSkill({
    required String name,
    required String description,
    required String body,
    bool global = true,
  }) async {
    final safe = _sanitizeSlug(name);
    if (safe.isEmpty) return;
    final home = _resolveHome(ref.read(localRuntimeProvider).status.homePath);
    final cwd = _trimSlash(ref.read(effectiveWorkingDirProvider));
    final base = global ? '$home/.gemini/skills' : '$cwd/.agents/skills';
    final file = File('$base/$safe/SKILL.md');
    await file.parent.create(recursive: true);
    final doc = '''---
name: $safe
description: ${description.trim()}
---

${body.trim()}
''';
    await file.writeAsString(doc);
    await refresh();
  }

  // ── Custom Agents CRUD ──────────────────────────────────────────────────────

  Future<void> saveCustomAgent({
    required String name,
    required String description,
    required String body,
    bool mainAgent = true,
    bool subagent = true,
    bool global = true,
    String? existingFilePath,
  }) async {
    final safe = _sanitizeSlug(name);
    if (safe.isEmpty) return;
    final File target;
    if (existingFilePath != null && existingFilePath.isNotEmpty) {
      target = File(existingFilePath);
    } else {
      final home = _resolveHome(ref.read(localRuntimeProvider).status.homePath);
      final cwd = _trimSlash(ref.read(effectiveWorkingDirProvider));
      final base =
          global ? '$home/.gemini/config/agents' : '$cwd/.agents/agents';
      target = File('$base/$safe/agent.md');
    }
    await target.parent.create(recursive: true);
    await target.writeAsString(
      AgyCustomAgentItem.formatMarkdown(
        name: safe,
        description: description,
        body: body,
        mainAgent: mainAgent,
        subagent: subagent,
      ),
    );
    await refresh();
  }

  Future<void> deleteCustomAgent(AgyCustomAgentItem item) async {
    final file = File(item.filePath);
    try {
      if (await file.exists()) {
        await file.delete();
        final parent = file.parent;
        final base = file.path.split(Platform.pathSeparator).last.toLowerCase();
        if (base == 'agent.md' && await parent.exists()) {
          final remaining = await parent.list().toList();
          if (remaining.isEmpty) await parent.delete();
        }
      }
    } catch (_) {}
    await refresh();
  }

  // ── Lifecycle Hooks CRUD (`hooks.json`) ─────────────────────────────────────

  Future<void> upsertHookEntry({
    required String name,
    required String event,
    required String command,
    String? matcher,
    int timeout = 30,
    bool enabled = true,
    bool global = true,
  }) async {
    final cleanName = _sanitizeSlug(name);
    if (cleanName.isEmpty || command.trim().isEmpty) return;
    final path = global ? state.globalHooksPath : state.workspaceHooksPath;
    if (path.isEmpty) return;
    final map = await _readJsonMapAt(path);
    map[cleanName] = AgyHookEntry.buildSpecJson(
      enabled: enabled,
      event: event,
      command: command,
      matcher: matcher,
      timeout: timeout,
    );
    await _writeJsonMapAt(path, map);
    await refresh();
  }

  Future<void> setHookEnabled(AgyHookEntry entry, bool enabled) async {
    final map = await _readJsonMapAt(entry.filePath);
    final raw = map[entry.name];
    if (raw is! Map) return;
    final spec = Map<String, Object?>.from(raw);
    if (enabled) {
      spec.remove('enabled');
    } else {
      spec['enabled'] = false;
    }
    map[entry.name] = spec;
    await _writeJsonMapAt(entry.filePath, map);
    await refresh();
  }

  Future<void> deleteHookEntry(AgyHookEntry entry) async {
    final map = await _readJsonMapAt(entry.filePath);
    if (map.remove(entry.name) != null) {
      await _writeJsonMapAt(entry.filePath, map);
    }
    await refresh();
  }

  Future<String?> saveRawHooksJson({
    required bool global,
    required String raw,
  }) async {
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return '根对象必须是 JSON Object ({...})';
      final path = global ? state.globalHooksPath : state.workspaceHooksPath;
      await _writeJsonMapAt(path, Map<String, Object?>.from(decoded));
      await refresh();
      return null;
    } catch (e) {
      return 'JSON 格式错误：$e';
    }
  }

  // ── Plugins CRUD (`plugins/<id>/plugin.json`, `config.json`, `plugins.json`) ──

  Future<void> setPluginEnabled(AgyPluginItem plugin, bool enabled) async {
    final configPath = state.globalConfigJsonPath;
    if (configPath.isEmpty) return;
    final map = await _readJsonMapAt(configPath);
    final pluginsMap = map['plugins'] is Map
        ? Map<String, Object?>.from(map['plugins'] as Map)
        : <String, Object?>{};
    final current = pluginsMap[plugin.id] is Map
        ? Map<String, Object?>.from(pluginsMap[plugin.id] as Map)
        : <String, Object?>{};
    current['enabled'] = enabled;
    pluginsMap[plugin.id] = current;
    map['plugins'] = pluginsMap;
    await _writeJsonMapAt(configPath, map);
    await refresh();
  }

  Future<void> createPluginScaffold({
    required String name,
    String description = '',
    String author = '',
    bool global = true,
    bool includeRules = true,
    bool includeSkill = false,
    bool includeHooks = false,
    bool includeMcp = false,
    bool includeAgent = false,
  }) async {
    final slug = _sanitizeSlug(name);
    if (slug.isEmpty) return;
    final home = _resolveHome(ref.read(localRuntimeProvider).status.homePath);
    final cwd = _trimSlash(ref.read(effectiveWorkingDirProvider));
    final base =
        global ? '$home/.gemini/config/plugins' : '$cwd/.agents/plugins';
    final pluginDir = Directory('$base/$slug');
    await pluginDir.create(recursive: true);

    final manifest = <String, Object?>{
      'name': name.trim().isEmpty ? slug : name.trim(),
      if (description.trim().isNotEmpty) 'description': description.trim(),
      'version': '0.1.0',
      if (author.trim().isNotEmpty) 'author': author.trim(),
    };
    await _writeJsonMapAt('${pluginDir.path}/plugin.json', manifest);

    if (includeRules) {
      final rulesFile = File('${pluginDir.path}/rules/AGENTS.md');
      await rulesFile.parent.create(recursive: true);
      await rulesFile.writeAsString(
        '# $slug 规则\n\n- 在此编写该插件激活时自动注入的约定与指南。\n',
      );
    }
    if (includeSkill) {
      final skillFile = File('${pluginDir.path}/skills/$slug-guide/SKILL.md');
      await skillFile.parent.create(recursive: true);
      await skillFile.writeAsString(
        '---\nname: $slug-guide\ndescription: $slug 插件自带工作流技能\n---\n\n# $slug Guide\n\n在此编写触发后的详细步骤。\n',
      );
    }
    if (includeHooks) {
      await _writeJsonMapAt('${pluginDir.path}/hooks.json', {
        '$slug-check': AgyHookEntry.buildSpecJson(
          enabled: true,
          event: 'PostToolUse',
          matcher: 'run_command',
          command: 'echo "{}"',
        ),
      });
    }
    if (includeMcp) {
      await _writeJsonMapAt('${pluginDir.path}/mcp_config.json', {
        'mcpServers': <String, Object?>{},
      });
    }
    if (includeAgent) {
      final agentFile = File('${pluginDir.path}/agents/$slug-helper/agent.md');
      await agentFile.parent.create(recursive: true);
      await agentFile.writeAsString(
        AgyCustomAgentItem.formatMarkdown(
          name: '$slug-helper',
          description: '$slug 插件专用子智能体',
          body: '# $slug Helper\n\n专注处理与 $slug 相关的子任务。',
        ),
      );
    }

    await refresh();
  }

  Future<void> deletePlugin(AgyPluginItem plugin) async {
    try {
      final dir = Directory(plugin.dirPath);
      if (await dir.exists()) {
        await dir.delete(recursive: true);
      }
    } catch (_) {}
    if (state.globalConfigJsonPath.isNotEmpty) {
      final map = await _readJsonMapAt(state.globalConfigJsonPath);
      if (map['plugins'] is Map) {
        final pluginsMap = Map<String, Object?>.from(map['plugins'] as Map);
        if (pluginsMap.remove(plugin.id) != null) {
          map['plugins'] = pluginsMap;
          await _writeJsonMapAt(state.globalConfigJsonPath, map);
        }
      }
    }
    await refresh();
  }

  Future<String?> saveRawPluginsJson({
    required bool global,
    required String raw,
  }) async {
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return '根对象必须是 JSON Object ({...})';
      final path =
          global ? state.globalPluginsJsonPath : state.workspacePluginsJsonPath;
      await _writeJsonMapAt(path, Map<String, Object?>.from(decoded));
      await refresh();
      return null;
    } catch (e) {
      return 'JSON 格式错误：$e';
    }
  }

  static String _sanitizeSlug(String raw) => raw
      .trim()
      .toLowerCase()
      .replaceAll(RegExp(r'[^a-z0-9_\-]'), '-')
      .replaceAll(RegExp(r'-{2,}'), '-')
      .replaceAll(RegExp(r'^-+|-+$'), '');
}

final Set<String> _kCatalogOAuthGatedPluginIds = {
  for (final p in kCuratedMarketplacePlugins)
    if (p.mobileCompat == PluginMobileCompat.oauth ||
        p.mobileCompat == PluginMobileCompat.apiKey)
      p.id.toLowerCase(),
};

/// Bridges all ready MCP servers declared by enabled installed plugins
/// (`mcp_config.json`, `.mcp.json`, `mcp.json`) into ACP-mountable
/// [AgyMcpServerEntry] records without overriding user-configured entries:
/// 1. OAuth-authenticated remote HTTPS/SSE servers (attaching `Authorization`).
/// 2. Variable-configured remote HTTPS/SSE servers whose `${VAR}` placeholders
///    are fully resolved from `config.json -> plugins.<id>.variables`.
/// 3. Keyless / static-header public remote MCP servers (e.g. `context7`,
///    `gemini-api`, `descrybe-legal-engine`).
/// 4. Local `stdio` MCP servers whose executable binary is confirmed available
///    in [availableCommands] (expanding `${PLUGIN_ROOT}` / `${PLUGIN_DATA}` and
///    resolving plugin-relative script arguments).
Future<Map<String, AgyMcpServerEntry>> bridgeEnabledPluginMcpServers({
  required List<AgyPluginItem> plugins,
  required Map<String, Object?> globalConfigMap,
  required Map<String, McpOAuthTokenRecord> oauthTokens,
  required Map<String, AgyMcpServerEntry> existingByName,
  required String homeRoot,
  bool isLinuxContainer = false,
  Set<String>? availableCommands,
  Set<String>? oauthGatedPluginIds,
}) async {
  final out = <String, AgyMcpServerEntry>{};
  final cleanHome = homeRoot.trim().replaceAll(RegExp(r'/+$'), '');
  final gatedIds = oauthGatedPluginIds ?? _kCatalogOAuthGatedPluginIds;

  final existingUrls = <String>{
    for (final entry in existingByName.values)
      if (entry.url.trim().isNotEmpty)
        entry.url.trim().replaceAll(RegExp(r'/+$'), '').toLowerCase(),
  };

  McpOAuthTokenRecord? tokenForUrl(String url) {
    final direct = oauthTokens[url];
    if (direct != null) return direct;
    final norm = url.trim().replaceAll(RegExp(r'/+$'), '').toLowerCase();
    for (final kv in oauthTokens.entries) {
      if (kv.key.trim().replaceAll(RegExp(r'/+$'), '').toLowerCase() == norm) {
        return kv.value;
      }
    }
    return null;
  }

  Map<String, String> savedVarsFor(String pluginId) {
    final rawPlugins = globalConfigMap['plugins'];
    if (rawPlugins is! Map) return const {};
    final entry = rawPlugins[pluginId];
    if (entry is! Map || entry['variables'] is! Map) return const {};
    final vars = <String, String>{};
    for (final kv in (entry['variables'] as Map).entries) {
      if (kv.key is String && kv.value != null) {
        final v = kv.value.toString().trim();
        if (v.isNotEmpty) vars[kv.key as String] = v;
      }
    }
    return vars;
  }

  bool hasUnresolvedVar(String s) => RegExp(r'\$\{[A-Za-z0-9_]+\}').hasMatch(s);

  for (final plugin in plugins) {
    if (!plugin.enabled || plugin.dirPath.trim().isEmpty) continue;
    final hostPluginDir = plugin.dirPath.trim().replaceAll(RegExp(r'/+$'), '');
    final dirName =
        hostPluginDir.split('/').where((s) => s.isNotEmpty).lastOrNull ??
        plugin.id;
    final containerPluginRoot =
        isLinuxContainer &&
            cleanHome.isNotEmpty &&
            hostPluginDir.startsWith('$cleanHome/')
        ? '/root/${hostPluginDir.substring(cleanHome.length + 1)}'
        : hostPluginDir;
    final containerPluginData = isLinuxContainer
        ? '/root/.gemini/antigravity-cli/plugin_data/$dirName'
        : '$cleanHome/.gemini/antigravity-cli/plugin_data/$dirName';

    final savedVars = savedVarsFor(plugin.id);
    final expansionVars = <String, String>{
      ...savedVars,
      'PLUGIN_ROOT': containerPluginRoot,
      'PLUGIN_DATA': containerPluginData,
      'HOME': isLinuxContainer ? '/root' : cleanHome,
    };

    final seenKeys = <String>{};
    for (final rel in const ['mcp_config.json', '.mcp.json', 'mcp.json']) {
      final file = File('$hostPluginDir/$rel');
      if (!await file.exists()) continue;
      Map<String, Object?> pluginMcp;
      try {
        final decoded = jsonDecode(await file.readAsString());
        if (decoded is! Map) continue;
        pluginMcp = decoded.map((k, v) => MapEntry(k.toString(), v));
      } catch (_) {
        continue;
      }
      final rawServers = pluginMcp['mcpServers'];
      if (rawServers is! Map) continue;

      for (final kv in rawServers.entries) {
        final serverKey = kv.key.toString().trim();
        if (serverKey.isEmpty ||
            !seenKeys.add(serverKey) ||
            kv.value is! Map) {
          continue;
        }
        final name = pluginMcpOverrideKey(plugin.id, serverKey);
        if (name == 'phone' ||
            existingByName.containsKey(name) ||
            out.containsKey(name)) {
          continue;
        }
        final rawSrv = kv.value as Map;
        if (rawSrv['disabled'] == true) continue;

        final expanded = expandPluginTemplateValue(rawSrv, expansionVars);
        if (expanded is! Map) continue;
        final srv = expanded.map((k, v) => MapEntry(k.toString(), v));

        final url =
            (srv['serverUrl'] as String? ??
                    srv['url'] as String? ??
                    srv['httpUrl'] as String? ??
                    '')
                .trim();
        final command = (srv['command'] as String? ?? '').trim();

        if (url.isNotEmpty) {
          if (hasUnresolvedVar(url)) continue;
          final normUrl = url.replaceAll(RegExp(r'/+$'), '').toLowerCase();
          if (existingUrls.contains(normUrl)) continue;

          final headers = <String, String>{};
          var hasUnresolvedHeader = false;
          if (srv['headers'] is Map) {
            for (final h in (srv['headers'] as Map).entries) {
              final hk = h.key.toString().trim();
              final hv = (h.value?.toString() ?? '').trim();
              if (hk.isEmpty || hv.isEmpty) continue;
              if (hasUnresolvedVar(hv)) {
                hasUnresolvedHeader = true;
                break;
              }
              headers[hk] = hv;
            }
          }
          if (hasUnresolvedHeader) continue;

          final tokenRec = tokenForUrl(url);
          final hasOAuthToken = tokenRec != null && tokenRec.hasAccessToken;
          if (hasOAuthToken) {
            headers['Authorization'] = tokenRec.authorizationHeader;
          }

          final hasAuthHeader = headers.keys.any((k) {
            final lower = k.toLowerCase();
            return lower == 'authorization' ||
                lower == 'x-api-key' ||
                lower == 'api-key' ||
                lower == 'apikey' ||
                lower == 'x-auth-token';
          });
          final rawOAuth = rawSrv['oauth'];
          final explicitOAuthRequired =
              rawOAuth == true ||
              (rawOAuth is Map && rawOAuth['enabled'] != false);
          final explicitOAuthDisabled =
              rawOAuth == false ||
              (rawOAuth is Map && rawOAuth['enabled'] == false);
          final authProviderType = (rawSrv['authProviderType'] as String? ?? '')
              .trim()
              .toLowerCase();
          final isKeylessPublic =
              !explicitOAuthRequired &&
              authProviderType != 'google_credentials' &&
              (explicitOAuthDisabled ||
                  authProviderType == 'none' ||
                  !gatedIds.contains(plugin.id.toLowerCase()));

          if (!hasOAuthToken && !hasAuthHeader && !isKeylessPublic) {
            continue;
          }

          final typeRaw = (srv['type'] as String? ?? '').trim().toLowerCase();
          out[name] = AgyMcpServerEntry(
            name: name,
            transport: typeRaw == 'sse' ? 'sse' : 'http',
            url: url,
            headers: headers,
            enabled: true,
          );
          existingUrls.add(normUrl);
        } else if (command.isNotEmpty) {
          if (hasUnresolvedVar(command)) continue;
          final effectiveCmd = command == 'agy-node' ? 'node' : command;
          final baseCmd = effectiveCmd.split('/').last.trim().toLowerCase();
          if (availableCommands != null &&
              baseCmd != 'sh' &&
              baseCmd != 'bash' &&
              !availableCommands.contains(baseCmd)) {
            continue;
          }

          final rawArgs =
              (srv['args'] as List?)?.map((e) => e.toString()).toList() ??
              const <String>[];
          if (rawArgs.any(hasUnresolvedVar)) continue;
          final resolvedArgs = <String>[];
          for (final arg in rawArgs) {
            if (arg.isNotEmpty &&
                !arg.startsWith('-') &&
                !arg.startsWith('/') &&
                !arg.contains('://') &&
                await File('$hostPluginDir/$arg').exists()) {
              resolvedArgs.add('$containerPluginRoot/$arg');
            } else {
              resolvedArgs.add(arg);
            }
          }

          final env = <String, String>{};
          var hasUnresolvedEnv = false;
          if (srv['env'] is Map) {
            for (final e in (srv['env'] as Map).entries) {
              final ek = e.key.toString().trim();
              final ev = (e.value?.toString() ?? '').trim();
              if (ek.isEmpty) continue;
              if (hasUnresolvedVar(ev)) {
                hasUnresolvedEnv = true;
                break;
              }
              env[ek] = ev;
            }
          }
          if (hasUnresolvedEnv) continue;
          for (final cv in savedVars.entries) {
            env.putIfAbsent(cv.key, () => cv.value);
          }

          out[name] = AgyMcpServerEntry(
            name: name,
            transport: 'stdio',
            command: effectiveCmd,
            args: resolvedArgs,
            env: env,
            enabled: true,
          );
        }
      }
    }
  }

  return out;
}

final agyConfigProvider = NotifierProvider<AgyConfigController, AgyConfigState>(
  AgyConfigController.new,
);
