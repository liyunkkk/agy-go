import 'package:agy_go/app.dart';
import 'package:agy_go/state/pet_state.dart';
import 'package:agy_go/state/phone_state.dart';
import 'package:agy_go/ui/phone/phone_control_screen.dart';
import 'package:agy_go/ui/phone/virtual_display_preview_page.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _StubPhoneCtrl extends PhoneControlController {
  _StubPhoneCtrl(this._initial);
  final PhoneControlState _initial;

  final List<String> calls = <String>[];
  List<PhoneInstalledApp> appsToReturn = const [
    PhoneInstalledApp(packageName: 'com.tencent.mm', label: '微信'),
    PhoneInstalledApp(packageName: 'com.android.settings', label: '设置'),
  ];

  @override
  PhoneControlState build() => _initial;

  @override
  Future<void> setBackendMode(PhoneBackendMode mode) async {
    calls.add('setBackendMode:${mode.wire}');
    state = state.copyWith(backendMode: mode);
  }

  @override
  Future<List<PhoneInstalledApp>> listInstalledApps() async {
    calls.add('listInstalledApps');
    return appsToReturn;
  }

  @override
  Future<({bool ok, String? packageName, String? label})> launchAppOnDisplay(
    String query,
    int displayId,
  ) async {
    calls.add('launchApp:$query@$displayId');
    return (ok: true, packageName: query, label: '微信');
  }

  @override
  Future<bool> pressKeyOnDisplay(int displayId, String key) async {
    calls.add('pressKey:$key@$displayId');
    return true;
  }

  @override
  Future<bool> inputTextOnDisplay(
    int displayId,
    String text, {
    bool clear = false,
  }) async {
    calls.add('inputText:$text:clear=$clear@$displayId');
    return true;
  }

  @override
  Future<bool> releaseDisplay(int displayId) async {
    calls.add('releaseDisplay:$displayId');
    state = state.copyWith(
      virtualDisplays: state.virtualDisplays
          .where((d) => d.displayId != displayId)
          .toList(),
    );
    return true;
  }
}

class _StubPetCtrl extends PetController {
  @override
  PetSettingsState build() => const PetSettingsState();
}

void main() {
  setUp(() {
    TestWidgetsFlutterBinding.ensureInitialized();
    SharedPreferences.setMockInitialValues({});
  });

  group('Ruto-GLM Shizuku phone state models', () {
    test('PhoneBackendMode parses wire values and falls back to auto', () {
      expect(PhoneBackendMode.parse('auto'), PhoneBackendMode.auto);
      expect(PhoneBackendMode.parse('root'), PhoneBackendMode.root);
      expect(PhoneBackendMode.parse('shizuku'), PhoneBackendMode.shizuku);
      expect(
        PhoneBackendMode.parse('accessibility'),
        PhoneBackendMode.accessibility,
      );
      expect(PhoneBackendMode.parse('unknown'), PhoneBackendMode.auto);
      expect(PhoneBackendMode.parse(null), PhoneBackendMode.auto);
    });

    test('PhoneVirtualDisplay and PhoneControlState dual-backend readiness', () {
      final d = PhoneVirtualDisplay.fromMap({
        'displayId': 3,
        'name': 'agy-virtual-1',
        'width': 1080,
        'height': 2400,
        'densityDpi': 420,
        'ownedByAgy': true,
        'previewAttached': false,
      });
      expect(d.displayId, 3);
      expect(d.ownedByAgy, isTrue);
      expect(d.width, 1080);

      const shizukuOnly = PhoneControlState(
        enabled: true,
        backendMode: PhoneBackendMode.auto,
        shizukuInstalled: true,
        shizukuRunning: true,
        shizukuPermissionGranted: true,
        shizukuServiceConnected: true,
        accessibilityConnected: false,
      );
      expect(shizukuOnly.shizukuReady, isTrue);
      expect(shizukuOnly.backendReady, isTrue);
      expect(shizukuOnly.activeBackendLabel, 'Shizuku 特权引擎');

      const a11yFallback = PhoneControlState(
        enabled: true,
        backendMode: PhoneBackendMode.auto,
        shizukuInstalled: false,
        accessibilityConnected: true,
      );
      expect(a11yFallback.shizukuReady, isFalse);
      expect(a11yFallback.backendReady, isTrue);
      expect(a11yFallback.activeBackendLabel, '无障碍服务');

      const shizukuStrictUnready = PhoneControlState(
        enabled: true,
        backendMode: PhoneBackendMode.shizuku,
        shizukuInstalled: true,
        shizukuRunning: false,
        accessibilityConnected: true,
      );
      expect(shizukuStrictUnready.backendReady, isFalse);
      expect(shizukuStrictUnready.activeBackendLabel, '未就绪');

      const rootReady = PhoneControlState(
        enabled: true,
        backendMode: PhoneBackendMode.auto,
        rootAvailable: true,
        rootServiceConnected: true,
        usingRoot: true,
      );
      expect(rootReady.privilegedReady, isTrue);
      expect(rootReady.backendReady, isTrue);
      expect(rootReady.activeBackendLabel, 'Root 特权引擎');
    });
  });

  group('PhoneControlScreen Ruto-GLM Shizuku & virtual display UI', () {
    testWidgets(
      'displays Shizuku dual-backend controls, active virtual displays, and Shizuku self-check row',
      (tester) async {
        const display = PhoneVirtualDisplay(
          displayId: 2,
          name: 'agy-bg-2',
          width: 1080,
          height: 2400,
          densityDpi: 420,
          ownedByAgy: true,
          previewAttached: false,
          foregroundPackage: 'com.tencent.mm',
        );
        final phoneCtrl = _StubPhoneCtrl(
          const PhoneControlState(
            enabled: true,
            backendMode: PhoneBackendMode.auto,
            activeBackend: 'shizuku',
            shizukuInstalled: true,
            shizukuRunning: true,
            shizukuPermissionGranted: true,
            shizukuServiceConnected: true,
            shizukuUid: 2000,
            accessibilityConnected: false,
            mcpUrl: 'http://127.0.0.1:45678/mcp',
            mcpToken: 'tok',
            mcpClientConnected: true,
            virtualDisplays: [display],
            lastSelfCheck: PhoneSelfCheckReport(
              ok: true,
              mcpProbeOk: true,
              mcpProbeDetail: '本地 MCP 环回通信正常（14 个工具就绪，127.0.0.1:45678）',
              mcpConfigOk: true,
              mcpClientConnected: true,
              accessibilityConnected: false,
              accessibilityEnabledInSettings: false,
              shizukuInstalled: true,
              shizukuRunning: true,
              shizukuPermissionGranted: true,
              shizukuServiceConnected: true,
              activeBackend: 'shizuku',
              screenReadOk: true,
              summary: '自检全部通过：Shizuku 特权引擎已就绪',
            ),
          ),
        );

        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              phoneControlProvider.overrideWith(() => phoneCtrl),
              petSettingsProvider.overrideWith(_StubPetCtrl.new),
            ],
            child: const AgyGoApp(home: PhoneControlScreen()),
          ),
        );
        await tester.pump();

        expect(find.text('手机操控已完全就绪（Shizuku 特权引擎）'), findsOneWidget);
        expect(find.text('总开关与操控引擎（Ruto-GLM 融合方案）'), findsOneWidget);
        expect(find.text('Shizuku 备用引擎已授权'), findsOneWidget);
        expect(find.text('Root 自动恢复无障碍服务'), findsOneWidget);

        final scrollable = find.byType(Scrollable).first;
        await tester.scrollUntilVisible(
          find.text('后台虚拟屏幕（AI 后台操控 · 不抢占主屏）'),
          200,
          scrollable: scrollable,
        );
        expect(find.text('后台虚拟屏幕（AI 后台操控 · 不抢占主屏）'), findsOneWidget);
        expect(find.text('新建后台虚拟屏幕'), findsOneWidget);
        expect(find.text('虚拟屏 #2 · agy-bg-2'), findsOneWidget);
        expect(find.text('预览接管'), findsOneWidget);

        await tester.scrollUntilVisible(
          find.text('Shizuku 特权引擎（Ruto 方案）'),
          200,
          scrollable: scrollable,
        );
        expect(find.text('Shizuku 特权引擎（Ruto 方案）'), findsOneWidget);
      },
    );

    testWidgets(
      'VirtualDisplayPreviewPage renders controls and dispatches key and app launch actions',
      (tester) async {
        const display = PhoneVirtualDisplay(
          displayId: 4,
          name: 'agy-demo',
          width: 1080,
          height: 2400,
          densityDpi: 420,
          ownedByAgy: true,
          previewAttached: false,
        );
        final phoneCtrl = _StubPhoneCtrl(
          const PhoneControlState(
            enabled: true,
            shizukuInstalled: true,
            shizukuRunning: true,
            shizukuPermissionGranted: true,
            shizukuServiceConnected: true,
            virtualDisplays: [display],
          ),
        );

        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              phoneControlProvider.overrideWith(() => phoneCtrl),
              petSettingsProvider.overrideWith(_StubPetCtrl.new),
            ],
            child: const AgyGoApp(
              home: VirtualDisplayPreviewPage(display: display),
            ),
          ),
        );
        await tester.pump();

        expect(find.text('虚拟屏 #4 · agy-demo'), findsOneWidget);
        expect(find.text('1080×2400 · 可直接触控接管'), findsOneWidget);

        // Tap Back & Home on bottom dock.
        await tester.tap(find.text('返回'));
        await tester.pump();
        await tester.tap(find.text('主页'));
        await tester.pump();
        expect(phoneCtrl.calls, contains('pressKey:back@4'));
        expect(phoneCtrl.calls, contains('pressKey:home@4'));

        // Tap Launch App -> picker sheet opens -> tap 微信.
        await tester.tap(find.text('启动应用'));
        await tester.pumpAndSettle();
        expect(find.text('选择要在此虚拟屏启动的应用'), findsOneWidget);
        await tester.tap(find.text('微信'));
        await tester.pumpAndSettle();
        expect(phoneCtrl.calls, contains('launchApp:com.tencent.mm@4'));
        expect(find.text('1080×2400 · 微信'), findsOneWidget);
      },
    );
  });
}
