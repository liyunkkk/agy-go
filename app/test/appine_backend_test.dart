import 'package:agy_go/app.dart';
import 'package:agy_go/runtime/runtime_models.dart';
import 'package:agy_go/state/runtime_state.dart';
import 'package:agy_go/state/settings_state.dart';
import 'package:agy_go/ui/engine/engine_screen.dart';
import 'package:agy_go/ui/settings/settings_screen.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  const eventChannels = [
    MethodChannel('agy/runtime/events'),
    MethodChannel('agy/phone/events'),
    MethodChannel('agy/voice/events'),
  ];
  const runtimeChannel = MethodChannel('agy/runtime');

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
    messenger.setMockMethodCallHandler(runtimeChannel, null);
  });

  group('Appine Debian 13 backend models and channel', () {
    test('LocalRuntimeMode parses all three wire values and defaults to appine', () {
      expect(LocalRuntimeMode.parse('appine'), LocalRuntimeMode.appine);
      expect(LocalRuntimeMode.parse('APPINE'), LocalRuntimeMode.appine);
      expect(LocalRuntimeMode.parse('proot'), LocalRuntimeMode.proot);
      expect(
        LocalRuntimeMode.parse('native_bionic'),
        LocalRuntimeMode.nativeBionic,
      );
      expect(LocalRuntimeMode.parse('native'), LocalRuntimeMode.nativeBionic);
      expect(LocalRuntimeMode.parse(null), LocalRuntimeMode.appine);
      expect(LocalRuntimeMode.parse('unknown'), LocalRuntimeMode.appine);

      expect(LocalRuntimeMode.appine.wireValue, 'appine');
      expect(LocalRuntimeMode.appine.isLinuxContainer, isTrue);
      expect(LocalRuntimeMode.proot.isLinuxContainer, isTrue);
      expect(LocalRuntimeMode.nativeBionic.isLinuxContainer, isFalse);
    });

    test('RuntimeStatus.fromMap decodes all Appine status fields cleanly', () {
      final status = RuntimeStatus.fromMap({
        'phase': 'running',
        'abi': 'arm64-v8a',
        'port': 43210,
        'installedVersion': '2.1.0',
        'appineSupported': true,
        'appineBundled': true,
        'appineRootfsBundled': true,
        'appineInstalled': true,
        'appineVersion': '2.1.0',
        'appineBinPath': '/data/app/lib/arm64/libappine_run.so',
        'appineStorePath': '/data/user/0/pkg/files/runtime/appine/debian13/store',
        'preferredBackend': 'appine',
        'executionMode': 'appine',
      });

      expect(status.phase, RuntimePhase.running);
      expect(status.appineSupported, isTrue);
      expect(status.appineBundled, isTrue);
      expect(status.appineRootfsBundled, isTrue);
      expect(status.appineInstalled, isTrue);
      expect(status.appineVersion, '2.1.0');
      expect(status.appineBinPath, '/data/app/lib/arm64/libappine_run.so');
      expect(
        status.appineStorePath,
        '/data/user/0/pkg/files/runtime/appine/debian13/store',
      );
      expect(status.preferredBackend, 'appine');
      expect(status.executionMode, 'appine');
      expect(status.executionModeDisplayLabel, 'Appine Debian 13');
      expect(status.isAnyLocalBackendSupported, isTrue);
    });

    test('switchRuntimeMode sends setRuntimeMode and installs selected backend', () async {
      final modeCalls = <String>[];
      final installCalls = <String>[];

      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(runtimeChannel, (call) async {
            switch (call.method) {
              case 'getStatus':
                return <String, Object?>{
                  'phase': 'notInstalled',
                  'abi': 'arm64-v8a',
                  'appineSupported': true,
                  'appineBundled': true,
                  'appineInstalled': false,
                  'nativeSupported': true,
                  'prootSupported': true,
                  'preferredBackend': modeCalls.isEmpty ? 'appine' : modeCalls.last,
                  'executionMode': modeCalls.isEmpty ? 'appine' : modeCalls.last,
                };
              case 'getLogs':
                return const <String>[];
              case 'storageStatus':
                return const <String, Object?>{};
              case 'setRuntimeMode':
                modeCalls.add((call.arguments as Map)['mode'] as String);
                return null;
              case 'install':
                installCalls.add((call.arguments as Map)['mode'] as String);
                return null;
              default:
                return null;
            }
          });

      final container = ProviderContainer();
      addTearDown(container.dispose);

      container.read(localRuntimeProvider);
      await Future<void>.delayed(const Duration(milliseconds: 50));

      await container
          .read(localRuntimeProvider.notifier)
          .switchRuntimeMode(LocalRuntimeMode.appine, autoInstall: true);
      expect(modeCalls, contains('appine'));
      expect(installCalls, ['appine']);

      // One-tap fallback to PRoot preserves explicit mode without forcing install when autoInstall is false.
      await container
          .read(localRuntimeProvider.notifier)
          .switchRuntimeMode(LocalRuntimeMode.proot, autoInstall: false);
      expect(modeCalls.last, 'proot');
      expect(installCalls, ['appine']);
    });
  });

  group('Appine fallback UX and AGPL-3.0 attribution', () {
    testWidgets(
      'First launch picker falls back to Native Bionic when Appine is unsupported',
      (tester) async {
        var selectedBackend = 'appine';
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(runtimeChannel, (call) async {
              switch (call.method) {
                case 'getStatus':
                  return <String, Object?>{
                    'phase': 'notInstalled',
                    'abi': 'arm64-v8a',
                    'appineSupported': false,
                    'appineBundled': false,
                    'appineInstalled': false,
                    'nativeSupported': true,
                    'nativeInstalled': false,
                    'prootSupported': true,
                    'prootInstalled': false,
                    'preferredBackend': selectedBackend,
                    'executionMode': selectedBackend,
                  };
                case 'getLogs':
                  return const <String>[];
                case 'storageStatus':
                  return const <String, Object?>{};
                case 'setRuntimeMode':
                  selectedBackend =
                      ((call.arguments as Map)['mode'] as String?) ??
                      'native_bionic';
                  return null;
                default:
                  return null;
              }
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

        expect(find.text('选择本机运行方式'), findsOneWidget);
        expect(
          find.textContaining('暂不支持 Appine（需 Android 11+ 与 arm64-v8a）'),
          findsOneWidget,
        );
        // Primary CTA reflects automatic fallback preselection to Native Bionic.
        expect(find.text('选择并安装官方原生 agy'), findsOneWidget);
      },
    );

    testWidgets(
      'EngineScreen surfaces one-tap PRoot fallback button when Appine fails',
      (tester) async {
        final modeCalls = <String>[];
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(runtimeChannel, (call) async {
              switch (call.method) {
                case 'getStatus':
                  return <String, Object?>{
                    'phase': 'error',
                    'error': 'Appine exited unexpectedly (code 139)',
                    'abi': 'arm64-v8a',
                    'appineSupported': true,
                    'appineBundled': true,
                    'appineInstalled': true,
                    'appineVersion': '2.1.0',
                    'prootSupported': true,
                    'prootInstalled': true,
                    'prootVersion': '2.1.0',
                    'preferredBackend': 'appine',
                    'executionMode': 'appine',
                    'installedVersion': '2.1.0',
                  };
                case 'getLogs':
                  return const <String>[];
                case 'storageStatus':
                  return const <String, Object?>{};
                case 'setRuntimeMode':
                  modeCalls.add((call.arguments as Map)['mode'] as String);
                  return null;
                default:
                  return null;
              }
            });

        await tester.pumpWidget(
          const ProviderScope(child: AgyGoApp(home: EngineScreen())),
        );
        await tester.pumpAndSettle();

        final fallbackBtn = find.text('Appine 异常？一键切回 PRoot Ubuntu 兜底');
        expect(fallbackBtn, findsOneWidget);

        await tester.tap(fallbackBtn);
        await tester.pumpAndSettle();
        expect(modeCalls, contains('proot'));
      },
    );

    testWidgets('AboutPage displays Appine AGPL-3.0 attribution', (tester) async {
      await tester.pumpWidget(
        const ProviderScope(child: AgyGoApp(home: AboutPage())),
      );
      await tester.pumpAndSettle();

      expect(find.text('Linux 用户态运行时'), findsOneWidget);
      expect(find.text('Appine (AGPL-3.0-or-later)'), findsOneWidget);
    });
  });
}
