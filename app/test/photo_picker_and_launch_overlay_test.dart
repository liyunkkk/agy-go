import 'package:agy_go/app.dart';
import 'package:agy_go/state/settings_state.dart';
import 'package:agy_go/state/system_state.dart';
import 'package:agy_go/ui/launch/launch_overlay.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  setUp(() {
    TestWidgetsFlutterBinding.ensureInitialized();
    SharedPreferences.setMockInitialValues({});
  });

  group('Multi-image gallery picker', () {
    test('pickImages passes maxCount and parses multiple items', () async {
      int? receivedMax;
      const channel = MethodChannel('agy/system');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            if (call.method == 'pickImages') {
              receivedMax = (call.arguments as Map)['maxCount'] as int?;
              return [
                {
                  'name': 'a.jpg',
                  'path': '/tmp/a.jpg',
                  'mimeType': 'image/jpeg',
                  'sizeBytes': 1234,
                },
                {
                  'name': 'b.png',
                  'path': '/tmp/b.png',
                  'mimeType': 'image/png',
                  'sizeBytes': 5678,
                },
              ];
            }
            return null;
          });
      addTearDown(() {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, null);
      });

      final container = ProviderContainer();
      addTearDown(container.dispose);

      final items = await container
          .read(systemToolsProvider.notifier)
          .pickImages(maxCount: 9);

      expect(receivedMax, 9);
      expect(items, hasLength(2));
      expect(items[0].name, 'a.jpg');
      expect(items[1].name, 'b.png');
    });
  });

  group('Launch animation setting & overlay', () {
    test('launchAnimationEnabled defaults true and persists toggle', () async {
      final container = ProviderContainer();
      addTearDown(container.dispose);

      expect(container.read(settingsProvider).launchAnimationEnabled, isTrue);
      await container
          .read(settingsProvider.notifier)
          .setLaunchAnimationEnabled(false);
      expect(container.read(settingsProvider).launchAnimationEnabled, isFalse);

      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getBool('agy.launchAnimation'), isFalse);
    });

    test('probeNativeColdLaunch reads showOverlay from agy/system', () async {
      const channel = MethodChannel('agy/system');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            if (call.method == 'getLaunchState') {
              return {'showOverlay': true};
            }
            return null;
          });
      addTearDown(() {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, null);
      });

      expect(await LaunchOverlay.probeNativeColdLaunch(), isTrue);
    });

    testWidgets(
      'LaunchOverlay renders without skip button and dismisses on tap anywhere',
      (tester) async {
        var finished = false;
        await tester.pumpWidget(
          ProviderScope(
            child: AgyGoApp(
              home: LaunchOverlay(
                minDuration: const Duration(seconds: 5),
                maxDuration: const Duration(seconds: 10),
                exitDuration: const Duration(milliseconds: 120),
                onFinished: () => finished = true,
              ),
            ),
          ),
        );
        await tester.pump(const Duration(milliseconds: 100));

        expect(find.text('AGY Go'), findsOneWidget);
        expect(find.textContaining('跳过'), findsNothing);
        expect(finished, isFalse);

        await tester.tap(find.byKey(const ValueKey('launch-overlay-surface')));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 200));

        expect(finished, isTrue);
      },
    );
  });
}
