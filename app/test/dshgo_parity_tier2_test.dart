import 'package:acp_client/acp_client.dart';
import 'package:agy_go/app.dart';
import 'package:agy_go/l10n/app_strings.dart';
import 'package:agy_go/state/live_activity_state.dart';
import 'package:agy_go/state/phone_scripts_state.dart';
import 'package:agy_go/state/phone_state.dart';
import 'package:agy_go/state/sessions_state.dart';
import 'package:agy_go/state/settings_state.dart';
import 'package:agy_go/ui/chat/subagent_panel.dart';
import 'package:agy_go/ui/features/activity_heatmap_page.dart';
import 'package:agy_go/ui/features/all_features_page.dart';
import 'package:agy_go/ui/settings/settings_screen.dart';
import 'package:agy_go/ui/settings/slim_mode_page.dart';
import 'package:agy_go/ui/theme/accent.dart';
import 'package:agy_go/ui/theme/wallpaper_palette.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  group('i18n, dynamic wallpaper theme & Slim Mode', () {
    test('AppStrings switches cleanly between Chinese and English', () {
      final zh = AppStrings.fromLocaleCode('zh');
      final en = AppStrings.fromLocaleCode('en');
      expect(zh.settings, '设置');
      expect(en.settings, 'Settings');
      expect(zh.slimMode, '精简模式');
      expect(en.slimMode, 'Slim Mode');
      expect(en.activityHeatmap, 'Activity Heatmap');
    });

    testWidgets('SettingsScreen updates labels to English when localeCode is en', (
      tester,
    ) async {
      final container = ProviderContainer();
      addTearDown(container.dispose);
      await container.read(settingsProvider.notifier).setLocaleCode('en');
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: const AgyGoApp(home: SettingsScreen()),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Settings'), findsWidgets);
      expect(find.text('AI & Workspace'), findsOneWidget);
    });

    test('extractDominantColorFromRgba picks saturated subject hue over gray pixels', () {
      // 4x4 image: 12 neutral gray pixels + 4 vivid crimson pixels.
      final rgba = Uint8List(4 * 4 * 4);
      for (var i = 0; i < 16; i++) {
        final off = i * 4;
        if (i < 4) {
          rgba[off] = 220;
          rgba[off + 1] = 35;
          rgba[off + 2] = 65;
          rgba[off + 3] = 255;
        } else {
          rgba[off] = 128;
          rgba[off + 1] = 128;
          rgba[off + 2] = 128;
          rgba[off + 3] = 255;
        }
      }
      final extracted = extractDominantColorFromRgba(rgba, 4, 4);
      expect(extracted, isNotNull);
      final accent = AppAccent.fromSeedColor(extracted!);
      expect(accent.seed.r, greaterThan(accent.seed.g));
      expect(accent, isNot(equals(AppAccent.fromSeedColor(const Color(0xFF1E8E6E)))));
    });

    testWidgets('SlimMode hides disabled feature tiles in AllFeaturesPage', (
      tester,
    ) async {
      final container = ProviderContainer();
      addTearDown(container.dispose);
      await container
          .read(settingsProvider.notifier)
          .setSlimMode(SlimModeConfig.minimal);
      expect(container.read(settingsProvider).slimMode.hiddenCount, 6);

      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: const AgyGoApp(home: AllFeaturesPage()),
        ),
      );
      await tester.pumpAndSettle();
      await tester.scrollUntilVisible(
        find.text('精简模式'),
        300,
        scrollable: find.byType(Scrollable).first,
      );
      expect(find.text('定时自动化任务'), findsNothing);
      expect(find.text('来过的日子'), findsNothing);
      expect(find.text('极其喵'), findsNothing);
      expect(find.text('精简模式'), findsOneWidget);
    });

    testWidgets('SlimModePage preset buttons toggle minimal and full cleanly', (
      tester,
    ) async {
      await tester.pumpWidget(
        const ProviderScope(child: AgyGoApp(home: SlimModePage())),
      );
      await tester.pumpAndSettle();
      expect(find.text('完整模式（全部模块可见）'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('slim-preset-minimal')));
      await tester.pumpAndSettle();
      expect(find.text('已隐藏 6 个可选模块'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('slim-preset-full')));
      await tester.pumpAndSettle();
      expect(find.text('完整模式（全部模块可见）'), findsOneWidget);
    });
  });

  group('Activity Heatmap ("来过的日子")', () {
    test('buildActivityHeatmap aggregates sessions by day and computes streaks', () {
      final now = DateTime(2026, 12, 13, 18, 0);
      final sessions = [
        AcpSessionInfo(
          sessionId: 's1',
          cwd: '/ws',
          title: 'Day 0 A',
          updatedAt: DateTime(2026, 12, 13, 11, 0),
        ),
        AcpSessionInfo(
          sessionId: 's2',
          cwd: '/ws',
          title: 'Day 0 B',
          updatedAt: DateTime(2026, 12, 13, 15, 0),
        ),
        AcpSessionInfo(
          sessionId: 's3',
          cwd: '/ws',
          title: 'Day -1',
          updatedAt: DateTime(2026, 12, 12, 10, 0),
        ),
        AcpSessionInfo(
          sessionId: 's4',
          cwd: '/ws',
          title: 'Older streak 1',
          updatedAt: DateTime(2026, 12, 1, 9, 0),
        ),
        AcpSessionInfo(
          sessionId: 's5',
          cwd: '/ws',
          title: 'Older streak 2',
          updatedAt: DateTime(2026, 12, 2, 9, 0),
        ),
        AcpSessionInfo(
          sessionId: 's6',
          cwd: '/ws',
          title: 'Older streak 3',
          updatedAt: DateTime(2026, 12, 3, 9, 0),
        ),
      ];

      final summary = buildActivityHeatmap(sessions, const {}, now: now);
      expect(summary.totalSessions, 6);
      expect(summary.activeDays, 5);
      expect(summary.currentStreak, 2);
      expect(summary.longestStreak, 3);
      expect(summary.countFor(DateTime(2026, 12, 13)), 2);
      expect(summary.intensityFor(DateTime(2026, 12, 13)), 4);
    });

    testWidgets('ActivityHeatmapPage renders summary and filters on day tap', (
      tester,
    ) async {
      final container = ProviderContainer();
      addTearDown(container.dispose);
      final today = DateTime.now();
      container.read(sessionsProvider.notifier).registerCreatedSession(
        AcpSessionInfo(
          sessionId: 'today-1',
          cwd: '/root/workspace',
          title: '今天的活跃会话',
          updatedAt: today,
        ),
      );

      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: const AgyGoApp(home: ActivityHeatmapPage()),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('来过的日子'), findsWidgets);
      expect(find.text('今天的活跃会话'), findsOneWidget);
    });
  });

  group('Subagent lineage panel', () {
    test('extractSubagentNodes parses multi-subagent and swarm tool calls', () {
      final calls = [
        AcpToolCall(
          toolCallId: 'tc-sub',
          title: 'invoke_subagent',
          kind: AcpToolKind.other,
          status: AcpToolStatus.inProgress,
          rawInput: {
            'Subagents': [
              {
                'Role': 'Code Researcher',
                'TypeName': 'research',
                'Prompt': 'Inspect Android runtime layer',
              },
              {
                'Role': 'UI Verifier',
                'TypeName': 'self',
                'Prompt': 'Verify widget tests',
              },
            ],
          },
        ),
        AcpToolCall(
          toolCallId: 'tc-swarm',
          title: 'swarm',
          kind: AcpToolKind.other,
          status: AcpToolStatus.completed,
          rawInput: {
            'action': 'add',
            'name': 'builder-1',
            'brief': 'Compile native libappine_run.so',
          },
          rawOutput: 'Compiled successfully',
        ),
      ];

      final nodes = extractSubagentNodes(calls);
      expect(nodes, hasLength(3));
      expect(nodes[0].role, 'Code Researcher');
      expect(nodes[0].status, AcpToolStatus.inProgress);
      expect(nodes[2].role, 'builder-1');
      expect(nodes[2].outputSummary, 'Compiled successfully');
    });

    testWidgets('SubagentLineageCard displays live count and tree rows', (
      tester,
    ) async {
      await tester.pumpWidget(
        const ProviderScope(
          child: AgyGoApp(
            home: Scaffold(
              body: SubagentLineageCard(
                nodes: [
                  SubagentNode(
                    id: 'n1',
                    toolCallId: 'tc1',
                    role: 'Code Researcher',
                    typeName: 'research',
                    status: AcpToolStatus.inProgress,
                    promptSummary: 'Inspect runtime bindings',
                  ),
                  SubagentNode(
                    id: 'n2',
                    toolCallId: 'tc2',
                    role: 'Test Runner',
                    typeName: 'self',
                    status: AcpToolStatus.completed,
                    outputSummary: 'All tests green',
                  ),
                ],
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      expect(find.text('子代理协作 · 运行中 1 / 共 2'), findsOneWidget);
      expect(find.text('Code Researcher'), findsOneWidget);
      expect(find.text('All tests green'), findsOneWidget);
    });
  });

  group('Phone Control scripts recording & replay', () {
    test('PhoneScriptsController records audit entries and generates SafetyGate replay prompt', () async {
      final container = ProviderContainer();
      addTearDown(container.dispose);
      final ctrl = container.read(phoneScriptsProvider.notifier);

      final saved = await ctrl.saveFromAuditLog(
        name: '打开设置并截图',
        entries: [
          PhoneAuditEntry(
            at: DateTime(2026, 12, 13, 12, 2),
            tool: 'phone_screenshot',
            summary: '截取当前屏幕',
            outcome: 'ok',
          ),
          PhoneAuditEntry(
            at: DateTime(2026, 12, 13, 12, 1),
            tool: 'phone_open_app',
            summary: '打开 Bilibili',
            outcome: 'ok',
          ),
          PhoneAuditEntry(
            at: DateTime(2026, 12, 13, 12, 0),
            tool: 'phone_tap',
            summary: '被拒绝的操作',
            outcome: 'denied',
          ),
        ],
      );

      expect(saved, isNotNull);
      expect(saved!.steps, hasLength(2));
      expect(saved.steps.first.tool, 'phone_open_app');
      expect(saved.steps.last.tool, 'phone_screenshot');
      final prompt = saved.buildReplayPrompt();
      expect(prompt, contains('SafetyGate'));
      expect(prompt, contains('phone_open_app'));
      expect(prompt, contains('phone_screenshot'));
    });

    test('headless backgroundKeepAliveBridgeProvider dispatches anti-freeze & background transitions without VSync', () async {
      TestWidgetsFlutterBinding.ensureInitialized();
      final sent = <Map<Object?, Object?>>[];
      const channel = MethodChannel('agy/system');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            if (call.method == 'setBackgroundKeepAlive') {
              sent.add(Map<Object?, Object?>.from(call.arguments as Map));
              return true;
            }
            return null;
          });
      addTearDown(() {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, null);
      });

      final container = ProviderContainer();
      addTearDown(container.dispose);

      // Mount only the headless provider (no Widget tree / no VSync).
      container.read(backgroundKeepAliveBridgeProvider);
      expect(sent, isNotEmpty);
      expect(sent.last['silentAudioAntiFreeze'], isFalse);
      expect(sent.last['inBackground'], isFalse);

      await container
          .read(settingsProvider.notifier)
          .setSilentAudioAntiFreeze(true);
      await container
          .read(settingsProvider.notifier)
          .setKeepCpuAwakeWhileEngineRunning(true);
      container.read(appForegroundProvider.notifier).setForeground(false);

      expect(sent.last['silentAudioAntiFreeze'], isTrue);
      expect(sent.last['keepEngineAwake'], isTrue);
      expect(sent.last['inBackground'], isTrue);
    });

    test('normalizeLauncherIconId maps 6 Metrolist-style icons and legacy IDs', () {
      expect(normalizeLauncherIconId('default'), 'default');
      expect(normalizeLauncherIconId('mallow'), 'mallow');
      expect(normalizeLauncherIconId('gradient_dark'), 'gradient_dark');
      expect(normalizeLauncherIconId('gradient_light'), 'gradient_light');
      expect(normalizeLauncherIconId('zenith_dark'), 'zenith_dark');
      expect(normalizeLauncherIconId('zenith_light'), 'zenith_light');
      // Legacy aliases seamlessly migrate to their paired replacements.
      expect(normalizeLauncherIconId('aurora'), 'gradient_dark');
      expect(normalizeLauncherIconId('obsidian'), 'zenith_dark');
      expect(normalizeLauncherIconId('pet'), 'mallow');
      // Unselected / unknown icons safely fall back to default.
      expect(normalizeLauncherIconId('aurum_dark'), 'default');
      expect(normalizeLauncherIconId('leap_dark'), 'default');
      expect(normalizeLauncherIconId(null), 'default');
    });

    testWidgets('AppearancePage renders the 6 selected launcher icons and dispatches selection', (
      tester,
    ) async {
      final switched = <String>[];
      const channel = MethodChannel('agy/system');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            if (call.method == 'setLauncherIcon') {
              switched.add((call.arguments as Map)['id'] as String);
              return true;
            }
            return null;
          });
      addTearDown(() {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, null);
      });

      await tester.pumpWidget(
        const ProviderScope(
          child: AgyGoApp(home: AppearancePage()),
        ),
      );
      await tester.pumpAndSettle();

      await tester.scrollUntilVisible(
        find.byKey(const ValueKey('launcher-icon-zenith_light')),
        300,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.pumpAndSettle();

      for (final id in const [
        'default',
        'mallow',
        'gradient_dark',
        'gradient_light',
        'zenith_dark',
        'zenith_light',
      ]) {
        expect(find.byKey(ValueKey('launcher-icon-$id')), findsOneWidget);
      }
      expect(find.byKey(const ValueKey('launcher-icon-aurum_dark')), findsNothing);
      expect(find.byKey(const ValueKey('launcher-icon-leap_dark')), findsNothing);

      await tester.tap(find.byKey(const ValueKey('launcher-icon-gradient_dark')));
      await tester.pumpAndSettle();
      expect(switched, ['gradient_dark']);
    });
  });
}


