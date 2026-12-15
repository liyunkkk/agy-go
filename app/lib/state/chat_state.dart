import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:acp_client/acp_client.dart';
import 'package:agy_remote/agy_remote.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart' show AppLifecycleState, WidgetsBinding;
import 'package:shared_preferences/shared_preferences.dart';

import '../share/conversation_export.dart';
import '../ui/chat/tool_format.dart';
import 'agy_config_state.dart';
import 'connection_state.dart';
import 'drawer_view_state.dart';
import 'mcp_oauth_client.dart';
import 'phone_state.dart';
import 'runtime_state.dart';
import 'sessions_state.dart';
import 'settings_state.dart';
import 'system_state.dart';
import 'turn_telemetry.dart';
import 'workspaces_state.dart';

export 'turn_telemetry.dart';

/// A staged image or file attachment ready to be sent with the next ACP prompt.
class ChatAttachment {
  const ChatAttachment({
    required this.id,
    required this.name,
    required this.path,
    required this.mimeType,
    this.sizeBytes = 0,
    this.bytes,
  });

  final String id;
  final String name;
  final String path;
  final String mimeType;
  final int sizeBytes;
  final Uint8List? bytes;

  bool get isImage => mimeType.toLowerCase().startsWith('image/');

  AcpContentBlock toAcpBlock() {
    if (isImage && bytes != null && bytes!.isNotEmpty) {
      return AcpImageBlock(
        data: base64Encode(bytes!),
        mimeType: mimeType,
        uri: path.isNotEmpty ? 'file://$path' : null,
      );
    }
    return AcpResourceLinkBlock(
      uri: path.startsWith('/') ? 'file://$path' : path,
      name: name,
      mimeType: mimeType,
      title: name,
    );
  }
}

/// Lightweight live summary of a parked background conversation so Header,
/// Drawer, Live Activity, and Starling Pet reflect background tools, retries,
/// and permission prompts without copying full transcripts on every token.
class BackgroundSessionSummary {
  const BackgroundSessionSummary({
    required this.sessionId,
    this.title,
    this.isBusy = false,
    this.livePhase = TurnLivePhase.waiting,
    this.liveStatusLabel,
    this.activeToolLabel,
    this.activeToolCount = 0,
    this.hasPendingPermission = false,
    this.pendingPermissionLabel,
    this.activeRetrySummary,
    this.turnStartedAt,
    this.error,
    this.lastStopReason,
  });

  final String sessionId;
  final String? title;
  final bool isBusy;
  final TurnLivePhase livePhase;
  final String? liveStatusLabel;
  final String? activeToolLabel;
  final int activeToolCount;
  final bool hasPendingPermission;
  final String? pendingPermissionLabel;
  final String? activeRetrySummary;
  final DateTime? turnStartedAt;
  final String? error;
  final AcpStopReason? lastStopReason;

  @override
  bool operator ==(Object other) =>
      other is BackgroundSessionSummary &&
      other.sessionId == sessionId &&
      other.title == title &&
      other.isBusy == isBusy &&
      other.livePhase == livePhase &&
      other.liveStatusLabel == liveStatusLabel &&
      other.activeToolLabel == activeToolLabel &&
      other.activeToolCount == activeToolCount &&
      other.hasPendingPermission == hasPendingPermission &&
      other.pendingPermissionLabel == pendingPermissionLabel &&
      other.activeRetrySummary == activeRetrySummary &&
      other.turnStartedAt == turnStartedAt &&
      other.error == error &&
      other.lastStopReason == lastStopReason;

  @override
  int get hashCode => Object.hash(
    sessionId,
    title,
    isBusy,
    livePhase,
    liveStatusLabel,
    activeToolLabel,
    activeToolCount,
    hasPendingPermission,
    pendingPermissionLabel,
    activeRetrySummary,
    turnStartedAt,
    error,
    lastStopReason,
  );
}

class ChatState {
  const ChatState({
    this.sessionId,
    this.sessionCwd,
    this.draftSessionId,
    this.draftSessionCwd,
    this.draftAdditionalDirs = const [],
    this.additionalDirectories = const [],
    this.transcript = const ChatTranscript(),
    this.pendingPermissions = const [],
    this.attachments = const [],
    this.queuedMessages = const [],
    this.sessionAgentMode,
    this.sessionToolPermission,
    this.allowAllForSession = false,
    this.turnStartedAt,
    this.lastActivityAt,
    this.livePhase = TurnLivePhase.waiting,
    this.liveStatusLabel,
    this.turnChars = 0,
    this.thoughtChars = 0,
    this.answerChars = 0,
    this.liveTokensPerSecond,
    this.estimatedTurnTokens = 0,
    this.activeRetry,
    this.retryCount = 0,
    this.turnEvents = const [],
    this.turnLogs = const [],
    this.backgroundRunningIds = const {},
    this.backgroundSummaries = const {},
    this.isSending = false,
    this.isStopping = false,
    this.isLoadingSession = false,
    this.isPreparingModels = false,
    this.isUpdatingModel = false,
    this.authRequired = false,
    this.quotedText,
    this.error,
    this.modelError,
  });

  /// Active conversation session ID (null on fresh empty screen before message #1).
  final String? sessionId;
  final String? sessionCwd;

  /// Pre-warmed silent ACP draft session used to discover & switch models/effort
  /// before message #1, then seamlessly promoted to [sessionId] on send.
  final String? draftSessionId;
  final String? draftSessionCwd;
  final List<String> draftAdditionalDirs;

  final List<String> additionalDirectories;
  final ChatTranscript transcript;
  final List<PendingPermission> pendingPermissions;
  final List<ChatAttachment> attachments;
  final List<String> queuedMessages;
  final AgyAgentMode? sessionAgentMode;
  final AgyToolPermission? sessionToolPermission;
  final bool allowAllForSession;
  final DateTime? turnStartedAt;
  final DateTime? lastActivityAt;
  final TurnLivePhase livePhase;
  final String? liveStatusLabel;
  final int turnChars;
  final int thoughtChars;
  final int answerChars;
  final double? liveTokensPerSecond;
  final int estimatedTurnTokens;
  final TurnRetryInfo? activeRetry;
  final int retryCount;
  final List<TurnActivityLogEntry> turnEvents;
  final List<String> turnLogs;

  /// Session IDs currently generating in the background while the user views
  /// another conversation or workspace.
  final Set<String> backgroundRunningIds;

  /// Lightweight live summaries for active or approval-blocked background sessions.
  final Map<String, BackgroundSessionSummary> backgroundSummaries;

  final bool isSending;
  final bool isStopping;
  final bool isLoadingSession;
  final bool isPreparingModels;
  final bool isUpdatingModel;
  final bool authRequired;
  final String? quotedText;
  final String? error;
  final String? modelError;

  bool get isBusy => isSending || (!isLoadingSession && transcript.isStreaming);

  bool get hasAnyRunningSession => isBusy || backgroundRunningIds.isNotEmpty;

  /// Parked background sessions currently blocked waiting for user approval.
  Set<String> get backgroundPendingPermissionIds => {
    for (final entry in backgroundSummaries.entries)
      if (entry.value.hasPendingPermission) entry.key,
  };

  bool get hasAnyPendingPermission =>
      pendingPermissions.isNotEmpty ||
      backgroundSummaries.values.any((s) => s.hasPendingPermission);

  /// All session IDs currently running (foreground + parked background sessions).
  Set<String> get runningSessionIds => {
    if (isBusy && sessionId != null) sessionId!,
    ...backgroundRunningIds,
  };

  /// The live ACP session ID backing RPCs (active chat or pre-warmed draft).
  String? get activeRpcSessionId => sessionId ?? draftSessionId;

  AcpConfigOption? get modelConfigOption =>
      transcript.configOptions.where((c) => c.isModelOption).firstOrNull;

  AcpConfigOption? get thoughtLevelOption =>
      transcript.configOptions.where((c) => c.isThoughtLevelOption).firstOrNull;

  List<AcpConfigOption> get otherConfigOptions => transcript.configOptions
      .where((c) => !c.isModelOption && !c.isThoughtLevelOption && !c.isModeOption)
      .toList();

  ChatState copyWith({
    String? sessionId,
    bool clearSessionId = false,
    String? sessionCwd,
    bool clearSessionCwd = false,
    String? draftSessionId,
    String? draftSessionCwd,
    List<String>? draftAdditionalDirs,
    bool clearDraftSession = false,
    List<String>? additionalDirectories,
    ChatTranscript? transcript,
    List<PendingPermission>? pendingPermissions,
    List<ChatAttachment>? attachments,
    List<String>? queuedMessages,
    AgyAgentMode? Function()? sessionAgentMode,
    AgyToolPermission? Function()? sessionToolPermission,
    bool? allowAllForSession,
    DateTime? Function()? turnStartedAt,
    DateTime? Function()? lastActivityAt,
    TurnLivePhase? livePhase,
    String? Function()? liveStatusLabel,
    int? turnChars,
    int? thoughtChars,
    int? answerChars,
    double? Function()? liveTokensPerSecond,
    int? estimatedTurnTokens,
    TurnRetryInfo? Function()? activeRetry,
    int? retryCount,
    List<TurnActivityLogEntry>? turnEvents,
    List<String>? turnLogs,
    Set<String>? backgroundRunningIds,
    Map<String, BackgroundSessionSummary>? backgroundSummaries,
    bool? isSending,
    bool? isStopping,
    bool? isLoadingSession,
    bool? isPreparingModels,
    bool? isUpdatingModel,
    bool? authRequired,
    String? quotedText,
    bool clearQuotedText = false,
    String? error,
    bool clearError = false,
    String? modelError,
    bool clearModelError = false,
  }) => ChatState(
    sessionId: clearSessionId ? null : (sessionId ?? this.sessionId),
    sessionCwd: clearSessionCwd ? null : (sessionCwd ?? this.sessionCwd),
    draftSessionId: clearDraftSession
        ? null
        : (draftSessionId ?? this.draftSessionId),
    draftSessionCwd: clearDraftSession
        ? null
        : (draftSessionCwd ?? this.draftSessionCwd),
    draftAdditionalDirs: clearDraftSession
        ? const []
        : (draftAdditionalDirs ?? this.draftAdditionalDirs),
    additionalDirectories: additionalDirectories ?? this.additionalDirectories,
    transcript: transcript ?? this.transcript,
    pendingPermissions: pendingPermissions ?? this.pendingPermissions,
    attachments: attachments ?? this.attachments,
    queuedMessages: queuedMessages ?? this.queuedMessages,
    sessionAgentMode: sessionAgentMode == null
        ? this.sessionAgentMode
        : sessionAgentMode(),
    sessionToolPermission: sessionToolPermission == null
        ? this.sessionToolPermission
        : sessionToolPermission(),
    allowAllForSession: allowAllForSession ?? this.allowAllForSession,
    turnStartedAt: turnStartedAt == null ? this.turnStartedAt : turnStartedAt(),
    lastActivityAt: lastActivityAt == null
        ? this.lastActivityAt
        : lastActivityAt(),
    livePhase: livePhase ?? this.livePhase,
    liveStatusLabel: liveStatusLabel == null
        ? this.liveStatusLabel
        : liveStatusLabel(),
    turnChars: turnChars ?? this.turnChars,
    thoughtChars: thoughtChars ?? this.thoughtChars,
    answerChars: answerChars ?? this.answerChars,
    liveTokensPerSecond: liveTokensPerSecond == null
        ? this.liveTokensPerSecond
        : liveTokensPerSecond(),
    estimatedTurnTokens: estimatedTurnTokens ?? this.estimatedTurnTokens,
    activeRetry: activeRetry == null ? this.activeRetry : activeRetry(),
    retryCount: retryCount ?? this.retryCount,
    turnEvents: turnEvents ?? this.turnEvents,
    turnLogs: turnLogs ?? this.turnLogs,
    backgroundRunningIds: backgroundRunningIds ?? this.backgroundRunningIds,
    backgroundSummaries: backgroundSummaries ?? this.backgroundSummaries,
    isSending: isSending ?? this.isSending,
    isStopping: isStopping ?? this.isStopping,
    isLoadingSession: isLoadingSession ?? this.isLoadingSession,
    isPreparingModels: isPreparingModels ?? this.isPreparingModels,
    isUpdatingModel: isUpdatingModel ?? this.isUpdatingModel,
    authRequired: authRequired ?? this.authRequired,
    quotedText: clearQuotedText ? null : (quotedText ?? this.quotedText),
    error: clearError ? null : (error ?? this.error),
    modelError: clearModelError ? null : (modelError ?? this.modelError),
  );
}

class _ParkedSession {
  _ParkedSession(this.snapshot) : lastTouched = DateTime.now();

  ChatState snapshot;
  DateTime lastTouched;
}

class ChatController extends Notifier<ChatState> {
  static const _maxTurnEvents = 16;
  static const _maxTurnLogs = 16;
  static const _maxParkedSessions = 12;

  StreamSubscription<AcpSessionNotification>? _updateSub;
  StreamSubscription<PendingPermission>? _permSub;
  StreamSubscription<AcpRawNotification>? _otherNotifSub;
  StreamSubscription<String>? _stderrSub;
  Timer? _speedDecayTimer;
  HostConnection? _activeConn;

  /// Tracks the session ID currently owned by this controller so self-originated
  /// `sessionsProvider.registerCreatedSession` updates NEVER trigger a reload or
  /// tear down an in-flight first turn.
  String? _ownedSessionId;
  int _loadGeneration = 0;

  /// Per-session state so switching conversations or workspaces NEVER interrupts
  /// an in-flight turn on another session.
  final Map<String, _ParkedSession> _parkedSessions = {};
  final Map<String, int> _turnGenBySession = {};
  final Map<String, TurnSpeedTracker> _speedTrackers = {};
  final Map<String, Completer<void>> _inFlightPromptBySession = {};
  int _pendingSendSeq = 0;
  String? _pendingNewSessionKey;

  Future<String?>? _draftFuture;
  String? _draftFutureCwd;
  int _draftGen = 0;

  /// Holds at most one unused pre-warmed draft session across session/workspace switches
  /// so tapping「新对话」and switching away without sending NEVER leaks empty sessions.
  ({
    String sessionId,
    String cwd,
    List<String> additionalDirs,
    String mcpSignature,
  })? _reusableDraft;

  AcpSessionModeState? _cachedModes;
  List<AcpConfigOption> _cachedConfigOptions = const [];
  final Map<String, AcpConfigOption> _cachedThoughtByModel = {};

  final Set<String> _allowAllSessions = {};
  final Map<String, AgyAgentMode> _sessionModes = {};
  final Map<String, AgyToolPermission> _sessionPermissions = {};

  bool get _isAppBackgrounded {
    final life = WidgetsBinding.instance.lifecycleState;
    return life == AppLifecycleState.paused ||
        life == AppLifecycleState.hidden ||
        life == AppLifecycleState.inactive;
  }

  String _draftMcpSignature = '';

  int _turnGenOf(String key) => _turnGenBySession[key] ?? 0;

  int _bumpTurnGen(String key) {
    final next = _turnGenOf(key) + 1;
    _turnGenBySession[key] = next;
    return next;
  }

  TurnSpeedTracker _speedTrackerOf(String sid) =>
      _speedTrackers.putIfAbsent(sid, TurnSpeedTracker.new);

  void _stopSpeedDecayTimer() {
    _speedDecayTimer?.cancel();
    _speedDecayTimer = null;
  }

  void _ensureSpeedDecayTimer() {
    if (_speedDecayTimer != null) return;
    _speedDecayTimer = Timer.periodic(const Duration(seconds: 2), (_) {
      if (!ref.mounted) {
        _stopSpeedDecayTimer();
        return;
      }
      final sid = state.sessionId;
      if (!state.isSending || sid == null || state.liveTokensPerSecond == null) {
        _stopSpeedDecayTimer();
        return;
      }
      final fresh = _speedTrackers[sid]?.liveTokensPerSecond(DateTime.now());
      if (fresh == null) {
        _stopSpeedDecayTimer();
        state = state.copyWith(liveTokensPerSecond: () => null);
      }
    });
  }

  static bool _sameStringSet(Set<String> a, Set<String> b) =>
      a.length == b.length && a.containsAll(b);

  static bool _sameSummaryMap(
    Map<String, BackgroundSessionSummary> a,
    Map<String, BackgroundSessionSummary> b,
  ) {
    if (a.length != b.length) return false;
    for (final entry in a.entries) {
      if (b[entry.key] != entry.value) return false;
    }
    return true;
  }

  BackgroundSessionSummary _summarizeParked(String sid, ChatState snap) {
    final lastItem = snap.transcript.items.isNotEmpty
        ? snap.transcript.items.last
        : null;
    final assistant = lastItem is AssistantTranscriptItem ? lastItem : null;
    final activeTools = assistant != null
        ? assistant.toolCalls.where((t) => t.status.isActive).toList()
        : const <AcpToolCall>[];
    final activeToolLabel = activeTools.isNotEmpty
        ? formatNativeToolLiveStatus(
            activeTools.last,
            workspaceCwd: snap.sessionCwd,
          )
        : null;
    final pendingPerm = snap.pendingPermissions.firstOrNull;
    final pendingPermLabel = pendingPerm != null
        ? formatNativeToolLiveStatus(
            pendingPerm.request.toolCall,
            workspaceCwd: snap.sessionCwd,
          )
        : null;
    return BackgroundSessionSummary(
      sessionId: sid,
      title: snap.transcript.title?.trim().isNotEmpty == true
          ? snap.transcript.title!.trim()
          : null,
      isBusy: snap.isBusy,
      livePhase: snap.livePhase,
      liveStatusLabel: snap.liveStatusLabel,
      activeToolLabel: activeToolLabel,
      activeToolCount: activeTools.length,
      hasPendingPermission: pendingPerm != null,
      pendingPermissionLabel: pendingPermLabel,
      activeRetrySummary: snap.activeRetry?.summary,
      turnStartedAt: snap.turnStartedAt,
      error: snap.error,
      lastStopReason: assistant?.stopReason,
    );
  }

  Set<String> _computeBackgroundRunningIds() => {
    for (final entry in _parkedSessions.entries)
      if (entry.value.snapshot.isBusy) entry.key,
  };

  Map<String, BackgroundSessionSummary> _computeBackgroundSummaries() => {
    for (final entry in _parkedSessions.entries)
      if (entry.value.snapshot.isBusy ||
          entry.value.snapshot.pendingPermissions.isNotEmpty ||
          entry.value.snapshot.error != null)
        entry.key: _summarizeParked(entry.key, entry.value.snapshot),
  };

  void _syncBackgroundRunningIds() {
    if (!ref.mounted) return;
    final nextIds = _computeBackgroundRunningIds();
    final nextSummaries = _computeBackgroundSummaries();
    if (!_sameStringSet(state.backgroundRunningIds, nextIds) ||
        !_sameSummaryMap(state.backgroundSummaries, nextSummaries)) {
      state = state.copyWith(
        backgroundRunningIds: nextIds,
        backgroundSummaries: nextSummaries,
      );
    }
  }

  ChatState? _sessionStateOf(String sid) {
    if (state.sessionId == sid) return state;
    return _parkedSessions[sid]?.snapshot;
  }

  void _updateSessionState(
    String sid,
    ChatState Function(ChatState current) transform, {
    bool syncBackground = true,
  }) {
    if (!ref.mounted) return;
    if (state.sessionId == sid) {
      state = transform(state);
      return;
    }
    final parked = _parkedSessions[sid];
    if (parked == null) return;
    final prev = parked.snapshot;
    final next = transform(prev);
    parked.snapshot = next;
    parked.lastTouched = DateTime.now();
    if (syncBackground ||
        prev.isBusy != next.isBusy ||
        prev.livePhase != next.livePhase ||
        prev.liveStatusLabel != next.liveStatusLabel ||
        prev.error != next.error ||
        prev.activeRetry != next.activeRetry ||
        prev.pendingPermissions.length != next.pendingPermissions.length) {
      _syncBackgroundRunningIds();
    }
  }

  void _updateSessionOrDraftState(
    String sid,
    ChatState Function(ChatState current) transform,
  ) {
    if (!ref.mounted) return;
    if (state.activeRpcSessionId == sid) {
      state = transform(state);
      return;
    }
    _updateSessionState(sid, transform);
  }

  void _parkActiveSession() {
    final sid = state.sessionId;
    if (sid == null || sid.isEmpty) return;
    // Never park a session that is still mid-replay (`isLoadingSession`), even if
    // partial chunks already arrived, or reopening it would stick on loading forever.
    if (state.isLoadingSession && !state.isBusy) {
      return;
    }
    _parkedSessions[sid] = _ParkedSession(
      state.copyWith(
        clearDraftSession: true,
        backgroundRunningIds: const {},
        backgroundSummaries: const {},
      ),
    );
    _evictIdleParkedSessions();
  }

  void _evictIdleParkedSessions() {
    if (_parkedSessions.length <= _maxParkedSessions) return;
    final idleKeys = _parkedSessions.entries
        .where((e) => !e.value.snapshot.isBusy)
        .toList()
      ..sort((a, b) => a.value.lastTouched.compareTo(b.value.lastTouched));
    for (final entry in idleKeys) {
      if (_parkedSessions.length <= _maxParkedSessions) break;
      for (final p in entry.value.snapshot.pendingPermissions) {
        p.cancel();
      }
      _parkedSessions.remove(entry.key);
      _speedTrackers.remove(entry.key);
    }
  }

  void _clearAllParkedSessions() {
    for (final entry in _parkedSessions.values) {
      for (final p in entry.snapshot.pendingPermissions) {
        p.cancel();
      }
    }
    _parkedSessions.clear();
    _turnGenBySession.clear();
    _speedTrackers.clear();
    _inFlightPromptBySession.clear();
    _pendingNewSessionKey = null;
  }

  void _onDeletedSessionsChanged(List<String>? previous, List<String> next) {
    if (_parkedSessions.isEmpty) return;
    final conn = _activeConn;
    var changed = false;
    for (final sid in next) {
      final parked = _parkedSessions.remove(sid);
      if (parked == null) continue;
      changed = true;
      _bumpTurnGen(sid);
      _speedTrackers.remove(sid);
      _inFlightPromptBySession.remove(sid);
      for (final p in parked.snapshot.pendingPermissions) {
        p.cancel();
      }
      if (parked.snapshot.isBusy && conn != null) {
        unawaited(conn.client.cancel(sid).catchError((_) {}));
      }
    }
    if (changed) {
      _syncBackgroundRunningIds();
    }
  }

  List<AcpMcpServerConfig> _sessionMcpServers(HostConnection conn) {
    final servers = <AcpMcpServerConfig>[];
    if (conn.isLocal) {
      final caps = conn.initResult.capabilities;
      if (caps.supportsHttpMcp) {
        final phone = ref.read(phoneControlProvider);
        if (phone.isMcpReady) {
          servers.add(
            HttpMcpServerConfig(
              name: 'phone',
              url: phone.mcpUrl!,
              headers: {'Authorization': 'Bearer ${phone.mcpToken!}'},
            ),
          );
        }
      }
      final configured = ref.read(agyConfigProvider).mcpServers;
      for (final entry in configured) {
        if (entry.name == 'phone') continue;
        final cfg = entry.toAcpConfig();
        if (cfg == null) continue;
        if (cfg is HttpMcpServerConfig) {
          if (cfg.transportType == 'sse' && !caps.supportsSseMcp) continue;
          if (cfg.transportType != 'sse' && !caps.supportsHttpMcp) continue;
        }
        servers.add(cfg);
      }
    }
    return servers;
  }

  Future<void> _ensureFreshMcpOAuthTokens(HostConnection conn) async {
    if (!conn.isLocal) return;
    final home = ref.read(localRuntimeProvider).status.homePath ?? '';
    if (home.trim().isEmpty) return;
    final cfg = ref.read(agyConfigProvider);
    final mcpPath = cfg.globalConfigJsonPath.isNotEmpty
        ? cfg.globalConfigJsonPath.replaceFirst(
            RegExp(r'config\.json$'),
            'mcp_config.json',
          )
        : '${home.trim()}/.gemini/config/mcp_config.json';
    try {
      final refreshed = await refreshExpiredMcpOAuthTokens(
        homePath: home,
        globalMcpConfigPath: mcpPath,
      ).timeout(const Duration(seconds: 6), onTimeout: () => 0);
      if (refreshed > 0 && ref.mounted) {
        await ref.read(agyConfigProvider.notifier).refresh();
      }
    } catch (_) {}
  }

  static String _mcpSignature(List<AcpMcpServerConfig> servers) {
    if (servers.isEmpty) return '';
    return servers
        .map((s) => switch (s) {
              HttpMcpServerConfig(
                :final name,
                :final transportType,
                :final url,
                :final headers,
              ) =>
                '$transportType:$name:$url:${_headerFingerprint(headers)}',
              StdioMcpServerConfig(:final name, :final command, :final args) =>
                'stdio:$name:$command:${args.join(",")}',
            })
        .join('|');
  }

  static String _headerFingerprint(Map<String, String> headers) {
    if (headers.isEmpty) return '';
    final keys = headers.keys.toList()..sort();
    final canonical = keys.map((k) => '$k=${headers[k] ?? ''}').join('&');
    return base64UrlNoPad(sha256Bytes(utf8.encode(canonical))).substring(0, 12);
  }

  static bool _sameStringList(List<String> a, List<String> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  static const _kSessionModelPrefs = 'agy.sessionModelPrefs.v1';

  final Map<String, ({String? modelId, String? thoughtLevel})>
  _sessionModelPrefs = {};
  bool _sessionModelPrefsLoaded = false;
  String? _draftManualModelId;
  String? _draftManualThoughtLevel;

  Future<void> _ensureSessionModelPrefsLoaded() async {
    if (_sessionModelPrefsLoaded) return;
    _sessionModelPrefsLoaded = true;
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_kSessionModelPrefs);
      if (raw == null || raw.isEmpty) return;
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return;
      for (final entry in decoded.entries) {
        final sid = entry.key;
        final val = entry.value;
        if (sid is String && val is Map) {
          final modelId = val['model'] as String?;
          final thought = val['thought'] as String?;
          if ((modelId != null && modelId.isNotEmpty) ||
              (thought != null && thought.isNotEmpty)) {
            _sessionModelPrefs[sid] = (
              modelId: modelId,
              thoughtLevel: thought,
            );
          }
        }
      }
    } catch (_) {}
  }

  Future<void> _saveSessionModelPref(
    String sid, {
    String? modelId,
    String? thoughtLevel,
  }) async {
    if (sid.isEmpty) return;
    await _ensureSessionModelPrefsLoaded();
    final prev = _sessionModelPrefs[sid];
    final nextModel = (modelId != null && modelId.isNotEmpty)
        ? modelId
        : prev?.modelId;
    final nextThought = (thoughtLevel != null && thoughtLevel.isNotEmpty)
        ? thoughtLevel
        : prev?.thoughtLevel;
    if (nextModel == null && nextThought == null) return;
    _sessionModelPrefs[sid] = (
      modelId: nextModel,
      thoughtLevel: nextThought,
    );
    try {
      final prefs = await SharedPreferences.getInstance();
      final payload = jsonEncode({
        for (final e in _sessionModelPrefs.entries)
          e.key: {
            if (e.value.modelId != null) 'model': e.value.modelId,
            if (e.value.thoughtLevel != null) 'thought': e.value.thoughtLevel,
          },
      });
      await prefs.setString(_kSessionModelPrefs, payload);
    } catch (_) {}
  }

  @override
  ChatState build() {
    // Watch ONLY the active connection value (not sessionsProvider.currentSessionId!)
    // so registering a brand-new session mid-send never disposes this controller.
    final conn = ref.watch(activeConnectionProvider.select((a) => a.value));

    _updateSub?.cancel();
    _permSub?.cancel();
    _otherNotifSub?.cancel();
    _stderrSub?.cancel();
    _stopSpeedDecayTimer();
    _updateSub = null;
    _permSub = null;
    _otherNotifSub = null;
    _stderrSub = null;
    _activeConn = conn;
    _ownedSessionId = null;
    _clearAllParkedSessions();
    _draftFuture = null;
    _draftFutureCwd = null;
    _reusableDraft = null;
    _draftGen++;
    _cachedModes = null;
    _cachedConfigOptions = const [];
    _cachedThoughtByModel.clear();
    _draftManualModelId = null;
    _draftManualThoughtLevel = null;
    _loadGeneration++;

    ref.onDispose(() {
      _stopSpeedDecayTimer();
      // Do NOT read `state` inside Riverpod onDispose (forbidden by Riverpod 3).
      // Active connection teardown cancels live AcpClient pending permissions;
      // cancel any parked background sessions' pending permissions directly.
      for (final parked in _parkedSessions.values) {
        for (final p in parked.snapshot.pendingPermissions) {
          p.cancel();
        }
      }
      unawaited(_updateSub?.cancel());
      unawaited(_permSub?.cancel());
      unawaited(_otherNotifSub?.cancel());
      unawaited(_stderrSub?.cancel());
    });

    ref.listen<String?>(
      sessionsProvider.select((s) => s.currentSessionId),
      _onSelectedSessionChanged,
    );

    ref.listen<List<String>>(
      sessionsProvider.select((s) => s.deletedIds),
      _onDeletedSessionsChanged,
    );

    ref.listen<String>(
      effectiveWorkingDirProvider,
      _onWorkingDirChanged,
    );

    ref.listen<WorkspaceItem?>(
      selectedWorkspaceProvider,
      _onWorkspaceSelectionChanged,
    );

    ref.listen<(bool, String?, String?)>(
      phoneControlProvider.select((p) => (p.enabled, p.mcpUrl, p.mcpToken)),
      (prev, next) {
        if (prev == next) return;
        final c = _activeConn;
        if (c == null || !c.isLocal) return;
        if (state.sessionId == null && !state.isSending) {
          // Do NOT eagerly spawn another empty `session/new` on MCP toggle;
          // park/clear draft so the next real send creates one with updated MCPs.
          _parkDraftForReuse();
        }
      },
    );

    ref.listen<int>(
      phoneControlProvider.select((p) => p.pendingApprovals.length),
      (prev, next) {
        if (prev == null || prev == next) return;
        if (state.isSending) {
          state = state.copyWith(lastActivityAt: () => DateTime.now());
        }
      },
    );

    ref.listen<(int, String?)>(
      localRuntimeProvider.select((s) => (s.logSeq, s.lastLogLine)),
      (prev, next) {
        if (!state.hasAnyRunningSession) return;
        if (_activeConn?.isLocal != true) return;
        final line = next.$2;
        if (line == null || line.isEmpty) return;
        if (prev != null && prev.$1 == next.$1) return;
        _onProcessLogLine(line);
      },
    );

    if (conn == null) return const ChatState();

    _updateSub = conn.client.updates.listen(_onUpdate);
    _permSub = conn.client.permissionRequests.listen(_onPermissionRequest);
    _otherNotifSub = conn.client.otherNotifications.listen(_onOtherNotification);
    _stderrSub = conn.client.stderrLines.listen((line) {
      if (!state.hasAnyRunningSession) return;
      _onProcessLogLine(line);
    });

    final sessionsState = ref.read(sessionsProvider);
    final selectedId = sessionsState.currentSessionId;
    if (selectedId != null && selectedId.isNotEmpty) {
      final sessionInfo = sessionsState.currentSession;
      final resolvedCwd = sessionInfo != null
          ? sessionsState.effectiveCwdOf(sessionInfo)
          : (sessionsState.sessionWorkspaces[selectedId]?.trim() ?? '');
      final String cwd = resolvedCwd.isNotEmpty
          ? resolvedCwd
          : ref.read(effectiveWorkingDirProvider);
      _ownedSessionId = selectedId;
      final gen = ++_loadGeneration;
      unawaited(_loadExistingSession(conn, selectedId, cwd, gen));
      return ChatState(
        sessionId: selectedId,
        sessionCwd: cwd,
        sessionAgentMode: _sessionModes[selectedId],
        sessionToolPermission: _sessionPermissions[selectedId],
        allowAllForSession: _allowAllSessions.contains(selectedId),
        isLoadingSession: true,
      );
    }

    // Fresh home screen: prefer persisted model catalog (zero `session/new` RPCs, zero empty
    // `Untitled Conversation` rows on disk); fall back to a single pre-warm draft only on a
    // brand-new host that has never cached models before.
    Future.microtask(() {
      if (ref.mounted &&
          _activeConn == conn &&
          state.sessionId == null &&
          !state.isSending) {
        unawaited(_hydrateOrPrewarmModels(conn));
      }
    });
    return const ChatState(isPreparingModels: true);
  }

  String _modelCatalogPrefsKey(HostRef host) =>
      'agy.modelCatalog.${host.kind.name}.${host.id}';

  Map<String, Object?> _encodeConfigOption(AcpConfigOption opt) => {
    'id': opt.id,
    'name': opt.name,
    'type': opt.type,
    'currentValue': opt.currentValue,
    'description': ?opt.description,
    'category': ?opt.category,
    'options': [
      for (final v in opt.options)
        {
          'value': v.value,
          'name': v.name,
          'description': ?v.description,
          'group': ?v.group,
        },
    ],
  };

  void _recordAndPersistCatalog(
    HostConnection conn,
    List<AcpConfigOption> configs,
  ) {
    if (configs.isEmpty) return;
    _cachedConfigOptions = configs;
    final modelVal = configs
        .where((c) => c.isModelOption)
        .firstOrNull
        ?.currentValue;
    final thoughtOpt = configs
        .where((c) => c.isThoughtLevelOption)
        .firstOrNull;
    if (modelVal is String && modelVal.isNotEmpty && thoughtOpt != null) {
      _cachedThoughtByModel[modelVal] = thoughtOpt;
    }
    final key = _modelCatalogPrefsKey(conn.host);
    final payload = jsonEncode({
      'configOptions': [for (final opt in configs) _encodeConfigOption(opt)],
      'thoughtByModel': {
        for (final e in _cachedThoughtByModel.entries)
          e.key: _encodeConfigOption(e.value),
      },
    });
    unawaited(
      SharedPreferences.getInstance()
          .then((prefs) => prefs.setString(key, payload))
          .catchError((_) => false),
    );
  }

  List<AcpConfigOption> _applyLocalPreferencesToCatalog(
    List<AcpConfigOption> base,
  ) {
    if (base.isEmpty) return base;
    final prefModel = _draftManualModelId;
    final prefThought = _draftManualThoughtLevel;
    final selectedModel = prefModel != null &&
            base.any(
              (c) =>
                  c.isModelOption &&
                  c.options.any((o) => o.value == prefModel),
            )
        ? prefModel
        : (base.where((c) => c.isModelOption).firstOrNull?.currentValue
              as String?);
    final modelThoughtTemplate = selectedModel != null
        ? _cachedThoughtByModel[selectedModel]
        : null;

    return [
      for (final opt in base)
        if (opt.isModelOption && selectedModel != null)
          opt.copyWith(currentValue: selectedModel)
        else if (opt.isThoughtLevelOption)
          () {
            final source = modelThoughtTemplate ?? opt;
            final nextVal =
                prefThought != null &&
                    source.options.any((o) => o.value == prefThought)
                ? prefThought
                : source.currentValue;
            return source.copyWith(currentValue: nextVal);
          }()
        else
          opt,
    ];
  }

  Future<void> _hydrateOrPrewarmModels(HostConnection conn) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      if (!ref.mounted || _activeConn != conn) return;
      final raw = prefs.getString(_modelCatalogPrefsKey(conn.host));
      if (raw != null && raw.isNotEmpty) {
        final map = jsonDecode(raw);
        if (map is Map) {
          final rawOpts = map['configOptions'];
          final parsed = <AcpConfigOption>[
            if (rawOpts is List)
              for (final item in rawOpts)
                if (item is Map)
                  AcpConfigOption.fromJson(Map<String, Object?>.from(item)),
          ];
          final rawByModel = map['thoughtByModel'];
          if (rawByModel is Map) {
            for (final entry in rawByModel.entries) {
              if (entry.key is String && entry.value is Map) {
                _cachedThoughtByModel[entry.key as String] =
                    AcpConfigOption.fromJson(
                      Map<String, Object?>.from(entry.value as Map),
                    );
              }
            }
          }
          if (parsed.isNotEmpty) {
            final adjusted = _applyLocalPreferencesToCatalog(parsed);
            _cachedConfigOptions = adjusted;
            if (state.sessionId == null && !state.isSending) {
              state = state.copyWith(
                transcript: state.transcript.copyWith(configOptions: adjusted),
                isPreparingModels: false,
                clearModelError: true,
              );
            }
            return;
          }
        }
      }
    } catch (_) {}

    if (!ref.mounted ||
        _activeConn != conn ||
        state.sessionId != null ||
        state.isSending) {
      return;
    }
    await prepareDraftSession();
  }

  void _parkDraftForReuse() {
    final draftId = state.draftSessionId;
    final draftCwd = state.draftSessionCwd;
    if (draftId != null && draftId.isNotEmpty && draftCwd != null) {
      _reusableDraft = (
        sessionId: draftId,
        cwd: draftCwd,
        additionalDirs: List<String>.from(state.draftAdditionalDirs),
        mcpSignature: _draftMcpSignature,
      );
      state = state.copyWith(clearDraftSession: true);
    }
  }

  void _restoreMatchingReusableDraft(HostConnection conn) {
    final parked = _reusableDraft;
    if (parked == null) return;
    final cwd = ref.read(effectiveWorkingDirProvider);
    final extraDirs = state.additionalDirectories;
    final mcpSig = _mcpSignature(_sessionMcpServers(conn));
    if (parked.cwd == cwd &&
        parked.mcpSignature == mcpSig &&
        _sameStringList(parked.additionalDirs, extraDirs)) {
      _reusableDraft = null;
      _draftMcpSignature = parked.mcpSignature;
      state = state.copyWith(
        draftSessionId: parked.sessionId,
        draftSessionCwd: parked.cwd,
        draftAdditionalDirs: parked.additionalDirs,
      );
    }
  }

  void _onSelectedSessionChanged(String? previous, String? next) {
    final conn = _activeConn;
    if (conn == null) return;

    // Self-originated promotion from new/draft -> active conversation: do NOT reload!
    if (next == _ownedSessionId) return;

    // Park the currently visible conversation so any running turn continues
    // uninterrupted in the background instead of being torn down.
    _stopSpeedDecayTimer();
    _parkActiveSession();
    _pendingNewSessionKey = null;

    if (next == null || next.isEmpty) {
      _ownedSessionId = null;
      _draftManualModelId = null;
      _draftManualThoughtLevel = null;
      _loadGeneration++;
      final cached = _applyLocalPreferencesToCatalog(_cachedConfigOptions);
      state = ChatState(
        transcript: ChatTranscript(
          modes: _cachedModes,
          configOptions: cached,
        ),
        isPreparingModels: cached.isEmpty,
        backgroundRunningIds: _computeBackgroundRunningIds(),
        backgroundSummaries: _computeBackgroundSummaries(),
      );
      _restoreMatchingReusableDraft(conn);
      if (cached.isEmpty && state.draftSessionId == null) {
        unawaited(prepareDraftSession());
      }
      return;
    }

    // If this session is already parked in memory (e.g. still streaming in the
    // background or recently viewed), restore it instantaneously without calling
    // `session/load`, preserving live streaming chunks, speed metrics, and state.
    final parked = _parkedSessions.remove(next);
    if (parked != null) {
      _parkDraftForReuse();
      _ownedSessionId = next;
      _loadGeneration++;
      final liveTps = parked.snapshot.isSending
          ? _speedTrackers[next]?.liveTokensPerSecond(DateTime.now())
          : null;
      state = parked.snapshot.copyWith(
        liveTokensPerSecond: () => liveTps,
        backgroundRunningIds: _computeBackgroundRunningIds(),
        backgroundSummaries: _computeBackgroundSummaries(),
      );
      if (liveTps != null) _ensureSpeedDecayTimer();
      return;
    }

    // User selected a different history session from drawer or search.
    // Park any unused draft instead of leaking it and recreating another later.
    _parkDraftForReuse();
    _ownedSessionId = next;
    final gen = ++_loadGeneration;
    final sessionsState = ref.read(sessionsProvider);
    final sessionInfo = sessionsState.currentSession;
    final resolvedCwd = sessionInfo != null
        ? sessionsState.effectiveCwdOf(sessionInfo)
        : (sessionsState.sessionWorkspaces[next]?.trim() ?? '');
    final String cwd = resolvedCwd.isNotEmpty
        ? resolvedCwd
        : ref.read(effectiveWorkingDirProvider);
    state = ChatState(
      sessionId: next,
      sessionCwd: cwd,
      transcript: ChatTranscript(
        modes: _cachedModes,
        configOptions: _cachedConfigOptions,
      ),
      sessionAgentMode: _sessionModes[next],
      sessionToolPermission: _sessionPermissions[next],
      allowAllForSession: _allowAllSessions.contains(next),
      backgroundRunningIds: _computeBackgroundRunningIds(),
      backgroundSummaries: _computeBackgroundSummaries(),
      isLoadingSession: true,
    );
    unawaited(_loadExistingSession(conn, next, cwd, gen));
  }

  void _onWorkingDirChanged(String? previous, String next) {
    final conn = _activeConn;
    if (conn == null) return;
    if (previous == next) return;

    // Never eagerly spawn a new empty `session/new` just because the user browsed
    // workspaces on the home screen; park any existing draft and create lazily on send.
    if (state.sessionId == null &&
        !state.isSending &&
        state.draftSessionCwd != next) {
      _parkDraftForReuse();
      _restoreMatchingReusableDraft(conn);
    }
  }

  void _onWorkspaceSelectionChanged(WorkspaceItem? previous, WorkspaceItem? next) {
    if (next == null || previous?.path == next.path) return;
    // Switching workspace while a turn is running parks that turn in the
    // background and opens a fresh conversation in the newly selected workspace.
    if (state.sessionId == null && state.isSending) {
      startNewChat();
      return;
    }
    final activeCwd = state.sessionCwd;
    if (state.sessionId != null && activeCwd != null) {
      final normActive = normalizeWorkspacePath(activeCwd);
      final normNext = normalizeWorkspacePath(next.path);
      final inside =
          normActive == normNext ||
          (normNext == '/'
              ? normActive.startsWith('/')
              : normActive.startsWith('$normNext/'));
      if (!inside) {
        startNewChat();
      }
    }
  }

  void _discardDraftSession(HostConnection conn) {
    final oldDraft = state.draftSessionId ?? _reusableDraft?.sessionId;
    _draftGen++;
    _draftFuture = null;
    _draftFutureCwd = null;
    _reusableDraft = null;
    if (state.draftSessionId != null) {
      state = state.copyWith(clearDraftSession: true);
    }
    if (oldDraft != null && oldDraft.isNotEmpty) {
      if (conn.initResult.capabilities.canDeleteSession) {
        unawaited(conn.client.deleteSession(oldDraft).catchError((_) {}));
      } else if (conn.initResult.capabilities.canCloseSession) {
        unawaited(conn.client.closeSession(oldDraft).catchError((_) {}));
      }
    }
  }

  AgyAgentMode effectiveAgentMode() =>
      state.sessionAgentMode ?? ref.read(settingsProvider).agentMode;

  AgyToolPermission effectiveToolPermission() =>
      state.sessionToolPermission ?? ref.read(settingsProvider).toolPermission;

  /// Pre-creates (or refreshes) a silent ACP draft session so the user can inspect
  /// and switch real Antigravity models & thinking effort levels before sending message #1.
  Future<String?> prepareDraftSession({bool forceRefresh = false}) async {
    final conn = _activeConn ?? ref.read(activeConnectionProvider).value;
    if (conn == null) return null;
    if (state.sessionId != null || state.isSending) return state.sessionId;

    final String cwd = ref.read(effectiveWorkingDirProvider);
    final extraDirs = List<String>.from(state.additionalDirectories);
    final mcpSig = _mcpSignature(_sessionMcpServers(conn));

    if (!forceRefresh &&
        state.draftSessionId != null &&
        state.draftSessionCwd == cwd &&
        _draftMcpSignature == mcpSig &&
        _sameStringList(state.draftAdditionalDirs, extraDirs)) {
      return state.draftSessionId;
    }

    if (!forceRefresh) {
      _restoreMatchingReusableDraft(conn);
      if (state.draftSessionId != null &&
          state.draftSessionCwd == cwd &&
          _draftMcpSignature == mcpSig &&
          _sameStringList(state.draftAdditionalDirs, extraDirs)) {
        return state.draftSessionId;
      }
    }

    if (!forceRefresh && _draftFuture != null && _draftFutureCwd == cwd) {
      return _draftFuture;
    }

    if (forceRefresh && (state.draftSessionId != null || _reusableDraft != null)) {
      _discardDraftSession(conn);
    }

    final future = _createDraftSession(conn, cwd, extraDirs);
    _draftFuture = future;
    _draftFutureCwd = cwd;
    try {
      return await future;
    } finally {
      if (identical(_draftFuture, future)) {
        _draftFuture = null;
        _draftFutureCwd = null;
      }
    }
  }

  Future<String?> _createDraftSession(
    HostConnection conn,
    String cwd,
    List<String> extraDirs,
  ) async {
    if (!ref.mounted || _activeConn != conn || state.sessionId != null) {
      return state.sessionId;
    }
    final myDraftGen = ++_draftGen;
    state = state.copyWith(isPreparingModels: true, clearModelError: true);
    try {
      final settings = ref.read(settingsProvider);
      final runtimeSt = ref.read(localRuntimeProvider).status;
      final safeCwd = sanitizeLocalWorkspaceCwd(
        cwd,
        isLocal: conn.host.isLocal,
        isDroidspaces:
            conn.host.isLocal &&
            (settings.localRuntimeMode == LocalRuntimeMode.droidspaces ||
                runtimeSt.executionMode == 'droidspaces'),
        droidspacesWorkdir: settings.droidspacesWorkdir,
      );
      final mcpServers = _sessionMcpServers(conn);
      final mcpSig = _mcpSignature(mcpServers);
      final handle = await conn.client.newSession(
        cwd: safeCwd,
        mcpServers: mcpServers,
        additionalDirectories: extraDirs,
      );
      if (!ref.mounted ||
          _activeConn != conn ||
          _draftGen != myDraftGen ||
          state.sessionId != null) {
        if (ref.mounted && _activeConn == conn) {
          _reusableDraft = (
            sessionId: handle.sessionId,
            cwd: cwd,
            additionalDirs: extraDirs,
            mcpSignature: mcpSig,
          );
        } else if (conn.initResult.capabilities.canDeleteSession) {
          unawaited(
            conn.client.deleteSession(handle.sessionId).catchError((_) {}),
          );
        } else if (conn.initResult.capabilities.canCloseSession) {
          unawaited(
            conn.client.closeSession(handle.sessionId).catchError((_) {}),
          );
        }
        return ref.mounted ? state.sessionId : null;
      }

      var configs = handle.configOptions;
      if (handle.modes != null) _cachedModes = handle.modes;

      // Apply user's saved preferred model & thinking effort BEFORE publishing the
      // draft session so the UI never flickers or races a manual model pick.
      final applied = await _applyPreferredModelAndThought(
        conn,
        handle.sessionId,
        configs,
      );
      if (!ref.mounted ||
          _activeConn != conn ||
          _draftGen != myDraftGen ||
          state.sessionId != null) {
        if (ref.mounted && _activeConn == conn) {
          _reusableDraft = (
            sessionId: handle.sessionId,
            cwd: cwd,
            additionalDirs: extraDirs,
            mcpSignature: mcpSig,
          );
        } else if (conn.initResult.capabilities.canDeleteSession) {
          unawaited(
            conn.client.deleteSession(handle.sessionId).catchError((_) {}),
          );
        } else if (conn.initResult.capabilities.canCloseSession) {
          unawaited(
            conn.client.closeSession(handle.sessionId).catchError((_) {}),
          );
        }
        return ref.mounted ? state.sessionId : null;
      }
      if (applied.isNotEmpty) {
        configs = applied;
      }
      _recordAndPersistCatalog(conn, configs);
      _draftMcpSignature = mcpSig;

      state = state.copyWith(
        draftSessionId: handle.sessionId,
        draftSessionCwd: cwd,
        draftAdditionalDirs: extraDirs,
        transcript: state.transcript.copyWith(
          modes: handle.modes ?? state.transcript.modes,
          configOptions: configs.isNotEmpty
              ? configs
              : state.transcript.configOptions,
        ),
        isPreparingModels: false,
        authRequired: false,
        clearModelError: true,
      );
      return handle.sessionId;
    } on AcpRpcException catch (e) {
      if (!ref.mounted || _activeConn != conn || _draftGen != myDraftGen) {
        return null;
      }
      state = state.copyWith(
        isPreparingModels: false,
        authRequired: e.isAuthRequired,
        modelError: e.isAuthRequired
            ? 'Antigravity CLI 尚未完成认证，请先前往「本机引擎」登录 Google 账号或填写 Gemini API Key。'
            : e.message,
      );
      return null;
    } catch (e) {
      if (!ref.mounted || _activeConn != conn || _draftGen != myDraftGen) {
        return null;
      }
      state = state.copyWith(
        isPreparingModels: false,
        modelError: e.toString(),
      );
      return null;
    }
  }

  Future<List<AcpConfigOption>> _applyPreferredModelAndThought(
    HostConnection conn,
    String sid,
    List<AcpConfigOption> initialConfigs, {
    String? overrideModel,
    String? overrideThought,
  }) async {
    var configs = initialConfigs;
    if (configs.isEmpty) return configs;

    final prefModel = overrideModel ?? _draftManualModelId;
    final modelOpt = configs.where((c) => c.isModelOption).firstOrNull;
    if (prefModel != null &&
        modelOpt != null &&
        '${modelOpt.currentValue}' != prefModel &&
        modelOpt.options.any((o) => o.value == prefModel)) {
      try {
        final updated = await conn.client.setConfigOption(
          sid,
          configId: modelOpt.id,
          value: prefModel,
        );
        if (updated.isNotEmpty) {
          configs = updated;
        }
      } catch (_) {
        // Keep server default if preferred model is unavailable on this host.
      }
    }

    final prefThought = overrideThought ?? _draftManualThoughtLevel;
    final thoughtOpt = configs.where((c) => c.isThoughtLevelOption).firstOrNull;
    if (prefThought != null &&
        thoughtOpt != null &&
        '${thoughtOpt.currentValue}' != prefThought &&
        thoughtOpt.options.any((o) => o.value == prefThought)) {
      try {
        final updated = await conn.client.setConfigOption(
          sid,
          configId: thoughtOpt.id,
          value: prefThought,
        );
        if (updated.isNotEmpty) {
          configs = updated;
        }
      } catch (_) {}
    }

    return configs;
  }

  Future<void> _loadExistingSession(
    HostConnection conn,
    String sid,
    String cwd,
    int gen,
  ) async {
    final settings = ref.read(settingsProvider);
    final runtimeSt = ref.read(localRuntimeProvider).status;
    final effectiveCwd = sanitizeLocalWorkspaceCwd(
      cwd,
      isLocal: conn.host.isLocal,
      isDroidspaces:
          conn.host.isLocal &&
          (settings.localRuntimeMode == LocalRuntimeMode.droidspaces ||
              runtimeSt.executionMode == 'droidspaces'),
      droidspacesWorkdir: settings.droidspacesWorkdir,
    );
    final mcpServers = _sessionMcpServers(conn);
    try {
      final AcpSessionHandle handle;
      if (conn.initResult.capabilities.loadSession) {
        handle = await conn.client.loadSession(
          sessionId: sid,
          cwd: effectiveCwd,
          mcpServers: mcpServers,
        );
      } else if (conn.initResult.capabilities.canResumeSession) {
        handle = await conn.client.resumeSession(
          sessionId: sid,
          cwd: effectiveCwd,
          mcpServers: mcpServers,
        );
      } else {
        if (!ref.mounted || _loadGeneration != gen) return;
        state = state.copyWith(
          transcript: state.transcript.finishAllStreaming(),
          isLoadingSession: false,
        );
        return;
      }
      if (!ref.mounted || _loadGeneration != gen) return;
      if (handle.modes != null) _cachedModes = handle.modes;
      var resolvedConfigs = handle.configOptions.isNotEmpty
          ? handle.configOptions
          : state.transcript.configOptions;
      await _ensureSessionModelPrefsLoaded();
      if (!ref.mounted || _loadGeneration != gen) return;
      final savedPref = _sessionModelPrefs[handle.sessionId];
      if (savedPref != null &&
          (savedPref.modelId != null || savedPref.thoughtLevel != null) &&
          resolvedConfigs.isNotEmpty) {
        final restored = await _applyPreferredModelAndThought(
          conn,
          handle.sessionId,
          resolvedConfigs,
          overrideModel: savedPref.modelId,
          overrideThought: savedPref.thoughtLevel,
        );
        if (!ref.mounted || _loadGeneration != gen) return;
        if (restored.isNotEmpty) {
          resolvedConfigs = restored;
        }
      }
      if (resolvedConfigs.isNotEmpty) {
        _recordAndPersistCatalog(conn, resolvedConfigs);
      }
      state = state.copyWith(
        sessionId: handle.sessionId,
        sessionCwd: effectiveCwd,
        transcript: state.transcript.finishAllStreaming().copyWith(
          modes: handle.modes ?? state.transcript.modes,
          configOptions: resolvedConfigs,
        ),
        isLoadingSession: false,
        authRequired: false,
        clearError: true,
        clearModelError: true,
      );
      final sessionsState = ref.read(sessionsProvider);
      final loadedSession = sessionsState.sessions
          .where((s) => s.sessionId == handle.sessionId)
          .firstOrNull;
      final loadedTitle = loadedSession != null
          ? sessionsState.displayTitle(loadedSession)
          : null;
      if (loadedSession != null &&
          !sessionsState.customTitles.containsKey(handle.sessionId) &&
          isLikelyEnglishAutoTitle(loadedTitle)) {
        final firstZh = state.transcript.items
            .whereType<UserTranscriptItem>()
            .map((u) => u.text)
            .where(containsCjk)
            .firstOrNull;
        if (firstZh != null) {
          unawaited(
            ref
                .read(sessionsProvider.notifier)
                .ensureChineseAutoTitle(handle.sessionId, firstZh),
          );
        }
      }
    } on AcpRpcException catch (e) {
      if (!ref.mounted || _loadGeneration != gen) return;
      state = state.copyWith(
        transcript: state.transcript.finishAllStreaming(),
        isLoadingSession: false,
        authRequired: e.isAuthRequired,
        error: e.message,
      );
    } catch (e) {
      if (!ref.mounted || _loadGeneration != gen) return;
      state = state.copyWith(
        transcript: state.transcript.finishAllStreaming(),
        isLoadingSession: false,
        error: e.toString(),
      );
    }
  }

  void startNewChat() {
    final conn = _activeConn;
    // Already on an idle welcome/new-chat screen: keep existing state/draft
    // instead of discarding & spawning another empty `Untitled Conversation`!
    if (state.sessionId == null && !state.isSending) {
      ref.read(sessionsProvider.notifier).selectSession(null);
      return;
    }
    _stopSpeedDecayTimer();
    _parkActiveSession();
    _pendingNewSessionKey = null;
    _ownedSessionId = null;
    _loadGeneration++;
    ref.read(sessionsProvider.notifier).selectSession(null);
    final cached = _applyLocalPreferencesToCatalog(_cachedConfigOptions);
    state = ChatState(
      transcript: ChatTranscript(
        modes: _cachedModes,
        configOptions: cached,
      ),
      isPreparingModels: conn != null && cached.isEmpty,
      backgroundRunningIds: _computeBackgroundRunningIds(),
      backgroundSummaries: _computeBackgroundSummaries(),
    );
    if (conn != null) {
      _restoreMatchingReusableDraft(conn);
      // Only create a draft eagerly if we have NEVER discovered the model list yet.
      if (cached.isEmpty && state.draftSessionId == null) {
        unawaited(prepareDraftSession());
      }
    }
  }

  void setQuote(String? text) {
    final clean = text?.trim();
    if (clean == null || clean.isEmpty) {
      state = state.copyWith(clearQuotedText: true);
    } else {
      state = state.copyWith(quotedText: clean);
    }
  }

  void addAttachment(ChatAttachment item) {
    state = state.copyWith(attachments: [...state.attachments, item]);
  }

  void addAttachments(List<ChatAttachment> items) {
    if (items.isEmpty) return;
    state = state.copyWith(attachments: [...state.attachments, ...items]);
  }

  void removeAttachment(String id) {
    state = state.copyWith(
      attachments: state.attachments.where((a) => a.id != id).toList(),
    );
  }

  void addAdditionalDirectory(String path) {
    final clean = path.trim();
    if (clean.isEmpty || state.additionalDirectories.contains(clean)) return;
    state = state.copyWith(
      additionalDirectories: [...state.additionalDirectories, clean],
    );
  }

  void removeQueuedMessage(int index) {
    if (index < 0 || index >= state.queuedMessages.length) return;
    final next = List<String>.from(state.queuedMessages)..removeAt(index);
    state = state.copyWith(queuedMessages: next);
  }

  void allowAllForCurrentSession([bool enabled = true]) {
    final sid = state.sessionId;
    if (sid != null) {
      if (enabled) {
        _allowAllSessions.add(sid);
      } else {
        _allowAllSessions.remove(sid);
      }
    }
    state = state.copyWith(allowAllForSession: enabled);
  }

  /// Switches the execution mode for the current session (and syncs ACP `session/set_mode`
  /// when the server advertises a matching mode).
  Future<void> setExecutionMode(
    AgyAgentMode mode, {
    bool persistAsDefault = false,
  }) async {
    final sid = state.sessionId;
    if (sid != null) {
      _sessionModes[sid] = mode;
    }
    state = state.copyWith(sessionAgentMode: () => mode);
    if (persistAsDefault) {
      await ref.read(settingsProvider.notifier).setAgentMode(mode);
    }
    final available = state.transcript.modes?.availableModes ?? const [];
    final rpcSid = state.activeRpcSessionId;
    if (rpcSid != null && available.isNotEmpty) {
      final matched = available.where((m) {
        final lower = m.id.toLowerCase();
        return mode.acpModeAliases.contains(lower);
      }).firstOrNull;
      if (matched != null) {
        await setMode(matched.id);
      }
    }
  }

  /// Switches the tool permission preset for the current session (and optionally default).
  Future<void> setSessionToolPermission(
    AgyToolPermission permission, {
    bool persistAsDefault = false,
  }) async {
    final sid = state.sessionId;
    if (sid != null) {
      _sessionPermissions[sid] = permission;
      if (permission == AgyToolPermission.alwaysProceed) {
        _allowAllSessions.add(sid);
      } else {
        _allowAllSessions.remove(sid);
      }
    }
    state = state.copyWith(
      sessionToolPermission: () => permission,
      allowAllForSession: permission == AgyToolPermission.alwaysProceed,
    );
    if (persistAsDefault) {
      await ref.read(settingsProvider.notifier).setToolPermission(permission);
    }
    if (permission == AgyToolPermission.alwaysProceed &&
        state.pendingPermissions.isNotEmpty) {
      for (final p in state.pendingPermissions.toList()) {
        final allow = p.request.options.where((o) => o.kind.isAllow).firstOrNull;
        if (allow != null) respondPermission(p, allow.optionId);
      }
    }
  }

  /// Selects a model (works both BEFORE message #1 and mid-chat).
  /// Updates `thought_level` options dynamically from `agy acp` or cached per-model options.
  Future<bool> selectModel(String modelValue) async {
    final conn = _activeConn ?? ref.read(activeConnectionProvider).value;
    if (conn == null) return false;

    // On a virtual new chat (no live ACP session yet), if we already know this model's
    // thinking depth options from cache, apply locally without creating an empty session!
    if (state.activeRpcSessionId == null &&
        _cachedConfigOptions.isNotEmpty &&
        _cachedThoughtByModel.containsKey(modelValue)) {
      _draftManualModelId = modelValue;
      final nextConfigs = _applyLocalPreferencesToCatalog(_cachedConfigOptions);
      _recordAndPersistCatalog(conn, nextConfigs);
      state = state.copyWith(
        transcript: state.transcript.copyWith(configOptions: nextConfigs),
        clearModelError: true,
      );
      final newThought = nextConfigs
          .where((c) => c.isThoughtLevelOption)
          .firstOrNull
          ?.currentValue;
      if (newThought is String && newThought.isNotEmpty) {
        _draftManualThoughtLevel = newThought;
      }
      return true;
    }

    final sid = state.activeRpcSessionId ?? await prepareDraftSession();
    if (!ref.mounted || _activeConn != conn || sid == null) return false;

    final modelOpt = state.modelConfigOption;
    final configId = modelOpt?.id ?? 'model';

    _updateSessionOrDraftState(
      sid,
      (cur) => cur.copyWith(isUpdatingModel: true, clearModelError: true),
    );
    try {
      List<AcpConfigOption> updated = const [];
      try {
        updated = await conn.client.setConfigOption(
          sid,
          configId: configId,
          value: modelValue,
        );
      } on AcpRpcException catch (e) {
        if (e.code == -32601) {
          await conn.client.setModel(sid, modelValue);
        } else {
          rethrow;
        }
      }
      if (!ref.mounted || _activeConn != conn) return false;

      List<AcpConfigOption> resolvedConfigs = updated;
      _updateSessionOrDraftState(sid, (cur) {
        final nextConfigs = updated.isNotEmpty
            ? updated
            : [
                for (final opt in cur.transcript.configOptions)
                  if (opt.id == configId)
                    opt.copyWith(currentValue: modelValue)
                  else
                    opt,
              ];
        resolvedConfigs = nextConfigs;
        return cur.copyWith(
          transcript: cur.transcript.copyWith(configOptions: nextConfigs),
          isUpdatingModel: false,
          clearModelError: true,
        );
      });
      if (resolvedConfigs.isNotEmpty) {
        _recordAndPersistCatalog(conn, resolvedConfigs);
      }
      final newThought = resolvedConfigs
          .where((c) => c.isThoughtLevelOption)
          .firstOrNull
          ?.currentValue;
      final thoughtStr = (newThought is String && newThought.isNotEmpty)
          ? newThought
          : null;
      if (state.sessionId != null) {
        unawaited(
          _saveSessionModelPref(
            sid,
            modelId: modelValue,
            thoughtLevel: thoughtStr,
          ),
        );
      } else {
        _draftManualModelId = modelValue;
        if (thoughtStr != null) _draftManualThoughtLevel = thoughtStr;
      }
      return true;
    } catch (e) {
      if (!ref.mounted || _activeConn != conn) return false;
      _updateSessionOrDraftState(
        sid,
        (cur) => cur.copyWith(
          isUpdatingModel: false,
          modelError: '切换模型失败：$e',
        ),
      );
      return false;
    }
  }

  /// Selects a thinking effort / thought level (works both before message #1 and mid-chat).
  Future<bool> selectThoughtLevel(String levelValue) async {
    final conn = _activeConn ?? ref.read(activeConnectionProvider).value;
    if (conn == null) return false;

    final thoughtOpt = state.thoughtLevelOption;
    if (state.activeRpcSessionId == null && thoughtOpt != null) {
      _draftManualThoughtLevel = levelValue;
      final nextConfigs = _applyLocalPreferencesToCatalog(
        state.transcript.configOptions.isNotEmpty
            ? state.transcript.configOptions
            : _cachedConfigOptions,
      );
      _recordAndPersistCatalog(conn, nextConfigs);
      state = state.copyWith(
        transcript: state.transcript.copyWith(configOptions: nextConfigs),
        clearModelError: true,
      );
      return true;
    }

    final sid = state.activeRpcSessionId ?? await prepareDraftSession();
    if (!ref.mounted || _activeConn != conn || sid == null) return false;

    final activeThoughtOpt = state.thoughtLevelOption;
    if (activeThoughtOpt == null) return false;

    final ok = await setConfigOption(activeThoughtOpt.id, levelValue);
    if (!ref.mounted || _activeConn != conn) return false;
    if (ok) {
      if (state.sessionId != null) {
        unawaited(_saveSessionModelPref(sid, thoughtLevel: levelValue));
      } else {
        _draftManualThoughtLevel = levelValue;
      }
    }
    return ok;
  }

  Future<void> send(
    String rawText, {
    bool forceImmediate = false,
    bool includeComposerExtras = true,
  }) async {
    final cleanBody = rawText.trim();
    final stagedAttachments = includeComposerExtras
        ? List<ChatAttachment>.from(state.attachments)
        : const <ChatAttachment>[];
    if (cleanBody.isEmpty && stagedAttachments.isEmpty) return;

    // Handle mid-turn message submission (Steer / Immediate vs Queue).
    if (state.isBusy) {
      final behavior = ref.read(settingsProvider).queuedBehavior;
      if (!forceImmediate && behavior == AgyQueuedMessageBehavior.queue) {
        if (cleanBody.isNotEmpty) {
          state = state.copyWith(
            queuedMessages: [...state.queuedMessages, cleanBody],
          );
        }
        return;
      }
      final targetConn = _activeConn;
      final targetSid = state.sessionId;
      await cancel();
      if (!ref.mounted ||
          _activeConn != targetConn ||
          state.sessionId != targetSid) {
        return;
      }
    }

    final quote = includeComposerExtras ? state.quotedText : null;
    final desiredAgentMode = effectiveAgentMode();
    final bodyWithPlan =
        desiredAgentMode == AgyAgentMode.plan &&
            cleanBody.isNotEmpty &&
            !cleanBody.startsWith('/')
        ? '/plan $cleanBody'
        : cleanBody;
    final text = quote != null && quote.isNotEmpty
        ? '> ${quote.replaceAll('\n', '\n> ')}\n\n$bodyWithPlan'
        : bodyWithPlan;

    final conn = _activeConn ?? ref.read(activeConnectionProvider).value;
    if (conn == null) {
      state = state.copyWith(error: '引擎未连接，请先启动本机引擎或选择 SSH 主机。');
      return;
    }

    final turnNow = DateTime.now();
    final existingSid = state.sessionId;
    final isFirstTurn = existingSid == null || existingSid.isEmpty;
    final String cwd =
        state.sessionCwd ?? ref.read(effectiveWorkingDirProvider);
    final capturedAgentMode = state.sessionAgentMode;
    final capturedToolPerm = state.sessionToolPermission;
    final capturedAdditionalDirs = List<String>.from(state.additionalDirectories);
    final capturedAllowAll = state.allowAllForSession;

    final pendingKey = isFirstTurn ? '__pending_${++_pendingSendSeq}' : null;
    final pendingGen = pendingKey != null ? _bumpTurnGen(pendingKey) : 0;
    if (pendingKey != null) {
      _pendingNewSessionKey = pendingKey;
    }
    var sid = existingSid;
    var myGen = !isFirstTurn ? _bumpTurnGen(existingSid) : 0;

    final initialEvents = <TurnActivityLogEntry>[
      TurnActivityLogEntry(timestamp: turnNow, label: '已发送请求，等待模型响应'),
    ];

    final attachmentBlocks = <AcpContentBlock>[
      for (final a in stagedAttachments) a.toAcpBlock(),
    ];
    final displayPrompt = text;

    final blocks = <AcpContentBlock>[
      ...attachmentBlocks,
      if (text.isNotEmpty) AcpTextBlock(text),
    ];

    // On message #1, append the user's bubble & live assistant turn IMMEDIATELY
    // before awaiting `session/new` / model setup RPCs so the UI leaves the empty
    // welcome state on frame 0 instead of hiding the submitted prompt.
    final initialTranscript = isFirstTurn
        ? state.transcript.appendUserPrompt(
            displayPrompt,
            now: turnNow,
            attachments: attachmentBlocks,
          )
        : state.transcript;

    state = state.copyWith(
      transcript: initialTranscript,
      isSending: true,
      isStopping: false,
      turnStartedAt: () => turnNow,
      lastActivityAt: () => turnNow,
      livePhase: TurnLivePhase.waiting,
      liveStatusLabel: () => null,
      turnChars: 0,
      thoughtChars: 0,
      answerChars: 0,
      liveTokensPerSecond: () => null,
      estimatedTurnTokens: 0,
      activeRetry: () => null,
      retryCount: 0,
      turnEvents: initialEvents,
      turnLogs: const [],
      attachments: includeComposerExtras ? const [] : null,
      clearError: true,
      clearQuotedText: includeComposerExtras,
      authRequired: false,
    );

    try {
      if (isFirstTurn) {
        // If a background draft pre-warm is currently running for this exact cwd,
        // wait for it rather than racing a second `session/new`.
        if (_draftFuture != null && _draftFutureCwd == cwd) {
          await _draftFuture;
          if (!ref.mounted ||
              _activeConn != conn ||
              _turnGenOf(pendingKey!) != pendingGen) {
            return;
          }
        }

        await _ensureFreshMcpOAuthTokens(conn);
        final refreshPendingKey = pendingKey;
        if (!ref.mounted ||
            _activeConn != conn ||
            (refreshPendingKey != null &&
                _turnGenOf(refreshPendingKey) != pendingGen)) {
          return;
        }
        final currentMcpServers = _sessionMcpServers(conn);
        final currentMcpSig = _mcpSignature(currentMcpServers);
        final stillOwningForegroundBeforeCreate =
            _ownedSessionId == null && _pendingNewSessionKey == pendingKey;
        final canReuseDraft =
            stillOwningForegroundBeforeCreate &&
            state.draftSessionId != null &&
            state.draftSessionId!.isNotEmpty &&
            state.draftSessionCwd == cwd &&
            _draftMcpSignature == currentMcpSig &&
            _sameStringList(state.draftAdditionalDirs, capturedAdditionalDirs);
        final parkedDraft = _reusableDraft;
        final canReuseParkedDraft =
            !canReuseDraft &&
            parkedDraft != null &&
            parkedDraft.cwd == cwd &&
            parkedDraft.mcpSignature == currentMcpSig &&
            _sameStringList(parkedDraft.additionalDirs, capturedAdditionalDirs);

        AcpSessionModeState? modes = stillOwningForegroundBeforeCreate
            ? state.transcript.modes
            : _cachedModes;
        List<AcpConfigOption> configs = stillOwningForegroundBeforeCreate
            ? state.transcript.configOptions
            : _cachedConfigOptions;

        if (canReuseDraft) {
          sid = state.draftSessionId!;
        } else if (canReuseParkedDraft) {
          sid = parkedDraft.sessionId;
          _reusableDraft = null;
          final applied = await _applyPreferredModelAndThought(
            conn,
            sid,
            configs,
          );
          if (!ref.mounted ||
              _activeConn != conn ||
              _turnGenOf(pendingKey!) != pendingGen) {
            return;
          }
          if (applied.isNotEmpty) {
            configs = applied;
            _recordAndPersistCatalog(conn, applied);
          }
        } else {
          if (stillOwningForegroundBeforeCreate && state.draftSessionId != null) {
            _parkDraftForReuse();
          }
          final handle = await conn.client.newSession(
            cwd: cwd,
            mcpServers: currentMcpServers,
            additionalDirectories: capturedAdditionalDirs,
          );
          if (!ref.mounted ||
              _activeConn != conn ||
              _turnGenOf(pendingKey!) != pendingGen) {
            return;
          }
          sid = handle.sessionId;
          modes = handle.modes ?? modes;
          configs = handle.configOptions.isNotEmpty
              ? handle.configOptions
              : configs;
          if (modes != null) _cachedModes = modes;
          if (configs.isNotEmpty) _recordAndPersistCatalog(conn, configs);

          // Ensure user's pre-selected model & thinking effort are applied BEFORE message #1!
          final applied = await _applyPreferredModelAndThought(
            conn,
            sid,
            configs,
          );
          if (!ref.mounted ||
              _activeConn != conn ||
              _turnGenOf(pendingKey) != pendingGen) {
            return;
          }
          if (applied.isNotEmpty) {
            configs = applied;
            _recordAndPersistCatalog(conn, applied);
          }
        }

        myGen = _bumpTurnGen(sid);
        _speedTrackerOf(sid).reset();
        if (_draftManualModelId != null || _draftManualThoughtLevel != null) {
          unawaited(
            _saveSessionModelPref(
              sid,
              modelId: _draftManualModelId,
              thoughtLevel: _draftManualThoughtLevel,
            ),
          );
          _draftManualModelId = null;
          _draftManualThoughtLevel = null;
        }
        if (capturedAgentMode != null) {
          _sessionModes[sid] = capturedAgentMode;
        }
        if (capturedToolPerm != null) {
          _sessionPermissions[sid] = capturedToolPerm;
        }
        if (capturedAllowAll) {
          _allowAllSessions.add(sid);
        }

        final stillForeground =
            _ownedSessionId == null && _pendingNewSessionKey == pendingKey;

        final titleSeed = cleanBody.isNotEmpty
            ? cleanBody
            : stagedAttachments.map((a) => a.name).join(', ');
        final autoTitle = deriveAutoSessionTitle(titleSeed);
        final createdInfo = AcpSessionInfo(
          sessionId: sid,
          cwd: cwd,
          title: autoTitle.isNotEmpty
              ? autoTitle
              : (titleSeed.length > 36
                    ? '${titleSeed.substring(0, 36)}…'
                    : titleSeed),
          updatedAt: DateTime.now(),
        );

        if (stillForeground) {
          _pendingNewSessionKey = null;
          // Own & commit this session BEFORE calling registerCreatedSession so
          // `sessionsProvider.currentSessionId` changing NEVER triggers a reload!
          _ownedSessionId = sid;
          final promotedTranscript = state.transcript.items.isEmpty
              ? state.transcript
                    .copyWith(modes: modes, configOptions: configs)
                    .appendUserPrompt(
                      displayPrompt,
                      now: turnNow,
                      attachments: attachmentBlocks,
                    )
              : state.transcript.copyWith(modes: modes, configOptions: configs);
          state = state.copyWith(
            sessionId: sid,
            sessionCwd: cwd,
            clearDraftSession: true,
            transcript: promotedTranscript,
          );
          ref
              .read(sessionsProvider.notifier)
              .registerCreatedSession(createdInfo, select: true);
          unawaited(
            ref
                .read(sessionsProvider.notifier)
                .applyAutoTitleIfNeeded(sid, titleSeed),
          );
        } else {
          // User switched conversations or workspaces while `session/new` was
          // awaiting — park this new session and continue executing in background.
          _parkedSessions[sid] = _ParkedSession(
            ChatState(
              sessionId: sid,
              sessionCwd: cwd,
              additionalDirectories: capturedAdditionalDirs,
              transcript: ChatTranscript(
                modes: modes,
                configOptions: configs,
              ).appendUserPrompt(
                displayPrompt,
                attachments: attachmentBlocks,
              ),
              sessionAgentMode: capturedAgentMode,
              sessionToolPermission: capturedToolPerm,
              allowAllForSession: capturedAllowAll,
              turnStartedAt: turnNow,
              lastActivityAt: turnNow,
              livePhase: TurnLivePhase.waiting,
              turnEvents: initialEvents,
              isSending: true,
            ),
          );
          _syncBackgroundRunningIds();
          ref
              .read(sessionsProvider.notifier)
              .registerCreatedSession(createdInfo, select: false);
          unawaited(
            ref
                .read(sessionsProvider.notifier)
                .applyAutoTitleIfNeeded(sid, titleSeed),
          );
        }

        if (text.isNotEmpty) {
          unawaited(
            ref
                .read(sessionsProvider.notifier)
                .ensureChineseAutoTitle(sid, text),
          );
        }

        final pendingFolder = ref
            .read(pendingSessionFolderProvider.notifier)
            .take();
        if (pendingFolder != null) {
          unawaited(
            ref
                .read(drawerViewProvider.notifier)
                .moveSessions([sid], pendingFolder),
          );
        }

        // Apply non-standard execution mode on the ACP session if matched.
        if (modes != null && desiredAgentMode != AgyAgentMode.standard) {
          final match = modes.availableModes
              .where(
                (m) => desiredAgentMode.acpModeAliases.contains(
                  m.id.toLowerCase(),
                ),
              )
              .firstOrNull;
          if (match != null && match.id != modes.currentModeId) {
            try {
              await conn.client.setMode(sid, match.id);
              if (ref.mounted && _activeConn == conn) {
                _updateSessionState(
                  sid,
                  (cur) => cur.copyWith(
                    transcript: cur.transcript.applyUpdate(
                      CurrentModeUpdate(match.id),
                    ),
                  ),
                );
              }
            } catch (_) {}
          }
        }
      } else {
        if (!ref.mounted ||
            _activeConn != conn ||
            _turnGenOf(sid!) != myGen) {
          return;
        }
        _speedTrackerOf(sid).reset();
        _updateSessionState(
          sid,
          (cur) => cur.copyWith(
            transcript: cur.transcript.appendUserPrompt(
              displayPrompt,
              attachments: attachmentBlocks,
            ),
          ),
        );
      }

      await _executePromptOnSession(
        conn: conn,
        sid: sid,
        blocks: blocks,
        myGen: myGen,
      );
    } on AcpRpcException catch (e) {
      if (!ref.mounted || _activeConn != conn) return;
      if (isFirstTurn && pendingKey != null) {
        if (_turnGenOf(pendingKey) != pendingGen) return;
        if (_pendingNewSessionKey == pendingKey && state.sessionId == null) {
          _pendingNewSessionKey = null;
          _stopSpeedDecayTimer();
          state = state.copyWith(
            transcript: state.transcript.finishTurn(AcpStopReason.unknown),
            isSending: false,
            isStopping: false,
            turnStartedAt: () => null,
            lastActivityAt: () => null,
            livePhase: TurnLivePhase.waiting,
            liveStatusLabel: () => null,
            liveTokensPerSecond: () => null,
            activeRetry: () => null,
            authRequired: e.isAuthRequired,
            error: e.isAuthRequired
                ? 'Antigravity CLI 尚未登录或未配置 Gemini API Key，请前往「本机引擎 / 设置」完成认证。'
                : e.message,
          );
        }
      }
    } catch (e) {
      if (!ref.mounted || _activeConn != conn) return;
      if (isFirstTurn && pendingKey != null) {
        if (_turnGenOf(pendingKey) != pendingGen) return;
        if (_pendingNewSessionKey == pendingKey && state.sessionId == null) {
          _pendingNewSessionKey = null;
          _stopSpeedDecayTimer();
          state = state.copyWith(
            transcript: state.transcript.finishTurn(AcpStopReason.unknown),
            isSending: false,
            isStopping: false,
            turnStartedAt: () => null,
            lastActivityAt: () => null,
            livePhase: TurnLivePhase.waiting,
            liveStatusLabel: () => null,
            liveTokensPerSecond: () => null,
            activeRetry: () => null,
            error: e.toString(),
          );
        }
      }
    }
  }

  /// Executes `session/prompt` on [sid] and finalizes state whether [sid] is
  /// still in the foreground or was parked into the background mid-turn.
  Future<void> _executePromptOnSession({
    required HostConnection conn,
    required String sid,
    required List<AcpContentBlock> blocks,
    required int myGen,
  }) async {
    try {
      final result = await _sendPromptWithCancelSettle(conn, sid, blocks, myGen);
      if (result == null ||
          !ref.mounted ||
          _activeConn != conn ||
          _turnGenOf(sid) != myGen) {
        return;
      }

      final metrics = _speedTrackers[sid]?.finalize(usage: result.usage);
      _speedTrackers.remove(sid);
      if (state.sessionId == sid) _stopSpeedDecayTimer();

      _updateSessionState(
        sid,
        (cur) => cur.copyWith(
          transcript: cur.transcript.finishTurn(
            result.stopReason,
            usage: result.usage,
            metrics: metrics,
          ),
          isSending: false,
          isStopping: false,
          turnStartedAt: () => null,
          lastActivityAt: () => null,
          livePhase: TurnLivePhase.waiting,
          liveStatusLabel: () => null,
          liveTokensPerSecond: () => null,
          activeRetry: () => null,
        ),
      );

      if (_isAppBackgrounded &&
          ref.read(settingsProvider).notifyOnTurnComplete) {
        final snap = _sessionStateOf(sid);
        final sessionInfo = ref
            .read(sessionsProvider)
            .sessions
            .where((s) => s.sessionId == sid)
            .firstOrNull;
        final sessionTitle =
            snap?.transcript.title ?? sessionInfo?.title ?? 'AGY Go';
        unawaited(
          ref.read(systemToolsProvider.notifier).notifyTurnEvent(
            title: '回复已完成 · $sessionTitle',
            body: '点击返回查看最新输出与变更',
            urgent: false,
          ),
        );
      }

      final after = _sessionStateOf(sid);
      if (after != null && after.queuedMessages.isNotEmpty) {
        final nextMsg = after.queuedMessages.first;
        _updateSessionState(
          sid,
          (cur) => cur.copyWith(queuedMessages: cur.queuedMessages.sublist(1)),
        );
        if (state.sessionId == sid) {
          unawaited(send(nextMsg, includeComposerExtras: false));
        } else {
          final nextGen = _bumpTurnGen(sid);
          final nextNow = DateTime.now();
          _speedTrackerOf(sid).reset();
          _updateSessionState(
            sid,
            (cur) => cur.copyWith(
              isSending: true,
              turnStartedAt: () => nextNow,
              lastActivityAt: () => nextNow,
              livePhase: TurnLivePhase.waiting,
              liveStatusLabel: () => null,
              turnChars: 0,
              thoughtChars: 0,
              answerChars: 0,
              liveTokensPerSecond: () => null,
              estimatedTurnTokens: 0,
              activeRetry: () => null,
              retryCount: 0,
              turnEvents: [
                TurnActivityLogEntry(timestamp: nextNow, label: '已发送排队请求，等待模型响应'),
              ],
              turnLogs: const [],
              clearError: true,
              transcript: cur.transcript.appendUserPrompt(nextMsg),
            ),
          );
          unawaited(
            _executePromptOnSession(
              conn: conn,
              sid: sid,
              blocks: [AcpTextBlock(nextMsg)],
              myGen: nextGen,
            ),
          );
        }
      }
    } on AcpRpcException catch (e) {
      if (!ref.mounted || _activeConn != conn || _turnGenOf(sid) != myGen) {
        return;
      }
      _speedTrackers.remove(sid);
      if (state.sessionId == sid) _stopSpeedDecayTimer();
      _updateSessionState(
        sid,
        (cur) => cur.copyWith(
          transcript: cur.transcript.finishTurn(AcpStopReason.unknown),
          isSending: false,
          isStopping: false,
          turnStartedAt: () => null,
          lastActivityAt: () => null,
          livePhase: TurnLivePhase.waiting,
          liveStatusLabel: () => null,
          liveTokensPerSecond: () => null,
          activeRetry: () => null,
          authRequired: e.isAuthRequired,
          error: e.isAuthRequired
              ? 'Antigravity CLI 尚未登录或未配置 Gemini API Key，请前往「本机引擎 / 设置」完成认证。'
              : e.message,
        ),
      );
    } catch (e) {
      if (!ref.mounted || _activeConn != conn || _turnGenOf(sid) != myGen) {
        return;
      }
      _speedTrackers.remove(sid);
      if (state.sessionId == sid) _stopSpeedDecayTimer();
      _updateSessionState(
        sid,
        (cur) => cur.copyWith(
          transcript: cur.transcript.finishTurn(AcpStopReason.unknown),
          isSending: false,
          isStopping: false,
          turnStartedAt: () => null,
          lastActivityAt: () => null,
          livePhase: TurnLivePhase.waiting,
          liveStatusLabel: () => null,
          liveTokensPerSecond: () => null,
          activeRetry: () => null,
          error: e.toString(),
        ),
      );
    }
  }

  static bool _isPromptCancellingError(AcpRpcException e) {
    final lower = e.message.toLowerCase();
    return lower.contains('being cancelled') ||
        lower.contains('being canceled') ||
        lower.contains('wait for it to finish');
  }

  /// Sends `session/prompt` and handles `agy acp`'s session-cancellation window:
  /// when a previous turn on [sid] was just cancelled (e.g. via 「立即发送」 or Stop -> quick resend),
  /// waits for the previous prompt RPC to settle and retries ONLY on `agy acp`'s
  /// explicit `the running prompt is being cancelled` rejection.
  Future<AcpPromptResult?> _sendPromptWithCancelSettle(
    HostConnection conn,
    String sid,
    List<AcpContentBlock> blocks,
    int myGen,
  ) async {
    final existingDone = _inFlightPromptBySession[sid];
    final Completer<void>? priorDone =
        (existingDone != null && !existingDone.isCompleted)
        ? existingDone
        : null;

    if (priorDone != null) {
      await priorDone.future.timeout(
        const Duration(milliseconds: 400),
        onTimeout: () {},
      );
      if (!ref.mounted || _activeConn != conn || _turnGenOf(sid) != myGen) {
        return null;
      }
    }

    const cancelWaitMs = <int>[250, 500, 800, 1200, 1500, 2000, 2500, 3000];
    var loggedCancelWait = false;

    for (var attempt = 0; attempt <= cancelWaitMs.length; attempt++) {
      if (!ref.mounted || _activeConn != conn || _turnGenOf(sid) != myGen) {
        return null;
      }

      final myDone = Completer<void>();
      _inFlightPromptBySession[sid] = myDone;

      try {
        final res = await conn.client.prompt(sid, blocks);
        if (!myDone.isCompleted) myDone.complete();
        if (identical(_inFlightPromptBySession[sid], myDone)) {
          _inFlightPromptBySession.remove(sid);
        }
        return res;
      } on AcpRpcException catch (e) {
        if (!myDone.isCompleted) myDone.complete();
        if (_isPromptCancellingError(e) && attempt < cancelWaitMs.length) {
          // Restore priorDone so subsequent loops still wake up the instant it settles.
          if (priorDone != null && !priorDone.isCompleted) {
            _inFlightPromptBySession[sid] = priorDone;
          } else if (identical(_inFlightPromptBySession[sid], myDone)) {
            _inFlightPromptBySession.remove(sid);
          }

          if (!ref.mounted || _activeConn != conn || _turnGenOf(sid) != myGen) {
            return null;
          }
          if (!loggedCancelWait) {
            loggedCancelWait = true;
            _updateSessionState(
              sid,
              (cur) => cur.copyWith(
                lastActivityAt: () => DateTime.now(),
                liveStatusLabel: () => '正在结束上一轮，即将自动发送…',
                turnEvents: _appendTurnEvent(
                  cur.turnEvents,
                  TurnActivityLogEntry(
                    timestamp: DateTime.now(),
                    label: '正在等待上一轮中止完成，随后自动发送…',
                  ),
                ),
              ),
            );
          }

          final delay = Duration(milliseconds: cancelWaitMs[attempt]);
          if (priorDone != null && !priorDone.isCompleted) {
            await Future.any<void>([
              priorDone.future,
              Future<void>.delayed(delay),
            ]);
            if (priorDone.isCompleted) {
              // Brief yield so agy acp releases its per-session cancel guard.
              await Future<void>.delayed(const Duration(milliseconds: 50));
            }
          } else {
            await Future<void>.delayed(delay);
          }
          continue;
        }

        if (identical(_inFlightPromptBySession[sid], myDone)) {
          _inFlightPromptBySession.remove(sid);
        }
        if (_isPromptCancellingError(e)) {
          throw AcpRpcException(
            code: e.code,
            message: '上一轮任务仍在中止中（引擎暂未释放当前会话），请稍候几秒再试，或在「本机引擎」重启引擎。',
            data: e.data,
            method: e.method,
          );
        }
        rethrow;
      } catch (_) {
        if (!myDone.isCompleted) myDone.complete();
        if (identical(_inFlightPromptBySession[sid], myDone)) {
          _inFlightPromptBySession.remove(sid);
        }
        rethrow;
      }
    }
    return null;
  }

  /// Interrupts any active/stuck turn and sends queued message at [index] immediately.
  Future<void> sendQueuedNow(int index) async {
    if (index < 0 || index >= state.queuedMessages.length) return;
    final msg = state.queuedMessages[index];
    final next = List<String>.from(state.queuedMessages)..removeAt(index);
    state = state.copyWith(queuedMessages: next);
    await send(msg, forceImmediate: true, includeComposerExtras: false);
  }

  /// Re-sends the most recent user prompt to regenerate a fresh answer.
  Future<void> regenerateLast({bool forceImmediate = false}) async {
    final lastUser = state.transcript.items
        .whereType<UserTranscriptItem>()
        .lastOrNull;
    if (lastUser == null) return;
    await send(
      lastUser.text,
      forceImmediate: forceImmediate,
      includeComposerExtras: false,
    );
  }

  /// Forks into a brand-new conversation seeded with a quote/context summary.
  Future<void> forkFromText(String seedText) async {
    startNewChat();
    setQuote(seedText);
  }

  /// Immediately unlocks the UI for the CURRENTLY VISIBLE session, finishes its
  /// streaming cursor/pending tool calls, and flushes ACP `session/cancel`,
  /// while leaving any parked background conversations completely untouched.
  Future<void> cancel() async {
    _stopSpeedDecayTimer();
    final sid = state.sessionId;
    if (sid != null && sid.isNotEmpty) {
      _bumpTurnGen(sid);
      _speedTrackers.remove(sid);
    } else if (_pendingNewSessionKey != null) {
      _bumpTurnGen(_pendingNewSessionKey!);
      _pendingNewSessionKey = null;
    }
    for (final p in state.pendingPermissions) {
      p.cancel();
    }
    state = state.copyWith(
      transcript: state.transcript.finishTurn(AcpStopReason.cancelled),
      pendingPermissions: const [],
      isSending: false,
      isStopping: false,
      turnStartedAt: () => null,
      lastActivityAt: () => null,
      livePhase: TurnLivePhase.waiting,
      liveStatusLabel: () => null,
      liveTokensPerSecond: () => null,
      activeRetry: () => null,
    );
    final conn = _activeConn ?? ref.read(activeConnectionProvider).value;
    if (conn == null || sid == null) return;
    await conn.client
        .cancel(sid)
        .timeout(const Duration(seconds: 2), onTimeout: () {})
        .catchError((_) {});
  }

  Future<bool> logoutAgent() async {
    final conn = _activeConn ?? ref.read(activeConnectionProvider).value;
    if (conn == null) return false;
    try {
      await conn.client.logout();
      if (!ref.mounted || _activeConn != conn) return false;
      _cachedModes = null;
      _cachedConfigOptions = const [];
      _clearAllParkedSessions();
      state = state.copyWith(clearSessionId: true, isSending: false);
      startNewChat();
      return true;
    } catch (e) {
      if (!ref.mounted || _activeConn != conn) return false;
      state = state.copyWith(error: '退出登录失败：$e');
      return false;
    }
  }

  void respondPermission(
    PendingPermission pending,
    String? optionId, {
    bool allowAllForChat = false,
  }) {
    final reqSid = pending.request.sessionId;
    if (allowAllForChat && reqSid.isNotEmpty) {
      _allowAllSessions.add(reqSid);
    }
    final now = DateTime.now();
    final selectedOpt = optionId == null
        ? null
        : pending.request.options
              .where((o) => o.optionId == optionId)
              .firstOrNull;
    final approved = selectedOpt?.kind.isAllow ?? false;

    if (optionId == null) {
      pending.cancel();
    } else {
      pending.select(optionId);
    }

    _updateSessionState(reqSid, (cur) {
      var nextTranscript = cur.transcript.setToolCallStatus(
        pending.request.toolCall.toolCallId,
        approved ? AcpToolStatus.inProgress : AcpToolStatus.cancelled,
      );
      final remaining = <PendingPermission>[];
      for (final other in cur.pendingPermissions) {
        if (other.id == pending.id) continue;
        if (allowAllForChat) {
          final allow = other.request.options
              .where((o) => o.kind.isAllow)
              .firstOrNull;
          if (allow != null) {
            other.select(allow.optionId);
            nextTranscript = nextTranscript.setToolCallStatus(
              other.request.toolCall.toolCallId,
              AcpToolStatus.inProgress,
            );
            continue;
          }
        }
        remaining.add(other);
      }

      final toolLabel = formatNativeToolLiveStatus(
        pending.request.toolCall,
        workspaceCwd: cur.sessionCwd,
      );
      final nextEvents = cur.isSending
          ? _appendTurnEvent(
              cur.turnEvents,
              TurnActivityLogEntry(
                timestamp: now,
                label: approved ? '已允许：$toolLabel' : '已拒绝：$toolLabel',
              ),
            )
          : cur.turnEvents;

      return cur.copyWith(
        transcript: nextTranscript,
        pendingPermissions: remaining,
        allowAllForSession: allowAllForChat ? true : cur.allowAllForSession,
        lastActivityAt: cur.isSending ? () => now : null,
        livePhase: cur.isSending && approved
            ? TurnLivePhase.working
            : cur.livePhase,
        turnEvents: nextEvents,
      );
    }, syncBackground: true);
  }

  Future<void> setMode(String modeId) async {
    final conn = _activeConn ?? ref.read(activeConnectionProvider).value;
    if (conn == null) return;
    final sid = state.activeRpcSessionId ?? await prepareDraftSession();
    if (!ref.mounted || _activeConn != conn || sid == null) return;
    try {
      await conn.client.setMode(sid, modeId);
      if (!ref.mounted || _activeConn != conn) return;
      _updateSessionOrDraftState(sid, (cur) {
        final nextTranscript = cur.transcript.applyUpdate(
          CurrentModeUpdate(modeId),
        );
        if (nextTranscript.modes != null) _cachedModes = nextTranscript.modes;
        return cur.copyWith(transcript: nextTranscript);
      });
    } catch (e) {
      if (!ref.mounted || _activeConn != conn) return;
      _updateSessionOrDraftState(
        sid,
        (cur) => cur.copyWith(modelError: '切换模式失败: $e'),
      );
    }
  }

  Future<bool> setConfigOption(String configId, Object value) async {
    final conn = _activeConn ?? ref.read(activeConnectionProvider).value;
    if (conn == null) return false;
    final sid = state.activeRpcSessionId ?? await prepareDraftSession();
    if (!ref.mounted || _activeConn != conn || sid == null) return false;
    _updateSessionOrDraftState(
      sid,
      (cur) => cur.copyWith(isUpdatingModel: true, clearModelError: true),
    );
    try {
      final updated = await conn.client.setConfigOption(
        sid,
        configId: configId,
        value: value,
      );
      if (!ref.mounted || _activeConn != conn) return false;
      List<AcpConfigOption> resolvedConfigs = updated;
      _updateSessionOrDraftState(sid, (cur) {
        final nextConfigs = updated.isNotEmpty
            ? updated
            : [
                for (final opt in cur.transcript.configOptions)
                  if (opt.id == configId)
                    opt.copyWith(currentValue: value)
                  else
                    opt,
              ];
        resolvedConfigs = nextConfigs;
        return cur.copyWith(
          transcript: cur.transcript.copyWith(configOptions: nextConfigs),
          isUpdatingModel: false,
          clearModelError: true,
        );
      });
      if (resolvedConfigs.isNotEmpty) {
        _cachedConfigOptions = resolvedConfigs;
      }
      return true;
    } catch (e) {
      if (!ref.mounted || _activeConn != conn) return false;
      _updateSessionOrDraftState(
        sid,
        (cur) => cur.copyWith(
          isUpdatingModel: false,
          modelError: '更新会话选项失败: $e',
        ),
      );
      return false;
    }
  }

  void _onUpdate(AcpSessionNotification notification) {
    if (!ref.mounted) return;
    final notifSid = notification.sessionId;

    // For a silent pre-warmed draft session, only ingest metadata updates
    // (configOptions / modes / availableCommands) — never stray message chunks.
    if (state.sessionId == null && state.draftSessionId == notifSid) {
      final update = notification.update;
      if (update is ConfigOptionUpdate) {
        _cachedConfigOptions = update.configOptions;
        state = state.copyWith(
          transcript: state.transcript.applyUpdate(update),
        );
      } else if (update is CurrentModeUpdate ||
          update is AvailableCommandsUpdate ||
          update is UsageSessionUpdate) {
        final next = state.transcript.applyUpdate(update);
        if (next.modes != null) _cachedModes = next.modes;
        state = state.copyWith(transcript: next);
      }
      return;
    }

    final current = _sessionStateOf(notifSid);
    if (current == null) return;

    // Ignore stray late content/tool chunks when idle (e.g. arriving right after
    // the user tapped Stop or after a network failure), while still ingesting
    // metadata/plan updates and late patches to already-known background tools.
    final update = notification.update;
    if (!current.isSending && !current.isLoadingSession) {
      final isMetadata =
          update is ConfigOptionUpdate ||
          update is CurrentModeUpdate ||
          update is AvailableCommandsUpdate ||
          update is SessionInfoUpdate ||
          update is UsageSessionUpdate ||
          update is PlanUpdate;
      final isKnownToolPatch =
          update is ToolCallPatchedUpdate &&
          current.transcript.items.any(
            (item) =>
                item is AssistantTranscriptItem &&
                item.toolCallById(update.toolCallId) != null,
          );
      if (!isMetadata && !isKnownToolPatch) return;
    }

    final now = DateTime.now();
    var addedAnswerChars = 0;
    var addedThoughtChars = 0;
    String? streamedText;
    var nextPhase = current.livePhase;
    var nextStatusLabel = current.liveStatusLabel;
    var statusChanged = false;
    var recoveredFromRetry = false;
    TurnRetryInfo? retryUpdate;

    switch (update) {
      case AgentMessageChunkUpdate(:final content):
        if (content case AcpTextBlock(:final text)) {
          addedAnswerChars = text.length;
          streamedText = text;
        }
        nextPhase = TurnLivePhase.responding;
        nextStatusLabel = null;
        statusChanged = true;
        recoveredFromRetry = current.activeRetry != null;
      case AgentThoughtChunkUpdate(:final content):
        if (content case AcpTextBlock(:final text)) {
          addedThoughtChars = text.length;
          streamedText = text;
        }
        nextPhase = TurnLivePhase.thinking;
        nextStatusLabel = null;
        statusChanged = true;
        recoveredFromRetry = current.activeRetry != null;
      case ToolCallCreatedUpdate():
      case ToolCallPatchedUpdate():
        recoveredFromRetry = current.activeRetry != null;
      case PlanUpdate():
        // Active plan step is stored directly on `transcript.plan` and rendered
        // natively without duplicating or leaving stale `liveStatusLabel` state.
        recoveredFromRetry = current.activeRetry != null;
      case AgentStatusUpdate():
        retryUpdate = parseRetryFromStatusUpdate(update, now: now);
        if (retryUpdate == null) {
          final statusEvent = extractNativeStatusUpdate(
            kindOrMethod: update.kind,
            payload: update.raw,
          );
          if (statusEvent != null) {
            if (statusEvent.clear) {
              nextStatusLabel = null;
              if (nextPhase == TurnLivePhase.working) {
                nextPhase = TurnLivePhase.waiting;
              }
            } else {
              nextPhase = TurnLivePhase.working;
              nextStatusLabel = statusEvent.text;
            }
            statusChanged = true;
          }
          recoveredFromRetry = current.activeRetry != null;
        }
      case ConfigOptionUpdate(:final configOptions):
        _cachedConfigOptions = configOptions;
      case UnknownSessionUpdate():
        retryUpdate = parseRetryFromUnknownUpdate(update, now: now);
        if (retryUpdate == null) {
          final statusEvent = extractNativeStatusUpdate(
            kindOrMethod: update.kind,
            payload: update.raw,
          );
          if (statusEvent != null) {
            if (statusEvent.clear) {
              nextStatusLabel = null;
              if (nextPhase == TurnLivePhase.working) {
                nextPhase = TurnLivePhase.waiting;
              }
            } else {
              nextPhase = TurnLivePhase.working;
              nextStatusLabel = statusEvent.text;
            }
            statusChanged = true;
          }
        }
      default:
        break;
    }

    final nextTranscript = current.transcript.applyUpdate(
      update,
      now: now,
      markStreaming: !current.isLoadingSession,
    );
    if (update case SessionInfoUpdate(:final title?)) {
      final sessionsNotifier = ref.read(sessionsProvider.notifier);
      sessionsNotifier.updateSessionTitle(notifSid, title);
      if (isLikelyEnglishAutoTitle(title)) {
        final firstZhPrompt = nextTranscript.items
            .whereType<UserTranscriptItem>()
            .map((u) => u.text)
            .where(containsCjk)
            .firstOrNull;
        if (firstZhPrompt != null) {
          unawaited(
            sessionsNotifier.ensureChineseAutoTitle(notifSid, firstZhPrompt),
          );
        }
      }
    }

    var nextLiveTps = current.liveTokensPerSecond;
    var nextEstTokens = current.estimatedTurnTokens;
    if (current.isSending && streamedText != null && streamedText.isNotEmpty) {
      final tracker = _speedTrackerOf(notifSid);
      tracker.recordChunk(streamedText, now);
      nextLiveTps = tracker.liveTokensPerSecond(now);
      nextEstTokens = tracker.totalEstimatedTokens.round();
    }

    var nextEvents = current.turnEvents;
    if (update is ToolCallCreatedUpdate || update is ToolCallPatchedUpdate) {
      final last = nextTranscript.items.isNotEmpty
          ? nextTranscript.items.last
          : null;
      final activeTools = last is AssistantTranscriptItem
          ? last.toolCalls.where((t) => t.status.isActive).toList()
          : const <AcpToolCall>[];
      if (activeTools.isNotEmpty) {
        nextPhase = TurnLivePhase.working;
        nextStatusLabel = null;
        statusChanged = true;
        nextLiveTps = null;
      } else if (current.isSending) {
        // Tool batch finished: wait honestly for the next native ACP event
        // (thought, tool call, plan update, or message) without fabricating a phase.
        nextPhase = TurnLivePhase.waiting;
        nextStatusLabel = null;
        statusChanged = true;
        nextLiveTps = null;
      }
      if (current.isSending && update is ToolCallCreatedUpdate) {
        final label = formatNativeToolLiveStatus(
          update.toolCall,
          workspaceCwd: current.sessionCwd,
        );
        if (label.isNotEmpty) {
          nextEvents = _appendTurnEvent(
            nextEvents,
            TurnActivityLogEntry(timestamp: now, label: '调用工具：$label'),
          );
        }
      } else if (current.isSending && update is ToolCallPatchedUpdate) {
        final patchedStatus = AcpToolStatus.parseNullable(
          update.patch['status'],
        );
        if (patchedStatus == AcpToolStatus.failed) {
          final tc = last is AssistantTranscriptItem
              ? last.toolCallById(update.toolCallId)
              : null;
          final label = tc != null
              ? formatNativeToolLiveStatus(tc, workspaceCwd: current.sessionCwd)
              : update.toolCallId;
          nextEvents = _appendTurnEvent(
            nextEvents,
            TurnActivityLogEntry(
              timestamp: now,
              label: '工具执行失败：$label',
              isWarning: true,
            ),
          );
        }
      }
    }

    if (current.isSending && recoveredFromRetry) {
      nextEvents = _appendTurnEvent(
        nextEvents,
        TurnActivityLogEntry(timestamp: now, label: '网络已恢复，继续输出'),
      );
    } else if (current.isSending &&
        current.thoughtChars == 0 &&
        addedThoughtChars > 0) {
      nextEvents = _appendTurnEvent(
        nextEvents,
        TurnActivityLogEntry(timestamp: now, label: '开始接收模型思考'),
      );
    } else if (current.isSending &&
        current.answerChars == 0 &&
        addedAnswerChars > 0) {
      nextEvents = _appendTurnEvent(
        nextEvents,
        TurnActivityLogEntry(timestamp: now, label: '开始生成正文回复'),
      );
    }

    final addedChars = addedAnswerChars + addedThoughtChars;
    final isPureTextDelta =
        (update is AgentMessageChunkUpdate ||
            update is AgentThoughtChunkUpdate) &&
        !recoveredFromRetry &&
        current.livePhase == nextPhase &&
        current.liveStatusLabel == nextStatusLabel;
    _updateSessionState(
      notifSid,
      (cur) => cur.copyWith(
        transcript: nextTranscript,
        turnChars: cur.turnChars + addedChars,
        thoughtChars: cur.thoughtChars + addedThoughtChars,
        answerChars: cur.answerChars + addedAnswerChars,
        liveTokensPerSecond: cur.isSending ? () => nextLiveTps : null,
        estimatedTurnTokens: cur.isSending ? nextEstTokens : null,
        lastActivityAt: cur.isSending ? () => now : null,
        livePhase: cur.isSending ? nextPhase : null,
        liveStatusLabel: (cur.isSending && statusChanged)
            ? () => nextStatusLabel
            : null,
        activeRetry: recoveredFromRetry ? () => null : null,
        turnEvents: nextEvents,
      ),
      syncBackground: !isPureTextDelta,
    );

    if (state.sessionId == notifSid && current.isSending) {
      if (nextLiveTps != null) {
        _ensureSpeedDecayTimer();
      } else {
        _stopSpeedDecayTimer();
      }
    }

    if (current.isSending && retryUpdate != null) {
      _recordLiveRetry(retryUpdate, sessionId: notifSid);
    }
  }

  /// Resolves which running session should receive a session-less notification
  /// or process log line. Returns `null` when targeting the foreground pending
  /// (pre-sessionId) turn or when ambiguous across multiple background sessions.
  String? _resolveRunningTargetSessionId({String? explicitSessionId}) {
    if (explicitSessionId != null &&
        _sessionStateOf(explicitSessionId)?.isSending == true) {
      return explicitSessionId;
    }
    if (state.isSending && state.sessionId != null) {
      return state.sessionId;
    }
    if (!state.isSending && state.backgroundRunningIds.length == 1) {
      return state.backgroundRunningIds.first;
    }
    return null;
  }

  void _onOtherNotification(AcpRawNotification notif) {
    if (!ref.mounted || !state.hasAnyRunningSession) return;
    final explicitSid = notif.params['sessionId'] as String?;
    final targetSid = _resolveRunningTargetSessionId(
      explicitSessionId: explicitSid,
    );
    final foregroundPending =
        targetSid == null && state.isSending && state.sessionId == null;
    if (targetSid == null && !foregroundPending) return;

    final now = DateTime.now();
    final retry = parseRetryFromRawNotification(notif, now: now);
    if (retry != null) {
      _recordLiveRetry(retry, sessionId: targetSid);
      return;
    }
    final statusEvent = extractNativeStatusUpdate(
      kindOrMethod: notif.method,
      payload: notif.params,
    );
    final methodLower = notif.method.toLowerCase();
    if (statusEvent != null ||
        methodLower.contains('progress') ||
        methodLower.contains('status')) {
      ChatState applyStatus(ChatState cur) {
        if (statusEvent == null) {
          return cur.copyWith(lastActivityAt: () => now);
        }
        if (statusEvent.clear) {
          return cur.copyWith(
            lastActivityAt: () => now,
            livePhase: cur.livePhase == TurnLivePhase.working
                ? TurnLivePhase.waiting
                : cur.livePhase,
            liveStatusLabel: () => null,
          );
        }
        return cur.copyWith(
          lastActivityAt: () => now,
          livePhase: TurnLivePhase.working,
          liveStatusLabel: () => statusEvent.text,
        );
      }

      if (targetSid != null) {
        _updateSessionState(targetSid, applyStatus);
      } else if (foregroundPending) {
        state = applyStatus(state);
      }
    }
  }

  void _onProcessLogLine(String rawLine) {
    if (!ref.mounted || !state.hasAnyRunningSession) return;
    final cleaned = ConversationExport.redactSecrets(
      cleanEngineLogLine(rawLine),
    );
    if (cleaned.isEmpty) return;

    // If a known running session ID appears inside the engine log line, target it directly.
    String? matchedSid;
    for (final sid in state.runningSessionIds) {
      if (sid.length >= 6 && cleaned.contains(sid)) {
        matchedSid = sid;
        break;
      }
    }
    final targetSid = _resolveRunningTargetSessionId(
      explicitSessionId: matchedSid,
    );
    final foregroundPending =
        targetSid == null && state.isSending && state.sessionId == null;
    final broadcastBgIds =
        (targetSid == null &&
            !foregroundPending &&
            state.backgroundRunningIds.isNotEmpty)
        ? state.backgroundRunningIds.toList()
        : const <String>[];
    if (targetSid == null && !foregroundPending && broadcastBgIds.isEmpty) {
      return;
    }

    final lower = cleaned.toLowerCase();
    final isNoise =
        lower.startsWith('[bridge]') || lower.startsWith('[installer]');
    if (!isNoise) {
      ChatState appendLog(ChatState cur) {
        final nextLogs = [...cur.turnLogs, cleaned];
        if (nextLogs.length > _maxTurnLogs) {
          nextLogs.removeRange(0, nextLogs.length - _maxTurnLogs);
        }
        return cur.copyWith(turnLogs: nextLogs);
      }

      if (targetSid != null) {
        _updateSessionState(targetSid, appendLog);
      } else if (foregroundPending) {
        state = appendLog(state);
      } else {
        for (final bgSid in broadcastBgIds) {
          _updateSessionState(bgSid, appendLog);
        }
      }
    }

    final retry = parseRetryFromLogLine(rawLine);
    if (retry != null) {
      if (broadcastBgIds.isNotEmpty) {
        for (final bgSid in broadcastBgIds) {
          _recordLiveRetry(retry, sessionId: bgSid);
        }
      } else {
        _recordLiveRetry(retry, sessionId: targetSid);
      }
      return;
    }

    final traj = parseTrajectoryStateFromLogLine(rawLine);
    if (traj != null) {
      final now = DateTime.now();
      ChatState applyTraj(ChatState cur) {
        if (traj.clear) {
          if (cur.liveStatusLabel != '等待后台任务') return cur;
          return cur.copyWith(
            lastActivityAt: () => now,
            liveStatusLabel: () => null,
            livePhase: cur.livePhase == TurnLivePhase.working
                ? TurnLivePhase.waiting
                : cur.livePhase,
          );
        }
        return cur.copyWith(
          lastActivityAt: () => now,
          livePhase: TurnLivePhase.working,
          liveStatusLabel: () => traj.statusText,
        );
      }

      if (targetSid != null) {
        _updateSessionState(targetSid, applyTraj);
      } else if (foregroundPending) {
        state = applyTraj(state);
      } else {
        for (final bgSid in broadcastBgIds) {
          _updateSessionState(bgSid, applyTraj);
        }
      }
    }
  }

  void _recordLiveRetry(TurnRetryInfo retry, {String? sessionId}) {
    if (!ref.mounted) return;
    if (sessionId != null) {
      final target = _sessionStateOf(sessionId);
      if (target == null || !target.isSending) return;
      _updateSessionState(sessionId, (cur) {
        final safeRaw = ConversationExport.redactSecrets(retry.rawMessage);
        final nextEvents = _appendTurnEvent(
          cur.turnEvents,
          TurnActivityLogEntry(
            timestamp: retry.timestamp,
            label: retry.summary,
            detail: safeRaw,
            isWarning: true,
          ),
        );
        return cur.copyWith(
          livePhase: TurnLivePhase.retrying,
          activeRetry: () => retry,
          retryCount: cur.retryCount + 1,
          lastActivityAt: () => retry.timestamp,
          liveTokensPerSecond: () => null,
          turnEvents: nextEvents,
        );
      });
      return;
    }

    if (!state.isSending) return;
    final safeRaw = ConversationExport.redactSecrets(retry.rawMessage);
    final nextEvents = _appendTurnEvent(
      state.turnEvents,
      TurnActivityLogEntry(
        timestamp: retry.timestamp,
        label: retry.summary,
        detail: safeRaw,
        isWarning: true,
      ),
    );
    state = state.copyWith(
      livePhase: TurnLivePhase.retrying,
      activeRetry: () => retry,
      retryCount: state.retryCount + 1,
      lastActivityAt: () => retry.timestamp,
      liveTokensPerSecond: () => null,
      turnEvents: nextEvents,
    );
  }

  static List<TurnActivityLogEntry> _appendTurnEvent(
    List<TurnActivityLogEntry> current,
    TurnActivityLogEntry entry,
  ) {
    final next = [...current, entry];
    if (next.length > _maxTurnEvents) {
      next.removeRange(0, next.length - _maxTurnEvents);
    }
    return next;
  }

  void _onPermissionRequest(PendingPermission pending) {
    if (!ref.mounted) {
      pending.cancel();
      return;
    }
    final reqSid = pending.request.sessionId;
    final target = _sessionStateOf(reqSid);
    if (target == null) {
      // Fail closed immediately instead of leaving `agy acp` permanently deadlocked
      // waiting on an orphaned permission Completer.
      pending.cancel();
      return;
    }

    final settings = ref.read(settingsProvider);
    final perm =
        target.sessionToolPermission ??
        _sessionPermissions[reqSid] ??
        settings.toolPermission;
    final mode =
        target.sessionAgentMode ?? _sessionModes[reqSid] ?? settings.agentMode;
    final autoChat =
        target.allowAllForSession || _allowAllSessions.contains(reqSid);

    var shouldAutoAllow = perm == AgyToolPermission.alwaysProceed || autoChat;

    if (!shouldAutoAllow &&
        perm != AgyToolPermission.strict &&
        (mode == AgyAgentMode.acceptEdits || mode == AgyAgentMode.auto)) {
      final kind = pending.request.toolCall.kind;
      if (kind == AcpToolKind.read || kind == AcpToolKind.search) {
        shouldAutoAllow = true;
      } else if (kind == AcpToolKind.edit) {
        if (settings.allowNonWorkspaceAccess) {
          shouldAutoAllow = true;
        } else {
          shouldAutoAllow = isToolWithinWorkspace(
            pending.request.toolCall,
            target.sessionCwd,
            target.additionalDirectories,
          );
        }
      }
    }

    if (shouldAutoAllow) {
      final allow = pending.request.options
          .where((o) => o.kind.isAllow)
          .firstOrNull;
      if (allow != null) {
        pending.select(allow.optionId);
        return;
      }
    }

    final now = DateTime.now();
    final tc = pending.request.toolCall;
    final toolLabel = formatNativeToolLiveStatus(
      tc,
      workspaceCwd: target.sessionCwd,
    );

    _updateSessionState(
      reqSid,
      (cur) => cur.copyWith(
        transcript: cur.transcript.setToolCallStatus(
          tc.toolCallId,
          AcpToolStatus.paused,
          fallbackTool: tc,
          now: now,
        ),
        pendingPermissions: [...cur.pendingPermissions, pending],
        lastActivityAt: cur.isSending ? () => now : null,
        liveTokensPerSecond: () => null,
        turnEvents: _appendTurnEvent(
          cur.turnEvents,
          TurnActivityLogEntry(
            timestamp: now,
            label: '等待确认：$toolLabel',
            isWarning: true,
          ),
        ),
      ),
    );
    if (state.sessionId == reqSid) _stopSpeedDecayTimer();

    if (_isAppBackgrounded && settings.notifyOnApproval) {
      unawaited(
        ref.read(systemToolsProvider.notifier).notifyTurnEvent(
          title: '等待你的审批确认',
          body: toolLabel.isNotEmpty
              ? toolLabel
              : 'Antigravity 请求执行一项工具操作',
          urgent: true,
        ),
      );
    }
  }

  static bool isToolWithinWorkspace(
    AcpToolCall tc,
    String? workspaceCwd,
    List<String> additionalDirs,
  ) {
    final normCwd = (workspaceCwd != null && workspaceCwd.trim().isNotEmpty)
        ? normalizeWorkspacePath(workspaceCwd)
        : null;
    final roots = <String>[
      ?normCwd,
      for (final d in additionalDirs)
        if (d.trim().isNotEmpty) normalizeWorkspacePath(d),
    ];
    if (roots.isEmpty) return false;
    final paths = <String>[
      for (final loc in tc.locations)
        if (loc.path.trim().isNotEmpty) loc.path.trim(),
      for (final diff in tc.effectiveDiffs)
        if (diff.path.trim().isNotEmpty) diff.path.trim(),
    ];
    // Fail closed when an edit tool supplies no concrete target paths.
    if (paths.isEmpty) return false;
    for (final raw in paths) {
      if (raw.contains('\u0000')) return false;
      final clean = raw.replaceAll('\\', '/');
      if (clean.startsWith('~')) return false;
      final rawSegments = clean.split('/');
      if (rawSegments.any((seg) => seg == '..')) return false;

      final String candidate;
      if (clean.startsWith('/')) {
        candidate = clean;
      } else {
        if (normCwd == null || !normCwd.startsWith('/')) return false;
        candidate = normCwd == '/' ? '/$clean' : '$normCwd/$clean';
      }
      final collapsedSegments = <String>[
        for (final seg in candidate.split('/'))
          if (seg.isNotEmpty && seg != '.') seg,
      ];
      final norm = normalizeWorkspacePath('/${collapsedSegments.join('/')}');
      if (norm.split('/').any((seg) => seg == '..')) return false;
      final inside = roots.any(
        (r) => r == '/' ? norm.startsWith('/') : (norm == r || norm.startsWith('$r/')),
      );
      if (!inside) return false;
    }
    return true;
  }
}

final chatProvider = NotifierProvider<ChatController, ChatState>(
  ChatController.new,
);

/// Stable provider emitting the set of currently running session IDs ONLY when
/// membership actually changes — preventing hidden drawer rebuilds on every token.
final runningSessionIdsProvider = Provider<Set<String>>((ref) {
  final fgBusyId = ref.watch(
    chatProvider.select((c) => c.isBusy ? c.sessionId : null),
  );
  final bgIds = ref.watch(
    chatProvider.select((c) => c.backgroundRunningIds),
  );
  return {
    ?fgBusyId,
    ...bgIds,
  };
});

/// One-shot scroll target request so Trajectory / SessionDetail pages can jump
/// [ChatScreen] directly to a specific transcript item ID.
class ChatScrollTargetController extends Notifier<String?> {
  @override
  String? build() => null;

  void jumpTo(String itemId) {
    if (itemId.isEmpty) return;
    state = itemId;
  }

  void clear() {
    state = null;
  }
}

final chatScrollTargetProvider =
    NotifierProvider<ChatScrollTargetController, String?>(
      ChatScrollTargetController.new,
    );
