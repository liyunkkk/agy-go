import 'dart:async';
import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../ui/theme/wallpaper_palette.dart';

/// Accent palette identifiers matching DSH Go's six OKLCH presets.
enum AppAccentId {
  mist,
  daiqing,
  dusk,
  turquoise,
  amber,
  graphite;

  static AppAccentId parse(String? raw) => switch (raw) {
    'mist' || 'nebula' => AppAccentId.mist,
    'daiqing' || 'aurora' => AppAccentId.daiqing,
    'dusk' || 'rose' => AppAccentId.dusk,
    'turquoise' || 'emerald' => AppAccentId.turquoise,
    'amber' => AppAccentId.amber,
    'graphite' || 'slate' => AppAccentId.graphite,
    _ => AppAccentId.mist,
  };
}

/// Canonicalizes persisted or legacy launcher icon IDs onto the active 6-icon
/// Metrolist-inspired catalog.
String normalizeLauncherIconId(String? raw) {
  final id = (raw ?? '').trim().toLowerCase();
  return switch (id) {
    'default' => 'default',
    'mallow' || 'pet' => 'mallow',
    'gradient_dark' || 'aurora' => 'gradient_dark',
    'gradient_light' => 'gradient_light',
    'zenith_dark' || 'obsidian' => 'zenith_dark',
    'zenith_light' => 'zenith_light',
    _ => 'default',
  };
}

/// Visual glass material mode across floating chrome, sheets, cards, and pills.
enum GlassMaterialStyle {
  /// Optical Liquid Glass (Kyant0/AndroidLiquidGlass-inspired lens refraction,
  /// 7-band chromatic dispersion, directional Fresnel specular rim & vibrancy).
  liquid,

  /// Classic DSH Go Mist Glass (frosted Gaussian backdrop blur + top rim).
  frosted,

  /// Reduced transparency solid surfaces (lowest GPU cost / highest contrast).
  solid;

  String get wireValue => name;

  String get label => switch (this) {
    GlassMaterialStyle.liquid => '液态玻璃',
    GlassMaterialStyle.frosted => '柔雾磨砂',
    GlassMaterialStyle.solid => '纯色省电',
  };

  String get description => switch (this) {
    GlassMaterialStyle.liquid => '边缘透镜折射、棱镜色散与双轴菲涅尔镜面高光（Impeller GPU 加速）',
    GlassMaterialStyle.frosted => '经典雾面高斯模糊与柔和顶光描边',
    GlassMaterialStyle.solid => '关闭实时透明模糊，使用高对比度实色面，最低功耗',
  };

  static GlassMaterialStyle parse(String? raw, {bool fallbackBlur = true}) =>
      switch (raw?.trim().toLowerCase()) {
        'liquid' => GlassMaterialStyle.liquid,
        'frosted' || 'mist' => GlassMaterialStyle.frosted,
        'solid' || 'off' || 'none' => GlassMaterialStyle.solid,
        _ => fallbackBlur ? GlassMaterialStyle.liquid : GlassMaterialStyle.solid,
      };
}

enum LocalAuthMode {
  oauth,
  geminiApiKey;

  String get wireValue =>
      this == LocalAuthMode.geminiApiKey ? 'gemini_api_key' : 'oauth';

  static LocalAuthMode parse(String? raw) =>
      raw == 'gemini_api_key' ? LocalAuthMode.geminiApiKey : LocalAuthMode.oauth;
}

/// On-device Android execution mode: Droidspaces native Linux container (default) or Native Bionic fallback.
enum LocalRuntimeMode {
  droidspaces,
  nativeBionic;

  String get wireValue => switch (this) {
    LocalRuntimeMode.droidspaces => 'droidspaces',
    LocalRuntimeMode.nativeBionic => 'native_bionic',
  };

  String get label => switch (this) {
    LocalRuntimeMode.droidspaces => 'Droidspaces 容器',
    LocalRuntimeMode.nativeBionic => '原生 Bionic',
  };

  String get shortLabel => switch (this) {
    LocalRuntimeMode.droidspaces => 'Droidspaces',
    LocalRuntimeMode.nativeBionic => '原生 Bionic',
  };

  String get description => switch (this) {
    LocalRuntimeMode.droidspaces =>
      '复用本机 Root Droidspaces 原生 Linux 容器，零 PRoot 损耗、免重复环境',
    LocalRuntimeMode.nativeBionic =>
      'Android 原生 Bionic 免 Root 极简备用模式，启动最快、最省电',
  };

  bool get isLinuxContainer => this == LocalRuntimeMode.droidspaces;

  static LocalRuntimeMode parse(String? raw) => switch (raw?.trim().toLowerCase()) {
    'native_bionic' || 'native' => LocalRuntimeMode.nativeBionic,
    'droidspaces' || 'proot' || 'appine' => LocalRuntimeMode.droidspaces,
    _ => LocalRuntimeMode.droidspaces,
  };
}

/// Official Antigravity CLI (`agy`) execution modes (`agentMode` in settings.json).
enum AgyAgentMode {
  standard,
  acceptEdits,
  auto,
  plan;

  String get wireValue => switch (this) {
    AgyAgentMode.standard => '',
    AgyAgentMode.acceptEdits => 'accept-edits',
    AgyAgentMode.auto => 'auto',
    AgyAgentMode.plan => 'plan',
  };

  /// Candidate ACP `session/set_mode` IDs tried against live `availableModes`.
  List<String> get acpModeAliases => switch (this) {
    AgyAgentMode.standard => const ['default', 'code', 'ask', 'standard'],
    AgyAgentMode.acceptEdits => const ['accept-edits', 'accept_edits', 'auto_edit', 'auto-edit'],
    AgyAgentMode.auto => const ['auto', 'autonomous'],
    AgyAgentMode.plan => const ['plan', 'architect'],
  };

  String get label => switch (this) {
    AgyAgentMode.standard => '标准审查',
    AgyAgentMode.acceptEdits => '自动改写',
    AgyAgentMode.auto => '智能自动',
    AgyAgentMode.plan => '计划模式',
  };

  String get description => switch (this) {
    AgyAgentMode.standard => '修改文件展示 Diff 确认，执行终端命令前询问',
    AgyAgentMode.acceptEdits => '自动批准工作区内文件修改，终端命令仍需确认',
    AgyAgentMode.auto => '自动批准安全修改与可逆命令，高风险动作仍需确认',
    AgyAgentMode.plan => '只读调研并先输出实施方案，经你同意后再动代码',
  };

  static AgyAgentMode parse(String? raw) => switch (raw?.trim().toLowerCase()) {
    'accept-edits' || 'accept_edits' || 'auto_edit' || 'acceptedits' =>
      AgyAgentMode.acceptEdits,
    'auto' => AgyAgentMode.auto,
    'plan' => AgyAgentMode.plan,
    _ => AgyAgentMode.standard,
  };
}

/// Official Antigravity CLI (`agy`) global tool permission presets (`toolPermission` in settings.json).
enum AgyToolPermission {
  strict,
  requestReview,
  proceedInSandbox,
  alwaysProceed;

  String get wireValue => switch (this) {
    AgyToolPermission.strict => 'strict',
    AgyToolPermission.requestReview => 'request-review',
    AgyToolPermission.proceedInSandbox => 'proceed-in-sandbox',
    AgyToolPermission.alwaysProceed => 'always-proceed',
  };

  String get label => switch (this) {
    AgyToolPermission.strict => '严格确认',
    AgyToolPermission.requestReview => '询问确认',
    AgyToolPermission.proceedInSandbox => '沙箱放行',
    AgyToolPermission.alwaysProceed => '完全放行',
  };

  String get description => switch (this) {
    AgyToolPermission.strict => '包括读取文件在内的每次工具调用与命令均逐次确认',
    AgyToolPermission.requestReview => '修改文件、运行命令、联网和 MCP 前询问确认（官方默认）',
    AgyToolPermission.proceedInSandbox => '隔离沙箱内命令自动运行，沙箱外操作继续确认',
    AgyToolPermission.alwaysProceed => '跳过全部工具与命令确认（高风险，等同 --dangerously-skip-permissions）',
  };

  bool get isHighRisk => this == AgyToolPermission.alwaysProceed;

  static AgyToolPermission parse(String? raw) => switch (raw?.trim().toLowerCase()) {
    'strict' => AgyToolPermission.strict,
    'proceed-in-sandbox' || 'proceedinsandbox' =>
      AgyToolPermission.proceedInSandbox,
    'always-proceed' || 'alwaysproceed' || 'danger-full-access' || 'yolo' =>
      AgyToolPermission.alwaysProceed,
    _ => AgyToolPermission.requestReview,
  };
}

enum AgyArtifactReviewPolicy {
  asksForReview,
  alwaysProceed;

  String get wireValue =>
      this == AgyArtifactReviewPolicy.alwaysProceed ? 'always-proceed' : 'asks-for-review';

  String get label =>
      this == AgyArtifactReviewPolicy.alwaysProceed ? '自动继续' : '等待审核';

  static AgyArtifactReviewPolicy parse(String? raw) =>
      raw == 'always-proceed'
          ? AgyArtifactReviewPolicy.alwaysProceed
          : AgyArtifactReviewPolicy.asksForReview;
}

enum AgyQueuedMessageBehavior {
  queue,
  steer;

  String get wireValue =>
      this == AgyQueuedMessageBehavior.steer ? 'send-immediately' : 'queue';

  String get label =>
      this == AgyQueuedMessageBehavior.steer ? '立即插话引导' : '排队等待本轮结束';

  static AgyQueuedMessageBehavior parse(String? raw) =>
      raw == 'send-immediately' || raw == 'steer'
          ? AgyQueuedMessageBehavior.steer
          : AgyQueuedMessageBehavior.queue;
}

/// Controls visibility of optional modules in Slim Mode ("精简模式").
@immutable
class SlimModeConfig {
  const SlimModeConfig({
    this.showPhoneControl = true,
    this.showPet = true,
    this.showSsh = true,
    this.showSchedules = true,
    this.showTerminal = true,
    this.showHeatmap = true,
  });

  static const minimal = SlimModeConfig(
    showPhoneControl: false,
    showPet: false,
    showSsh: false,
    showSchedules: false,
    showTerminal: false,
    showHeatmap: false,
  );

  final bool showPhoneControl;
  final bool showPet;
  final bool showSsh;
  final bool showSchedules;
  final bool showTerminal;
  final bool showHeatmap;

  int get hiddenCount => [
    showPhoneControl,
    showPet,
    showSsh,
    showSchedules,
    showTerminal,
    showHeatmap,
  ].where((v) => !v).length;

  SlimModeConfig copyWith({
    bool? showPhoneControl,
    bool? showPet,
    bool? showSsh,
    bool? showSchedules,
    bool? showTerminal,
    bool? showHeatmap,
  }) => SlimModeConfig(
    showPhoneControl: showPhoneControl ?? this.showPhoneControl,
    showPet: showPet ?? this.showPet,
    showSsh: showSsh ?? this.showSsh,
    showSchedules: showSchedules ?? this.showSchedules,
    showTerminal: showTerminal ?? this.showTerminal,
    showHeatmap: showHeatmap ?? this.showHeatmap,
  );

  Map<String, Object?> toJson() => {
    'showPhoneControl': showPhoneControl,
    'showPet': showPet,
    'showSsh': showSsh,
    'showSchedules': showSchedules,
    'showTerminal': showTerminal,
    'showHeatmap': showHeatmap,
  };

  factory SlimModeConfig.fromJson(Map<String, Object?> map) => SlimModeConfig(
    showPhoneControl: map['showPhoneControl'] as bool? ?? true,
    showPet: map['showPet'] as bool? ?? true,
    showSsh: map['showSsh'] as bool? ?? true,
    showSchedules: map['showSchedules'] as bool? ?? true,
    showTerminal: map['showTerminal'] as bool? ?? true,
    showHeatmap: map['showHeatmap'] as bool? ?? true,
  );

  @override
  bool operator ==(Object other) =>
      other is SlimModeConfig &&
      other.showPhoneControl == showPhoneControl &&
      other.showPet == showPet &&
      other.showSsh == showSsh &&
      other.showSchedules == showSchedules &&
      other.showTerminal == showTerminal &&
      other.showHeatmap == showHeatmap;

  @override
  int get hashCode => Object.hash(
    showPhoneControl,
    showPet,
    showSsh,
    showSchedules,
    showTerminal,
    showHeatmap,
  );
}

class AppSettings {
  const AppSettings({
    this.loaded = false,
    this.themeMode = ThemeMode.system,
    this.accent = AppAccentId.mist,
    this.customAccentColor,
    this.wallpaperDynamicColor = false,
    this.launcherIcon = 'default',
    this.slimMode = const SlimModeConfig(),
    this.glassStyle = GlassMaterialStyle.liquid,
    this.glassTransparency = 1.0,
    this.liquidDispersion = false,
    this.liquidIntensity = 0.7,
    this.fluidMotion = true,
    this.launchAnimationEnabled = true,
    this.prismAuroraEnabled = true,
    this.hideStatusBar = true,
    this.chatTextScale = 1.0,
    this.foldCompletedTurns = false,
    this.localeCode = 'system',
    this.authMode = LocalAuthMode.oauth,
    this.apiKey = '',
    this.customBaseUrl = '',
    this.autoStartLocalEngine = true,
    this.localRuntimeMode = LocalRuntimeMode.droidspaces,
    this.runtimeModeChosen = false,
    this.droidspacesContainer = 'ubuntu',
    this.droidspacesUser = '',
    this.droidspacesBinPath = '/data/local/Droidspaces/bin/droidspaces',
    this.droidspacesAgyPath = '/usr/local/bin/agy',
    this.droidspacesWorkdir = '/storage/emulated/0/Download/agy-worker',
    this.phoneStorage = false,
    this.agentMode = AgyAgentMode.standard,
    this.toolPermission = AgyToolPermission.requestReview,
    this.artifactReviewPolicy = AgyArtifactReviewPolicy.asksForReview,
    this.allowNonWorkspaceAccess = false,
    this.queuedBehavior = AgyQueuedMessageBehavior.queue,
    this.notifyOnTurnComplete = true,
    this.notifyOnApproval = true,
    this.liveActivityEnabled = true,
    this.keepScreenOnWhileRunning = true,
    this.keepCpuAwakeWhileEngineRunning = false,
    this.silentAudioAntiFreeze = false,
    this.autoShizukuKeepAlive = false,
    this.wallpaperPath,
    this.wallpaperOpacity = 0.22,
    this.quickPanelSwipe = true,
    this.preferredModelId,
    this.preferredThoughtLevel,
  });

  final bool loaded;
  final ThemeMode themeMode;
  final AppAccentId accent;
  final int? customAccentColor;
  final bool wallpaperDynamicColor;
  final String launcherIcon;
  final SlimModeConfig slimMode;
  final GlassMaterialStyle glassStyle;
  final double glassTransparency; // 0.0 (milky frosted) .. 1.0 (crystal clear)
  final bool liquidDispersion;
  final double liquidIntensity;
  final bool fluidMotion;
  final bool launchAnimationEnabled;
  final bool prismAuroraEnabled;
  final bool hideStatusBar;
  final double chatTextScale;
  final bool foldCompletedTurns;
  final String localeCode; // 'system' | 'zh' | 'en'
  final LocalAuthMode authMode;
  final String apiKey;
  final String customBaseUrl;
  final bool autoStartLocalEngine;
  final LocalRuntimeMode localRuntimeMode;
  final bool runtimeModeChosen;
  final String droidspacesContainer;
  final String droidspacesUser;
  final String droidspacesBinPath;
  final String droidspacesAgyPath;
  final String droidspacesWorkdir;
  final bool phoneStorage;
  final AgyAgentMode agentMode;
  final AgyToolPermission toolPermission;
  final AgyArtifactReviewPolicy artifactReviewPolicy;
  final bool allowNonWorkspaceAccess;
  final AgyQueuedMessageBehavior queuedBehavior;
  final bool notifyOnTurnComplete;
  final bool notifyOnApproval;
  final bool liveActivityEnabled;
  final bool keepScreenOnWhileRunning;
  final bool keepCpuAwakeWhileEngineRunning;
  final bool silentAudioAntiFreeze;
  final bool autoShizukuKeepAlive;
  final String? wallpaperPath;
  final double wallpaperOpacity;
  final bool quickPanelSwipe;
  final String? preferredModelId;
  final String? preferredThoughtLevel;

  /// Legacy convenience getter kept in sync with [glassStyle].
  bool get glassBlur => glassStyle != GlassMaterialStyle.solid;

  /// Legacy convenience getter kept in sync with [toolPermission].
  bool get autoApproveCommands =>
      toolPermission == AgyToolPermission.alwaysProceed;

  bool get hasApiKey => apiKey.trim().isNotEmpty;

  Locale? get locale => switch (localeCode) {
    'zh' => const Locale('zh', 'CN'),
    'en' => const Locale('en'),
    _ => null,
  };

  AppSettings copyWith({
    bool? loaded,
    ThemeMode? themeMode,
    AppAccentId? accent,
    int? Function()? customAccentColor,
    bool? wallpaperDynamicColor,
    String? launcherIcon,
    SlimModeConfig? slimMode,
    GlassMaterialStyle? glassStyle,
    bool? glassBlur,
    double? glassTransparency,
    bool? liquidDispersion,
    double? liquidIntensity,
    bool? fluidMotion,
    bool? launchAnimationEnabled,
    bool? prismAuroraEnabled,
    bool? hideStatusBar,
    double? chatTextScale,
    bool? foldCompletedTurns,
    String? localeCode,
    LocalAuthMode? authMode,
    String? apiKey,
    String? customBaseUrl,
    bool? autoStartLocalEngine,
    LocalRuntimeMode? localRuntimeMode,
    bool? runtimeModeChosen,
    String? droidspacesContainer,
    String? droidspacesUser,
    String? droidspacesBinPath,
    String? droidspacesAgyPath,
    String? droidspacesWorkdir,
    bool? phoneStorage,
    AgyAgentMode? agentMode,
    AgyToolPermission? toolPermission,
    AgyArtifactReviewPolicy? artifactReviewPolicy,
    bool? allowNonWorkspaceAccess,
    AgyQueuedMessageBehavior? queuedBehavior,
    bool? notifyOnTurnComplete,
    bool? notifyOnApproval,
    bool? liveActivityEnabled,
    bool? keepScreenOnWhileRunning,
    bool? keepCpuAwakeWhileEngineRunning,
    bool? silentAudioAntiFreeze,
    bool? autoShizukuKeepAlive,
    String? Function()? wallpaperPath,
    double? wallpaperOpacity,
    bool? quickPanelSwipe,
    String? Function()? preferredModelId,
    String? Function()? preferredThoughtLevel,
  }) => AppSettings(
    loaded: loaded ?? this.loaded,
    themeMode: themeMode ?? this.themeMode,
    accent: accent ?? this.accent,
    customAccentColor: customAccentColor == null
        ? this.customAccentColor
        : customAccentColor(),
    wallpaperDynamicColor: wallpaperDynamicColor ?? this.wallpaperDynamicColor,
    launcherIcon: launcherIcon ?? this.launcherIcon,
    slimMode: slimMode ?? this.slimMode,
    glassStyle: glassStyle ??
        (glassBlur == null
            ? this.glassStyle
            : (glassBlur
                  ? (this.glassStyle == GlassMaterialStyle.solid
                        ? GlassMaterialStyle.liquid
                        : this.glassStyle)
                  : GlassMaterialStyle.solid)),
    glassTransparency: glassTransparency ?? this.glassTransparency,
    liquidDispersion: liquidDispersion ?? this.liquidDispersion,
    liquidIntensity: liquidIntensity ?? this.liquidIntensity,
    fluidMotion: fluidMotion ?? this.fluidMotion,
    launchAnimationEnabled:
        launchAnimationEnabled ?? this.launchAnimationEnabled,
    prismAuroraEnabled: prismAuroraEnabled ?? this.prismAuroraEnabled,
    hideStatusBar: hideStatusBar ?? this.hideStatusBar,
    chatTextScale: chatTextScale ?? this.chatTextScale,
    foldCompletedTurns: foldCompletedTurns ?? this.foldCompletedTurns,
    localeCode: localeCode ?? this.localeCode,
    authMode: authMode ?? this.authMode,
    apiKey: apiKey ?? this.apiKey,
    customBaseUrl: customBaseUrl ?? this.customBaseUrl,
    autoStartLocalEngine: autoStartLocalEngine ?? this.autoStartLocalEngine,
    localRuntimeMode: localRuntimeMode ?? this.localRuntimeMode,
    runtimeModeChosen: runtimeModeChosen ?? this.runtimeModeChosen,
    droidspacesContainer: droidspacesContainer ?? this.droidspacesContainer,
    droidspacesUser: droidspacesUser ?? this.droidspacesUser,
    droidspacesBinPath: droidspacesBinPath ?? this.droidspacesBinPath,
    droidspacesAgyPath: droidspacesAgyPath ?? this.droidspacesAgyPath,
    droidspacesWorkdir: droidspacesWorkdir ?? this.droidspacesWorkdir,
    phoneStorage: phoneStorage ?? this.phoneStorage,
    agentMode: agentMode ?? this.agentMode,
    toolPermission: toolPermission ?? this.toolPermission,
    artifactReviewPolicy: artifactReviewPolicy ?? this.artifactReviewPolicy,
    allowNonWorkspaceAccess:
        allowNonWorkspaceAccess ?? this.allowNonWorkspaceAccess,
    queuedBehavior: queuedBehavior ?? this.queuedBehavior,
    notifyOnTurnComplete: notifyOnTurnComplete ?? this.notifyOnTurnComplete,
    notifyOnApproval: notifyOnApproval ?? this.notifyOnApproval,
    liveActivityEnabled: liveActivityEnabled ?? this.liveActivityEnabled,
    keepScreenOnWhileRunning:
        keepScreenOnWhileRunning ?? this.keepScreenOnWhileRunning,
    keepCpuAwakeWhileEngineRunning:
        keepCpuAwakeWhileEngineRunning ?? this.keepCpuAwakeWhileEngineRunning,
    silentAudioAntiFreeze: silentAudioAntiFreeze ?? this.silentAudioAntiFreeze,
    autoShizukuKeepAlive: autoShizukuKeepAlive ?? this.autoShizukuKeepAlive,
    wallpaperPath: wallpaperPath == null ? this.wallpaperPath : wallpaperPath(),
    wallpaperOpacity: wallpaperOpacity ?? this.wallpaperOpacity,
    quickPanelSwipe: quickPanelSwipe ?? this.quickPanelSwipe,
    preferredModelId: preferredModelId == null
        ? this.preferredModelId
        : preferredModelId(),
    preferredThoughtLevel: preferredThoughtLevel == null
        ? this.preferredThoughtLevel
        : preferredThoughtLevel(),
  );
}

final secureStorageProvider = Provider<FlutterSecureStorage>(
  (ref) => const FlutterSecureStorage(),
);

class SettingsController extends Notifier<AppSettings> {
  static const _kThemeMode = 'agy.themeMode';
  static const _kAccent = 'agy.accent';
  static const _kCustomAccent = 'agy.customAccentColor';
  static const _kWallpaperDynamicColor = 'agy.wallpaperDynamicColor';
  static const _kLauncherIcon = 'agy.launcherIcon';
  static const _kSlimMode = 'agy.slimMode';
  static const _kGlassBlur = 'agy.glassBlur';
  static const _kGlassStyle = 'agy.glassStyle';
  static const _kGlassTransparency = 'agy.glassTransparency';
  static const _kLiquidDispersion = 'agy.liquidDispersion';
  static const _kLiquidIntensity = 'agy.liquidIntensity';
  static const _kFluidMotion = 'agy.fluidMotion';
  static const _kLaunchAnimation = 'agy.launchAnimation';
  static const _kPrismAurora = 'agy.prismAurora';
  static const _kHideStatusBar = 'agy.hideStatusBar';
  static const _kChatTextScale = 'agy.chatTextScale';
  static const _kFoldTurns = 'agy.foldCompletedTurns';
  static const _kLocaleCode = 'agy.localeCode';
  static const _kAuthMode = 'agy.authMode';
  static const _kBaseUrl = 'agy.customBaseUrl';
  static const _kAutoStart = 'agy.autoStartLocal';
  static const _kLocalRuntimeMode = 'agy.localRuntimeMode';
  static const _kRuntimeModeChosen = 'agy.runtimeModeChosen';
  static const _kDsContainer = 'agy.droidspaces.container';
  static const _kDsUser = 'agy.droidspaces.user';
  static const _kDsBinPath = 'agy.droidspaces.binPath';
  static const _kDsAgyPath = 'agy.droidspaces.agyPath';
  static const _kDsWorkdir = 'agy.droidspaces.workdir';
  static const _kPhoneStorage = 'agy.phoneStorage';
  static const _kAutoApproveLegacy = 'agy.autoApproveCommands';
  static const _kAgentMode = 'agy.agentMode';
  static const _kToolPermission = 'agy.toolPermission';
  static const _kArtifactReview = 'agy.artifactReviewPolicy';
  static const _kAllowNonWs = 'agy.allowNonWorkspaceAccess';
  static const _kQueuedBehavior = 'agy.queuedBehavior';
  static const _kNotifyComplete = 'agy.notifyOnTurnComplete';
  static const _kNotifyApproval = 'agy.notifyOnApproval';
  static const _kLiveActivity = 'agy.liveActivityEnabled';
  static const _kKeepScreenOn = 'agy.keepScreenOnWhileRunning';
  static const _kKeepCpuAwake = 'agy.keepCpuAwakeWhileEngineRunning';
  static const _kSilentAudioAntiFreeze = 'agy.silentAudioAntiFreeze';
  static const _kAutoShizukuKeepAlive = 'agy.autoShizukuKeepAlive';
  static const _kWallpaperPath = 'agy.wallpaperPath';
  static const _kWallpaperOpacity = 'agy.wallpaperOpacity';
  static const _kQuickPanelSwipe = 'agy.quickPanelSwipe';
  static const _kPreferredModel = 'agy.preferredModelId';
  static const _kPreferredThought = 'agy.preferredThoughtLevel';
  static const _kApiKey = 'agy.secret.geminiApiKey';

  @override
  AppSettings build() {
    unawaited(_load());
    return const AppSettings();
  }

  Future<void> _load() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      var apiKey = '';
      try {
        apiKey = await ref.read(secureStorageProvider).read(key: _kApiKey) ?? '';
      } catch (_) {}

      final themeIdx = prefs.getInt(_kThemeMode);
      final themeMode = themeIdx != null &&
              themeIdx >= 0 &&
              themeIdx < ThemeMode.values.length
          ? ThemeMode.values[themeIdx]
          : ThemeMode.system;

      final savedToolPerm = prefs.getString(_kToolPermission);
      final legacyAutoApprove = prefs.getBool(_kAutoApproveLegacy) ?? false;
      final toolPermission = savedToolPerm != null
          ? AgyToolPermission.parse(savedToolPerm)
          : (legacyAutoApprove
                ? AgyToolPermission.alwaysProceed
                : AgyToolPermission.requestReview);

      final legacyGlassBlur = prefs.getBool(_kGlassBlur) ?? true;
      final glassStyle = GlassMaterialStyle.parse(
        prefs.getString(_kGlassStyle),
        fallbackBlur: legacyGlassBlur,
      );

      var slimMode = const SlimModeConfig();
      final rawSlim = prefs.getString(_kSlimMode);
      if (rawSlim != null && rawSlim.isNotEmpty) {
        try {
          final decoded = jsonDecode(rawSlim);
          if (decoded is Map) {
            slimMode = SlimModeConfig.fromJson(
              decoded.map((k, v) => MapEntry(k.toString(), v)),
            );
          }
        } catch (_) {}
      }

      if (!ref.mounted) return;
      state = AppSettings(
        loaded: true,
        themeMode: themeMode,
        accent: AppAccentId.parse(prefs.getString(_kAccent)),
        customAccentColor: prefs.getInt(_kCustomAccent),
        wallpaperDynamicColor: prefs.getBool(_kWallpaperDynamicColor) ?? false,
        launcherIcon: normalizeLauncherIconId(prefs.getString(_kLauncherIcon)),
        slimMode: slimMode,
        glassStyle: glassStyle,
        glassTransparency: (prefs.getDouble(_kGlassTransparency) ?? 1.0).clamp(
          0.0,
          1.0,
        ),
        liquidDispersion: prefs.getBool(_kLiquidDispersion) ?? false,
        liquidIntensity: (prefs.getDouble(_kLiquidIntensity) ?? 0.7).clamp(
          0.4,
          1.6,
        ),
        fluidMotion: prefs.getBool(_kFluidMotion) ?? true,
        launchAnimationEnabled: prefs.getBool(_kLaunchAnimation) ?? true,
        prismAuroraEnabled: prefs.getBool(_kPrismAurora) ?? true,
        hideStatusBar: prefs.getBool(_kHideStatusBar) ?? true,
        chatTextScale: (prefs.getDouble(_kChatTextScale) ?? 1.0).clamp(0.85, 1.3),
        foldCompletedTurns: prefs.getBool(_kFoldTurns) ?? false,
        localeCode: prefs.getString(_kLocaleCode) ?? 'system',
        authMode: LocalAuthMode.parse(prefs.getString(_kAuthMode)),
        apiKey: apiKey,
        customBaseUrl: prefs.getString(_kBaseUrl) ?? '',
        autoStartLocalEngine: prefs.getBool(_kAutoStart) ?? true,
        localRuntimeMode: LocalRuntimeMode.parse(
          prefs.getString(_kLocalRuntimeMode),
        ),
        runtimeModeChosen: prefs.getBool(_kRuntimeModeChosen) ?? false,
        droidspacesContainer:
            prefs.getString(_kDsContainer) ?? 'ubuntu',
        droidspacesUser: prefs.getString(_kDsUser) ?? '',
        droidspacesBinPath:
            prefs.getString(_kDsBinPath) ??
            '/data/local/Droidspaces/bin/droidspaces',
        droidspacesAgyPath:
            prefs.getString(_kDsAgyPath) ?? '/usr/local/bin/agy',
        droidspacesWorkdir:
            prefs.getString(_kDsWorkdir) ??
            '/storage/emulated/0/Download/agy-worker',
        phoneStorage: prefs.getBool(_kPhoneStorage) ?? false,
        agentMode: AgyAgentMode.parse(prefs.getString(_kAgentMode)),
        toolPermission: toolPermission,
        artifactReviewPolicy: AgyArtifactReviewPolicy.parse(
          prefs.getString(_kArtifactReview),
        ),
        allowNonWorkspaceAccess: prefs.getBool(_kAllowNonWs) ?? false,
        queuedBehavior: AgyQueuedMessageBehavior.parse(
          prefs.getString(_kQueuedBehavior),
        ),
        notifyOnTurnComplete: prefs.getBool(_kNotifyComplete) ?? true,
        notifyOnApproval: prefs.getBool(_kNotifyApproval) ?? true,
        liveActivityEnabled: prefs.getBool(_kLiveActivity) ?? true,
        keepScreenOnWhileRunning: prefs.getBool(_kKeepScreenOn) ?? true,
        keepCpuAwakeWhileEngineRunning: prefs.getBool(_kKeepCpuAwake) ?? false,
        silentAudioAntiFreeze: prefs.getBool(_kSilentAudioAntiFreeze) ?? false,
        autoShizukuKeepAlive: prefs.getBool(_kAutoShizukuKeepAlive) ?? false,
        wallpaperPath: prefs.getString(_kWallpaperPath),
        wallpaperOpacity: (prefs.getDouble(_kWallpaperOpacity) ?? 0.22).clamp(
          0.08,
          0.55,
        ),
        quickPanelSwipe: prefs.getBool(_kQuickPanelSwipe) ?? true,
        preferredModelId: prefs.getString(_kPreferredModel),
        preferredThoughtLevel: prefs.getString(_kPreferredThought),
      );
    } catch (_) {
      if (!ref.mounted) return;
      state = state.copyWith(loaded: true);
    }
  }

  Future<void> setLocaleCode(String code) async {
    state = state.copyWith(localeCode: code);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_kLocaleCode, code);
  }

  Future<void> setThemeMode(ThemeMode mode) async {
    state = state.copyWith(themeMode: mode);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt(_kThemeMode, mode.index);
  }

  Future<void> setAccent(AppAccentId accent) async {
    state = state.copyWith(
      accent: accent,
      customAccentColor: () => null,
      wallpaperDynamicColor: false,
    );
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_kAccent, accent.name);
    await prefs.remove(_kCustomAccent);
    await prefs.setBool(_kWallpaperDynamicColor, false);
  }

  Future<void> setCustomAccentColor(
    int? argb, {
    bool fromWallpaper = false,
  }) async {
    state = state.copyWith(
      customAccentColor: () => argb,
      wallpaperDynamicColor: fromWallpaper,
    );
    final prefs = await SharedPreferences.getInstance();
    if (argb == null) {
      await prefs.remove(_kCustomAccent);
    } else {
      await prefs.setInt(_kCustomAccent, argb);
    }
    await prefs.setBool(_kWallpaperDynamicColor, fromWallpaper);
  }

  Future<bool> setWallpaperDynamicColor(bool enabled) async {
    final prefs = await SharedPreferences.getInstance();
    if (!enabled) {
      state = state.copyWith(
        wallpaperDynamicColor: false,
        customAccentColor: () => null,
      );
      await prefs.setBool(_kWallpaperDynamicColor, false);
      await prefs.remove(_kCustomAccent);
      return true;
    }
    final path = state.wallpaperPath;
    if (path == null || path.isEmpty) {
      state = state.copyWith(wallpaperDynamicColor: true);
      await prefs.setBool(_kWallpaperDynamicColor, true);
      return false;
    }
    final extracted = await extractDominantColorFromFile(path);
    if (!ref.mounted) return false;
    if (extracted != null) {
      final argb = extracted.toARGB32();
      state = state.copyWith(
        wallpaperDynamicColor: true,
        customAccentColor: () => argb,
      );
      await prefs.setBool(_kWallpaperDynamicColor, true);
      await prefs.setInt(_kCustomAccent, argb);
      return true;
    }
    state = state.copyWith(wallpaperDynamicColor: true);
    await prefs.setBool(_kWallpaperDynamicColor, true);
    return false;
  }

  Future<void> setLauncherIcon(String iconId) async {
    final normalized = normalizeLauncherIconId(iconId);
    state = state.copyWith(launcherIcon: normalized);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_kLauncherIcon, normalized);
  }

  Future<void> setSlimMode(SlimModeConfig config) async {
    state = state.copyWith(slimMode: config);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_kSlimMode, jsonEncode(config.toJson()));
  }

  Future<void> setGlassStyle(GlassMaterialStyle style) async {
    state = state.copyWith(glassStyle: style);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_kGlassStyle, style.wireValue);
    await prefs.setBool(_kGlassBlur, style != GlassMaterialStyle.solid);
  }

  Future<void> setGlassBlur(bool enabled) async {
    final nextStyle = enabled
        ? (state.glassStyle == GlassMaterialStyle.solid
              ? GlassMaterialStyle.liquid
              : state.glassStyle)
        : GlassMaterialStyle.solid;
    await setGlassStyle(nextStyle);
  }

  Future<void> setGlassTransparency(
    double transparency, {
    bool persist = true,
  }) async {
    final clamped = transparency.clamp(0.0, 1.0);
    if ((state.glassTransparency - clamped).abs() > 1e-6) {
      state = state.copyWith(glassTransparency: clamped);
    }
    if (!persist) return;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setDouble(_kGlassTransparency, clamped);
  }

  Future<void> setLiquidDispersion(bool enabled) async {
    state = state.copyWith(liquidDispersion: enabled);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_kLiquidDispersion, enabled);
  }

  Future<void> setLiquidIntensity(
    double intensity, {
    bool persist = true,
  }) async {
    final clamped = intensity.clamp(0.4, 1.6);
    if ((state.liquidIntensity - clamped).abs() > 1e-6) {
      state = state.copyWith(liquidIntensity: clamped);
    }
    if (!persist) return;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setDouble(_kLiquidIntensity, clamped);
  }

  Future<void> setFluidMotion(bool enabled) async {
    state = state.copyWith(fluidMotion: enabled);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_kFluidMotion, enabled);
  }

  Future<void> setLaunchAnimationEnabled(bool enabled) async {
    state = state.copyWith(launchAnimationEnabled: enabled);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_kLaunchAnimation, enabled);
  }

  Future<void> setPrismAuroraEnabled(bool enabled) async {
    state = state.copyWith(prismAuroraEnabled: enabled);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_kPrismAurora, enabled);
  }

  Future<void> setHideStatusBar(bool enabled) async {
    state = state.copyWith(hideStatusBar: enabled);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_kHideStatusBar, enabled);
  }

  Future<void> setChatTextScale(double scale) async {
    final clamped = scale.clamp(0.85, 1.3);
    state = state.copyWith(chatTextScale: clamped);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setDouble(_kChatTextScale, clamped);
  }

  Future<void> setFoldCompletedTurns(bool enabled) async {
    state = state.copyWith(foldCompletedTurns: enabled);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_kFoldTurns, enabled);
  }

  Future<void> setAutoStartLocalEngine(bool enabled) async {
    state = state.copyWith(autoStartLocalEngine: enabled);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_kAutoStart, enabled);
  }

  Future<void> setLocalRuntimeMode(
    LocalRuntimeMode mode, {
    bool markChosen = true,
  }) async {
    state = state.copyWith(
      localRuntimeMode: mode,
      runtimeModeChosen: markChosen ? true : state.runtimeModeChosen,
    );
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_kLocalRuntimeMode, mode.wireValue);
    if (markChosen) {
      await prefs.setBool(_kRuntimeModeChosen, true);
    }
  }

  Future<void> markRuntimeModeChosen() async {
    if (state.runtimeModeChosen) return;
    state = state.copyWith(runtimeModeChosen: true);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_kRuntimeModeChosen, true);
  }

  Future<void> setDroidspacesConfig({
    required String containerName,
    String? user,
    String? binaryPath,
    String? agyPath,
    String? workdir,
  }) async {
    final nextContainer =
        containerName.trim().isEmpty ? 'ubuntu' : containerName.trim();
    final nextUser = (user ?? state.droidspacesUser).trim();
    final nextBin = (binaryPath ?? state.droidspacesBinPath).trim().isEmpty
        ? '/data/local/Droidspaces/bin/droidspaces'
        : (binaryPath ?? state.droidspacesBinPath).trim();
    final nextAgy = (agyPath ?? state.droidspacesAgyPath).trim().isEmpty
        ? '/usr/local/bin/agy'
        : (agyPath ?? state.droidspacesAgyPath).trim();
    final nextWorkdir = (workdir ?? state.droidspacesWorkdir).trim().isEmpty
        ? '/storage/emulated/0/Download/agy-worker'
        : (workdir ?? state.droidspacesWorkdir).trim();
    state = state.copyWith(
      droidspacesContainer: nextContainer,
      droidspacesUser: nextUser,
      droidspacesBinPath: nextBin,
      droidspacesAgyPath: nextAgy,
      droidspacesWorkdir: nextWorkdir,
    );
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_kDsContainer, nextContainer);
    await prefs.setString(_kDsUser, nextUser);
    await prefs.setString(_kDsBinPath, nextBin);
    await prefs.setString(_kDsAgyPath, nextAgy);
    await prefs.setString(_kDsWorkdir, nextWorkdir);
  }

  Future<void> setPhoneStorage(bool enabled) async {
    state = state.copyWith(phoneStorage: enabled);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_kPhoneStorage, enabled);
  }

  Future<void> setAgentMode(AgyAgentMode mode) async {
    state = state.copyWith(agentMode: mode);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_kAgentMode, mode.wireValue);
  }

  Future<void> setToolPermission(AgyToolPermission permission) async {
    state = state.copyWith(toolPermission: permission);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_kToolPermission, permission.wireValue);
    await prefs.setBool(
      _kAutoApproveLegacy,
      permission == AgyToolPermission.alwaysProceed,
    );
  }

  Future<void> setAutoApproveCommands(bool enabled) => setToolPermission(
    enabled ? AgyToolPermission.alwaysProceed : AgyToolPermission.requestReview,
  );

  Future<void> setArtifactReviewPolicy(AgyArtifactReviewPolicy policy) async {
    state = state.copyWith(artifactReviewPolicy: policy);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_kArtifactReview, policy.wireValue);
  }

  Future<void> setAllowNonWorkspaceAccess(bool enabled) async {
    state = state.copyWith(allowNonWorkspaceAccess: enabled);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_kAllowNonWs, enabled);
  }

  Future<void> setQueuedBehavior(AgyQueuedMessageBehavior behavior) async {
    state = state.copyWith(queuedBehavior: behavior);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_kQueuedBehavior, behavior.wireValue);
  }

  Future<void> setNotifyOnTurnComplete(bool enabled) async {
    state = state.copyWith(notifyOnTurnComplete: enabled);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_kNotifyComplete, enabled);
  }

  Future<void> setNotifyOnApproval(bool enabled) async {
    state = state.copyWith(notifyOnApproval: enabled);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_kNotifyApproval, enabled);
  }

  Future<void> setLiveActivityEnabled(bool enabled) async {
    state = state.copyWith(liveActivityEnabled: enabled);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_kLiveActivity, enabled);
  }

  Future<void> setKeepScreenOnWhileRunning(bool enabled) async {
    state = state.copyWith(keepScreenOnWhileRunning: enabled);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_kKeepScreenOn, enabled);
  }

  Future<void> setKeepCpuAwakeWhileEngineRunning(bool enabled) async {
    state = state.copyWith(keepCpuAwakeWhileEngineRunning: enabled);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_kKeepCpuAwake, enabled);
  }

  Future<void> setSilentAudioAntiFreeze(bool enabled) async {
    state = state.copyWith(silentAudioAntiFreeze: enabled);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_kSilentAudioAntiFreeze, enabled);
  }

  Future<void> setAutoShizukuKeepAlive(bool enabled) async {
    state = state.copyWith(autoShizukuKeepAlive: enabled);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_kAutoShizukuKeepAlive, enabled);
  }

  Future<void> setWallpaperPath(String? path) async {
    final clean = (path == null || path.isEmpty) ? null : path;
    state = state.copyWith(wallpaperPath: () => clean);
    final prefs = await SharedPreferences.getInstance();
    if (clean == null) {
      await prefs.remove(_kWallpaperPath);
      if (state.wallpaperDynamicColor) {
        state = state.copyWith(customAccentColor: () => null);
        await prefs.remove(_kCustomAccent);
      }
    } else {
      await prefs.setString(_kWallpaperPath, clean);
      if (state.wallpaperDynamicColor) {
        final extracted = await extractDominantColorFromFile(clean);
        if (ref.mounted && extracted != null) {
          final argb = extracted.toARGB32();
          state = state.copyWith(customAccentColor: () => argb);
          await prefs.setInt(_kCustomAccent, argb);
        }
      }
    }
  }

  Future<void> setWallpaperOpacity(
    double opacity, {
    bool persist = true,
  }) async {
    final clamped = opacity.clamp(0.08, 0.55);
    state = state.copyWith(wallpaperOpacity: clamped);
    if (!persist) return;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setDouble(_kWallpaperOpacity, clamped);
  }

  Future<void> setQuickPanelSwipe(bool enabled) async {
    state = state.copyWith(quickPanelSwipe: enabled);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_kQuickPanelSwipe, enabled);
  }

  Future<void> setPreferredModelId(String? modelId) async {
    final clean = modelId?.trim();
    final value = (clean == null || clean.isEmpty) ? null : clean;
    state = state.copyWith(preferredModelId: () => value);
    final prefs = await SharedPreferences.getInstance();
    if (value == null) {
      await prefs.remove(_kPreferredModel);
    } else {
      await prefs.setString(_kPreferredModel, value);
    }
  }

  Future<void> setPreferredThoughtLevel(String? level) async {
    final clean = level?.trim();
    final value = (clean == null || clean.isEmpty) ? null : clean;
    state = state.copyWith(preferredThoughtLevel: () => value);
    final prefs = await SharedPreferences.getInstance();
    if (value == null) {
      await prefs.remove(_kPreferredThought);
    } else {
      await prefs.setString(_kPreferredThought, value);
    }
  }

  Future<void> setAuthConfig({
    required LocalAuthMode mode,
    String? apiKey,
    String? customBaseUrl,
  }) async {
    final nextKey = apiKey ?? state.apiKey;
    final nextBase = customBaseUrl ?? state.customBaseUrl;
    state = state.copyWith(
      authMode: mode,
      apiKey: nextKey,
      customBaseUrl: nextBase,
    );
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_kAuthMode, mode.wireValue);
    await prefs.setString(_kBaseUrl, nextBase);
    try {
      if (nextKey.trim().isEmpty) {
        await ref.read(secureStorageProvider).delete(key: _kApiKey);
      } else {
        await ref.read(secureStorageProvider).write(
          key: _kApiKey,
          value: nextKey.trim(),
        );
      }
    } catch (_) {}
  }
}

final settingsProvider = NotifierProvider<SettingsController, AppSettings>(
  SettingsController.new,
);
