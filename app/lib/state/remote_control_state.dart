import 'dart:async';

import 'package:agy_remote/agy_remote.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:url_launcher/url_launcher.dart';

import '../runtime/runtime_models.dart';
import 'connection_state.dart';
import 'hosts_state.dart';
import 'runtime_state.dart';
import 'sessions_state.dart';
import 'settings_state.dart';

/// Official Antigravity web workspace URL for Remote Control sessions.
const kAntigravityWebUrl = 'https://antigravity.google.com';

typedef WebUrlLauncher = Future<bool> Function(Uri uri, {bool external});

Future<bool> _defaultWebUrlLauncher(Uri uri, {bool external = false}) async {
  if (!external) {
    try {
      final opened = await launchUrl(uri, mode: LaunchMode.inAppBrowserView);
      if (opened) return true;
    } catch (_) {
      // Fall through to external browser if no Custom Tabs handler is available.
    }
  }
  try {
    return await launchUrl(uri, mode: LaunchMode.externalApplication);
  } catch (_) {
    return false;
  }
}

final webUrlLauncherProvider = Provider<WebUrlLauncher>(
  (ref) => _defaultWebUrlLauncher,
);

/// Pure helper extracting a direct `/r/<instance-id>` handoff link (preferred) or
/// root Antigravity web URL from CLI stdout/stderr/log text.
String? extractAntigravityWebUrl(String raw) {
  if (raw.isEmpty) return null;
  final cleaned = raw.replaceAll(RegExp(r'\x1B\[[;\d]*[ -/]*[@-~]'), '');
  final direct = RegExp(
    r'https://antigravity\.google\.com/r/[^\s"' "'" r'<>`]+',
  ).firstMatch(cleaned);
  if (direct != null) {
    return direct.group(0)!.replaceFirst(RegExp(r'[.,;)\]}]+$'), '');
  }
  final any = RegExp(
    r'https://antigravity\.google\.com(?:/[^\s"' "'" r'<>`]*)?',
  ).firstMatch(cleaned);
  if (any != null) {
    return any.group(0)!.replaceFirst(RegExp(r'[.,;)\]}]+$'), '');
  }
  return null;
}

/// Pure helper mapping known Antigravity CLI Remote Control error text into concise guidance.
String? detectRemoteControlCliError(String raw) {
  if (raw.trim().isEmpty) return null;
  final lower = raw
      .replaceAll(RegExp(r'\x1B\[[;\d]*[ -/]*[@-~]'), '')
      .toLowerCase();
  if (lower.contains('not signed in') ||
      lower.contains('not logged into antigravity') ||
      lower.contains('you are not logged in') ||
      lower.contains('no oauth token')) {
    return '尚未登录 Google 账号，请先完成 agy Google 账号登录后再启用网页版。';
  }
  if (lower.contains('remotecontrolenabled value: false') ||
      lower.contains('remote-control-setting-enabled') ||
      lower.contains('staying disconnected') ||
      lower.contains('not enabled for the account') ||
      lower.contains('remote control is not enabled') ||
      lower.contains('remote control is disabled')) {
    return '当前 Google 账号暂未开通 Antigravity Remote Control 权限（部分企业/Workspace 账号默认关闭）。';
  }
  if (lower.contains('gemini_api_key') &&
      (lower.contains('not supported') ||
          lower.contains('unsupported') ||
          lower.contains('cannot'))) {
    return 'Remote Control 仅支持 Google 账号登录，不支持仅 API Key 模式。';
  }
  if (lower.contains('unknown command') && lower.contains('remote-control')) {
    return '当前主机上的 agy CLI 版本暂不支持 remote-control，请先升级 agy CLI。';
  }
  return null;
}

/// Parses `agy remote-control status` (plus fallback daemon marker) output on SSH hosts.
bool parseSshRemoteControlRunning(SshCommandOutput out) {
  final combined = '${out.stdout}\n${out.stderr}';
  if (combined.contains('AGY_GO_RC_FALLBACK_RUNNING')) return true;
  final lower = combined.toLowerCase();
  if (lower.contains('not running') ||
      lower.contains('inactive') ||
      lower.contains('stopped') ||
      lower.contains('not installed') ||
      lower.contains('not signed in')) {
    return false;
  }
  if (out.exitCode == 0 &&
      (lower.contains('running') ||
          lower.contains('active') ||
          lower.contains('connected') ||
          lower.contains('online') ||
          extractAntigravityWebUrl(combined) != null)) {
    return true;
  }
  return false;
}

/// Parses `Instance name: <name>` or `Hostname: <name>` from `agy remote-control status` output.
String? extractRemoteControlDeviceName(String raw) {
  if (raw.isEmpty) return null;
  final cleaned = raw.replaceAll(RegExp(r'\x1B\[[;\d]*[ -/]*[@-~]'), '');
  final match = RegExp(
    r'(?:instance\s+name|hostname)\s*[:=]\s*"?([A-Za-z0-9][A-Za-z0-9._-]{1,62})"?',
    caseSensitive: false,
  ).firstMatch(cleaned);
  final candidate = match?.group(1)?.trim();
  if (candidate == null ||
      candidate.isEmpty ||
      candidate.toLowerCase() == 'localhost') {
    return null;
  }
  return candidate;
}

class RemoteControlState {
  const RemoteControlState({
    this.phase = RemoteControlPhase.stopped,
    this.confirmed = false,
    this.deviceName,
    this.url,
    this.error,
    this.warning,
    this.logs = const [],
    this.isLocal = true,
    this.hostLabel = '本机引擎',
    this.usedFallbackDaemon = false,
    this.checking = false,
  });

  final RemoteControlPhase phase;
  final bool confirmed;
  final String? deviceName;
  final String? url;
  final String? error;
  final String? warning;
  final List<String> logs;
  final bool isLocal;
  final String hostLabel;
  final bool usedFallbackDaemon;
  final bool checking;

  bool get isRunning => phase == RemoteControlPhase.running;
  bool get isConfirmedConnected => isRunning && confirmed;
  bool get isStarting => phase == RemoteControlPhase.starting;
  String get effectiveUrl =>
      (url != null && url!.isNotEmpty) ? url! : kAntigravityWebUrl;

  RemoteControlState copyWith({
    RemoteControlPhase? phase,
    bool? confirmed,
    String? deviceName,
    bool clearDeviceName = false,
    String? url,
    bool clearUrl = false,
    String? error,
    bool clearError = false,
    String? warning,
    bool clearWarning = false,
    List<String>? logs,
    bool? isLocal,
    String? hostLabel,
    bool? usedFallbackDaemon,
    bool? checking,
  }) => RemoteControlState(
    phase: phase ?? this.phase,
    confirmed: confirmed ?? this.confirmed,
    deviceName: clearDeviceName ? null : (deviceName ?? this.deviceName),
    url: clearUrl ? null : (url ?? this.url),
    error: clearError ? null : (error ?? this.error),
    warning: clearWarning ? null : (warning ?? this.warning),
    logs: logs ?? this.logs,
    isLocal: isLocal ?? this.isLocal,
    hostLabel: hostLabel ?? this.hostLabel,
    usedFallbackDaemon: usedFallbackDaemon ?? this.usedFallbackDaemon,
    checking: checking ?? this.checking,
  );
}

class RemoteControlStartResult {
  const RemoteControlStartResult({
    required this.ok,
    this.confirmed = true,
    this.url,
    this.error,
    this.needsEngineSetup = false,
  });

  const RemoteControlStartResult.ok(String url, {bool confirmed = true})
    : this(ok: true, confirmed: confirmed, url: url);

  const RemoteControlStartResult.fail(
    String error, {
    bool needsEngineSetup = false,
  }) : this(
         ok: false,
         confirmed: false,
         error: error,
         needsEngineSetup: needsEngineSetup,
       );

  final bool ok;
  final bool confirmed;
  final String? url;
  final String? error;
  final bool needsEngineSetup;
}

class RemoteControlController extends Notifier<RemoteControlState> {
  bool _pendingRefreshOnResume = false;
  int _sshOpSeq = 0;

  @override
  RemoteControlState build() {
    final activeHost = ref.watch(hostsProvider.select((h) => h.active));
    final hostLabel = ref.watch(hostsProvider.select((h) => h.activeLabel()));
    if (activeHost.isLocal) {
      final rc = ref.watch(
        localRuntimeProvider.select(
          (s) => (
            phase: s.status.remoteControlPhase,
            confirmed: s.status.remoteControlConfirmed,
            deviceName: s.status.remoteControlDeviceName,
            url: s.status.remoteControlUrl,
            error: s.status.remoteControlError,
            warning: s.status.remoteControlWarning,
            logs: s.status.remoteControlLogs,
          ),
        ),
      );
      return RemoteControlState(
        phase: rc.phase,
        confirmed: rc.confirmed,
        deviceName: rc.deviceName,
        url: rc.url,
        error: rc.error,
        warning: rc.warning,
        logs: rc.logs,
        isLocal: true,
        hostLabel: hostLabel,
      );
    }
    return RemoteControlState(
      phase: RemoteControlPhase.stopped,
      isLocal: false,
      hostLabel: hostLabel,
    );
  }

  /// Ensures the Remote Control tunnel is active on the current host (local Android
  /// `agy remote-control serve` or remote SSH `agy remote-control start`) and returns
  /// the Antigravity Web URL when ready.
  Future<RemoteControlStartResult> ensureStarted({
    Duration timeout = const Duration(seconds: 15),
  }) async {
    final activeHost = ref.read(hostsProvider).active;
    if (activeHost.isLocal) {
      return _ensureLocalStarted(timeout: timeout);
    }
    return _ensureSshStarted(activeHost, timeout: timeout);
  }

  /// Stops and freshly restarts the Remote Control tunnel (recovers from OAuth token
  /// refresh / zombie disconnects or network switches).
  Future<RemoteControlStartResult> restart({
    Duration timeout = const Duration(seconds: 15),
  }) async {
    await stop();
    if (!ref.mounted) {
      return const RemoteControlStartResult.fail('已取消');
    }
    return ensureStarted(timeout: timeout);
  }

  Future<RemoteControlStartResult> _ensureLocalStarted({
    required Duration timeout,
  }) async {
    final settings = ref.read(settingsProvider);
    if (settings.authMode == LocalAuthMode.geminiApiKey) {
      const msg =
          'Remote Control 仅支持 Google 账号登录，请先在「本机引擎」切换为 Google 账号认证。';
      state = state.copyWith(
        phase: RemoteControlPhase.error,
        confirmed: false,
        error: msg,
      );
      return const RemoteControlStartResult.fail(msg, needsEngineSetup: true);
    }

    final status = ref.read(localRuntimeProvider).status;
    final hasInstalled = status.installedVersion != null ||
        switch (status.executionMode) {
          'droidspaces' => status.droidspacesInstalled,
          'proot' => status.prootInstalled,
          _ => status.nativeInstalled,
        };
    if (!hasInstalled) {
      const msg = '本机 Antigravity CLI 尚未安装，请先在「本机引擎」完成安装与 Google 登录。';
      state = state.copyWith(
        phase: RemoteControlPhase.error,
        confirmed: false,
        error: msg,
      );
      return const RemoteControlStartResult.fail(msg, needsEngineSetup: true);
    }

    if (status.remoteControlPhase == RemoteControlPhase.running) {
      return RemoteControlStartResult.ok(
        status.remoteControlUrl ?? kAntigravityWebUrl,
        confirmed: status.remoteControlConfirmed,
      );
    }

    final completer = Completer<RemoteControlStartResult>();
    final sub = ref.listen<RuntimeStatus>(
      localRuntimeProvider.select((s) => s.status),
      (_, next) {
        if (completer.isCompleted) return;
        switch (next.remoteControlPhase) {
          case RemoteControlPhase.running:
            completer.complete(
              RemoteControlStartResult.ok(
                next.remoteControlUrl ?? kAntigravityWebUrl,
                confirmed: next.remoteControlConfirmed,
              ),
            );
          case RemoteControlPhase.error:
            completer.complete(
              RemoteControlStartResult.fail(
                next.remoteControlError ?? 'Remote Control 启动失败',
                needsEngineSetup: true,
              ),
            );
          case RemoteControlPhase.stopped:
          case RemoteControlPhase.starting:
            break;
        }
      },
    );

    try {
      state = state.copyWith(
        phase: RemoteControlPhase.starting,
        confirmed: false,
        clearError: true,
      );
      await ref.read(runtimeChannelProvider).startRemoteControl();

      // Re-check immediately in case status already transitioned synchronously.
      if (!ref.mounted) {
        return const RemoteControlStartResult.fail('已取消');
      }
      final current = ref.read(localRuntimeProvider).status;
      if (current.remoteControlPhase == RemoteControlPhase.running) {
        return RemoteControlStartResult.ok(
          current.remoteControlUrl ?? kAntigravityWebUrl,
          confirmed: current.remoteControlConfirmed,
        );
      }
      if (current.remoteControlPhase == RemoteControlPhase.error) {
        return RemoteControlStartResult.fail(
          current.remoteControlError ?? 'Remote Control 启动失败',
          needsEngineSetup: true,
        );
      }

      return await completer.future.timeout(
        timeout,
        onTimeout: () {
          final latest = ref.read(localRuntimeProvider).status;
          if (latest.remoteControlPhase == RemoteControlPhase.running) {
            return RemoteControlStartResult.ok(
              latest.remoteControlUrl ?? kAntigravityWebUrl,
              confirmed: latest.remoteControlConfirmed,
            );
          }
          const msg = '启动本机 Remote Control 超时，请检查网络连接或在「本机引擎」日志中查看详情。';
          return const RemoteControlStartResult.fail(msg);
        },
      );
    } finally {
      sub.close();
    }
  }

  Future<RemoteControlStartResult> _ensureSshStarted(
    HostRef expectedHost, {
    required Duration timeout,
  }) async {
    final conn = ref.read(activeConnectionProvider).value;
    final ssh = conn?.sshConnection;
    if (conn == null || conn.host != expectedHost || ssh == null) {
      const msg = 'SSH 主机尚未连接，请先等待连接就绪后再切换网页版。';
      state = state.copyWith(
        phase: RemoteControlPhase.error,
        confirmed: false,
        error: msg,
      );
      return const RemoteControlStartResult.fail(msg);
    }
    if (state.phase == RemoteControlPhase.running) {
      return RemoteControlStartResult.ok(
        state.effectiveUrl,
        confirmed: state.confirmed,
      );
    }

    final op = ++_sshOpSeq;
    state = state.copyWith(
      phase: RemoteControlPhase.starting,
      confirmed: false,
      clearError: true,
    );
    try {
      final out = await ssh.runRemoteControlCommand('start', timeout: timeout);
      if (!ref.mounted ||
          op != _sshOpSeq ||
          ref.read(hostsProvider).active != expectedHost) {
        return const RemoteControlStartResult.fail('主机已切换');
      }
      final combined = '${out.stdout}\n${out.stderr}'.trim();
      final knownErr = detectRemoteControlCliError(combined);
      if (knownErr != null) {
        state = state.copyWith(
          phase: RemoteControlPhase.error,
          confirmed: false,
          clearUrl: true,
          error: knownErr,
        );
        return RemoteControlStartResult.fail(knownErr);
      }
      if (out.exitCode != 0) {
        final detail = combined.isEmpty
            ? '远端 agy remote-control start 退出（code=${out.exitCode}）'
            : combined.split('\n').last.trim();
        state = state.copyWith(
          phase: RemoteControlPhase.error,
          confirmed: false,
          clearUrl: true,
          error: detail,
        );
        return RemoteControlStartResult.fail(detail);
      }
      final url = extractAntigravityWebUrl(combined) ?? kAntigravityWebUrl;
      final devName = extractRemoteControlDeviceName(combined);
      final fallback =
          combined.contains('AGY_GO_RC_FALLBACK_STARTED') ||
          combined.contains('AGY_GO_RC_FALLBACK_RUNNING');
      state = state.copyWith(
        phase: RemoteControlPhase.running,
        confirmed: true,
        deviceName: devName,
        url: url,
        clearError: true,
        usedFallbackDaemon: fallback,
      );
      return RemoteControlStartResult.ok(url);
    } catch (e) {
      if (!ref.mounted || op != _sshOpSeq) {
        return const RemoteControlStartResult.fail('操作已取消');
      }
      final msg = '启动远端 Remote Control 失败：$e';
      state = state.copyWith(
        phase: RemoteControlPhase.error,
        confirmed: false,
        clearUrl: true,
        error: msg,
      );
      return RemoteControlStartResult.fail(msg);
    }
  }

  /// Refreshes the active host's Remote Control status.
  Future<void> refreshStatus() async {
    final activeHost = ref.read(hostsProvider).active;
    if (activeHost.isLocal) {
      final status = await ref.read(runtimeChannelProvider).getStatus();
      if (!ref.mounted || !ref.read(hostsProvider).active.isLocal) return;
      state = state.copyWith(
        phase: status.remoteControlPhase,
        confirmed: status.remoteControlConfirmed,
        deviceName: status.remoteControlDeviceName,
        clearDeviceName: status.remoteControlDeviceName == null,
        url: status.remoteControlUrl,
        clearUrl: status.remoteControlUrl == null,
        error: status.remoteControlError,
        clearError: status.remoteControlError == null,
        warning: status.remoteControlWarning,
        clearWarning: status.remoteControlWarning == null,
        logs: status.remoteControlLogs,
      );
      return;
    }

    final conn = ref.read(activeConnectionProvider).value;
    final ssh = conn?.sshConnection;
    if (conn == null || conn.host != activeHost || ssh == null) return;
    final op = ++_sshOpSeq;
    state = state.copyWith(checking: true);
    try {
      final out = await ssh.runRemoteControlCommand(
        'status',
        timeout: const Duration(seconds: 12),
      );
      if (!ref.mounted ||
          op != _sshOpSeq ||
          ref.read(hostsProvider).active != activeHost) {
        return;
      }
      final combined = '${out.stdout}\n${out.stderr}';
      final running = parseSshRemoteControlRunning(out);
      final url = extractAntigravityWebUrl(combined);
      final devName = extractRemoteControlDeviceName(combined);
      state = state.copyWith(
        checking: false,
        phase: running ? RemoteControlPhase.running : RemoteControlPhase.stopped,
        confirmed: running,
        deviceName: devName ?? state.deviceName,
        url: running ? (url ?? state.url ?? kAntigravityWebUrl) : null,
        clearUrl: !running,
        clearError: running,
        usedFallbackDaemon: combined.contains('AGY_GO_RC_FALLBACK_RUNNING'),
      );
    } catch (_) {
      if (ref.mounted && op == _sshOpSeq) {
        state = state.copyWith(checking: false);
      }
    }
  }

  /// Stops the Remote Control tunnel on the active host.
  Future<void> stop() async {
    final activeHost = ref.read(hostsProvider).active;
    if (activeHost.isLocal) {
      await ref.read(runtimeChannelProvider).stopRemoteControl();
      if (!ref.mounted) return;
      state = state.copyWith(
        phase: RemoteControlPhase.stopped,
        confirmed: false,
        clearUrl: true,
        clearError: true,
        clearWarning: true,
      );
      return;
    }

    final conn = ref.read(activeConnectionProvider).value;
    final ssh = conn?.sshConnection;
    final op = ++_sshOpSeq;
    if (conn != null && conn.host == activeHost && ssh != null) {
      try {
        await ssh.runRemoteControlCommand(
          'stop',
          timeout: const Duration(seconds: 15),
        );
      } catch (_) {}
    }
    if (!ref.mounted || op != _sshOpSeq) return;
    state = state.copyWith(
      phase: RemoteControlPhase.stopped,
      confirmed: false,
      clearUrl: true,
      clearError: true,
      clearWarning: true,
      usedFallbackDaemon: false,
    );
  }

  /// Opens the official Antigravity Web UI via Chrome Custom Tabs (default) or external browser.
  /// Marks sessions for automatic refresh when the user returns to AGY Go.
  Future<bool> openWebUi({String? overrideUrl, bool external = false}) async {
    final raw = (overrideUrl != null && overrideUrl.isNotEmpty)
        ? overrideUrl
        : state.effectiveUrl;
    final uri = Uri.tryParse(raw) ?? Uri.parse(kAntigravityWebUrl);
    final launcher = ref.read(webUrlLauncherProvider);
    final opened = await launcher(uri, external: external);
    if (opened) {
      _pendingRefreshOnResume = true;
    }
    return opened;
  }

  /// Called by [HomeShell] on `AppLifecycleState.resumed` to sync any conversations
  /// created or updated while the user was working in the official Web UI.
  Future<void> onAppResumed() async {
    if (!_pendingRefreshOnResume) return;
    _pendingRefreshOnResume = false;
    if (!ref.mounted) return;
    await refreshStatus();
    if (!ref.mounted) return;
    if (ref.read(activeConnectionProvider).value != null) {
      await ref.read(sessionsProvider.notifier).refresh();
    }
  }
}

final remoteControlProvider =
    NotifierProvider<RemoteControlController, RemoteControlState>(
      RemoteControlController.new,
    );
