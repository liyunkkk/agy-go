// Adapted from DSH Go (AGPL-3.0) — see THIRD_PARTY_NOTICES.md.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:agy_remote/agy_remote.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'connection_state.dart';
import 'hosts_state.dart';
import 'runtime_state.dart';
import 'settings_state.dart';

/// A registered workspace directory mounted for sessions on the active host.
class WorkspaceItem {
  const WorkspaceItem({
    required this.id,
    required this.path,
    required this.title,
    this.isDefault = false,
    this.createdAt,
  });

  factory WorkspaceItem.fromJson(Map<String, Object?> json) => WorkspaceItem(
    id: json['id'] as String? ?? '',
    path: json['path'] as String? ?? '',
    title: json['title'] as String? ?? '',
    isDefault: json['isDefault'] == true,
    createdAt: json['createdAt'] is String
        ? DateTime.tryParse(json['createdAt'] as String)
        : null,
  );

  final String id;
  final String path;
  final String title;
  final bool isDefault;
  final DateTime? createdAt;

  String get displayTitle {
    final t = title.trim();
    if (isDefault && (t.isEmpty || t == 'default-workspace')) {
      return '默认工作区';
    }
    if (t.isNotEmpty) return t;
    final parts = path.split('/').where((p) => p.isNotEmpty).toList();
    return parts.isEmpty ? path : parts.last;
  }

  Map<String, Object?> toJson() => {
    'id': id,
    'path': path,
    'title': title,
    'isDefault': isDefault,
    if (createdAt != null) 'createdAt': createdAt!.toIso8601String(),
  };

  WorkspaceItem copyWith({String? title, String? path}) => WorkspaceItem(
    id: id,
    path: path ?? this.path,
    title: title ?? this.title,
    isDefault: isDefault,
    createdAt: createdAt,
  );
}

enum WorkspaceSectionKind { pinned, group, rest }

class WorkspaceSection {
  const WorkspaceSection(this.kind, this.title, this.items);

  final WorkspaceSectionKind kind;
  final String? title;
  final List<WorkspaceItem> items;
}

class WorkspacesState {
  const WorkspacesState({
    this.loaded = false,
    this.workspaces = const [],
    this.selectedId,
    this.pinnedIds = const [],
    this.groups = const {},
    this.recentPaths = const [],
    this.removedPaths = const [],
    this.defaultRemoved = false,
  });

  final bool loaded;
  final List<WorkspaceItem> workspaces;
  final String? selectedId;
  final List<String> pinnedIds;
  final Map<String, String> groups;
  final List<String> recentPaths;

  /// Normalized paths explicitly removed by the user so they are neither
  /// auto-readded as presets nor resurrected from legacy `agy acp` sessions.
  final List<String> removedPaths;

  /// True once the user explicitly removed the built-in default workspace so it
  /// is not re-inserted on subsequent restarts.
  final bool defaultRemoved;

  bool isPathRemoved(String rawPath) {
    final norm = normalizeWorkspacePath(rawPath);
    if (norm.isEmpty) return false;
    return removedPaths.contains(norm);
  }

  WorkspaceItem? byId(String? id) {
    if (id == null) return null;
    for (final w in workspaces) {
      if (w.id == id) return w;
    }
    return null;
  }

  WorkspaceItem? get selected => byId(selectedId);

  List<WorkspaceSection> get sections {
    final pinSet = pinnedIds.toSet();
    final pinned = [
      for (final w in workspaces)
        if (pinSet.contains(w.id)) w,
    ];
    final grouped = <String, List<WorkspaceItem>>{};
    final rest = <WorkspaceItem>[];
    for (final w in workspaces) {
      if (pinSet.contains(w.id)) continue;
      final g = groups[w.id];
      if (g == null || g.isEmpty) {
        rest.add(w);
      } else {
        grouped.putIfAbsent(g, () => []).add(w);
      }
    }
    final titled = pinned.isNotEmpty || grouped.isNotEmpty;
    return [
      if (pinned.isNotEmpty)
        WorkspaceSection(WorkspaceSectionKind.pinned, '置顶', pinned),
      for (final entry in grouped.entries)
        WorkspaceSection(WorkspaceSectionKind.group, entry.key, entry.value),
      if (rest.isNotEmpty)
        WorkspaceSection(
          WorkspaceSectionKind.rest,
          titled ? '其他' : null,
          rest,
        ),
    ];
  }

  List<String> get groupNames {
    final names = <String>{};
    for (final w in workspaces) {
      if (groups[w.id] case final g? when g.isNotEmpty) names.add(g);
    }
    return names.toList();
  }

  WorkspacesState copyWith({
    bool? loaded,
    List<WorkspaceItem>? workspaces,
    String? Function()? selectedId,
    List<String>? pinnedIds,
    Map<String, String>? groups,
    List<String>? recentPaths,
    List<String>? removedPaths,
    bool? defaultRemoved,
  }) => WorkspacesState(
    loaded: loaded ?? this.loaded,
    workspaces: workspaces ?? this.workspaces,
    selectedId: selectedId == null ? this.selectedId : selectedId(),
    pinnedIds: pinnedIds ?? this.pinnedIds,
    groups: groups ?? this.groups,
    recentPaths: recentPaths ?? this.recentPaths,
    removedPaths: removedPaths ?? this.removedPaths,
    defaultRemoved: defaultRemoved ?? this.defaultRemoved,
  );
}

/// Manages per-host registered workspaces, selection, pinning, grouping, and
/// Android PRoot/native bind synchronization.
class WorkspacesController extends Notifier<WorkspacesState> {
  static const _maxRecent = 4;
  static int _idSeq = 0;
  String _storageKey = '';
  int _gen = 0;
  Future<void> _loadFuture = Future<void>.value();
  final Map<String, WorkspacesState> _cache = {};

  static String keyFor(HostRef host) =>
      'agy.workspaces.${host.kind.name}.${host.id}';

  @override
  WorkspacesState build() {
    final host = ref.watch(hostsProvider.select((h) => h.active));
    final connCwd = ref.watch(
      activeConnectionProvider.select((a) => a.value?.defaultCwd),
    );
    final runtimePaths = ref.watch(
      localRuntimeProvider.select(
        (s) => (
          workspacePath: s.status.workspacePath,
          storagePath: s.status.phoneStoragePath,
          storageGranted: s.status.phoneStorageGranted,
          executionMode: s.status.executionMode,
          droidspacesWorkdir: s.status.droidspacesWorkdir,
        ),
      ),
    );
    final localSettings = ref.watch(
      settingsProvider.select(
        (s) => (
          phoneStorage: s.phoneStorage,
          runtimeMode: s.localRuntimeMode,
          dsWorkdir: s.droidspacesWorkdir,
        ),
      ),
    );
    final phoneStorage = localSettings.phoneStorage;
    final isDroidspaces =
        host.isLocal &&
        (localSettings.runtimeMode == LocalRuntimeMode.droidspaces ||
            runtimePaths.executionMode == 'droidspaces');
    final dsWorkdir = localSettings.dsWorkdir.trim().isNotEmpty
        ? localSettings.dsWorkdir.trim()
        : runtimePaths.droidspacesWorkdir;

    final defaultPath = host.isLocal
        ? (isDroidspaces
              ? dsWorkdir
              : (runtimePaths.workspacePath ?? connCwd ?? Directory.current.path))
        : (connCwd ?? '/root');
    final storageRoot = runtimePaths.storagePath;

    _storageKey = keyFor(host);
    final gen = ++_gen;
    _loadFuture = _load(
      _storageKey,
      gen: gen,
      host: host,
      defaultPath: defaultPath,
      includeStoragePreset:
          host.isLocal && phoneStorage && runtimePaths.storageGranted,
      storageRoot: storageRoot,
    );
    unawaited(_loadFuture);
    final cached = _cache[_storageKey];
    if (cached != null) {
      return cached;
    }
    return WorkspacesState(
      workspaces: [
        WorkspaceItem(
          id: 'default',
          path: defaultPath,
          title: 'default-workspace',
          isDefault: true,
        ),
      ],
    );
  }

  Future<void> _load(
    String key, {
    required int gen,
    required HostRef host,
    required String defaultPath,
    required bool includeStoragePreset,
    required String storageRoot,
  }) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(key);
      var workspaces = <WorkspaceItem>[];
      String? selectedId;
      var pinnedIds = <String>[];
      var groups = <String, String>{};
      var recent = <String>[];
      var removedPaths = <String>[];
      var defaultRemoved = false;

      if (raw != null && raw.isNotEmpty) {
        final map = jsonDecode(raw) as Map<String, Object?>;
        if (map['workspaces'] is List) {
          for (final item in (map['workspaces'] as List).whereType<Map>()) {
            final parsed = WorkspaceItem.fromJson(
              Map<String, Object?>.from(item),
            );
            if (parsed.id.isNotEmpty && parsed.path.isNotEmpty) {
              final cleanPath = normalizeWorkspacePath(parsed.path);
              workspaces.add(
                cleanPath == parsed.path
                    ? parsed
                    : parsed.copyWith(path: cleanPath),
              );
            }
          }
        }
        selectedId = map['selectedId'] as String?;
        if (map['pinnedIds'] is List) {
          pinnedIds = (map['pinnedIds'] as List).whereType<String>().toList();
        }
        if (map['groups'] is Map) {
          groups = {
            for (final e in (map['groups'] as Map).entries)
              if (e.key is String && e.value is String)
                e.key as String: e.value as String,
          };
        }
        if (map['recentPaths'] is List) {
          recent = (map['recentPaths'] as List).whereType<String>().toList();
        }
        if (map['removedPaths'] is List) {
          removedPaths = (map['removedPaths'] as List)
              .whereType<String>()
              .map(normalizeWorkspacePath)
              .where((p) => p.isNotEmpty)
              .toSet()
              .toList();
        }
        defaultRemoved = map['defaultRemoved'] == true;
      }

      // Keep the default workspace entry synchronized unless the user explicitly removed it.
      final normDefault = normalizeWorkspacePath(defaultPath);
      final defaultIdx = workspaces.indexWhere((w) => w.id == 'default');
      if (defaultIdx >= 0) {
        workspaces[defaultIdx] = workspaces[defaultIdx].copyWith(path: normDefault);
      } else if (!defaultRemoved && !removedPaths.contains(normDefault)) {
        workspaces.insert(
          0,
          WorkspaceItem(
            id: 'default',
            path: normDefault,
            title: 'default-workspace',
            isDefault: true,
            createdAt: DateTime.now(),
          ),
        );
      }

      // Convenience entry when phone storage is newly authorized & mounted,
      // unless the user explicitly removed it before.
      final normStorage = normalizeWorkspacePath(storageRoot);
      if (includeStoragePreset &&
          !removedPaths.contains(normStorage) &&
          !workspaces.any((w) => normalizeWorkspacePath(w.path) == normStorage)) {
        workspaces.add(
          WorkspaceItem(
            id: 'phone-storage',
            path: normStorage,
            title: '手机存储',
            createdAt: DateTime.now(),
          ),
        );
      }

      if (selectedId != null && !workspaces.any((w) => w.id == selectedId)) {
        selectedId = workspaces.firstOrNull?.id;
      }

      if (!ref.mounted || _storageKey != key || _gen != gen) return;
      final loadedState = WorkspacesState(
        loaded: true,
        workspaces: workspaces,
        selectedId: selectedId,
        pinnedIds: pinnedIds,
        groups: groups,
        recentPaths: recent,
        removedPaths: removedPaths,
        defaultRemoved: defaultRemoved,
      );
      _cache[key] = loadedState;
      state = loadedState;
      if (host.isLocal) {
        unawaited(_syncLocalBinds(workspaces));
      }
    } catch (_) {
      if (!ref.mounted || _storageKey != key || _gen != gen) return;
      state = state.copyWith(loaded: true);
    }
  }

  Future<void> _save(WorkspacesState next, {String? expectedKey}) async {
    final key = expectedKey ?? _storageKey;
    if (!ref.mounted || _storageKey != key) return;
    final isLocal = ref.read(hostsProvider).active.isLocal;
    _gen++;
    _cache[key] = next;
    state = next;
    final payload = jsonEncode({
      'workspaces': [for (final w in next.workspaces) w.toJson()],
      'selectedId': next.selectedId,
      'pinnedIds': next.pinnedIds,
      'groups': next.groups,
      'recentPaths': next.recentPaths,
      'removedPaths': next.removedPaths,
      'defaultRemoved': next.defaultRemoved,
    });
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(key, payload);
    } catch (_) {}
    if (isLocal && ref.mounted && _storageKey == key) {
      unawaited(_syncLocalBinds(next.workspaces));
    }
  }

  Future<void> _syncLocalBinds(List<WorkspaceItem> workspaces) async {
    final paths = [
      for (final w in workspaces)
        if (!w.isDefault &&
            w.path.startsWith('/') &&
            w.path != '/mnt/saf' &&
            !w.path.startsWith('/mnt/saf/'))
          w.path,
    ];
    await ref.read(runtimeChannelProvider).setWorkspaceBinds(paths);
  }

  Future<WorkspaceItem> add(String rawPath, {String? title}) async {
    final key = _storageKey;
    await _loadFuture;
    final clean = normalizeWorkspacePath(rawPath);
    String? safDefaultTitle;
    if (title == null || title.trim().isEmpty) {
      for (final m in ref.read(localRuntimeProvider).status.safMounts) {
        if (m.guestPath == clean) {
          safDefaultTitle = m.displayName;
          break;
        }
      }
    }
    if (!ref.mounted || _storageKey != key) {
      return WorkspaceItem(
        id: 'ws_${DateTime.now().microsecondsSinceEpoch}_${++_idSeq}',
        path: clean,
        title: (title?.trim().isNotEmpty ?? false)
            ? title!.trim()
            : (safDefaultTitle ?? _folderName(clean)),
        createdAt: DateTime.now(),
      );
    }
    final nextRemoved = state.removedPaths.where((p) => p != clean).toList();
    for (final existing in state.workspaces) {
      if (normalizeWorkspacePath(existing.path) == clean) {
        await _save(
          state.copyWith(
            selectedId: () => existing.id,
            removedPaths: nextRemoved,
          ),
          expectedKey: key,
        );
        return existing;
      }
    }
    final name = (title?.trim().isNotEmpty ?? false)
        ? title!.trim()
        : (safDefaultTitle ?? _folderName(clean));
    final item = WorkspaceItem(
      id: 'ws_${DateTime.now().microsecondsSinceEpoch}_${++_idSeq}',
      path: clean,
      title: name,
      createdAt: DateTime.now(),
    );
    final parent = _parentFolder(clean);
    final nextRecent = parent == null
        ? state.recentPaths
        : [
            parent,
            for (final p in state.recentPaths)
              if (p != parent) p,
          ].take(_maxRecent).toList();
    final next = state.copyWith(
      workspaces: [...state.workspaces, item],
      selectedId: () => item.id,
      recentPaths: nextRecent,
      removedPaths: nextRemoved,
    );
    await _save(next, expectedKey: key);
    return item;
  }

  Future<void> select(String? workspaceId) async {
    final key = _storageKey;
    await _loadFuture;
    if (!ref.mounted || _storageKey != key) return;
    await _save(state.copyWith(selectedId: () => workspaceId), expectedKey: key);
  }

  Future<void> rename(String workspaceId, String title) async {
    final key = _storageKey;
    await _loadFuture;
    if (!ref.mounted || _storageKey != key) return;
    final clean = title.trim();
    if (clean.isEmpty) return;
    final next = [
      for (final w in state.workspaces)
        if (w.id == workspaceId) w.copyWith(title: clean) else w,
    ];
    await _save(state.copyWith(workspaces: next), expectedKey: key);
  }

  Future<void> setPinned(String workspaceId, bool pinned) async {
    final key = _storageKey;
    await _loadFuture;
    if (!ref.mounted || _storageKey != key) return;
    final next = [
      if (pinned) workspaceId,
      for (final id in state.pinnedIds)
        if (id != workspaceId) id,
    ];
    await _save(state.copyWith(pinnedIds: next), expectedKey: key);
  }

  Future<void> setGroup(String workspaceId, String? group) async {
    final key = _storageKey;
    await _loadFuture;
    if (!ref.mounted || _storageKey != key) return;
    final clean = group?.trim() ?? '';
    final next = Map<String, String>.from(state.groups)..remove(workspaceId);
    if (clean.isNotEmpty) next[workspaceId] = clean;
    await _save(state.copyWith(groups: next), expectedKey: key);
  }

  Future<void> remove(String workspaceId) async {
    final key = _storageKey;
    await _loadFuture;
    if (!ref.mounted || _storageKey != key) return;
    final target = state.byId(workspaceId);
    final isRemovingDefault =
        workspaceId == 'default' || target?.isDefault == true;
    final targetPath = target != null ? normalizeWorkspacePath(target.path) : '';
    final nextList = state.workspaces.where((w) => w.id != workspaceId).toList();
    final nextGroups = Map<String, String>.from(state.groups)..remove(workspaceId);
    final nextPins = state.pinnedIds.where((id) => id != workspaceId).toList();
    final nextRemoved = [
      ...state.removedPaths,
      if (targetPath.isNotEmpty && !state.removedPaths.contains(targetPath))
        targetPath,
    ];
    final nextSelected = state.selectedId == workspaceId
        ? nextList.firstOrNull?.id
        : state.selectedId;
    await _save(
      state.copyWith(
        workspaces: nextList,
        selectedId: () => nextSelected,
        pinnedIds: nextPins,
        groups: nextGroups,
        removedPaths: nextRemoved,
        defaultRemoved: state.defaultRemoved || isRemovingDefault,
      ),
      expectedKey: key,
    );
  }

  /// Hides an unregistered historical workspace path permanently (until re-added).
  Future<void> hidePath(String rawPath) async {
    final key = _storageKey;
    await _loadFuture;
    if (!ref.mounted || _storageKey != key) return;
    final norm = normalizeWorkspacePath(rawPath);
    if (norm.isEmpty || state.removedPaths.contains(norm)) return;
    await _save(
      state.copyWith(removedPaths: [...state.removedPaths, norm]),
      expectedKey: key,
    );
  }

  static String _folderName(String path) {
    for (final preset in phoneStoragePresets) {
      if (path == preset.pathFor('/storage/emulated/0') ||
          path == preset.pathFor('/sdcard')) {
        return preset.title;
      }
    }
    final parts = path.split('/').where((p) => p.isNotEmpty).toList();
    return parts.isEmpty ? path : parts.last;
  }

  static String? _parentFolder(String path) {
    final idx = path.lastIndexOf('/');
    if (idx <= 0) return null;
    return path.substring(0, idx);
  }
}

/// Standard Android shared-storage directories that can be mounted directly as
/// workspaces or browsed from the 2-step directory picker (mirroring DSH Go).
class PhoneStoragePreset {
  const PhoneStoragePreset({
    required this.id,
    required this.title,
    required this.relativePath,
    required this.subtitle,
  });

  final String id;
  final String title;
  final String relativePath;
  final String subtitle;

  String pathFor(String storageRoot) {
    final base = storageRoot.endsWith('/') && storageRoot.length > 1
        ? storageRoot.substring(0, storageRoot.length - 1)
        : storageRoot;
    return relativePath.isEmpty ? base : '$base/$relativePath';
  }
}

const phoneStoragePresets = <PhoneStoragePreset>[
  PhoneStoragePreset(
    id: 'phone-storage',
    title: '手机存储',
    relativePath: '',
    subtitle: '手机内部存储根目录',
  ),
];

final workspacesProvider =
    NotifierProvider<WorkspacesController, WorkspacesState>(
      WorkspacesController.new,
    );

final selectedWorkspaceProvider = Provider<WorkspaceItem?>(
  (ref) => ref.watch(workspacesProvider).selected,
);

/// The real filesystem path passed to `agy acp` as `cwd` for new sessions and
/// opened by default in the Workspace Files browser.
/// Maps Android app-private paths (`/data/user/...`, `/data/data/...`) to the
/// active Droidspaces container workdir so `agy acp` never fails with `no such directory`.
String sanitizeLocalWorkspaceCwd(
  String rawPath, {
  required bool isLocal,
  required bool isDroidspaces,
  required String droidspacesWorkdir,
}) {
  final clean = normalizeWorkspacePath(rawPath);
  if (!isLocal || !isDroidspaces) return clean;
  if (clean.isEmpty ||
      clean.startsWith('/data/user/') ||
      clean.startsWith('/data/data/')) {
    return normalizeWorkspacePath(
      droidspacesWorkdir.trim().isNotEmpty
          ? droidspacesWorkdir.trim()
          : '/storage/emulated/0/Download/agy-worker',
    );
  }
  return clean;
}

final effectiveWorkingDirProvider = Provider<String>((ref) {
  final host = ref.watch(hostsProvider.select((h) => h.active));
  final settings = ref.watch(
    settingsProvider.select(
      (s) => (mode: s.localRuntimeMode, dsWorkdir: s.droidspacesWorkdir),
    ),
  );
  final runtime = ref.watch(localRuntimeProvider).status;
  final isDroidspaces =
      host.isLocal &&
      (settings.mode == LocalRuntimeMode.droidspaces ||
          runtime.executionMode == 'droidspaces');
  final dsWorkdir = settings.dsWorkdir.trim().isNotEmpty
      ? settings.dsWorkdir.trim()
      : runtime.droidspacesWorkdir;

  String finalize(String raw) => sanitizeLocalWorkspaceCwd(
    raw,
    isLocal: host.isLocal,
    isDroidspaces: isDroidspaces,
    droidspacesWorkdir: dsWorkdir,
  );

  final ws = ref.watch(workspacesProvider);
  final selected = ws.selected;
  if (selected != null && selected.path.isNotEmpty) {
    return finalize(selected.path);
  }
  if (ws.workspaces.isNotEmpty && ws.workspaces.first.path.isNotEmpty) {
    return finalize(ws.workspaces.first.path);
  }
  final conn = ref.watch(activeConnectionProvider).value;
  if (conn != null && conn.defaultCwd.isNotEmpty) {
    return finalize(conn.defaultCwd);
  }
  return finalize(runtime.workspacePath ?? Directory.current.path);
});

/// Human-readable short display path (mirrors DSH Go's workspace_format).
String displayWorkspacePath(
  String rawPath, {
  required bool local,
  String? homePath,
  String storageRoot = '/storage/emulated/0',
}) {
  final path = decodeWorkspacePath(rawPath);
  if (local) {
    if (path == '/mnt/saf') return 'SAF 外部目录';
    if (path.startsWith('/mnt/saf/')) {
      return 'SAF/${path.substring('/mnt/saf/'.length)}';
    }
    if (path == storageRoot || path == '/sdcard') return '手机存储';
    if (path.startsWith('$storageRoot/')) {
      return '手机存储/${path.substring(storageRoot.length + 1)}';
    }
    if (path.startsWith('/sdcard/')) {
      return '手机存储/${path.substring('/sdcard/'.length)}';
    }
    if (homePath != null && homePath.isNotEmpty) {
      if (path == '$homePath/workspace') return '~/workspace';
      if (path == homePath) return '~';
      if (path.startsWith('$homePath/')) {
        return '~/${path.substring(homePath.length + 1)}';
      }
    }
  }
  return path;
}

/// Safely decodes `file://` prefixes and per-segment URL percent-encoded UTF-8
/// (e.g. `%E5%86%AC%E6%97%A5...%5Bv.2.15%5D` -> `冬日...[v.2.15]`) returned by
/// `agy acp` in `session/list`, while leaving malformed literal `%` intact.
String decodeWorkspacePath(String raw) {
  var p = raw.trim();
  if (p.startsWith('file://')) {
    p = p.substring('file://'.length);
  }
  if (!p.contains('%')) return p;
  final pct = RegExp(r'%[0-9A-Fa-f]{2}');
  for (var pass = 0; pass < 2; pass++) {
    var changed = false;
    final segments = p.split('/');
    for (var i = 0; i < segments.length; i++) {
      final seg = segments[i];
      if (!pct.hasMatch(seg)) continue;
      try {
        final decoded = Uri.decodeComponent(seg);
        if (decoded != seg) {
          segments[i] = decoded;
          changed = true;
        }
      } catch (_) {}
    }
    if (!changed) break;
    p = segments.join('/');
  }
  return p;
}

/// Canonicalizes workspace/session paths (decodes percent-encoding & `file://`,
/// trims trailing `/`, and unifies Android `/sdcard`, `/storage/self/primary`,
/// and `/data/data` symlink aliases) so sessions reliably match their workspace.
String normalizeWorkspacePath(String raw) {
  var p = decodeWorkspacePath(raw);
  while (p.length > 1 && p.endsWith('/')) {
    p = p.substring(0, p.length - 1);
  }
  if (p == '/sdcard' || p == '/storage/self/primary') {
    return '/storage/emulated/0';
  }
  if (p.startsWith('/sdcard/')) {
    return '/storage/emulated/0/${p.substring('/sdcard/'.length)}';
  }
  if (p.startsWith('/storage/self/primary/')) {
    return '/storage/emulated/0/${p.substring('/storage/self/primary/'.length)}';
  }
  if (p.startsWith('/data/data/')) {
    return '/data/user/0/${p.substring('/data/data/'.length)}';
  }
  return p;
}

/// Finds the registered [WorkspaceItem] owning [cwd] via longest-prefix match.
WorkspaceItem? matchWorkspaceForCwd(
  String cwd,
  List<WorkspaceItem> workspaces,
) {
  final norm = normalizeWorkspacePath(cwd);
  if (norm.isEmpty) return null;
  WorkspaceItem? best;
  var bestLen = -1;
  for (final ws in workspaces) {
    final wsNorm = normalizeWorkspacePath(ws.path);
    if (wsNorm.isEmpty) continue;
    final exact = norm == wsNorm;
    final inside = wsNorm == '/'
        ? norm.startsWith('/')
        : norm.startsWith('$wsNorm/');
    if ((exact || inside) && wsNorm.length > bestLen) {
      best = ws;
      bestLen = wsNorm.length;
    }
  }
  return best;
}
