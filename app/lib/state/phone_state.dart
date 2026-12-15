import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'chat_state.dart';
import 'runtime_state.dart';

enum PhoneBackendMode {
  auto('auto', '自动优先', '优先使用 Root 特权引擎（免 Shizuku，支持后台虚拟屏与保活），不可用时依次回退 Shizuku 与无障碍'),
  root('root', 'Root 直连', '直接通过 Root (UID 0) 启动特权操控引擎与后台虚拟屏，完全无需安装或启动 Shizuku'),
  shizuku('shizuku', 'Shizuku', '通过 Shizuku 特权引擎操控屏幕与虚拟屏（免 Root 备用）'),
  accessibility('accessibility', '仅无障碍', '仅通过系统无障碍服务操控主屏幕（支持配合 Root 自动防掉线恢复）');

  const PhoneBackendMode(this.wire, this.label, this.description);

  final String wire;
  final String label;
  final String description;

  static PhoneBackendMode parse(Object? raw) => PhoneBackendMode.values.firstWhere(
    (m) => m.wire == raw,
    orElse: () => PhoneBackendMode.auto,
  );
}

enum PhoneSafetyMode {
  confirmAll('confirm_all', '逐项确认（最安全）', '每次点按、滑动、输入和打开应用前均弹窗确认'),
  confirmSensitive('confirm_sensitive', '确认修改操作', '读屏自动放行，所有点按/输入/打开应用均需确认'),
  autoNonFinancial('auto_non_financial', '自动放行非敏感操作', '普通操作自动执行；银行/支付/密码及敏感词操作强制确认');

  const PhoneSafetyMode(this.wire, this.label, this.description);

  final String wire;
  final String label;
  final String description;

  static PhoneSafetyMode parse(Object? raw) => PhoneSafetyMode.values.firstWhere(
    (m) => m.wire == raw,
    orElse: () => PhoneSafetyMode.confirmAll,
  );
}

enum PhoneAppRule {
  alwaysAsk('always_ask', '始终确认', '涉及该应用的操作强制弹出确认'),
  alwaysDeny('always_deny', '禁止操控', '彻底拒绝 AI 操控或读取该应用'),
  allowNonSensitive('allow_non_sensitive', '放行非敏感操作', '该应用常规操作免确认；支付/密码等敏感词仍强制确认');

  const PhoneAppRule(this.wire, this.label, this.description);

  final String wire;
  final String label;
  final String description;

  static PhoneAppRule? parseOrNull(Object? raw) {
    for (final r in PhoneAppRule.values) {
      if (r.wire == raw) return r;
    }
    return null;
  }
}

class PhoneVirtualDisplay {
  const PhoneVirtualDisplay({
    required this.displayId,
    required this.name,
    required this.width,
    required this.height,
    required this.densityDpi,
    this.ownedByAgy = true,
    this.previewAttached = false,
    this.foregroundPackage,
  });

  factory PhoneVirtualDisplay.fromMap(Map<Object?, Object?> raw) =>
      PhoneVirtualDisplay(
        displayId: (raw['displayId'] as num?)?.toInt() ?? -1,
        name: raw['name'] as String? ?? '虚拟屏',
        width: (raw['width'] as num?)?.toInt() ?? 1080,
        height: (raw['height'] as num?)?.toInt() ?? 2400,
        densityDpi: (raw['densityDpi'] as num?)?.toInt() ?? 420,
        ownedByAgy: raw['ownedByAgy'] == true,
        previewAttached: raw['previewAttached'] == true,
        foregroundPackage: raw['foregroundPackage'] as String?,
      );

  final int displayId;
  final String name;
  final int width;
  final int height;
  final int densityDpi;
  final bool ownedByAgy;
  final bool previewAttached;
  final String? foregroundPackage;
}

class PhoneInstalledApp {
  const PhoneInstalledApp({required this.packageName, required this.label});

  factory PhoneInstalledApp.fromMap(Map<Object?, Object?> raw) =>
      PhoneInstalledApp(
        packageName: raw['packageName'] as String? ?? '',
        label: raw['label'] as String? ?? '',
      );

  final String packageName;
  final String label;
}

class PhoneApprovalPrompt {
  const PhoneApprovalPrompt({
    required this.id,
    required this.tool,
    required this.summary,
    required this.riskLevel,
    this.foregroundPackage,
    required this.reason,
  });

  factory PhoneApprovalPrompt.fromMap(Map<Object?, Object?> raw) =>
      PhoneApprovalPrompt(
        id: raw['id'] as String? ?? '',
        tool: raw['tool'] as String? ?? '',
        summary: raw['summary'] as String? ?? '',
        riskLevel: raw['riskLevel'] as String? ?? 'normal',
        foregroundPackage: raw['foregroundPackage'] as String?,
        reason: raw['reason'] as String? ?? '',
      );

  final String id;
  final String tool;
  final String summary;
  final String riskLevel;
  final String? foregroundPackage;
  final String reason;

  bool get isHighRisk => riskLevel == 'protected' || riskLevel == 'sensitive';
}

class PhoneAuditEntry {
  const PhoneAuditEntry({
    required this.at,
    required this.tool,
    required this.summary,
    required this.outcome,
  });

  factory PhoneAuditEntry.fromMap(Map<Object?, Object?> raw) => PhoneAuditEntry(
    at: DateTime.fromMillisecondsSinceEpoch((raw['atMs'] as num?)?.toInt() ?? 0),
    tool: raw['tool'] as String? ?? '',
    summary: raw['summary'] as String? ?? '',
    outcome: raw['outcome'] as String? ?? '',
  );

  final DateTime at;
  final String tool;
  final String summary;
  final String outcome;
}

class PhoneSelfCheckReport {
  const PhoneSelfCheckReport({
    required this.ok,
    required this.mcpProbeOk,
    required this.mcpProbeDetail,
    required this.mcpConfigOk,
    required this.mcpClientConnected,
    required this.accessibilityConnected,
    required this.accessibilityEnabledInSettings,
    required this.screenReadOk,
    required this.summary,
    this.shizukuInstalled = false,
    this.shizukuRunning = false,
    this.shizukuPermissionGranted = false,
    this.shizukuServiceConnected = false,
    this.activeBackend = 'none',
    this.screenReadDetail,
    this.restrictedSettings,
    this.mcpConfigPath,
  });

  factory PhoneSelfCheckReport.fromMap(Map<Object?, Object?> raw) =>
      PhoneSelfCheckReport(
        ok: raw['ok'] == true,
        mcpProbeOk: raw['mcpProbeOk'] == true,
        mcpProbeDetail: raw['mcpProbeDetail'] as String? ?? '',
        mcpConfigOk: raw['mcpConfigOk'] == true,
        mcpClientConnected: raw['mcpClientConnected'] == true,
        accessibilityConnected: raw['accessibilityConnected'] == true,
        accessibilityEnabledInSettings:
            raw['accessibilityEnabledInSettings'] == true,
        shizukuInstalled: raw['shizukuInstalled'] == true,
        shizukuRunning: raw['shizukuRunning'] == true,
        shizukuPermissionGranted: raw['shizukuPermissionGranted'] == true,
        shizukuServiceConnected: raw['shizukuServiceConnected'] == true,
        activeBackend: raw['activeBackend'] as String? ?? 'none',
        screenReadOk: raw['screenReadOk'] == true,
        screenReadDetail: raw['screenReadDetail'] as String?,
        summary: raw['summary'] as String? ?? '',
        restrictedSettings: raw['restrictedSettings'] as String?,
        mcpConfigPath: raw['mcpConfigPath'] as String?,
      );

  final bool ok;
  final bool mcpProbeOk;
  final String mcpProbeDetail;
  final bool mcpConfigOk;
  final bool mcpClientConnected;
  final bool accessibilityConnected;
  final bool accessibilityEnabledInSettings;
  final bool shizukuInstalled;
  final bool shizukuRunning;
  final bool shizukuPermissionGranted;
  final bool shizukuServiceConnected;
  final String activeBackend;
  final bool screenReadOk;
  final String? screenReadDetail;
  final String summary;
  final String? restrictedSettings;
  final String? mcpConfigPath;
}

enum PhoneShellMode {
  original('original', '原版（关闭）', '未开启', '不开放宿主机终端；AI 仅在 Droidspaces 容器内工作，无法访问宿主机底层数据'),
  safe('safe', '进阶（安全白名单）', '终端 · 进阶', '只跑白名单内勾选的命令，默认限只读与 Download；禁止碰 /data/data、系统分区与相册写入'),
  full('full', '高危（完全 Root）', '终端 · 高危', '允许通过宿主机 su 执行任意 Root 命令（可读写应用底层数据与系统设置），全量记录留痕');

  const PhoneShellMode(this.wire, this.label, this.pillLabel, this.description);

  final String wire;
  final String label;
  final String pillLabel;
  final String description;

  static PhoneShellMode parse(Object? raw) {
    final clean = (raw as String? ?? '').trim().toLowerCase();
    return PhoneShellMode.values.firstWhere(
      (m) => m.wire == clean,
      orElse: () => PhoneShellMode.original,
    );
  }
}

class ShellCommandGroup {
  const ShellCommandGroup({
    required this.id,
    required this.title,
    required this.desc,
  });

  final String id;
  final String title;
  final String desc;

  factory ShellCommandGroup.fromMap(Map<Object?, Object?> raw) =>
      ShellCommandGroup(
        id: raw['id'] as String? ?? '',
        title: raw['title'] as String? ?? '',
        desc: raw['desc'] as String? ?? '',
      );
}

class ShellCommandEntry {
  const ShellCommandEntry({
    required this.name,
    required this.group,
    required this.desc,
  });

  final String name;
  final String group;
  final String desc;

  factory ShellCommandEntry.fromMap(Map<Object?, Object?> raw) =>
      ShellCommandEntry(
        name: raw['name'] as String? ?? '',
        group: raw['group'] as String? ?? '',
        desc: raw['desc'] as String? ?? '',
      );
}

class ShellAuditEntry {
  const ShellAuditEntry({
    required this.atMs,
    required this.mode,
    required this.command,
    required this.outcome,
    this.exitCode,
    this.note,
  });

  final int atMs;
  final PhoneShellMode mode;
  final String command;
  final String outcome;
  final int? exitCode;
  final String? note;

  factory ShellAuditEntry.fromMap(Map<Object?, Object?> raw) => ShellAuditEntry(
    atMs: (raw['atMs'] as num?)?.toInt() ?? 0,
    mode: PhoneShellMode.parse(raw['mode']),
    command: raw['command'] as String? ?? '',
    outcome: raw['outcome'] as String? ?? 'ok',
    exitCode: (raw['exitCode'] as num?)?.toInt(),
    note: raw['note'] as String?,
  );
}

class PhoneShellState {
  const PhoneShellState({
    this.mode = PhoneShellMode.original,
    this.allowed = const {},
    this.sdcardAllowed = false,
    this.sdcardPref = false,
    this.groups = const [],
    this.commands = const [],
    this.safeLockedGroups = const {'packages', 'script'},
    this.recent = const [],
  });

  final PhoneShellMode mode;
  final Set<String> allowed;
  final bool sdcardAllowed;
  final bool sdcardPref;
  final List<ShellCommandGroup> groups;
  final List<ShellCommandEntry> commands;
  final Set<String> safeLockedGroups;
  final List<ShellAuditEntry> recent;

  factory PhoneShellState.fromMap(Map<Object?, Object?> raw) {
    final allowedRaw = raw['allowed'];
    final groupsRaw = raw['groups'];
    final cmdsRaw = raw['commands'];
    final lockedRaw = raw['safeLockedGroups'];
    final recentRaw = raw['recent'];
    return PhoneShellState(
      mode: PhoneShellMode.parse(raw['mode']),
      allowed: allowedRaw is List
          ? allowedRaw.whereType<String>().toSet()
          : const {},
      sdcardAllowed: raw['sdcardAllowed'] == true,
      sdcardPref: raw['sdcardPref'] == true,
      groups: groupsRaw is List
          ? groupsRaw
                .whereType<Map<Object?, Object?>>()
                .map(ShellCommandGroup.fromMap)
                .toList()
          : const [],
      commands: cmdsRaw is List
          ? cmdsRaw
                .whereType<Map<Object?, Object?>>()
                .map(ShellCommandEntry.fromMap)
                .toList()
          : const [],
      safeLockedGroups: lockedRaw is List
          ? lockedRaw.whereType<String>().toSet()
          : const {'packages', 'script'},
      recent: recentRaw is List
          ? recentRaw
                .whereType<Map<Object?, Object?>>()
                .map(ShellAuditEntry.fromMap)
                .toList()
          : const [],
    );
  }
}

class PhoneControlState {
  const PhoneControlState({
    this.enabled = false,
    this.backendMode = PhoneBackendMode.auto,
    this.activeBackend = 'none',
    this.rootAvailable = false,
    this.rootServiceConnected = false,
    this.usingRoot = false,
    this.autoRestoreAccessibility = true,
    this.shizukuInstalled = false,
    this.shizukuRunning = false,
    this.shizukuPermissionGranted = false,
    this.shizukuServiceConnected = false,
    this.shizukuUid,
    this.virtualDisplays = const [],
    this.accessibilityConnected = false,
    this.accessibilityEnabledInSettings = false,
    this.restrictedSettings,
    this.safetyMode = PhoneSafetyMode.confirmAll,
    this.appRules = const {},
    this.mcpUrl,
    this.mcpToken,
    this.mcpClientConnected = false,
    this.mcpClientName,
    this.mcpConfigPath,
    this.pendingApprovals = const [],
    this.auditLog = const [],
    this.lastSelfCheck,
    this.isChecking = false,
    this.isCreatingDisplay = false,
    this.shell = const PhoneShellState(),
  });

  final bool enabled;
  final PhoneBackendMode backendMode;
  final String activeBackend;
  final bool rootAvailable;
  final bool rootServiceConnected;
  final bool usingRoot;
  final bool autoRestoreAccessibility;
  final bool shizukuInstalled;
  final bool shizukuRunning;
  final bool shizukuPermissionGranted;
  final bool shizukuServiceConnected;
  final int? shizukuUid;
  final List<PhoneVirtualDisplay> virtualDisplays;
  final bool accessibilityConnected;
  final bool accessibilityEnabledInSettings;
  final String? restrictedSettings;
  final PhoneSafetyMode safetyMode;
  final Map<String, PhoneAppRule> appRules;
  final String? mcpUrl;
  final String? mcpToken;
  final bool mcpClientConnected;
  final String? mcpClientName;
  final String? mcpConfigPath;
  final List<PhoneApprovalPrompt> pendingApprovals;
  final List<PhoneAuditEntry> auditLog;
  final PhoneSelfCheckReport? lastSelfCheck;
  final bool isChecking;
  final bool isCreatingDisplay;
  final PhoneShellState shell;

  bool get isMcpReady => enabled && mcpUrl != null && mcpToken != null;

  bool get shizukuReady => shizukuRunning && shizukuPermissionGranted;

  bool get privilegedReady => rootAvailable || shizukuReady;

  bool get backendReady => switch (backendMode) {
    PhoneBackendMode.root => rootAvailable,
    PhoneBackendMode.shizuku => shizukuReady,
    PhoneBackendMode.accessibility => accessibilityConnected,
    PhoneBackendMode.auto =>
      activeBackend != 'none' ||
          rootAvailable ||
          shizukuReady ||
          accessibilityConnected,
  };

  String get activeBackendLabel => switch (activeBackend) {
    'root' => 'Root 特权引擎',
    'shizuku' => 'Shizuku 特权引擎',
    'accessibility' => '无障碍服务',
    _ => switch (backendMode) {
      PhoneBackendMode.root => rootAvailable ? 'Root 特权引擎' : '未就绪',
      PhoneBackendMode.shizuku => shizukuReady ? 'Shizuku 特权引擎' : '未就绪',
      PhoneBackendMode.accessibility =>
        accessibilityConnected ? '无障碍服务' : '未就绪',
      PhoneBackendMode.auto =>
        rootAvailable
            ? 'Root 特权引擎'
            : shizukuReady
            ? 'Shizuku 特权引擎'
            : (accessibilityConnected ? '无障碍服务' : '未就绪'),
    },
  };

  /// True when Android Settings lists the service as enabled but the OS hasn't bound it.
  bool get accessibilityStuckInSettings =>
      !accessibilityConnected && accessibilityEnabledInSettings;

  /// True when Android 13+ sideload restricted settings is likely blocking the accessibility toggle.
  bool get likelyBlockedByRestrictedSettings =>
      !accessibilityConnected &&
      (restrictedSettings == 'guarded' || restrictedSettings == 'acknowledged');

  PhoneControlState copyWith({
    bool? enabled,
    PhoneBackendMode? backendMode,
    String? activeBackend,
    bool? rootAvailable,
    bool? rootServiceConnected,
    bool? usingRoot,
    bool? autoRestoreAccessibility,
    bool? shizukuInstalled,
    bool? shizukuRunning,
    bool? shizukuPermissionGranted,
    bool? shizukuServiceConnected,
    int? Function()? shizukuUid,
    List<PhoneVirtualDisplay>? virtualDisplays,
    bool? accessibilityConnected,
    bool? accessibilityEnabledInSettings,
    String? Function()? restrictedSettings,
    PhoneSafetyMode? safetyMode,
    Map<String, PhoneAppRule>? appRules,
    String? mcpUrl,
    bool clearMcp = false,
    String? mcpToken,
    bool? mcpClientConnected,
    String? Function()? mcpClientName,
    String? Function()? mcpConfigPath,
    List<PhoneApprovalPrompt>? pendingApprovals,
    List<PhoneAuditEntry>? auditLog,
    PhoneSelfCheckReport? Function()? lastSelfCheck,
    bool? isChecking,
    bool? isCreatingDisplay,
    PhoneShellState? shell,
  }) => PhoneControlState(
    enabled: enabled ?? this.enabled,
    backendMode: backendMode ?? this.backendMode,
    activeBackend: activeBackend ?? this.activeBackend,
    rootAvailable: rootAvailable ?? this.rootAvailable,
    rootServiceConnected: rootServiceConnected ?? this.rootServiceConnected,
    usingRoot: usingRoot ?? this.usingRoot,
    autoRestoreAccessibility:
        autoRestoreAccessibility ?? this.autoRestoreAccessibility,
    shizukuInstalled: shizukuInstalled ?? this.shizukuInstalled,
    shizukuRunning: shizukuRunning ?? this.shizukuRunning,
    shizukuPermissionGranted:
        shizukuPermissionGranted ?? this.shizukuPermissionGranted,
    shizukuServiceConnected:
        shizukuServiceConnected ?? this.shizukuServiceConnected,
    shizukuUid: shizukuUid != null ? shizukuUid() : this.shizukuUid,
    virtualDisplays: virtualDisplays ?? this.virtualDisplays,
    accessibilityConnected:
        accessibilityConnected ?? this.accessibilityConnected,
    accessibilityEnabledInSettings:
        accessibilityEnabledInSettings ?? this.accessibilityEnabledInSettings,
    restrictedSettings: restrictedSettings != null
        ? restrictedSettings()
        : this.restrictedSettings,
    safetyMode: safetyMode ?? this.safetyMode,
    appRules: appRules ?? this.appRules,
    mcpUrl: clearMcp ? null : (mcpUrl ?? this.mcpUrl),
    mcpToken: clearMcp ? null : (mcpToken ?? this.mcpToken),
    mcpClientConnected: clearMcp
        ? false
        : (mcpClientConnected ?? this.mcpClientConnected),
    mcpClientName: clearMcp
        ? null
        : (mcpClientName != null ? mcpClientName() : this.mcpClientName),
    mcpConfigPath: mcpConfigPath != null ? mcpConfigPath() : this.mcpConfigPath,
    pendingApprovals: pendingApprovals ?? this.pendingApprovals,
    auditLog: auditLog ?? this.auditLog,
    lastSelfCheck: lastSelfCheck != null ? lastSelfCheck() : this.lastSelfCheck,
    isChecking: isChecking ?? this.isChecking,
    isCreatingDisplay: isCreatingDisplay ?? this.isCreatingDisplay,
    shell: shell ?? this.shell,
  );
}

class PhoneControlController extends Notifier<PhoneControlState> {
  static const _methods = MethodChannel('agy/phone');
  static const _events = EventChannel('agy/phone/events');
  StreamSubscription<Object?>? _sub;

  @override
  PhoneControlState build() {
    try {
      _sub = _events.receiveBroadcastStream().listen(
        _onEvent,
        onError: (_) {},
      );
    } catch (_) {
      // Non-Android / unit test environment.
    }
    ref.onDispose(() => unawaited(_sub?.cancel()));
    unawaited(refresh());
    return const PhoneControlState();
  }

  Future<void> refresh() async {
    try {
      final raw = await _methods.invokeMethod<Map<Object?, Object?>>('getStatus');
      final rawAudit = await _methods.invokeMethod<List<Object?>>('getAuditLog');
      if (!ref.mounted) return;
      if (raw != null) _applyStatusMap(raw);
      if (rawAudit != null) {
        final entries = rawAudit
            .whereType<Map<Object?, Object?>>()
            .map(PhoneAuditEntry.fromMap)
            .toList()
            .reversed
            .toList();
        state = state.copyWith(auditLog: entries);
      }
    } on MissingPluginException {
      // Non-Android environment.
    }
  }

  Future<void> setEnabled(bool enabled) async {
    try {
      final raw = await _methods.invokeMethod<Map<Object?, Object?>>(
        'setEnabled',
        {'enabled': enabled},
      );
      if (raw != null && ref.mounted) {
        _applyStatusMap(raw);
      }
    } on MissingPluginException {
      state = state.copyWith(enabled: enabled);
    }

    if (!ref.mounted) return;
    // When toggling Phone Control while the local engine is running and idle,
    // restart `agy acp` seamlessly so it reloads `~/.gemini/config/mcp_config.json`
    // and connects to `phone` MCP immediately without requiring manual restart.
    final rt = ref.read(localRuntimeProvider).status;
    final hasActiveChat = ref.read(chatProvider).hasAnyRunningSession;
    if (rt.isRunning && !hasActiveChat) {
      unawaited(ref.read(localRuntimeProvider.notifier).restart());
    }
  }

  Future<void> setBackendMode(PhoneBackendMode mode) async {
    try {
      final raw = await _methods.invokeMethod<Map<Object?, Object?>>(
        'setBackendMode',
        {'mode': mode.wire},
      );
      if (raw != null && ref.mounted) _applyStatusMap(raw);
    } on MissingPluginException {
      state = state.copyWith(backendMode: mode);
    }
  }

  Future<void> setSafetyMode(PhoneSafetyMode mode) async {
    try {
      final raw = await _methods.invokeMethod<Map<Object?, Object?>>(
        'setSafetyMode',
        {'mode': mode.wire},
      );
      if (raw != null && ref.mounted) _applyStatusMap(raw);
    } on MissingPluginException {
      state = state.copyWith(safetyMode: mode);
    }
  }

  Future<bool> setShellMode(PhoneShellMode mode) async {
    try {
      final raw = await _methods.invokeMethod<Map<Object?, Object?>>(
        'setShellMode',
        {'mode': mode.wire},
      );
      if (raw != null && ref.mounted) _applyStatusMap(raw);
      return true;
    } on MissingPluginException {
      state = state.copyWith(
        shell: PhoneShellState(
          mode: mode,
          allowed: state.shell.allowed,
          sdcardAllowed: mode == PhoneShellMode.full || state.shell.sdcardPref,
          sdcardPref: state.shell.sdcardPref,
          groups: state.shell.groups,
          commands: state.shell.commands,
          safeLockedGroups: state.shell.safeLockedGroups,
          recent: state.shell.recent,
        ),
      );
      return true;
    } catch (_) {
      return false;
    }
  }

  Future<void> setShellAllowedCommands(List<String> commands) async {
    try {
      final raw = await _methods.invokeMethod<Map<Object?, Object?>>(
        'setShellAllowedCommands',
        {'commands': commands},
      );
      if (raw != null && ref.mounted) _applyStatusMap(raw);
    } on MissingPluginException {
      state = state.copyWith(
        shell: PhoneShellState(
          mode: state.shell.mode,
          allowed: commands.toSet(),
          sdcardAllowed: state.shell.sdcardAllowed,
          sdcardPref: state.shell.sdcardPref,
          groups: state.shell.groups,
          commands: state.shell.commands,
          safeLockedGroups: state.shell.safeLockedGroups,
          recent: state.shell.recent,
        ),
      );
    }
  }

  Future<void> setShellSdcardAllowed(bool allowed) async {
    try {
      final raw = await _methods.invokeMethod<Map<Object?, Object?>>(
        'setShellSdcardAllowed',
        {'allowed': allowed},
      );
      if (raw != null && ref.mounted) _applyStatusMap(raw);
    } on MissingPluginException {
      state = state.copyWith(
        shell: PhoneShellState(
          mode: state.shell.mode,
          allowed: state.shell.allowed,
          sdcardAllowed:
              state.shell.mode == PhoneShellMode.full || allowed,
          sdcardPref: allowed,
          groups: state.shell.groups,
          commands: state.shell.commands,
          safeLockedGroups: state.shell.safeLockedGroups,
          recent: state.shell.recent,
        ),
      );
    }
  }

  Future<void> clearShellHistory() async {
    try {
      final raw = await _methods.invokeMethod<Map<Object?, Object?>>(
        'clearShellHistory',
      );
      if (raw != null && ref.mounted) _applyStatusMap(raw);
    } on MissingPluginException {
      // Non-Android / unit test environment.
    }
  }

  Future<bool> requestShizukuPermission() async {
    try {
      final ok =
          await _methods.invokeMethod<bool>('requestShizukuPermission') ?? false;
      await refresh();
      return ok;
    } on MissingPluginException {
      return false;
    }
  }

  Future<bool> openShizukuApp() async {
    try {
      return await _methods.invokeMethod<bool>('openShizukuApp') ?? false;
    } on MissingPluginException {
      return false;
    }
  }

  Future<({bool ok, String message})> connectRootPrivileged() async {
    try {
      final raw = await _methods.invokeMethod<Map<Object?, Object?>>(
        'connectRootPrivileged',
      );
      await refresh();
      return (
        ok: raw?['ok'] == true,
        message: raw?['message'] as String? ?? '已尝试连接 Root 特权引擎',
      );
    } on MissingPluginException {
      return (ok: false, message: '当前平台不支持 Root 引擎');
    }
  }

  Future<void> setAutoRestoreAccessibility(bool enabled) async {
    try {
      final raw = await _methods.invokeMethod<Map<Object?, Object?>>(
        'setAutoRestoreAccessibility',
        {'enabled': enabled},
      );
      if (raw != null && ref.mounted) _applyStatusMap(raw);
    } on MissingPluginException {
      state = state.copyWith(autoRestoreAccessibility: enabled);
    }
  }

  Future<({bool ok, String message})> restoreAccessibilityNow() async {
    try {
      final raw = await _methods.invokeMethod<Map<Object?, Object?>>(
        'restoreAccessibilityNow',
      );
      await refresh();
      return (
        ok: raw?['ok'] == true,
        message: raw?['message'] as String? ?? '已尝试恢复无障碍服务',
      );
    } on MissingPluginException {
      return (ok: false, message: '当前平台不支持 Root 恢复无障碍');
    }
  }

  Future<({bool ok, String message})> grantAllPermissionsWithRoot() async {
    try {
      final raw = await _methods.invokeMethod<Map<Object?, Object?>>(
        'grantAllPermissionsWithRoot',
      );
      await refresh();
      return (
        ok: raw?['ok'] == true,
        message: raw?['message'] as String? ?? '已完成 Root 静默授权',
      );
    } on MissingPluginException {
      return (ok: false, message: '当前平台不支持 Root 授权');
    }
  }

  Future<List<PhoneVirtualDisplay>> listDisplays() async {
    try {
      final raw = await _methods.invokeMethod<List<Object?>>('listDisplays');
      if (raw == null) return const [];
      final displays = raw
          .whereType<Map<Object?, Object?>>()
          .map(PhoneVirtualDisplay.fromMap)
          .where((d) => d.displayId >= 0)
          .toList();
      if (ref.mounted) {
        state = state.copyWith(
          virtualDisplays: displays.where((d) => d.ownedByAgy).toList(),
        );
      }
      return displays;
    } on MissingPluginException {
      return const [];
    }
  }

  String? lastDisplayError;

  Future<PhoneVirtualDisplay?> createVirtualDisplay({
    String? name,
    int width = 0,
    int height = 0,
    int densityDpi = 0,
  }) async {
    lastDisplayError = null;
    state = state.copyWith(isCreatingDisplay: true);
    try {
      final raw = await _methods.invokeMethod<Map<Object?, Object?>>(
        'createVirtualDisplay',
        {
          if (name != null && name.isNotEmpty) 'name': name,
          'width': width,
          'height': height,
          'densityDpi': densityDpi,
        },
      );
      if (!ref.mounted) return null;
      state = state.copyWith(isCreatingDisplay: false);
      if (raw != null && raw['ok'] == true) {
        final dispRaw = raw['display'];
        await refresh();
        if (dispRaw is Map<Object?, Object?>) {
          return PhoneVirtualDisplay.fromMap(dispRaw);
        }
      }
      lastDisplayError = raw?['error'] as String?;
      return null;
    } on MissingPluginException {
      if (ref.mounted) state = state.copyWith(isCreatingDisplay: false);
      lastDisplayError = '当前平台不支持 Android 虚拟屏';
      return null;
    } catch (e) {
      if (ref.mounted) state = state.copyWith(isCreatingDisplay: false);
      lastDisplayError = '$e';
      return null;
    }
  }

  Future<bool> releaseDisplay(int displayId) async {
    try {
      final ok =
          await _methods.invokeMethod<bool>('releaseDisplay', {
            'displayId': displayId,
          }) ??
          false;
      await refresh();
      return ok;
    } on MissingPluginException {
      return false;
    }
  }

  /// Creates and attaches a Flutter GPU [Texture] backed by Android
  /// `SurfaceProducer` directly to a Shizuku virtual display so the full
  /// `width × height` frame scales cleanly without cropping.
  Future<int?> attachDisplayPreview(
    int displayId, {
    required int width,
    required int height,
  }) async {
    try {
      final raw = await _methods.invokeMethod<Map<Object?, Object?>>(
        'attachDisplayPreview',
        {
          'displayId': displayId,
          'width': width,
          'height': height,
        },
      );
      final id = (raw?['textureId'] as num?)?.toInt();
      return (id != null && id >= 0) ? id : null;
    } on MissingPluginException {
      return null;
    } catch (_) {
      return null;
    }
  }

  Future<void> detachDisplayPreview(int textureId) async {
    try {
      await _methods.invokeMethod<bool>('detachDisplayPreview', {
        'textureId': textureId,
      });
    } on MissingPluginException {
      // Non-Android environment.
    } catch (_) {
      // Ignore detach errors during teardown.
    }
  }

  Future<void> injectDisplayTouch({
    required int displayId,
    required double x,
    required double y,
    required int action,
  }) async {
    try {
      await _methods.invokeMethod<bool>('injectDisplayTouch', {
        'displayId': displayId,
        'x': x,
        'y': y,
        'action': action,
      });
    } on MissingPluginException {
      // Non-Android environment.
    } catch (_) {
      // Ignore transient touch injection errors.
    }
  }

  Future<({bool ok, String? packageName, String? label})> launchAppOnDisplay(
    String query,
    int displayId,
  ) async {
    try {
      final raw = await _methods.invokeMethod<Map<Object?, Object?>>(
        'launchAppOnDisplay',
        {'query': query, 'displayId': displayId},
      );
      return (
        ok: raw?['ok'] == true,
        packageName: raw?['packageName'] as String?,
        label: raw?['label'] as String?,
      );
    } on MissingPluginException {
      return (ok: false, packageName: null, label: null);
    }
  }

  Future<bool> pressKeyOnDisplay(int displayId, String key) async {
    try {
      return await _methods.invokeMethod<bool>('pressKeyOnDisplay', {
            'displayId': displayId,
            'key': key,
          }) ??
          false;
    } on MissingPluginException {
      return false;
    }
  }

  Future<bool> inputTextOnDisplay(
    int displayId,
    String text, {
    bool clear = false,
  }) async {
    try {
      return await _methods.invokeMethod<bool>('inputTextOnDisplay', {
            'displayId': displayId,
            'text': text,
            'clear': clear,
          }) ??
          false;
    } on MissingPluginException {
      return false;
    }
  }

  Future<List<PhoneInstalledApp>> listInstalledApps() async {
    try {
      final raw = await _methods.invokeMethod<List<Object?>>(
        'listInstalledApps',
      );
      if (raw == null) return const [];
      return raw
          .whereType<Map<Object?, Object?>>()
          .map(PhoneInstalledApp.fromMap)
          .where((a) => a.packageName.isNotEmpty)
          .toList();
    } on MissingPluginException {
      return const [];
    }
  }

  Future<void> resolveApproval(String id, {required bool approved}) async {
    state = state.copyWith(
      pendingApprovals: state.pendingApprovals.where((p) => p.id != id).toList(),
    );
    try {
      await _methods.invokeMethod<bool>('resolveApproval', {
        'id': id,
        'approved': approved,
      });
    } on MissingPluginException {
      // Non-Android environment.
    }
  }

  Future<void> emergencyStop() async {
    state = state.copyWith(
      enabled: false,
      clearMcp: true,
      virtualDisplays: const [],
      pendingApprovals: const [],
    );
    try {
      await _methods.invokeMethod<void>('emergencyStop');
    } on MissingPluginException {
      // Non-Android environment.
    }
  }

  Future<void> openAccessibilitySettings() async {
    try {
      await _methods.invokeMethod<void>('openAccessibilitySettings');
    } on MissingPluginException {
      // Non-Android environment.
    }
  }

  Future<void> openAppDetails() async {
    try {
      await _methods.invokeMethod<void>('openAppDetails');
    } on MissingPluginException {
      // Non-Android environment.
    }
  }

  Future<PhoneSelfCheckReport?> runSelfCheck() async {
    state = state.copyWith(isChecking: true);
    try {
      final raw = await _methods.invokeMethod<Map<Object?, Object?>>(
        'runSelfCheck',
      );
      if (!ref.mounted) return null;
      if (raw != null) {
        final report = PhoneSelfCheckReport.fromMap(raw);
        state = state.copyWith(
          isChecking: false,
          lastSelfCheck: () => report,
          accessibilityConnected: report.accessibilityConnected,
          accessibilityEnabledInSettings: report.accessibilityEnabledInSettings,
          shizukuInstalled: report.shizukuInstalled,
          shizukuRunning: report.shizukuRunning,
          shizukuPermissionGranted: report.shizukuPermissionGranted,
          shizukuServiceConnected: report.shizukuServiceConnected,
          activeBackend: report.activeBackend,
          restrictedSettings: () => report.restrictedSettings,
          mcpClientConnected: report.mcpClientConnected,
        );
        return report;
      }
      state = state.copyWith(isChecking: false);
      return null;
    } on MissingPluginException {
      if (ref.mounted) state = state.copyWith(isChecking: false);
      return null;
    } catch (_) {
      if (ref.mounted) state = state.copyWith(isChecking: false);
      return null;
    }
  }

  void _onEvent(Object? raw) {
    if (!ref.mounted || raw is! Map) return;
    switch (raw['type']) {
      case 'status':
        final st = raw['status'];
        if (st is Map) _applyStatusMap(st);
      case 'approvalRequest':
        final req = raw['request'];
        if (req is Map) {
          final prompt = PhoneApprovalPrompt.fromMap(req);
          state = state.copyWith(
            pendingApprovals: [
              ...state.pendingApprovals.where((p) => p.id != prompt.id),
              prompt,
            ],
          );
        }
      case 'audit':
        final entry = raw['entry'];
        if (entry is Map) {
          state = state.copyWith(
            auditLog: [
              PhoneAuditEntry.fromMap(entry),
              ...state.auditLog,
            ].take(120).toList(),
          );
        }
    }
  }

  Future<void> setAppRule(String packageName, PhoneAppRule? rule) async {
    final pkg = packageName.trim().toLowerCase();
    if (pkg.isEmpty) return;
    try {
      final raw = await _methods.invokeMethod<Map<Object?, Object?>>(
        'setAppRule',
        {'packageName': pkg, 'rule': rule?.wire ?? 'default'},
      );
      if (raw != null && ref.mounted) {
        _applyStatusMap(raw);
        return;
      }
    } on MissingPluginException {
      // Non-Android / test environment fallback.
    }
    if (!ref.mounted) return;
    final next = Map<String, PhoneAppRule>.from(state.appRules);
    if (rule == null) {
      next.remove(pkg);
    } else {
      next[pkg] = rule;
    }
    state = state.copyWith(appRules: next);
  }

  void _applyStatusMap(Map<Object?, Object?> raw) {
    final pendingRaw = raw['pendingApprovals'];
    final pending = pendingRaw is List
        ? pendingRaw
              .whereType<Map<Object?, Object?>>()
              .map(PhoneApprovalPrompt.fromMap)
              .toList()
        : state.pendingApprovals;
    final displaysRaw = raw['virtualDisplays'];
    final displays = displaysRaw is List
        ? displaysRaw
              .whereType<Map<Object?, Object?>>()
              .map(PhoneVirtualDisplay.fromMap)
              .where((d) => d.displayId > 0)
              .toList()
        : state.virtualDisplays;
    final rulesRaw = raw['appRules'];
    final appRules = rulesRaw is Map
        ? <String, PhoneAppRule>{
            for (final entry in rulesRaw.entries)
              if (entry.key is String)
                (entry.key! as String): ?PhoneAppRule.parseOrNull(entry.value),
          }
        : state.appRules;
    final url = raw['mcpUrl'] as String?;
    final token = raw['mcpToken'] as String?;
    state = state.copyWith(
      enabled: raw['enabled'] == true,
      backendMode: PhoneBackendMode.parse(raw['backendMode']),
      activeBackend: raw['activeBackend'] as String? ?? state.activeBackend,
      rootAvailable: raw['rootAvailable'] == true,
      rootServiceConnected: raw['rootServiceConnected'] == true,
      usingRoot: raw['usingRoot'] == true,
      autoRestoreAccessibility: raw['autoRestoreAccessibility'] != false,
      shizukuInstalled: raw['shizukuInstalled'] == true,
      shizukuRunning: raw['shizukuRunning'] == true,
      shizukuPermissionGranted: raw['shizukuPermissionGranted'] == true,
      shizukuServiceConnected: raw['shizukuServiceConnected'] == true,
      shizukuUid: () => (raw['shizukuUid'] as num?)?.toInt(),
      virtualDisplays: displays,
      accessibilityConnected: raw['accessibilityConnected'] == true,
      accessibilityEnabledInSettings:
          raw['accessibilityEnabledInSettings'] == true,
      restrictedSettings: () => raw['restrictedSettings'] as String?,
      safetyMode: PhoneSafetyMode.parse(raw['safetyMode']),
      appRules: appRules,
      mcpUrl: url,
      mcpToken: token,
      clearMcp: url == null,
      mcpClientConnected: raw['mcpClientConnected'] == true,
      mcpClientName: () => raw['mcpClientName'] as String?,
      mcpConfigPath: () => raw['mcpConfigPath'] as String?,
      pendingApprovals: pending,
      shell: raw['shell'] is Map<Object?, Object?>
          ? PhoneShellState.fromMap(raw['shell'] as Map<Object?, Object?>)
          : state.shell,
    );
  }
}

final phoneControlProvider =
    NotifierProvider<PhoneControlController, PhoneControlState>(
      PhoneControlController.new,
    );
