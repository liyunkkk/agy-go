import 'dart:convert';

import 'package:agy_go/runtime/runtime_models.dart';
import 'package:agy_go/state/runtime_state.dart';
import 'package:agy_go/state/workspace_state.dart';
import 'package:agy_go/state/workspaces_state.dart';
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

  group('SAF mount models and path helpers', () {
    test('RuntimeStatus.fromMap parses safBridgePort, safBridgeToken, and safMounts', () {
      final status = RuntimeStatus.fromMap({
        'phase': 'running',
        'executionMode': 'appine',
        'safBridgePort': 48123,
        'safBridgeToken': 'deadbeef01234567',
        'safMounts': [
          {
            'id': 'surfboard',
            'treeUri': 'content://com.getsurfboard.documents/tree/primary',
            'displayName': 'Surfboard',
            'authority': 'com.getsurfboard.documents',
            'guestPath': '/mnt/saf/surfboard',
            'readOnly': false,
            'createdAtMs': 1700000000000,
          },
          {
            'id': 'haven_home',
            'treeUri': 'content://com.haven.documents/tree/home',
            'displayName': 'Haven Home',
            'authority': 'com.haven.documents',
            'guestPath': '/mnt/saf/haven_home',
            'readOnly': true,
            'createdAtMs': 1700000001000,
          },
        ],
      });

      expect(status.safBridgePort, 48123);
      expect(status.safBridgeToken, 'deadbeef01234567');
      expect(status.safMounts, hasLength(2));
      expect(status.safMounts.first.id, 'surfboard');
      expect(status.safMounts.first.displayName, 'Surfboard');
      expect(status.safMounts.first.guestPath, '/mnt/saf/surfboard');
      expect(status.safMounts.first.readOnly, isFalse);
      expect(status.safMounts[1].readOnly, isTrue);
    });

    test('displayWorkspacePath, isSafGuestPath, and matchWorkspaceForCwd handle /mnt/saf', () {
      expect(isSafGuestPath('/mnt/saf'), isTrue);
      expect(isSafGuestPath('/mnt/saf/surfboard'), isTrue);
      expect(isSafGuestPath('/mnt/safety'), isFalse);

      expect(displayWorkspacePath('/mnt/saf', local: true), 'SAF 外部目录');
      expect(
        displayWorkspacePath('/mnt/saf/surfboard/profiles', local: true),
        'SAF/surfboard/profiles',
      );
      expect(normalizeWorkspacePath('/mnt/saf/surfboard/'), '/mnt/saf/surfboard');

      final ws = const WorkspaceItem(
        id: 'ws_saf',
        path: '/mnt/saf/surfboard',
        title: 'Surfboard',
      );
      expect(
        matchWorkspaceForCwd('/mnt/saf/surfboard/profiles', [ws])?.id,
        'ws_saf',
      );
    });
  });

  group('SAF workspace channel routing and bind isolation', () {
    test('WorkspaceController routes /mnt/saf CRUD and @mention scan via SAF RPC', () async {
      final safFiles = <String, Uint8List>{
        '/mnt/saf/surfboard/main.conf': Uint8List.fromList(utf8.encode('proxy=direct')),
      };
      final safDirs = <String, List<Map<String, Object?>>>{
        '/mnt/saf/surfboard': [
          {
            'name': 'profiles',
            'path': '/mnt/saf/surfboard/profiles',
            'isDirectory': true,
            'sizeBytes': 0,
            'modifiedMs': 1700000000000,
          },
          {
            'name': 'main.conf',
            'path': '/mnt/saf/surfboard/main.conf',
            'isDirectory': false,
            'sizeBytes': 12,
            'modifiedMs': 1700000000000,
          },
        ],
        '/mnt/saf/surfboard/profiles': [
          {
            'name': 'work.yaml',
            'path': '/mnt/saf/surfboard/profiles/work.yaml',
            'isDirectory': false,
            'sizeBytes': 24,
            'modifiedMs': 1700000000000,
          },
        ],
      };
      final deletedPaths = <String>[];
      final recordedBinds = <List<String>>[];

      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(runtimeChannel, (call) async {
            switch (call.method) {
              case 'getStatus':
                return <String, Object?>{
                  'phase': 'installed',
                  'executionMode': 'appine',
                  'workspacePath': '/tmp/agy_test_ws',
                  'safBridgePort': 41000,
                  'safBridgeToken': 'tok',
                  'safMounts': [
                    {
                      'id': 'surfboard',
                      'treeUri': 'content://com.getsurfboard.documents/tree/root',
                      'displayName': 'Surfboard',
                      'authority': 'com.getsurfboard.documents',
                      'guestPath': '/mnt/saf/surfboard',
                      'readOnly': false,
                      'createdAtMs': 1700000000000,
                    },
                  ],
                };
              case 'getLogs':
                return const <String>[];
              case 'storageStatus':
                return const <String, Object?>{};
              case 'setWorkspaceBinds':
                recordedBinds.add(
                  ((call.arguments as Map)['paths'] as List).cast<String>(),
                );
                return null;
              case 'safList':
                final p = (call.arguments as Map)['path'] as String;
                return safDirs[p] ?? const <Map<String, Object?>>[];
              case 'safReadBytes':
                final p = (call.arguments as Map)['path'] as String;
                return safFiles[p] ?? Uint8List(0);
              case 'safWriteBytes':
                final args = call.arguments as Map;
                safFiles[args['path'] as String] = args['bytes'] as Uint8List;
                return null;
              case 'safMkdir':
                final args = call.arguments as Map;
                final created = '${args['parentPath']}/${args['name']}';
                safDirs[created] = [];
                return created;
              case 'safDelete':
                final p = (call.arguments as Map)['path'] as String;
                deletedPaths.add(p);
                safFiles.remove(p);
                return null;
              default:
                return null;
            }
          });

      final container = ProviderContainer();
      addTearDown(container.dispose);

      // Hydrate runtime status so safMounts are populated.
      container.read(localRuntimeProvider);
      await Future<void>.delayed(const Duration(milliseconds: 50));

      // Adding /mnt/saf/surfboard picks displayName 'Surfboard' and excludes it from host --bind.
      final wsItem = await container
          .read(workspacesProvider.notifier)
          .add('/mnt/saf/surfboard');
      expect(wsItem.title, 'Surfboard');
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(
        recordedBinds.any((b) => b.any((p) => p.startsWith('/mnt/saf'))),
        isFalse,
      );

      // Browse, read, write, mkdir, delete, and @mention scan over SAF RPC.
      final wsCtrl = container.read(workspaceProvider.notifier);
      await wsCtrl.openDirectory('/mnt/saf/surfboard');
      final st = container.read(workspaceProvider);
      expect(st.error, isNull);
      expect(st.entries.map((e) => e.name), ['profiles', 'main.conf']);

      expect(await wsCtrl.readTextFile('/mnt/saf/surfboard/main.conf'), 'proxy=direct');
      await wsCtrl.writeTextFile('/mnt/saf/surfboard/main.conf', 'proxy=auto');
      expect(utf8.decode(safFiles['/mnt/saf/surfboard/main.conf']!), 'proxy=auto');

      final createdDir = await wsCtrl.createSubdirectoryAt('/mnt/saf/surfboard', 'rules');
      expect(createdDir, '/mnt/saf/surfboard/rules');

      await wsCtrl.deleteEntry(
        const WorkspaceEntry(
          name: 'main.conf',
          path: '/mnt/saf/surfboard/main.conf',
          isDirectory: false,
        ),
      );
      expect(deletedPaths, contains('/mnt/saf/surfboard/main.conf'));

      final mentions = await scanWorkspaceMentionCandidates(
        '/mnt/saf/surfboard',
        listSaf: wsCtrl.listEntries,
      );
      expect(
        mentions.map((m) => m.relativePath),
        containsAll(['main.conf', 'profiles', 'profiles/work.yaml']),
      );
    });
  });
}
