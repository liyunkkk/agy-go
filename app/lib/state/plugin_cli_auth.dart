import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../runtime/runtime_models.dart';
import 'mcp_oauth_client.dart';

/// Metadata parsed from an official CLI-backed Antigravity plugin's launcher
/// script (e.g. `skills/gdrive/scripts/gdrive`, `gmail`, `gdocs`, `gsheets`,
/// `gslides`, `gcalendar`).
class PluginCliLauncherInfo {
  const PluginCliLauncherInfo({
    required this.pluginId,
    required this.pluginDir,
    required this.pluginDirName,
    required this.toolName,
    required this.scriptPath,
    this.cliVersion = '',
    this.baseUrl = '',
    this.oauthClientId = '',
    this.oauthClientSecret = '',
    this.oauthScopes = const [],
  });

  final String pluginId;
  final String pluginDir;
  final String pluginDirName;
  final String toolName;
  final String scriptPath;
  final String cliVersion;
  final String baseUrl;
  final String oauthClientId;
  final String oauthClientSecret;
  final List<String> oauthScopes;

  /// Primary host path to the downloaded pinned CLI binary under
  /// `$home/.gemini/antigravity-cli/plugin_data/` (matching `agy` CLI's
  /// `ANTIGRAVITY_APP_DATA_DIR`).
  String binaryPathForHome(String homePath) {
    final cleanHome = _trimTrailingSlash(homePath);
    if (cleanHome.isEmpty || cliVersion.isEmpty) return '';
    return '$cleanHome/.gemini/antigravity-cli/plugin_data/$pluginDirName/bin/$toolName-$cliVersion';
  }

  /// Legacy / Desktop-layout binary path under `$home/.gemini/antigravity/plugin_data/`.
  String legacyBinaryPathForHome(String homePath) {
    final cleanHome = _trimTrailingSlash(homePath);
    if (cleanHome.isEmpty || cliVersion.isEmpty) return '';
    return '$cleanHome/.gemini/antigravity/plugin_data/$pluginDirName/bin/$toolName-$cliVersion';
  }

  /// Guest path to the downloaded binary inside Appine/PRoot (`/root/...`).
  String guestBinaryPath(String homePath) {
    if (cliVersion.isEmpty) return '';
    return '/root/.gemini/antigravity-cli/plugin_data/$pluginDirName/bin/$toolName-$cliVersion';
  }

  /// Primary host path to the shim symlink under `$home/.gemini/antigravity-cli/bin/<tool>`.
  String shimPathForHome(String homePath) {
    final cleanHome = _trimTrailingSlash(homePath);
    if (cleanHome.isEmpty) return '';
    return '$cleanHome/.gemini/antigravity-cli/bin/$toolName';
  }

  /// Mirror shim symlink under `$home/.gemini/antigravity/bin/<tool>`.
  String legacyShimPathForHome(String homePath) {
    final cleanHome = _trimTrailingSlash(homePath);
    if (cleanHome.isEmpty) return '';
    return '$cleanHome/.gemini/antigravity/bin/$toolName';
  }

  /// Host path to the CLI plugin's OAuth token file (`token.json`).
  /// Official Google Workspace Go CLIs read `$HOME/.gemini/antigravity/plugin_data/<plugin>/token.json`.
  String tokenPathForHome(String homePath) {
    final cleanHome = _trimTrailingSlash(homePath);
    if (cleanHome.isEmpty) return '';
    return '$cleanHome/.gemini/antigravity/plugin_data/$pluginDirName/token.json';
  }

  /// Alternate CLI app-data token path under `$home/.gemini/antigravity-cli/plugin_data/`.
  String cliTokenPathForHome(String homePath) {
    final cleanHome = _trimTrailingSlash(homePath);
    if (cleanHome.isEmpty) return '';
    return '$cleanHome/.gemini/antigravity-cli/plugin_data/$pluginDirName/token.json';
  }

  /// Translates [scriptPath] to `/root/...` when inside a Linux container.
  String guestScriptPath(String homePath) {
    final cleanHome = _trimTrailingSlash(homePath);
    if (cleanHome.isNotEmpty && scriptPath.startsWith('$cleanHome/')) {
      return '/root/${scriptPath.substring(cleanHome.length + 1)}';
    }
    return scriptPath;
  }

  /// Whether standalone `<tool> auth login` should pass `--client-id` from
  /// `auth.json`. Official `gmail` / `gcalendar` Go binaries default to Drive's
  /// OAuth client ID (causing `403 restricted_client`) unless overridden, while
  /// `gdrive`/`gdocs`/`gsheets`/`gslides` already embed their working Drive
  /// client credentials unless an explicit `clientSecret` pair is supplied.
  bool get shouldOverrideClientId {
    final id = oauthClientId.trim();
    if (id.isEmpty) return false;
    if (oauthClientSecret.trim().isNotEmpty) return true;
    final tool = toolName.trim().toLowerCase();
    return tool == 'gmail' || tool == 'gcalendar';
  }

  /// Subcommand + flags passed to `<tool>` during OAuth login (`auth login`,
  /// optional `--client-id` / `--client-secret`, and `--scopes`).
  List<String> authLoginArgs() {
    final out = <String>['auth', 'login'];
    if (shouldOverrideClientId) {
      out.addAll(['--client-id', oauthClientId.trim()]);
      if (oauthClientSecret.trim().isNotEmpty) {
        out.addAll(['--client-secret', oauthClientSecret.trim()]);
      }
    }
    final cleanScopes = oauthScopes
        .map((s) => s.trim())
        .where((s) => s.isNotEmpty)
        .toList();
    if (cleanScopes.isNotEmpty) {
      out.addAll(['--scopes', cleanScopes.join(',')]);
    }
    return out;
  }

  /// Shell command suitable for launching interactive login inside `TerminalScreen`.
  String terminalLoginCommand(String homePath, {bool isLinuxContainer = true}) {
    final path = isLinuxContainer ? guestScriptPath(homePath) : scriptPath;
    if (!shouldOverrideClientId) {
      return '/bin/sh ${_shellQuote(path)} auth login';
    }
    final quotedArgs = authLoginArgs().map(_shellQuote).join(' ');
    return '/bin/sh ${_shellQuote(path)} $quotedArgs';
  }

  String downloadUrlForArch(String osArch) {
    final cleanBase = _trimTrailingSlash(baseUrl);
    if (cleanBase.isEmpty) return '';
    return '$cleanBase/$osArch/$toolName';
  }
}

/// Live local authentication state inspected from a CLI plugin's `token.json`.
class CliPluginTokenStatus {
  const CliPluginTokenStatus({
    required this.authenticated,
    required this.tokenFilePath,
    this.email = '',
    this.expiry,
    this.hasRefreshToken = false,
  });

  final bool authenticated;
  final String tokenFilePath;
  final String email;
  final DateTime? expiry;
  final bool hasRefreshToken;
}

/// Scans `<pluginDir>/skills/*/scripts/` for an official CLI-backed OAuth plugin
/// launcher script (`gdrive`, `gmail`, `gdocs`, `gsheets`, `gslides`, `gcalendar`,
/// etc.) and parses its `TOOL`, `CLI_VERSION`, and `BASE_URL` declarations.
Future<PluginCliLauncherInfo?> discoverPluginCliLauncher({
  required String pluginId,
  required String pluginDir,
  String oauthClientId = '',
  List<String> oauthScopes = const [],
}) async {
  final cleanDir = _trimTrailingSlash(pluginDir);
  if (cleanDir.isEmpty) return null;
  final skillsDir = Directory('$cleanDir/skills');
  if (!await skillsDir.exists()) return null;

  final dirName = cleanDir.split('/').where((s) => s.isNotEmpty).lastOrNull ??
      pluginId.trim();
  final candidates = <File>[];
  try {
    await for (final entity in skillsDir.list(followLinks: false)) {
      if (entity is! Directory) continue;
      final scriptsDir = Directory('${entity.path}/scripts');
      if (!await scriptsDir.exists()) continue;
      await for (final script in scriptsDir.list(followLinks: false)) {
        if (script is! File) continue;
        final name = script.path.split('/').last;
        if (name.startsWith('.') ||
            name.endsWith('.cmd') ||
            name.endsWith('.bat') ||
            name.endsWith('.ps1') ||
            name.endsWith('.md') ||
            name.endsWith('.json')) {
          continue;
        }
        candidates.add(script);
      }
    }
  } catch (_) {
    return null;
  }
  if (candidates.isEmpty) return null;

  // Prefer the script whose filename matches pluginId.
  candidates.sort((a, b) {
    final aMatch = a.path.split('/').last.toLowerCase() == pluginId.toLowerCase();
    final bMatch = b.path.split('/').last.toLowerCase() == pluginId.toLowerCase();
    if (aMatch != bMatch) return aMatch ? -1 : 1;
    return a.path.compareTo(b.path);
  });

  for (final file in candidates) {
    try {
      final raw = await file.readAsString();
      final toolM = RegExp(r'^TOOL=([A-Za-z0-9._-]+)\s*$', multiLine: true)
          .firstMatch(raw);
      final verM = RegExp(
        r'^CLI_VERSION=([A-Za-z0-9._-]+)\s*$',
        multiLine: true,
      ).firstMatch(raw);
      final baseM = RegExp(r'^BASE_URL=(\S+)\s*$', multiLine: true)
          .firstMatch(raw);

      final isKnownLauncher = toolM != null && verM != null && baseM != null;
      final isDisabledPromptScript =
          raw.contains('GH_PROMPT_DISABLED') || toolM?.group(1) == 'gh';
      final hasAuthSubcommand =
          isKnownLauncher ||
          (!isDisabledPromptScript && raw.contains('auth login'));
      if (!hasAuthSubcommand) {
        continue;
      }

      final toolName = (toolM?.group(1) ?? file.path.split('/').last).trim();
      final cliVersion = (verM?.group(1) ?? '').trim();
      var baseUrl = (baseM?.group(1) ?? '').trim();
      if (cliVersion.isNotEmpty) {
        baseUrl = baseUrl
            .replaceAll(r'$CLI_VERSION', cliVersion)
            .replaceAll(r'${CLI_VERSION}', cliVersion);
      }
      return PluginCliLauncherInfo(
        pluginId: pluginId,
        pluginDir: cleanDir,
        pluginDirName: dirName,
        toolName: toolName,
        scriptPath: file.path,
        cliVersion: cliVersion,
        baseUrl: baseUrl,
        oauthClientId: oauthClientId,
        oauthScopes: oauthScopes,
      );
    } catch (_) {}
  }
  return null;
}

/// Checks whether a CLI-backed plugin has a saved OAuth credential file under
/// `<homePath>/.gemini/antigravity/plugin_data/<pluginDirName>/token.json`
/// (or `<homePath>/.gemini/antigravity-cli/plugin_data/<pluginDirName>/token.json`).
Future<CliPluginTokenStatus> readCliPluginTokenStatus({
  required String homePath,
  required String pluginDirName,
}) async {
  final cleanHome = _trimTrailingSlash(homePath);
  final cleanDirName = pluginDirName.trim();
  if (cleanHome.isEmpty || cleanDirName.isEmpty) {
    return const CliPluginTokenStatus(authenticated: false, tokenFilePath: '');
  }
  final candidates = [
    '$cleanHome/.gemini/antigravity/plugin_data/$cleanDirName/token.json',
    '$cleanHome/.gemini/antigravity-cli/plugin_data/$cleanDirName/token.json',
  ];
  CliPluginTokenStatus? fallback;
  for (final tokenPath in candidates) {
    final status = await _readSingleCliTokenFile(tokenPath);
    if (status.authenticated) return status;
    fallback ??= status;
  }
  return fallback ??
      CliPluginTokenStatus(
        authenticated: false,
        tokenFilePath: candidates.first,
      );
}

Future<CliPluginTokenStatus> _readSingleCliTokenFile(String tokenPath) async {
  final file = File(tokenPath);
  if (!await file.exists()) {
    return CliPluginTokenStatus(authenticated: false, tokenFilePath: tokenPath);
  }
  try {
    final decoded = jsonDecode(await file.readAsString());
    if (decoded is! Map) {
      return CliPluginTokenStatus(
        authenticated: false,
        tokenFilePath: tokenPath,
      );
    }
    final tokenNode = decoded['token'] is Map
        ? decoded['token'] as Map
        : decoded;
    final accessToken = (tokenNode['access_token'] as String? ??
            tokenNode['accessToken'] as String? ??
            '')
        .trim();
    final refreshToken = (tokenNode['refresh_token'] as String? ??
            tokenNode['refreshToken'] as String? ??
            '')
        .trim();
    final expiryRaw = (tokenNode['expiry'] as String? ??
            tokenNode['expires_at'] as String? ??
            '')
        .trim();
    final expiry = expiryRaw.isNotEmpty
        ? DateTime.tryParse(expiryRaw)?.toUtc()
        : null;
    final email = (decoded['email'] as String? ??
            decoded['account'] as String? ??
            decoded['user_email'] as String? ??
            '')
        .trim();
    final hasValidToken =
        refreshToken.isNotEmpty ||
        (accessToken.isNotEmpty &&
            (expiry == null || DateTime.now().toUtc().isBefore(expiry)));
    return CliPluginTokenStatus(
      authenticated: hasValidToken,
      tokenFilePath: tokenPath,
      email: email,
      expiry: expiry,
      hasRefreshToken: refreshToken.isNotEmpty,
    );
  } catch (_) {
    return CliPluginTokenStatus(authenticated: false, tokenFilePath: tokenPath);
  }
}

/// Logs out a CLI-backed plugin by deleting its local `token.json` credential
/// file across both `.gemini/antigravity` and `.gemini/antigravity-cli`.
Future<void> logoutCliPlugin({
  required String homePath,
  required String pluginDirName,
}) async {
  final cleanHome = _trimTrailingSlash(homePath);
  final cleanDirName = pluginDirName.trim();
  if (cleanHome.isEmpty || cleanDirName.isEmpty) return;
  for (final root in const ['antigravity', 'antigravity-cli']) {
    final tokenFile = File(
      '$cleanHome/.gemini/$root/plugin_data/$cleanDirName/token.json',
    );
    if (await tokenFile.exists()) {
      await tokenFile.delete();
    }
  }
}

/// Persists a manual OAuth/PAT `access_token` into
/// `<homePath>/.gemini/antigravity-cli/plugin_data/<pluginDirName>/token.json`
/// in compact JSON format (`{"access_token":"..."}`), matching what official
/// CLI launchers like `github/skills/github/scripts/gh` read natively.
Future<void> saveCliPluginAccessToken({
  required String homePath,
  required String pluginDirName,
  required String accessToken,
}) async {
  final cleanHome = _trimTrailingSlash(homePath);
  final cleanDirName = pluginDirName.trim();
  final token = accessToken.trim().replaceFirst(
    RegExp(r'^Bearer\s+', caseSensitive: false),
    '',
  ).trim();
  if (cleanHome.isEmpty || cleanDirName.isEmpty || token.isEmpty) {
    throw const McpOAuthException('无效的访问令牌或本地路径');
  }
  final tokenFile = File(
    '$cleanHome/.gemini/antigravity-cli/plugin_data/$cleanDirName/token.json',
  );
  await tokenFile.parent.create(recursive: true);
  // Keep compact JSON without spaces around ':' so POSIX `sed` extractors
  // (like `github/skills/github/scripts/gh`) parse `"access_token":"..."` reliably.
  await tokenFile.writeAsString(jsonEncode({'access_token': token}));
  try {
    await Process.run('chmod', ['600', tokenFile.path]);
  } catch (_) {}
}

/// Resolves the target `linux_arm64` or `linux_x86_64` string for downloading
/// official Antigravity CLI plugin binaries.
Future<String> resolveCliDownloadArch({RuntimeStatus? runtime}) async {
  final abi = (runtime?.abi ?? '').trim().toLowerCase();
  if (abi.contains('arm64') || abi.contains('aarch64')) {
    return 'linux_arm64';
  }
  if (abi.contains('x86_64') || abi.contains('amd64')) {
    return 'linux_x86_64';
  }
  if (Platform.isAndroid) {
    return 'linux_arm64';
  }
  try {
    final res = await Process.run('uname', const ['-m']);
    final m = res.stdout.toString().trim().toLowerCase();
    if (m == 'aarch64' || m == 'arm64') return 'linux_arm64';
  } catch (_) {}
  return 'linux_x86_64';
}

/// Migrates any previously downloaded CLI binary from `.gemini/antigravity` to
/// `.gemini/antigravity-cli` (where `agy` CLI sets `ANTIGRAVITY_APP_DATA_DIR`),
/// mirrors symlinks across both roots, and repairs `bin/<tool>` shims.
Future<void> syncCliPluginBinaryLayout({
  required PluginCliLauncherInfo launcher,
  required String homePath,
}) async {
  final cleanHome = _trimTrailingSlash(homePath);
  if (cleanHome.isEmpty) return;
  await _chmodExecutableBestEffort(launcher.scriptPath);
  await _ensureDualShimSymlinks(launcher: launcher, homePath: cleanHome);

  if (launcher.cliVersion.isEmpty) return;
  final primaryPath = launcher.binaryPathForHome(cleanHome);
  final legacyPath = launcher.legacyBinaryPathForHome(cleanHome);
  if (primaryPath.isEmpty || legacyPath.isEmpty) return;

  final primaryType = await FileSystemEntity.type(
    primaryPath,
    followLinks: false,
  );
  final legacyType = await FileSystemEntity.type(
    legacyPath,
    followLinks: false,
  );

  // If the binary was previously downloaded into `.gemini/antigravity`, move it
  // to `.gemini/antigravity-cli` without re-downloading 40 MB.
  if (primaryType == FileSystemEntityType.notFound &&
      legacyType == FileSystemEntityType.file) {
    final legacyFile = File(legacyPath);
    if (await legacyFile.length() > 1024) {
      try {
        await File(primaryPath).parent.create(recursive: true);
        await legacyFile.rename(primaryPath);
      } catch (_) {
        try {
          await legacyFile.copy(primaryPath);
          await legacyFile.delete();
        } catch (_) {}
      }
    }
  }

  final primaryFile = File(primaryPath);
  if (await primaryFile.exists() && await primaryFile.length() > 1024) {
    await _chmodExecutableBestEffort(primaryPath);
    await _mirrorLegacyBinarySymlink(
      pluginDirName: launcher.pluginDirName,
      binaryFileName: '${launcher.toolName}-${launcher.cliVersion}',
      legacyPath: legacyPath,
    );
  }
}

/// Pre-downloads the pinned Go CLI binary for [launcher] via Dart's `HttpClient`
/// into `~/.gemini/antigravity-cli/plugin_data/<plugin>/bin/<tool>-<ver>`
/// (mirroring into `~/.gemini/antigravity` via relative symlink) so first-time
/// OAuth and chat tool calls work reliably even without `curl` in Appine/PRoot.
Future<void> ensureCliPluginBinary({
  required PluginCliLauncherInfo launcher,
  required String homePath,
  RuntimeStatus? runtime,
  void Function(double? progress, String stage)? onProgress,
  HttpClient Function()? httpClientFactory,
}) async {
  final cleanHome = _trimTrailingSlash(homePath);
  if (cleanHome.isEmpty) return;

  await syncCliPluginBinaryLayout(launcher: launcher, homePath: cleanHome);

  if (launcher.baseUrl.isEmpty || launcher.cliVersion.isEmpty) return;
  final targetPath = launcher.binaryPathForHome(cleanHome);
  final legacyPath = launcher.legacyBinaryPathForHome(cleanHome);
  if (targetPath.isEmpty) return;

  final targetFile = File(targetPath);
  if (await targetFile.exists() && await targetFile.length() > 1024) {
    await _chmodExecutableBestEffort(targetPath);
    return;
  }

  final osArch = await resolveCliDownloadArch(runtime: runtime);
  final downloadUrl = launcher.downloadUrlForArch(osArch);
  final uri = Uri.tryParse(downloadUrl);
  if (uri == null || (uri.scheme != 'https' && uri.scheme != 'http')) {
    throw McpOAuthException('无效的 ${launcher.toolName} 组件下载地址：$downloadUrl');
  }

  onProgress?.call(null, '正在下载 ${launcher.toolName} 组件（首次授权约 40 MB）…');
  await targetFile.parent.create(recursive: true);

  // Clean up older versions matching `<tool>-*` in both data roots.
  for (final binDir in [targetFile.parent, File(legacyPath).parent]) {
    try {
      if (!await binDir.exists()) continue;
      await for (final item in binDir.list(followLinks: false)) {
        final name = item.path.split('/').last;
        if (name.startsWith('${launcher.toolName}-')) {
          await item.delete();
        }
      }
    } catch (_) {}
  }

  final tmpFile = File(
    '$targetPath.tmp.${DateTime.now().microsecondsSinceEpoch}',
  );
  final client = (httpClientFactory ?? HttpClient.new)()
    ..connectionTimeout = const Duration(seconds: 20);
  IOSink? sink;
  try {
    final req = await client.getUrl(uri).timeout(const Duration(seconds: 25));
    req.headers.set(HttpHeaders.userAgentHeader, 'agy-go/1.0');
    final resp = await req.close().timeout(const Duration(seconds: 30));
    if (resp.statusCode < 200 || resp.statusCode >= 300) {
      await resp.drain<void>();
      throw McpOAuthException(
        '下载 ${launcher.toolName} 组件失败（HTTP ${resp.statusCode}）',
      );
    }

    final totalBytes = resp.contentLength;
    var received = 0;
    var lastReported = 0;
    sink = tmpFile.openWrite();
    await for (final chunk in resp) {
      sink.add(chunk);
      received += chunk.length;
      if (received - lastReported >= 256 * 1024 ||
          (totalBytes > 0 && received >= totalBytes)) {
        lastReported = received;
        final mb = (received / (1024 * 1024)).toStringAsFixed(1);
        final fraction = totalBytes > 0
            ? (received / totalBytes).clamp(0.0, 1.0)
            : null;
        final pct = fraction != null ? ' ${(fraction * 100).round()}%' : '';
        onProgress?.call(
          fraction,
          '正在下载 ${launcher.toolName} 组件（$mb MB$pct）…',
        );
      }
    }
    await sink.flush();
    await sink.close();
    sink = null;

    await tmpFile.rename(targetPath);
    await _chmodExecutableBestEffort(targetPath);
    await _mirrorLegacyBinarySymlink(
      pluginDirName: launcher.pluginDirName,
      binaryFileName: '${launcher.toolName}-${launcher.cliVersion}',
      legacyPath: legacyPath,
    );
  } catch (e) {
    try {
      await sink?.close();
    } catch (_) {}
    try {
      if (await tmpFile.exists()) await tmpFile.delete();
    } catch (_) {}
    if (e is McpOAuthException) rethrow;
    throw McpOAuthException('下载 ${launcher.toolName} 组件失败：$e');
  } finally {
    client.close(force: true);
  }
}

/// Interactive OAuth2 session backed by an official plugin CLI process
/// (`<tool> auth login`) running inside Appine, PRoot, or local shell.
class PluginCliOAuthSession {
  PluginCliOAuthSession._({
    required this.launcher,
    required this.homePath,
    required this.authorizationUri,
    required Process process,
    required Future<int> exitFuture,
    required List<String> outputLines,
    required List<StreamSubscription<String>> subs,
  }) : _process = process,
       _exitFuture = exitFuture,
       _outputLines = outputLines,
       _subs = subs;

  final PluginCliLauncherInfo launcher;
  final String homePath;
  final Uri authorizationUri;
  final Process _process;
  final Future<int> _exitFuture;
  final List<String> _outputLines;
  final List<StreamSubscription<String>> _subs;
  bool _closed = false;

  /// Downloads the CLI binary if missing, launches `<tool> auth login`, and
  /// returns once the CLI prints its Google OAuth2 authorization URL.
  static Future<PluginCliOAuthSession> start({
    required PluginCliLauncherInfo launcher,
    required RuntimeStatus runtime,
    String? homePathOverride,
    void Function(double? progress, String stage)? onProgress,
    HttpClient Function()? httpClientFactory,
    Duration urlTimeout = const Duration(seconds: 30),
  }) async {
    final home = _trimTrailingSlash(homePathOverride ?? runtime.homePath ?? '');
    if (home.isEmpty) {
      throw const McpOAuthException('本地运行环境尚未就绪，请先前往「引擎」页面安装本地环境。');
    }

    await ensureCliPluginBinary(
      launcher: launcher,
      homePath: home,
      runtime: runtime,
      onProgress: onProgress,
      httpClientFactory: httpClientFactory,
    );

    onProgress?.call(null, '正在启动 ${launcher.toolName} OAuth 授权服务…');
    final launchSpec = await _buildCliProcessSpec(
      launcher: launcher,
      runtime: runtime,
      home: home,
    );
    final proc = await Process.start(
      launchSpec.executable,
      launchSpec.args,
      workingDirectory: launchSpec.workingDirectory,
      environment: launchSpec.environment,
    );

    final urlCompleter = Completer<Uri>();
    final outputLines = <String>[];
    final subs = <StreamSubscription<String>>[];

    void handleLine(String rawLine) {
      final line = rawLine.trim();
      if (line.isEmpty) return;
      if (outputLines.length < 80) {
        outputLines.add(line);
      }
      if (!urlCompleter.isCompleted) {
        final found = extractOAuthUrlFromCliLine(line);
        if (found != null) {
          urlCompleter.complete(found);
        }
      }
    }

    subs.add(
      proc.stdout
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .listen(handleLine),
    );
    subs.add(
      proc.stderr
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .listen(handleLine),
    );

    final exitFuture = proc.exitCode.then((code) {
      if (!urlCompleter.isCompleted) {
        final summary = _summarizeCliOutput(outputLines);
        urlCompleter.completeError(
          McpOAuthException(
            summary.isNotEmpty
                ? '${launcher.toolName} 授权进程意外退出（退出码 $code）：$summary'
                : '${launcher.toolName} 授权进程意外退出（退出码 $code）',
          ),
        );
      }
      return code;
    });

    try {
      final authUri = await urlCompleter.future.timeout(
        urlTimeout,
        onTimeout: () {
          final summary = _summarizeCliOutput(outputLines);
          throw McpOAuthException(
            summary.isNotEmpty
                ? '等待 ${launcher.toolName} 生成授权链接超时：$summary'
                : '等待 ${launcher.toolName} 生成授权链接超时，请尝试在终端运行登录命令。',
          );
        },
      );
      return PluginCliOAuthSession._(
        launcher: launcher,
        homePath: home,
        authorizationUri: authUri,
        process: proc,
        exitFuture: exitFuture,
        outputLines: outputLines,
        subs: subs,
      );
    } catch (_) {
      for (final s in subs) {
        unawaited(s.cancel());
      }
      proc.kill(ProcessSignal.sigterm);
      rethrow;
    }
  }

  /// Submits a pasted callback URL or authorization code to `<tool> auth login`'s
  /// stdin prompt when Android blocks automatic loopback redirection.
  void submitManualCallback(String rawInput) {
    final trimmed = rawInput.replaceAll(RegExp(r'[\r\n]+'), '').trim();
    if (trimmed.isEmpty) {
      throw const McpOAuthException('请粘贴完整的回调链接或授权码。');
    }
    if (_closed) return;
    try {
      _process.stdin.writeln(trimmed);
      unawaited(_process.stdin.flush().catchError((_) {}));
    } catch (e) {
      throw McpOAuthException('提交回调链接失败：$e');
    }
  }

  /// Waits for `<tool> auth login` to receive the loopback callback (or pasted
  /// code), exchange tokens, save `token.json`, and exit 0.
  Future<CliPluginTokenStatus> waitForCompletion({
    Duration timeout = const Duration(minutes: 5),
  }) async {
    try {
      final code = await _exitFuture.timeout(
        timeout,
        onTimeout: () {
          throw const McpOAuthException('等待浏览器完成 Google 授权超时，请重新点击登录。');
        },
      );
      if (code != 0) {
        final summary = _summarizeCliOutput(_outputLines);
        throw McpOAuthException(
          summary.isNotEmpty
              ? '${launcher.toolName} 授权失败（退出码 $code）：$summary'
              : '${launcher.toolName} 授权失败（退出码 $code）',
        );
      }
      final status = await readCliPluginTokenStatus(
        homePath: homePath,
        pluginDirName: launcher.pluginDirName,
      );
      if (!status.authenticated) {
        return CliPluginTokenStatus(
          authenticated: true,
          tokenFilePath: status.tokenFilePath,
          email: status.email,
          expiry: status.expiry,
          hasRefreshToken: status.hasRefreshToken,
        );
      }
      return status;
    } finally {
      await _cleanup(killProcess: true);
    }
  }

  Future<void> cancel() async {
    await _cleanup(killProcess: true);
  }

  Future<void> _cleanup({required bool killProcess}) async {
    if (_closed) return;
    _closed = true;
    for (final s in _subs) {
      unawaited(s.cancel());
    }
    _subs.clear();
    if (killProcess) {
      try {
        _process.stdin.close();
      } catch (_) {}
      _process.kill(ProcessSignal.sigterm);
    }
  }
}

/// Extracts an OAuth2 authorization URL printed by CLI tools like `gdrive auth login`.
Uri? extractOAuthUrlFromCliLine(String line) {
  final m = RegExp(r'https://[^\s"\x27<>]+').firstMatch(line);
  if (m == null) return null;
  final raw = m.group(0)!.replaceAll(RegExp(r'[.,;)\]]+$'), '');
  final uri = Uri.tryParse(raw);
  if (uri == null || !uri.hasAuthority) return null;
  final lower = raw.toLowerCase();
  if (lower.contains('accounts.google.com') ||
      lower.contains('response_type=code') ||
      lower.contains('/oauth') ||
      lower.contains('/authorize')) {
    return uri;
  }
  return null;
}

class _CliProcessSpec {
  const _CliProcessSpec({
    required this.executable,
    required this.args,
    this.workingDirectory,
    this.environment,
  });

  final String executable;
  final List<String> args;
  final String? workingDirectory;
  final Map<String, String>? environment;
}

Future<_CliProcessSpec> _buildCliProcessSpec({
  required PluginCliLauncherInfo launcher,
  required RuntimeStatus runtime,
  required String home,
}) async {
  try {
    await Directory('$home/.cache/tmp').create(recursive: true);
    await Directory('$home/workspace').create(recursive: true);
  } catch (_) {}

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

  final loginArgs = launcher.authLoginArgs();
  final useAppine = runtime.executionMode == 'appine' &&
      runtime.appineInstalled &&
      (runtime.appineBinPath?.isNotEmpty ?? false) &&
      (runtime.appineStorePath?.isNotEmpty ?? false);

  if (useAppine) {
    final guestScript = launcher.guestScriptPath(home);
    final guestBin = launcher.guestBinaryPath(home);
    final shCmd = guestBin.isNotEmpty
        ? 'bin="\$1"; script="\$2"; shift 2; chmod +x "\$bin" 2>/dev/null || true; exec /bin/sh "\$script" "\$@"'
        : 'script="\$1"; shift 1; exec /bin/sh "\$script" "\$@"';
    final guestArgs = guestBin.isNotEmpty
        ? ['/bin/sh', '-c', shCmd, '_', guestBin, guestScript, ...loginArgs]
        : ['/bin/sh', '-c', shCmd, '_', guestScript, ...loginArgs];

    final args = <String>[
      '--tier',
      '1',
      '--no-pty',
      '--rootfs',
      runtime.appineStorePath!,
      '--bind',
      '$home:/root',
      '--bind',
      '$home:$home',
      '--workdir',
      '/root/workspace',
      '--env',
      'HOME=/root',
      '--env',
      'USER=root',
      '--env',
      'TERM=xterm-256color',
      '--env',
      'LANG=C.UTF-8',
      '--env',
      'SHELL=/bin/bash',
      '--env',
      'TMPDIR=/root/.cache/tmp',
      '--env',
      'XDG_CONFIG_HOME=/root/.config',
      '--env',
      'XDG_CACHE_HOME=/root/.cache',
      '--env',
      'XDG_DATA_HOME=/root/.local/share',
      '--env',
      'ANTIGRAVITY_APP_DATA_DIR=/root/.gemini/antigravity-cli',
      '--env',
      'NO_BROWSER=1',
      '--env',
      'NO_COLOR=1',
      '--env',
      'NO_PROXY=127.0.0.1,localhost,::1',
      '--env',
      'no_proxy=127.0.0.1,localhost,::1',
      '--env',
      'PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:/root/.local/bin:/root/.gemini/antigravity-cli/bin:/root/.gemini/antigravity/bin',
      '--env',
      'SSL_CERT_FILE=/etc/ssl/certs/ca-certificates.crt',
      for (final p in proxyEntries) ...['--env', p],
      '--',
      ...guestArgs,
    ];
    return _CliProcessSpec(executable: runtime.appineBinPath!, args: args);
  }

  final useProot = runtime.executionMode == 'proot' &&
      runtime.prootInstalled &&
      (runtime.prootBinPath?.isNotEmpty ?? false) &&
      (runtime.prootRootfsPath?.isNotEmpty ?? false);

  if (useProot) {
    final rootfs = runtime.prootRootfsPath!;
    final l2sDir = '$rootfs/.l2s';
    final prootTmp = '$home/.cache/proot-tmp';
    for (final dir in [l2sDir, prootTmp]) {
      try {
        await Directory(dir).create(recursive: true);
      } catch (_) {}
    }
    final hasCaBundle =
        await File('$rootfs/etc/ssl/certs/ca-certificates.crt').exists();
    final guestScript = launcher.guestScriptPath(home);
    final guestBin = launcher.guestBinaryPath(home);
    final shCmd = guestBin.isNotEmpty
        ? 'bin="\$1"; script="\$2"; shift 2; chmod +x "\$bin" 2>/dev/null || true; exec /bin/sh "\$script" "\$@"'
        : 'script="\$1"; shift 1; exec /bin/sh "\$script" "\$@"';
    final guestArgs = guestBin.isNotEmpty
        ? ['/bin/sh', '-c', shCmd, '_', guestBin, guestScript, ...loginArgs]
        : ['/bin/sh', '-c', shCmd, '_', guestScript, ...loginArgs];

    final args = <String>[
      '--link2symlink',
      '-0',
      '-r',
      rootfs,
      '-w',
      '/root/workspace',
      '-b',
      '/dev',
      '-b',
      '/proc',
      '-b',
      '/sys',
      '-b',
      '$home:/root',
      '-b',
      '$home:$home',
      '/usr/bin/env',
      '-i',
      'HOME=/root',
      'USER=root',
      'TERM=xterm-256color',
      'LANG=C.UTF-8',
      'SHELL=/bin/sh',
      'TMPDIR=/root/.cache/tmp',
      'XDG_CONFIG_HOME=/root/.config',
      'XDG_CACHE_HOME=/root/.cache',
      'XDG_DATA_HOME=/root/.local/share',
      'ANTIGRAVITY_APP_DATA_DIR=/root/.gemini/antigravity-cli',
      'NO_BROWSER=1',
      'NO_COLOR=1',
      'NO_PROXY=127.0.0.1,localhost,::1',
      'no_proxy=127.0.0.1,localhost,::1',
      'PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:/root/.local/bin:/root/.gemini/antigravity-cli/bin:/root/.gemini/antigravity/bin',
      if (hasCaBundle) 'SSL_CERT_FILE=/etc/ssl/certs/ca-certificates.crt',
      ...proxyEntries,
      ...guestArgs,
    ];
    final hostEnv = <String, String>{
      'PROOT_TMP_DIR': prootTmp,
      'PROOT_L2S_DIR': l2sDir,
      if (runtime.prootLoaderPath != null)
        'PROOT_LOADER': runtime.prootLoaderPath!,
      if (runtime.prootLoader32Path != null)
        'PROOT_LOADER_32': runtime.prootLoader32Path!,
      if (runtime.prootLibPath != null)
        'LD_LIBRARY_PATH': runtime.prootLibPath!,
    };
    return _CliProcessSpec(
      executable: runtime.prootBinPath!,
      args: args,
      environment: hostEnv,
    );
  }

  // Direct execution (Native Android or Linux host / unit tests)
  final shellBin = await File('/system/bin/sh').exists()
      ? '/system/bin/sh'
      : '/bin/sh';
  final sysPath =
      Platform.environment['PATH'] ?? '/usr/bin:/bin:/system/bin:/system/xbin';
  final env = <String, String>{
    ...Platform.environment,
    'HOME': home,
    'TMPDIR': '$home/.cache/tmp',
    'XDG_CONFIG_HOME': '$home/.config',
    'XDG_CACHE_HOME': '$home/.cache',
    'XDG_DATA_HOME': '$home/.local/share',
    'ANTIGRAVITY_APP_DATA_DIR': '$home/.gemini/antigravity-cli',
    'NO_BROWSER': '1',
    'NO_COLOR': '1',
    'NO_PROXY': '127.0.0.1,localhost,::1',
    'no_proxy': '127.0.0.1,localhost,::1',
    'PATH': '$home/.gemini/antigravity-cli/bin:$home/.gemini/antigravity/bin:$sysPath',
  };
  return _CliProcessSpec(
    executable: shellBin,
    args: [launcher.scriptPath, ...loginArgs],
    workingDirectory: '$home/workspace',
    environment: env,
  );
}

Future<void> _ensureDualShimSymlinks({
  required PluginCliLauncherInfo launcher,
  required String homePath,
}) async {
  final cleanHome = _trimTrailingSlash(homePath);
  if (cleanHome.isEmpty) return;
  final geminiPrefix = '$cleanHome/.gemini/';
  final target = launcher.scriptPath.startsWith(geminiPrefix)
      ? '../../${launcher.scriptPath.substring(geminiPrefix.length)}'
      : launcher.scriptPath;
  for (final shimPath in [
    launcher.shimPathForHome(cleanHome),
    launcher.legacyShimPathForHome(cleanHome),
  ]) {
    if (shimPath.isEmpty) continue;
    try {
      final link = Link(shimPath);
      await link.parent.create(recursive: true);
      final entityType = await FileSystemEntity.type(
        shimPath,
        followLinks: false,
      );
      if (entityType == FileSystemEntityType.link) {
        final existingTarget = await link.target();
        if (existingTarget == target) continue;
        await link.delete();
      } else if (entityType != FileSystemEntityType.notFound) {
        continue;
      }
      await link.create(target);
    } catch (_) {}
  }
}

Future<void> _mirrorLegacyBinarySymlink({
  required String pluginDirName,
  required String binaryFileName,
  required String legacyPath,
}) async {
  if (legacyPath.isEmpty) return;
  final relTarget =
      '../../../../antigravity-cli/plugin_data/$pluginDirName/bin/$binaryFileName';
  try {
    final link = Link(legacyPath);
    await link.parent.create(recursive: true);
    final entityType = await FileSystemEntity.type(
      legacyPath,
      followLinks: false,
    );
    if (entityType == FileSystemEntityType.link) {
      if (await link.target() == relTarget) return;
      await link.delete();
    } else if (entityType == FileSystemEntityType.file) {
      await File(legacyPath).delete();
    }
    await link.create(relTarget);
  } catch (_) {}
}

Future<void> _chmodExecutableBestEffort(String path) async {
  if (path.trim().isEmpty) return;
  for (final bin in const ['/system/bin/chmod', '/bin/chmod', 'chmod']) {
    try {
      final res = await Process.run(bin, ['755', path]);
      if (res.exitCode == 0) return;
    } catch (_) {}
  }
}

String _summarizeCliOutput(List<String> lines) {
  final useful = lines
      .where(
        (l) =>
            !l.startsWith('Please open') &&
            !l.startsWith('Waiting for browser') &&
            !l.startsWith('(If your browser'),
      )
      .toList();
  if (useful.isEmpty) return '';
  final err = useful.lastWhere(
    (l) =>
        l.toLowerCase().contains('error') ||
        l.toLowerCase().contains('failed') ||
        l.toLowerCase().contains('denied') ||
        l.toLowerCase().contains('not found'),
    orElse: () => useful.last,
  );
  return err.length > 200 ? '${err.substring(0, 200)}…' : err;
}

String _trimTrailingSlash(String raw) =>
    raw.trim().replaceAll(RegExp(r'/+$'), '');

String _shellQuote(String s) => "'${s.replaceAll("'", r"'\''")}'";
