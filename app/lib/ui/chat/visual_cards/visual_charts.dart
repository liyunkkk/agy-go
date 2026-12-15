import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../../state/system_state.dart';
import '../../common/brief_notice.dart';
import '../../theme/theme.dart';

const _kChartPalette = <Color>[
  Color(0xFF5E81F4),
  Color(0xFF2BB673),
  Color(0xFFF59E0B),
  Color(0xFFEC4899),
  Color(0xFF8B5CF6),
  Color(0xFF06B6D4),
  Color(0xFFEF4444),
];

Color _parseSeriesColor(Object? raw, int index) {
  if (raw is String && raw.trim().startsWith('#')) {
    final hex = raw.trim().substring(1);
    if (hex.length == 6) {
      final v = int.tryParse('FF$hex', radix: 16);
      if (v != null) return Color(v);
    } else if (hex.length == 8) {
      final v = int.tryParse(hex, radix: 16);
      if (v != null) return Color(v);
    }
  }
  return _kChartPalette[index % _kChartPalette.length];
}

class ChartSeriesData {
  const ChartSeriesData({
    required this.name,
    required this.values,
    required this.color,
  });

  final String name;
  final List<double> values;
  final Color color;
}

class ScatterPointData {
  const ScatterPointData({
    required this.x,
    required this.y,
    this.label = '',
    this.seriesIndex = 0,
  });

  final double x;
  final double y;
  final String label;
  final int seriesIndex;
}

class GanttTaskData {
  const GanttTaskData({
    required this.label,
    required this.start,
    required this.end,
    this.progress = 1.0,
    this.color,
  });

  final String label;
  final double start;
  final double end;
  final double progress;
  final Color? color;
}

/// Interactive chart card supporting line, bar, pie/donut, radar, scatter,
/// gantt, and heatmap visualizations with fullscreen zoom & PNG export.
class VisualChartCard extends ConsumerStatefulWidget {
  const VisualChartCard({
    super.key,
    required this.spec,
    this.fullscreen = false,
  });

  final Map<String, Object?> spec;
  final bool fullscreen;

  @override
  ConsumerState<VisualChartCard> createState() => _VisualChartCardState();
}

class _VisualChartCardState extends ConsumerState<VisualChartCard> {
  final GlobalKey _captureKey = GlobalKey();
  bool _exporting = false;

  String get _chartType =>
      (widget.spec['chartType'] as String? ?? 'line').trim().toLowerCase();
  String get _title => (widget.spec['title'] as String? ?? '数据图表').trim();
  String get _subtitle => (widget.spec['subtitle'] as String? ?? '').trim();

  List<String> get _labels {
    final raw = widget.spec['labels'];
    if (raw is List) return [for (final x in raw) '$x'];
    return const [];
  }

  List<ChartSeriesData> get _series {
    final raw = widget.spec['series'];
    if (raw is List) {
      final out = <ChartSeriesData>[];
      for (var i = 0; i < raw.length; i++) {
        final item = raw[i];
        if (item is Map) {
          final data = <double>[];
          final rawData = item['data'];
          if (rawData is List) {
            for (final v in rawData) {
              if (v is num) data.add(v.toDouble());
            }
          }
          out.add(
            ChartSeriesData(
              name: (item['name'] as String? ?? '系列 ${i + 1}').trim(),
              values: data,
              color: _parseSeriesColor(item['color'], i),
            ),
          );
        }
      }
      return out;
    }
    final rawValues = widget.spec['values'];
    if (rawValues is List) {
      return [
        ChartSeriesData(
          name: _title,
          values: [for (final v in rawValues) if (v is num) v.toDouble()],
          color: _kChartPalette.first,
        ),
      ];
    }
    return const [];
  }

  List<ScatterPointData> get _points {
    final raw = widget.spec['points'];
    if (raw is! List) return const [];
    final out = <ScatterPointData>[];
    for (final p in raw) {
      if (p is Map) {
        final x = (p['x'] as num?)?.toDouble();
        final y = (p['y'] as num?)?.toDouble();
        if (x != null && y != null) {
          out.add(
            ScatterPointData(
              x: x,
              y: y,
              label: (p['label'] as String? ?? '').trim(),
              seriesIndex: (p['group'] as num?)?.toInt() ?? 0,
            ),
          );
        }
      }
    }
    return out;
  }

  List<GanttTaskData> get _tasks {
    final raw = widget.spec['tasks'];
    if (raw is! List) return const [];
    final out = <GanttTaskData>[];
    for (var i = 0; i < raw.length; i++) {
      final t = raw[i];
      if (t is Map) {
        final start = (t['start'] as num?)?.toDouble() ?? 0;
        final end = (t['end'] as num?)?.toDouble() ?? (start + 1);
        out.add(
          GanttTaskData(
            label: (t['label'] as String? ?? '任务 ${i + 1}').trim(),
            start: start,
            end: math.max(end, start + 0.1),
            progress: ((t['progress'] as num?)?.toDouble() ?? 1.0).clamp(0, 1),
            color: _parseSeriesColor(t['color'], i),
          ),
        );
      }
    }
    return out;
  }

  List<List<double>> get _matrix {
    final raw = widget.spec['matrix'];
    if (raw is! List) return const [];
    return [
      for (final row in raw)
        if (row is List)
          [for (final v in row) if (v is num) v.toDouble() else 0.0],
    ];
  }

  Future<void> _exportPng() async {
    if (_exporting) return;
    setState(() => _exporting = true);
    try {
      final boundary =
          _captureKey.currentContext?.findRenderObject()
              as RenderRepaintBoundary?;
      if (boundary == null) return;
      final image = await boundary.toImage(pixelRatio: 3.0);
      final byteData = await image.toByteData(format: ui.ImageByteFormat.png);
      if (byteData == null) return;
      final bytes = byteData.buffer.asUint8List();
      final slug = _title
          .replaceAll(RegExp(r'[^A-Za-z0-9_\-\u4e00-\u9fff]'), '_')
          .takeChars(36);
      await ref.read(systemToolsProvider.notifier).shareBytes(
            bytes: bytes,
            filename: 'agy_chart_${slug.isEmpty ? "export" : slug}.png',
            mimeType: 'image/png',
            title: '分享图表：$_title',
          );
    } catch (e) {
      if (mounted) showBriefNotice(context, '导出图表失败：$e');
    } finally {
      if (mounted) setState(() => _exporting = false);
    }
  }

  void _openFullscreen() {
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => Scaffold(
          appBar: AppBar(title: Text(_title)),
          body: SafeArea(
            child: InteractiveViewer(
              minScale: 0.8,
              maxScale: 4.0,
              child: Center(
                child: Padding(
                  padding: const EdgeInsets.all(16),
                  child: VisualChartCard(spec: widget.spec, fullscreen: true),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final dsh = DshColors.of(context);
    final scheme = theme.colorScheme;
    final series = _series;
    final labels = _labels;
    final height = widget.fullscreen ? 360.0 : 210.0;

    final chartWidget = switch (_chartType) {
      'bar' => CustomPaint(
          painter: _BarChartPainter(
            labels: labels,
            series: series,
            textColor: dsh.textTertiary,
            gridColor: scheme.outlineVariant.withValues(alpha: 0.35),
          ),
        ),
      'pie' || 'donut' => CustomPaint(
          painter: _PieChartPainter(
            labels: labels,
            values: series.isNotEmpty ? series.first.values : const [],
            donut: _chartType == 'donut',
            textColor: scheme.onSurface,
          ),
        ),
      'radar' => CustomPaint(
          painter: _RadarChartPainter(
            labels: labels,
            series: series,
            textColor: dsh.textTertiary,
            gridColor: scheme.outlineVariant.withValues(alpha: 0.35),
          ),
        ),
      'scatter' => CustomPaint(
          painter: _ScatterChartPainter(
            points: _points,
            textColor: dsh.textTertiary,
            gridColor: scheme.outlineVariant.withValues(alpha: 0.35),
          ),
        ),
      'gantt' => CustomPaint(
          painter: _GanttChartPainter(
            tasks: _tasks,
            textColor: scheme.onSurface,
            gridColor: scheme.outlineVariant.withValues(alpha: 0.35),
          ),
        ),
      'heatmap' => CustomPaint(
          painter: _HeatmapChartPainter(
            matrix: _matrix,
            xLabels: (widget.spec['xLabels'] as List?)?.map((e) => '$e').toList() ??
                labels,
            yLabels: (widget.spec['yLabels'] as List?)?.map((e) => '$e').toList() ??
                const [],
            baseColor: scheme.primary,
            textColor: dsh.textTertiary,
          ),
        ),
      _ => CustomPaint(
          painter: _LineChartPainter(
            labels: labels,
            series: series,
            textColor: dsh.textTertiary,
            gridColor: scheme.outlineVariant.withValues(alpha: 0.35),
          ),
        ),
    };

    return RepaintBoundary(
      key: _captureKey,
      child: GlassSurface(
        tier: GlassTier.card,
        borderRadius: AppShape.radiusLg,
        padding: const EdgeInsets.all(14),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        _title,
                        style: theme.textTheme.titleSmall?.copyWith(
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      if (_subtitle.isNotEmpty)
                        Text(
                          _subtitle,
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: dsh.textTertiary,
                            fontSize: 11.5,
                          ),
                        ),
                    ],
                  ),
                ),
                IconButton(
                  visualDensity: VisualDensity.compact,
                  tooltip: '存图 / 分享',
                  icon: Icon(
                    AppIcons.share,
                    size: 16,
                    color: _exporting ? dsh.textTertiary : scheme.primary,
                  ),
                  onPressed: _exporting ? null : () => unawaited(_exportPng()),
                ),
                if (!widget.fullscreen)
                  IconButton(
                    visualDensity: VisualDensity.compact,
                    tooltip: '全屏放大',
                    icon: Icon(
                      AppIcons.preview,
                      size: 16,
                      color: dsh.textTertiary,
                    ),
                    onPressed: _openFullscreen,
                  ),
              ],
            ),
            const SizedBox(height: 10),
            SizedBox(height: height, child: chartWidget),
            if (series.length > 1 ||
                ((_chartType == 'pie' || _chartType == 'donut') &&
                    labels.isNotEmpty)) ...[
              const SizedBox(height: 10),
              Wrap(
                spacing: 12,
                runSpacing: 6,
                children: [
                  if (_chartType == 'pie' || _chartType == 'donut')
                    for (var i = 0; i < labels.length; i++)
                      _LegendChip(
                        color: _kChartPalette[i % _kChartPalette.length],
                        label: labels[i],
                      )
                  else
                    for (final s in series)
                      _LegendChip(color: s.color, label: s.name),
                ],
              ),
            ],
          ],
        ),
      ),
    );
  }
}

extension on String {
  String takeChars(int max) => length <= max ? this : substring(0, max);
}

class _LegendChip extends StatelessWidget {
  const _LegendChip({required this.color, required this.label});
  final Color color;
  final String label;

  @override
  Widget build(BuildContext context) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Container(
          width: 8,
          height: 8,
          decoration: BoxDecoration(color: color, shape: BoxShape.circle),
        ),
        const SizedBox(width: 5),
        Text(
          label,
          style: Theme.of(context).textTheme.bodySmall?.copyWith(fontSize: 11),
        ),
      ],
    );
  }
}

void _paintText(
  Canvas canvas,
  String text,
  Offset offset,
  Color color, {
  double fontSize = 10,
  TextAlign align = TextAlign.left,
  double maxWidth = 80,
}) {
  final tp = TextPainter(
    text: TextSpan(
      text: text,
      style: TextStyle(color: color, fontSize: fontSize),
    ),
    textAlign: align,
    maxLines: 1,
    ellipsis: '…',
    textDirection: TextDirection.ltr,
  )..layout(maxWidth: maxWidth);
  tp.paint(canvas, offset);
}

class _LineChartPainter extends CustomPainter {
  _LineChartPainter({
    required this.labels,
    required this.series,
    required this.textColor,
    required this.gridColor,
  });

  final List<String> labels;
  final List<ChartSeriesData> series;
  final Color textColor;
  final Color gridColor;

  @override
  void paint(Canvas canvas, Size size) {
    final allVals = [for (final s in series) ...s.values];
    if (allVals.isEmpty) return;
    final minV = allVals.reduce(math.min);
    final maxV = allVals.reduce(math.max);
    final span = (maxV - minV).abs() < 1e-6 ? 1.0 : (maxV - minV);
    final lo = minV > 0 ? math.min(0.0, minV) : minV;
    final hi = maxV + span * 0.1;
    final range = (hi - lo).abs() < 1e-6 ? 1.0 : (hi - lo);

    const leftPad = 38.0;
    const rightPad = 12.0;
    const topPad = 10.0;
    const bottomPad = 24.0;
    final plotW = math.max(10.0, size.width - leftPad - rightPad);
    final plotH = math.max(10.0, size.height - topPad - bottomPad);

    final gridPaint = Paint()
      ..color = gridColor
      ..strokeWidth = 0.8;
    for (var i = 0; i <= 4; i++) {
      final t = i / 4.0;
      final y = topPad + plotH * (1 - t);
      canvas.drawLine(Offset(leftPad, y), Offset(leftPad + plotW, y), gridPaint);
      final val = lo + range * t;
      _paintText(
        canvas,
        val.abs() >= 100 ? val.toStringAsFixed(0) : val.toStringAsFixed(1),
        Offset(0, y - 6),
        textColor,
        maxWidth: leftPad - 4,
      );
    }

    for (final s in series) {
      if (s.values.isEmpty) continue;
      final linePaint = Paint()
        ..color = s.color
        ..strokeWidth = 2.2
        ..style = PaintingStyle.stroke
        ..strokeCap = StrokeCap.round
        ..strokeJoin = StrokeJoin.round;
      final path = Path();
      final count = s.values.length;
      for (var i = 0; i < count; i++) {
        final x = count == 1
            ? leftPad + plotW / 2
            : leftPad + (plotW * i / (count - 1));
        final y = topPad + plotH * (1 - (s.values[i] - lo) / range);
        if (i == 0) {
          path.moveTo(x, y);
        } else {
          path.lineTo(x, y);
        }
      }
      canvas.drawPath(path, linePaint);

      final dotPaint = Paint()..color = s.color;
      for (var i = 0; i < count; i++) {
        final x = count == 1
            ? leftPad + plotW / 2
            : leftPad + (plotW * i / (count - 1));
        final y = topPad + plotH * (1 - (s.values[i] - lo) / range);
        canvas.drawCircle(Offset(x, y), 3.0, dotPaint);
      }
    }

    final n = labels.length;
    if (n > 0) {
      final step = math.max(1, (n / 5).ceil());
      for (var i = 0; i < n; i += step) {
        final x = n == 1 ? leftPad + plotW / 2 : leftPad + (plotW * i / (n - 1));
        _paintText(
          canvas,
          labels[i],
          Offset((x - 24).clamp(leftPad, size.width - 48), topPad + plotH + 6),
          textColor,
          maxWidth: 52,
        );
      }
    }
  }

  @override
  bool shouldRepaint(covariant _LineChartPainter old) => true;
}

class _BarChartPainter extends CustomPainter {
  _BarChartPainter({
    required this.labels,
    required this.series,
    required this.textColor,
    required this.gridColor,
  });

  final List<String> labels;
  final List<ChartSeriesData> series;
  final Color textColor;
  final Color gridColor;

  @override
  void paint(Canvas canvas, Size size) {
    final allVals = [for (final s in series) ...s.values];
    if (allVals.isEmpty) return;
    final maxV = math.max(1e-6, allVals.reduce(math.max) * 1.12);
    final groups = series.map((s) => s.values.length).reduce(math.max);
    if (groups <= 0) return;

    const leftPad = 36.0;
    const rightPad = 10.0;
    const topPad = 10.0;
    const bottomPad = 24.0;
    final plotW = math.max(10.0, size.width - leftPad - rightPad);
    final plotH = math.max(10.0, size.height - topPad - bottomPad);

    final gridPaint = Paint()
      ..color = gridColor
      ..strokeWidth = 0.8;
    for (var i = 0; i <= 4; i++) {
      final t = i / 4.0;
      final y = topPad + plotH * (1 - t);
      canvas.drawLine(Offset(leftPad, y), Offset(leftPad + plotW, y), gridPaint);
      _paintText(
        canvas,
        (maxV * t).toStringAsFixed(maxV >= 100 ? 0 : 1),
        Offset(0, y - 6),
        textColor,
        maxWidth: leftPad - 4,
      );
    }

    final groupW = plotW / groups;
    final barW = ((groupW * 0.72) / math.max(1, series.length)).clamp(4.0, 28.0);
    final totalBarW = barW * series.length;

    for (var g = 0; g < groups; g++) {
      final startX = leftPad + g * groupW + (groupW - totalBarW) / 2;
      for (var sIdx = 0; sIdx < series.length; sIdx++) {
        final s = series[sIdx];
        if (g >= s.values.length) continue;
        final val = s.values[g].clamp(0.0, maxV);
        final h = (val / maxV) * plotH;
        final rect = RRect.fromRectAndCorners(
          Rect.fromLTWH(startX + sIdx * barW, topPad + plotH - h, barW - 1.5, h),
          topLeft: const Radius.circular(4),
          topRight: const Radius.circular(4),
        );
        canvas.drawRRect(rect, Paint()..color = s.color);
      }
      if (g < labels.length) {
        _paintText(
          canvas,
          labels[g],
          Offset(leftPad + g * groupW + 2, topPad + plotH + 6),
          textColor,
          maxWidth: math.max(24, groupW - 4),
        );
      }
    }
  }

  @override
  bool shouldRepaint(covariant _BarChartPainter old) => true;
}

class _PieChartPainter extends CustomPainter {
  _PieChartPainter({
    required this.labels,
    required this.values,
    required this.donut,
    required this.textColor,
  });

  final List<String> labels;
  final List<double> values;
  final bool donut;
  final Color textColor;

  @override
  void paint(Canvas canvas, Size size) {
    final sum = values.fold<double>(0, (a, b) => a + math.max(0, b));
    if (sum <= 0) return;
    final center = Offset(size.width / 2, size.height / 2);
    final radius = math.min(size.width, size.height) * 0.42;
    final rect = Rect.fromCircle(center: center, radius: radius);
    var startAngle = -math.pi / 2;

    for (var i = 0; i < values.length; i++) {
      final v = math.max(0.0, values[i]);
      final sweep = (v / sum) * math.pi * 2;
      final paint = Paint()
        ..color = _kChartPalette[i % _kChartPalette.length]
        ..style = donut ? PaintingStyle.stroke : PaintingStyle.fill
        ..strokeWidth = donut ? radius * 0.36 : 0;
      canvas.drawArc(
        donut ? Rect.fromCircle(center: center, radius: radius * 0.82) : rect,
        startAngle,
        sweep,
        !donut,
        paint,
      );
      startAngle += sweep;
    }

    if (donut) {
      _paintText(
        canvas,
        sum >= 100 ? sum.toStringAsFixed(0) : sum.toStringAsFixed(1),
        Offset(center.dx - 24, center.dy - 7),
        textColor,
        fontSize: 13,
        align: TextAlign.center,
        maxWidth: 48,
      );
    }
  }

  @override
  bool shouldRepaint(covariant _PieChartPainter old) => true;
}

class _RadarChartPainter extends CustomPainter {
  _RadarChartPainter({
    required this.labels,
    required this.series,
    required this.textColor,
    required this.gridColor,
  });

  final List<String> labels;
  final List<ChartSeriesData> series;
  final Color textColor;
  final Color gridColor;

  @override
  void paint(Canvas canvas, Size size) {
    final axes = math.max(
      labels.length,
      series.isEmpty ? 0 : series.first.values.length,
    );
    if (axes < 3) return;
    final allVals = [for (final s in series) ...s.values];
    final maxV = math.max(1e-6, allVals.isEmpty ? 100.0 : allVals.reduce(math.max));
    final center = Offset(size.width / 2, size.height / 2);
    final radius = math.min(size.width, size.height) * 0.36;

    final gridPaint = Paint()
      ..color = gridColor
      ..style = PaintingStyle.stroke
      ..strokeWidth = 0.8;

    for (var ring = 1; ring <= 4; ring++) {
      final r = radius * ring / 4.0;
      final path = Path();
      for (var i = 0; i < axes; i++) {
        final a = -math.pi / 2 + (2 * math.pi * i / axes);
        final pt = Offset(center.dx + r * math.cos(a), center.dy + r * math.sin(a));
        if (i == 0) {
          path.moveTo(pt.dx, pt.dy);
        } else {
          path.lineTo(pt.dx, pt.dy);
        }
      }
      path.close();
      canvas.drawPath(path, gridPaint);
    }

    for (var i = 0; i < axes; i++) {
      final a = -math.pi / 2 + (2 * math.pi * i / axes);
      final outer = Offset(
        center.dx + radius * math.cos(a),
        center.dy + radius * math.sin(a),
      );
      canvas.drawLine(center, outer, gridPaint);
      if (i < labels.length) {
        final lx = center.dx + (radius + 14) * math.cos(a) - 22;
        final ly = center.dy + (radius + 14) * math.sin(a) - 6;
        _paintText(
          canvas,
          labels[i],
          Offset(lx.clamp(0, size.width - 48), ly.clamp(0, size.height - 14)),
          textColor,
          maxWidth: 48,
        );
      }
    }

    for (final s in series) {
      final path = Path();
      for (var i = 0; i < axes; i++) {
        final v = i < s.values.length ? (s.values[i] / maxV).clamp(0.0, 1.0) : 0.0;
        final a = -math.pi / 2 + (2 * math.pi * i / axes);
        final pt = Offset(
          center.dx + radius * v * math.cos(a),
          center.dy + radius * v * math.sin(a),
        );
        if (i == 0) {
          path.moveTo(pt.dx, pt.dy);
        } else {
          path.lineTo(pt.dx, pt.dy);
        }
      }
      path.close();
      canvas.drawPath(path, Paint()..color = s.color.withValues(alpha: 0.22));
      canvas.drawPath(
        path,
        Paint()
          ..color = s.color
          ..style = PaintingStyle.stroke
          ..strokeWidth = 2.0,
      );
    }
  }

  @override
  bool shouldRepaint(covariant _RadarChartPainter old) => true;
}

class _ScatterChartPainter extends CustomPainter {
  _ScatterChartPainter({
    required this.points,
    required this.textColor,
    required this.gridColor,
  });

  final List<ScatterPointData> points;
  final Color textColor;
  final Color gridColor;

  @override
  void paint(Canvas canvas, Size size) {
    if (points.isEmpty) return;
    final xs = points.map((p) => p.x).toList();
    final ys = points.map((p) => p.y).toList();
    final minX = xs.reduce(math.min);
    final maxX = xs.reduce(math.max);
    final minY = ys.reduce(math.min);
    final maxY = ys.reduce(math.max);
    final dx = (maxX - minX).abs() < 1e-6 ? 1.0 : (maxX - minX);
    final dy = (maxY - minY).abs() < 1e-6 ? 1.0 : (maxY - minY);

    const leftPad = 36.0;
    const rightPad = 14.0;
    const topPad = 12.0;
    const bottomPad = 22.0;
    final plotW = math.max(10.0, size.width - leftPad - rightPad);
    final plotH = math.max(10.0, size.height - topPad - bottomPad);

    final gridPaint = Paint()
      ..color = gridColor
      ..strokeWidth = 0.8;
    canvas.drawRect(Rect.fromLTWH(leftPad, topPad, plotW, plotH), gridPaint..style = PaintingStyle.stroke);

    for (final p in points) {
      final px = leftPad + ((p.x - minX) / dx) * plotW;
      final py = topPad + plotH * (1 - (p.y - minY) / dy);
      final c = _kChartPalette[p.seriesIndex % _kChartPalette.length];
      canvas.drawCircle(Offset(px, py), 4.5, Paint()..color = c);
      if (p.label.isNotEmpty) {
        _paintText(canvas, p.label, Offset(px + 6, py - 6), textColor, maxWidth: 60);
      }
    }
  }

  @override
  bool shouldRepaint(covariant _ScatterChartPainter old) => true;
}

class _GanttChartPainter extends CustomPainter {
  _GanttChartPainter({
    required this.tasks,
    required this.textColor,
    required this.gridColor,
  });

  final List<GanttTaskData> tasks;
  final Color textColor;
  final Color gridColor;

  @override
  void paint(Canvas canvas, Size size) {
    if (tasks.isEmpty) return;
    final minT = tasks.map((t) => t.start).reduce(math.min);
    final maxT = tasks.map((t) => t.end).reduce(math.max);
    final span = math.max(1e-6, maxT - minT);

    const labelW = 86.0;
    final plotW = math.max(20.0, size.width - labelW - 10);
    final rowH = (size.height / math.max(1, tasks.length)).clamp(20.0, 34.0);

    for (var i = 0; i < tasks.length; i++) {
      final t = tasks[i];
      final y = i * rowH + 4;
      _paintText(canvas, t.label, Offset(0, y + 3), textColor, maxWidth: labelW - 6);
      final x1 = labelW + ((t.start - minT) / span) * plotW;
      final w = math.max(8.0, ((t.end - t.start) / span) * plotW);
      final color = t.color ?? _kChartPalette[i % _kChartPalette.length];
      canvas.drawRRect(
        RRect.fromRectAndRadius(
          Rect.fromLTWH(x1, y, w, rowH - 10),
          const Radius.circular(5),
        ),
        Paint()..color = color.withValues(alpha: 0.28),
      );
      canvas.drawRRect(
        RRect.fromRectAndRadius(
          Rect.fromLTWH(x1, y, w * t.progress, rowH - 10),
          const Radius.circular(5),
        ),
        Paint()..color = color,
      );
    }
  }

  @override
  bool shouldRepaint(covariant _GanttChartPainter old) => true;
}

class _HeatmapChartPainter extends CustomPainter {
  _HeatmapChartPainter({
    required this.matrix,
    required this.xLabels,
    required this.yLabels,
    required this.baseColor,
    required this.textColor,
  });

  final List<List<double>> matrix;
  final List<String> xLabels;
  final List<String> yLabels;
  final Color baseColor;
  final Color textColor;

  @override
  void paint(Canvas canvas, Size size) {
    if (matrix.isEmpty) return;
    final rows = matrix.length;
    final cols = matrix.map((r) => r.length).reduce(math.max);
    if (cols <= 0) return;
    final allVals = [for (final r in matrix) ...r];
    final minV = allVals.reduce(math.min);
    final maxV = allVals.reduce(math.max);
    final span = (maxV - minV).abs() < 1e-6 ? 1.0 : (maxV - minV);

    const leftPad = 42.0;
    const bottomPad = 20.0;
    final cellW = (size.width - leftPad) / cols;
    final cellH = (size.height - bottomPad) / rows;

    for (var r = 0; r < rows; r++) {
      if (r < yLabels.length) {
        _paintText(
          canvas,
          yLabels[r],
          Offset(0, r * cellH + cellH * 0.3),
          textColor,
          maxWidth: leftPad - 4,
        );
      }
      for (var c = 0; c < matrix[r].length; c++) {
        final t = ((matrix[r][c] - minV) / span).clamp(0.0, 1.0);
        final rect = RRect.fromRectAndRadius(
          Rect.fromLTWH(
            leftPad + c * cellW + 1.5,
            r * cellH + 1.5,
            math.max(2, cellW - 3),
            math.max(2, cellH - 3),
          ),
          const Radius.circular(4),
        );
        canvas.drawRRect(
          rect,
          Paint()..color = baseColor.withValues(alpha: 0.12 + 0.82 * t),
        );
      }
    }

    for (var c = 0; c < math.min(cols, xLabels.length); c++) {
      _paintText(
        canvas,
        xLabels[c],
        Offset(leftPad + c * cellW + 2, rows * cellH + 4),
        textColor,
        maxWidth: math.max(20, cellW - 2),
      );
    }
  }

  @override
  bool shouldRepaint(covariant _HeatmapChartPainter old) => true;
}
