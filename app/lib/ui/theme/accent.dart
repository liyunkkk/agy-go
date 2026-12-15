// SPDX-FileCopyrightText: 2026 CikeSeven
// SPDX-License-Identifier: MIT
// Adapted from DSH Go (AGPL-3.0) — see THIRD_PARTY_NOTICES.md.

import 'package:material_ui/material_ui.dart';

import '../../state/settings_state.dart' show AppAccentId;
import 'palette.dart';

/// Accent palette: handcrafted light/dark tones plus OKLCH neutral tint hue & chroma.
@immutable
class AppAccent {
  const AppAccent({
    required this.id,
    required this.label,
    required this.labelEn,
    required this.seed,
    required this.pressed,
    required this.container,
    required this.onContainer,
    required this.bubble,
    required this.glow,
    required this.seedDark,
    required this.pressedDark,
    required this.onSeedDark,
    required this.containerDark,
    required this.onContainerDark,
    required this.bubbleDark,
    required this.glowDark,
    required this.tintHue,
    required this.tintChroma,
    required this.haze,
    required this.hazeDark,
  });

  final String id;
  final String label;
  final String labelEn;

  final Color seed;
  final Color pressed;
  final Color container;
  final Color onContainer;
  final Color bubble;
  final Color glow;

  final Color seedDark;
  final Color pressedDark;
  final Color onSeedDark;
  final Color containerDark;
  final Color onContainerDark;
  final Color bubbleDark;
  final Color glowDark;

  final double tintHue;
  final double tintChroma;
  final Color haze;
  final Color hazeDark;

  Color get onSeed => const Color(0xFFFFFFFF);
  Color seedFor(Brightness brightness) =>
      brightness == Brightness.dark ? seedDark : seed;

  static const mist = AppAccent(
    id: 'mist',
    label: '雾蓝',
    labelEn: 'Mist',
    seed: Color(0xFF4B67B4),
    pressed: Color(0xFF3D569D),
    container: Color(0xFFDEE8FF),
    onContainer: Color(0xFF213262),
    bubble: Color(0xFFD9E4FD),
    glow: Color(0xFFABC3FC),
    seedDark: Color(0xFF97B1F0),
    pressedDark: Color(0xFF859EDC),
    onSeedDark: Color(0xFF121C34),
    containerDark: Color(0xFF2E3C5F),
    onContainerDark: Color(0xFFD8E1F6),
    bubbleDark: Color(0xFF293144),
    glowDark: Color(0xFF51679D),
    tintHue: NeutralTones.baseHue,
    tintChroma: 1,
    haze: Color(0xFFD5CBEB),
    hazeDark: Color(0xFF514765),
  );

  static const daiqing = AppAccent(
    id: 'daiqing',
    label: '黛青',
    labelEn: 'Indigo',
    seed: Color(0xFF236185),
    pressed: Color(0xFF145071),
    container: Color(0xFFDBEAF5),
    onContainer: Color(0xFF123950),
    bubble: Color(0xFFD6E7F3),
    glow: Color(0xFFA2CAE5),
    seedDark: Color(0xFF8CB9D7),
    pressedDark: Color(0xFF79A6C4),
    onSeedDark: Color(0xFF0D1F2B),
    containerDark: Color(0xFF274152),
    onContainerDark: Color(0xFFD5E3ED),
    bubbleDark: Color(0xFF26333C),
    glowDark: Color(0xFF466E88),
    tintHue: 238,
    tintChroma: 0.9,
    haze: Color(0xFFC7D0EC),
    hazeDark: Color(0xFF444C66),
  );

  static const dusk = AppAccent(
    id: 'dusk',
    label: '暮紫',
    labelEn: 'Dusk',
    seed: Color(0xFF726291),
    pressed: Color(0xFF61517D),
    container: Color(0xFFEAE5F4),
    onContainer: Color(0xFF392F4C),
    bubble: Color(0xFFE6E1F1),
    glow: Color(0xFFC8BDE1),
    seedDark: Color(0xFFB8ABD2),
    pressedDark: Color(0xFFA598BF),
    onSeedDark: Color(0xFF1F1A29),
    containerDark: Color(0xFF40394F),
    onContainerDark: Color(0xFFE2DEEC),
    bubbleDark: Color(0xFF332F3B),
    glowDark: Color(0xFF6D6284),
    tintHue: 295,
    tintChroma: 0.85,
    haze: Color(0xFFE6C7D7),
    hazeDark: Color(0xFF5F4353),
  );

  static const turquoise = AppAccent(
    id: 'turquoise',
    label: '松石',
    labelEn: 'Turquoise',
    seed: Color(0xFF34766F),
    pressed: Color(0xFF296760),
    container: Color(0xFFDBECE9),
    onContainer: Color(0xFF123D39),
    bubble: Color(0xFFD6E8E6),
    glow: Color(0xFFA3CEC8),
    seedDark: Color(0xFF8DBEB7),
    pressedDark: Color(0xFF7BABA4),
    onSeedDark: Color(0xFF0D211F),
    containerDark: Color(0xFF274340),
    onContainerDark: Color(0xFFD6E5E2),
    bubbleDark: Color(0xFF263533),
    glowDark: Color(0xFF47726D),
    tintHue: 190,
    tintChroma: 0.7,
    haze: Color(0xFFB9D7E3),
    hazeDark: Color(0xFF34525E),
  );

  static const amber = AppAccent(
    id: 'amber',
    label: '琥珀',
    labelEn: 'Amber',
    seed: Color(0xFF8D6636),
    pressed: Color(0xFF7A5528),
    container: Color(0xFFF2E6D9),
    onContainer: Color(0xFF483011),
    bubble: Color(0xFFEEE2D3),
    glow: Color(0xFFDCBE9D),
    seedDark: Color(0xFFCCAC87),
    pressedDark: Color(0xFFB99975),
    onSeedDark: Color(0xFF271A0C),
    containerDark: Color(0xFF4C3A25),
    onContainerDark: Color(0xFFEADFD3),
    bubbleDark: Color(0xFF392F24),
    glowDark: Color(0xFF7F6343),
    tintHue: 75,
    tintChroma: 0.75,
    haze: Color(0xFFEAC8C1),
    hazeDark: Color(0xFF64443D),
  );

  static const graphite = AppAccent(
    id: 'graphite',
    label: '石墨',
    labelEn: 'Graphite',
    seed: Color(0xFF2C2E32),
    pressed: Color(0xFF1D1F23),
    container: Color(0xFFE3E6EC),
    onContainer: Color(0xFF2C2E32),
    bubble: Color(0xFFE0E3E8),
    glow: Color(0xFFBBBEC3),
    seedDark: Color(0xFFE5E8ED),
    pressedDark: Color(0xFFCED1D6),
    onSeedDark: Color(0xFF191B1E),
    containerDark: Color(0xFF3B3D41),
    onContainerDark: Color(0xFFDEE1E7),
    bubbleDark: Color(0xFF2E3034),
    glowDark: Color(0xFF616368),
    tintHue: 262,
    tintChroma: 0.25,
    haze: Color(0xFFCED1D6),
    hazeDark: Color(0xFF4A4D52),
  );

  static const presets = <AppAccent>[
    mist,
    daiqing,
    dusk,
    turquoise,
    amber,
    graphite,
  ];

  /// Synthesizes a harmonious light/dark [AppAccent] palette from any arbitrary
  /// seed [Color] (used by custom accent swatches and dynamic wallpaper extraction).
  factory AppAccent.fromSeedColor(
    Color seedColor, {
    String id = 'custom',
    String label = '自定义',
    String labelEn = 'Custom',
  }) {
    final base = HSLColor.fromColor(seedColor);
    final hue = base.hue;
    final sat = base.saturation.clamp(0.24, 0.78);
    final seed = base
        .withSaturation(sat)
        .withLightness(base.lightness.clamp(0.32, 0.48))
        .toColor();
    final pressed = base
        .withSaturation((sat + 0.04).clamp(0.24, 0.84))
        .withLightness((base.lightness.clamp(0.32, 0.48) - 0.07).clamp(0.20, 0.44))
        .toColor();
    final container = HSLColor.fromAHSL(1, hue, (sat * 0.75).clamp(0.18, 0.60), 0.91).toColor();
    final onContainer = HSLColor.fromAHSL(1, hue, (sat * 0.95).clamp(0.24, 0.75), 0.22).toColor();
    final bubble = HSLColor.fromAHSL(1, hue, (sat * 0.72).clamp(0.16, 0.56), 0.89).toColor();
    final glow = HSLColor.fromAHSL(1, hue, (sat * 0.85).clamp(0.22, 0.70), 0.78).toColor();

    final seedDark = HSLColor.fromAHSL(1, hue, (sat * 0.82).clamp(0.25, 0.70), 0.74).toColor();
    final pressedDark = HSLColor.fromAHSL(1, hue, (sat * 0.80).clamp(0.24, 0.68), 0.67).toColor();
    final onSeedDark = HSLColor.fromAHSL(1, hue, (sat * 0.85).clamp(0.20, 0.65), 0.14).toColor();
    final containerDark = HSLColor.fromAHSL(1, hue, (sat * 0.65).clamp(0.18, 0.50), 0.26).toColor();
    final onContainerDark = HSLColor.fromAHSL(1, hue, (sat * 0.65).clamp(0.18, 0.52), 0.90).toColor();
    final bubbleDark = HSLColor.fromAHSL(1, hue, (sat * 0.45).clamp(0.14, 0.38), 0.21).toColor();
    final glowDark = HSLColor.fromAHSL(1, hue, (sat * 0.58).clamp(0.18, 0.48), 0.43).toColor();

    final shiftedHue = (hue + 28) % 360;
    final haze = HSLColor.fromAHSL(1, shiftedHue, (sat * 0.60).clamp(0.18, 0.48), 0.84).toColor();
    final hazeDark = HSLColor.fromAHSL(1, shiftedHue, (sat * 0.42).clamp(0.14, 0.36), 0.33).toColor();

    return AppAccent(
      id: id,
      label: label,
      labelEn: labelEn,
      seed: seed,
      pressed: pressed,
      container: container,
      onContainer: onContainer,
      bubble: bubble,
      glow: glow,
      seedDark: seedDark,
      pressedDark: pressedDark,
      onSeedDark: onSeedDark,
      containerDark: containerDark,
      onContainerDark: onContainerDark,
      bubbleDark: bubbleDark,
      glowDark: glowDark,
      tintHue: hue,
      tintChroma: (sat * 1.1).clamp(0.25, 1.0),
      haze: haze,
      hazeDark: hazeDark,
    );
  }

  static AppAccent fromId(AppAccentId id) => switch (id) {
    AppAccentId.mist => mist,
    AppAccentId.daiqing => daiqing,
    AppAccentId.dusk => dusk,
    AppAccentId.turquoise => turquoise,
    AppAccentId.amber => amber,
    AppAccentId.graphite => graphite,
  };

  @override
  bool operator ==(Object other) =>
      other is AppAccent &&
      other.id == id &&
      other.seed.toARGB32() == seed.toARGB32();

  @override
  int get hashCode => Object.hash(id, seed.toARGB32());
}
