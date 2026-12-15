import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../runtime/runtime_models.dart';
import 'agy_config_state.dart';
import 'plugin_marketplace_state.dart';
import 'runtime_state.dart';

/// Core CLI / script / stdio-MCP tools probed inside the active on-device runtime.
const List<String> kProbedRuntimeTools = [
  'curl',
  'git',
  'jq',
  'python3',
  'node',
  'npx',
  'uv',
  'uvx',
  'dart',
  'gh',
];

/// Basic Debian/Ubuntu toolchain bundle unlocking Python/curl/jq/git plugin scripts.
const List<String> kBasicPluginRuntimeTools = ['curl', 'git', 'jq', 'python3'];

/// Full Debian/Ubuntu toolchain bundle adding Node.js/npm for stdio MCP plugins.
const List<String> kFullPluginRuntimeTools = [
  'curl',
  'git',
  'jq',
  'python3',
  'node',
];

/// Tools that can be installed via `apt-get` inside Appine Debian 13 or PRoot Ubuntu.
const Map<String, List<String>> kAptPackagesByTool = {
  'curl': ['curl', 'ca-certificates'],
  'git': ['git'],
  'jq': ['jq'],
  'python3': ['python3'],
  'node': ['nodejs', 'npm'],
  'npx': ['nodejs', 'npm'],
  'gh': ['gh'],
};

/// Snapshot of which CLI/runtime binaries are currently available in the active backend.
class RuntimeToolchainStatus {
  const RuntimeToolchainStatus({
    this.probed = false,
    this.probing = false,
    this.executionMode = '',
    this.available = const {},
    this.lastError,
  });

  final bool probed;
  final bool probing;
  final String executionMode;
  final Set<String> available;
  final String? lastError;

  bool has(String tool) {
    final clean = tool.trim().toLowerCase();
    if (clean.isEmpty) return true;
    if (clean == 'sh' || clean == 'bash' || clean == '/bin/sh') return true;
    if (clean == 'agy-node') return available.contains('node');
    return available.contains(clean);
  }

  bool get isLinuxContainer =>
      executionMode == 'appine' || executionMode == 'proot';

  bool get hasBasicBundle => kBasicPluginRuntimeTools.every(has);
  bool get hasFullBundle => kFullPluginRuntimeTools.every(has);

  int get installedCoreCount =>
      const ['curl', 'git', 'jq', 'python3', 'node'].where(has).length;

  RuntimeToolchainStatus copyWith({
    bool? probed,
    bool? probing,
    String? executionMode,
    Set<String>? available,
    String? lastError,
    bool clearError = false,
  }) => RuntimeToolchainStatus(
    probed: probed ?? this.probed,
    probing: probing ?? this.probing,
    executionMode: executionMode ?? this.executionMode,
    available: available ?? this.available,
    lastError: clearError ? null : (lastError ?? this.lastError),
  );
}

/// Parses `tool=1` / `tool=0` lines produced by the guest toolchain probe command.
Set<String> parseToolchainProbeOutput(String stdout) {
  final out = <String>{};
  for (final rawLine in stdout.split('\n')) {
    final line = rawLine.trim();
    final eq = line.indexOf('=');
    if (eq <= 0) continue;
    final key = line.substring(0, eq).trim().toLowerCase();
    final val = line.substring(eq + 1).trim();
    if (val == '1' && key.isNotEmpty) {
      out.add(key);
    }
  }
  return out;
}

/// Builds a non-interactive Debian/Ubuntu `apt-get` shell command to install [tools].
String buildAptInstallCommand(Iterable<String> tools) {
  final pkgs = <String>{};
  for (final raw in tools) {
    final mapped = kAptPackagesByTool[raw.trim().toLowerCase()];
    if (mapped != null) {
      pkgs.addAll(mapped);
    }
  }
  if (pkgs.isEmpty) {
    pkgs.addAll(['curl', 'ca-certificates', 'git', 'jq', 'python3']);
  }
  final pkgList = pkgs.join(' ');
  return 'apt-get update && '
      'DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends $pkgList && '
      'echo "=== 插件运行库安装完成 ==="';
}

/// Returns true when at least one tool in [tools] can be installed via `apt-get`.
bool hasAptInstallableTool(Iterable<String> tools) =>
    tools.any((t) => kAptPackagesByTool.containsKey(t.trim().toLowerCase()));

/// Probes available CLI binaries inside the active runtime (Appine Debian 13,
/// PRoot Ubuntu, or Native/Host filesystem).
Future<RuntimeToolchainStatus> probeRuntimeToolchain(
  RuntimeStatus runtime,
) async {
  final mode = runtime.executionMode.trim();
  final home = (runtime.homePath ?? '').trim().replaceAll(RegExp(r'/+$'), '');

  // 1. Appine Debian 13 stores rootfs binaries inside SQLite (`meta.db`), so we
  //    run a single lightweight `/bin/sh -c` probe inside the container.
  final useAppine =
      mode == 'appine' &&
      runtime.appineInstalled &&
      (runtime.appineBinPath?.isNotEmpty ?? false) &&
      (runtime.appineStorePath?.isNotEmpty ?? false) &&
      home.isNotEmpty;
  if (useAppine) {
    final probeLoop =
        'for c in ${kProbedRuntimeTools.join(' ')}; do '
        'command -v "\$c" >/dev/null 2>&1 && echo "\$c=1" || echo "\$c=0"; '
        'done';
    final args = <String>[
      '--tier',
      '1',
      '--no-pty',
      '--rootfs',
      runtime.appineStorePath!,
      '--bind',
      '$home:/root',
      '--workdir',
      '/root',
      '--env',
      'HOME=/root',
      '--env',
      'PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:/root/.local/bin:/root/.gemini/antigravity-cli/bin:/root/.gemini/antigravity/bin',
      '--',
      '/bin/sh',
      '-c',
      probeLoop,
    ];
    try {
      final res = await Process.run(
        runtime.appineBinPath!,
        args,
      ).timeout(const Duration(seconds: 8));
      final found = parseToolchainProbeOutput(res.stdout.toString());
      return RuntimeToolchainStatus(
        probed: true,
        executionMode: mode,
        available: found,
      );
    } catch (e) {
      return RuntimeToolchainStatus(
        probed: true,
        executionMode: mode,
        available: const {},
        lastError: e.toString(),
      );
    }
  }

  // 2. PRoot Ubuntu exposes an unpacked rootfs on disk — fast direct check.
  final useProot =
      mode == 'proot' &&
      runtime.prootInstalled &&
      (runtime.prootRootfsPath?.isNotEmpty ?? false);
  if (useProot) {
    final rootfs = runtime.prootRootfsPath!.replaceAll(RegExp(r'/+$'), '');
    final searchDirs = <String>[
      '$rootfs/usr/local/sbin',
      '$rootfs/usr/local/bin',
      '$rootfs/usr/sbin',
      '$rootfs/usr/bin',
      '$rootfs/sbin',
      '$rootfs/bin',
      if (home.isNotEmpty) ...[
        '$home/.local/bin',
        '$home/.gemini/antigravity-cli/bin',
        '$home/.gemini/antigravity/bin',
      ],
    ];
    final found = await _probeDirsForTools(searchDirs, kProbedRuntimeTools);
    return RuntimeToolchainStatus(
      probed: true,
      executionMode: mode,
      available: found,
    );
  }

  // 3. Native Android Bionic / Linux host: check PATH + app bin dirs.
  final pathEnv =
      Platform.environment['PATH'] ?? '/usr/local/bin:/usr/bin:/bin:/system/bin';
  final searchDirs = <String>[
    if (runtime.binPath != null && runtime.binPath!.isNotEmpty)
      runtime.binPath!,
    if (home.isNotEmpty) ...[
      '$home/.gemini/antigravity-cli/bin',
      '$home/.gemini/antigravity/bin',
    ],
    ...pathEnv.split(':').where((d) => d.trim().isNotEmpty),
  ];
  final found = await _probeDirsForTools(searchDirs, kProbedRuntimeTools);
  return RuntimeToolchainStatus(
    probed: true,
    executionMode: mode,
    available: found,
  );
}

Future<Set<String>> _probeDirsForTools(
  List<String> dirs,
  List<String> tools,
) async {
  final found = <String>{};
  for (final tool in tools) {
    for (final dir in dirs) {
      final path = '$dir/$tool';
      try {
        final type = await FileSystemEntity.type(path, followLinks: true);
        if (type == FileSystemEntityType.file) {
          found.add(tool);
          break;
        }
      } catch (_) {}
    }
  }
  return found;
}

/// Runs a non-interactive `apt-get install` command inside Appine Debian 13 or
/// PRoot Ubuntu, streaming log lines to [onLog] and returning the process exit code.
Future<int> installRuntimeToolsInContainer({
  required RuntimeStatus runtime,
  required Iterable<String> tools,
  void Function(String line)? onLog,
  Duration timeout = const Duration(minutes: 6),
}) async {
  final home = (runtime.homePath ?? '').trim().replaceAll(RegExp(r'/+$'), '');
  if (home.isEmpty) {
    onLog?.call('本地运行环境尚未就绪。');
    return -1;
  }
  final shellCmd = buildAptInstallCommand(tools);

  final proxyEntries = <String>[];
  for (final k in const [
    'HTTP_PROXY',
    'HTTPS_PROXY',
    'ALL_PROXY',
    'http_proxy',
    'https_proxy',
    'all_proxy',
  ]) {
    final v = Platform.environment[k];
    if (v != null && v.trim().isNotEmpty) {
      proxyEntries.add('$k=${v.trim()}');
    }
  }

  String executable;
  List<String> args;
  Map<String, String>? hostEnv;

  final useAppine =
      runtime.executionMode == 'appine' &&
      runtime.appineInstalled &&
      (runtime.appineBinPath?.isNotEmpty ?? false) &&
      (runtime.appineStorePath?.isNotEmpty ?? false);
  final useProot =
      runtime.executionMode == 'proot' &&
      runtime.prootInstalled &&
      (runtime.prootBinPath?.isNotEmpty ?? false) &&
      (runtime.prootRootfsPath?.isNotEmpty ?? false);

  if (useAppine) {
    executable = runtime.appineBinPath!;
    args = <String>[
      '--tier',
      '1',
      '--no-pty',
      '--rootfs',
      runtime.appineStorePath!,
      '--bind',
      '$home:/root',
      '--workdir',
      '/root',
      '--env',
      'HOME=/root',
      '--env',
      'USER=root',
      '--env',
      'LANG=C.UTF-8',
      '--env',
      'TMPDIR=/root/.cache/tmp',
      '--env',
      'DEBIAN_FRONTEND=noninteractive',
      '--env',
      'PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:/root/.local/bin',
      '--env',
      'SSL_CERT_FILE=/etc/ssl/certs/ca-certificates.crt',
      for (final p in proxyEntries) ...['--env', p],
      '--',
      '/bin/sh',
      '-c',
      shellCmd,
    ];
  } else if (useProot) {
    final rootfs = runtime.prootRootfsPath!;
    final l2sDir = '$rootfs/.l2s';
    final prootTmp = '$home/.cache/proot-tmp';
    for (final d in [l2sDir, prootTmp]) {
      try {
        await Directory(d).create(recursive: true);
      } catch (_) {}
    }
    executable = runtime.prootBinPath!;
    args = <String>[
      '--link2symlink',
      '-0',
      '-r',
      rootfs,
      '-w',
      '/root',
      '-b',
      '/dev',
      '-b',
      '/proc',
      '-b',
      '/sys',
      '-b',
      '$home:/root',
      '/usr/bin/env',
      '-i',
      'HOME=/root',
      'USER=root',
      'LANG=C.UTF-8',
      'TMPDIR=/root/.cache/tmp',
      'DEBIAN_FRONTEND=noninteractive',
      'PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:/root/.local/bin',
      'SSL_CERT_FILE=/etc/ssl/certs/ca-certificates.crt',
      ...proxyEntries,
      '/bin/sh',
      '-c',
      shellCmd,
    ];
    hostEnv = <String, String>{
      'PROOT_TMP_DIR': prootTmp,
      'PROOT_L2S_DIR': l2sDir,
      if (runtime.prootLoaderPath != null)
        'PROOT_LOADER': runtime.prootLoaderPath!,
      if (runtime.prootLoader32Path != null)
        'PROOT_LOADER_32': runtime.prootLoader32Path!,
      if (runtime.prootLibPath != null)
        'LD_LIBRARY_PATH': runtime.prootLibPath!,
    };
  } else {
    onLog?.call('当前运行模式不支持 apt 安装，请先切换为 Appine Debian 13 或 PRoot Ubuntu。');
    return -1;
  }

  onLog?.call('\$ $shellCmd');
  final proc = await Process.start(executable, args, environment: hostEnv);
  final subs = <StreamSubscription<String>>[];
  void emitLine(String raw) {
    final clean = stripAnsiEscapes(raw).trimRight();
    if (clean.isNotEmpty) onLog?.call(clean);
  }

  subs.add(
    proc.stdout
        .transform(const Utf8Decoder(allowMalformed: true))
        .transform(const LineSplitter())
        .listen(emitLine),
  );
  subs.add(
    proc.stderr
        .transform(const Utf8Decoder(allowMalformed: true))
        .transform(const LineSplitter())
        .listen(emitLine),
  );
  try {
    final code = await proc.exitCode.timeout(
      timeout,
      onTimeout: () {
        proc.kill(ProcessSignal.sigterm);
        onLog?.call('安装超时，请稍后重试或改用终端执行。');
        return -1;
      },
    );
    return code;
  } finally {
    for (final s in subs) {
      unawaited(s.cancel());
    }
  }
}

class RuntimeToolchainController extends Notifier<RuntimeToolchainStatus> {
  int _gen = 0;

  @override
  RuntimeToolchainStatus build() {
    final runtime = ref.watch(
      localRuntimeProvider.select(
        (s) => (
          s.status.executionMode,
          s.status.phase,
          s.status.appineInstalled,
          s.status.prootInstalled,
          s.status.homePath,
        ),
      ),
    );
    final mode = runtime.$1;
    Future.microtask(() {
      if (ref.mounted) {
        unawaited(refresh());
      }
    });
    return RuntimeToolchainStatus(probing: true, executionMode: mode);
  }

  Future<void> refresh() async {
    if (!ref.mounted) return;
    final gen = ++_gen;
    final runtimeStatus = ref.read(localRuntimeProvider).status;
    state = state.copyWith(
      probing: true,
      executionMode: runtimeStatus.executionMode,
      clearError: true,
    );
    final result = await probeRuntimeToolchain(runtimeStatus);
    if (!ref.mounted || _gen != gen) return;
    state = result;
  }
}

final runtimeToolchainProvider =
    NotifierProvider<RuntimeToolchainController, RuntimeToolchainStatus>(
      RuntimeToolchainController.new,
    );

/// Overall preflight readiness tier shown on `PluginDetailPage` and `PluginsPage`.
enum PluginReadinessLevel {
  ready,
  needsAuth,
  needsCredentials,
  missingDeps,
  desktopOnly;

  String get badge => switch (this) {
    PluginReadinessLevel.ready => '已就绪',
    PluginReadinessLevel.needsAuth => '待登录授权',
    PluginReadinessLevel.needsCredentials => '待配置凭据',
    PluginReadinessLevel.missingDeps => '缺少运行库',
    PluginReadinessLevel.desktopOnly => '桌面端专属',
  };
}

enum PluginPreflightCheckTone { ok, warn, info }

class PluginPreflightCheckItem {
  const PluginPreflightCheckItem({
    required this.tone,
    required this.title,
    this.detail = '',
  });

  final PluginPreflightCheckTone tone;
  final String title;
  final String detail;
}

class PluginPreflightReport {
  const PluginPreflightReport({
    required this.pluginId,
    required this.level,
    required this.summary,
    this.checks = const [],
    this.missingTools = const [],
    this.requiredTools = const [],
    this.mountedMcpCount = 0,
    this.totalMcpCount = 0,
    this.needsOAuth = false,
    this.needsCredentials = false,
    this.isDesktopOnly = false,
  });

  final String pluginId;
  final PluginReadinessLevel level;
  final String summary;
  final List<PluginPreflightCheckItem> checks;
  final List<String> missingTools;
  final List<String> requiredTools;
  final int mountedMcpCount;
  final int totalMcpCount;
  final bool needsOAuth;
  final bool needsCredentials;
  final bool isDesktopOnly;

  bool get canAutoInstallMissingTools => hasAptInstallableTool(missingTools);
}

/// Performs a fast local preflight health check on an installed plugin:
/// inspects its `mcp_config.json`, `auth.json`, `skills/*/scripts/*`, active
/// ACP MCP mount status, and container runtime tool availability.
Future<PluginPreflightReport> runPluginPreflight({
  required String pluginId,
  required String pluginDir,
  required PluginCredentialSpec credSpec,
  required RuntimeToolchainStatus toolchain,
  required List<AgyMcpServerEntry> activeMcpServers,
  PluginMobileCompat? mobileCompat,
  String homePath = '',
}) async {
  var resolvedDir = pluginDir.trim();
  final cleanHome = homePath.trim().replaceAll(RegExp(r'/+$'), '');
  if (cleanHome.isNotEmpty) {
    if (resolvedDir.startsWith('/root/')) {
      resolvedDir = '$cleanHome/${resolvedDir.substring(6)}';
    } else if (resolvedDir.isEmpty) {
      final candidate = '$cleanHome/.gemini/config/plugins/$pluginId';
      if (await Directory(candidate).exists()) {
        resolvedDir = candidate;
      }
    }
  }

  final checks = <PluginPreflightCheckItem>[];
  final requiredTools = <String>{};
  var totalMcpCount = 0;
  var mountedMcpCount = 0;

  final mountedNames = <String>{
    for (final s in activeMcpServers)
      if (s.enabled) s.name.trim().toLowerCase(),
  };
  final mountedUrls = <String>{
    for (final s in activeMcpServers)
      if (s.enabled && s.url.trim().isNotEmpty)
        s.url.trim().replaceAll(RegExp(r'/+$'), '').toLowerCase(),
  };

  // 1. Inspect declared MCP servers (stdio command deps & active ACP mounting).
  final seenServerKeys = <String>{};
  if (resolvedDir.isNotEmpty) {
    for (final rel in const ['mcp_config.json', '.mcp.json', 'mcp.json']) {
      final file = File('$resolvedDir/$rel');
      if (!await file.exists()) continue;
      try {
        final decoded = jsonDecode(await file.readAsString());
        if (decoded is! Map || decoded['mcpServers'] is! Map) continue;
        for (final entry in (decoded['mcpServers'] as Map).entries) {
          final serverKey = entry.key.toString().trim();
          if (serverKey.isEmpty ||
              !seenServerKeys.add(serverKey) ||
              entry.value is! Map) {
            continue;
          }
          totalMcpCount++;
          final srv = entry.value as Map;
          final rawUrl =
              (srv['serverUrl'] as String? ??
                      srv['url'] as String? ??
                      srv['httpUrl'] as String? ??
                      '')
                  .trim();
          final rawCmd = (srv['command'] as String? ?? '').trim();
          final expandedUrl = expandPluginTemplateValue(
            rawUrl,
            credSpec.savedValues,
          ).toString().trim();
          final normUrl = expandedUrl
              .replaceAll(RegExp(r'/+$'), '')
              .toLowerCase();
          final overrideName = pluginMcpOverrideKey(pluginId, serverKey)
              .toLowerCase();
          final isMounted =
              mountedNames.contains(overrideName) ||
              mountedNames.contains(serverKey.toLowerCase()) ||
              (normUrl.isNotEmpty && mountedUrls.contains(normUrl));
          if (isMounted) mountedMcpCount++;

          if (rawCmd.isNotEmpty) {
            final baseCmd = rawCmd.split('/').last.trim().toLowerCase();
            if (baseCmd.isNotEmpty &&
                baseCmd != 'sh' &&
                baseCmd != 'bash' &&
                !baseCmd.startsWith(r'${')) {
              requiredTools.add(baseCmd == 'agy-node' ? 'node' : baseCmd);
            }
          }
        }
      } catch (_) {}
    }

    // 2. Scan bundled skill scripts for runtime tool dependencies (skipping
    //    self-contained Google Workspace CLI_VERSION launchers which AGY Go
    //    pre-downloads directly in Dart).
    final skillsDir = Directory('$resolvedDir/skills');
    if (await skillsDir.exists()) {
      try {
        await for (final skillEntity in skillsDir.list(followLinks: false)) {
          if (skillEntity is! Directory) continue;
          final scriptsDir = Directory('${skillEntity.path}/scripts');
          if (!await scriptsDir.exists()) continue;
          await for (final entity in scriptsDir.list(followLinks: false)) {
            if (entity is! File) continue;
            final name = entity.path.split('/').last.toLowerCase();
            if (name.startsWith('.') ||
                name.endsWith('.cmd') ||
                name.endsWith('.bat') ||
                name.endsWith('.ps1') ||
                name.endsWith('.md') ||
                name.endsWith('.json')) {
              continue;
            }
            if (name.endsWith('.py')) {
              requiredTools.add('python3');
              continue;
            }
            if (name.endsWith('.js') ||
                name.endsWith('.mjs') ||
                name.endsWith('.cjs')) {
              requiredTools.add('node');
              continue;
            }
            try {
              final raw = await entity.readAsString();
              // Official Google Workspace Go binary launchers (and the bundled
              // GitHub Remote MCP's optional `gh` launcher) do not block
              // primary functionality on missing curl.
              if ((raw.contains('CLI_VERSION=') ||
                      raw.contains('GH_VERSION=')) &&
                  raw.contains('BASE_URL=')) {
                continue;
              }
              final firstLine = raw.split('\n').first.toLowerCase();
              if (firstLine.contains('python')) {
                requiredTools.add('python3');
              } else if (firstLine.contains('node')) {
                requiredTools.add('node');
              } else {
                if (RegExp(r'\bpython3?\b').hasMatch(raw)) {
                  requiredTools.add('python3');
                }
                if (RegExp(r'\bnode\b').hasMatch(raw)) {
                  requiredTools.add('node');
                }
                if (RegExp(r'\bcurl\b').hasMatch(raw)) {
                  requiredTools.add('curl');
                }
                if (RegExp(r'\bjq\b').hasMatch(raw)) {
                  requiredTools.add('jq');
                }
              }
            } catch (_) {}
          }
        }
      } catch (_) {}
    }
  }

  final missingTools = toolchain.probed
      ? requiredTools.where((t) => !toolchain.has(t)).toList()
      : <String>[];
  missingTools.sort();

  final needsCredentials = credSpec.missingRequiredVariables;
  final needsOAuth = credSpec.hasUnauthorizedOAuth;
  final isDesktopOnly = mobileCompat == PluginMobileCompat.desktopNote;

  // Build transparent check rows.
  if (credSpec.hasVariables) {
    if (needsCredentials) {
      final missingVars = credSpec.variables
          .where(
            (v) =>
                v.required &&
                (credSpec.savedValues[v.name] ?? v.defaultValue).trim().isEmpty,
          )
          .map((v) => v.name)
          .join('、');
      checks.add(
        PluginPreflightCheckItem(
          tone: PluginPreflightCheckTone.warn,
          title: '尚有必填凭据/变量未填写',
          detail: '请填写：$missingVars',
        ),
      );
    } else {
      checks.add(
        const PluginPreflightCheckItem(
          tone: PluginPreflightCheckTone.ok,
          title: '必填 API 密钥 / 变量已配置',
        ),
      );
    }
  }

  if (credSpec.hasOAuth) {
    for (final srv in credSpec.oauthServers) {
      if (srv.authorized) {
        final detail = srv.supportsCliOAuth
            ? (srv.accountEmail.isNotEmpty
                  ? 'Google 账号 ${srv.accountEmail} 已授权，CLI 组件已对齐'
                  : 'CLI OAuth 授权已就绪')
            : 'OAuth 令牌有效，已自动挂载至对话会话';
        checks.add(
          PluginPreflightCheckItem(
            tone: PluginPreflightCheckTone.ok,
            title: '${srv.serverKey} 已完成 OAuth 授权',
            detail: detail,
          ),
        );
      } else {
        checks.add(
          PluginPreflightCheckItem(
            tone: PluginPreflightCheckTone.warn,
            title: '${srv.serverKey} 尚未完成 OAuth 登录',
            detail: '点击下方按钮在系统浏览器一键完成登录授权',
          ),
        );
      }
    }
  }

  if (totalMcpCount > 0) {
    if (mountedMcpCount == totalMcpCount) {
      checks.add(
        PluginPreflightCheckItem(
          tone: PluginPreflightCheckTone.ok,
          title: 'MCP 工具服务已挂载 ($mountedMcpCount/$totalMcpCount)',
          detail: '新开对话将自动注入此插件的全部 MCP 工具',
        ),
      );
    } else if (!needsOAuth && !needsCredentials && missingTools.isEmpty) {
      checks.add(
        PluginPreflightCheckItem(
          tone: PluginPreflightCheckTone.info,
          title: 'MCP 服务挂载进度 ($mountedMcpCount/$totalMcpCount)',
          detail: mountedMcpCount > 0
              ? '部分 MCP 服务已就绪，其余由 agy 原生加载或需额外配置'
              : '由 agy 原生插件加载器按需挂载',
        ),
      );
    }
  }

  if (requiredTools.isNotEmpty && toolchain.probed) {
    if (missingTools.isEmpty) {
      checks.add(
        PluginPreflightCheckItem(
          tone: PluginPreflightCheckTone.ok,
          title: '本地运行库依赖已齐备',
          detail: '已检测到：${requiredTools.join('、')}',
        ),
      );
    } else {
      checks.add(
        PluginPreflightCheckItem(
          tone: PluginPreflightCheckTone.warn,
          title: '缺少运行库：${missingTools.join('、')}',
          detail: toolchain.isLinuxContainer
              ? (hasAptInstallableTool(missingTools)
                    ? '点击下方按钮即可在容器内一键 apt 安装缺失依赖'
                    : '容器内未检测到 ${missingTools.join('、')}，可在终端手动安装')
              : '当前为原生 Bionic 模式，切换至 Appine Debian 13 后可一键安装运行库',
        ),
      );
    }
  }

  if (isDesktopOnly) {
    checks.add(
      const PluginPreflightCheckItem(
        tone: PluginPreflightCheckTone.info,
        title: '包含桌面端专属组件',
        detail: '内置技能文档 (Skills) 与规则在手机端可用，但本地桌面桥接/GUI 需在电脑端运行',
      ),
    );
  }

  if (checks.isEmpty) {
    checks.add(
      const PluginPreflightCheckItem(
        tone: PluginPreflightCheckTone.ok,
        title: '纯技能/规则插件，免额外配置',
        detail: '启用后即可在对话中直接使用内置斜杠命令与规范',
      ),
    );
  }

  // Decide top-level readiness status in priority order.
  final PluginReadinessLevel level;
  final String summary;
  if (needsCredentials) {
    level = PluginReadinessLevel.needsCredentials;
    summary = '需先填写必填 API 密钥或实例地址，保存后将自动挂载至对话。';
  } else if (needsOAuth) {
    level = PluginReadinessLevel.needsAuth;
    summary = '需先完成浏览器 OAuth 账号授权，授权后即可直接在对话中调用。';
  } else if (missingTools.isNotEmpty) {
    level = PluginReadinessLevel.missingDeps;
    summary = toolchain.isLinuxContainer
        ? '缺少 ${missingTools.join('、')} 运行库，点击下方按钮可一键安装。'
        : '需要 ${missingTools.join('、')}，建议在「引擎」页切换为 Appine Debian 13 后一键安装。';
  } else if (isDesktopOnly) {
    level = PluginReadinessLevel.desktopOnly;
    summary = '内置技能与规则已在手机端就绪；桌面端专属伴生工具需在电脑端使用。';
  } else {
    level = PluginReadinessLevel.ready;
    summary = totalMcpCount > 0
        ? '运行环境、凭据与 MCP 服务已就绪，可直接在新对话中使用。'
        : '运行环境与权限已就绪，可直接在新对话中使用。';
  }

  return PluginPreflightReport(
    pluginId: pluginId,
    level: level,
    summary: summary,
    checks: checks,
    missingTools: missingTools,
    requiredTools: requiredTools.toList()..sort(),
    mountedMcpCount: mountedMcpCount,
    totalMcpCount: totalMcpCount,
    needsOAuth: needsOAuth,
    needsCredentials: needsCredentials,
    isDesktopOnly: isDesktopOnly,
  );
}
