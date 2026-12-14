import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../runtime/runtime_models.dart';
import '../../state/connection_state.dart';
import '../../state/hosts_state.dart';
import '../../state/runtime_state.dart';
import '../../state/settings_state.dart';
import '../theme/theme.dart';

/// Seamless cold-launch overlay that covers parallel on-device engine startup
/// (`LaunchStart.kt`) and fades smoothly into the ready chat workspace once the
/// local ACP connection is established (or on tap anywhere, with no skip button).
class LaunchOverlay extends ConsumerStatefulWidget {
  const LaunchOverlay({
    super.key,
    required this.onFinished,
    this.minDuration = const Duration(milliseconds: 900),
    this.maxDuration = const Duration(seconds: 6),
    this.exitDuration = const Duration(milliseconds: 320),
  });

  final VoidCallback onFinished;
  final Duration minDuration;
  final Duration maxDuration;
  final Duration exitDuration;

  /// Probes the Android host before frame 0 so cold-launch coverage mounts with
  /// zero flicker while tests and warm resumes bypass the overlay cleanly.
  static Future<bool> probeNativeColdLaunch({
    MethodChannel channel = const MethodChannel('agy/system'),
  }) async {
    try {
      final raw = await channel
          .invokeMethod<Map<Object?, Object?>>('getLaunchState')
          .timeout(const Duration(milliseconds: 250));
      return raw?['showOverlay'] == true;
    } catch (_) {
      return false;
    }
  }

  @override
  ConsumerState<LaunchOverlay> createState() => _LaunchOverlayState();
}

class _LaunchOverlayState extends ConsumerState<LaunchOverlay>
    with TickerProviderStateMixin {
  late final AnimationController _intro;
  late final AnimationController _orbit;
  late final AnimationController _exit;

  Timer? _minTimer;
  Timer? _maxTimer;
  bool _minElapsed = false;
  bool _ready = false;
  bool _exiting = false;
  bool _done = false;

  @override
  void initState() {
    super.initState();
    _intro = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 680),
    )..forward();
    _orbit = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 4200),
    )..repeat();
    _exit = AnimationController(
      vsync: this,
      duration: widget.exitDuration,
    );
    _exit.addStatusListener((status) {
      if (status == AnimationStatus.completed && !_done) {
        _done = true;
        widget.onFinished();
      }
    });

    if (widget.minDuration <= Duration.zero) {
      _minElapsed = true;
    } else {
      _minTimer = Timer(widget.minDuration, () {
        if (!mounted) return;
        _minElapsed = true;
        if (_ready) _beginExit();
      });
    }
    _maxTimer = Timer(widget.maxDuration, () {
      if (!mounted) return;
      _beginExit();
    });
  }

  @override
  void dispose() {
    _minTimer?.cancel();
    _maxTimer?.cancel();
    _intro.dispose();
    _orbit.dispose();
    _exit.dispose();
    super.dispose();
  }

  void _beginExit({bool immediate = false}) {
    if (_exiting || _done) return;
    _exiting = true;
    _minTimer?.cancel();
    _maxTimer?.cancel();
    if (immediate || widget.exitDuration <= Duration.zero) {
      _done = true;
      widget.onFinished();
      return;
    }
    unawaited(_exit.forward());
  }

  void _markReady({bool bypassMin = false}) {
    _ready = true;
    if (_minElapsed || bypassMin) {
      _beginExit();
    }
  }

  @override
  Widget build(BuildContext context) {
    final settings = ref.watch(settingsProvider);
    final hosts = ref.watch(hostsProvider);
    final runtime = ref.watch(localRuntimeProvider);
    final conn = ref.watch(activeConnectionProvider);
    final reduced = MediaQuery.disableAnimationsOf(context);

    final isLocalHost = !hosts.loaded || hosts.active.isLocal;
    final hasLiveConnection = conn.value != null;
    final runtimeTerminal =
        runtime.hydrated &&
        (runtime.status.phase == RuntimePhase.error ||
            (runtime.status.phase == RuntimePhase.notInstalled &&
                runtime.status.error != null));

    final String statusLabel;
    if (hasLiveConnection) {
      statusLabel = '引擎已就绪';
    } else if (!isLocalHost) {
      statusLabel = '准备进入工作区…';
    } else if (runtimeTerminal) {
      statusLabel = '正在进入主界面…';
    } else if (runtime.status.isRunning) {
      statusLabel = '正在连接本机引擎…';
    } else if (runtime.status.phase == RuntimePhase.installing) {
      statusLabel = '正在准备运行环境…';
    } else {
      statusLabel = '正在启动本机引擎…';
    }

    if (settings.loaded && !settings.launchAnimationEnabled) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _beginExit(immediate: true);
      });
    } else if (hasLiveConnection ||
        (hosts.loaded && !hosts.active.isLocal) ||
        (settings.loaded && !settings.autoStartLocalEngine) ||
        runtimeTerminal ||
        conn.hasError) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) {
          _markReady(bypassMin: reduced || runtimeTerminal);
        }
      });
    }

    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final colors = DshColors.of(context);
    final surfaces = DshSurfaces.of(context);
    final dark = theme.brightness == Brightness.dark;
    final accent = surfaces.accent.seedFor(theme.brightness);

    return AnimatedBuilder(
      animation: Listenable.merge([_intro, _orbit, _exit]),
      builder: (context, _) {
        final exitT = Curves.easeOutCubic.transform(_exit.value);
        final opacity = (1.0 - exitT).clamp(0.0, 1.0);
        final scale = 1.0 + exitT * 0.045;
        final introScale = reduced
            ? 1.0
            : Curves.easeOutBack.transform(_intro.value).clamp(0.86, 1.04);
        final introFade = reduced
            ? 1.0
            : Curves.easeOut.transform(_intro.value).clamp(0.0, 1.0);
        final phase = reduced ? 0.0 : _orbit.value;

        return IgnorePointer(
          ignoring: _exiting,
          child: Opacity(
            opacity: opacity,
            child: Transform.scale(
              scale: scale,
              child: GestureDetector(
                key: const ValueKey('launch-overlay-surface'),
                behavior: HitTestBehavior.opaque,
                onTap: () => _beginExit(),
                child: ColoredBox(
                  color: scheme.surface,
                  child: Stack(
                    fit: StackFit.expand,
                    children: [
                      // Soft ambient prism aura matching the app's backdrop tone.
                      CustomPaint(
                        painter: _LaunchAuraPainter(
                          accent: accent,
                          secondary: scheme.tertiary,
                          dark: dark,
                          phase: phase,
                        ),
                      ),
                      SafeArea(
                        child: Column(
                          children: [
                            const Spacer(flex: 5),
                            Opacity(
                              opacity: introFade,
                              child: Transform.scale(
                                scale: introScale,
                                child: Column(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    SizedBox(
                                      width: 108,
                                      height: 108,
                                      child: CustomPaint(
                                        painter: _AntigravityEmblemPainter(
                                          accent: accent,
                                          secondary: scheme.tertiary,
                                          surface: scheme.surface,
                                          dark: dark,
                                          phase: phase,
                                        ),
                                      ),
                                    ),
                                    const SizedBox(height: 18),
                                    Text(
                                      'AGY Go',
                                      style: theme.textTheme.headlineSmall
                                          ?.copyWith(
                                            fontWeight: FontWeight.w700,
                                            letterSpacing: 0.4,
                                            color: scheme.onSurface,
                                          ),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                            const Spacer(flex: 5),
                            Padding(
                              padding: const EdgeInsets.only(bottom: 36),
                              child: AnimatedSwitcher(
                                duration: const Duration(milliseconds: 220),
                                child: Row(
                                  key: ValueKey(statusLabel),
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Container(
                                      width: 7,
                                      height: 7,
                                      decoration: BoxDecoration(
                                        shape: BoxShape.circle,
                                        color: hasLiveConnection
                                            ? colors.success
                                            : accent.withValues(
                                                alpha: 0.55 +
                                                    0.45 *
                                                        (0.5 +
                                                            0.5 *
                                                                math.sin(
                                                                  phase *
                                                                      math.pi *
                                                                      2,
                                                                )),
                                              ),
                                      ),
                                    ),
                                    const SizedBox(width: 8),
                                    Text(
                                      statusLabel,
                                      style: theme.textTheme.bodySmall
                                          ?.copyWith(
                                            color: scheme.onSurfaceVariant,
                                            letterSpacing: 0.2,
                                          ),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}

class _LaunchAuraPainter extends CustomPainter {
  const _LaunchAuraPainter({
    required this.accent,
    required this.secondary,
    required this.dark,
    required this.phase,
  });

  final Color accent;
  final Color secondary;
  final bool dark;
  final double phase;

  @override
  void paint(Canvas canvas, Size size) {
    final longest = math.max(size.width, size.height);
    final drift = math.sin(phase * math.pi * 2) * 18;
    final topCenter = Offset(size.width * 0.85, size.height * 0.14 + drift);
    final bottomCenter = Offset(size.width * 0.16, size.height * 0.86 - drift);
    final alpha1 = dark ? 0.16 : 0.13;
    final alpha2 = dark ? 0.12 : 0.10;

    final p1 = Paint()
      ..shader = RadialGradient(
        colors: [accent.withValues(alpha: alpha1), accent.withValues(alpha: 0)],
      ).createShader(Rect.fromCircle(center: topCenter, radius: longest * 0.55));
    canvas.drawRect(Offset.zero & size, p1);

    final p2 = Paint()
      ..shader = RadialGradient(
        colors: [
          secondary.withValues(alpha: alpha2),
          secondary.withValues(alpha: 0),
        ],
      ).createShader(
        Rect.fromCircle(center: bottomCenter, radius: longest * 0.50),
      );
    canvas.drawRect(Offset.zero & size, p2);
  }

  @override
  bool shouldRepaint(_LaunchAuraPainter old) =>
      old.phase != phase || old.accent != accent || old.dark != dark;
}

class _AntigravityEmblemPainter extends CustomPainter {
  const _AntigravityEmblemPainter({
    required this.accent,
    required this.secondary,
    required this.surface,
    required this.dark,
    required this.phase,
  });

  final Color accent;
  final Color secondary;
  final Color surface;
  final bool dark;
  final double phase;

  @override
  void paint(Canvas canvas, Size size) {
    final center = Offset(size.width / 2, size.height / 2);
    final radius = size.shortestSide * 0.44;
    final pulse = 0.5 + 0.5 * math.sin(phase * math.pi * 2);

    // Soft pulsing glow behind emblem.
    final haloPaint = Paint()
      ..shader = RadialGradient(
        colors: [
          accent.withValues(alpha: (dark ? 0.30 : 0.22) + pulse * 0.08),
          accent.withValues(alpha: 0),
        ],
      ).createShader(Rect.fromCircle(center: center, radius: radius * 1.35));
    canvas.drawCircle(center, radius * 1.35, haloPaint);

    // Delicate orbital ring.
    final ringPaint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.4
      ..color = accent.withValues(alpha: dark ? 0.34 : 0.28);
    canvas.drawCircle(center, radius * 0.92, ringPaint);

    // Orbiting highlight arc + glowing bead.
    final angle = phase * math.pi * 2 - math.pi / 2;
    final arcPaint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2.2
      ..strokeCap = StrokeCap.round
      ..shader = SweepGradient(
        startAngle: 0,
        endAngle: math.pi * 2,
        colors: [
          accent.withValues(alpha: 0),
          accent.withValues(alpha: 0.78),
          secondary.withValues(alpha: 0.9),
          accent.withValues(alpha: 0),
        ],
        stops: const [0.0, 0.22, 0.32, 0.45],
        transform: GradientRotation(angle - 0.8),
      ).createShader(Rect.fromCircle(center: center, radius: radius * 0.92));
    canvas.drawCircle(center, radius * 0.92, arcPaint);

    final bead = Offset(
      center.dx + math.cos(angle) * radius * 0.92,
      center.dy + math.sin(angle) * radius * 0.92,
    );
    canvas.drawCircle(
      bead,
      3.2,
      Paint()..color = Color.lerp(accent, secondary, 0.4)!,
    );

    // Crisp 4-point Antigravity star.
    final starR = radius * (0.56 + pulse * 0.03);
    final inner = starR * 0.24;
    final star = Path()
      ..moveTo(center.dx, center.dy - starR)
      ..quadraticBezierTo(
        center.dx + inner * 0.55,
        center.dy - inner * 0.55,
        center.dx + starR,
        center.dy,
      )
      ..quadraticBezierTo(
        center.dx + inner * 0.55,
        center.dy + inner * 0.55,
        center.dx,
        center.dy + starR,
      )
      ..quadraticBezierTo(
        center.dx - inner * 0.55,
        center.dy + inner * 0.55,
        center.dx - starR,
        center.dy,
      )
      ..quadraticBezierTo(
        center.dx - inner * 0.55,
        center.dy - inner * 0.55,
        center.dx,
        center.dy - starR,
      )
      ..close();

    final starPaint = Paint()
      ..shader = LinearGradient(
        begin: Alignment.topLeft,
        end: Alignment.bottomRight,
        colors: [
          accent,
          Color.lerp(accent, secondary, 0.55)!,
        ],
      ).createShader(Rect.fromCircle(center: center, radius: starR));
    canvas.drawPath(star, starPaint);

    // Subtle specular core dot.
    canvas.drawCircle(
      center,
      starR * 0.11,
      Paint()..color = surface.withValues(alpha: dark ? 0.55 : 0.72),
    );
  }

  @override
  bool shouldRepaint(_AntigravityEmblemPainter old) =>
      old.phase != phase || old.accent != accent || old.dark != dark;
}
