import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:material_ui/material_ui.dart';

/// Pure-Flutter chroma-weighted dominant color extractor for custom wallpapers
/// (zero external dependencies).
Color? extractDominantColorFromRgba(Uint8List rgba, int width, int height) {
  if (width <= 0 || height <= 0 || rgba.length < width * height * 4) {
    return null;
  }

  // Bucket saturated pixels into 24 hue bins (15 degrees each) weighted by
  // saturation * mid-lightness preference so vivid subject colors win over
  // washed-out sky or deep black borders.
  const binCount = 24;
  final binWeight = List<double>.filled(binCount, 0);
  final binR = List<double>.filled(binCount, 0);
  final binG = List<double>.filled(binCount, 0);
  final binB = List<double>.filled(binCount, 0);

  var fallbackWeight = 0.0;
  var fallbackR = 0.0;
  var fallbackG = 0.0;
  var fallbackB = 0.0;

  final totalPixels = width * height;
  for (var i = 0; i < totalPixels; i++) {
    final off = i * 4;
    final a = rgba[off + 3];
    if (a < 128) continue;
    final r = rgba[off] / 255.0;
    final g = rgba[off + 1] / 255.0;
    final b = rgba[off + 2] / 255.0;

    fallbackWeight += 1.0;
    fallbackR += r;
    fallbackG += g;
    fallbackB += b;

    final maxC = math.max(r, math.max(g, b));
    final minC = math.min(r, math.min(g, b));
    final delta = maxC - minC;
    final lightness = (maxC + minC) / 2.0;
    if (lightness < 0.08 || lightness > 0.94 || delta < 0.07) continue;

    final sat = lightness > 0.5
        ? delta / (2.0 - maxC - minC)
        : delta / (maxC + minC);
    if (sat < 0.14) continue;

    double hue;
    if (maxC == r) {
      hue = 60.0 * (((g - b) / delta) % 6.0);
    } else if (maxC == g) {
      hue = 60.0 * (((b - r) / delta) + 2.0);
    } else {
      hue = 60.0 * (((r - g) / delta) + 4.0);
    }
    if (hue < 0) hue += 360.0;

    final bin = (hue / (360.0 / binCount)).floor().clamp(0, binCount - 1);
    final lightnessBias = 1.0 - (lightness - 0.5).abs() * 1.1;
    final w = (sat * sat) * lightnessBias.clamp(0.15, 1.0);
    binWeight[bin] += w;
    binR[bin] += r * w;
    binG[bin] += g * w;
    binB[bin] += b * w;
  }

  var bestBin = -1;
  var bestW = 0.0;
  for (var i = 0; i < binCount; i++) {
    if (binWeight[i] > bestW) {
      bestW = binWeight[i];
      bestBin = i;
    }
  }

  double r;
  double g;
  double b;
  if (bestBin >= 0 && bestW > 0) {
    r = (binR[bestBin] / bestW).clamp(0.0, 1.0);
    g = (binG[bestBin] / bestW).clamp(0.0, 1.0);
    b = (binB[bestBin] / bestW).clamp(0.0, 1.0);
  } else if (fallbackWeight > 0) {
    r = (fallbackR / fallbackWeight).clamp(0.0, 1.0);
    g = (fallbackG / fallbackWeight).clamp(0.0, 1.0);
    b = (fallbackB / fallbackWeight).clamp(0.0, 1.0);
  } else {
    return null;
  }

  // Clamp lightness into a pleasant, readable seed range for M3/OKLCH surfaces.
  final hsl = HSLColor.fromColor(
    Color.fromARGB(255, (r * 255).round(), (g * 255).round(), (b * 255).round()),
  );
  return hsl
      .withSaturation(hsl.saturation.clamp(0.28, 0.78))
      .withLightness(hsl.lightness.clamp(0.32, 0.52))
      .toColor();
}

Future<Color?> extractDominantColorFromBytes(Uint8List bytes) async {
  try {
    final codec = await ui.instantiateImageCodec(
      bytes,
      targetWidth: 32,
      targetHeight: 32,
    );
    final frame = await codec.getNextFrame();
    final image = frame.image;
    try {
      final bd = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
      if (bd == null) return null;
      return extractDominantColorFromRgba(
        bd.buffer.asUint8List(),
        image.width,
        image.height,
      );
    } finally {
      image.dispose();
      codec.dispose();
    }
  } catch (_) {
    return null;
  }
}

Future<Color?> extractDominantColorFromFile(String path) async {
  try {
    final file = File(path);
    if (!await file.exists()) return null;
    final bytes = await file.readAsBytes();
    if (bytes.isEmpty) return null;
    return await extractDominantColorFromBytes(bytes);
  } catch (_) {
    return null;
  }
}
