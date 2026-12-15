import 'dart:convert';
import 'dart:io';

import 'package:agy_go/app.dart';
import 'package:agy_go/runtime/runtime_models.dart';
import 'package:agy_go/state/agy_config_state.dart';
import 'package:agy_go/state/plugin_detail_state.dart';
import 'package:agy_go/state/plugin_marketplace_state.dart';
import 'package:agy_go/state/plugin_preflight.dart';
import 'package:agy_go/ui/chat/visual_cards/visual_card_parser.dart';
import 'package:agy_go/ui/chat/visual_cards/visual_card_view.dart';
import 'package:agy_go/ui/features/plugin_detail_page.dart';
import 'package:agy_go/ui/features/plugin_marketplace_view.dart';
import 'package:agy_go/ui/features/plugin_runtime_deps_sheet.dart';
import 'package:flutter/services.dart' show MethodChannel;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

String _hex(List<int> bytes) =>
    bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();

/// Real loopback HTTP client override so loopback `HttpServer` tests aren't
/// intercepted by `TestWidgetsFlutterBinding`'s mock 400 HTTP client.
class _DirectLoopbackHttpOverrides extends HttpOverrides {}

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });
  group('Pure-Dart SHA-256 & PKCE S256', () {
    test('matches NIST FIPS 180-4 SHA-256 vectors', () {
      expect(
        _hex(sha256Bytes(const [])),
        'e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855',
      );
      expect(
        _hex(sha256Bytes(utf8.encode('abc'))),
        'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad',
      );
      expect(
        _hex(
          sha256Bytes(
            utf8.encode(
              'abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq',
            ),
          ),
        ),
        '248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1',
      );
    });

    test('matches RFC 7636 Appendix B PKCE S256 test vector', () {
      const verifier = 'dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk';
      expect(
        computePkceS256Challenge(verifier),
        'E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM',
      );
    });

    test('parses Cloudflare-style WWW-Authenticate challenge', () {
      const header =
          'Bearer realm="OAuth", resource_metadata="https://mcp.cloudflare.com/.well-known/oauth-protected-resource/mcp", scope="user:read account:read"';
      final params = parseWwwAuthenticateParams(header);
      expect(params['realm'], 'OAuth');
      expect(
        params['resource_metadata'],
        'https://mcp.cloudflare.com/.well-known/oauth-protected-resource/mcp',
      );
      expect(params['scope'], 'user:read account:read');
    });
  });

  group('MCP OAuth 2.1 end-to-end discovery, DCR, loopback callback, and refresh', () {
    test('completes full OAuth 2.1 PKCE+DCR flow, persists agy format, and silently refreshes', () async {
      await HttpOverrides.runWithHttpOverrides(() async {
        final tmpHome = await Directory.systemTemp.createTemp('agy-oauth-e2e-');
        final mockServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() async {
          await mockServer.close(force: true);
          if (await tmpHome.exists()) {
            await tmpHome.delete(recursive: true);
          }
        });

        final origin = 'http://127.0.0.1:${mockServer.port}';
        final mcpUrl = '$origin/mcp';
        String? registeredClientId;
        String? registeredRedirectUri;
        String? lastRefreshGrant;

        mockServer.listen((req) async {
          final path = req.uri.path;
          if (req.method == 'POST' && path == '/mcp') {
            req.response.statusCode = HttpStatus.unauthorized;
            req.response.headers.set(
              'www-authenticate',
              'Bearer realm="OAuth", resource_metadata="$origin/.well-known/oauth-protected-resource/mcp", scope="workers:read account:read"',
            );
            await req.response.close();
            return;
          }
          if (req.method == 'GET' &&
              path == '/.well-known/oauth-protected-resource/mcp') {
            req.response.headers.contentType = ContentType.json;
            req.response.write(
              jsonEncode({
                'resource': mcpUrl,
                'authorization_servers': [origin],
              }),
            );
            await req.response.close();
            return;
          }
          if (req.method == 'GET' &&
              path == '/.well-known/oauth-authorization-server') {
            req.response.headers.contentType = ContentType.json;
            req.response.write(
              jsonEncode({
                'issuer': origin,
                'authorization_endpoint': '$origin/authorize',
                'token_endpoint': '$origin/token',
                'registration_endpoint': '$origin/register',
                'code_challenge_methods_supported': ['S256'],
              }),
            );
            await req.response.close();
            return;
          }
          if (req.method == 'POST' && path == '/register') {
            final body =
                jsonDecode(await utf8.decoder.bind(req).join()) as Map;
            registeredRedirectUri =
                (body['redirect_uris'] as List).first.toString();
            registeredClientId = 'dcr_client_42';
            req.response.statusCode = HttpStatus.created;
            req.response.headers.contentType = ContentType.json;
            req.response.write(jsonEncode({'client_id': registeredClientId}));
            await req.response.close();
            return;
          }
          if (req.method == 'POST' && path == '/token') {
            final raw = await utf8.decoder.bind(req).join();
            final form = Uri.splitQueryString(raw);
            if (form['grant_type'] == 'authorization_code') {
              expect(form['code'], 'cf_auth_code_999');
              expect(form['client_id'], registeredClientId);
              expect(form['redirect_uri'], registeredRedirectUri);
              expect((form['code_verifier'] ?? '').length, greaterThanOrEqualTo(43));
              req.response.headers.contentType = ContentType.json;
              req.response.write(
                jsonEncode({
                  'access_token': 'cf_access_initial',
                  'refresh_token': 'cf_refresh_1',
                  'token_type': 'Bearer',
                  'expires_in': 60, // within 5-minute refresh window
                  'scope': 'workers:read account:read',
                }),
              );
            } else if (form['grant_type'] == 'refresh_token') {
              lastRefreshGrant = form['refresh_token'];
              req.response.headers.contentType = ContentType.json;
              req.response.write(
                jsonEncode({
                  'access_token': 'cf_access_refreshed',
                  'token_type': 'Bearer',
                  'expires_in': 3600,
                }),
              );
            } else {
              req.response.statusCode = HttpStatus.badRequest;
            }
            await req.response.close();
            return;
          }
          req.response.statusCode = HttpStatus.notFound;
          await req.response.close();
        });

        // 1. Start OAuth session (discovers PRM + AS metadata + runs DCR)
        final session = await McpOAuthSession.start(
          serverUrl: mcpUrl,
          allowLoopbackHttp: true,
        );
        expect(session.authorizationUri.host, '127.0.0.1');
        expect(session.authorizationUri.path, '/authorize');
        expect(session.authorizationUri.queryParameters['client_id'], 'dcr_client_42');
        expect(session.authorizationUri.queryParameters['code_challenge_method'], 'S256');
        expect(session.authorizationUri.queryParameters['scope'], 'workers:read account:read');
        expect(session.authorizationUri.queryParameters['resource'], mcpUrl);

        // 2. Simulate external browser completing login and hitting loopback callback
        final tokenFuture = session.waitForToken(timeout: const Duration(seconds: 5));
        final callbackClient = HttpClient();
        try {
          final cbUri = Uri.parse(session.redirectUri).replace(
            queryParameters: {
              'code': 'cf_auth_code_999',
              'state': session.expectedState,
            },
          );
          final cbReq = await callbackClient.getUrl(cbUri);
          final cbResp = await cbReq.close();
          expect(cbResp.statusCode, HttpStatus.ok);
          await cbResp.drain<void>();
        } finally {
          callbackClient.close(force: true);
        }

        final record = await tokenFuture;
        expect(record.accessToken, 'cf_access_initial');
        expect(record.refreshToken, 'cf_refresh_1');
        expect(record.needsRefresh, isTrue);

        // 3. Persist to agy CLI token store + global mcp_config.json
        final globalMcpPath = '${tmpHome.path}/.gemini/config/mcp_config.json';
        await saveMcpOAuthToken(homePath: tmpHome.path, record: record);
        await persistPluginMcpAuthOverride(
          globalMcpConfigPath: globalMcpPath,
          pluginId: 'cloudflare',
          serverKey: 'cloudflare',
          serverUrl: mcpUrl,
          authorizationHeader: record.authorizationHeader,
        );

        final rawTokens =
            jsonDecode(
              await File(mcpOAuthTokensPathForHome(tmpHome.path)).readAsString(),
            ) as Map<String, Object?>;
        final savedEntry = rawTokens[mcpUrl] as Map<String, Object?>;
        expect(savedEntry['client_id'], 'dcr_client_42');
        expect((savedEntry['token'] as Map)['access_token'], 'cf_access_initial');

        // 4. Silent refresh updates BOTH mcp_oauth_tokens.json and mcp_config.json
        final refreshedCount = await refreshExpiredMcpOAuthTokens(
          homePath: tmpHome.path,
          globalMcpConfigPath: globalMcpPath,
          allowLoopbackHttp: true,
        );
        expect(refreshedCount, 1);
        expect(lastRefreshGrant, 'cf_refresh_1');

        final reloadedTokens = await readMcpOAuthTokens(tmpHome.path);
        expect(reloadedTokens[mcpUrl]?.accessToken, 'cf_access_refreshed');
        expect(reloadedTokens[mcpUrl]?.refreshToken, 'cf_refresh_1');

        final reloadedMcp =
            jsonDecode(await File(globalMcpPath).readAsString()) as Map<String, Object?>;
        final cfEntry =
            (reloadedMcp['mcpServers'] as Map)['cloudflare'] as Map<String, Object?>;
        expect(
          (cfEntry['headers'] as Map)['Authorization'],
          'Bearer cf_access_refreshed',
        );
      }, _DirectLoopbackHttpOverrides());
    });

    test('supports manual callback paste and rejects mismatched state', () async {
      await HttpOverrides.runWithHttpOverrides(() async {
        final mockServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() async => mockServer.close(force: true));
        final origin = 'http://127.0.0.1:${mockServer.port}';

        mockServer.listen((req) async {
          if (req.uri.path == '/.well-known/oauth-authorization-server') {
            req.response.headers.contentType = ContentType.json;
            req.response.write(
              jsonEncode({
                'authorization_endpoint': '$origin/authorize',
                'token_endpoint': '$origin/token',
              }),
            );
          } else if (req.uri.path == '/token') {
            req.response.headers.contentType = ContentType.json;
            req.response.write(
              jsonEncode({
                'access_token': 'manual_access_tok',
                'token_type': 'Bearer',
              }),
            );
          } else {
            req.response.statusCode = HttpStatus.notFound;
          }
          await req.response.close();
        });

        final session = await McpOAuthSession.start(
          serverUrl: '$origin/mcp',
          clientId: 'static_client',
          allowLoopbackHttp: true,
        );

        expect(
          () => session.submitManualCallback(
            'http://127.0.0.1:9999/callback?code=abc&state=wrong_state',
          ),
          throwsA(isA<McpOAuthException>()),
        );

        final fut = session.waitForToken(timeout: const Duration(seconds: 5));
        session.submitManualCallback(
          'http://127.0.0.1:9999/callback?code=good_code&state=${session.expectedState}',
        );
        final rec = await fut;
        expect(rec.accessToken, 'manual_access_tok');
      }, _DirectLoopbackHttpOverrides());
    });
  });

  group('Cloudflare & OAuth plugin credential detection + UI', () {
    test('detects Cloudflare implicit OAuth remote MCP and tracks live authorized state', () async {
      final tmp = await Directory.systemTemp.createTemp('agy-cf-plugin-');
      addTearDown(() async {
        if (await tmp.exists()) await tmp.delete(recursive: true);
      });

      final pluginDir = Directory('${tmp.path}/.gemini/config/plugins/cloudflare');
      await pluginDir.create(recursive: true);
      await File('${pluginDir.path}/mcp_config.json').writeAsString(
        jsonEncode({
          'mcpServers': {
            'cloudflare': {'serverUrl': 'https://mcp.cloudflare.com/mcp'},
          },
        }),
      );

      final cfgPath = '${tmp.path}/.gemini/config/config.json';
      final mcpPath = '${tmp.path}/.gemini/config/mcp_config.json';

      // Even without an explicit `oauth` block, Cloudflare is recognized as OAuth.
      final specBefore = await inspectPluginCredentials(
        pluginId: 'cloudflare',
        pluginDir: pluginDir.path,
        globalConfigJsonPath: cfgPath,
        globalMcpConfigPath: mcpPath,
        homePath: tmp.path,
        mobileCompatHint: PluginMobileCompat.oauth,
      );
      expect(specBefore.hasAnyAuth, isTrue);
      expect(specBefore.hasOAuth, isTrue);
      expect(specBefore.hasUnauthorizedOAuth, isTrue);
      expect(specBefore.oauthServers.single.serverKey, 'cloudflare');
      expect(
        specBefore.oauthServers.single.serverUrl,
        'https://mcp.cloudflare.com/mcp',
      );
      expect(specBefore.oauthServers.single.supportsInAppOAuth, isTrue);
      expect(specBefore.oauthServers.single.authorized, isFalse);

      // parseMcpServersFromJson also detects requiresOAuth == true for detail page.
      final detailServers = parseMcpServersFromJson(
        await File('${pluginDir.path}/mcp_config.json').readAsString(),
        pluginId: 'cloudflare',
      );
      expect(detailServers.single.requiresOAuth, isTrue);
      expect(detailServers.single.namespacedKey, 'cloudflare');

      // After writing OAuth token, live status flips to authorized == true.
      await saveMcpOAuthToken(
        homePath: tmp.path,
        record: const McpOAuthTokenRecord(
          serverUrl: 'https://mcp.cloudflare.com/mcp',
          accessToken: 'cf_live_token',
          refreshToken: 'cf_refresh',
        ),
      );
      final specAfter = await inspectPluginCredentials(
        pluginId: 'cloudflare',
        pluginDir: pluginDir.path,
        globalConfigJsonPath: cfgPath,
        globalMcpConfigPath: mcpPath,
        homePath: tmp.path,
        mobileCompatHint: PluginMobileCompat.oauth,
      );
      expect(specAfter.hasUnauthorizedOAuth, isFalse);
      expect(specAfter.oauthServers.single.authorized, isTrue);
      expect(specAfter.oauthServers.single.hasRefreshToken, isTrue);
    });

    test('OAuth-tagged CLI plugin (e.g. gdrive) never reports "无需额外凭据"', () async {
      final tmp = await Directory.systemTemp.createTemp('agy-gdrive-plugin-');
      addTearDown(() async {
        if (await tmp.exists()) await tmp.delete(recursive: true);
      });
      final pluginDir = Directory('${tmp.path}/gdrive');
      await pluginDir.create(recursive: true);

      final spec = await inspectPluginCredentials(
        pluginId: 'gdrive',
        pluginDir: pluginDir.path,
        globalConfigJsonPath: '${tmp.path}/config.json',
        mobileCompatHint: PluginMobileCompat.oauth,
      );
      expect(spec.hasAnyAuth, isTrue);
      expect(spec.hasOAuth, isTrue);
      expect(spec.oauthServers.single.isCliAuth, isTrue);
    });

    testWidgets(
      'Cloudflare credential sheet renders Browser OAuth login + manual Bearer fallback (never "无需额外凭据")',
      (tester) async {
        final tmp = Directory.systemTemp.createTempSync('agy-cf-sheet-');
        addTearDown(() {
          if (tmp.existsSync()) tmp.deleteSync(recursive: true);
        });
        final pluginDir = Directory('${tmp.path}/.gemini/config/plugins/cloudflare')
          ..createSync(recursive: true);
        File('${pluginDir.path}/mcp_config.json').writeAsStringSync(
          jsonEncode({
            'mcpServers': {
              'cloudflare': {'serverUrl': 'https://mcp.cloudflare.com/mcp'},
            },
          }),
        );
        final cfgPath = '${tmp.path}/.gemini/config/config.json';
        final mcpPath = '${tmp.path}/.gemini/config/mcp_config.json';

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
              'homePath': tmp.path,
              'workspacePath': '${tmp.path}/workspace',
            };
          }
          if (call.method == 'getLogs') return const <String>[];
          if (call.method == 'storageStatus') return const <String, Object?>{};
          if (call.method == 'runPluginCommand') {
            return {'exitCode': 0, 'stdout': '[]', 'stderr': ''};
          }
          return null;
        });
        addTearDown(() {
          messenger.setMockMethodCallHandler(runtimeChannel, null);
          messenger.setMockMethodCallHandler(runtimeEventsChannel, null);
          messenger.setMockMethodCallHandler(phoneEventsChannel, null);
        });

        Future<void> pumpUntil(Finder finder, {int maxTries = 60}) async {
          for (var i = 0; i < maxTries; i++) {
            await tester.pump(const Duration(milliseconds: 25));
            if (finder.evaluate().isNotEmpty) return;
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 10)),
            );
          }
          await tester.pump(const Duration(milliseconds: 200));
        }

        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              agyConfigProvider.overrideWith(
                () => _StubAgyConfigNotifier(cfgPath),
              ),
            ],
            child: AgyGoApp(
              home: Scaffold(
                body: Consumer(
                  builder: (context, ref, _) => Center(
                    child: FilledButton(
                      key: const ValueKey('open-cf-sheet'),
                      onPressed: () => showPluginCredentialsSheet(
                        context,
                        ref,
                        pluginId: 'cloudflare',
                        displayName: 'Cloudflare',
                        pluginDir: pluginDir.path,
                        mobileCompat: PluginMobileCompat.oauth,
                      ),
                      child: const Text('Open'),
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
        await pumpUntil(find.byKey(const ValueKey('open-cf-sheet')));

        await tester.tap(find.byKey(const ValueKey('open-cf-sheet')));
        await pumpUntil(find.text('浏览器 OAuth 一键登录'));
        await tester.pump(const Duration(milliseconds: 500));

        expect(find.text('无需额外凭据'), findsNothing);
        expect(find.text('浏览器 OAuth 一键登录'), findsOneWidget);
        expect(find.text('https://mcp.cloudflare.com/mcp'), findsOneWidget);

        // Expand manual API Token input and save Bearer token
        final manualToggle = find.byKey(
          const ValueKey('plugin-oauth-manual-toggle-cloudflare'),
        );
        await tester.ensureVisible(manualToggle);
        await tester.pump(const Duration(milliseconds: 100));
        await tester.tap(manualToggle);
        await pumpUntil(
          find.byKey(const ValueKey('plugin-oauth-token-input-cloudflare')),
        );
        final tokenInput = find.byKey(
          const ValueKey('plugin-oauth-token-input-cloudflare'),
        );
        await tester.ensureVisible(tokenInput);
        await tester.pump(const Duration(milliseconds: 100));
        await tester.enterText(tokenInput, 'cf_api_token_abc');
        final tokenSave = find.byKey(
          const ValueKey('plugin-oauth-token-save-cloudflare'),
        );
        await tester.ensureVisible(tokenSave);
        await tester.pump(const Duration(milliseconds: 100));
        await tester.tap(tokenSave);
        await pumpUntil(find.text('已授权'));

        // Verify persisted into ~/.gemini/config/mcp_config.json
        final saved =
            jsonDecode(File(mcpPath).readAsStringSync()) as Map<String, Object?>;
        final cfSrv =
            (saved['mcpServers'] as Map)['cloudflare'] as Map<String, Object?>;
        expect(cfSrv['serverUrl'], 'https://mcp.cloudflare.com/mcp');
        expect(
          (cfSrv['headers'] as Map)['Authorization'],
          'Bearer cf_api_token_abc',
        );
        expect(find.text('已授权'), findsOneWidget);

        // Drain brief notice dismissal timer cleanly.
        await tester.pump(const Duration(seconds: 4));
      },
    );

    testWidgets('showPluginInstallErrorDialog shows CLI output and terminal retry button', (
      tester,
    ) async {
      await tester.pumpWidget(
        ProviderScope(
          child: AgyGoApp(
            home: Scaffold(
              body: Builder(
                builder: (context) => Center(
                  child: FilledButton(
                    key: const ValueKey('open-err-dialog'),
                    onPressed: () => showPluginInstallErrorDialog(
                      context,
                      target: 'gdrive@antigravity-plugins-official',
                      displayName: 'Google Drive',
                      result: const PluginActionResult(
                        ok: false,
                        message: '安装失败：invalid cross-device link',
                        stderr: 'rename /tmp/gdrive /root/.gemini/config/plugins/gdrive: EXDEV',
                      ),
                    ),
                    child: const Text('Err'),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 200));

      await tester.tap(find.byKey(const ValueKey('open-err-dialog')));
      await tester.pump(const Duration(milliseconds: 300));

      expect(find.text('安装「Google Drive」失败'), findsOneWidget);
      expect(find.textContaining('EXDEV'), findsOneWidget);
      expect(
        find.byKey(const ValueKey('plugin-install-error-terminal-btn')),
        findsOneWidget,
      );
    });
  });

  group('Google Workspace CLI OAuth & Map auth.json', () {
    test(
      'parses official gdrive Map auth.json, discovers CLI launcher, translates /root/ path, and tracks token.json + logout',
      () async {
        final tmp = await Directory.systemTemp.createTemp('agy-gdrive-full-');
        addTearDown(() async {
          if (await tmp.exists()) await tmp.delete(recursive: true);
        });

        final pluginDir = Directory('${tmp.path}/.gemini/config/plugins/gdrive');
        final scriptDir = Directory('${pluginDir.path}/skills/gdrive/scripts');
        await scriptDir.create(recursive: true);
        await File('${pluginDir.path}/auth.json').writeAsString(
          jsonEncode({
            'providers': {
              'google': {
                'type': 'oauth2',
                'domains': ['drive.googleapis.com', 'www.googleapis.com'],
                'oauth2': {
                  'authorizeUrl': 'https://accounts.google.com/o/oauth2/v2/auth',
                  'tokenUrl': 'https://oauth2.googleapis.com/token',
                  'clientId': '282635748054-test.apps.googleusercontent.com',
                  'scopes': [
                    'https://www.googleapis.com/auth/drive.file',
                    'https://www.googleapis.com/auth/drive',
                  ],
                },
              },
            },
          }),
        );
        await File('${scriptDir.path}/gdrive').writeAsString('''#!/bin/sh
TOOL=gdrive
CLI_VERSION=1015343799
BASE_URL=https://storage.googleapis.com/antigravity-public/plugin/cli/\$CLI_VERSION
exec "\$TARGET" "\$@"
''');

        final cfgPath = '${tmp.path}/.gemini/config/config.json';

        // Also verifies container guest `/root/...` pluginDir normalization!
        final specBefore = await inspectPluginCredentials(
          pluginId: 'gdrive',
          pluginDir: '/root/.gemini/config/plugins/gdrive',
          globalConfigJsonPath: cfgPath,
          homePath: tmp.path,
          mobileCompatHint: PluginMobileCompat.oauth,
        );
        expect(specBefore.hasAnyAuth, isTrue);
        expect(specBefore.hasOAuth, isTrue);
        expect(specBefore.hasUnauthorizedOAuth, isTrue);
        final srv = specBefore.oauthServers.single;
        expect(srv.serverKey, 'gdrive');
        expect(srv.isCliAuth, isTrue);
        expect(srv.supportsCliOAuth, isTrue);
        expect(srv.supportsInAppOAuth, isTrue);
        expect(srv.supportsRemoteMcpOAuth, isFalse);
        expect(srv.authorized, isFalse);
        expect(srv.clientId, '282635748054-test.apps.googleusercontent.com');
        expect(srv.scopes, hasLength(2));
        expect(srv.cliLauncher?.toolName, 'gdrive');
        expect(srv.cliLauncher?.cliVersion, '1015343799');
        expect(
          srv.cliLauncher?.downloadUrlForArch('linux_arm64'),
          'https://storage.googleapis.com/antigravity-public/plugin/cli/1015343799/linux_arm64/gdrive',
        );
        expect(
          srv.cliLauncher?.terminalLoginCommand(tmp.path, isLinuxContainer: true),
          "/bin/sh '/root/.gemini/config/plugins/gdrive/skills/gdrive/scripts/gdrive' auth login",
        );

        // Write token.json just like `gdrive auth login` does.
        final tokenFile = File(srv.cliLauncher!.tokenPathForHome(tmp.path));
        await tokenFile.parent.create(recursive: true);
        await tokenFile.writeAsString(
          jsonEncode({
            'access_token': 'ya29.test_access',
            'refresh_token': '1//test_refresh',
            'token_type': 'Bearer',
            'expiry': DateTime.now()
                .toUtc()
                .add(const Duration(hours: 1))
                .toIso8601String(),
            'email': 'tester@gmail.com',
          }),
        );

        final specAfter = await inspectPluginCredentials(
          pluginId: 'gdrive',
          pluginDir: pluginDir.path,
          globalConfigJsonPath: cfgPath,
          homePath: tmp.path,
          mobileCompatHint: PluginMobileCompat.oauth,
        );
        expect(specAfter.hasUnauthorizedOAuth, isFalse);
        expect(specAfter.oauthServers.single.authorized, isTrue);
        expect(specAfter.oauthServers.single.hasRefreshToken, isTrue);
        expect(specAfter.oauthServers.single.accountEmail, 'tester@gmail.com');

        // Logout deletes token.json and reverts status to unauthorized.
        await logoutCliPlugin(
          homePath: tmp.path,
          pluginDirName: srv.cliLauncher!.pluginDirName,
        );
        final specLoggedOut = await inspectPluginCredentials(
          pluginId: 'gdrive',
          pluginDir: pluginDir.path,
          globalConfigJsonPath: cfgPath,
          homePath: tmp.path,
          mobileCompatHint: PluginMobileCompat.oauth,
        );
        expect(specLoggedOut.oauthServers.single.authorized, isFalse);
      },
    );

    test('parses Map-form api_key auth.json (scientific-literature format)', () async {
      final tmp = await Directory.systemTemp.createTemp('agy-scilit-');
      addTearDown(() async {
        if (await tmp.exists()) await tmp.delete(recursive: true);
      });

      final pluginDir = Directory('${tmp.path}/.gemini/config/plugins/scientific-literature');
      await pluginDir.create(recursive: true);
      await File('${pluginDir.path}/auth.json').writeAsString(
        jsonEncode({
          'providers': {
            'ncbi': {
              'type': 'api_key',
              'env': {'NCBI_API_KEY': '{key}'},
              'description': 'NCBI E-utilities API key for higher PubMed rate limits',
              'setupUrl': 'https://www.ncbi.nlm.nih.gov/account/settings/',
              'optional': true,
            },
          },
        }),
      );

      final spec = await inspectPluginCredentials(
        pluginId: 'scientific-literature',
        pluginDir: pluginDir.path,
        globalConfigJsonPath: '${tmp.path}/.gemini/config/config.json',
        homePath: tmp.path,
      );
      expect(spec.hasVariables, isTrue);
      expect(spec.hasOAuth, isFalse);
      expect(spec.variables.single.name, 'NCBI_API_KEY');
      expect(spec.variables.single.required, isFalse);
      expect(
        spec.variables.single.helpUrl,
        'https://www.ncbi.nlm.nih.gov/account/settings/',
      );
      expect(spec.variables.single.description, contains('PubMed'));
    });

    test(
      'ensureCliPluginBinary downloads binary with progress, cleans old versions, and creates portable relative shim symlink',
      () async {
        await HttpOverrides.runWithHttpOverrides(() async {
          final tmp = await Directory.systemTemp.createTemp('agy-cli-dl-');
          final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
          addTearDown(() async {
            await server.close(force: true);
            if (await tmp.exists()) await tmp.delete(recursive: true);
          });

          final payload = List<int>.filled(4096, 65);
          server.listen((req) async {
            if (req.uri.path == '/cli/1015343799/linux_arm64/gdrive') {
              req.response.contentLength = payload.length;
              req.response.add(payload);
            } else {
              req.response.statusCode = HttpStatus.notFound;
            }
            await req.response.close();
          });

          final scriptPath =
              '${tmp.path}/.gemini/config/plugins/gdrive/skills/gdrive/scripts/gdrive';
          await File(scriptPath).parent.create(recursive: true);
          await File(scriptPath).writeAsString('#!/bin/sh\necho ok\n');

          // Seed an obsolete older version binary that must be cleaned up.
          final oldBin = File(
            '${tmp.path}/.gemini/antigravity/plugin_data/gdrive/bin/gdrive-00001',
          );
          await oldBin.parent.create(recursive: true);
          await oldBin.writeAsString('stale');

          final launcher = PluginCliLauncherInfo(
            pluginId: 'gdrive',
            pluginDir: '${tmp.path}/.gemini/config/plugins/gdrive',
            pluginDirName: 'gdrive',
            toolName: 'gdrive',
            scriptPath: scriptPath,
            cliVersion: '1015343799',
            baseUrl: 'http://127.0.0.1:${server.port}/cli/1015343799',
          );

          final progressEvents = <String>[];
          await ensureCliPluginBinary(
            launcher: launcher,
            homePath: tmp.path,
            runtime: const RuntimeStatus(
              phase: RuntimePhase.installed,
              abi: 'arm64-v8a',
            ),
            onProgress: (p, stage) => progressEvents.add(stage),
          );

          final targetBin = File(launcher.binaryPathForHome(tmp.path));
          expect(
            targetBin.path,
            '${tmp.path}/.gemini/antigravity-cli/plugin_data/gdrive/bin/gdrive-1015343799',
          );
          expect(await targetBin.exists(), isTrue);
          expect(await targetBin.length(), payload.length);
          expect(await oldBin.exists(), isFalse);
          expect(progressEvents, isNotEmpty);

          final legacyBinLink = Link(launcher.legacyBinaryPathForHome(tmp.path));
          expect(await legacyBinLink.exists(), isTrue);
          expect(
            await legacyBinLink.target(),
            '../../../../antigravity-cli/plugin_data/gdrive/bin/gdrive-1015343799',
          );

          final cliShim = Link(launcher.shimPathForHome(tmp.path));
          expect(await cliShim.exists(), isTrue);
          expect(
            await cliShim.target(),
            '../../config/plugins/gdrive/skills/gdrive/scripts/gdrive',
          );
          final legacyShim = Link(launcher.legacyShimPathForHome(tmp.path));
          expect(await legacyShim.exists(), isTrue);
          expect(
            await legacyShim.target(),
            '../../config/plugins/gdrive/skills/gdrive/scripts/gdrive',
          );
        }, _DirectLoopbackHttpOverrides());
      },
    );

    test(
      'syncCliPluginBinaryLayout migrates existing binary from .gemini/antigravity into .gemini/antigravity-cli without re-downloading',
      () async {
        final tmp = await Directory.systemTemp.createTemp('agy-cli-migrate-');
        addTearDown(() async {
          if (await tmp.exists()) await tmp.delete(recursive: true);
        });

        final scriptPath =
            '${tmp.path}/.gemini/config/plugins/gdrive/skills/gdrive/scripts/gdrive';
        await File(scriptPath).parent.create(recursive: true);
        await File(scriptPath).writeAsString('#!/bin/sh\necho ok\n');

        final launcher = PluginCliLauncherInfo(
          pluginId: 'gdrive',
          pluginDir: '${tmp.path}/.gemini/config/plugins/gdrive',
          pluginDirName: 'gdrive',
          toolName: 'gdrive',
          scriptPath: scriptPath,
          cliVersion: '1015343799',
          baseUrl: 'https://storage.googleapis.com/antigravity-public/plugin/cli/1015343799',
        );

        // Seed binary in old `.gemini/antigravity` location (from f09e43c).
        final legacyFile = File(launcher.legacyBinaryPathForHome(tmp.path));
        await legacyFile.parent.create(recursive: true);
        await legacyFile.writeAsBytes(List<int>.filled(4096, 77));

        await syncCliPluginBinaryLayout(
          launcher: launcher,
          homePath: tmp.path,
        );

        final cliFile = File(launcher.binaryPathForHome(tmp.path));
        expect(await cliFile.exists(), isTrue);
        expect(await cliFile.length(), 4096);
        expect(
          await FileSystemEntity.type(legacyFile.path, followLinks: false),
          FileSystemEntityType.link,
        );
        expect(
          await Link(legacyFile.path).target(),
          '../../../../antigravity-cli/plugin_data/gdrive/bin/gdrive-1015343799',
        );
        expect(await Link(launcher.shimPathForHome(tmp.path)).exists(), isTrue);
      },
    );

    test(
      'PluginCliOAuthSession extracts Google OAuth URL, accepts pasted callback on stdin, and detects saved token.json',
      () async {
        final tmp = await Directory.systemTemp.createTemp('agy-cli-oauth-e2e-');
        addTearDown(() async {
          if (await tmp.exists()) await tmp.delete(recursive: true);
        });

        final pluginDir = Directory('${tmp.path}/.gemini/config/plugins/gdrive');
        final scriptFile = File('${pluginDir.path}/skills/gdrive/scripts/gdrive');
        await scriptFile.parent.create(recursive: true);
        await scriptFile.writeAsString(r'''#!/bin/sh
set -eu
echo "Please open the following URL in your browser to authorize:"
echo "https://accounts.google.com/o/oauth2/v2/auth?client_id=test-client&response_type=code&redirect_uri=http%3A%2F%2F127.0.0.1%3A45678"
echo "Enter authorization code or redirect URL:"
IFS= read -r CALLBACK_LINE
if [ -z "$CALLBACK_LINE" ]; then
  echo "error: empty callback" >&2
  exit 1
fi
mkdir -p "$ANTIGRAVITY_APP_DATA_DIR/plugin_data/gdrive"
cat > "$ANTIGRAVITY_APP_DATA_DIR/plugin_data/gdrive/token.json" <<EOF
{"access_token":"ya29.fake_e2e","refresh_token":"1//fake_refresh","email":"e2e@gmail.com"}
EOF
echo "Authentication successful!"
''');
        await Process.run('chmod', ['755', scriptFile.path]);

        final launcher = PluginCliLauncherInfo(
          pluginId: 'gdrive',
          pluginDir: pluginDir.path,
          pluginDirName: 'gdrive',
          toolName: 'gdrive',
          scriptPath: scriptFile.path,
        );

        final session = await PluginCliOAuthSession.start(
          launcher: launcher,
          runtime: RuntimeStatus(
            phase: RuntimePhase.installed,
            executionMode: 'native',
            homePath: tmp.path,
          ),
          urlTimeout: const Duration(seconds: 10),
        );
        expect(session.authorizationUri.host, 'accounts.google.com');
        expect(session.authorizationUri.queryParameters['client_id'], 'test-client');

        final completionFuture = session.waitForCompletion(
          timeout: const Duration(seconds: 10),
        );
        session.submitManualCallback('http://127.0.0.1:45678/?code=4/fake_google_code');
        final tokenStatus = await completionFuture;
        expect(tokenStatus.authenticated, isTrue);
        expect(tokenStatus.hasRefreshToken, isTrue);
        expect(tokenStatus.email, 'e2e@gmail.com');
      },
    );

    testWidgets(
      'Google Drive credential sheet shows Browser OAuth login + gdrive auth login terminal fallback (no /mcp, no Bearer toggle)',
      (tester) async {
        final tmp = Directory.systemTemp.createTempSync('agy-gdrive-sheet-');
        addTearDown(() {
          if (tmp.existsSync()) tmp.deleteSync(recursive: true);
        });

        final pluginDir = Directory('${tmp.path}/.gemini/config/plugins/gdrive')
          ..createSync(recursive: true);
        final scriptDir = Directory('${pluginDir.path}/skills/gdrive/scripts')
          ..createSync(recursive: true);
        File('${pluginDir.path}/auth.json').writeAsStringSync(
          jsonEncode({
            'providers': {
              'google': {
                'type': 'oauth2',
                'oauth2': {
                  'authorizeUrl': 'https://accounts.google.com/o/oauth2/v2/auth',
                  'tokenUrl': 'https://oauth2.googleapis.com/token',
                  'clientId': '282635748054-ui.apps.googleusercontent.com',
                  'scopes': ['https://www.googleapis.com/auth/drive'],
                },
              },
            },
          }),
        );
        File('${scriptDir.path}/gdrive').writeAsStringSync(
          '#!/bin/sh\nTOOL=gdrive\nCLI_VERSION=1015343799\nBASE_URL=https://storage.googleapis.com/antigravity-public/plugin/cli/\$CLI_VERSION\n',
        );
        final cfgPath = '${tmp.path}/.gemini/config/config.json';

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
              'executionMode': 'appine',
              'appineInstalled': true,
              'homePath': tmp.path,
              'workspacePath': '${tmp.path}/workspace',
            };
          }
          if (call.method == 'getLogs') return const <String>[];
          if (call.method == 'storageStatus') return const <String, Object?>{};
          if (call.method == 'runPluginCommand') {
            return {'exitCode': 0, 'stdout': '[]', 'stderr': ''};
          }
          return null;
        });
        addTearDown(() {
          messenger.setMockMethodCallHandler(runtimeChannel, null);
          messenger.setMockMethodCallHandler(runtimeEventsChannel, null);
          messenger.setMockMethodCallHandler(phoneEventsChannel, null);
        });

        Future<void> pumpUntil(Finder finder, {int maxTries = 60}) async {
          for (var i = 0; i < maxTries; i++) {
            await tester.pump(const Duration(milliseconds: 25));
            if (finder.evaluate().isNotEmpty) return;
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 10)),
            );
          }
          await tester.pump(const Duration(milliseconds: 200));
        }

        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              agyConfigProvider.overrideWith(
                () => _StubAgyConfigNotifier(cfgPath),
              ),
            ],
            child: AgyGoApp(
              home: Scaffold(
                body: Consumer(
                  builder: (context, ref, _) => Center(
                    child: FilledButton(
                      key: const ValueKey('open-gdrive-sheet'),
                      onPressed: () => showPluginCredentialsSheet(
                        context,
                        ref,
                        pluginId: 'gdrive',
                        displayName: 'Google Drive',
                        pluginDir: pluginDir.path,
                        mobileCompat: PluginMobileCompat.oauth,
                      ),
                      child: const Text('Open Drive'),
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
        await pumpUntil(find.byKey(const ValueKey('open-gdrive-sheet')));
        await tester.tap(find.byKey(const ValueKey('open-gdrive-sheet')));
        await pumpUntil(find.byKey(const ValueKey('plugin-oauth-login-gdrive')));
        await tester.pump(const Duration(milliseconds: 300));

        expect(find.text('无需额外凭据'), findsNothing);
        expect(find.text('浏览器 OAuth 一键登录'), findsOneWidget);
        expect(find.text('改为在内置终端运行 gdrive auth login'), findsOneWidget);
        expect(
          find.byKey(const ValueKey('plugin-oauth-agy-managed-gdrive')),
          findsOneWidget,
        );
        expect(find.textContaining('GCLI_ACCESS_TOKEN'), findsOneWidget);
        expect(find.text('改为在内置终端启动 agy (/mcp)'), findsNothing);
        expect(
          find.byKey(const ValueKey('plugin-oauth-manual-toggle-gdrive')),
          findsNothing,
        );

        // Close sheet, write token.json, reopen -> must show 已授权 + 清除授权.
        Navigator.of(tester.element(find.text('浏览器 OAuth 一键登录'))).pop();
        await tester.pump(const Duration(milliseconds: 300));

        final tokenFile = File(
          '${tmp.path}/.gemini/antigravity/plugin_data/gdrive/token.json',
        );
        tokenFile.parent.createSync(recursive: true);
        tokenFile.writeAsStringSync(
          jsonEncode({
            'access_token': 'ya29.ui_test',
            'refresh_token': '1//ui_refresh',
            'email': 'driveuser@gmail.com',
          }),
        );

        await tester.tap(find.byKey(const ValueKey('open-gdrive-sheet')));
        await pumpUntil(find.text('已授权'));
        await tester.pump(const Duration(milliseconds: 300));

        expect(find.text('已授权'), findsOneWidget);
        expect(find.textContaining('driveuser@gmail.com'), findsOneWidget);
        expect(
          find.byKey(const ValueKey('plugin-oauth-clear-gdrive')),
          findsOneWidget,
        );

        // Tapping 清除授权 removes token.json and returns to 未授权.
        final clearBtn = find.byKey(const ValueKey('plugin-oauth-clear-gdrive'));
        await tester.ensureVisible(clearBtn);
        await tester.pump(const Duration(milliseconds: 100));
        await tester.tap(clearBtn);
        await pumpUntil(find.text('未授权'));
        expect(tokenFile.existsSync(), isFalse);
        await tester.pump(const Duration(seconds: 4));
      },
    );
  });

  group('Plugin Runtime Toolchain & Preflight Health Check', () {
    test('parseToolchainProbeOutput, buildAptInstallCommand, and hasAptInstallableTool', () {
      final parsed = parseToolchainProbeOutput('''
curl=1
git=1
jq=0
python3=0
node=1
''');
      expect(parsed, {'curl', 'git', 'node'});
      final status = RuntimeToolchainStatus(
        probed: true,
        executionMode: 'appine',
        available: parsed,
      );
      expect(status.has('curl'), isTrue);
      expect(status.has('agy-node'), isTrue);
      expect(status.has('sh'), isTrue);
      expect(status.has('python3'), isFalse);
      expect(status.installedCoreCount, 3);
      expect(status.hasBasicBundle, isFalse);
      expect(status.hasFullBundle, isFalse);

      final aptCmd = buildAptInstallCommand(['curl', 'node', 'python3']);
      expect(aptCmd, contains('apt-get update'));
      expect(aptCmd, contains('DEBIAN_FRONTEND=noninteractive'));
      expect(aptCmd, contains('curl'));
      expect(aptCmd, contains('ca-certificates'));
      expect(aptCmd, contains('nodejs'));
      expect(aptCmd, contains('npm'));
      expect(aptCmd, contains('python3'));

      expect(hasAptInstallableTool(['uv']), isFalse);
      expect(hasAptInstallableTool(['uv', 'python3']), isTrue);
    });

    test('runPluginPreflight accurately reports ready, needsCredentials, needsAuth, missingDeps, and desktopOnly', () async {
      final tmp = await Directory.systemTemp.createTemp('agy-preflight-');
      addTearDown(() async {
        if (await tmp.exists()) await tmp.delete(recursive: true);
      });
      final cfgPath = '${tmp.path}/.gemini/config/config.json';

      // 1. Missing required variable -> needsCredentials
      final meshyDir = Directory('${tmp.path}/.gemini/config/plugins/meshy')
        ..createSync(recursive: true);
      File('${meshyDir.path}/plugin.json').writeAsStringSync(jsonEncode({
        'name': 'meshy',
        'variables': {
          'MESHY_API_KEY': {'title': 'Meshy API Key', 'required': true},
        },
      }));
      File('${meshyDir.path}/.mcp.json').writeAsStringSync(jsonEncode({
        'mcpServers': {
          'meshy': {
            'url': 'https://mcp.meshy.ai/mcp',
            'headers': {'Authorization': r'Bearer ${MESHY_API_KEY}'},
          },
        },
      }));
      final meshySpec = await inspectPluginCredentials(
        pluginId: 'meshy',
        pluginDir: meshyDir.path,
        globalConfigJsonPath: cfgPath,
        homePath: tmp.path,
      );
      final meshyReport = await runPluginPreflight(
        pluginId: 'meshy',
        pluginDir: meshyDir.path,
        credSpec: meshySpec,
        toolchain: const RuntimeToolchainStatus(
          probed: true,
          executionMode: 'appine',
          available: {'curl', 'git', 'jq', 'python3', 'node'},
        ),
        activeMcpServers: const [],
        homePath: tmp.path,
      );
      expect(meshyReport.level, PluginReadinessLevel.needsCredentials);
      expect(meshyReport.needsCredentials, isTrue);

      // 2. OAuth plugin without token -> needsAuth (and Google CLI_VERSION script does NOT flag curl!)
      final gdriveDir = Directory('${tmp.path}/.gemini/config/plugins/gdrive');
      Directory('${gdriveDir.path}/skills/gdrive/scripts')
          .createSync(recursive: true);
      File('${gdriveDir.path}/auth.json').writeAsStringSync(jsonEncode({
        'providers': {
          'google': {
            'type': 'oauth2',
            'oauth2': {
              'authorizeUrl': 'https://accounts.google.com/o/oauth2/v2/auth',
              'tokenUrl': 'https://oauth2.googleapis.com/token',
              'clientId': 'test-client',
              'scopes': ['https://www.googleapis.com/auth/drive'],
            },
          },
        },
      }));
      File('${gdriveDir.path}/skills/gdrive/scripts/gdrive').writeAsStringSync(
        '#!/bin/sh\nCLI_VERSION=1015343799\nBASE_URL=https://example.com\ncurl -fsSL "\$BASE_URL"\n',
      );
      final gdriveSpec = await inspectPluginCredentials(
        pluginId: 'gdrive',
        pluginDir: gdriveDir.path,
        globalConfigJsonPath: cfgPath,
        homePath: tmp.path,
        mobileCompatHint: PluginMobileCompat.oauth,
      );
      final gdriveReport = await runPluginPreflight(
        pluginId: 'gdrive',
        pluginDir: gdriveDir.path,
        credSpec: gdriveSpec,
        toolchain: const RuntimeToolchainStatus(
          probed: true,
          executionMode: 'appine',
          available: {},
        ),
        activeMcpServers: const [],
        mobileCompat: PluginMobileCompat.oauth,
        homePath: tmp.path,
      );
      expect(gdriveReport.level, PluginReadinessLevel.needsAuth);
      expect(gdriveReport.missingTools, isEmpty);

      // 3. Local stdio node + python3 script missing tools -> missingDeps
      final cadDir = Directory('${tmp.path}/.gemini/config/plugins/cad');
      Directory('${cadDir.path}/skills/cad/scripts').createSync(recursive: true);
      File('${cadDir.path}/mcp_config.json').writeAsStringSync(jsonEncode({
        'mcpServers': {
          'cad': {
            'command': 'agy-node',
            'args': [r'${PLUGIN_ROOT}/dist/index.js'],
          },
        },
      }));
      File('${cadDir.path}/skills/cad/scripts/render.py')
          .writeAsStringSync('print("ok")\n');
      final cadSpec = await inspectPluginCredentials(
        pluginId: 'cad',
        pluginDir: cadDir.path,
        globalConfigJsonPath: cfgPath,
        homePath: tmp.path,
      );
      final cadMissingReport = await runPluginPreflight(
        pluginId: 'cad',
        pluginDir: cadDir.path,
        credSpec: cadSpec,
        toolchain: const RuntimeToolchainStatus(
          probed: true,
          executionMode: 'appine',
          available: {'curl'},
        ),
        activeMcpServers: const [],
        homePath: tmp.path,
      );
      expect(cadMissingReport.level, PluginReadinessLevel.missingDeps);
      expect(cadMissingReport.missingTools, ['node', 'python3']);
      expect(cadMissingReport.canAutoInstallMissingTools, isTrue);

      // Once tools are installed and MCP mounted -> ready
      final cadReadyReport = await runPluginPreflight(
        pluginId: 'cad',
        pluginDir: cadDir.path,
        credSpec: cadSpec,
        toolchain: const RuntimeToolchainStatus(
          probed: true,
          executionMode: 'appine',
          available: {'curl', 'node', 'python3'},
        ),
        activeMcpServers: const [
          AgyMcpServerEntry(
            name: 'cad',
            transport: 'stdio',
            command: 'node',
            args: ['/root/.gemini/config/plugins/cad/dist/index.js'],
          ),
        ],
        homePath: tmp.path,
      );
      expect(cadReadyReport.level, PluginReadinessLevel.ready);
      expect(cadReadyReport.mountedMcpCount, 1);
      expect(cadReadyReport.totalMcpCount, 1);

      // 4. Desktop-only plugin without missing deps -> desktopOnly
      final desktopDir = Directory('${tmp.path}/.gemini/config/plugins/blender')
        ..createSync(recursive: true);
      final desktopSpec = await inspectPluginCredentials(
        pluginId: 'blender',
        pluginDir: desktopDir.path,
        globalConfigJsonPath: cfgPath,
        homePath: tmp.path,
      );
      final desktopReport = await runPluginPreflight(
        pluginId: 'blender',
        pluginDir: desktopDir.path,
        credSpec: desktopSpec,
        toolchain: const RuntimeToolchainStatus(
          probed: true,
          executionMode: 'appine',
          available: {'curl', 'node', 'python3'},
        ),
        activeMcpServers: const [],
        mobileCompat: PluginMobileCompat.desktopNote,
        homePath: tmp.path,
      );
      expect(desktopReport.level, PluginReadinessLevel.desktopOnly);
    });
  });

  group('Systemic Plugin MCP Bridging & Hybrid Variable+OAuth', () {
    test('inspectPluginCredentials & persistPluginCredentials handle title fallback, mixed-case LookerFQDN hybrid OAuth, and .mcp.json', () async {
      final tmp = await Directory.systemTemp.createTemp('agy-hybrid-looker-');
      addTearDown(() async {
        if (await tmp.exists()) await tmp.delete(recursive: true);
      });

      final cfgPath = '${tmp.path}/.gemini/config/config.json';
      final mcpPath = '${tmp.path}/.gemini/config/mcp_config.json';

      // Hybrid Variable + OAuth plugin (exact official Looker mcp_config.json schema)
      final lookerDir = Directory('${tmp.path}/.gemini/config/plugins/looker')
        ..createSync(recursive: true);
      File('${lookerDir.path}/mcp_config.json').writeAsStringSync(jsonEncode({
        'mcpServers': {
          'looker': {
            'url': r'https://${LookerFQDN}/mcp',
            'oauth': {'clientId': 'antigravity'},
            'variables': [
              {
                'name': 'LookerFQDN',
                'title': 'Looker Instance FQDN',
                'description': 'Your Looker host without https://',
                'link': 'https://cloud.google.com/looker/docs',
              },
            ],
          },
        },
      }));

      final specBefore = await inspectPluginCredentials(
        pluginId: 'looker',
        pluginDir: lookerDir.path,
        globalConfigJsonPath: cfgPath,
        homePath: tmp.path,
        mobileCompatHint: PluginMobileCompat.oauth,
      );
      expect(specBefore.variables.single.name, 'LookerFQDN');
      expect(specBefore.variables.single.label, 'Looker Instance FQDN');
      expect(
        specBefore.variables.single.helpUrl,
        'https://cloud.google.com/looker/docs',
      );
      expect(specBefore.variables.single.secret, isFalse);
      expect(specBefore.oauthServers.single.supportsRemoteMcpOAuth, isFalse);

      // Save LookerFQDN -> expands OAuth URL so in-app Browser OAuth unlocks!
      await persistPluginCredentials(
        pluginId: 'looker',
        pluginDir: lookerDir.path,
        globalConfigJsonPath: cfgPath,
        globalMcpConfigPath: mcpPath,
        values: const {'LookerFQDN': 'analytics.example.com'},
      );
      final specAfter = await inspectPluginCredentials(
        pluginId: 'looker',
        pluginDir: lookerDir.path,
        globalConfigJsonPath: cfgPath,
        homePath: tmp.path,
        mobileCompatHint: PluginMobileCompat.oauth,
      );
      expect(specAfter.missingRequiredVariables, isFalse);
      expect(
        specAfter.oauthServers.single.serverUrl,
        'https://analytics.example.com/mcp',
      );
      expect(specAfter.oauthServers.single.clientId, 'antigravity');
      expect(specAfter.oauthServers.single.supportsRemoteMcpOAuth, isTrue);

      // Verify `.mcp.json` variable persistence (Meshy shape) writes resolved headers.
      final meshyDir = Directory('${tmp.path}/.gemini/config/plugins/meshy')
        ..createSync(recursive: true);
      File('${meshyDir.path}/.mcp.json').writeAsStringSync(jsonEncode({
        'mcpServers': {
          'meshy': {
            'url': 'https://mcp.meshy.ai/mcp',
            'headers': {'Authorization': r'Bearer ${MESHY_API_KEY}'},
          },
        },
      }));
      await persistPluginCredentials(
        pluginId: 'meshy',
        pluginDir: meshyDir.path,
        globalConfigJsonPath: cfgPath,
        globalMcpConfigPath: mcpPath,
        values: const {'MESHY_API_KEY': 'msy_secret_999'},
      );
      final savedMcp =
          jsonDecode(File(mcpPath).readAsStringSync()) as Map<String, Object?>;
      final mcpServers = savedMcp['mcpServers'] as Map;
      expect(mcpServers.containsKey('looker_looker'), isFalse);
      final meshyEntry = mcpServers['meshy_meshy'] as Map<String, Object?>;
      expect(meshyEntry['url'], 'https://mcp.meshy.ai/mcp');
      expect(
        (meshyEntry['headers'] as Map)['Authorization'],
        'Bearer msy_secret_999',
      );
    });

    test('bridgeEnabledPluginMcpServers auto-bridges keyless, variable-configured, hybrid OAuth, and available stdio MCPs while gating unauthed/missing tools', () async {
      final tmp = await Directory.systemTemp.createTemp('agy-bridge-all-');
      addTearDown(() async {
        if (await tmp.exists()) await tmp.delete(recursive: true);
      });

      AgyPluginItem mkPlugin(String id, String fileName, Map<String, Object?> mcpJson) {
        final dir = Directory('${tmp.path}/.gemini/config/plugins/$id')
          ..createSync(recursive: true);
        File('${dir.path}/$fileName').writeAsStringSync(jsonEncode(mcpJson));
        return AgyPluginItem(
          id: id,
          name: id,
          description: '',
          dirPath: dir.path,
          manifestPath: '${dir.path}/plugin.json',
          scope: 'global',
          enabled: true,
        );
      }

      final pContext7 = mkPlugin('context7', 'mcp_config.json', {
        'mcpServers': {
          'context7': {'serverUrl': 'https://mcp.context7.com/mcp'},
        },
      });
      final pMeshy = mkPlugin('meshy', '.mcp.json', {
        'mcpServers': {
          'meshy': {
            'url': 'https://mcp.meshy.ai/mcp',
            'headers': {'Authorization': r'Bearer ${MESHY_API_KEY}'},
          },
        },
      });
      final pLooker = mkPlugin('looker', 'mcp_config.json', {
        'mcpServers': {
          'looker': {
            'serverUrl': r'https://${LookerFQDN}/mcp',
            'oauth': {'enabled': true},
          },
        },
      });
      final pCloudflare = mkPlugin('cloudflare', 'mcp_config.json', {
        'mcpServers': {
          'cloudflare': {'serverUrl': 'https://mcp.cloudflare.com/mcp'},
        },
      });
      final pGoogleDocs = mkPlugin('google-developer-knowledge', 'mcp_config.json', {
        'mcpServers': {
          'gdk': {
            'serverUrl': 'https://developerknowledge.googleapis.com/mcp',
            'authProviderType': 'google_credentials',
          },
        },
      });
      final pCad = mkPlugin('cad', 'mcp_config.json', {
        'mcpServers': {
          'cad': {
            'command': 'agy-node',
            'args': ['dist/index.js', '--data', r'${PLUGIN_DATA}'],
          },
        },
      });
      File('${pCad.dirPath}/dist/index.js')
        ..parent.createSync(recursive: true)
        ..writeAsStringSync('// cad server');

      final plugins = [pContext7, pMeshy, pLooker, pCloudflare, pGoogleDocs, pCad];

      // Pass 1: No vars, no OAuth tokens, node missing -> only keyless context7 bridges!
      final pass1 = await bridgeEnabledPluginMcpServers(
        plugins: plugins,
        globalConfigMap: const {},
        oauthTokens: const {},
        existingByName: const {},
        homeRoot: tmp.path,
        isLinuxContainer: true,
        availableCommands: const {'curl'},
      );
      expect(pass1.keys, ['context7']);
      expect(pass1['context7']?.url, 'https://mcp.context7.com/mcp');

      // Pass 2: Meshy API key + LookerFQDN saved (but NO Looker OAuth token yet) + node installed
      final pass2 = await bridgeEnabledPluginMcpServers(
        plugins: plugins,
        globalConfigMap: const {
          'plugins': {
            'meshy': {'variables': {'MESHY_API_KEY': 'msy_123'}},
            'looker': {'variables': {'LookerFQDN': 'bi.acme.io'}},
          },
        },
        oauthTokens: const {},
        existingByName: const {},
        homeRoot: tmp.path,
        isLinuxContainer: true,
        availableCommands: const {'curl', 'node'},
      );
      expect(pass2.keys.toSet(), {'context7', 'meshy', 'cad'});
      expect(pass2['meshy']?.headers['Authorization'], 'Bearer msy_123');
      expect(pass2['cad']?.transport, 'stdio');
      expect(pass2['cad']?.command, 'node');
      expect(
        pass2['cad']?.args,
        [
          '/root/.gemini/config/plugins/cad/dist/index.js',
          '--data',
          '/root/.gemini/antigravity-cli/plugin_data/cad',
        ],
      );

      // Pass 3: Looker OAuth token added -> Looker bridges with Authorization header!
      final pass3 = await bridgeEnabledPluginMcpServers(
        plugins: plugins,
        globalConfigMap: const {
          'plugins': {
            'meshy': {'variables': {'MESHY_API_KEY': 'msy_123'}},
            'looker': {'variables': {'LookerFQDN': 'bi.acme.io'}},
          },
        },
        oauthTokens: const {
          'https://bi.acme.io/mcp': McpOAuthTokenRecord(
            serverUrl: 'https://bi.acme.io/mcp',
            accessToken: 'lkr_tok_abc',
          ),
        },
        existingByName: const {},
        homeRoot: tmp.path,
        isLinuxContainer: true,
        availableCommands: const {'curl', 'node'},
      );
      expect(pass3.keys.toSet(), {'context7', 'meshy', 'looker', 'cad'});
      expect(pass3['looker']?.url, 'https://bi.acme.io/mcp');
      expect(pass3['looker']?.headers['Authorization'], 'Bearer lkr_tok_abc');
    });
  });

  group('Plugin Runtime Deps Sheet & Preflight Card UI', () {
    testWidgets('showPluginRuntimeDepsSheet shows missing highlighted deps in Appine mode and switch CTA in Native Bionic mode', (
      tester,
    ) async {
      const runtimeChannel = MethodChannel('agy/runtime');
      const runtimeEventsChannel = MethodChannel('agy/runtime/events');
      const phoneEventsChannel = MethodChannel('agy/phone/events');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      var currentMode = 'appine';
      messenger.setMockMethodCallHandler(runtimeEventsChannel, (_) async => null);
      messenger.setMockMethodCallHandler(phoneEventsChannel, (_) async => null);
      messenger.setMockMethodCallHandler(runtimeChannel, (call) async {
        if (call.method == 'getStatus') {
          return <String, Object?>{
            'phase': 'installed',
            'executionMode': currentMode,
            'appineInstalled': true,
            'homePath': '/tmp/agy-test-home',
          };
        }
        if (call.method == 'getLogs') return const <String>[];
        if (call.method == 'storageStatus') return const <String, Object?>{};
        return null;
      });
      addTearDown(() {
        messenger.setMockMethodCallHandler(runtimeChannel, null);
        messenger.setMockMethodCallHandler(runtimeEventsChannel, null);
        messenger.setMockMethodCallHandler(phoneEventsChannel, null);
      });

      await tester.pumpWidget(
        ProviderScope(
          key: const ValueKey('appine-scope'),
          overrides: [
            runtimeToolchainProvider.overrideWith(
              () => _StubToolchainController(
                const RuntimeToolchainStatus(
                  probed: true,
                  executionMode: 'appine',
                  available: {'curl', 'git'},
                ),
              ),
            ),
          ],
          child: AgyGoApp(
            home: Scaffold(
              body: Consumer(
                builder: (context, ref, _) => Center(
                  child: FilledButton(
                    key: const ValueKey('open-deps-sheet'),
                    onPressed: () => showPluginRuntimeDepsSheet(
                      context,
                      ref,
                      highlightTools: const ['node'],
                    ),
                    child: const Text('Deps'),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 250));
      await tester.tap(find.byKey(const ValueKey('open-deps-sheet')));
      await tester.pump(const Duration(milliseconds: 350));

      expect(find.text('插件基础运行库'), findsOneWidget);
      expect(find.text('curl'), findsOneWidget);
      expect(find.text('node'), findsOneWidget);
      expect(find.text('当前缺少'), findsOneWidget);
      expect(
        find.byKey(const ValueKey('runtime-deps-install-missing')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('runtime-deps-install-basic')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('runtime-deps-install-full')),
        findsOneWidget,
      );

      // Now test Native Bionic mode with a fresh ProviderScope so getStatus re-reads native mode.
      Navigator.of(tester.element(find.text('插件基础运行库'))).pop();
      await tester.pump(const Duration(milliseconds: 300));
      currentMode = 'native';

      await tester.pumpWidget(
        ProviderScope(
          key: const ValueKey('native-scope'),
          overrides: [
            runtimeToolchainProvider.overrideWith(
              () => _StubToolchainController(
                const RuntimeToolchainStatus(
                  probed: true,
                  executionMode: 'native',
                  available: {},
                ),
              ),
            ),
          ],
          child: AgyGoApp(
            home: Scaffold(
              body: Consumer(
                builder: (context, ref, _) => Center(
                  child: FilledButton(
                    key: const ValueKey('open-deps-sheet-native'),
                    onPressed: () => showPluginRuntimeDepsSheet(context, ref),
                    child: const Text('Deps Native'),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 250));
      await tester.tap(find.byKey(const ValueKey('open-deps-sheet-native')));
      await tester.pump(const Duration(milliseconds: 350));

      expect(
        find.byKey(const ValueKey('runtime-deps-switch-appine')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('runtime-deps-install-basic')),
        findsNothing,
      );
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    });

    testWidgets('PluginDetailPage renders live preflight health check card with one-tap install CTA for missing stdio dependency', (
      tester,
    ) async {
      final tmp = Directory.systemTemp.createTempSync('agy-detail-preflight-');
      addTearDown(() {
        if (tmp.existsSync()) tmp.deleteSync(recursive: true);
      });

      final cadDir = Directory('${tmp.path}/.gemini/config/plugins/cad')
        ..createSync(recursive: true);
      File('${cadDir.path}/mcp_config.json').writeAsStringSync(jsonEncode({
        'mcpServers': {
          'cad': {
            'command': 'node',
            'args': [r'${PLUGIN_ROOT}/index.js'],
          },
        },
      }));
      final cfgPath = '${tmp.path}/.gemini/config/config.json';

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
            'executionMode': 'appine',
            'appineInstalled': true,
            'homePath': tmp.path,
          };
        }
        if (call.method == 'getLogs') return const <String>[];
        if (call.method == 'storageStatus') return const <String, Object?>{};
        return null;
      });
      addTearDown(() {
        messenger.setMockMethodCallHandler(runtimeChannel, null);
        messenger.setMockMethodCallHandler(runtimeEventsChannel, null);
        messenger.setMockMethodCallHandler(phoneEventsChannel, null);
      });

      const entry = MarketplacePluginEntry(
        id: 'cad',
        displayName: 'CAD Builder',
        zhSubtitle: '3D 参数化建模插件',
        description: '3D CAD MCP plugin',
        marketplace: 'antigravity-plugins-official',
        publisher: MarketplacePublisher.google,
        shelf: MarketplaceShelf.designMedia,
      );
      final localPlugin = AgyPluginItem(
        id: 'cad',
        name: 'CAD Builder',
        description: '3D CAD MCP plugin',
        dirPath: cadDir.path,
        manifestPath: '${cadDir.path}/plugin.json',
        scope: 'global',
        enabled: true,
      );

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            pluginDetailAllowNetworkProvider.overrideWithValue(false),
            agyConfigProvider.overrideWith(
              () => _StubAgyConfigNotifier(cfgPath, plugins: [localPlugin]),
            ),
            runtimeToolchainProvider.overrideWith(
              () => _StubToolchainController(
                const RuntimeToolchainStatus(
                  probed: true,
                  executionMode: 'appine',
                  available: {'curl'},
                ),
              ),
            ),
          ],
          child: AgyGoApp(
            home: PluginDetailPage(
              entry: entry,
              initialLocalPlugin: localPlugin,
            ),
          ),
        ),
      );

      for (var i = 0; i < 40; i++) {
        await tester.pump(const Duration(milliseconds: 25));
        if (find.byKey(const ValueKey('plugin-preflight-card-cad')).evaluate().isNotEmpty) {
          break;
        }
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)),
        );
      }
      await tester.pump(const Duration(milliseconds: 200));

      expect(
        find.byKey(const ValueKey('plugin-preflight-card-cad')),
        findsOneWidget,
      );
      expect(find.text('运行前体检'), findsOneWidget);
      expect(find.text('缺少运行库'), findsOneWidget);
      expect(
        find.byKey(const ValueKey('plugin-preflight-install-deps-cad')),
        findsOneWidget,
      );
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    });
  });

  group('Inline <plugin-card> Rendering & CLI OAuth Flag Forwarding', () {
    test('parseRichReplySegments extracts <plugin-card> tags while keeping code fence examples literal', () {
      const reply = '''
Gmail 目前尚未登录，请先完成授权：

<plugin-card catalog-id="gmail"></plugin-card>

也可以参考自闭合写法：
<plugin-card catalog-id='gdrive' />

```html
<plugin-card catalog-id="should-stay-code"></plugin-card>
```
''';
      final segments = parseRichReplySegments(reply);
      final pluginIds = segments
          .whereType<PluginCardSegment>()
          .map((s) => s.catalogId)
          .toList();
      expect(pluginIds, ['gmail', 'gdrive']);
      final markdownText = segments
          .whereType<MarkdownReplySegment>()
          .map((s) => s.text)
          .join('\n');
      expect(markdownText, contains('should-stay-code'));
      expect(markdownText, isNot(contains('<plugin-card catalog-id="gmail"')));
    });

    test('PluginCliLauncherInfo forwards --client-id and --scopes safely per plugin type', () {
      const gmailLauncher = PluginCliLauncherInfo(
        pluginId: 'gmail',
        pluginDir: '/tmp/home/.gemini/config/plugins/gmail',
        pluginDirName: 'gmail',
        toolName: 'gmail',
        scriptPath: '/tmp/home/.gemini/config/plugins/gmail/skills/gmail/scripts/gmail',
        oauthClientId: '1087654160852-test.apps.googleusercontent.com',
        oauthScopes: [
          'https://www.googleapis.com/auth/gmail.modify',
          'https://www.googleapis.com/auth/gmail.send',
        ],
      );
      expect(gmailLauncher.shouldOverrideClientId, isTrue);
      expect(gmailLauncher.authLoginArgs(), [
        'auth',
        'login',
        '--client-id',
        '1087654160852-test.apps.googleusercontent.com',
        '--scopes',
        'https://www.googleapis.com/auth/gmail.modify,https://www.googleapis.com/auth/gmail.send',
      ]);
      expect(
        gmailLauncher.terminalLoginCommand('/tmp/home', isLinuxContainer: true),
        contains("--client-id' '1087654160852-test.apps.googleusercontent.com'"),
      );

      // gdrive keeps its working built-in client unless clientSecret is also specified,
      // while still passing --scopes during automated login.
      const gdriveLauncher = PluginCliLauncherInfo(
        pluginId: 'gdrive',
        pluginDir: '/tmp/home/.gemini/config/plugins/gdrive',
        pluginDirName: 'gdrive',
        toolName: 'gdrive',
        scriptPath: '/tmp/home/.gemini/config/plugins/gdrive/skills/gdrive/scripts/gdrive',
        oauthClientId: '282635748054-test.apps.googleusercontent.com',
        oauthScopes: [
          'https://www.googleapis.com/auth/drive.file',
          'https://www.googleapis.com/auth/drive',
        ],
      );
      expect(gdriveLauncher.shouldOverrideClientId, isFalse);
      expect(gdriveLauncher.authLoginArgs(), [
        'auth',
        'login',
        '--scopes',
        'https://www.googleapis.com/auth/drive.file,https://www.googleapis.com/auth/drive',
      ]);

      // Explicit clientId + clientSecret pair forwards both flags.
      const customLauncher = PluginCliLauncherInfo(
        pluginId: 'custom-cli',
        pluginDir: '/tmp/home/.gemini/config/plugins/custom-cli',
        pluginDirName: 'custom-cli',
        toolName: 'custom-cli',
        scriptPath: '/tmp/home/.gemini/config/plugins/custom-cli/skills/c/scripts/c',
        oauthClientId: 'cid-123',
        oauthClientSecret: 'sec-456',
        oauthScopes: ['scope.a'],
      );
      expect(customLauncher.shouldOverrideClientId, isTrue);
      expect(customLauncher.authLoginArgs(), [
        'auth',
        'login',
        '--client-id',
        'cid-123',
        '--client-secret',
        'sec-456',
        '--scopes',
        'scope.a',
      ]);
    });

    testWidgets('AssistantRichContent renders interactive Mist Glass card for <plugin-card catalog-id="gmail">', (
      tester,
    ) async {
      final gmailPlugin = const AgyPluginItem(
        id: 'gmail',
        name: 'Gmail',
        description: 'Gmail CLI plugin',
        dirPath: '/tmp/home/.gemini/config/plugins/gmail',
        manifestPath: '/tmp/home/.gemini/config/plugins/gmail/plugin.json',
        scope: 'global',
        enabled: true,
      );

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            agyConfigProvider.overrideWith(
              () => _StubAgyConfigNotifier(
                '/tmp/home/.gemini/config/config.json',
                plugins: [gmailPlugin],
              ),
            ),
          ],
          child: AgyGoApp(
            home: Scaffold(
              body: SingleChildScrollView(
                padding: const EdgeInsets.all(16),
                child: AssistantRichContent(
                  markdown:
                      'Gmail 目前尚未登录：\n\n<plugin-card catalog-id="gmail"></plugin-card>\n\n以及未安装的插件：\n\n<plugin-card catalog-id="gcalendar"></plugin-card>',
                  style: const TextStyle(fontSize: 14),
                  onLinkTap: (_, _) {},
                  imageBuilder: (_, _, _, _) => const SizedBox.shrink(),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 250));

      expect(
        find.byKey(const ValueKey('inline-plugin-card-gmail')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('inline-plugin-card-auth-gmail')),
        findsOneWidget,
      );
      expect(find.text('去授权 / 管理凭据'), findsOneWidget);
      expect(
        find.byKey(const ValueKey('inline-plugin-card-gcalendar')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('inline-plugin-card-install-gcalendar')),
        findsOneWidget,
      );
      expect(find.textContaining('<plugin-card'), findsNothing);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    });

    test('official GitHub plugin is in curated catalog with bundled icon, upgrades stale cache, and reads/writes token.json cleanly', () async {
      final ghEntry = kCuratedMarketplacePlugins.firstWhere(
        (e) => e.id == 'github',
      );
      expect(ghEntry.marketplace, kOfficialMarketplace);
      expect(ghEntry.featured, isTrue);
      expect(ghEntry.mobileCompat, PluginMobileCompat.apiKey);
      expect(kBundledPluginIconIds.contains('github'), isTrue);

      // Merging over an older cached list lacking `github` preserves `github`.
      final oldCache = kCuratedMarketplacePlugins
          .where((e) => e.id != 'github')
          .toList();
      final merged = mergeCuratedBaselineIntoCatalog(oldCache);
      expect(merged.any((e) => e.id == 'github'), isTrue);

      // Upgrading from an older APK cache with stale non-live `github` metadata
      // refreshes it from the new curated baseline.
      final staleCachedGh = ghEntry.copyWith(
        mobileCompat: PluginMobileCompat.oauth,
        fromLiveSync: false,
      );
      final upgraded = mergeCuratedBaselineIntoCatalog([staleCachedGh]);
      final refreshedGh = upgraded.firstWhere((e) => e.id == 'github');
      expect(refreshedGh.mobileCompat, PluginMobileCompat.apiKey);

      // Verify `github/skills/github/scripts/gh` is NOT misclassified as Google loopback CLI
      // and compact token.json is read/cleared accurately.
      final tmp = await Directory.systemTemp.createTemp('agy-github-plugin-');
      addTearDown(() async {
        if (await tmp.exists()) await tmp.delete(recursive: true);
      });
      final ghDir = Directory('${tmp.path}/.gemini/config/plugins/github');
      final scriptDir = Directory('${ghDir.path}/skills/github/scripts')
        ..createSync(recursive: true);
      File('${scriptDir.path}/gh').writeAsStringSync(
        '#!/bin/sh\nTOOL=gh\nGH_VERSION=2.103.3\nGH_PROMPT_DISABLED=1\n# auth git-credential\n',
      );
      final cfgPath = '${tmp.path}/.gemini/config/config.json';

      final before = await inspectPluginCredentials(
        pluginId: 'github',
        pluginDir: ghDir.path,
        globalConfigJsonPath: cfgPath,
        homePath: tmp.path,
        mobileCompatHint: PluginMobileCompat.oauth,
      );
      expect(before.hasOAuth, isTrue);
      expect(before.oauthServers.single.cliLauncher, isNull);
      expect(before.oauthServers.single.authorized, isFalse);

      await saveCliPluginAccessToken(
        homePath: tmp.path,
        pluginDirName: 'github',
        accessToken: 'ghp_test_token_12345',
      );
      final tokenFile = File(
        '${tmp.path}/.gemini/antigravity-cli/plugin_data/github/token.json',
      );
      expect(tokenFile.readAsStringSync(), '{"access_token":"ghp_test_token_12345"}');

      final after = await inspectPluginCredentials(
        pluginId: 'github',
        pluginDir: ghDir.path,
        globalConfigJsonPath: cfgPath,
        homePath: tmp.path,
        mobileCompatHint: PluginMobileCompat.oauth,
      );
      expect(after.oauthServers.single.authorized, isTrue);

      await logoutCliPlugin(homePath: tmp.path, pluginDirName: 'github');
      final loggedOut = await inspectPluginCredentials(
        pluginId: 'github',
        pluginDir: ghDir.path,
        globalConfigJsonPath: cfgPath,
        homePath: tmp.path,
        mobileCompatHint: PluginMobileCompat.oauth,
      );
      expect(loggedOut.oauthServers.single.authorized, isFalse);
    });

    test('bundled GitHub plugin auto-falls back when marketplace returns not-found, bridges Remote MCP + token.json, and passes preflight without curl', () async {
      final tmp = await Directory.systemTemp.createTemp('agy-gh-bundled-');
      addTearDown(() async {
        if (await tmp.exists()) await tmp.delete(recursive: true);
      });
      final cfgPath = '${tmp.path}/.gemini/config/config.json';
      final mcpPath = '${tmp.path}/.gemini/config/mcp_config.json';

      expect(
        isBundledGitHubInstallTarget('github@antigravity-plugins-official'),
        isTrue,
      );
      expect(isBundledGitHubInstallTarget('github'), isTrue);
      expect(
        isBundledGitHubInstallTarget('https://github.com/owner/repo'),
        isFalse,
      );

      // Mock agy CLI returning `not found in marketplace` for upstream github,
      // and succeeding when handed our staged local plugin directory.
      const runtimeChannel = MethodChannel('agy/runtime');
      const runtimeEventsChannel = MethodChannel('agy/runtime/events');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      final recordedPluginCalls = <List<String>>[];
      messenger.setMockMethodCallHandler(runtimeEventsChannel, (_) async => null);
      messenger.setMockMethodCallHandler(runtimeChannel, (call) async {
        if (call.method == 'getStatus') {
          return <String, Object?>{
            'phase': 'installed',
            'executionMode': 'appine',
            'appineInstalled': true,
            'homePath': tmp.path,
          };
        }
        if (call.method == 'runPluginCommand') {
          final args = ((call.arguments as Map)['args'] as List)
              .map((e) => e.toString())
              .toList();
          recordedPluginCalls.add(args);
          if (args.length >= 2 &&
              args[0] == 'install' &&
              args[1] == 'github@antigravity-plugins-official') {
            return <String, Object?>{
              'exitCode': 1,
              'stdout': '',
              'stderr':
                  'Error: plugin "github" not found in marketplace "antigravity-plugins-official"',
            };
          }
          if (args.length >= 2 &&
              args[0] == 'install' &&
              args[1].contains('agy-go-bundled-plugins/github')) {
            // Simulate `agy plugin install <local-dir>` copying the staged dir
            // into `~/.gemini/config/plugins/github`.
            final src = Directory(args[1]);
            expect(File('${src.path}/plugin.json').existsSync(), isTrue);
            expect(File('${src.path}/mcp_config.json').existsSync(), isTrue);
            expect(
              File('${src.path}/skills/github/SKILL.md').existsSync(),
              isTrue,
            );
            expect(
              File('${src.path}/skills/github/scripts/gh').existsSync(),
              isTrue,
            );
            await installBundledGitHubPluginDirect(
              homePath: tmp.path,
              globalConfigJsonPath: cfgPath,
            );
            return <String, Object?>{
              'exitCode': 0,
              'stdout':
                  'Installed plugin "github" (disabled until its MCP variables are configured)',
              'stderr': '',
            };
          }
          if (args.isNotEmpty && args[0] == 'list') {
            return <String, Object?>{'exitCode': 0, 'stdout': '[]', 'stderr': ''};
          }
          if (args.isNotEmpty && args[0] == 'enable') {
            return <String, Object?>{'exitCode': 0, 'stdout': 'Enabled', 'stderr': ''};
          }
          return <String, Object?>{'exitCode': 0, 'stdout': '', 'stderr': ''};
        }
        return null;
      });
      addTearDown(() {
        messenger.setMockMethodCallHandler(runtimeChannel, null);
        messenger.setMockMethodCallHandler(runtimeEventsChannel, null);
      });

      final container = ProviderContainer(
        overrides: [
          agyConfigProvider.overrideWith(() => _StubAgyConfigNotifier(cfgPath)),
        ],
      );
      addTearDown(container.dispose);

      // 1. Trigger install of github@antigravity-plugins-official -> auto-fallback succeeds!
      final installRes = await container
          .read(pluginMarketplaceProvider.notifier)
          .installPlugin(
            'github@antigravity-plugins-official',
            knownId: 'github',
            mobileCompatHint: PluginMobileCompat.apiKey,
          );
      expect(installRes.ok, isTrue);
      expect(installRes.pluginId, 'github');
      expect(installRes.needsCredentialSetup, isTrue);
      expect(
        recordedPluginCalls.any(
          (a) =>
              a.length >= 2 &&
              a[0] == 'install' &&
              a[1].contains('agy-go-bundled-plugins/github'),
        ),
        isTrue,
      );
      // Temp staging dir must be cleaned up after install.
      expect(
        Directory(
          '${tmp.path}/.gemini/tmp/agy-go-bundled-plugins/github',
        ).existsSync(),
        isFalse,
      );

      final installedDir = '${tmp.path}/.gemini/config/plugins/github';
      // 2. Before PAT is entered, inspectPluginCredentials reports GITHUB_PERSONAL_ACCESS_TOKEN required.
      final specBefore = await inspectPluginCredentials(
        pluginId: 'github',
        pluginDir: installedDir,
        globalConfigJsonPath: cfgPath,
        homePath: tmp.path,
        mobileCompatHint: PluginMobileCompat.apiKey,
      );
      expect(specBefore.hasVariables, isTrue);
      expect(specBefore.missingRequiredVariables, isTrue);
      expect(specBefore.variables.single.name, kGitHubPatVarName);
      expect(specBefore.variables.single.helpUrl, kGitHubPatCreateUrl);
      expect(specBefore.hasOAuth, isFalse);

      // 3. Save PAT -> persists mcp_config.json override AND mirrors token.json.
      final saveRes = await container
          .read(pluginMarketplaceProvider.notifier)
          .saveCredentialsAndEnable(
            pluginId: 'github',
            pluginDir: installedDir,
            values: {kGitHubPatVarName: 'ghp_live_remote_mcp_token'},
          );
      expect(saveRes.ok, isTrue);

      final mcpMap = jsonDecode(File(mcpPath).readAsStringSync()) as Map;
      final ghMcp =
          (mcpMap['mcpServers'] as Map)['github_github'] as Map<String, Object?>;
      expect(ghMcp['serverUrl'], kGitHubRemoteMcpUrl);
      expect(
        (ghMcp['headers'] as Map)['Authorization'],
        'Bearer ghp_live_remote_mcp_token',
      );
      final tokenFile = File(
        '${tmp.path}/.gemini/antigravity-cli/plugin_data/github/token.json',
      );
      expect(
        tokenFile.readAsStringSync(),
        '{"access_token":"ghp_live_remote_mcp_token"}',
      );

      // 4. Preflight reports ready even with an empty toolchain (no curl needed for Remote MCP).
      final specAfter = await inspectPluginCredentials(
        pluginId: 'github',
        pluginDir: installedDir,
        globalConfigJsonPath: cfgPath,
        homePath: tmp.path,
        mobileCompatHint: PluginMobileCompat.apiKey,
      );
      final preflight = await runPluginPreflight(
        pluginId: 'github',
        pluginDir: installedDir,
        mobileCompat: PluginMobileCompat.apiKey,
        credSpec: specAfter,
        toolchain: const RuntimeToolchainStatus(
          probed: true,
          executionMode: 'native',
          available: {},
        ),
        activeMcpServers: const [
          AgyMcpServerEntry(
            name: 'github_github',
            transport: 'http',
            url: kGitHubRemoteMcpUrl,
            enabled: true,
          ),
        ],
        homePath: tmp.path,
      );
      expect(preflight.level, PluginReadinessLevel.ready);
      expect(preflight.missingTools, isEmpty);
    });
  });
}

class _StubAgyConfigNotifier extends AgyConfigController {
  _StubAgyConfigNotifier(
    this._cfgPath, {
    List<AgyPluginItem> plugins = const [],
  }) : _plugins = plugins;

  final String _cfgPath;
  final List<AgyPluginItem> _plugins;

  @override
  AgyConfigState build() => AgyConfigState(
    loaded: true,
    globalConfigJsonPath: _cfgPath,
    plugins: _plugins,
  );

  @override
  Future<void> refresh() async {}
}

class _StubToolchainController extends RuntimeToolchainController {
  _StubToolchainController(this._initial);

  final RuntimeToolchainStatus _initial;

  @override
  RuntimeToolchainStatus build() => _initial;

  @override
  Future<void> refresh() async {}
}
