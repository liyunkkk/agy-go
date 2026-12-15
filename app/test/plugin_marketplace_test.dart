import 'dart:convert';
import 'dart:io';

import 'package:agy_go/app.dart';
import 'package:agy_go/state/agy_config_state.dart';
import 'package:agy_go/state/plugin_detail_state.dart';
import 'package:agy_go/state/plugin_marketplace_state.dart';
import 'package:agy_go/ui/features/agy_customizations_pages.dart';
import 'package:agy_go/ui/features/plugin_brand_icon.dart';
import 'package:agy_go/ui/features/plugin_detail_page.dart';
import 'package:agy_go/ui/features/plugin_readme_image.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_svg/flutter_svg.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  group('Official Antigravity Plugin Marketplace catalog & parsers', () {
    test('curated catalog covers all 135 official plugins with real bundled WebP brand icons', () {
      expect(kCuratedMarketplacePlugins.length, greaterThanOrEqualTo(130));
      final keys = <String>{};
      final shelves = <MarketplaceShelf>{};
      var googleCount = 0;
      var partnerCount = 0;
      for (final p in kCuratedMarketplacePlugins) {
        expect(keys.add('${p.id}@${p.marketplace}'), isTrue, reason: 'Duplicate ${p.id}');
        expect(p.cliCommand, 'agy plugin install ${p.id}@${p.marketplace}');
        expect(
          p.bundledIconAsset,
          'assets/plugin_icons/${p.id}.webp',
          reason: 'Missing bundled brand icon mapping for ${p.id}',
        );
        expect(
          File(p.bundledIconAsset!).existsSync(),
          isTrue,
          reason: 'Missing icon file on disk: ${p.bundledIconAsset}',
        );
        shelves.add(p.shelf);
        if (p.publisher == MarketplacePublisher.google) googleCount++;
        if (p.publisher == MarketplacePublisher.partner) partnerCount++;
      }
      expect(googleCount, greaterThanOrEqualTo(25));
      expect(partnerCount, greaterThanOrEqualTo(100));
      expect(shelves, containsAll(MarketplaceShelf.values));
    });

    test('parseOfficialMarketplaceApiJson merges real logos, authors, repos, and new plugins', () {
      final apiPayload = jsonEncode({
        'plugins': [
          {
            'pluginId': 'firebase',
            'marketplace': kOfficialMarketplace,
            'source': 'google',
            'shelf': 'build-with-google',
            'name': 'Firebase',
            'description': 'Official Firebase backend and security rules plugin.',
            'author': 'Firebase Team',
            'logo': 'https://www.gstatic.com/images/branding/productlogos/firebase/v9/192px.svg',
            'repository': 'https://github.com/firebase/agent-skills',
            'keywords': ['firebase', 'firestore'],
          },
          {
            'pluginId': 'fresh-cloud-tool',
            'marketplace': kPartnersMarketplace,
            'source': 'partner',
            'shelf': 'cloud',
            'name': 'Fresh Cloud Tool',
            'description': 'Deploy edge apps seamlessly.',
            'author': 'Fresh Inc',
            'logo': '/assets/image/blog/marketplace-logos/fresh.svg',
            'homepage': 'https://fresh.example.com',
          },
        ],
      });

      final merged = parseOfficialMarketplaceApiJson(apiPayload);
      final byId = {for (final p in merged) p.id: p};

      expect(byId['firebase']!.zhSubtitle, isNotEmpty);
      expect(byId['firebase']!.author, 'Firebase Team');
      expect(byId['firebase']!.fromLiveSync, isTrue);

      final fresh = byId['fresh-cloud-tool']!;
      expect(fresh.shelf, MarketplaceShelf.cloudHosting);
      expect(fresh.iconUrl, 'https://antigravity.google/assets/image/blog/marketplace-logos/fresh.svg');
      expect(fresh.homepageUrl, 'https://fresh.example.com');
      expect(fresh.publisher, MarketplacePublisher.partner);
    });

    test('parseOfficialMarketplaceHtml merges data-mp-card icons and newly published plugins', () {
      const sampleHtml = '''
        <article class="mp-card" data-mp-card data-plugin-id="brand-new-card"
          data-marketplace="antigravity-plugins-partners" data-shelf="design" data-featured="true">
          <img src="https://www.gstatic.com/antigravity/plugins-partners/brand-new-card/logo.png" data-plugin-logo>
          <h3 class="mp-card-title">Brand New Card</h3>
          <p class="mp-card-desc">Design system sync &amp; token inspector.</p>
        </article>
        <div data-plugin='{"id":"brand-new-gcp","displayName":"Brand New GCP","description":"Fresh official GCP tool","shelf":"Build with Google"}'>
          <a href="antigravity://customizations/marketplaces/antigravity-plugins-official/plugins/brand-new-gcp">Open</a>
        </div>
        <code>agy plugin install firebase@antigravity-plugins-official</code>
        <code>agy plugin install brand-new-partner@antigravity-plugins-partners</code>
        <code>antigravity://plugin/my-first-plugin</code>
        <code>antigravity://plugin/plugin-name</code>
      ''';

      final merged = parseOfficialMarketplaceHtml(sampleHtml);
      final byId = {for (final p in merged) p.id: p};

      expect(byId.containsKey('brand-new-card'), isTrue);
      expect(byId['brand-new-card']!.displayName, 'Brand New Card');
      expect(byId['brand-new-card']!.shelf, MarketplaceShelf.designMedia);
      expect(
        byId['brand-new-card']!.iconUrl,
        'https://www.gstatic.com/antigravity/plugins-partners/brand-new-card/logo.png',
      );
      expect(byId['brand-new-card']!.description, 'Design system sync & token inspector.');

      expect(byId.containsKey('brand-new-gcp'), isTrue);
      expect(byId['brand-new-gcp']!.displayName, 'Brand New GCP');
      expect(byId['brand-new-gcp']!.marketplace, kOfficialMarketplace);
      expect(byId['brand-new-gcp']!.fromLiveSync, isTrue);

      expect(byId.containsKey('brand-new-partner'), isTrue);
      expect(byId['brand-new-partner']!.marketplace, kPartnersMarketplace);
      expect(byId['brand-new-partner']!.publisher, MarketplacePublisher.partner);

      // Curated Chinese subtitle must be preserved when synced.
      expect(byId['firebase']!.zhSubtitle, isNotEmpty);
      expect(byId['firebase']!.fromLiveSync, isTrue);

      // Placeholder documentation examples must be ignored.
      expect(byId.containsKey('my-first-plugin'), isFalse);
      expect(byId.containsKey('plugin-name'), isFalse);
    });

    test('parseCliPluginListJson extracts JSON array even with ANSI banners', () {
      const raw = '''
\x1B[36mChecking plugin registry...\x1B[0m
[
  {
    "name": "flutter",
    "enabled": true,
    "version": "1.0.6",
    "source": "antigravity-plugins-official",
    "path": "/root/.gemini/config/plugins/flutter",
    "skills": ["flutter-add-widget-test", "dart-run-static-analysis"],
    "agents": ["a11y_agent.md"],
    "mcpServers": ["dart-mcp-server"]
  }
]
''';
      final list = parseCliPluginListJson(raw);
      expect(list, hasLength(1));
      expect(list.first.name, 'flutter');
      expect(list.first.enabled, isTrue);
      expect(list.first.version, '1.0.6');
      expect(list.first.sourceLabel, 'Google 官方商店');
      expect(list.first.componentBadges, containsAll(['2 Skills', '1 MCP', '1 Agents']));
    });

    test('normalizePluginInstallTarget strips copied CLI command prefixes and quotes', () {
      expect(
        normalizePluginInstallTarget('  agy plugin install stripe@antigravity-plugins-partners  '),
        'stripe@antigravity-plugins-partners',
      );
      expect(
        normalizePluginInstallTarget('/plugin install "https://github.com/owner/repo"'),
        'https://github.com/owner/repo',
      );
      expect(
        normalizePluginInstallTarget('  ~/my-plugin  '),
        '~/my-plugin',
      );
    });
  });

  group('Plugin rich detail inspection (README, images, skills, MCP & permissions)', () {
    test('resolves GitHub raw base URLs, rewrites image paths, and filters badges', () {
      expect(
        resolveGitHubRawBaseUrl('https://github.com/flutter/agent-plugins'),
        'https://raw.githubusercontent.com/flutter/agent-plugins/HEAD',
      );
      expect(
        resolveGitHubRawBaseUrl('https://github.com/org/repo/tree/main/plugins/demo'),
        'https://raw.githubusercontent.com/org/repo/main/plugins/demo',
      );

      const rawMd = '''
# Demo Plugin
![Build Status](https://img.shields.io/badge/build-passing-green)
![Cover](https://github.com/upstash/context7/blob/master/public/cover.png?raw=true)
<picture><source media="(prefers-color-scheme: dark)" srcset="assets/dark.png"><img src="./assets/demo-ui.png" alt="Dashboard Screenshot"></picture>
<img src="docs/architecture.webp" alt="Architecture Flow" width="600" />
''';
      final rewritten = rewriteReadmeImageUrls(
        rawMd,
        baseUrl: 'https://raw.githubusercontent.com/org/repo/HEAD',
      );
      expect(
        rewritten,
        contains('![Cover](https://raw.githubusercontent.com/upstash/context7/master/public/cover.png)'),
      );
      expect(
        rewritten,
        contains('![Dashboard Screenshot](https://raw.githubusercontent.com/org/repo/HEAD/assets/demo-ui.png)'),
      );
      expect(
        rewritten,
        contains('![Architecture Flow](https://raw.githubusercontent.com/org/repo/HEAD/docs/architecture.webp)'),
      );
      expect(rewritten.contains('<picture>'), isFalse);

      final previews = extractPreviewImagesFromMarkdown(rewritten);
      expect(previews, hasLength(3));
      expect(previews[0].alt, 'Cover');
      expect(previews[1].alt, 'Dashboard Screenshot');
      expect(previews[2].alt, 'Architecture Flow');
    });

    test('parses Shields.io badges (offline URL & live SVG) and sanitizes SVGs for flutter_svg', () {
      final claudeBadge = parseShieldsBadgeMeta(
        'https://img.shields.io/badge/Add_to-Claude-1C1917?style=for-the-badge&logo=claude',
      );
      expect(claudeBadge, isNotNull);
      expect(claudeBadge!.leftLabel, 'Add to');
      expect(claudeBadge.rightLabel, 'Claude');
      expect(claudeBadge.rightColorHex, '1C1917');

      final liveNpm = parseShieldsBadgeMeta(
        'https://img.shields.io/npm/v/%40upstash%2Fcontext7-mcp?color=red',
        svgBody:
            '<svg xmlns="http://www.w3.org/2000/svg"><title>npm: v4.9.9</title>'
            '<rect width="35" height="20" fill="#555"/>'
            '<rect x="35" width="45" height="20" fill="#dd4343"/></svg>',
      );
      expect(liveNpm, isNotNull);
      expect(liveNpm!.leftLabel, 'npm');
      expect(liveNpm.rightLabel, 'v4.9.9');
      expect(liveNpm.rightColorHex, 'DD4343');

      const dirtySvg =
          '<svg width="80" height="20"><filter id="b"><feGaussianBlur/></filter>'
          '<g filter="url(#b)"><image href="data:image/svg+xml;base64,AAAA" width="14" height="14"/>'
          '<rect width="80" height="20" fill="#000"/></g></svg>';
      final cleaned = sanitizeSvgForFlutter(dirtySvg);
      expect(cleaned.contains('<filter'), isFalse);
      expect(cleaned.contains('filter="url(#b)"'), isFalse);
      expect(cleaned.contains('data:image/svg+xml'), isFalse);
      expect(cleaned.contains('<rect width="80"'), isTrue);
    });

    test('inspectPluginDetail scans local plugin skills, MCP servers, hooks, rules, README & images', () async {
      final tmp = await Directory.systemTemp.createTemp('agy_plugin_detail_test_');
      addTearDown(() async {
        if (await tmp.exists()) await tmp.delete(recursive: true);
      });

      final dir = Directory('${tmp.path}/acme-plugin')..createSync(recursive: true);
      Directory('${dir.path}/.antigravity-plugin').createSync(recursive: true);
      Directory('${dir.path}/assets').createSync(recursive: true);
      Directory('${dir.path}/skills/deploy-app').createSync(recursive: true);
      Directory('${dir.path}/agents').createSync(recursive: true);
      Directory('${dir.path}/rules').createSync(recursive: true);

      File('${dir.path}/assets/logo.png').writeAsBytesSync([0x89, 0x50, 0x4E, 0x47]);
      File('${dir.path}/.antigravity-plugin/plugin.json').writeAsStringSync(jsonEncode({
        'name': 'acme-plugin',
        'displayName': 'Acme Cloud',
        'version': '2.3.0',
        'license': 'Apache-2.0',
        'logo': 'assets/logo.png',
        'author': {'name': 'Acme Corp', 'url': 'https://acme.example.com'},
        'suggestedPrompts': ['List failing Acme deployments'],
      }));
      File('${dir.path}/README.md').writeAsStringSync(
        '# Acme Cloud\n\n![Acme Overview](./assets/screenshot.png)\n\nDeploy apps fast.',
      );
      File('${dir.path}/skills/deploy-app/SKILL.md').writeAsStringSync('''
---
name: deploy-app
description: >-
  Deploy the current branch to Acme staging and verify health checks.
---
Run deployment steps.
''');
      File('${dir.path}/mcp_config.json').writeAsStringSync(jsonEncode({
        'mcpServers': {
          'cloud': {
            'serverUrl': 'https://mcp.acme.example.com',
            'oauth': {'scopes': ['deployments:read', 'deployments:write']},
            'variables': [
              {'name': 'ACME_TOKEN', 'label': 'Acme Token', 'required': true},
            ],
          },
          'local_cli': {
            'command': 'npx',
            'args': ['-y', 'acme-mcp-cli'],
          },
        },
      }));
      File('${dir.path}/hooks.json').writeAsStringSync(jsonEncode({
        'hooks': {
          'PreToolUse': [
            {
              'matcher': 'Bash',
              'hooks': [
                {'type': 'command', 'command': './scripts/check-prod.sh'},
              ],
            },
          ],
        },
      }));
      File('${dir.path}/agents/auditor.md').writeAsStringSync(
        '---\nname: security-auditor\ndescription: Audits IAM configs\n---\nBody',
      );
      File('${dir.path}/rules/AGENTS.md').writeAsStringSync(
        '---\nname: acme-rules\ndescription: Always verify staging first\n---\nBody',
      );

      const entry = MarketplacePluginEntry(
        id: 'acme-plugin',
        marketplace: kPartnersMarketplace,
        displayName: 'Acme Cloud',
        zhSubtitle: 'Acme 云部署',
        description: 'Deploy to Acme Cloud.',
        publisher: MarketplacePublisher.partner,
        shelf: MarketplaceShelf.cloudHosting,
      );
      final local = AgyPluginItem(
        id: 'acme-plugin',
        name: 'Acme Cloud',
        description: 'Deploy to Acme Cloud.',
        version: '2.3.0',
        dirPath: dir.path,
        manifestPath: '${dir.path}/.antigravity-plugin/plugin.json',
        scope: 'global',
        enabled: true,
      );

      final detail = await inspectPluginDetail(
        entry,
        localPlugin: local,
        allowNetwork: false,
      );

      expect(detail.sourceMode, 'local');
      expect(detail.version, '2.3.0');
      expect(detail.license, 'Apache-2.0');
      expect(detail.authorName, 'Acme Corp');
      expect(detail.localIconPath, '${dir.path}/assets/logo.png');
      expect(detail.suggestedPrompts, contains('List failing Acme deployments'));
      expect(detail.previewImages.single.url, 'file://${dir.path}/assets/screenshot.png');
      expect(detail.skills.single.slashCommand, '/deploy-app');
      expect(detail.skills.single.description, contains('Acme staging'));
      expect(detail.mcpServers, hasLength(2));
      expect(detail.hooks.single.event, 'PreToolUse');
      expect(detail.hooks.single.isShellCommand, isTrue);
      expect(detail.agents.single.name, 'security-auditor');
      expect(detail.rules.single.isAlwaysOn, isTrue);
      expect(
        detail.permissions.any((p) => p.level == PluginPermissionLevel.elevated),
        isTrue,
      );
      expect(
        detail.permissions.any((p) => p.category.contains('OAuth')),
        isTrue,
      );
    });
  });

  group('Plugin credential inspection & namespaced MCP persistence', () {
    test('inspects mcp_config.json variables, oauth, auth.json and writes namespaced override', () async {
      final tmp = await Directory.systemTemp.createTemp('agy_plugin_cred_test_');
      addTearDown(() async {
        if (await tmp.exists()) await tmp.delete(recursive: true);
      });

      final pluginDir = Directory('${tmp.path}/plugins/demo-mcp');
      await pluginDir.create(recursive: true);
      await File('${pluginDir.path}/mcp_config.json').writeAsString(jsonEncode({
        'mcpServers': {
          'api': {
            'serverUrl': 'https://\${DEMO_HOST}/mcp',
            'headers': {
              'Authorization': 'Bearer \${DEMO_API_TOKEN}',
            },
            'variables': [
              {
                'name': 'DEMO_API_TOKEN',
                'label': 'Demo API Token',
                'description': 'Create a token in Demo settings',
                'helpUrl': 'https://example.com/tokens',
                'required': true,
              },
              {
                'name': 'DEMO_HOST',
                'label': 'Server Host',
                'default': 'mcp.example.com',
                'secret': false,
                'required': true,
              },
            ],
          },
          'oauth_srv': {
            'serverUrl': 'https://oauth.example.com/mcp',
            'oauth': {'clientId': 'demo-client-id'},
          },
        },
      }));
      await File('${pluginDir.path}/auth.json').writeAsString(jsonEncode({
        'providers': [
          {
            'envVar': 'OPTIONAL_EXTRA_KEY',
            'label': 'Optional Extra Key',
            'optional': true,
          },
        ],
      }));

      final cfgPath = '${tmp.path}/config.json';
      final mcpPath = '${tmp.path}/mcp_config.json';
      await File(mcpPath).writeAsString(jsonEncode({
        'mcpServers': {
          'existing_user_server': {'serverUrl': 'https://keep.me/mcp'},
        },
      }));

      final spec = await inspectPluginCredentials(
        pluginId: 'demo-mcp',
        pluginDir: pluginDir.path,
        globalConfigJsonPath: cfgPath,
      );
      expect(spec.hasVariables, isTrue);
      expect(spec.hasOAuth, isTrue);
      expect(spec.missingRequiredVariables, isTrue);
      expect(spec.variables.map((v) => v.name), containsAll(['DEMO_API_TOKEN', 'DEMO_HOST', 'OPTIONAL_EXTRA_KEY']));
      expect(spec.variables.firstWhere((v) => v.name == 'DEMO_HOST').secret, isFalse);
      expect(spec.variables.firstWhere((v) => v.name == 'OPTIONAL_EXTRA_KEY').required, isFalse);
      expect(spec.oauthServers.single.serverKey, 'oauth_srv');

      await persistPluginCredentials(
        pluginId: 'demo-mcp',
        pluginDir: pluginDir.path,
        globalConfigJsonPath: cfgPath,
        globalMcpConfigPath: mcpPath,
        values: {
          'DEMO_API_TOKEN': 'tok_secret_123',
          'DEMO_HOST': 'api.demo.dev',
        },
      );

      final savedCfg = jsonDecode(await File(cfgPath).readAsString()) as Map<String, Object?>;
      final pluginsCfg = savedCfg['plugins'] as Map<String, Object?>;
      final demoCfg = pluginsCfg['demo-mcp'] as Map<String, Object?>;
      expect(demoCfg['enabled'], isTrue);
      expect((demoCfg['variables'] as Map)['DEMO_API_TOKEN'], 'tok_secret_123');

      final savedMcp = jsonDecode(await File(mcpPath).readAsString()) as Map<String, Object?>;
      final servers = savedMcp['mcpServers'] as Map<String, Object?>;
      expect(servers.containsKey('existing_user_server'), isTrue);
      final override = servers['demo-mcp_api'] as Map<String, Object?>;
      expect(override['serverUrl'], 'https://api.demo.dev/mcp');
      expect((override['headers'] as Map)['Authorization'], 'Bearer tok_secret_123');
      expect(override.containsKey('variables'), isFalse);

      final reloaded = await inspectPluginCredentials(
        pluginId: 'demo-mcp',
        pluginDir: pluginDir.path,
        globalConfigJsonPath: cfgPath,
      );
      expect(reloaded.missingRequiredVariables, isFalse);
      expect(reloaded.savedValues['DEMO_API_TOKEN'], 'tok_secret_123');
    });
  });

  group('PluginsPage Marketplace UI', () {
    testWidgets('renders official Marketplace, filters catalog, and dispatches install commands', (
      tester,
    ) async {
      final tmpDir = Directory.systemTemp.createTempSync('agy_mp_ui_test_');
      addTearDown(() {
        if (tmpDir.existsSync()) tmpDir.deleteSync(recursive: true);
      });
      final fakeHome = Directory('${tmpDir.path}/home')..createSync();
      final fakeWs = Directory('${fakeHome.path}/workspace')..createSync();

      final pluginCommands = <List<String>>[];
      const runtimeChannel = MethodChannel('agy/runtime');
      const runtimeEventsChannel = MethodChannel('agy/runtime/events');
      const phoneEventsChannel = MethodChannel('agy/phone/events');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(runtimeEventsChannel, (_) async => null);
      messenger.setMockMethodCallHandler(phoneEventsChannel, (_) async => null);
      messenger.setMockMethodCallHandler(runtimeChannel, (call) async {
        if (call.method == 'getStatus') {
          return <String, Object?>{
            'phase': 'installed',
            'appineInstalled': true,
            'homePath': fakeHome.path,
            'workspacePath': fakeWs.path,
          };
        }
        if (call.method == 'getLogs') return const <String>[];
        if (call.method == 'storageStatus') return const <String, Object?>{};
        if (call.method == 'runPluginCommand') {
          final args = List<String>.from(
            (call.arguments as Map)['args'] as List,
          );
          pluginCommands.add(args);
          if (args.first == 'list') {
            return {'exitCode': 0, 'stdout': '[]', 'stderr': ''};
          }
          return {
            'exitCode': 0,
            'stdout': 'Installed plugin "flutter" from antigravity-plugins-official',
            'stderr': '',
          };
        }
        return null;
      });
      addTearDown(() {
        messenger.setMockMethodCallHandler(runtimeChannel, null);
        messenger.setMockMethodCallHandler(runtimeEventsChannel, null);
        messenger.setMockMethodCallHandler(phoneEventsChannel, null);
      });

      Future<void> drainAsync() async {
        for (var i = 0; i < 10; i++) {
          await tester.pump(const Duration(milliseconds: 20));
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 10)),
          );
        }
        await tester.pumpAndSettle();
      }

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            pluginDetailAllowNetworkProvider.overrideWithValue(false),
          ],
          child: const AgyGoApp(home: PluginsPage()),
        ),
      );
      await drainAsync();

      // Default tab is the official Marketplace with both Featured and More Plugins visible.
      expect(find.text('Plugins 插件管理'), findsWidgets);
      expect(find.byKey(const ValueKey('marketplace-plugin-flutter')), findsOneWidget);
      expect(find.byKey(const ValueKey('marketplace-plugin-firebase')), findsOneWidget);
      expect(
        find.byKey(const ValueKey('marketplace-more-plugins-card')),
        findsOneWidget,
      );
      expect(find.byKey(const ValueKey('marketplace-plugin-looker')), findsOneWidget);
      expect(find.byKey(const ValueKey('marketplace-plugin-n8n-skills')), findsOneWidget);
      expect(
        find.byKey(const ValueKey('marketplace-plugin-descrybe-legal-engine')),
        findsOneWidget,
      );
      expect(find.byKey(const ValueKey('marketplace-plugin-meshy')), findsOneWidget);
      expect(find.byType(PluginBrandIcon), findsWidgets);
      expect(find.byKey(const ValueKey('plugin-brand-icon-flutter')), findsOneWidget);
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('plugin-brand-icon-flutter')),
          matching: find.byType(Image),
        ),
        findsOneWidget,
      );

      // Tapping a plugin card opens the full Desktop-parity PluginDetailPage.
      await tester.tap(find.byKey(const ValueKey('marketplace-plugin-flutter')));
      await drainAsync();
      expect(find.byType(PluginDetailPage), findsOneWidget);
      expect(find.textContaining('示例指令'), findsOneWidget);
      await tester.scrollUntilVisible(
        find.textContaining('它会做什么'),
        200,
        scrollable: find.byType(Scrollable).first,
      );
      expect(find.textContaining('它会做什么'), findsOneWidget);

      // Switch to Permissions & MCP tab and verify transparent permission disclosure.
      await tester.tap(find.textContaining('权限 ('));
      await tester.pumpAndSettle();
      await tester.scrollUntilVisible(
        find.text('权限与安全访问说明'),
        200,
        scrollable: find.byType(Scrollable).first,
      );
      expect(find.text('权限与安全访问说明'), findsOneWidget);
      await tester.scrollUntilVisible(
        find.textContaining('手机端运行说明'),
        200,
        scrollable: find.byType(Scrollable).first,
      );
      expect(find.textContaining('手机端运行说明'), findsOneWidget);

      // Navigate back to PluginsPage.
      final nav = tester.state<NavigatorState>(find.byType(Navigator).first);
      nav.pop();
      await tester.pumpAndSettle();

      // Search filters down to matching official/partner plugins.
      await tester.enterText(
        find.byKey(const ValueKey('marketplace-search-input')),
        'Supabase',
      );
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('marketplace-plugin-supabase')), findsOneWidget);
      expect(find.byKey(const ValueKey('marketplace-plugin-firebase')), findsNothing);

      // Clear search and tap install on Dart and Flutter.
      await tester.enterText(
        find.byKey(const ValueKey('marketplace-search-input')),
        '',
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('marketplace-install-flutter')));
      await drainAsync();

      expect(
        pluginCommands.any(
          (cmd) =>
              cmd.length == 2 &&
              cmd[0] == 'install' &&
              cmd[1] == 'flutter@antigravity-plugins-official',
        ),
        isTrue,
      );

      // Switch to Custom tab and install via GitHub URL.
      await tester.tap(find.text('自定义'));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const ValueKey('custom-plugin-target-input')),
        'https://github.com/google-gemini/gemini-skills',
      );
      await tester.tap(find.byKey(const ValueKey('custom-plugin-install-btn')));
      await drainAsync();

      expect(
        pluginCommands.any(
          (cmd) =>
              cmd.length == 2 &&
              cmd[0] == 'install' &&
              cmd[1] == 'https://github.com/google-gemini/gemini-skills',
        ),
        isTrue,
      );
    });

    testWidgets('PluginReadmeImage renders Shields.io badges and SVG data URIs cleanly without broken icons', (
      tester,
    ) async {
      final svgDataUri =
          'data:image/svg+xml;base64,${base64Encode(utf8.encode('<svg xmlns="http://www.w3.org/2000/svg" width="80" height="80" viewBox="0 0 80 80"><circle cx="40" cy="40" r="36" fill="#4285F4"/></svg>'))}';

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            pluginDetailAllowNetworkProvider.overrideWithValue(false),
          ],
          child: AgyGoApp(
            home: Scaffold(
              body: Column(
                children: [
                  const PluginReadmeImage(
                    imageUrl:
                        'https://img.shields.io/badge/Add_to-Claude-1C1917?style=for-the-badge&logo=claude',
                  ),
                  PluginReadmeImage(imageUrl: svgDataUri),
                ],
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('Add to'), findsOneWidget);
      expect(find.text('Claude'), findsOneWidget);
      expect(find.byType(SvgPicture), findsOneWidget);
      expect(find.textContaining('img.shields'), findsNothing);
    });
  });
}
