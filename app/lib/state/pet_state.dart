import 'dart:async';

import 'package:acp_client/acp_client.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../ui/chat/tool_format.dart';
import 'chat_state.dart';
import 'connection_state.dart';
import 'hosts_state.dart';
import 'live_activity_state.dart';
import 'phone_state.dart';
import 'runtime_state.dart';
import 'sessions_state.dart';
import 'workspaces_state.dart';

/// All 12 animated actions present in the v13 dual-form 极其喵 pixel atlas
/// (`504×864`, 7 columns × 12 rows of `72×72` nearest-neighbor frames).
enum PetMood {
  idle(
    'idle',
    '待命',
    atlasRow: 0,
    frameMs: 175,
    frameSequence: [0, 1, 2, 0, 1, 2, 0, 1, 2, 3, 4, 5],
    defaultBubble: '随时待命，有什么要帮忙的吗？',
  ),
  walk(
    'walk',
    '巡逻漫步',
    atlasRow: 1,
    frameMs: 145,
    frameSequence: [0, 1, 2, 3],
    defaultBubble: '哒哒哒~ 散个步活动一下~',
  ),
  thinking(
    'thinking',
    '思考中',
    atlasRow: 2,
    frameMs: 165,
    frameSequence: [0, 1, 2, 3, 4, 0, 1, 2, 3, 4, 5],
    defaultBubble: '唔…让我认真推演一下方案…',
  ),
  working(
    'working',
    '执行工具中',
    atlasRow: 3,
    frameMs: 130,
    frameSequence: [
      0, 1, 0, 1, 0, 1, 2, 0, 1, 0, 1,
      3, 4, 3, 4, 3, 4, 0, 1, 0, 1, 2, 0, 1,
      5, 6, 5, 6, 5, 6, 5, 0, 1,
    ],
    defaultBubble: '噼里啪啦~ 认真敲代码中…',
  ),
  happy(
    'happy',
    '已完成',
    atlasRow: 4,
    frameMs: 115,
    frameSequence: [0, 1, 2, 3, 4, 5],
    defaultBubble: '耶！任务圆满完成啦 ✨',
  ),
  waitingApproval(
    'waitingApproval',
    '等你确认',
    atlasRow: 5,
    frameMs: 150,
    frameSequence: [0, 1, 2, 3, 4, 5],
    defaultBubble: '主人~ 这里需要你确认一下哦！',
  ),
  conducting(
    'conducting',
    '指挥子代理',
    atlasRow: 6,
    frameMs: 135,
    frameSequence: [0, 1, 2, 3, 4, 5],
    defaultBubble: '子代理小队，各就各位出发！',
  ),
  compacting(
    'compacting',
    '整理上下文',
    atlasRow: 7,
    frameMs: 135,
    frameSequence: [0, 1, 2, 3, 4, 5],
    defaultBubble: '刷刷刷~ 原地扫干净上下文~',
  ),
  error(
    'error',
    '遇到异常',
    atlasRow: 8,
    frameMs: 155,
    frameSequence: [0, 1, 2, 3, 4, 5],
    defaultBubble: '呜哇…好像撞到奇怪的报错了…',
  ),
  sleeping(
    'sleeping',
    '休眠中',
    atlasRow: 9,
    frameMs: 260,
    frameSequence: [0, 1, 2, 3, 4, 5],
    defaultBubble: '呼噜呼噜… 脸贴在小星枕上真舒服 Zzz…',
  ),
  drag(
    'drag',
    '被拎起',
    atlasRow: 10,
    frameMs: 145,
    frameSequence: [0, 1, 2, 3, 4, 0, 1, 2, 3, 4, 0, 1, 2, 3, 4, 5],
    defaultBubble: '呀！别拎人家后颈啦~ 轻点放下来！',
  ),
  pout(
    'pout',
    '委屈嘟嘴',
    atlasRow: 11,
    frameMs: 165,
    frameSequence: [0, 1, 2, 3, 4, 5],
    defaultBubble: '呜呜…别一直戳我嘛，好委屈',
  );

  const PetMood(
    this.wire,
    this.label, {
    required this.atlasRow,
    required this.frameMs,
    required this.frameSequence,
    required this.defaultBubble,
  });

  final String wire;
  final String label;
  final int atlasRow;
  final int frameMs;
  final List<int> frameSequence;
  final String defaultBubble;

  /// Active agent execution states (preempt idle autonomy and pout; trigger
  /// celebratory [happy] when they settle cleanly to [idle]).
  bool get isAgentBusyMood =>
      this == PetMood.thinking ||
      this == PetMood.working ||
      this == PetMood.conducting ||
      this == PetMood.compacting;

  /// Urgent live agent states that immediately preempt transient user `pout`
  /// and autonomous `walk`/`sleeping`.
  bool get isUrgentAgentMood =>
      isAgentBusyMood ||
      this == PetMood.waitingApproval ||
      this == PetMood.error;

  /// Transient physical/user-gesture moods layered on top of the live base mood.
  bool get isTransientUserMood => this == PetMood.drag || this == PetMood.pout;

  static PetMood fromWire(String? raw) {
    final clean = raw?.trim() ?? '';
    switch (clean) {
      case 'typing':
        return PetMood.working;
      case 'notification':
        return PetMood.waitingApproval;
    }
    for (final m in PetMood.values) {
      if (m.wire == clean) return m;
    }
    return PetMood.idle;
  }
}

/// Returns `true` when the ACP thinking / reasoning effort value represents
/// High / XHigh / Max thinking (used when [PetSettingsState.enablePrismMode]
/// is explicitly enabled by the user).
bool isHighThinkingEffort(String? raw) {
  final id = raw?.trim().toLowerCase() ?? '';
  return id == 'high' ||
      id == 'xhigh' ||
      id == 'extra_high' ||
      id == 'extra-high' ||
      id == 'extra' ||
      id == 'max' ||
      id == 'maximum';
}

class PetSettingsState {
  static const double defaultPerchPosition = 0.25;

  const PetSettingsState({
    this.showInApp = true,
    this.showSystemOverlay = false,
    this.onlyOutsideApp = true,
    this.enablePrismMode = false,
    this.petSizeDp = 54,
    this.perchPosition = defaultPerchPosition,
    this.canDrawOverlays = false,
    this.canUseAccessibilityOverlay = false,
    this.permissionMode = 'none',
    this.showing = false,
    this.pendingPrefillText,
  });

  final bool showInApp;
  final bool showSystemOverlay;
  final bool onlyOutsideApp;

  /// Whether High/Max thinking effort automatically switches 极其喵 to
  /// the colorful Prism form. Defaults to `false` (always stays in Normal form
  /// unless the user explicitly turns this switch on).
  final bool enablePrismMode;

  /// Preferred pet display size in logical dp (supported presets: 54 / 68 / 84).
  final int petSizeDp;

  /// Horizontal position along the active chat perch (0.0 left … 1.0 right).
  /// Defaults to `0.25` (left quarter, clear of right-side jump-to-bottom pill),
  ///.
  final double perchPosition;

  final bool canDrawOverlays;
  final bool canUseAccessibilityOverlay;

  /// `'overlay'` | `'accessibility'` | `'none'`
  final String permissionMode;
  final bool showing;
  final String? pendingPrefillText;

  bool get hasAnyOverlayPermission =>
      canDrawOverlays || canUseAccessibilityOverlay;

  PetSettingsState copyWith({
    bool? showInApp,
    bool? showSystemOverlay,
    bool? onlyOutsideApp,
    bool? enablePrismMode,
    int? petSizeDp,
    double? perchPosition,
    bool? canDrawOverlays,
    bool? canUseAccessibilityOverlay,
    String? permissionMode,
    bool? showing,
    String? Function()? pendingPrefillText,
  }) => PetSettingsState(
    showInApp: showInApp ?? this.showInApp,
    showSystemOverlay: showSystemOverlay ?? this.showSystemOverlay,
    onlyOutsideApp: onlyOutsideApp ?? this.onlyOutsideApp,
    enablePrismMode: enablePrismMode ?? this.enablePrismMode,
    petSizeDp: petSizeDp ?? this.petSizeDp,
    perchPosition: perchPosition ?? this.perchPosition,
    canDrawOverlays: canDrawOverlays ?? this.canDrawOverlays,
    canUseAccessibilityOverlay:
        canUseAccessibilityOverlay ?? this.canUseAccessibilityOverlay,
    permissionMode: permissionMode ?? this.permissionMode,
    showing: showing ?? this.showing,
    pendingPrefillText: pendingPrefillText != null
        ? pendingPrefillText()
        : this.pendingPrefillText,
  );
}

class PetController extends Notifier<PetSettingsState> {
  static const _channel = MethodChannel('agy/pet');
  static const _kInApp = 'agy.pet.inApp';
  static const _kOverlay = 'agy.pet.overlay';
  static const _kOnlyOutside = 'agy.pet.onlyOutsideApp';
  static const _kEnablePrism = 'agy.pet.enablePrismMode';
  static const _kSizeDp = 'agy.pet.sizeDp';
  static const _kPerchPos = 'agy.pet.perchPosition';

  @override
  PetSettingsState build() {
    _channel.setMethodCallHandler(_handleNativeCall);
    ref.onDispose(() {
      _channel.setMethodCallHandler(null);
    });
    unawaited(_load());
    return const PetSettingsState();
  }

  /// Exposed for unit testing native → Dart callbacks from the floating ask bar.
  Future<Object?> handleNativeCallForTest(MethodCall call) =>
      _handleNativeCall(call);

  Future<Object?> _handleNativeCall(MethodCall call) async {
    if (!ref.mounted) return null;
    final args = call.arguments is Map ? call.arguments as Map : const {};
    switch (call.method) {
      case 'askTarget':
        return _buildAskTarget();
      case 'askSend':
        return _handleAskSend(args);
      case 'askStop':
        await ref.read(chatProvider.notifier).cancel();
        return true;
      case 'resolvePhoneApproval':
        final id = args['id'] as String? ?? '';
        final approved = args['approved'] == true;
        if (id.isNotEmpty) {
          await ref
              .read(phoneControlProvider.notifier)
              .resolveApproval(id, approved: approved);
        }
        return true;
      case 'overlayHiddenByUser':
        state = state.copyWith(showSystemOverlay: false, showing: false);
        final prefs = await SharedPreferences.getInstance();
        await prefs.setBool(_kOverlay, false);
        return true;
      case 'statusChanged':
        if (args.isNotEmpty) _applyNativeStatus(args);
        return true;
      case 'prefillComposer':
        final text = (args['text'] as String?)?.trim() ?? '';
        if (text.isNotEmpty) {
          state = state.copyWith(pendingPrefillText: () => text);
        }
        return true;
      default:
        return null;
    }
  }

  Map<String, Object?> _buildAskTarget() {
    final conn = ref.read(activeConnectionProvider).value;
    final chat = ref.read(chatProvider);
    final sessions = ref.read(sessionsProvider);
    final hosts = ref.read(hostsProvider);
    final ws = ref.read(selectedWorkspaceProvider);
    final hostLabel = hosts.activeLabel();
    final wsLabel = ws?.title.trim().isNotEmpty == true
        ? ws!.title.trim()
        : hostLabel;

    String? currentLine;
    if (chat.sessionId != null && chat.sessionId!.isNotEmpty) {
      final info = sessions.currentSession;
      final title = chat.transcript.title?.trim().isNotEmpty == true
          ? chat.transcript.title!.trim()
          : (info != null ? sessions.displayTitle(info) : '当前对话');
      final shortTitle = title.length > 20 ? '${title.substring(0, 20)}…' : title;
      currentLine = '$shortTitle · $hostLabel';
    }

    final recent = <Map<String, Object?>>[];
    for (final item in chat.transcript.items.reversed) {
      if (recent.length >= 2) break;
      if (item is AssistantTranscriptItem && item.text.trim().isNotEmpty) {
        final clean = item.text.replaceAll(RegExp(r'\s+'), ' ').trim();
        recent.insert(0, {
          'role': 'assistant',
          'text': clean.length > 140 ? '${clean.substring(0, 140)}…' : clean,
        });
      } else if (item is UserTranscriptItem && item.text.trim().isNotEmpty) {
        final clean = item.text.replaceAll(RegExp(r'\s+'), ' ').trim();
        recent.insert(0, {
          'role': 'user',
          'text': clean.length > 120 ? '${clean.substring(0, 120)}…' : clean,
        });
      }
    }

    final phone = ref.read(phoneControlProvider);
    final hasPendingApproval =
        chat.pendingPermissions.isNotEmpty || phone.pendingApprovals.isNotEmpty;
    String? statusText;
    if (chat.isBusy || hasPendingApproval) {
      final lastItem = chat.transcript.items.isNotEmpty
          ? chat.transcript.items.last
          : null;
      final assistant = lastItem is AssistantTranscriptItem ? lastItem : null;
      final activeTools = assistant != null
          ? assistant.toolCalls.where((t) => t.status.isActive).toList()
          : const <AcpToolCall>[];
      final activePlan = chat.transcript.plan
          .where((p) => p.isInProgress)
          .firstOrNull;
      final pendingApprovalLabel = chat.pendingPermissions.isNotEmpty
          ? formatNativeToolLiveStatus(
              chat.pendingPermissions.first.request.toolCall,
              workspaceCwd: chat.sessionCwd,
            )
          : (phone.pendingApprovals.isNotEmpty
                ? phone.pendingApprovals.first.summary
                : null);
      final nativeStatus = resolveNativeHeaderStatus(
        phase: chat.livePhase,
        activeToolStatus: activeTools.isNotEmpty
            ? formatNativeToolLiveStatus(
                activeTools.last,
                workspaceCwd: chat.sessionCwd,
              )
            : null,
        nativeStatusLabel: chat.liveStatusLabel,
        activePlanLabel: activePlan?.content,
        liveThoughtHeadline: chat.livePhase == TurnLivePhase.thinking
            ? latestAssistantThoughtHeadline(assistant)
            : null,
        activeRetry: chat.activeRetry,
        isStopping: chat.isStopping,
        hasPendingApproval: hasPendingApproval,
        pendingApprovalLabel: pendingApprovalLabel,
        activeToolCount: activeTools.length,
      );
      statusText = hasPendingApproval
          ? '$nativeStatus（请返回 AGY Go 确认）'
          : '$nativeStatus（可点「新对话」并发提问或点停止）';
    } else if (chat.backgroundPendingPermissionIds.isNotEmpty) {
      statusText =
          '后台有 ${chat.backgroundPendingPermissionIds.length} 个对话等你确认';
    } else if (chat.backgroundRunningIds.isNotEmpty) {
      final firstSummary =
          chat.backgroundSummaries[chat.backgroundRunningIds.first];
      if (chat.backgroundRunningIds.length == 1 &&
          firstSummary?.activeToolLabel != null &&
          firstSummary!.activeToolLabel!.trim().isNotEmpty) {
        statusText = '后台运行中 · ${firstSummary.activeToolLabel!.trim()}';
      } else {
        statusText = '后台 ${chat.backgroundRunningIds.length} 个对话运行中';
      }
    }

    return {
      if (chat.sessionId != null && currentLine != null)
        'current': {'sessionId': chat.sessionId, 'line': currentLine},
      'fresh': {'line': '新对话 · $wsLabel'},
      if (conn == null) 'problem': '引擎未连接，请先打开 AGY Go 启动本机引擎或连接主机',
      'isBusy': chat.isBusy,
      'statusText': ?statusText,
      'recent': recent,
    };
  }

  Future<Map<String, Object?>> _handleAskSend(Map<dynamic, dynamic> args) async {
    final text = (args['text'] as String?)?.trim() ?? '';
    final fresh = args['fresh'] == true;
    if (text.isEmpty) return {'problem': '请输入提问内容'};
    final conn = ref.read(activeConnectionProvider).value;
    if (conn == null) {
      return {'problem': '引擎未连接，请先启动本机引擎或连接主机'};
    }
    try {
      final chatCtrl = ref.read(chatProvider.notifier);
      if (fresh) {
        // Parks any running foreground turn cleanly in background without interrupting it!
        chatCtrl.startNewChat();
      }
      unawaited(chatCtrl.send(text));
      return {'sent': true};
    } catch (e) {
      return {'problem': '发送失败：$e'};
    }
  }

  void setPendingPrefill(String text) {
    final trimmed = text.trim();
    if (trimmed.isEmpty) return;
    state = state.copyWith(pendingPrefillText: () => trimmed);
  }

  void clearPendingPrefill() {
    if (state.pendingPrefillText != null) {
      state = state.copyWith(pendingPrefillText: () => null);
    }
  }

  Future<void> _load() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final inApp = prefs.getBool(_kInApp) ?? true;
      final overlay = prefs.getBool(_kOverlay) ?? false;
      final onlyOutside = prefs.getBool(_kOnlyOutside) ?? true;
      // Default OFF per user preference: Prism colorful form only activates
      // when explicitly enabled by the user.
      final enablePrism = prefs.getBool(_kEnablePrism) ?? false;
      final sizeDp = (prefs.getInt(_kSizeDp) ?? 54).clamp(48, 112);
      final perchPos =
          (prefs.getDouble(_kPerchPos) ?? PetSettingsState.defaultPerchPosition)
              .clamp(0.05, 0.95);
      final status = await _fetchNativeStatus();
      final pendingPrefill = await _takePendingPrefill();
      if (!ref.mounted) return;
      final canDraw = status?['canDrawOverlays'] == true;
      final canA11y = status?['canUseAccessibilityOverlay'] == true;
      final mode = (status?['permissionMode'] as String?) ??
          (canDraw ? 'overlay' : (canA11y ? 'accessibility' : 'none'));
      final hasPerm = canDraw || canA11y;
      state = PetSettingsState(
        showInApp: inApp,
        showSystemOverlay: overlay && hasPerm,
        onlyOutsideApp: onlyOutside,
        enablePrismMode: enablePrism,
        petSizeDp: sizeDp,
        perchPosition: perchPos,
        canDrawOverlays: canDraw,
        canUseAccessibilityOverlay: canA11y,
        permissionMode: mode,
        showing: status?['showing'] == true,
        pendingPrefillText: pendingPrefill,
      );
      if (overlay && hasPerm) {
        await _syncOverlayVisible(
          true,
          ref.read(petActionProvider).overlayBaseMood,
          onlyOutsideApp: onlyOutside,
          isPrism: ref.read(petPrismModeProvider),
          sizeDp: sizeDp,
        );
      }
    } catch (_) {}
  }

  Future<void> refreshPermission() async {
    final status = await _fetchNativeStatus();
    if (!ref.mounted || status == null) return;
    _applyNativeStatus(status);
  }

  Future<void> setShowInApp(bool enabled) async {
    state = state.copyWith(showInApp: enabled);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_kInApp, enabled);
  }

  Future<void> setPerchPosition(double fraction) async {
    final clamped = fraction.clamp(0.05, 0.95);
    if ((state.perchPosition - clamped).abs() < 0.002) return;
    state = state.copyWith(perchPosition: clamped);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setDouble(_kPerchPos, clamped);
  }

  Future<void> setEnablePrismMode(bool enabled) async {
    state = state.copyWith(enablePrismMode: enabled);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_kEnablePrism, enabled);
    if (state.showSystemOverlay) {
      await pushMoodToOverlay(
        ref.read(petActionProvider).overlayBaseMood,
        isPrism: ref.read(petPrismModeProvider),
        sizeDp: state.petSizeDp,
      );
    }
  }

  Future<void> setPetSizeDp(int sizeDp) async {
    final clamped = sizeDp.clamp(48, 112);
    state = state.copyWith(petSizeDp: clamped);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt(_kSizeDp, clamped);
    if (state.showSystemOverlay) {
      await pushMoodToOverlay(
        ref.read(petActionProvider).overlayBaseMood,
        isPrism: ref.read(petPrismModeProvider),
        sizeDp: clamped,
      );
    }
  }

  Future<void> setOnlyOutsideApp(bool onlyOutside) async {
    state = state.copyWith(onlyOutsideApp: onlyOutside);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_kOnlyOutside, onlyOutside);
    try {
      final raw = await _channel.invokeMethod<Map<Object?, Object?>>(
        'setOnlyOutsideApp',
        {'onlyOutsideApp': onlyOutside},
      );
      if (raw != null && ref.mounted) _applyNativeStatus(raw);
    } on MissingPluginException {
      // Non-Android environment.
    } catch (_) {}
  }

  Future<bool> setShowSystemOverlay(bool enabled) async {
    if (enabled) {
      final status = await _fetchNativeStatus();
      final hasPerm = status != null
          ? (status['canDrawOverlays'] == true ||
                status['canUseAccessibilityOverlay'] == true)
          : await _checkPermission();
      if (!hasPerm) {
        await requestOverlayPermission();
        return false;
      }
    }
    final ok = await _syncOverlayVisible(
      enabled,
      ref.read(petActionProvider).overlayBaseMood,
      onlyOutsideApp: state.onlyOutsideApp,
      isPrism: ref.read(petPrismModeProvider),
      sizeDp: state.petSizeDp,
    );
    final latest = await _fetchNativeStatus();
    if (!ref.mounted) return ok;
    state = state.copyWith(
      showSystemOverlay: enabled ? ok : false,
      canDrawOverlays: latest?['canDrawOverlays'] == true || state.canDrawOverlays,
      canUseAccessibilityOverlay:
          latest?['canUseAccessibilityOverlay'] == true,
      permissionMode:
          (latest?['permissionMode'] as String?) ?? state.permissionMode,
      showing: latest?['showing'] == true,
    );
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_kOverlay, state.showSystemOverlay);
    return ok;
  }

  Future<bool> openFloatingAskBar({bool fresh = false}) async {
    try {
      return await _channel.invokeMethod<bool>('openAskBar', {'fresh': fresh}) ??
          false;
    } on MissingPluginException {
      return false;
    } catch (_) {
      return false;
    }
  }

  Future<void> requestOverlayPermission() async {
    try {
      await _channel.invokeMethod<void>('requestOverlayPermission');
    } on MissingPluginException {
      // Non-Android environment.
    }
  }

  Future<void> openAppDetails() async {
    try {
      await _channel.invokeMethod<void>('openAppDetails');
    } on MissingPluginException {
      // Non-Android environment.
    }
  }

  Future<void> pushMoodToOverlay(
    PetMood mood, {
    bool? isPrism,
    int? sizeDp,
  }) async {
    if (!state.showSystemOverlay) return;
    try {
      await _channel.invokeMethod<void>('setPetMood', {
        'mood': mood.wire,
        'isPrism': isPrism ?? ref.read(petPrismModeProvider),
        'sizeDp': sizeDp ?? state.petSizeDp,
      });
    } on MissingPluginException {
      // Non-Android environment.
    } catch (_) {}
  }

  Future<void> pushOverlayState({
    required PetMood mood,
    bool? isPrism,
    int? sizeDp,
    PhoneApprovalPrompt? approval,
    ({String id, String title, String body})? replyBubble,
  }) async {
    if (!state.showSystemOverlay) return;
    try {
      await _channel.invokeMethod<void>('pushOverlayState', {
        'mood': mood.wire,
        'isPrism': isPrism ?? ref.read(petPrismModeProvider),
        'sizeDp': sizeDp ?? state.petSizeDp,
        if (approval != null)
          'approval': {
            'id': approval.id,
            'tool': approval.tool,
            'summary': approval.summary,
            'highRisk': approval.isHighRisk,
          },
        if (replyBubble != null)
          'replyBubble': {
            'id': replyBubble.id,
            'title': replyBubble.title,
            'body': replyBubble.body,
          },
      });
    } on MissingPluginException {
      // Non-Android environment.
    } catch (_) {}
  }

  void _applyNativeStatus(Map<dynamic, dynamic> raw) {
    final canDraw = raw['canDrawOverlays'] == true;
    final canA11y = raw['canUseAccessibilityOverlay'] == true;
    final mode = (raw['permissionMode'] as String?) ??
        (canDraw ? 'overlay' : (canA11y ? 'accessibility' : 'none'));
    state = state.copyWith(
      canDrawOverlays: canDraw,
      canUseAccessibilityOverlay: canA11y,
      permissionMode: mode,
      showing: raw['showing'] == true,
      onlyOutsideApp: raw['onlyOutsideApp'] is bool
          ? raw['onlyOutsideApp'] as bool
          : state.onlyOutsideApp,
    );
  }

  Future<Map<Object?, Object?>?> _fetchNativeStatus() async {
    try {
      return await _channel.invokeMethod<Map<Object?, Object?>>('getStatus');
    } on MissingPluginException {
      return null;
    } catch (_) {
      return null;
    }
  }

  Future<String?> _takePendingPrefill() async {
    try {
      final raw = await _channel.invokeMethod<String>('takePendingPrefill');
      return raw?.trim().isNotEmpty == true ? raw!.trim() : null;
    } on MissingPluginException {
      return null;
    } catch (_) {
      return null;
    }
  }

  Future<bool> _checkPermission() async {
    try {
      return await _channel.invokeMethod<bool>('canDrawOverlays') ?? false;
    } on MissingPluginException {
      return false;
    }
  }

  Future<bool> _syncOverlayVisible(
    bool visible,
    PetMood mood, {
    required bool onlyOutsideApp,
    required bool isPrism,
    required int sizeDp,
  }) async {
    try {
      return await _channel.invokeMethod<bool>('setOverlayVisible', {
            'visible': visible,
            'mood': mood.wire,
            'onlyOutsideApp': onlyOutsideApp,
            'isPrism': isPrism,
            'sizeDp': sizeDp,
          }) ??
          false;
    } catch (_) {
      return false;
    }
  }
}

final petSettingsProvider = NotifierProvider<PetController, PetSettingsState>(
  PetController.new,
);

/// Whether the pet currently renders in its colorful Prism form.
/// Always `false` unless [PetSettingsState.enablePrismMode] is turned ON
/// AND the active ACP thinking effort is High / XHigh / Max.
final petPrismModeProvider = Provider<bool>((ref) {
  final enabled = ref.watch(
    petSettingsProvider.select((s) => s.enablePrismMode),
  );
  if (!enabled) return false;
  final effort = ref.watch(
    chatProvider.select((c) => c.thoughtLevelOption?.currentValue),
  );
  return isHighThinkingEffort(effort?.toString());
});

bool _textContainsCompacting(String? raw) {
  if (raw == null || raw.isEmpty) return false;
  final lower = raw.toLowerCase();
  return lower.contains('compact') ||
      raw.contains('压缩') ||
      raw.contains('整理上下文');
}

bool _textContainsConducting(String? raw) {
  if (raw == null || raw.isEmpty) return false;
  final lower = raw.toLowerCase();
  return lower.contains('subagent') ||
      lower.contains('invoke_subagent') ||
      lower.contains('manage_subagents') ||
      lower.contains('send_message') ||
      lower.contains('teamwork') ||
      raw.contains('子代理') ||
      raw.contains('派发代理');
}

bool _toolMatchesCompacting(AcpToolCall tool) =>
    _textContainsCompacting(tool.name) || _textContainsCompacting(tool.title);

bool _toolMatchesConducting(AcpToolCall tool) =>
    _textContainsConducting(tool.name) || _textContainsConducting(tool.title);

/// Pure, deterministic priority resolver mapping live AGY Go signals to the
/// underlying agent [PetMood] (before transient drag/pout/celebration layers).
///
/// Priority order:
/// 1. `waitingApproval` — any foreground, background, or phone-control approval
/// 2. Foreground `chat.isBusy`:
///    `compacting` > `conducting` > `error` (retrying) > `working` > `thinking`
/// 3. Parked background running sessions:
///    `compacting` > `conducting` > `error` (retrying) > `working` > `thinking`
/// 4. Settled error (`chat.error != null`) → `error`
/// 5. Offline & empty transcript (`!runtimeRunning && !connected`) → `sleeping`
/// 6. Settled ready (including cancelled turns) → `idle`
PetMood resolveBasePetMood({
  required ChatState chat,
  required PhoneControlState phone,
  required bool runtimeRunning,
  required bool connected,
}) {
  if (chat.hasAnyPendingPermission || phone.pendingApprovals.isNotEmpty) {
    return PetMood.waitingApproval;
  }

  if (chat.isBusy) {
    final last =
        chat.transcript.items.isNotEmpty ? chat.transcript.items.last : null;
    final activeTools = last is AssistantTranscriptItem
        ? last.toolCalls.where((t) => t.status.isActive).toList()
        : const <AcpToolCall>[];

    if (_textContainsCompacting(chat.liveStatusLabel) ||
        activeTools.any(_toolMatchesCompacting)) {
      return PetMood.compacting;
    }
    if (_textContainsConducting(chat.liveStatusLabel) ||
        activeTools.any(_toolMatchesConducting)) {
      return PetMood.conducting;
    }
    if (chat.livePhase == TurnLivePhase.retrying || chat.activeRetry != null) {
      return PetMood.error;
    }
    if (activeTools.isNotEmpty ||
        chat.livePhase == TurnLivePhase.working ||
        chat.livePhase == TurnLivePhase.responding) {
      return PetMood.working;
    }
    return PetMood.thinking;
  }

  if (chat.backgroundRunningIds.isNotEmpty) {
    final activeSummaries = chat.backgroundSummaries.values
        .where((s) => s.isBusy)
        .toList();
    if (activeSummaries.any(
      (s) =>
          _textContainsCompacting(s.liveStatusLabel) ||
          _textContainsCompacting(s.activeToolLabel),
    )) {
      return PetMood.compacting;
    }
    if (activeSummaries.any(
      (s) =>
          _textContainsConducting(s.liveStatusLabel) ||
          _textContainsConducting(s.activeToolLabel),
    )) {
      return PetMood.conducting;
    }
    if (activeSummaries.any(
      (s) =>
          s.livePhase == TurnLivePhase.retrying ||
          (s.activeRetrySummary?.trim().isNotEmpty ?? false),
    )) {
      return PetMood.error;
    }
    if (activeSummaries.any(
      (s) =>
          s.activeToolCount > 0 ||
          s.livePhase == TurnLivePhase.working ||
          s.livePhase == TurnLivePhase.responding,
    )) {
      return PetMood.working;
    }
    return PetMood.thinking;
  }

  if (chat.error != null && chat.error!.trim().isNotEmpty) {
    return PetMood.error;
  }

  if (!runtimeRunning && !connected && chat.transcript.items.isEmpty) {
    return PetMood.sleeping;
  }

  return PetMood.idle;
}

/// Reactive base companion mood driven by active approvals, compaction,
/// subagent orchestration, tool calls, streaming, retries/errors, and runtime.
final petMoodProvider = Provider<PetMood>((ref) {
  final chat = ref.watch(chatProvider);
  final phone = ref.watch(phoneControlProvider);
  final runtimeRunning = ref.watch(
    localRuntimeProvider.select((r) => r.status.isRunning),
  );
  final connected = ref.watch(
    activeConnectionProvider.select((a) => a.value != null),
  );
  return resolveBasePetMood(
    chat: chat,
    phone: phone,
    runtimeRunning: runtimeRunning,
    connected: connected,
  );
});

/// Snapshot emitted by [PetActionMachine] & [PetActionController].
///
/// Layered resolution guarantees that whenever a physical gesture (`drag`,
/// slow landing fall, 5-tap `pout`) or autonomous idle behavior (`walk`,
/// `sleeping`) is interrupted or finishes, 极其喵 ALWAYS resumes the
/// **current live underlying state** rather than a stale pre-drag snapshot.
@immutable
class PetActionState {
  const PetActionState({
    required this.baseMood,
    required this.effectiveMood,
    required this.overlayBaseMood,
    this.isDragging = false,
    this.isFalling = false,
    this.isPouting = false,
    this.isCelebrating = false,
    this.idleAutoMood,
    this.bubbleText,
    this.bubbleSeq = 0,
  });

  /// Live underlying agent mood from [petMoodProvider].
  final PetMood baseMood;

  /// Resolved visual mood rendered by the in-app pet widget.
  final PetMood effectiveMood;

  /// Resolved base mood forwarded to the Android system overlay (includes
  /// timed [PetMood.happy] turn celebration, excludes in-app drag/walk).
  final PetMood overlayBaseMood;

  final bool isDragging;
  final bool isFalling;
  final bool isPouting;
  final bool isCelebrating;
  final PetMood? idleAutoMood;
  final String? bubbleText;
  final int bubbleSeq;

  @override
  bool operator ==(Object other) =>
      other is PetActionState &&
      other.baseMood == baseMood &&
      other.effectiveMood == effectiveMood &&
      other.overlayBaseMood == overlayBaseMood &&
      other.isDragging == isDragging &&
      other.isFalling == isFalling &&
      other.isPouting == isPouting &&
      other.isCelebrating == isCelebrating &&
      other.idleAutoMood == idleAutoMood &&
      other.bubbleText == bubbleText &&
      other.bubbleSeq == bubbleSeq;

  @override
  int get hashCode => Object.hash(
    baseMood,
    effectiveMood,
    overlayBaseMood,
    isDragging,
    isFalling,
    isPouting,
    isCelebrating,
    idleAutoMood,
    bubbleText,
    bubbleSeq,
  );
}

/// Pure, clock-injectable layered state machine controlling 极其喵's
/// action transitions, timed turn-completion celebrations, rapid-poke pouts,
/// drag/fall interruptions, and autonomous idle walk/nap routines.
class PetActionMachine {
  PetActionMachine({
    DateTime Function()? clock,
    PetMood initialBaseMood = PetMood.idle,
  }) : _clock = clock ?? DateTime.now,
       _baseMood = initialBaseMood,
       _lastActivityAt = (clock ?? DateTime.now)() {
    _nextWalkAt = _lastActivityAt.add(idleWalkDelay);
  }

  static const Duration celebrationDuration = Duration(milliseconds: 4200);
  static const Duration poutDuration = Duration(milliseconds: 3800);
  static const Duration tapWindowDuration = Duration(milliseconds: 3800);
  static const int tapsToTriggerPout = 5;
  static const Duration idleWalkDelay = Duration(seconds: 12);
  static const Duration idleWalkDuration = Duration(seconds: 6);
  static const Duration idleWalkCooldown = Duration(seconds: 14);
  static const Duration idleSleepDelay = Duration(seconds: 90);

  final DateTime Function() _clock;

  PetMood _baseMood;
  bool _isDragging = false;
  bool _isFalling = false;
  DateTime? _celebrationUntil;
  DateTime? _poutUntil;
  PetMood? _idleAutoMood;
  DateTime? _idleAutoUntil;
  DateTime _lastActivityAt;
  late DateTime _nextWalkAt;
  final List<DateTime> _recentTaps = <DateTime>[];
  String? _bubbleText;
  int _bubbleSeq = 0;

  DateTime get now => _clock();

  PetActionState get state {
    _pruneExpired(now);
    return _snapshot();
  }

  /// Next timestamp at which a timed transition (`happy` expiry, `pout` expiry,
  /// idle `walk` start/stop, or idle `sleeping`) needs to fire, or `null` if none.
  DateTime? get nextWakeupAt {
    final t = now;
    _pruneExpired(t);
    DateTime? earliest;
    void consider(DateTime? candidate) {
      if (candidate == null) return;
      if (earliest == null || candidate.isBefore(earliest!)) {
        earliest = candidate;
      }
    }

    consider(_celebrationUntil);
    consider(_poutUntil);
    consider(_idleAutoUntil);

    // Schedule idle autonomy ONLY while calmly resting in idle with no active
    // drag, fall, pout, or celebration.
    if (_baseMood == PetMood.idle &&
        !_isDragging &&
        !_isFalling &&
        _poutUntil == null &&
        _celebrationUntil == null &&
        _idleAutoMood == null) {
      final sleepAt = _lastActivityAt.add(idleSleepDelay);
      if (!t.isBefore(sleepAt)) {
        consider(t);
      } else {
        consider(_nextWalkAt.isBefore(sleepAt) ? _nextWalkAt : sleepAt);
      }
    }
    return earliest;
  }

  void _touchActivity(DateTime t) {
    _lastActivityAt = t;
    _nextWalkAt = t.add(idleWalkDelay);
  }

  /// Syncs a live update from [petMoodProvider] / [chatProvider].
  ///
  /// - [turnCompletedCleanly]: pass `true` when an active busy turn just ended
  ///   with non-empty assistant output, no error, and NOT cancelled.
  /// - [wasCancelled]: pass `true` when the turn ended with
  ///   [AcpStopReason.cancelled] or user stop — guarantees NO celebratory
  ///   `happy` bounce and settles cleanly back to `idle`.
  PetActionState syncBaseMood(
    PetMood nextBaseMood, {
    bool turnCompletedCleanly = false,
    bool wasCancelled = false,
  }) {
    final t = now;
    _pruneExpired(t);
    final prevBase = _baseMood;
    _baseMood = nextBaseMood;

    if (prevBase != nextBaseMood) {
      _touchActivity(t);
    }

    // Any urgent agent mood immediately preempts pout, celebration, and idle autonomy.
    if (nextBaseMood.isUrgentAgentMood) {
      _poutUntil = null;
      _celebrationUntil = null;
      _idleAutoMood = null;
      _idleAutoUntil = null;
      if (prevBase != nextBaseMood && !_isDragging && !_isFalling) {
        if (nextBaseMood == PetMood.waitingApproval) {
          _emitBubble(PetMood.waitingApproval.defaultBubble);
        } else if (nextBaseMood == PetMood.error) {
          _emitBubble(PetMood.error.defaultBubble);
        } else if (nextBaseMood == PetMood.compacting) {
          _emitBubble(PetMood.compacting.defaultBubble);
        } else if (nextBaseMood == PetMood.conducting) {
          _emitBubble(PetMood.conducting.defaultBubble);
        }
      }
      return _snapshot();
    }

    if (nextBaseMood != PetMood.idle) {
      _idleAutoMood = null;
      _idleAutoUntil = null;
      _celebrationUntil = null;
      return _snapshot();
    }

    // Settled into PetMood.idle:
    if (wasCancelled) {
      _celebrationUntil = null;
      _idleAutoMood = null;
      _idleAutoUntil = null;
      if (prevBase.isAgentBusyMood || prevBase == PetMood.waitingApproval) {
        _emitBubble('好哒，已经停下来了~');
      }
    } else if (turnCompletedCleanly &&
        (prevBase.isAgentBusyMood || prevBase == PetMood.waitingApproval)) {
      _celebrationUntil = t.add(celebrationDuration);
      _idleAutoMood = null;
      _idleAutoUntil = null;
      _emitBubble(PetMood.happy.defaultBubble);
    }

    return _snapshot();
  }

  /// User grabs and starts dragging 极其喵.
  PetActionState beginDrag() {
    final t = now;
    _pruneExpired(t);
    _isDragging = true;
    _isFalling = false;
    _idleAutoMood = null;
    _idleAutoUntil = null;
    _touchActivity(t);
    _emitBubble(PetMood.drag.defaultBubble);
    return _snapshot();
  }

  /// User releases 极其喵 after dragging.
  ///
  /// When [startSlowFall] is `true` (lifted above perch height), she stays in
  /// [PetMood.drag] while floating gently down until [finishLanding] is called.
  /// When `false` (already at perch height), immediately resolves back to the
  /// **current live** underlying mood!
  PetActionState endDrag({required bool startSlowFall}) {
    final t = now;
    _pruneExpired(t);
    if (!_isDragging) return _snapshot();
    _isDragging = false;
    _touchActivity(t);
    if (startSlowFall) {
      _isFalling = true;
      _emitBubble('飘呀飘~ 慢慢落地啦~');
    } else {
      _isFalling = false;
      _emitBubble('稳稳落地啦~ ✨');
    }
    return _snapshot();
  }

  /// Called when the slow-fall physics reaches perch height (or is cancelled).
  /// Clears Layer 1 (`drag`) and immediately reveals the **current live**
  /// underlying mood (which may have updated while she was mid-air!).
  PetActionState finishLanding() {
    final t = now;
    _pruneExpired(t);
    if (!_isDragging && !_isFalling) return _snapshot();
    _isDragging = false;
    _isFalling = false;
    _touchActivity(t);
    _emitBubble('稳稳落地啦~ ✨');
    return _snapshot();
  }

  /// Immediately aborts any transient drag/fall/pout (e.g. layout resize,
  /// gesture cancel, or app lifecycle pause) and restores the live mood.
  PetActionState cancelTransient() {
    final t = now;
    _pruneExpired(t);
    _isDragging = false;
    _isFalling = false;
    _poutUntil = null;
    _recentTaps.clear();
    _touchActivity(t);
    return _snapshot();
  }

  /// Records a single user tap/poke on 极其喵.
  /// - Wakes her from autonomous `walk` / `sleeping`.
  /// - 5 rapid taps within [tapWindowDuration] triggers [PetMood.pout] for
  ///   [poutDuration] (unless an urgent agent mood is active).
  PetActionState recordTap() {
    final t = now;
    _pruneExpired(t);
    _touchActivity(t);

    final wasAutoSleeping = _idleAutoMood == PetMood.sleeping;
    if (_idleAutoMood != null) {
      _idleAutoMood = null;
      _idleAutoUntil = null;
    }

    _recentTaps.removeWhere((ts) => t.difference(ts) > tapWindowDuration);
    _recentTaps.add(t);

    if (_recentTaps.length >= tapsToTriggerPout) {
      _recentTaps.clear();
      if (!_baseMood.isUrgentAgentMood && !_isDragging && !_isFalling) {
        _poutUntil = t.add(poutDuration);
        _celebrationUntil = null;
        _emitBubble(PetMood.pout.defaultBubble);
      } else {
        _emitBubble('别戳啦~ 人家还在忙正事呢！');
      }
      return _snapshot();
    }

    if (wasAutoSleeping) {
      _emitBubble('唔…醒啦！有什么要帮忙的吗？');
    } else if (_recentTaps.length >= 3 && !_baseMood.isUrgentAgentMood) {
      _emitBubble('再一直戳我就要委屈给你看啦！');
    }
    return _snapshot();
  }

  /// Advances timers (`celebration`, `pout`, autonomous idle `walk` / `sleeping`).
  PetActionState tick() {
    final t = now;
    _pruneExpired(t);

    if (_baseMood == PetMood.idle &&
        !_isDragging &&
        !_isFalling &&
        _poutUntil == null &&
        _celebrationUntil == null) {
      final elapsed = t.difference(_lastActivityAt);
      if (elapsed >= idleSleepDelay) {
        if (_idleAutoMood != PetMood.sleeping) {
          _idleAutoMood = PetMood.sleeping;
          _idleAutoUntil = null;
        }
      } else if (_idleAutoMood == null && !t.isBefore(_nextWalkAt)) {
        _idleAutoMood = PetMood.walk;
        _idleAutoUntil = t.add(idleWalkDuration);
      }
    }

    return _snapshot();
  }

  void _pruneExpired(DateTime t) {
    if (_celebrationUntil != null && !t.isBefore(_celebrationUntil!)) {
      _celebrationUntil = null;
      _nextWalkAt = t.add(idleWalkDelay);
    }
    if (_poutUntil != null && !t.isBefore(_poutUntil!)) {
      _poutUntil = null;
      _nextWalkAt = t.add(idleWalkDelay);
    }
    if (_idleAutoUntil != null && !t.isBefore(_idleAutoUntil!)) {
      _idleAutoMood = null;
      _idleAutoUntil = null;
      _nextWalkAt = t.add(idleWalkCooldown);
    }
  }

  void _emitBubble(String text) {
    _bubbleText = text;
    _bubbleSeq++;
  }

  PetActionState _snapshot() {
    final celebrating = _celebrationUntil != null && _baseMood == PetMood.idle;
    final pouting = _poutUntil != null && !_baseMood.isUrgentAgentMood;

    // Overlay base mood: includes timed celebration, excludes in-app drag/walk/pout.
    final overlayMood = celebrating ? PetMood.happy : _baseMood;

    // Effective in-app visual mood (strict 4-layer resolution):
    final PetMood effective;
    if (_isDragging || _isFalling) {
      effective = PetMood.drag;
    } else if (_baseMood.isUrgentAgentMood) {
      effective = _baseMood;
    } else if (pouting) {
      effective = PetMood.pout;
    } else if (celebrating) {
      effective = PetMood.happy;
    } else if (_baseMood != PetMood.idle) {
      effective = _baseMood;
    } else if (_idleAutoMood != null) {
      effective = _idleAutoMood!;
    } else {
      effective = PetMood.idle;
    }

    return PetActionState(
      baseMood: _baseMood,
      effectiveMood: effective,
      overlayBaseMood: overlayMood,
      isDragging: _isDragging,
      isFalling: _isFalling,
      isPouting: pouting,
      isCelebrating: celebrating,
      idleAutoMood: _idleAutoMood,
      bubbleText: _bubbleText,
      bubbleSeq: _bubbleSeq,
    );
  }
}

class PetActionController extends Notifier<PetActionState> {
  late PetActionMachine _machine;
  Timer? _wakeupTimer;

  @override
  PetActionState build() {
    final initialBase = ref.read(petMoodProvider);
    _machine = PetActionMachine(initialBaseMood: initialBase);

    ref.listen<PetMood>(petMoodProvider, (prev, next) {
      final chat = ref.read(chatProvider);
      final last = chat.transcript.items.isNotEmpty
          ? chat.transcript.items.last
          : null;
      final cancelled = chat.isStopping ||
          (last is AssistantTranscriptItem &&
              last.stopReason == AcpStopReason.cancelled);
      final completedCleanly = !cancelled &&
          chat.error == null &&
          !chat.isBusy &&
          chat.backgroundRunningIds.isEmpty &&
          last is AssistantTranscriptItem &&
          !last.isStreaming;
      final nextState = _machine.syncBaseMood(
        next,
        turnCompletedCleanly: completedCleanly,
        wasCancelled: cancelled,
      );
      _publish(nextState);
    });

    ref.onDispose(() {
      _wakeupTimer?.cancel();
      _wakeupTimer = null;
    });

    final initial = _machine.state;
    _scheduleNextWakeup();
    return initial;
  }

  void beginDrag() => _publish(_machine.beginDrag());

  void endDrag({required bool startSlowFall}) =>
      _publish(_machine.endDrag(startSlowFall: startSlowFall));

  void finishLanding() => _publish(_machine.finishLanding());

  void cancelTransient() => _publish(_machine.cancelTransient());

  void recordTap() => _publish(_machine.recordTap());

  void _publish(PetActionState next) {
    if (!ref.mounted) return;
    if (state != next) {
      state = next;
    }
    _scheduleNextWakeup();
  }

  void _scheduleNextWakeup() {
    _wakeupTimer?.cancel();
    _wakeupTimer = null;
    if (!ref.mounted) return;
    final nextAt = _machine.nextWakeupAt;
    if (nextAt == null) return;
    final delay = nextAt.difference(_machine.now);
    _wakeupTimer = Timer(
      delay.isNegative ? Duration.zero : delay,
      () {
        if (!ref.mounted) return;
        final next = _machine.tick();
        _publish(next);
      },
    );
  }
}

final petActionProvider =
    NotifierProvider<PetActionController, PetActionState>(
      PetActionController.new,
    );

/// Keeps the Android out-of-app floating overlay synced with live mood,
/// Prism mode (default OFF), preferred size, Phone Control approvals, and
/// completed reply bubbles whenever AGY Go is backgrounded.
final petOverlayBridgeProvider = Provider<void>((ref) {
  final settings = ref.watch(
    petSettingsProvider.select(
      (p) => (
        showSystemOverlay: p.showSystemOverlay,
        petSizeDp: p.petSizeDp,
      ),
    ),
  );
  if (!settings.showSystemOverlay) return;

  final mood = ref.watch(
    petActionProvider.select((a) => a.overlayBaseMood),
  );
  final isPrism = ref.watch(petPrismModeProvider);
  final foreground = ref.watch(appForegroundProvider);
  final approval = ref.watch(
    phoneControlProvider.select(
      (p) => p.pendingApprovals.isNotEmpty ? p.pendingApprovals.first : null,
    ),
  );
  final lastDoneReply = ref.watch(
    chatProvider.select((c) {
      if (c.transcript.items.isEmpty) return null;
      final last = c.transcript.items.last;
      if (last is! AssistantTranscriptItem || last.isStreaming) return null;
      final clean = last.text.replaceAll(RegExp(r'\s+'), ' ').trim();
      if (clean.isEmpty) return null;
      return (
        id: '${c.sessionId ?? "chat"}:${last.id}',
        title: c.transcript.title?.trim().isNotEmpty == true
            ? c.transcript.title!.trim()
            : 'AGY Go 回复',
        body: clean.length > 120 ? '${clean.substring(0, 120)}…' : clean,
      );
    }),
  );

  unawaited(
    ref.read(petSettingsProvider.notifier).pushOverlayState(
          mood: mood,
          isPrism: isPrism,
          sizeDp: settings.petSizeDp,
          approval: approval,
          replyBubble: foreground ? null : lastDoneReply,
        ),
  );
});

/// Extra bottom headroom (logical dp) reserved in `ChatList` above the composer
/// dock whenever the in-app pet is visibly perched on a bottom capsule, so the
/// last message line is never hidden behind 极其喵.
class PetHeadroomController extends Notifier<double> {
  @override
  double build() => 0.0;

  void set(double dp) {
    final clean = dp < 0.5 ? 0.0 : dp;
    if ((state - clean).abs() > 0.5) {
      state = clean;
    }
  }
}

final petHeadroomProvider =
    NotifierProvider<PetHeadroomController, double>(PetHeadroomController.new);
