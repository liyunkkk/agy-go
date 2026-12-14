// Adapted from DSH Go (AGPL-3.0) — see THIRD_PARTY_NOTICES.md.

import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import 'runtime/runtime_models.dart';
import 'state/chat_state.dart';
import 'state/connection_state.dart';
import 'state/live_activity_state.dart';
import 'state/pet_state.dart';
import 'state/phone_state.dart';
import 'state/runtime_state.dart';
import 'state/settings_state.dart';
import 'ui/common/side_insets.dart';
import 'ui/launch/launch_overlay.dart';
import 'ui/shell/home_shell.dart';
import 'ui/theme/theme.dart';

final _backgroundKeepAliveNeededProvider = Provider<bool>((ref) {
  final chatBusy = ref.watch(
    chatProvider.select((c) => c.hasAnyRunningSession),
  );
  final virtualDisplayActive = ref.watch(
    phoneControlProvider.select(
      (p) => p.enabled && p.virtualDisplays.isNotEmpty,
    ),
  );
  return chatBusy || virtualDisplayActive;
});

class AgyGoApp extends ConsumerStatefulWidget {
  const AgyGoApp({
    super.key,
    this.home,
    this.showLaunchOverlay = false,
  });

  /// Replaces [HomeShell] in widget tests.
  final Widget? home;

  /// True on real Android cold launches when the launch animation is enabled.
  final bool showLaunchOverlay;

  @override
  ConsumerState<AgyGoApp> createState() => _AgyGoAppState();
}

class _AgyGoAppState extends ConsumerState<AgyGoApp>
    with WidgetsBindingObserver {
  static const _systemChannel = MethodChannel('agy/system');

  AppAccent? _accent;
  GlassMaterialStyle? _glassStyle;
  double? _glassTransparency;
  bool? _liquidDispersion;
  double? _liquidIntensity;
  bool? _instantPages;
  bool? _fluid;
  bool? _hideStatusBar;
  bool? _keepScreenOn;
  bool? _bgKeepAlive;
  ProviderSubscription<bool>? _keepAliveSub;
  late ThemeData _light;
  late ThemeData _dark;
  bool _settled = false;
  late bool _launchOverlayVisible =
      widget.showLaunchOverlay && widget.home == null;
  final _layersKey = GlobalKey(debugLabel: 'agy app layers');

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    // Sync keep-alive synchronously on provider changes so finishing a turn while the
    // screen is off (no Flutter Vsync frames) still releases CPU & kernel wake locks
    // immediately instead of waiting until screen-on.
    _keepAliveSub = ref.listenManual<bool>(
      _backgroundKeepAliveNeededProvider,
      (prev, next) => _syncBackgroundKeepAlive(next),
      fireImmediately: true,
    );
  }

  @override
  void dispose() {
    _keepAliveSub?.close();
    _keepAliveSub = null;
    if (_keepScreenOn == true) {
      unawaited(
        _systemChannel
            .invokeMethod<bool>('setKeepScreenOn', {'enabled': false})
            .catchError((_) => false),
      );
    }
    if (_bgKeepAlive == true) {
      unawaited(
        _systemChannel
            .invokeMethod<bool>('setBackgroundKeepAlive', {'active': false})
            .catchError((_) => false),
      );
    }
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final fg = state == AppLifecycleState.resumed;
    ref.read(appForegroundProvider.notifier).setForeground(fg);
    if (fg) {
      ref.invalidate(liveActivityStatusProvider);
      unawaited(ref.read(phoneControlProvider.notifier).refresh());
      unawaited(ref.read(petSettingsProvider.notifier).refreshPermission());
      // Recover cleanly if Android froze the loopback socket or killed the runtime while backgrounded.
      final rt = ref.read(localRuntimeProvider);
      final conn = ref.read(activeConnectionProvider);
      if (rt.status.isRunning && (conn.hasError || (!conn.isLoading && conn.value == null))) {
        ref.read(activeConnectionProvider.notifier).reconnect();
      } else if (rt.hydrated &&
          rt.status.phase == RuntimePhase.error &&
          ref.read(settingsProvider).autoStartLocalEngine) {
        unawaited(ref.read(localRuntimeProvider.notifier).start());
      }
    }
  }

  @override
  void didChangeAccessibilityFeatures() => setState(() {});

  void _syncStatusBar(bool hide) {
    if (_hideStatusBar == hide) return;
    _hideStatusBar = hide;
    unawaited(
      SystemChrome.setEnabledSystemUIMode(
        hide ? SystemUiMode.manual : SystemUiMode.edgeToEdge,
        overlays: hide ? const [SystemUiOverlay.bottom] : SystemUiOverlay.values,
      ),
    );
    unawaited(
      _systemChannel
          .invokeMethod<bool>('setHideStatusBar', {'enabled': hide})
          .catchError((_) => false),
    );
  }

  void _syncKeepScreenOn(bool enabled) {
    if (_keepScreenOn == enabled) return;
    _keepScreenOn = enabled;
    unawaited(
      _systemChannel
          .invokeMethod<bool>('setKeepScreenOn', {'enabled': enabled})
          .catchError((_) => false),
    );
  }

  void _syncBackgroundKeepAlive(bool active) {
    if (_bgKeepAlive == active) return;
    _bgKeepAlive = active;
    unawaited(
      _systemChannel
          .invokeMethod<bool>('setBackgroundKeepAlive', {'active': active})
          .catchError((_) => false),
    );
  }

  bool _animateThemeChange = true;

  void _ensureThemes({
    required AppAccent accent,
    required GlassMaterialStyle glassStyle,
    required double glassTransparency,
    required bool liquidDispersion,
    required double liquidIntensity,
    required bool instantPages,
    required bool fluid,
  }) {
    if (accent == _accent &&
        glassStyle == _glassStyle &&
        glassTransparency == _glassTransparency &&
        liquidDispersion == _liquidDispersion &&
        liquidIntensity == _liquidIntensity &&
        instantPages == _instantPages &&
        fluid == _fluid) {
      return;
    }
    // Continuous slider tweaks (transparency / intensity) should apply immediately
    // in 1 frame instead of restarting a 240ms full-app ThemeData.lerp rebuild storm.
    final discreteChanged =
        _accent == null || accent != _accent || glassStyle != _glassStyle;
    _animateThemeChange = discreteChanged;
    _accent = accent;
    _glassStyle = glassStyle;
    _glassTransparency = glassTransparency;
    _liquidDispersion = liquidDispersion;
    _liquidIntensity = liquidIntensity;
    _instantPages = instantPages;
    _fluid = fluid;
    _light = buildLightTheme(
      accent: accent,
      glassStyle: glassStyle,
      glassTransparency: glassTransparency,
      liquidDispersion: liquidDispersion,
      liquidIntensity: liquidIntensity,
      glyphLocale: const Locale('zh', 'CN'),
      instantPages: instantPages,
      fluid: fluid,
    );
    _dark = buildDarkTheme(
      accent: accent,
      glassStyle: glassStyle,
      glassTransparency: glassTransparency,
      liquidDispersion: liquidDispersion,
      liquidIntensity: liquidIntensity,
      glyphLocale: const Locale('zh', 'CN'),
      instantPages: instantPages,
      fluid: fluid,
    );
  }

  @override
  Widget build(BuildContext context) {
    ref.watch(liveActivityBridgeProvider);
    ref.watch(petOverlayBridgeProvider);
    final settings = ref.watch(settingsProvider);
    final foreground = ref.watch(appForegroundProvider);
    final chatBusy = ref.watch(
      chatProvider.select((c) => c.hasAnyRunningSession),
    );
    final reduced = WidgetsBinding
        .instance
        .platformDispatcher
        .accessibilityFeatures
        .disableAnimations;
    final fluid = settings.fluidMotion && !reduced;

    _syncStatusBar(settings.hideStatusBar);
    _syncKeepScreenOn(
      settings.keepScreenOnWhileRunning && foreground && chatBusy,
    );
    _ensureThemes(
      accent: AppAccent.fromId(settings.accent),
      glassStyle: settings.glassStyle,
      glassTransparency: settings.glassTransparency,
      liquidDispersion: settings.liquidDispersion,
      liquidIntensity: settings.liquidIntensity,
      instantPages: reduced,
      fluid: fluid,
    );

    if (settings.loaded && !_settled) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _settled = true);
    }

    return MaterialApp(
      title: 'AGY Go',
      debugShowCheckedModeBanner: false,
      theme: _light,
      darkTheme: _dark,
      themeMode: settings.themeMode,
      themeAnimationStyle: _settled && !reduced && _animateThemeChange
          ? const AnimationStyle(
              duration: AppMotion.standard,
              curve: AppMotion.std,
            )
          : const AnimationStyle(duration: Duration.zero),
      locale: settings.locale ?? const Locale('zh', 'CN'),
      supportedLocales: const [Locale('zh', 'CN'), Locale('en')],
      localizationsDelegates: GlobalMaterialLocalizations.delegates,
      builder: (context, child) => AppWallpaperScope(
        path: settings.wallpaperPath,
        opacity: settings.wallpaperOpacity,
        child: AppMotionScope(
          key: _layersKey,
          fluid: fluid,
          child: Stack(
            fit: StackFit.expand,
            children: [
              MirroredSideInsets(child: child!),
              if (_launchOverlayVisible)
                LaunchOverlay(
                  onFinished: () {
                    if (mounted) {
                      setState(() => _launchOverlayVisible = false);
                    }
                  },
                ),
            ],
          ),
        ),
      ),
      home: widget.home ?? const HomeShell(),
    );
  }
}
