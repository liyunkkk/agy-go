import 'dart:async';

import 'package:acp_client/acp_client.dart';
import 'package:agy_go/runtime/runtime_channel.dart';
import 'package:agy_go/runtime/runtime_models.dart';
import 'package:agy_go/state/chat_state.dart';
import 'package:agy_go/state/commands_state.dart';
import 'package:agy_go/state/connection_state.dart';
import 'package:agy_go/state/remote_control_state.dart';
import 'package:agy_go/state/runtime_state.dart';
import 'package:agy_go/state/sessions_state.dart';
import 'package:agy_go/state/settings_state.dart';
import 'package:agy_go/ui/engine/engine_screen.dart';
import 'package:agy_go/ui/features/all_features_page.dart';
import 'package:agy_go/ui/shell/sessions_drawer.dart';
import 'package:agy_go/ui/system/keep_alive_screen.dart';
import 'package:agy_go/ui/theme/theme.dart';
import 'package:agy_remote/agy_remote.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _FakeRuntimeChannel extends RuntimeChannel {
  _FakeRuntimeChannel({RuntimeStatus? initial})
    : _status =
          initial ??
          const RuntimeStatus(
            phase: RuntimePhase.installed,
            nativeInstalled: true,
            installedVersion: '1.5.20',
          );

  final _events = StreamController<RuntimeEvent>.broadcast();
  RuntimeStatus _status;
  int startRemoteControlCalls = 0;
  int stopRemoteControlCalls = 0;
  String? nextReadyUrl;
  bool nextConfirmed = true;
  String? nextDeviceName = 'AGY-Go-Test';
  String? nextError;
  List<String> diskEmptyIds = const [];
  bool nextRestartedRemoteControl = false;
  final List<List<String>> cleanedBatches = [];

  @override
  Future<RuntimeStatus> getStatus() async => _status;

  @override
  Future<List<String>> getLogs() async => const [];

  @override
  Future<PhoneStorageStatus> storageStatus() async => const PhoneStorageStatus();

  @override
  Future<void> setAuthConfig({
    required String mode,
    required String apiKey,
    required String baseUrl,
  }) async {}

  @override
  Future<void> setExecutionPolicy({
    required String agentMode,
    required String toolPermission,
    required String artifactReviewPolicy,
    required bool allowNonWorkspaceAccess,
    required String queuedMessages,
  }) async {}

  @override
  Future<PhoneStorageStatus> setPhoneStorage(bool enabled) async =>
      const PhoneStorageStatus();

  @override
  Future<void> setPreferProot(bool enabled) async {}

  @override
  Future<Map<String, Object?>> scanEmptyConversations({
    List<String> excludeIds = const [],
    List<String> knownNonEmptyIds = const [],
  }) async {
    final skip = {...excludeIds, ...knownNonEmptyIds};
    final visible = [
      for (final id in diskEmptyIds)
        if (!skip.contains(id)) id,
    ];
    return {
      'emptyIds': visible,
      'totalDiscovered': diskEmptyIds.length,
      'skippedNonEmpty': diskEmptyIds.length - visible.length,
    };
  }

  @override
  Future<Map<String, Object?>> cleanConversations(
    List<String> sessionIds, {
    bool onlyEmpty = true,
  }) async {
    cleanedBatches.add(List<String>.from(sessionIds));
    diskEmptyIds = diskEmptyIds.where((id) => !sessionIds.contains(id)).toList();
    return {
      'requested': sessionIds.length,
      'cleanedCount': sessionIds.length,
      'cleanedIds': sessionIds,
      'skippedNonEmpty': 0,
      'restartedRemoteControl': nextRestartedRemoteControl,
    };
  }

  @override
  Future<void> startRemoteControl() async {
    startRemoteControlCalls++;
    if (nextError != null) {
      _emitStatus(
        RuntimeStatus(
          phase: _status.phase,
          nativeInstalled: _status.nativeInstalled,
          installedVersion: _status.installedVersion,
          remoteControlPhase: RemoteControlPhase.error,
          remoteControlError: nextError,
        ),
      );
      return;
    }
    _emitStatus(
      RuntimeStatus(
        phase: _status.phase,
        nativeInstalled: _status.nativeInstalled,
        installedVersion: _status.installedVersion,
        remoteControlPhase: RemoteControlPhase.running,
        remoteControlConfirmed: nextConfirmed,
        remoteControlDeviceName: nextDeviceName,
        remoteControlUrl: nextReadyUrl ?? kAntigravityWebUrl,
      ),
    );
  }

  @override
  Future<void> stopRemoteControl() async {
    stopRemoteControlCalls++;
    _emitStatus(
      RuntimeStatus(
        phase: _status.phase,
        nativeInstalled: _status.nativeInstalled,
        installedVersion: _status.installedVersion,
        remoteControlPhase: RemoteControlPhase.stopped,
        remoteControlDeviceName: _status.remoteControlDeviceName,
      ),
    );
  }

  void _emitStatus(RuntimeStatus next) {
    _status = next;
    _events.add(RuntimeStatusEvent(next));
  }

  @override
  Stream<RuntimeEvent> events() => _events.stream;

  void dispose() {
    unawaited(_events.close());
  }
}

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  group('Remote Control pure helpers & models', () {
    test('extractAntigravityWebUrl prefers /r/<instance-id> handoff links', () {
      expect(
        extractAntigravityWebUrl(
          '\x1B[36mOpen https://antigravity.google.com/r/phone-7?p=c%2Fabc.\x1B[0m',
        ),
        'https://antigravity.google.com/r/phone-7?p=c%2Fabc',
      );
      expect(
        extractAntigravityWebUrl('Ready at https://antigravity.google.com).'),
        'https://antigravity.google.com',
      );
      expect(extractAntigravityWebUrl('https://google.com'), isNull);
    });

    test('detectRemoteControlCliError maps auth/policy/api-key failures', () {
      expect(
        detectRemoteControlCliError('not signed in: run `agy`'),
        contains('Google 账号'),
      );
      expect(
        detectRemoteControlCliError(
          '[RemoteControl] Staying disconnected: remote-control-setting-enabled Mendel flag is off',
        ),
        contains('Remote Control'),
      );
      expect(
        detectRemoteControlCliError('GEMINI_API_KEY is not supported'),
        contains('API Key'),
      );
      expect(detectRemoteControlCliError('Service started'), isNull);
    });

    test('extractRemoteControlDeviceName parses instance name and ignores localhost', () {
      expect(
        extractRemoteControlDeviceName(
          'Instance name: AGY-Go-Pixel-9 (find it at https://antigravity.google.com)',
        ),
        'AGY-Go-Pixel-9',
      );
      expect(extractRemoteControlDeviceName('Hostname: localhost'), isNull);
    });

    test('parseSshRemoteControlRunning handles systemd & fallback daemon markers', () {
      expect(
        parseSshRemoteControlRunning(
          const SshCommandOutput(
            stdout: 'AGY_GO_RC_FALLBACK_RUNNING pid=4242\n',
            stderr: '',
            exitCode: 0,
          ),
        ),
        isTrue,
      );
      expect(
        parseSshRemoteControlRunning(
          const SshCommandOutput(
            stdout: 'Remote Control daemon is running\n',
            stderr: '',
            exitCode: 0,
          ),
        ),
        isTrue,
      );
      expect(
        parseSshRemoteControlRunning(
          const SshCommandOutput(
            stdout: 'Remote Control daemon is not running\n',
            stderr: '',
            exitCode: 0,
          ),
        ),
        isFalse,
      );
    });

    test('RuntimeStatus.fromMap parses remoteControl fields', () {
      final st = RuntimeStatus.fromMap({
        'phase': 'running',
        'nativeInstalled': true,
        'oauthLoggedIn': true,
        'remoteControlPhase': 'running',
        'remoteControlConfirmed': true,
        'remoteControlDeviceName': 'AGY-Go-Pixel-9',
        'remoteControlUrl': 'https://antigravity.google.com/r/inst-1',
        'remoteControlWarning': 'netlinkrib warning',
        'remoteControlLogs': ['[rc-log] line1', '[rc-log] line2'],
      });
      expect(st.oauthLoggedIn, isTrue);
      expect(st.remoteControlPhase, RemoteControlPhase.running);
      expect(st.isRemoteControlRunning, isTrue);
      expect(st.remoteControlConfirmed, isTrue);
      expect(st.isRemoteControlConfirmed, isTrue);
      expect(st.remoteControlDeviceName, 'AGY-Go-Pixel-9');
      expect(st.remoteControlUrl, 'https://antigravity.google.com/r/inst-1');
      expect(st.remoteControlWarning, 'netlinkrib warning');
      expect(st.remoteControlLogs, ['[rc-log] line1', '[rc-log] line2']);
    });

    test('/remote-control and /web resolve in built-in slash command catalog', () {
      final byName = resolveSlashCommand(
        builtInAgySlashCommands,
        'remote-control',
      );
      final byAlias = resolveSlashCommand(builtInAgySlashCommands, 'web');
      expect(byName?.name, 'remote-control');
      expect(byAlias?.name, 'remote-control');
    });
  });

  group('RemoteControlController state machine', () {
    test('blocks local start in Gemini API Key mode with needsEngineSetup', () async {
      SharedPreferences.setMockInitialValues({'agy.authMode': 'gemini_api_key'});
      final fake = _FakeRuntimeChannel();
      addTearDown(fake.dispose);

      final container = ProviderContainer(
        overrides: [runtimeChannelProvider.overrideWithValue(fake)],
      );
      addTearDown(container.dispose);

      // Wait for settings hydration.
      container.read(settingsProvider);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      container.read(localRuntimeProvider);
      await Future<void>.delayed(const Duration(milliseconds: 20));

      final res = await container
          .read(remoteControlProvider.notifier)
          .ensureStarted();
      expect(res.ok, isFalse);
      expect(res.needsEngineSetup, isTrue);
      expect(fake.startRemoteControlCalls, 0);
    });

    test('starts local daemon, returns captured URL, opens Custom Tabs, and stops cleanly', () async {
      final fake = _FakeRuntimeChannel()
        ..nextReadyUrl = 'https://antigravity.google.com/r/my-phone';
      addTearDown(fake.dispose);

      final launched = <(Uri, bool)>[];
      final container = ProviderContainer(
        overrides: [
          runtimeChannelProvider.overrideWithValue(fake),
          webUrlLauncherProvider.overrideWithValue((uri, {external = false}) async {
            launched.add((uri, external));
            return true;
          }),
        ],
      );
      addTearDown(container.dispose);

      container.read(settingsProvider);
      container.read(localRuntimeProvider);
      await Future<void>.delayed(const Duration(milliseconds: 30));

      final res = await container
          .read(remoteControlProvider.notifier)
          .ensureStarted();
      expect(res.ok, isTrue);
      expect(res.url, 'https://antigravity.google.com/r/my-phone');
      expect(fake.startRemoteControlCalls, 1);
      expect(container.read(remoteControlProvider).isRunning, isTrue);

      final opened = await container
          .read(remoteControlProvider.notifier)
          .openWebUi();
      expect(opened, isTrue);
      expect(launched.single.$1.toString(), 'https://antigravity.google.com/r/my-phone');
      expect(launched.single.$2, isFalse);

      await container.read(remoteControlProvider.notifier).stop();
      expect(fake.stopRemoteControlCalls, 1);
      expect(container.read(remoteControlProvider).phase, RemoteControlPhase.stopped);
    });
  });

  group('Empty session leak prevention & cleanup', () {
    test('startNewChat repeated back-and-forth with existing chat never creates extra empty sessions', () async {
      final (clientTransport, agentTransport) = MemoryAcpTransport.pair();
      final client = AcpClient(clientTransport);
      final agent = AcpJsonRpcPeer(agentTransport);
      addTearDown(() async {
        await client.close();
        await agent.close();
      });

      var newSessionCalls = 0;
      agent.onRequest('initialize', (_) async => {
        'protocolVersion': 1,
        'agentCapabilities': {
          'loadSession': true,
          'sessionCapabilities': {'list': {}, 'close': {}},
        },
      });
      agent.onRequest('session/list', (_) async => {
        'sessions': [
          {
            'sessionId': 'existing-real-1',
            'cwd': '/ws',
            'title': '真实历史对话',
          },
          {
            'sessionId': 'empty-untitled-1',
            'cwd': '/ws',
            'title': 'Untitled Conversation',
          },
          {
            'sessionId': 'empty-blank-2',
            'cwd': '/ws',
            'title': '',
          },
        ],
      });
      agent.onRequest('session/new', (_) async {
        newSessionCalls++;
        return {
          'sessionId': 'draft-$newSessionCalls',
          'configOptions': [
            {
              'id': 'model',
              'name': 'Model',
              'type': 'select',
              'category': 'model',
              'currentValue': 'gemini-4-argon',
              'options': [
                {'value': 'gemini-4-argon', 'name': 'Gemini 4 Argon'},
              ],
            },
          ],
        };
      });
      agent.onRequest('session/load', (p) async => {
        'sessionId': p['sessionId'],
        'configOptions': [
          {
            'id': 'model',
            'name': 'Model',
            'type': 'select',
            'category': 'model',
            'currentValue': 'gemini-4-argon',
            'options': [
              {'value': 'gemini-4-argon', 'name': 'Gemini 4 Argon'},
            ],
          },
        ],
      });

      final init = await client.initialize();
      final conn = HostConnection(
        host: const HostRef.local(),
        label: '本机引擎',
        client: client,
        initResult: init,
        defaultCwd: '/ws',
      );
      final fakeRuntime = _FakeRuntimeChannel();
      addTearDown(fakeRuntime.dispose);

      final container = ProviderContainer(
        overrides: [
          runtimeChannelProvider.overrideWithValue(fakeRuntime),
          activeConnectionProvider.overrideWith(() => _StaticConn(conn)),
        ],
      );
      addTearDown(container.dispose);

      container.listen(activeConnectionProvider, (_, _) {});
      container.listen(sessionsProvider, (_, _) {});
      container.listen(chatProvider, (_, _) {});
      await container.read(activeConnectionProvider.future);
      await Future<void>.delayed(const Duration(milliseconds: 60));

      // Initial cold boot creates at most 1 pre-warm draft when cache is empty.
      expect(newSessionCalls, 1);

      // Now open New Chat, switch to existing chat, tap New Chat, switch back — 5 times!
      for (var i = 0; i < 5; i++) {
        container.read(sessionsProvider.notifier).selectSession('existing-real-1');
        await Future<void>.delayed(const Duration(milliseconds: 20));
        container.read(chatProvider.notifier).startNewChat();
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }

      // MUST STILL BE 1 — zero empty `Untitled Conversation` leaks!
      expect(newSessionCalls, 1);

      // Verify empty untitled candidate detection & cleanup protects real chat.
      final empty = container.read(sessionsProvider.notifier).findEmptyUntitledSessions();
      expect(empty.map((s) => s.sessionId).toSet(), {'empty-untitled-1', 'empty-blank-2'});

      final res = await container.read(sessionsProvider.notifier).cleanEmptySessions();
      expect(res.cleanedCount, 2);
      expect(
        container.read(sessionsProvider).sessions.map((s) => s.sessionId).toList(),
        ['existing-real-1'],
      );
    });

    test('discoverEmptyConversationIds and cleanEmptySessions purge disk-only untitled chats missing from session/list', () async {
      final (clientTransport, agentTransport) = MemoryAcpTransport.pair();
      final client = AcpClient(clientTransport);
      final agent = AcpJsonRpcPeer(agentTransport);
      addTearDown(() async {
        await client.close();
        await agent.close();
      });

      agent.onRequest('initialize', (_) async => {
        'protocolVersion': 1,
        'agentCapabilities': {
          'loadSession': true,
          'sessionCapabilities': {'list': {}, 'close': {}},
        },
      });
      // In-memory session/list ONLY returns the real titled conversation — 0 untitled sessions!
      agent.onRequest('session/list', (_) async => {
        'sessions': [
          {
            'sessionId': 'real-chat-0001',
            'cwd': '/ws',
            'title': 'Workspace File Summary And Purpose',
          },
        ],
      });

      final init = await client.initialize();
      final conn = HostConnection(
        host: const HostRef.local(),
        label: '本机引擎',
        client: client,
        initResult: init,
        defaultCwd: '/ws',
      );
      final fakeRuntime = _FakeRuntimeChannel()
        ..diskEmptyIds = [
          'disk-untitled-1111',
          'disk-untitled-2222',
          'disk-untitled-3333',
          'real-chat-0001', // Should be filtered out via knownNonEmptyIds!
        ]
        ..nextRestartedRemoteControl = true;
      addTearDown(fakeRuntime.dispose);

      final container = ProviderContainer(
        overrides: [
          runtimeChannelProvider.overrideWithValue(fakeRuntime),
          activeConnectionProvider.overrideWith(() => _StaticConn(conn)),
        ],
      );
      addTearDown(container.dispose);

      container.listen(activeConnectionProvider, (_, _) {});
      container.listen(sessionsProvider, (_, _) {});
      await container.read(activeConnectionProvider.future);
      await Future<void>.delayed(const Duration(milliseconds: 50));

      // In-memory findEmptyUntitledSessions sees 0 (the old bug!)
      expect(container.read(sessionsProvider.notifier).findEmptyUntitledSessions(), isEmpty);

      // Full discovery finds all 3 disk-only empty conversations while protecting real-chat-0001.
      final discovered = await container
          .read(sessionsProvider.notifier)
          .discoverEmptyConversationIds();
      expect(
        discovered.toSet(),
        {'disk-untitled-1111', 'disk-untitled-2222', 'disk-untitled-3333'},
      );

      final res = await container
          .read(sessionsProvider.notifier)
          .cleanEmptySessions(candidateIds: discovered);
      expect(res.cleanedCount, 3);
      expect(res.restartedRemoteControl, isTrue);
      expect(
        fakeRuntime.cleanedBatches.single.toSet(),
        {'disk-untitled-1111', 'disk-untitled-2222', 'disk-untitled-3333'},
      );
      expect(
        container.read(sessionsProvider).sessions.map((s) => s.sessionId).toList(),
        ['real-chat-0001'],
      );
    });
  });

  group('Remote Control, EngineScreen & KeepAliveScreen UI widgets', () {
    testWidgets('SessionsDrawer renders WebModeButton without overflow on narrow width and taps straight into Custom Tabs when confirmed running', (tester) async {
      final fake = _FakeRuntimeChannel(
        initial: const RuntimeStatus(
          phase: RuntimePhase.running,
          nativeInstalled: true,
          installedVersion: '1.5.20',
          remoteControlPhase: RemoteControlPhase.running,
          remoteControlConfirmed: true,
          remoteControlDeviceName: 'AGY-Go-Pixel-9',
          remoteControlUrl: 'https://antigravity.google.com/r/live-phone',
        ),
      )..diskEmptyIds = [
        'disk-untitled-aaaa',
        'disk-untitled-bbbb',
        'disk-untitled-cccc',
      ];
      addTearDown(fake.dispose);

      final launched = <(Uri, bool)>[];
      var drawerClosed = false;

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            runtimeChannelProvider.overrideWithValue(fake),
            webUrlLauncherProvider.overrideWithValue((uri, {external = false}) async {
              launched.add((uri, external));
              return true;
            }),
          ],
          child: MaterialApp(
            theme: buildLightTheme(),
            home: Scaffold(
              body: SizedBox(
                width: 264,
                child: SessionsDrawer(
                  onClose: () => drawerClosed = true,
                  onOpen: (_) {},
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final btn = find.byKey(const ValueKey('drawer-web-mode-btn'));
      expect(btn, findsOneWidget);

      await tester.tap(btn);
      await tester.pumpAndSettle();

      expect(drawerClosed, isTrue);
      expect(launched.length, 1);
      expect(launched.single.$1.toString(), 'https://antigravity.google.com/r/live-phone');
      expect(launched.single.$2, isFalse);

      // Long press opens the Remote Control management sheet with device name, disk empty count & restart row.
      await tester.longPress(btn);
      await tester.pumpAndSettle();
      expect(find.text('官方网页版'), findsOneWidget);
      expect(find.text('网页端机器名：AGY-Go-Pixel-9'), findsOneWidget);
      expect(find.text('清理 3 个空对话'), findsOneWidget);
      expect(find.text('重启 Remote Control 隧道'), findsOneWidget);
      expect(find.text('停止 Remote Control 隧道'), findsOneWidget);
    });

    testWidgets('SessionsDrawer opens diagnostic sheet with live logs when running is unconfirmed instead of jumping blindly to browser', (tester) async {
      final fake = _FakeRuntimeChannel(
        initial: const RuntimeStatus(
          phase: RuntimePhase.running,
          nativeInstalled: true,
          installedVersion: '1.5.22',
          remoteControlPhase: RemoteControlPhase.running,
          remoteControlConfirmed: false,
          remoteControlDeviceName: 'AGY-Go-Xiaomi-14',
          remoteControlUrl: 'https://antigravity.google.com',
          remoteControlLogs: [
            '[rc-log] composite_token_storage.go:172] Using file-based token storage',
            '[rc-log] remote_control_v2.go:2184] Reconnection attempt 1 failed',
          ],
        ),
      );
      addTearDown(fake.dispose);

      final launched = <(Uri, bool)>[];
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            runtimeChannelProvider.overrideWithValue(fake),
            webUrlLauncherProvider.overrideWithValue((uri, {external = false}) async {
              launched.add((uri, external));
              return true;
            }),
          ],
          child: MaterialApp(
            theme: buildLightTheme(),
            home: Scaffold(
              body: SizedBox(
                width: 280,
                child: SessionsDrawer(
                  onClose: () {},
                  onOpen: (_) {},
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));

      final btn = find.byKey(const ValueKey('drawer-web-mode-btn'));
      await tester.tap(btn);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));

      // Must NOT blindly jump to browser when cloud registration is unconfirmed.
      expect(launched, isEmpty);
      expect(find.text('进程已启动，等待云端注册…'), findsOneWidget);
      expect(find.text('网页端机器名：AGY-Go-Xiaomi-14'), findsOneWidget);
      expect(find.text('仍然打开官方网页版'), findsOneWidget);
      expect(find.text('隧道日志'), findsOneWidget);
    });

    testWidgets('AllFeaturesPage displays 官方网页版 card', (tester) async {
      final fake = _FakeRuntimeChannel();
      addTearDown(fake.dispose);

      await tester.pumpWidget(
        ProviderScope(
          overrides: [runtimeChannelProvider.overrideWithValue(fake)],
          child: MaterialApp(
            theme: buildLightTheme(),
            home: const AllFeaturesPage(),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.scrollUntilVisible(
        find.text('官方网页版'),
        300,
        scrollable: find.byType(Scrollable).first,
      );
      expect(find.text('官方网页版'), findsOneWidget);
    });

    testWidgets('EngineScreen renders signed-in Google badge and single-line 更新 CLI button without overflow', (tester) async {
      final fake = _FakeRuntimeChannel(
        initial: const RuntimeStatus(
          phase: RuntimePhase.running,
          port: 37881,
          token: 'tok',
          nativeInstalled: true,
          nativeVersion: '1.5.21',
          installedVersion: '1.5.21',
          oauthLoggedIn: true,
        ),
      );
      addTearDown(fake.dispose);

      tester.view.physicalSize = const Size(360, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            runtimeChannelProvider.overrideWithValue(fake),
            activeConnectionProvider.overrideWith(() => _StaticConn(null)),
          ],
          child: MaterialApp(
            theme: buildLightTheme(),
            home: const EngineScreen(),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('更新 CLI'), findsOneWidget);

      await tester.scrollUntilVisible(
        find.text('已登录 Google 账号'),
        250,
        scrollable: find.byType(Scrollable).first,
      );
      expect(find.text('已登录 Google 账号'), findsOneWidget);
      expect(find.text('重新授权 / 切换账号'), findsOneWidget);
    });

    testWidgets('KeepAliveScreen displays Root / Shizuku deep keep-alive section', (tester) async {
      await tester.pumpWidget(
        ProviderScope(
          child: MaterialApp(
            theme: buildLightTheme(),
            home: const KeepAliveScreen(),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('Root / Shizuku 深度保活（推荐）'), findsOneWidget);
    });
  });
}

class _StaticConn extends ActiveConnectionController {
  _StaticConn(this._conn);
  final HostConnection? _conn;

  @override
  Future<HostConnection?> build() async => _conn;
}
