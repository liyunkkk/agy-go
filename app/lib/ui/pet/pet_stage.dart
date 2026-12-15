import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/rendering.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../state/pet_state.dart';
import '../../state/settings_state.dart';
import '../theme/theme.dart';
import 'pet_perch.dart';
import 'starling_pet.dart';

/// Shared geometry and animation constants.
abstract final class PetPerchMetrics {
  /// Minimum inset from either rounded end of the active perch capsule.
  static const double endInset = 14.0;

  /// Minimum clearance kept between the pet sprite's outer edge and the stage's
  /// left/right boundaries so 极其喵 can never drift or clip off-screen.
  static const double stageEdgeMargin = 4.0;

  /// Horizontal expansion on each side of a [PetAvoid] control (e.g. jump pill).
  static const double avoidGap = 8.0;

  /// Parabolic hop arc peak height when switching between stacked perches.
  static const double hopHeight = 18.0;
  static const Duration hopDuration = Duration(milliseconds: 360);

  /// Calm stroll speed along the active perch capsule (logical dp/sec).
  static const double walkSpeed = 30.0;

  /// Pulling higher than this above the perch triggers the slow floaty landing.
  static const double liftFallThreshold = 26.0;
  static const double maxLift = 150.0;

  /// Exact bottom-padding alignment measured from the v13 `72×72` sprite cells
  /// so 极其喵's boots & star-pillow sit flush on the glass top edge.
  static const double baselineOffsetFraction = 0.075;
}

/// Returns the valid horizontal `(lo, hi)` foot-center range in perch-local
/// coordinates for a perch of [perchWidth] and sprite of [petSize].
///
/// When both [stageWidth] and [perchLeftInStage] are provided, also clamps the
/// range so the full `petSize` sprite stays strictly within
/// `[stageEdgeMargin, stageWidth - stageEdgeMargin]` in stage coordinates.
(double, double) perchHorizontalRange({
  required double perchWidth,
  required double petSize,
  double? perchLeftInStage,
  double? stageWidth,
  double endInset = PetPerchMetrics.endInset,
  double stageEdgeMargin = PetPerchMetrics.stageEdgeMargin,
}) {
  final halfBody = petSize * 0.34;
  var lo = endInset + halfBody;
  var hi = perchWidth - endInset - halfBody;
  if (hi <= lo) {
    final mid = perchWidth / 2;
    lo = mid;
    hi = mid;
  }
  if (stageWidth != null &&
      perchLeftInStage != null &&
      stageWidth.isFinite &&
      stageWidth > 0) {
    final halfSprite = petSize / 2;
    final stageLo = (stageEdgeMargin + halfSprite) - perchLeftInStage;
    final stageHi =
        (stageWidth - stageEdgeMargin - halfSprite) - perchLeftInStage;
    if (stageLo <= stageHi) {
      lo = lo.clamp(stageLo, stageHi);
      hi = hi.clamp(stageLo, stageHi);
      if (hi < lo) {
        final mid = (lo + hi) / 2;
        lo = mid;
        hi = mid;
      }
    } else {
      final center = stageWidth / 2 - perchLeftInStage;
      lo = center;
      hi = center;
    }
  }
  return (lo, hi);
}

/// Returns the maximum upward lift distance (logical dp, `>= 0`) above a perch
/// at [perchTopInStage] so 极其喵's head never clips off the top of the stage
/// or behind the status bar ([topSafeInset]).
double resolveMaxLiftAbovePerch({
  required double perchTopInStage,
  required double petSize,
  double topSafeInset = 0.0,
  double maxLift = PetPerchMetrics.maxLift,
}) {
  final baselineOffset = petSize * PetPerchMetrics.baselineOffsetFraction;
  final available =
      perchTopInStage + baselineOffset - petSize - (topSafeInset + 4.0);
  return available.clamp(0.0, maxLift);
}

/// Clamps [desiredX] (in perch-local coordinates) inside the perch's rounded
/// ends (and stage viewport when [stageWidth] is supplied) and steps cleanly
/// outside any overlapping [PetAvoid] rectangles (inflated by [avoidGap] on
/// each side, picking the nearer valid side).
double resolvePerchFootX({
  required double desiredX,
  required double perchWidth,
  required double perchLeftInStage,
  required double perchTopInStage,
  required double petSize,
  double? stageWidth,
  List<Rect> avoidRectsInStage = const [],
  double endInset = PetPerchMetrics.endInset,
  double avoidGap = PetPerchMetrics.avoidGap,
}) {
  final (lo, hi) = perchHorizontalRange(
    perchWidth: perchWidth,
    petSize: petSize,
    perchLeftInStage: perchLeftInStage,
    stageWidth: stageWidth,
    endInset: endInset,
  );
  var x = desiredX.clamp(lo, hi);
  if (hi <= lo || avoidRectsInStage.isEmpty) return x;

  final halfBody = petSize * 0.34;
  for (final avoid in avoidRectsInStage) {
    // Only step aside from controls that vertically overlap 极其喵's body.
    if (avoid.bottom <= perchTopInStage - petSize ||
        avoid.top >= perchTopInStage + 4.0) {
      continue;
    }
    final forbidLeft = avoid.left - perchLeftInStage - avoidGap - halfBody;
    final forbidRight = avoid.right - perchLeftInStage + avoidGap + halfBody;
    if (x > forbidLeft && x < forbidRight) {
      final canLeft = forbidLeft >= lo;
      final canRight = forbidRight <= hi;
      if (canLeft && canRight) {
        x = (x - forbidLeft).abs() <= (forbidRight - x).abs()
            ? forbidLeft
            : forbidRight;
      } else if (canLeft) {
        x = forbidLeft;
      } else if (canRight) {
        x = forbidRight;
      }
    }
  }
  return x.clamp(lo, hi);
}

/// Advances 极其喵's horizontal walk along the active perch by one frame [dt],
/// reversing direction cleanly upon touching either perch/stage edge or any
/// [PetAvoid] obstacle (at any frame rate / step size).
///
/// Returns `moved: false` if trapped with no room to move in either direction
/// so callers can fall back to [PetMood.idle] instead of animating in place.
({double x, bool facingRight, bool moved}) stepPerchWalk({
  required double curX,
  required bool facingRight,
  required double dt,
  required double perchWidth,
  required double perchLeftInStage,
  required double perchTopInStage,
  required double petSize,
  double? stageWidth,
  List<Rect> avoidRectsInStage = const [],
  double speed = PetPerchMetrics.walkSpeed,
}) {
  final (lo, hi) = perchHorizontalRange(
    perchWidth: perchWidth,
    petSize: petSize,
    perchLeftInStage: perchLeftInStage,
    stageWidth: stageWidth,
  );
  if (hi - lo <= 6.0 || dt <= 0.0) {
    return (x: curX.clamp(lo, hi), facingRight: facingRight, moved: false);
  }

  final clampedCur = curX.clamp(lo, hi);
  final step = speed * dt;
  var dirRight = facingRight;

  // Already flush against a boundary in our travel direction -> turn inward immediately.
  if (dirRight && clampedCur >= hi - 0.5) {
    dirRight = false;
  } else if (!dirRight && clampedCur <= lo + 0.5) {
    dirRight = true;
  }

  double tryStep(bool right) {
    final bounded = (clampedCur + (right ? step : -step)).clamp(lo, hi);
    return resolvePerchFootX(
      desiredX: bounded,
      perchWidth: perchWidth,
      perchLeftInStage: perchLeftInStage,
      perchTopInStage: perchTopInStage,
      petSize: petSize,
      stageWidth: stageWidth,
      avoidRectsInStage: avoidRectsInStage,
    );
  }

  var nextX = tryStep(dirRight);
  final blockedForward = dirRight
      ? (nextX <= clampedCur + 0.01)
      : (nextX >= clampedCur - 0.01);

  if (blockedForward) {
    dirRight = !dirRight;
    final bouncedX = tryStep(dirRight);
    final blockedReverse = dirRight
        ? (bouncedX <= clampedCur + 0.01)
        : (bouncedX >= clampedCur - 0.01);
    if (blockedReverse) {
      return (x: clampedCur, facingRight: dirRight, moved: false);
    }
    nextX = bouncedX;
  }

  // Flip immediately on reaching either boundary so the sprite turns inward.
  if (dirRight && nextX >= hi - 0.5) {
    dirRight = false;
  } else if (!dirRight && nextX <= lo + 0.5) {
    dirRight = true;
  }

  return (x: nextX, facingRight: dirRight, moved: true);
}

/// Wraps the chat page so bottom capsules (`ComposerBar`, status strip, banners)
/// register via [PetPerch], jump-to-bottom buttons register via [PetAvoid], and
/// popovers (`/` slash menu, `@` mention picker) register via [PetCover].
class PetStage extends StatefulWidget {
  const PetStage({super.key, required this.child});

  final Widget child;

  @override
  State<PetStage> createState() => _PetStageState();
}

class _PetStageState extends State<PetStage> {
  final PerchRegistry _registry = PerchRegistry();
  final ValueNotifier<bool> _scrolling = ValueNotifier<bool>(false);

  @override
  void dispose() {
    _registry.dispose();
    _scrolling.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return PetPerchScope(
      registry: _registry,
      child: NotificationListener<ScrollNotification>(
        onNotification: (n) {
          // Only track top-level chat list scrolls so transient nested
          // scrollables (EditableText / popovers) cannot leave _scrolling stuck.
          if (n.depth != 0) return false;
          if (n is UserScrollNotification) {
            _scrolling.value = n.direction != ScrollDirection.idle;
          } else if (n is ScrollEndNotification) {
            _scrolling.value = false;
          }
          return false;
        },
        child: NotificationListener<SizeChangedLayoutNotification>(
          onNotification: (_) {
            _registry.notifyGeometryChanged();
            return false;
          },
          child: Stack(
            fit: StackFit.expand,
            children: [
              SizeChangedLayoutNotifier(child: widget.child),
              Positioned.fill(
                child: PetPerchLayer(
                  registry: _registry,
                  scrolling: _scrolling,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Renders 极其喵 glued via [CompositedTransformFollower] to the topmost
/// active [PetPerch] in [registry], handling parabolic hops between perches,
/// avoid-zone stepping, cover fading, perch-bounded idle walks, and floaty
/// drag-lift/landing interruption recovery.
class PetPerchLayer extends ConsumerStatefulWidget {
  const PetPerchLayer({
    super.key,
    required this.registry,
    this.scrolling,
  });

  final PerchRegistry registry;
  final ValueNotifier<bool>? scrolling;

  @override
  ConsumerState<PetPerchLayer> createState() => PetPerchLayerState();
}

class PetPerchLayerState extends ConsumerState<PetPerchLayer>
    with TickerProviderStateMixin {
  PerchSpot? _spot;
  List<Rect> _avoids = const [];
  bool _covered = false;
  bool _polling = false;
  Offset? _lastFootInStage;
  Size? _stageSize;

  // Parabolic hop between stacked perches (e.g. composer <-> status strip).
  late final AnimationController _hop = AnimationController(
    vsync: this,
    value: 1.0,
    duration: PetPerchMetrics.hopDuration,
  )..addListener(_onHopTick);
  Offset _hopFrom = Offset.zero;

  // Perch-bounded drag, slow floaty landing, walk stroll, and micro-fx.
  double? _activeFootX;
  double _dragLiftY = 0.0; // negative = lifted above perch
  double _fallVy = 0.0;
  bool _bouncedOnce = false;
  double _landSquash = 0.0;
  double _pokeBounce = 0.0;
  bool _facingRight = true;
  bool _walkBlocked = false;
  double _keyboardInset = 0.0;

  Ticker? _physicsTicker;
  Duration _lastTick = Duration.zero;

  int _lastSeenBubbleSeq = 0;
  String? _activeBubble;
  double _bubbleRemainingSec = 0.0;

  @visibleForTesting
  PerchKind? get activePerchKind => _spot?.kind;

  @visibleForTesting
  bool get isCovered => _covered;

  @visibleForTesting
  double? get resolvedFootX => _spot == null ? null : _currentFootX(_spot!);

  @visibleForTesting
  bool get isFacingRight => _facingRight;

  @override
  void initState() {
    super.initState();
    widget.registry.addListener(_schedulePoll);
    widget.scrolling?.addListener(_onScrollingChanged);
    FocusManager.instance.addListener(_onFocusChanged);
    _schedulePoll();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // Re-poll when screen size or keyboard viewInsets change.
    MediaQuery.sizeOf(context);
    _keyboardInset = MediaQuery.viewInsetsOf(context).bottom;
    _schedulePoll();
  }

  @override
  void didUpdateWidget(covariant PetPerchLayer oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.registry != widget.registry) {
      oldWidget.registry.removeListener(_schedulePoll);
      widget.registry.addListener(_schedulePoll);
      _schedulePoll();
    }
    if (oldWidget.scrolling != widget.scrolling) {
      oldWidget.scrolling?.removeListener(_onScrollingChanged);
      widget.scrolling?.addListener(_onScrollingChanged);
    }
  }

  @override
  void dispose() {
    widget.registry.removeListener(_schedulePoll);
    widget.scrolling?.removeListener(_onScrollingChanged);
    FocusManager.instance.removeListener(_onFocusChanged);
    widget.registry.occupied.value = null;
    widget.registry.leading.value = false;
    _hop.removeListener(_onHopTick);
    _hop.dispose();
    _physicsTicker?.dispose();
    super.dispose();
  }

  void _onScrollingChanged() {
    if (mounted) setState(() {});
  }

  void _onFocusChanged() {
    if (mounted && _keyboardInset > 0) setState(() {});
  }

  void _onHopTick() {
    if (mounted) setState(() {});
  }

  void _schedulePoll() {
    if (_polling || !mounted) return;
    _polling = true;
    SchedulerBinding.instance.addPostFrameCallback(_poll);
  }

  void _poll(Duration _) {
    _polling = false;
    if (!mounted) return;
    final stageBox = context.findRenderObject();
    if (stageBox is! RenderBox || !stageBox.hasSize || !stageBox.attached) {
      return;
    }
    _stageSize = stageBox.size;

    final settings = ref.read(petSettingsProvider);
    final action = ref.read(petActionProvider);
    final spots = widget.registry.spots(stageBox);
    PerchSpot? topmost;
    for (final s in spots) {
      if (topmost == null || s.rect.top < topmost.rect.top - 0.5) {
        topmost = s;
      }
    }
    final avoids = widget.registry.avoids(stageBox);
    final covered = widget.registry.covered;

    final oldSpot = _spot;
    final perchSwitched = topmost?.perch != oldSpot?.perch;
    final geometryChanged = perchSwitched ||
        (topmost != null &&
            oldSpot != null &&
            ((topmost.rect.width - oldSpot.rect.width).abs() > 0.5 ||
                (topmost.rect.left - oldSpot.rect.left).abs() > 0.5 ||
                (topmost.rect.top - oldSpot.rect.top).abs() > 0.5)) ||
        covered != _covered ||
        !_sameRects(avoids, _avoids);

    final showPet = settings.showInApp && topmost != null;
    if (widget.registry.leading.value != showPet) {
      widget.registry.leading.value = showPet;
    }
    final occupiedKind = (showPet && !covered) ? topmost.kind : null;
    if (widget.registry.occupied.value != occupiedKind) {
      widget.registry.occupied.value = occupiedKind;
    }

    final petSize = settings.petSizeDp.toDouble().clamp(48.0, 112.0);
    ref
        .read(petHeadroomProvider.notifier)
        .set((showPet && !covered) ? petSize * 0.82 : 0.0);

    if (topmost == null && (action.isDragging || action.isFalling)) {
      _dragLiftY = 0.0;
      _fallVy = 0.0;
      _bouncedOnce = false;
      _activeFootX = null;
      ref.read(petActionProvider.notifier).cancelTransient();
    } else if (perchSwitched && topmost != null && oldSpot != null) {
      if (action.isDragging) {
        // Keep 极其喵 glued under the user's finger even if a strip/banner
        // mounts or unmounts mid-drag.
        _hop.value = 1.0;
        final (newLo, newHi) = perchHorizontalRange(
          perchWidth: topmost.rect.width,
          petSize: petSize,
          perchLeftInStage: topmost.rect.left,
          stageWidth: stageBox.size.width,
        );
        final curX = _activeFootX ??
            _computeFootXFor(
              oldSpot,
              avoids: const [],
              petSize: petSize,
              positionFraction: settings.perchPosition,
              stageWidth: stageBox.size.width,
            );
        _activeFootX =
            (curX + oldSpot.rect.left - topmost.rect.left).clamp(newLo, newHi);
        final topSafeInset = math.min(
          MediaQuery.paddingOf(context).top,
          stageBox.size.height * 0.25,
        );
        final newMaxLift = resolveMaxLiftAbovePerch(
          perchTopInStage: topmost.rect.top,
          petSize: petSize,
          topSafeInset: topSafeInset,
        );
        _dragLiftY = (_dragLiftY + oldSpot.rect.top - topmost.rect.top)
            .clamp(-newMaxLift, 0.0);
      } else if (_lastFootInStage != null) {
        final newFootX = _computeFootXFor(
          topmost,
          avoids: avoids,
          petSize: petSize,
          positionFraction: settings.perchPosition,
          stageWidth: stageBox.size.width,
        );
        final newFootInStage = topmost.rect.topLeft + Offset(newFootX, 0);
        _hopFrom = _lastFootInStage! - newFootInStage;
        if (AppMotion.reduced(context) ||
            _hopFrom.distance < 1.0 ||
            covered ||
            !settings.showInApp) {
          _hop.value = 1.0;
        } else {
          unawaited(_hop.forward(from: 0.0));
        }
        // Clear local walk offset when hopping to a differently-sized perch.
        if (!action.isFalling) {
          _activeFootX = null;
        }
      }
    } else if (geometryChanged && topmost != null && _activeFootX != null) {
      final (lo, hi) = perchHorizontalRange(
        perchWidth: topmost.rect.width,
        petSize: petSize,
        perchLeftInStage: topmost.rect.left,
        stageWidth: stageBox.size.width,
      );
      _activeFootX = _activeFootX!.clamp(lo, hi);
    }

    if (geometryChanged) {
      setState(() {
        _spot = topmost;
        _avoids = avoids;
        _covered = covered;
        _walkBlocked = false;
      });
    }

    final active = _spot;
    if (active != null) {
      final fx = _computeFootXFor(
        active,
        avoids: _avoids,
        petSize: petSize,
        positionFraction: settings.perchPosition,
        stageWidth: stageBox.size.width,
      );
      _lastFootInStage = active.rect.topLeft + Offset(fx, 0);
    } else {
      _lastFootInStage = null;
    }
  }

  static bool _sameRects(List<Rect> a, List<Rect> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if ((a[i].topLeft - b[i].topLeft).distance > 0.5 ||
          a[i].size != b[i].size) {
        return false;
      }
    }
    return true;
  }

  double _computeFootXFor(
    PerchSpot spot, {
    required List<Rect> avoids,
    required double petSize,
    required double positionFraction,
    double? stageWidth,
  }) {
    final desired = _activeFootX ?? (spot.rect.width * positionFraction);
    return resolvePerchFootX(
      desiredX: desired,
      perchWidth: spot.rect.width,
      perchLeftInStage: spot.rect.left,
      perchTopInStage: spot.rect.top,
      petSize: petSize,
      stageWidth: stageWidth ?? _stageSize?.width,
      avoidRectsInStage: avoids,
    );
  }

  double _currentFootX(PerchSpot spot) {
    final settings = ref.read(petSettingsProvider);
    final petSize = settings.petSizeDp.toDouble().clamp(48.0, 112.0);
    return _computeFootXFor(
      spot,
      avoids: _avoids,
      petSize: petSize,
      positionFraction: settings.perchPosition,
      stageWidth: _stageSize?.width,
    );
  }

  bool get _isUserTypingInComposer {
    if (!mounted || _keyboardInset <= 0) return false;
    // Only pause strolling while the soft keyboard is actually open and an
    // EditableText holds focus; retaining hidden focus after closing the
    // keyboard should not freeze the pet.
    final focus = FocusManager.instance.primaryFocus;
    final ctx = focus?.context;
    if (ctx == null) return false;
    return ctx.widget is EditableText ||
        ctx.findAncestorWidgetOfExactType<EditableText>() != null;
  }

  void _syncPhysicsTicker({
    required bool reduced,
    required bool canWalk,
    required bool isFalling,
  }) {
    final needsTick = !reduced &&
        (canWalk ||
            isFalling ||
            _landSquash > 0.001 ||
            _pokeBounce > 0.001 ||
            _bubbleRemainingSec > 0.001);
    if (needsTick) {
      _physicsTicker ??= createTicker(_onPhysicsTick);
      if (!_physicsTicker!.isActive) {
        _lastTick = Duration.zero;
        _physicsTicker!.start();
      }
    } else {
      _physicsTicker?.stop();
    }
  }

  void _onPhysicsTick(Duration elapsed) {
    if (_lastTick == Duration.zero) {
      _lastTick = elapsed;
      return;
    }
    final dt = ((elapsed - _lastTick).inMicroseconds / 1000000.0).clamp(
      0.0,
      0.05,
    );
    _lastTick = elapsed;
    if (!mounted) return;

    final action = ref.read(petActionProvider);
    final settings = ref.read(petSettingsProvider);
    final petSize = settings.petSizeDp.toDouble().clamp(48.0, 112.0);
    final spot = _spot;
    final stageW = _stageSize?.width;
    var changed = false;

    // 1. Slow floaty landing back down onto the active perch top edge
    if (action.isFalling) {
      _fallVy = math.min(160.0, _fallVy + 215.0 * dt);
      _dragLiftY += _fallVy * dt;
      changed = true;
      if (_dragLiftY >= 0.0) {
        _dragLiftY = 0.0;
        if (!_bouncedOnce && _fallVy > 58.0) {
          _bouncedOnce = true;
          _fallVy = -_fallVy * 0.24;
          _landSquash = 0.85;
        } else {
          _fallVy = 0.0;
          _bouncedOnce = false;
          _landSquash = 1.0;
          _activeFootX = null;
          ref.read(petActionProvider.notifier).finishLanding();
        }
      }
    } else if (spot != null &&
        action.effectiveMood == PetMood.walk &&
        !action.isDragging &&
        !_covered &&
        !_isUserTypingInComposer &&
        !(widget.scrolling?.value ?? false)) {
      // 2. Calm horizontal stroll bounded by the active perch capsule & stage
      final cur = _activeFootX ?? _currentFootX(spot);
      final step = stepPerchWalk(
        curX: cur,
        facingRight: _facingRight,
        dt: dt,
        perchWidth: spot.rect.width,
        perchLeftInStage: spot.rect.left,
        perchTopInStage: spot.rect.top,
        petSize: petSize,
        stageWidth: stageW,
        avoidRectsInStage: _avoids,
      );
      if (step.moved) {
        _activeFootX = step.x;
        _facingRight = step.facingRight;
        _walkBlocked = false;
        changed = true;
      } else if (!_walkBlocked) {
        _walkBlocked = true;
        changed = true;
      }
    } else if (_walkBlocked && action.effectiveMood != PetMood.walk) {
      _walkBlocked = false;
    }

    if (_landSquash > 0) {
      _landSquash = math.max(0.0, _landSquash - dt * 4.2);
      changed = true;
    }
    if (_pokeBounce > 0) {
      _pokeBounce = math.max(0.0, _pokeBounce - dt * 5.0);
      changed = true;
    }
    if (_bubbleRemainingSec > 0) {
      _bubbleRemainingSec = math.max(0.0, _bubbleRemainingSec - dt);
      if (_bubbleRemainingSec <= 0) {
        _activeBubble = null;
      }
      changed = true;
    }

    final postAction = ref.read(petActionProvider);
    final stillWalking = postAction.effectiveMood == PetMood.walk &&
        !postAction.isDragging &&
        !_covered;
    if (!postAction.isFalling &&
        !stillWalking &&
        _landSquash <= 0.001 &&
        _pokeBounce <= 0.001 &&
        _bubbleRemainingSec <= 0.001) {
      _physicsTicker?.stop();
    }

    if (changed && mounted) {
      setState(() {});
    }
  }

  void _handleDragEndOrCancel() {
    final spot = _spot;
    final settings = ref.read(petSettingsProvider);
    final petSize = settings.petSizeDp.toDouble().clamp(48.0, 112.0);
    _walkBlocked = false;
    if (spot != null && spot.rect.width > 1.0) {
      final finalX = _computeFootXFor(
        spot,
        avoids: _avoids,
        petSize: petSize,
        positionFraction: settings.perchPosition,
        stageWidth: _stageSize?.width,
      );
      _activeFootX = finalX;
      unawaited(
        ref
            .read(petSettingsProvider.notifier)
            .setPerchPosition(finalX / spot.rect.width),
      );
    }
    final reduced = AppMotion.reduced(context);
    final liftedHigh =
        !reduced && -_dragLiftY > PetPerchMetrics.liftFallThreshold;
    if (liftedHigh) {
      _fallVy = 10.0;
      _bouncedOnce = false;
      ref.read(petActionProvider.notifier).endDrag(startSlowFall: true);
    } else {
      _dragLiftY = 0.0;
      _fallVy = 0.0;
      _bouncedOnce = false;
      _landSquash = reduced ? 0.0 : 0.65;
      _activeFootX = null;
      ref.read(petActionProvider.notifier).endDrag(startSlowFall: false);
    }
    setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final settings = ref.watch(petSettingsProvider);
    final slimShowPet = ref.watch(
      settingsProvider.select((s) => s.slimMode.showPet),
    );
    if (!settings.showInApp || !slimShowPet) {
      _physicsTicker?.stop();
      if (widget.registry.leading.value) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!mounted) return;
          widget.registry.leading.value = false;
          widget.registry.occupied.value = null;
          ref.read(petHeadroomProvider.notifier).set(0.0);
        });
      }
      return const SizedBox.shrink();
    }

    final spot = _spot;
    if (spot == null) {
      _schedulePoll();
      return const SizedBox.shrink();
    }

    final action = ref.watch(petActionProvider);
    final isPrism = ref.watch(petPrismModeProvider);
    final reduced = AppMotion.reduced(context);
    final petSize = settings.petSizeDp.toDouble().clamp(48.0, 112.0);

    if (action.bubbleSeq != _lastSeenBubbleSeq) {
      _lastSeenBubbleSeq = action.bubbleSeq;
      if (action.bubbleText != null && action.bubbleText!.isNotEmpty) {
        _activeBubble = action.bubbleText;
        _bubbleRemainingSec = 2.8;
      }
    }

    final canWalk = action.effectiveMood == PetMood.walk &&
        !action.isDragging &&
        !action.isFalling &&
        !_covered;
    if (!canWalk && _walkBlocked) {
      _walkBlocked = false;
    }
    _syncPhysicsTicker(
      reduced: reduced,
      canWalk: canWalk,
      isFalling: action.isFalling,
    );

    final mediaSize = MediaQuery.sizeOf(context);
    final rawTopPadding = MediaQuery.paddingOf(context).top;

    return LayoutBuilder(
      builder: (context, constraints) {
        final stageW = constraints.maxWidth.isFinite && constraints.maxWidth > 0
            ? constraints.maxWidth
            : mediaSize.width;
        final stageH =
            constraints.maxHeight.isFinite && constraints.maxHeight > 0
                ? constraints.maxHeight
                : mediaSize.height;
        _stageSize = Size(stageW, stageH);

        final topSafeInset = math.min(rawTopPadding, stageH * 0.25);
        final maxLift = resolveMaxLiftAbovePerch(
          perchTopInStage: spot.rect.top,
          petSize: petSize,
          topSafeInset: topSafeInset,
        );

        final footX = _computeFootXFor(
          spot,
          avoids: action.isDragging ? const [] : _avoids,
          petSize: petSize,
          positionFraction: settings.perchPosition,
          stageWidth: stageW,
        );

        final clampedDragLiftY = _dragLiftY.clamp(-maxLift, 0.0);

        // Parabolic hop offset while transitioning between perches
        var hopDx = 0.0;
        var hopDy = 0.0;
        if (_hop.isAnimating) {
          final t = Curves.easeOutCubic.transform(_hop.value);
          hopDx = _hopFrom.dx * (1.0 - t);
          hopDy = _hopFrom.dy * (1.0 - t) -
              math.sin(math.pi * _hop.value) * PetPerchMetrics.hopHeight;
        }

        final (walkLo, walkHi) = perchHorizontalRange(
          perchWidth: spot.rect.width,
          petSize: petSize,
          perchLeftInStage: spot.rect.left,
          stageWidth: stageW,
        );
        final canPhysicallyWalk = canWalk &&
            !reduced &&
            !_isUserTypingInComposer &&
            !(widget.scrolling?.value ?? false) &&
            (walkHi - walkLo > 6.0) &&
            !_walkBlocked;
        final displayMood =
            (action.effectiveMood == PetMood.walk && !canPhysicallyWalk)
                ? PetMood.idle
                : action.effectiveMood;

        final baselineOffset = petSize * PetPerchMetrics.baselineOffsetFraction;
        final flipX = displayMood == PetMood.walk ? !_facingRight : false;

        // Clamp rendered sprite center strictly inside stage horizontal & top bounds.
        final halfSprite = petSize / 2;
        final stageMinFootX =
            (PetPerchMetrics.stageEdgeMargin + halfSprite) - spot.rect.left;
        final stageMaxFootX =
            (stageW - PetPerchMetrics.stageEdgeMargin - halfSprite) -
                spot.rect.left;
        final renderedFootX = stageMinFootX <= stageMaxFootX
            ? (footX + hopDx).clamp(stageMinFootX, stageMaxFootX)
            : (stageW / 2 - spot.rect.left);

        final minOffsetY = (topSafeInset + 4.0 + petSize) - spot.rect.top;
        final rawOffsetY = baselineOffset + clampedDragLiftY + hopDy;
        final renderedOffsetY = rawOffsetY < minOffsetY
            ? math.min(baselineOffset, minOffsetY)
            : rawOffsetY;

        final hasBubble = _activeBubble != null && _bubbleRemainingSec > 0;
        final maxBubbleWidth = math.max(120.0, math.min(220.0, stageW - 16.0));
        final petCenterStageX = (spot.rect.left + renderedFootX)
            .clamp(8.0, math.max(8.0, stageW - 8.0));
        final alignT = stageW > 16.0
            ? ((petCenterStageX - 8.0) / (stageW - 16.0)).clamp(0.0, 1.0)
            : 0.5;
        final bubbleAnchor = Alignment(-1.0 + 2.0 * alignT, 1.0);
        final bubbleOffsetX = petCenterStageX - spot.rect.left;
        final rawBubbleBottomStageY =
            spot.rect.top + renderedOffsetY - petSize;
        final minBubbleBottomStageY = topSafeInset + 36.0;
        final bubbleOffsetY =
            math.max(rawBubbleBottomStageY, minBubbleBottomStageY) -
                spot.rect.top;

        return Stack(
          clipBehavior: Clip.none,
          children: [
            // Pet sprite & gesture target — anchored strictly to the sprite's
            // own bottom-center so showing/hiding bubbles NEVER shifts the pet
            // or pushes her off-screen.
            Align(
              alignment: Alignment.topLeft,
              child: CompositedTransformFollower(
                link: spot.link,
                showWhenUnlinked: false,
                targetAnchor: Alignment.topLeft,
                followerAnchor: Alignment.bottomCenter,
                offset: Offset(renderedFootX, renderedOffsetY),
                child: IgnorePointer(
                  ignoring: _covered,
                  child: AnimatedOpacity(
                    opacity: _covered ? 0.0 : 1.0,
                    duration: AppMotion.of(
                      context,
                      const Duration(milliseconds: 160),
                    ),
                    child: PetGestureTarget(
                      onDragStart: (_) {
                        final stageBox = context.findRenderObject();
                        if (stageBox is RenderBox &&
                            stageBox.hasSize &&
                            stageBox.attached) {
                          final liveRect = spot.perch.rectIn(stageBox);
                          if (liveRect != null) {
                            _spot = PerchSpot(spot.perch, liveRect);
                          }
                        }
                        final curSpot = _spot ?? spot;
                        final curMaxLift = resolveMaxLiftAbovePerch(
                          perchTopInStage: curSpot.rect.top,
                          petSize: petSize,
                          topSafeInset: topSafeInset,
                        );
                        if (_hop.isAnimating) {
                          _hop.value = 1.0;
                        }
                        _fallVy = 0.0;
                        _bouncedOnce = false;
                        _walkBlocked = false;
                        _activeFootX = renderedFootX;
                        _dragLiftY = math
                            .min(clampedDragLiftY + hopDy, -10.0)
                            .clamp(-curMaxLift, 0.0);
                        ref.read(petActionProvider.notifier).beginDrag();
                        setState(() {});
                      },
                      onDragUpdate: (details) {
                        final curSpot = _spot ?? spot;
                        final (lo, hi) = perchHorizontalRange(
                          perchWidth: curSpot.rect.width,
                          petSize: petSize,
                          perchLeftInStage: curSpot.rect.left,
                          stageWidth: stageW,
                        );
                        final curMaxLift = resolveMaxLiftAbovePerch(
                          perchTopInStage: curSpot.rect.top,
                          petSize: petSize,
                          topSafeInset: topSafeInset,
                        );
                        setState(() {
                          _activeFootX =
                              ((_activeFootX ?? footX) + details.delta.dx)
                                  .clamp(lo, hi);
                          _dragLiftY = (_dragLiftY + details.delta.dy)
                              .clamp(-curMaxLift, 0.0);
                          if (details.delta.dx.abs() > 0.5) {
                            _facingRight = details.delta.dx > 0;
                          }
                        });
                      },
                      onDragEnd: (_) => _handleDragEndOrCancel(),
                      onDragCancel: () {
                        if (ref.read(petActionProvider).isDragging) {
                          _handleDragEndOrCancel();
                        }
                      },
                      onTap: () {
                        ref.read(petActionProvider.notifier).recordTap();
                        setState(() {
                          _pokeBounce = 1.0;
                        });
                      },
                      onLongPress: () => Navigator.of(context).push(
                        MaterialPageRoute<void>(
                          builder: (_) => const PetSettingsPage(),
                        ),
                      ),
                      child: StarlingAvatar(
                        mood: displayMood,
                        size: petSize,
                        isPrism: isPrism,
                        flipX: flipX,
                        landSquash: _landSquash,
                        pokeBounce: _pokeBounce,
                      ),
                    ),
                  ),
                ),
              ),
            ),
            // Decoupled speech bubble — smoothly aligned inside stage bounds,
            // non-blurred liquid-sheen pill (no BackdropFilter layering), and
            // pointer-transparent so it never shifts the pet or blocks touches.
            if (hasBubble)
              Align(
                alignment: Alignment.topLeft,
                child: CompositedTransformFollower(
                  link: spot.link,
                  showWhenUnlinked: false,
                  targetAnchor: Alignment.topLeft,
                  followerAnchor: bubbleAnchor,
                  offset: Offset(bubbleOffsetX, bubbleOffsetY),
                  child: IgnorePointer(
                    child: AnimatedOpacity(
                      opacity: _covered ? 0.0 : 1.0,
                      duration: AppMotion.of(
                        context,
                        const Duration(milliseconds: 160),
                      ),
                      child: ConstrainedBox(
                        constraints: BoxConstraints(maxWidth: maxBubbleWidth),
                        child: PetMicroBubble(
                          text: _activeBubble!,
                          opacity: _bubbleRemainingSec < 0.35
                              ? (_bubbleRemainingSec / 0.35).clamp(0.0, 1.0)
                              : 1.0,
                        ),
                      ),
                    ),
                  ),
                ),
              ),
          ],
        );
      },
    );
  }
}
