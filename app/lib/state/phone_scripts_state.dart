import 'dart:async';
import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'phone_state.dart';

/// A single recorded phone-control MCP step inside a reusable automation script.
class PhoneScriptStep {
  const PhoneScriptStep({
    required this.tool,
    required this.summary,
    this.args = const {},
  });

  final String tool;
  final String summary;
  final Map<String, Object?> args;

  Map<String, Object?> toJson() => {
    'tool': tool,
    'summary': summary,
    'args': args,
  };

  factory PhoneScriptStep.fromJson(Map<String, Object?> map) => PhoneScriptStep(
    tool: map['tool'] as String? ?? '',
    summary: map['summary'] as String? ?? '',
    args: map['args'] is Map
        ? (map['args']! as Map).map((k, v) => MapEntry(k.toString(), v))
        : const {},
  );
}

/// Reusable recorded sequence of phone-control operations persisted locally.
class PhoneControlScript {
  const PhoneControlScript({
    required this.id,
    required this.name,
    this.description = '',
    this.steps = const [],
    required this.createdAt,
    this.lastRunAt,
  });

  final String id;
  final String name;
  final String description;
  final List<PhoneScriptStep> steps;
  final DateTime createdAt;
  final DateTime? lastRunAt;

  PhoneControlScript copyWith({
    String? name,
    String? description,
    List<PhoneScriptStep>? steps,
    DateTime? lastRunAt,
  }) => PhoneControlScript(
    id: id,
    name: name ?? this.name,
    description: description ?? this.description,
    steps: steps ?? this.steps,
    createdAt: createdAt,
    lastRunAt: lastRunAt ?? this.lastRunAt,
  );

  Map<String, Object?> toJson() => {
    'id': id,
    'name': name,
    'description': description,
    'steps': [for (final s in steps) s.toJson()],
    'createdAt': createdAt.toIso8601String(),
    'lastRunAt': lastRunAt?.toIso8601String(),
  };

  factory PhoneControlScript.fromJson(Map<String, Object?> map) =>
      PhoneControlScript(
        id: map['id'] as String? ??
            'script_${DateTime.now().microsecondsSinceEpoch}',
        name: map['name'] as String? ?? '未命名操控脚本',
        description: map['description'] as String? ?? '',
        steps: [
          if (map['steps'] is List)
            for (final item in map['steps']! as List)
              if (item is Map)
                PhoneScriptStep.fromJson(
                  item.map((k, v) => MapEntry(k.toString(), v)),
                ),
        ],
        createdAt:
            DateTime.tryParse(map['createdAt'] as String? ?? '') ??
            DateTime.now(),
        lastRunAt: DateTime.tryParse(map['lastRunAt'] as String? ?? ''),
      );

  /// Generates a clean, auditable replay instruction that runs every step
  /// through the live `phone_*` MCP tools and SafetyGate without bypassing checks.
  String buildReplayPrompt() {
    final buf = StringBuffer()
      ..writeln('请按顺序回放已录制的手机操控脚本「$name」：');
    if (description.trim().isNotEmpty) {
      buf.writeln('说明：${description.trim()}');
    }
    for (var i = 0; i < steps.length; i++) {
      final step = steps[i];
      final argPart = step.args.isNotEmpty
          ? ' 参数=${jsonEncode(step.args)}'
          : '';
      buf.writeln('${i + 1}. [${step.tool}] ${step.summary}$argPart');
    }
    buf.writeln('每一步均严格遵守 SafetyGate 安全确认规则；若遇异常请立即停止并汇报。');
    return buf.toString().trim();
  }
}

class PhoneScriptsState {
  const PhoneScriptsState({this.loaded = false, this.scripts = const []});

  final bool loaded;
  final List<PhoneControlScript> scripts;

  PhoneScriptsState copyWith({
    bool? loaded,
    List<PhoneControlScript>? scripts,
  }) => PhoneScriptsState(
    loaded: loaded ?? this.loaded,
    scripts: scripts ?? this.scripts,
  );
}

class PhoneScriptsController extends Notifier<PhoneScriptsState> {
  static const _prefsKey = 'agy.phone.scripts.v1';

  @override
  PhoneScriptsState build() {
    unawaited(_load());
    return const PhoneScriptsState();
  }

  Future<void> _load() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_prefsKey);
      if (!ref.mounted) return;
      final list = <PhoneControlScript>[];
      if (raw != null && raw.isNotEmpty) {
        final decoded = jsonDecode(raw);
        if (decoded is List) {
          for (final item in decoded) {
            if (item is Map) {
              list.add(
                PhoneControlScript.fromJson(
                  item.map((k, v) => MapEntry(k.toString(), v)),
                ),
              );
            }
          }
        }
      }
      state = PhoneScriptsState(loaded: true, scripts: list);
    } catch (_) {
      if (ref.mounted) state = state.copyWith(loaded: true);
    }
  }

  Future<void> _persist() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(
        _prefsKey,
        jsonEncode([for (final s in state.scripts) s.toJson()]),
      );
    } catch (_) {}
  }

  Future<void> saveScript(PhoneControlScript script) async {
    final idx = state.scripts.indexWhere((s) => s.id == script.id);
    final next = idx >= 0
        ? [
            for (var i = 0; i < state.scripts.length; i++)
              if (i == idx) script else state.scripts[i],
          ]
        : [script, ...state.scripts];
    state = state.copyWith(scripts: next);
    await _persist();
  }

  Future<PhoneControlScript?> saveFromAuditLog({
    required String name,
    required List<PhoneAuditEntry> entries,
    int maxSteps = 12,
  }) async {
    final valid = entries
        .where((e) => e.outcome == 'ok' && e.tool.startsWith('phone_'))
        .take(maxSteps)
        .toList()
        .reversed
        .toList();
    if (valid.isEmpty) return null;
    final now = DateTime.now();
    final script = PhoneControlScript(
      id: 'script_${now.microsecondsSinceEpoch}',
      name: name.trim().isEmpty ? '录制的操控脚本' : name.trim(),
      description: '从近期操控审计日志录制（共 ${valid.length} 步）',
      steps: [
        for (final e in valid)
          PhoneScriptStep(tool: e.tool, summary: e.summary),
      ],
      createdAt: now,
    );
    await saveScript(script);
    return script;
  }

  Future<void> markReplayed(String id) async {
    final now = DateTime.now();
    state = state.copyWith(
      scripts: [
        for (final s in state.scripts)
          if (s.id == id) s.copyWith(lastRunAt: now) else s,
      ],
    );
    await _persist();
  }

  Future<void> deleteScript(String id) async {
    state = state.copyWith(
      scripts: state.scripts.where((s) => s.id != id).toList(),
    );
    await _persist();
  }
}

final phoneScriptsProvider =
    NotifierProvider<PhoneScriptsController, PhoneScriptsState>(
      PhoneScriptsController.new,
    );
