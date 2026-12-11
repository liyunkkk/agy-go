import 'dart:convert';
import 'dart:io';

import 'package:agy_go/app.dart';
import 'package:agy_go/state/agy_config_state.dart';
import 'package:agy_go/state/commands_state.dart';
import 'package:agy_go/state/phone_state.dart';
import 'package:agy_go/state/runtime_state.dart';
import 'package:agy_go/state/sessions_state.dart';
import 'package:acp_client/acp_client.dart';
import 'package:agy_go/state/settings_state.dart';
import 'package:agy_go/state/workspaces_state.dart';
import 'package:agy_go/ui/chat/delivered_files_card.dart';
import 'package:agy_go/ui/chat/permission_card.dart';
import 'package:agy_go/ui/phone/shell_permissions_page.dart';
import 'package:agy_go/ui/theme/theme.dart';
import 'package:agy_go/ui/engine/engine_screen.dart';
import 'package:agy_go/ui/features/agy_customizations_pages.dart';
import 'package:agy_go/ui/settings/settings_screen.dart';
import 'package:agy_go/ui/shell/home_shell.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  const eventChannels = [
    MethodChannel('agy/runtime/events'),
    MethodChannel('agy/phone/events'),
    MethodChannel('agy/voice/events'),
  ];

  setUp(() {
    TestWidgetsFlutterBinding.ensureInitialized();
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    for (final ch in eventChannels) {
      messenger.setMockMethodCallHandler(ch, (_) async => null);
    }
  });

  tearDown(() {
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    for (final ch in eventChannels) {
      messenger.setMockMethodCallHandler(ch, null);
    }
  });

  group('Runtime mode selection (Droidspaces vs Native Bionic)', () {
    test('LocalRuntimeMode parses and persists choice in SettingsController', () async {
      expect(LocalRuntimeMode.parse('proot'), LocalRuntimeMode.droidspaces);
      expect(
        LocalRuntimeMode.parse('droidspaces'),
        LocalRuntimeMode.droidspaces,
      );
      expect(
        LocalRuntimeMode.parse('native_bionic'),
        LocalRuntimeMode.nativeBionic,
      );
      expect(LocalRuntimeMode.parse(null), LocalRuntimeMode.droidspaces);

      final container = ProviderContainer();
      addTearDown(container.dispose);

      container.read(settingsProvider);
      await Future<void>.delayed(const Duration(milliseconds: 40));
      expect(
        container.read(settingsProvider).localRuntimeMode,
        LocalRuntimeMode.droidspaces,
      );
      expect(
        container.read(settingsProvider).droidspacesWorkdir,
        '/storage/emulated/0/Download/agy-worker',
      );
      expect(container.read(settingsProvider).runtimeModeChosen, isFalse);

      await container
          .read(settingsProvider.notifier)
          .setLocalRuntimeMode(LocalRuntimeMode.nativeBionic);
      expect(
        container.read(settingsProvider).localRuntimeMode,
        LocalRuntimeMode.nativeBionic,
      );
      expect(container.read(settingsProvider).runtimeModeChosen, isTrue);

      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString('agy.localRuntimeMode'), 'native_bionic');
      expect(prefs.getBool('agy.runtimeModeChosen'), isTrue);
    });

    test('sanitizeLocalWorkspaceCwd rewrites Android private paths in Droidspaces mode', () {
      expect(
        sanitizeLocalWorkspaceCwd(
          '/data/user/0/io.github.kailian5922.agy_go/files/home/workspace',
          isLocal: true,
          isDroidspaces: true,
          droidspacesWorkdir: '/storage/emulated/0/Download/agy-worker',
        ),
        '/storage/emulated/0/Download/agy-worker',
      );
      expect(
        sanitizeLocalWorkspaceCwd(
          '/storage/emulated/0/Download/agy-worker/demo',
          isLocal: true,
          isDroidspaces: true,
          droidspacesWorkdir: '/storage/emulated/0/Download/agy-worker',
        ),
        '/storage/emulated/0/Download/agy-worker/demo',
      );
    });

    test('PermissionCard localizes English ACP permission labels to Chinese', () {
      expect(
        localizePermissionOptionLabel(
          const AcpPermissionOption(
            optionId: 'allow_once',
            name: 'Allow once',
            kind: AcpPermissionOptionKind.allowOnce,
          ),
          isAllow: true,
        ),
        '允许本次',
      );
      expect(
        localizePermissionOptionLabel(
          const AcpPermissionOption(
            optionId: 'reject_once',
            name: 'Reject once',
            kind: AcpPermissionOptionKind.rejectOnce,
          ),
          isAllow: false,
        ),
        '拒绝本次',
      );
      expect(localizeToolKindLabel(AcpToolKind.execute), '执行命令');
    });

    testWidgets('DeliveredFilesCard extracts phone_deliver_file and renders APK card', (
      tester,
    ) async {
      final calls = [
        AcpToolCall(
          toolCallId: 'tc_deliver_1',
          name: 'phone_deliver_file',
          title: 'phone_deliver_file',
          status: AcpToolStatus.completed,
          content: [
            AcpBlockToolContent(
              AcpTextBlock(
                jsonEncode({
                  'delivered': true,
                  'path': '/root/work/agy-go/agy-go-arm64.apk',
                  'hostPath': '/data/user/0/io.github.kailian5922.agy_go/files/delivered/agy-go-arm64.apk',
                  'filename': 'agy-go-arm64.apk',
                  'description': 'AGY Go Droidspaces + Root 版',
                  'sizeBytes': 15414067,
                  'mimeType': 'application/vnd.android.package-archive',
                }),
              ),
            ),
          ],
        ),
      ];
      final items = extractDeliveredFiles(calls);
      expect(items, hasLength(1));
      expect(items.first.isApk, isTrue);
      expect(items.first.badgeLabel, 'APK');

      await tester.pumpWidget(
        ProviderScope(
          child: MaterialApp(
            theme: buildLightTheme(),
            home: Scaffold(body: DeliveredFilesCard(files: items)),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('交付了 1 个文件'), findsOneWidget);
      expect(find.text('agy-go-arm64.apk'), findsOneWidget);
      expect(find.text('APK'), findsOneWidget);
    });

    test('Chinese auto-title detects English titles and summarizes Chinese prompts', () {
      expect(isLikelyEnglishAutoTitle('Greeting And Hello'), isTrue);
      expect(isLikelyEnglishAutoTitle('查看本机对话'), isFalse);
      expect(deriveChineseAutoTitle('hello world'), isNull);
      expect(
        deriveChineseAutoTitle(
          'https://github.com/liyunkkk/agy-go\n帮我把工作目录改到下载文件夹并开启三档终端权限',
        ),
        '帮我把工作目录改到下载文件夹并开启三…',
      );
      expect(deriveChineseAutoTitle('你好'), '你好');
    });

    testWidgets('ShellPermissionsPage renders all three Shell Root tiers', (
      tester,
    ) async {
      expect(PhoneShellMode.parse('safe'), PhoneShellMode.safe);
      expect(PhoneShellMode.parse('full'), PhoneShellMode.full);
      expect(PhoneShellMode.parse('unknown'), PhoneShellMode.original);

      await tester.pumpWidget(
        ProviderScope(
          child: MaterialApp(
            theme: buildLightTheme(),
            home: const ShellPermissionsPage(),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('原版（关闭）'), findsOneWidget);
      expect(find.text('进阶（安全白名单）'), findsOneWidget);
      expect(find.text('高危（完全 Root）'), findsOneWidget);
    });

    testWidgets(
      'First launch on Android presents Droidspaces vs Native picker sheet and persists selection',
      (tester) async {
        var runtimeMode = 'droidspaces';
        final installedModes = <String>[];
        const runtimeChannel = MethodChannel('agy/runtime');
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(runtimeChannel, (call) async {
              switch (call.method) {
                case 'getStatus':
                  return <String, Object?>{
                    'phase': 'notInstalled',
                    'abi': 'arm64-v8a',
                    'nativeSupported': true,
                    'nativeInstalled': false,
                    'prootSupported': false,
                    'prootInstalled': false,
                    'prootAvailable': false,
                    'droidspacesSupported': true,
                    'droidspacesAvailable': false,
                    'droidspacesInstalled': false,
                    'preferProot': false,
                    'runtimeMode': runtimeMode,
                    'executionMode': runtimeMode,
                  };
                case 'getLogs':
                  return const <String>[];
                case 'storageStatus':
                  return const <String, Object?>{};
                case 'setPreferProot':
                  runtimeMode = (call.arguments as Map)['enabled'] == true
                      ? 'droidspaces'
                      : 'native_bionic';
                  return null;
                case 'setRuntimeMode':
                  runtimeMode =
                      (call.arguments as Map)['mode'] as String? ?? 'droidspaces';
                  return null;
                case 'install':
                  final mode = (call.arguments as Map?)?['mode'] as String?;
                  if (mode != null) installedModes.add(mode);
                  return null;
                default:
                  return null;
              }
            });
        addTearDown(() {
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
              .setMockMethodCallHandler(runtimeChannel, null);
        });

        tester.view.physicalSize = const Size(1080, 2400);
        tester.view.devicePixelRatio = 2.5;
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });

        await tester.pumpWidget(const ProviderScope(child: AgyGoApp()));
        await tester.pump();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 500));
        await tester.pump(const Duration(milliseconds: 500));

        final container = ProviderScope.containerOf(
          tester.element(find.byType(HomeShell)),
        );
        expect(container.read(settingsProvider).loaded, isTrue);
        expect(container.read(settingsProvider).runtimeModeChosen, isFalse);
        expect(container.read(localRuntimeProvider).hydrated, isTrue);

        // Startup picker sheet appears automatically on Android first launch.
        expect(find.text('选择本机运行方式'), findsOneWidget);
        expect(find.text('Droidspaces 容器（Root 原生 Linux）'), findsOneWidget);
        expect(find.text('原生运行（Android Bionic 备用）'), findsOneWidget);

        // Select Native Bionic fallback and save without immediate install.
        await tester.ensureVisible(find.text('原生运行（Android Bionic 备用）'));
        await tester.tap(find.text('原生运行（Android Bionic 备用）'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        await tester.ensureVisible(find.text('仅保存此模式，稍后再安装'));
        await tester.tap(find.text('仅保存此模式，稍后再安装'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 500));
        await tester.pump(const Duration(milliseconds: 500));
        await tester.pump();

        expect(runtimeMode, 'native_bionic');
        expect(installedModes, isEmpty);
        expect(find.text('一键安装官方 agy'), findsOneWidget);

        final prefs = await SharedPreferences.getInstance();
        expect(prefs.getString('agy.localRuntimeMode'), 'native_bionic');
        expect(prefs.getBool('agy.runtimeModeChosen'), isTrue);
      },
    );

    testWidgets(
      'SettingsScreen and EngineScreen expose Native / PRoot runtime mode switching',
      (tester) async {
        await tester.pumpWidget(
          const ProviderScope(child: AgyGoApp(home: SettingsScreen())),
        );
        await tester.pumpAndSettle();

        await tester.scrollUntilVisible(
          find.text('本机运行模式'),
          300,
          scrollable: find.byType(Scrollable).first,
        );
        expect(find.text('本机运行模式'), findsOneWidget);

        await tester.pumpWidget(
          const ProviderScope(child: AgyGoApp(home: EngineScreen())),
        );
        await tester.pumpAndSettle();

        await tester.scrollUntilVisible(
          find.text('运行模式'),
          250,
          scrollable: find.byType(Scrollable).first,
        );
        expect(find.text('运行模式'), findsOneWidget);
        await tester.scrollUntilVisible(
          find.text('运行环境对比与切换'),
          250,
          scrollable: find.byType(Scrollable).first,
        );
        expect(find.text('运行环境对比与切换'), findsOneWidget);
      },
    );
  });

  group('Custom Agents, Hooks, and Plugins models & UI', () {
    test('AgyCustomAgentItem parses and formats YAML frontmatter accurately', () {
      final md = AgyCustomAgentItem.formatMarkdown(
        name: 'sec-auditor',
        description: 'Audits Android permissions and IPC boundaries',
        body: '# Security Auditor\n\nCheck exported components.',
        mainAgent: false,
        subagent: true,
      );
      final parsed = AgyCustomAgentItem.parseMarkdown(
        content: md,
        filePath: '/tmp/sec-auditor/agent.md',
        scope: 'global',
        fallbackName: 'fallback',
      );
      expect(parsed.name, 'sec-auditor');
      expect(parsed.description, 'Audits Android permissions and IPC boundaries');
      expect(parsed.mainAgent, isFalse);
      expect(parsed.subagent, isTrue);
      expect(parsed.body, contains('# Security Auditor'));
    });

    test('AgyHookEntry builds and parses official PreToolUse and SessionStart specs', () {
      final hooksMap = <String, Object?>{
        'lint-guard': AgyHookEntry.buildSpecJson(
          enabled: true,
          event: 'PreToolUse',
          matcher: 'run_command',
          command: './lint.sh',
          timeout: 15,
        ),
        'welcome': AgyHookEntry.buildSpecJson(
          enabled: false,
          event: 'SessionStart',
          command: 'echo "{}"',
        ),
      };

      final parsed = AgyHookEntry.parseHooksMap(
        hooksMap,
        scope: 'global',
        filePath: '/tmp/hooks.json',
      );
      expect(parsed.length, 2);

      final lint = parsed.firstWhere((h) => h.name == 'lint-guard');
      expect(lint.enabled, isTrue);
      expect(lint.rules.single.event, 'PreToolUse');
      expect(lint.rules.single.matcher, 'run_command');
      expect(lint.rules.single.handlers.single.command, './lint.sh');
      expect(lint.rules.single.handlers.single.timeout, 15);

      final welcome = parsed.firstWhere((h) => h.name == 'welcome');
      expect(welcome.enabled, isFalse);
      expect(welcome.rules.single.event, 'SessionStart');
      expect(welcome.rules.single.matcher, isNull);
    });

    test('AgyPluginItem resolves enable/disable precedence per official plugins.md', () {
      expect(
        AgyPluginItem.resolveEnabled(
          pluginId: 'p1',
          manifestDisabled: false,
          configOverrides: const {},
        ),
        isTrue,
      );
      expect(
        AgyPluginItem.resolveEnabled(
          pluginId: 'p2',
          manifestDisabled: true,
          configOverrides: const {},
        ),
        isFalse,
      );
      // config.json explicit override always beats plugin.json disabled flag.
      expect(
        AgyPluginItem.resolveEnabled(
          pluginId: 'p2',
          manifestDisabled: true,
          configOverrides: const {'p2': true},
        ),
        isTrue,
      );
      expect(
        AgyPluginItem.resolveEnabled(
          pluginId: 'p1',
          manifestDisabled: false,
          configOverrides: const {'p1': false},
        ),
        isFalse,
      );
    });

    test('AgyConfigController performs real disk CRUD for Custom Agents, Hooks, and Plugins', () async {
      final tmpDir = await Directory.systemTemp.createTemp('agy_cfg_test_');
      addTearDown(() => tmpDir.delete(recursive: true));

      final fakeHome = Directory('${tmpDir.path}/home')..createSync();
      final fakeWs = Directory('${fakeHome.path}/workspace')..createSync();

      const runtimeChannel = MethodChannel('agy/runtime');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(runtimeChannel, (call) async {
            if (call.method == 'getStatus') {
              return <String, Object?>{
                'phase': 'installed',
                'homePath': fakeHome.path,
                'workspacePath': fakeWs.path,
              };
            }
            if (call.method == 'getLogs') return const <String>[];
            if (call.method == 'storageStatus') return const <String, Object?>{};
            return null;
          });
      addTearDown(() {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(runtimeChannel, null);
      });

      final container = ProviderContainer();
      addTearDown(container.dispose);

      container.listen(agyConfigProvider, (_, _) {});
      await Future<void>.delayed(const Duration(milliseconds: 120));
      await container.read(agyConfigProvider.notifier).refresh();

      // 1. Custom Agent CRUD
      await container.read(agyConfigProvider.notifier).saveCustomAgent(
        name: 'qa-bot',
        description: 'Runs regression checklists',
        body: '# QA Bot\n\nVerify everything.',
        mainAgent: true,
        subagent: true,
        global: true,
      );
      var cfg = container.read(agyConfigProvider);
      expect(cfg.customAgents.any((a) => a.name == 'qa-bot'), isTrue);
      final qa = cfg.customAgents.firstWhere((a) => a.name == 'qa-bot');
      expect(File(qa.filePath).existsSync(), isTrue);

      await container.read(agyConfigProvider.notifier).deleteCustomAgent(qa);
      expect(
        container.read(agyConfigProvider).customAgents.any((a) => a.name == 'qa-bot'),
        isFalse,
      );

      // 2. Hooks CRUD & toggle
      await container.read(agyConfigProvider.notifier).upsertHookEntry(
        name: 'audit-shell',
        event: 'PreToolUse',
        matcher: 'run_command',
        command: 'echo \'{"decision":"allow"}\'',
        timeout: 12,
        global: true,
      );
      cfg = container.read(agyConfigProvider);
      final hook = cfg.hooks.firstWhere((h) => h.name == 'audit-shell');
      expect(hook.enabled, isTrue);

      await container.read(agyConfigProvider.notifier).setHookEnabled(hook, false);
      expect(
        container
            .read(agyConfigProvider)
            .hooks
            .firstWhere((h) => h.name == 'audit-shell')
            .enabled,
        isFalse,
      );

      await container.read(agyConfigProvider.notifier).deleteHookEntry(hook);
      expect(
        container.read(agyConfigProvider).hooks.any((h) => h.name == 'audit-shell'),
        isFalse,
      );

      // 3. Plugins scaffold, config.json toggle & delete
      await container.read(agyConfigProvider.notifier).createPluginScaffold(
        name: 'team-kit',
        description: 'Shared team kit',
        author: 'AGY',
        global: true,
        includeRules: true,
        includeSkill: true,
        includeHooks: true,
        includeMcp: true,
        includeAgent: true,
      );
      cfg = container.read(agyConfigProvider);
      final plugin = cfg.plugins.firstWhere((p) => p.id == 'team-kit');
      expect(plugin.enabled, isTrue);
      expect(plugin.skillCount, 1);
      expect(plugin.ruleCount, 1);
      expect(plugin.agentCount, 1);
      expect(plugin.hasHooks, isTrue);
      expect(plugin.hasMcp, isTrue);

      await container.read(agyConfigProvider.notifier).setPluginEnabled(plugin, false);
      final configJson = jsonDecode(
        await File('${fakeHome.path}/.gemini/config/config.json').readAsString(),
      ) as Map<String, dynamic>;
      expect((configJson['plugins'] as Map)['team-kit']['enabled'], isFalse);
      expect(
        container
            .read(agyConfigProvider)
            .plugins
            .firstWhere((p) => p.id == 'team-kit')
            .enabled,
        isFalse,
      );

      await container.read(agyConfigProvider.notifier).deletePlugin(plugin);
      expect(
        container.read(agyConfigProvider).plugins.any((p) => p.id == 'team-kit'),
        isFalse,
      );
    });

    test('Slash commands resolve /agents, /hooks, and /plugins', () {
      expect(resolveSlashCommand(builtInAgySlashCommands, 'agents')?.name, 'agents');
      expect(resolveSlashCommand(builtInAgySlashCommands, 'hooks')?.name, 'hooks');
      expect(resolveSlashCommand(builtInAgySlashCommands, 'plugins')?.name, 'plugins');
      expect(resolveSlashCommand(builtInAgySlashCommands, '钩子')?.name, 'hooks');
      expect(resolveSlashCommand(builtInAgySlashCommands, '插件')?.name, 'plugins');
    });

    testWidgets('CustomAgentsPage, HooksPage, and PluginsPage render cleanly', (
      tester,
    ) async {
      await tester.pumpWidget(
        const ProviderScope(child: AgyGoApp(home: CustomAgentsPage())),
      );
      await tester.pumpAndSettle();
      expect(find.text('自定义 Agents'), findsWidgets);

      await tester.pumpWidget(
        const ProviderScope(child: AgyGoApp(home: HooksPage())),
      );
      await tester.pumpAndSettle();
      expect(find.text('生命周期 Hooks'), findsWidgets);

      await tester.pumpWidget(
        const ProviderScope(child: AgyGoApp(home: PluginsPage())),
      );
      await tester.pumpAndSettle();
      expect(find.text('Plugins 插件管理'), findsWidgets);
    });
  });
}
