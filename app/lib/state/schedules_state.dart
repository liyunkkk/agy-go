import 'dart:async';
import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'runtime_state.dart';
import 'settings_state.dart';

enum ScheduleFrequency {
  once,
  daily,
  weekly,
  intervalHours;

  String get wireValue => name;

  String get label => switch (this) {
    ScheduleFrequency.once => '单次',
    ScheduleFrequency.daily => '每天',
    ScheduleFrequency.weekly => '每周',
    ScheduleFrequency.intervalHours => '每隔 N 小时',
  };

  static ScheduleFrequency parse(String? raw) => switch (raw) {
    'once' => ScheduleFrequency.once,
    'weekly' => ScheduleFrequency.weekly,
    'intervalHours' => ScheduleFrequency.intervalHours,
    _ => ScheduleFrequency.daily,
  };
}

class ScheduledRunRecord {
  const ScheduledRunRecord({
    required this.id,
    required this.startedAt,
    required this.durationMs,
    required this.ok,
    this.output = '',
    this.error,
  });

  final String id;
  final DateTime startedAt;
  final int durationMs;
  final bool ok;
  final String output;
  final String? error;

  Map<String, Object?> toJson() => {
    'id': id,
    'startedAt': startedAt.toIso8601String(),
    'durationMs': durationMs,
    'ok': ok,
    'output': output,
    'error': error,
  };

  factory ScheduledRunRecord.fromJson(Map<String, Object?> map) =>
      ScheduledRunRecord(
        id: map['id'] as String? ??
            'run_${DateTime.now().microsecondsSinceEpoch}',
        startedAt:
            DateTime.tryParse(map['startedAt'] as String? ?? '') ??
            DateTime.now(),
        durationMs: (map['durationMs'] as num?)?.toInt() ?? 0,
        ok: map['ok'] as bool? ?? false,
        output: map['output'] as String? ?? '',
        error: map['error'] as String?,
      );
}

class ScheduledTask {
  const ScheduledTask({
    required this.id,
    required this.name,
    required this.prompt,
    required this.workspacePath,
    this.frequency = ScheduleFrequency.daily,
    this.hour = 9,
    this.minute = 0,
    this.weekday = DateTime.monday,
    this.intervalHours = 6,
    this.onceAt,
    this.permission = AgyToolPermission.requestReview,
    this.enabled = true,
    this.nextRunAt,
    this.lastRunAt,
    this.lastOk,
    this.runs = const [],
  });

  final String id;
  final String name;
  final String prompt;
  final String workspacePath;
  final ScheduleFrequency frequency;
  final int hour; // 0..23
  final int minute; // 0..59
  final int weekday; // 1 (Mon) .. 7 (Sun)
  final int intervalHours; // 1..168
  final DateTime? onceAt;
  final AgyToolPermission permission;
  final bool enabled;
  final DateTime? nextRunAt;
  final DateTime? lastRunAt;
  final bool? lastOk;
  final List<ScheduledRunRecord> runs;

  static const _weekdayNames = ['', '一', '二', '三', '四', '五', '六', '日'];

  String get scheduleSummary {
    String two(int n) => n.toString().padLeft(2, '0');
    final hhmm = '${two(hour)}:${two(minute)}';
    return switch (frequency) {
      ScheduleFrequency.daily => '每天 $hhmm',
      ScheduleFrequency.weekly =>
        '每周${_weekdayNames[weekday.clamp(1, 7)]} $hhmm',
      ScheduleFrequency.intervalHours => '每 ${intervalHours.clamp(1, 168)} 小时',
      ScheduleFrequency.once => onceAt != null
          ? '单次 ${two(onceAt!.month)}-${two(onceAt!.day)} ${two(onceAt!.hour)}:${two(onceAt!.minute)}'
          : '单次 $hhmm',
    };
  }

  /// Computes the next trigger timestamp strictly after [from].
  DateTime? computeNextRun(DateTime from) {
    final base = from.toLocal();
    final h = hour.clamp(0, 23);
    final m = minute.clamp(0, 59);
    switch (frequency) {
      case ScheduleFrequency.once:
        final target =
            onceAt?.toLocal() ??
            DateTime(base.year, base.month, base.day, h, m);
        if (target.isAfter(base)) return target;
        // If user set an explicit past onceAt, return null so it doesn't loop.
        if (onceAt != null) return null;
        return target.add(const Duration(days: 1));
      case ScheduleFrequency.daily:
        var candidate = DateTime(base.year, base.month, base.day, h, m);
        if (!candidate.isAfter(base)) {
          candidate = candidate.add(const Duration(days: 1));
        }
        return candidate;
      case ScheduleFrequency.weekly:
        final targetWd = weekday.clamp(1, 7);
        var daysAhead = (targetWd - base.weekday) % 7;
        var candidate = DateTime(
          base.year,
          base.month,
          base.day + daysAhead,
          h,
          m,
        );
        if (!candidate.isAfter(base)) {
          candidate = candidate.add(const Duration(days: 7));
        }
        return candidate;
      case ScheduleFrequency.intervalHours:
        final step = Duration(hours: intervalHours.clamp(1, 168));
        final anchor = lastRunAt?.toLocal();
        if (anchor != null) {
          var candidate = anchor.add(step);
          while (!candidate.isAfter(base)) {
            candidate = candidate.add(step);
          }
          return candidate;
        }
        return base.add(step);
    }
  }

  ScheduledTask copyWith({
    String? id,
    String? name,
    String? prompt,
    String? workspacePath,
    ScheduleFrequency? frequency,
    int? hour,
    int? minute,
    int? weekday,
    int? intervalHours,
    DateTime? onceAt,
    bool clearOnceAt = false,
    AgyToolPermission? permission,
    bool? enabled,
    DateTime? nextRunAt,
    bool clearNextRunAt = false,
    DateTime? lastRunAt,
    bool? lastOk,
    List<ScheduledRunRecord>? runs,
  }) => ScheduledTask(
    id: id ?? this.id,
    name: name ?? this.name,
    prompt: prompt ?? this.prompt,
    workspacePath: workspacePath ?? this.workspacePath,
    frequency: frequency ?? this.frequency,
    hour: hour ?? this.hour,
    minute: minute ?? this.minute,
    weekday: weekday ?? this.weekday,
    intervalHours: intervalHours ?? this.intervalHours,
    onceAt: clearOnceAt ? null : (onceAt ?? this.onceAt),
    permission: permission ?? this.permission,
    enabled: enabled ?? this.enabled,
    nextRunAt: clearNextRunAt ? null : (nextRunAt ?? this.nextRunAt),
    lastRunAt: lastRunAt ?? this.lastRunAt,
    lastOk: lastOk ?? this.lastOk,
    runs: runs ?? this.runs,
  );

  Map<String, Object?> toJson() => {
    'id': id,
    'name': name,
    'prompt': prompt,
    'workspacePath': workspacePath,
    'frequency': frequency.wireValue,
    'hour': hour,
    'minute': minute,
    'weekday': weekday,
    'intervalHours': intervalHours,
    'onceAt': onceAt?.toIso8601String(),
    'permission': permission.wireValue,
    'enabled': enabled,
    'nextRunAt': nextRunAt?.toIso8601String(),
    'lastRunAt': lastRunAt?.toIso8601String(),
    'lastOk': lastOk,
    'runs': [for (final r in runs) r.toJson()],
  };

  factory ScheduledTask.fromJson(Map<String, Object?> map) => ScheduledTask(
    id: map['id'] as String? ?? 'sched_${DateTime.now().microsecondsSinceEpoch}',
    name: map['name'] as String? ?? '未命名定时任务',
    prompt: map['prompt'] as String? ?? '',
    workspacePath: map['workspacePath'] as String? ?? '',
    frequency: ScheduleFrequency.parse(map['frequency'] as String?),
    hour: ((map['hour'] as num?)?.toInt() ?? 9).clamp(0, 23),
    minute: ((map['minute'] as num?)?.toInt() ?? 0).clamp(0, 59),
    weekday: ((map['weekday'] as num?)?.toInt() ?? DateTime.monday).clamp(1, 7),
    intervalHours: ((map['intervalHours'] as num?)?.toInt() ?? 6).clamp(1, 168),
    onceAt: DateTime.tryParse(map['onceAt'] as String? ?? ''),
    permission: AgyToolPermission.parse(map['permission'] as String?),
    enabled: map['enabled'] as bool? ?? true,
    nextRunAt: DateTime.tryParse(map['nextRunAt'] as String? ?? ''),
    lastRunAt: DateTime.tryParse(map['lastRunAt'] as String? ?? ''),
    lastOk: map['lastOk'] as bool?,
    runs: [
      if (map['runs'] is List)
        for (final item in map['runs']! as List)
          if (item is Map)
            ScheduledRunRecord.fromJson(
              item.map((k, v) => MapEntry(k.toString(), v)),
            ),
    ],
  );
}

class SchedulesState {
  const SchedulesState({
    this.loaded = false,
    this.tasks = const [],
    this.runningIds = const {},
    this.lastError,
  });

  final bool loaded;
  final List<ScheduledTask> tasks;
  final Set<String> runningIds;
  final String? lastError;

  int get enabledCount => tasks.where((t) => t.enabled).length;

  ScheduledTask? get nextUpcoming {
    ScheduledTask? best;
    for (final t in tasks) {
      if (!t.enabled || t.nextRunAt == null) continue;
      if (best == null || t.nextRunAt!.isBefore(best.nextRunAt!)) {
        best = t;
      }
    }
    return best;
  }

  SchedulesState copyWith({
    bool? loaded,
    List<ScheduledTask>? tasks,
    Set<String>? runningIds,
    String? lastError,
    bool clearError = false,
  }) => SchedulesState(
    loaded: loaded ?? this.loaded,
    tasks: tasks ?? this.tasks,
    runningIds: runningIds ?? this.runningIds,
    lastError: clearError ? null : (lastError ?? this.lastError),
  );
}

class SchedulesController extends Notifier<SchedulesState> {
  static const _prefsKey = 'agy.schedules.v1';
  static const _maxHistoryPerTask = 20;

  @override
  SchedulesState build() {
    unawaited(_load());
    return const SchedulesState();
  }

  Future<void> _load() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_prefsKey);
      if (!ref.mounted) return;
      final loaded = <ScheduledTask>[];
      if (raw != null && raw.isNotEmpty) {
        final decoded = jsonDecode(raw);
        if (decoded is List) {
          final now = DateTime.now();
          for (final item in decoded) {
            if (item is Map) {
              var task = ScheduledTask.fromJson(
                item.map((k, v) => MapEntry(k.toString(), v)),
              );
              if (task.enabled &&
                  (task.nextRunAt == null || !task.nextRunAt!.isAfter(now))) {
                final next = task.computeNextRun(now);
                task = task.copyWith(
                  nextRunAt: next,
                  clearNextRunAt: next == null,
                );
              }
              loaded.add(task);
            }
          }
        }
      }
      state = state.copyWith(loaded: true, tasks: loaded, clearError: true);
      await _reconcileNativeRunLogs();
      await _syncNativeAlarms();
    } catch (e) {
      if (ref.mounted) {
        state = state.copyWith(loaded: true, lastError: e.toString());
      }
    }
  }

  Future<void> _persist() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final encoded = jsonEncode([for (final t in state.tasks) t.toJson()]);
      await prefs.setString(_prefsKey, encoded);
    } catch (_) {}
  }

  Future<void> _syncNativeAlarms() async {
    final payload = <Map<String, Object?>>[
      for (final t in state.tasks)
        if (t.enabled && t.nextRunAt != null)
          {
            'id': t.id,
            'name': t.name,
            'prompt': t.prompt,
            'workspacePath': t.workspacePath,
            'permission': t.permission.wireValue,
            'frequency': t.frequency.wireValue,
            'hour': t.hour,
            'minute': t.minute,
            'weekday': t.weekday,
            'intervalHours': t.intervalHours,
            'triggerAtMs': t.nextRunAt!.millisecondsSinceEpoch,
          },
    ];
    await ref.read(runtimeChannelProvider).syncSchedules(payload);
  }

  /// Pulls any background AlarmManager execution records produced while the UI was closed.
  Future<void> _reconcileNativeRunLogs() async {
    final records = await ref.read(runtimeChannelProvider).takeScheduleRunLogs();
    if (!ref.mounted || records.isEmpty) return;
    final byTaskId = <String, List<ScheduledRunRecord>>{};
    for (final rec in records) {
      final taskId = rec['taskId'] as String?;
      if (taskId == null || taskId.isEmpty) continue;
      byTaskId.putIfAbsent(taskId, () => []).add(
        ScheduledRunRecord(
          id: rec['runId'] as String? ??
              'bg_${DateTime.now().microsecondsSinceEpoch}',
          startedAt: DateTime.fromMillisecondsSinceEpoch(
            (rec['startedAtMs'] as num?)?.toInt() ??
                DateTime.now().millisecondsSinceEpoch,
          ),
          durationMs: (rec['durationMs'] as num?)?.toInt() ?? 0,
          ok: rec['ok'] as bool? ?? false,
          output: rec['output'] as String? ?? '',
          error: rec['error'] as String?,
        ),
      );
    }
    if (byTaskId.isEmpty) return;
    final now = DateTime.now();
    var changed = false;
    final nextTasks = [
      for (final t in state.tasks)
        if (byTaskId.containsKey(t.id))
          () {
            changed = true;
            final incoming = byTaskId[t.id]!;
            final merged = <ScheduledRunRecord>[
              ...incoming.reversed,
              ...t.runs,
            ].take(_maxHistoryPerTask).toList();
            final latest = merged.first;
            final stillEnabled = t.frequency == ScheduleFrequency.once
                ? false
                : t.enabled;
            final nextAt = stillEnabled ? t.computeNextRun(now) : null;
            return t.copyWith(
              enabled: stillEnabled,
              lastRunAt: latest.startedAt,
              lastOk: latest.ok,
              nextRunAt: nextAt,
              clearNextRunAt: nextAt == null,
              runs: merged,
            );
          }()
        else
          t,
    ];
    if (changed) {
      state = state.copyWith(tasks: nextTasks);
      await _persist();
    }
  }

  Future<void> upsertTask(ScheduledTask raw) async {
    final now = DateTime.now();
    final nextRun = raw.enabled ? raw.computeNextRun(now) : null;
    final task = raw.copyWith(
      name: raw.name.trim().isEmpty ? '未命名定时任务' : raw.name.trim(),
      prompt: raw.prompt.trim(),
      nextRunAt: nextRun,
      clearNextRunAt: nextRun == null,
    );
    final idx = state.tasks.indexWhere((t) => t.id == task.id);
    final next = idx >= 0
        ? [
            for (var i = 0; i < state.tasks.length; i++)
              if (i == idx) task else state.tasks[i],
          ]
        : [task, ...state.tasks];
    state = state.copyWith(tasks: next, clearError: true);
    await _persist();
    await _syncNativeAlarms();
  }

  Future<void> toggleEnabled(String id, bool enabled) async {
    final now = DateTime.now();
    final next = [
      for (final t in state.tasks)
        if (t.id == id)
          () {
            final nextAt = enabled ? t.computeNextRun(now) : null;
            return t.copyWith(
              enabled: enabled,
              nextRunAt: nextAt,
              clearNextRunAt: nextAt == null,
            );
          }()
        else
          t,
    ];
    state = state.copyWith(tasks: next);
    await _persist();
    await _syncNativeAlarms();
  }

  Future<void> deleteTask(String id) async {
    state = state.copyWith(
      tasks: state.tasks.where((t) => t.id != id).toList(),
    );
    await _persist();
    await _syncNativeAlarms();
  }

  Future<void> clearHistory(String id) async {
    state = state.copyWith(
      tasks: [
        for (final t in state.tasks)
          if (t.id == id) t.copyWith(runs: const []) else t,
      ],
    );
    await _persist();
  }

  Future<ScheduledRunRecord?> runNow(String id) async {
    ScheduledTask? target;
    for (final t in state.tasks) {
      if (t.id == id) {
        target = t;
        break;
      }
    }
    if (target == null || state.runningIds.contains(id)) return null;

    state = state.copyWith(
      runningIds: {...state.runningIds, id},
      clearError: true,
    );
    final startedAt = DateTime.now();
    try {
      final res = await ref.read(runtimeChannelProvider).runScheduledPrompt(
        taskId: target.id,
        name: target.name,
        prompt: target.prompt,
        workspacePath: target.workspacePath,
        permission: target.permission.wireValue,
      );
      final durationMs =
          (res['durationMs'] as num?)?.toInt() ??
          DateTime.now().difference(startedAt).inMilliseconds;
      final ok = res['ok'] as bool? ?? false;
      final output = (res['output'] as String? ?? '').trim();
      final err = (res['error'] as String?)?.trim();
      final record = ScheduledRunRecord(
        id: 'run_${startedAt.microsecondsSinceEpoch}',
        startedAt: startedAt,
        durationMs: durationMs,
        ok: ok,
        output: output,
        error: ok ? null : (err?.isNotEmpty == true ? err : '执行失败'),
      );
      if (!ref.mounted) return record;
      final now = DateTime.now();
      final nextTasks = [
        for (final t in state.tasks)
          if (t.id == id)
            () {
              final nextAt = t.enabled ? t.computeNextRun(now) : null;
              return t.copyWith(
                lastRunAt: startedAt,
                lastOk: ok,
                nextRunAt: nextAt,
                clearNextRunAt: nextAt == null,
                runs: [record, ...t.runs].take(_maxHistoryPerTask).toList(),
              );
            }()
          else
            t,
      ];
      state = state.copyWith(
        tasks: nextTasks,
        runningIds: state.runningIds.where((e) => e != id).toSet(),
      );
      await _persist();
      await _syncNativeAlarms();
      return record;
    } catch (e) {
      final record = ScheduledRunRecord(
        id: 'run_${startedAt.microsecondsSinceEpoch}',
        startedAt: startedAt,
        durationMs: DateTime.now().difference(startedAt).inMilliseconds,
        ok: false,
        error: e.toString(),
      );
      if (ref.mounted) {
        final nextTasks = [
          for (final t in state.tasks)
            if (t.id == id)
              t.copyWith(
                lastRunAt: startedAt,
                lastOk: false,
                runs: [record, ...t.runs].take(_maxHistoryPerTask).toList(),
              )
            else
              t,
        ];
        state = state.copyWith(
          tasks: nextTasks,
          runningIds: state.runningIds.where((e) => e != id).toSet(),
          lastError: e.toString(),
        );
        await _persist();
      }
      return record;
    }
  }
}

final schedulesProvider = NotifierProvider<SchedulesController, SchedulesState>(
  SchedulesController.new,
);
