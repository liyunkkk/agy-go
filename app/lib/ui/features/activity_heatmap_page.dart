import 'package:acp_client/acp_client.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../l10n/app_strings.dart';
import '../../state/sessions_state.dart';
import '../common/empty_view.dart';
import '../common/list_page_row.dart';
import '../common/overview_card.dart';
import '../shell/page_frame.dart';
import '../theme/theme.dart';

/// Normalized date key (midnight local time) for daily heatmap bucketing.
DateTime normalizeDayKey(DateTime dt) {
  final l = dt.toLocal();
  return DateTime(l.year, l.month, l.day);
}

/// Aggregated 52-week conversation activity statistics powering "来过的日子".
class ActivityHeatmapSummary {
  const ActivityHeatmapSummary({
    required this.startDate,
    required this.endDate,
    required this.weeks,
    required this.sessionsByDay,
    required this.totalSessions,
    required this.activeDays,
    required this.currentStreak,
    required this.longestStreak,
    required this.maxDailyCount,
  });

  final DateTime startDate;
  final DateTime endDate;
  final int weeks;
  final Map<DateTime, List<AcpSessionInfo>> sessionsByDay;
  final int totalSessions;
  final int activeDays;
  final int currentStreak;
  final int longestStreak;
  final int maxDailyCount;

  int countFor(DateTime day) => sessionsByDay[normalizeDayKey(day)]?.length ?? 0;

  /// Returns an intensity level in `0..4` for GitHub-style cell coloring.
  int intensityFor(DateTime day) {
    final c = countFor(day);
    if (c <= 0) return 0;
    if (maxDailyCount <= 1) return 4;
    final ratio = c / maxDailyCount;
    if (ratio <= 0.25) return 1;
    if (ratio <= 0.50) return 2;
    if (ratio <= 0.75) return 3;
    return 4;
  }
}

/// Pure aggregator computing daily session buckets, active days, and streaks.
ActivityHeatmapSummary buildActivityHeatmap(
  List<AcpSessionInfo> sessions,
  Map<String, DateTime> createdAt, {
  DateTime? now,
  int weeks = 52,
}) {
  final today = normalizeDayKey(now ?? DateTime.now());
  // Align endDate to Saturday/Sunday? Keep today as the rightmost column's end
  // while starting on Monday `weeks - 1` full weeks before current week's Monday.
  final thisMonday = today.subtract(Duration(days: today.weekday - 1));
  final startDate = thisMonday.subtract(Duration(days: (weeks - 1) * 7));

  final byDay = <DateTime, List<AcpSessionInfo>>{};
  for (final s in sessions) {
    final ts = s.updatedAt ?? createdAt[s.sessionId];
    if (ts == null) continue;
    final day = normalizeDayKey(ts);
    if (day.isBefore(startDate) || day.isAfter(today)) continue;
    byDay.putIfAbsent(day, () => []).add(s);
  }
  for (final list in byDay.values) {
    list.sort((a, b) {
      final ta = a.updatedAt ?? createdAt[a.sessionId] ?? DateTime(2000);
      final tb = b.updatedAt ?? createdAt[b.sessionId] ?? DateTime(2000);
      return tb.compareTo(ta);
    });
  }

  var maxCount = 0;
  for (final list in byDay.values) {
    if (list.length > maxCount) maxCount = list.length;
  }

  // Longest streak across the window.
  var longest = 0;
  var run = 0;
  var cursor = startDate;
  while (!cursor.isAfter(today)) {
    if ((byDay[cursor]?.isNotEmpty ?? false)) {
      run++;
      if (run > longest) longest = run;
    } else {
      run = 0;
    }
    cursor = DateTime(cursor.year, cursor.month, cursor.day + 1);
  }

  // Current streak ending today (or yesterday if nothing yet today).
  var current = 0;
  var check = (byDay[today]?.isNotEmpty ?? false)
      ? today
      : DateTime(today.year, today.month, today.day - 1);
  while (!check.isBefore(startDate) && (byDay[check]?.isNotEmpty ?? false)) {
    current++;
    check = DateTime(check.year, check.month, check.day - 1);
  }

  return ActivityHeatmapSummary(
    startDate: startDate,
    endDate: today,
    weeks: weeks,
    sessionsByDay: byDay,
    totalSessions: sessions.length,
    activeDays: byDay.length,
    currentStreak: current,
    longestStreak: longest,
    maxDailyCount: maxCount,
  );
}

/// 52-week GitHub-style conversation activity heatmap ("来过的日子").
class ActivityHeatmapPage extends ConsumerStatefulWidget {
  const ActivityHeatmapPage({super.key});

  @override
  ConsumerState<ActivityHeatmapPage> createState() =>
      _ActivityHeatmapPageState();
}

class _ActivityHeatmapPageState extends ConsumerState<ActivityHeatmapPage> {
  DateTime? _selectedDay;

  String _formatDay(DateTime d) =>
      '${d.year}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';

  Color _cellColor(BuildContext context, int level, bool selected) {
    final scheme = Theme.of(context).colorScheme;
    final base = switch (level) {
      0 => scheme.onSurface.withValues(alpha: 0.06),
      1 => scheme.primary.withValues(alpha: 0.25),
      2 => scheme.primary.withValues(alpha: 0.48),
      3 => scheme.primary.withValues(alpha: 0.72),
      _ => scheme.primary,
    };
    return selected ? Color.lerp(base, scheme.tertiary, 0.25) ?? base : base;
  }

  @override
  Widget build(BuildContext context) {
    final sessionsState = ref.watch(sessionsProvider);
    final s = ref.watch(appStringsProvider);
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final dsh = DshColors.of(context);

    final summary = buildActivityHeatmap(
      sessionsState.sessions,
      sessionsState.sessionCreatedAt,
    );

    final visibleSessions = _selectedDay != null
        ? (summary.sessionsByDay[_selectedDay!] ?? const <AcpSessionInfo>[])
        : sessionsState.sessions.take(12).toList();

    return AppPage.list(
      title: s.activityHeatmap,
      subtitle: Text(
        s.tr(
          '过去 52 周的对话足迹与活跃连续天数，点击任意日期回看当日对话',
          'Your 52-week conversation footprint and streaks — tap any day to inspect sessions',
        ),
      ),
      children: [
        OverviewCard(
          margin: const EdgeInsets.symmetric(horizontal: 16),
          leading: const OverviewGlyph(AppIcons.calendar, tint: 4),
          title: Text(
            s.tr(
              '累计活跃 ${summary.activeDays} 天 · 共 ${summary.totalSessions} 次对话',
              '${summary.activeDays} active days · ${summary.totalSessions} sessions',
            ),
          ),
          subtitle: Text(
            s.tr(
              '当前连续 ${summary.currentStreak} 天 · 历史最长连续 ${summary.longestStreak} 天',
              'Current streak: ${summary.currentStreak}d · Longest streak: ${summary.longestStreak}d',
            ),
          ),
        ),
        const SizedBox(height: 12),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16),
          child: GlassSurface(
            tier: GlassTier.card,
            borderRadius: AppShape.radiusLg,
            padding: const EdgeInsets.all(14),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Text(
                      s.tr('最近 52 周热力图', 'Last 52 Weeks'),
                      style: theme.textTheme.titleSmall?.copyWith(
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    const Spacer(),
                    if (_selectedDay != null)
                      TextButton(
                        onPressed: () => setState(() => _selectedDay = null),
                        child: Text(s.tr('清除筛选', 'Clear')),
                      ),
                  ],
                ),
                const SizedBox(height: 8),
                SizedBox(
                  height: 126,
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Column(
                        mainAxisAlignment: MainAxisAlignment.spaceBetween,
                        children: [
                          const SizedBox(height: 14),
                          Text('一', style: AppType.monoLabel(color: dsh.textTertiary).copyWith(fontSize: 9.5)),
                          const SizedBox(height: 10),
                          Text('三', style: AppType.monoLabel(color: dsh.textTertiary).copyWith(fontSize: 9.5)),
                          const SizedBox(height: 10),
                          Text('五', style: AppType.monoLabel(color: dsh.textTertiary).copyWith(fontSize: 9.5)),
                          const SizedBox(height: 10),
                        ],
                      ),
                      const SizedBox(width: 6),
                      Expanded(
                        child: SingleChildScrollView(
                          scrollDirection: Axis.horizontal,
                          reverse: true,
                          child: Row(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              for (var w = 0; w < summary.weeks; w++)
                                _buildWeekColumn(
                                  context,
                                  summary,
                                  w,
                                  scheme,
                                  dsh,
                                ),
                            ],
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 8),
                Row(
                  children: [
                    Text(
                      _selectedDay != null
                          ? '${_formatDay(_selectedDay!)} · ${summary.countFor(_selectedDay!)} 次对话'
                          : s.tr('点击色块查看当日对话', 'Tap any square to filter'),
                      style: theme.textTheme.labelSmall?.copyWith(
                        color: dsh.textTertiary,
                      ),
                    ),
                    const Spacer(),
                    Text(
                      s.tr('少', 'Less'),
                      style: theme.textTheme.labelSmall?.copyWith(
                        color: dsh.textTertiary,
                        fontSize: 10,
                      ),
                    ),
                    const SizedBox(width: 4),
                    for (var lvl = 0; lvl <= 4; lvl++)
                      Container(
                        width: 10,
                        height: 10,
                        margin: const EdgeInsets.symmetric(horizontal: 1.5),
                        decoration: BoxDecoration(
                          color: _cellColor(context, lvl, false),
                          borderRadius: BorderRadius.circular(2.5),
                        ),
                      ),
                    const SizedBox(width: 4),
                    Text(
                      s.tr('多', 'More'),
                      style: theme.textTheme.labelSmall?.copyWith(
                        color: dsh.textTertiary,
                        fontSize: 10,
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
        const SizedBox(height: 14),
        if (visibleSessions.isEmpty)
          EmptyView(
            icon: AppIcons.calendar,
            title: _selectedDay != null
                ? s.tr('${_formatDay(_selectedDay!)} 当天没有对话记录', 'No conversations on ${_formatDay(_selectedDay!)}')
                : s.tr('暂无对话记录', 'No conversations yet'),
            message: s.tr(
              '与 Antigravity 开始对话后，你的每日思考与编码足迹会自动点亮热力图。',
              'Start chatting with Antigravity to light up your daily heatmap.',
            ),
          )
        else
          ListPageCard(
            title: _selectedDay != null
                ? '${_formatDay(_selectedDay!)}（${visibleSessions.length}）'
                : s.tr('近期对话足迹', 'Recent Conversations'),
            children: [
              for (final sess in visibleSessions)
                ListPageRow(
                  icon: AppIcons.chat,
                  title: sessionsState.displayTitle(sess),
                  subtitle: sess.updatedAt != null
                      ? _formatDay(sess.updatedAt!.toLocal())
                      : (sess.cwd.isNotEmpty ? sess.cwd : sess.sessionId),
                  onTap: () {
                    ref
                        .read(sessionsProvider.notifier)
                        .selectSession(sess.sessionId);
                    Navigator.of(context).popUntil((r) => r.isFirst);
                  },
                ),
            ],
          ),
      ],
    );
  }

  Widget _buildWeekColumn(
    BuildContext context,
    ActivityHeatmapSummary summary,
    int weekIndex,
    ColorScheme scheme,
    DshColors dsh,
  ) {
    final weekStart = DateTime(
      summary.startDate.year,
      summary.startDate.month,
      summary.startDate.day + weekIndex * 7,
    );
    final showMonth = weekIndex == 0 || weekStart.day <= 7;
    return Padding(
      padding: const EdgeInsets.only(right: 3),
      child: Column(
        children: [
          SizedBox(
            height: 14,
            child: showMonth
                ? Text(
                    '${weekStart.month}月',
                    style: AppType.monoLabel(
                      color: dsh.textTertiary,
                    ).copyWith(fontSize: 9),
                  )
                : const SizedBox.shrink(),
          ),
          for (var d = 0; d < 7; d++)
            () {
              final day = DateTime(
                weekStart.year,
                weekStart.month,
                weekStart.day + d,
              );
              final future = day.isAfter(summary.endDate);
              final selected = _selectedDay == day;
              final level = future ? 0 : summary.intensityFor(day);
              return GestureDetector(
                onTap: future
                    ? null
                    : () => setState(() {
                        _selectedDay = selected ? null : day;
                      }),
                child: Container(
                  key: ValueKey('heatmap-${_formatDay(day)}'),
                  width: 12,
                  height: 12,
                  margin: const EdgeInsets.only(bottom: 3),
                  decoration: BoxDecoration(
                    color: future
                        ? Colors.transparent
                        : _cellColor(context, level, selected),
                    borderRadius: BorderRadius.circular(3),
                    border: selected
                        ? Border.all(color: scheme.onSurface, width: 1.2)
                        : null,
                  ),
                ),
              );
            }(),
        ],
      ),
    );
  }
}
