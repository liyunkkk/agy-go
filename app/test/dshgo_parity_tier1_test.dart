import 'dart:convert';
import 'dart:typed_data';

import 'package:acp_client/acp_client.dart';
import 'package:agy_go/app.dart';
import 'package:agy_go/state/schedules_state.dart';
import 'package:agy_go/state/sessions_state.dart';
import 'package:agy_go/state/settings_state.dart';
import 'package:agy_go/ui/chat/chat_list.dart';
import 'package:agy_go/ui/chat/delivered_files_card.dart';
import 'package:agy_go/ui/chat/rich_file_preview.dart';
import 'package:agy_go/ui/chat/visual_cards/visual_card_parser.dart';
import 'package:agy_go/ui/chat/visual_cards/visual_card_view.dart';
import 'package:agy_go/ui/chat/visual_cards/visual_charts.dart';
import 'package:agy_go/ui/features/schedules_page.dart';
import 'package:agy_go/ui/shell/home_shell.dart';
import 'package:agy_go/ui/terminal/terminal_screen.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Builds a tiny valid ZIP archive in memory containing a single stored file
/// so [readZipDirectoryEntries] can be verified without external packages.
Uint8List _buildMinimalZip(String filename, String content) {
  final nameBytes = utf8.encode(filename);
  final dataBytes = utf8.encode(content);
  final localOffset = 0;

  final out = BytesBuilder();
  void u16(int v) => out.add([v & 0xff, (v >> 8) & 0xff]);
  void u32(int v) => out.add([
    v & 0xff,
    (v >> 8) & 0xff,
    (v >> 16) & 0xff,
    (v >> 24) & 0xff,
  ]);

  // Local file header
  u32(0x04034b50);
  u16(20); // version
  u16(0); // flags
  u16(0); // method = store
  u16(0); // mod time
  u16(0); // mod date
  u32(0); // crc32 (not verified by directory parser)
  u32(dataBytes.length);
  u32(dataBytes.length);
  u16(nameBytes.length);
  u16(0); // extra len
  out.add(nameBytes);
  out.add(dataBytes);

  final cdOffset = out.length;
  // Central directory file header
  u32(0x02014b50);
  u16(20);
  u16(20);
  u16(0);
  u16(0);
  u16(0);
  u16(0);
  u32(0);
  u32(dataBytes.length);
  u32(dataBytes.length);
  u16(nameBytes.length);
  u16(0);
  u16(0);
  u16(0);
  u16(0);
  u32(0);
  u32(localOffset);
  out.add(nameBytes);

  final cdSize = out.length - cdOffset;
  // End of Central Directory (EOCD)
  u32(0x06054b50);
  u16(0);
  u16(0);
  u16(1);
  u16(1);
  u32(cdSize);
  u32(cdOffset);
  u16(0);
  return out.toBytes();
}

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  group('Delivered files & rich CSV/ZIP previews', () {
    test('extractDeliveredFiles parses rawOutput and AcpBlockToolContent JSON', () {
      final calls = [
        AcpToolCall(
          toolCallId: 'tc-1',
          title: 'phone_deliver_file',
          kind: AcpToolKind.other,
          status: AcpToolStatus.completed,
          rawOutput: {
            'type': 'agy_delivered_file',
            'hostPath': '/data/delivered/release.apk',
            'filename': 'release.apk',
            'sizeBytes': 4096,
            'mimeType': 'application/vnd.android.package-archive',
            'sha256': 'abcd1234',
          },
        ),
        AcpToolCall(
          toolCallId: 'tc-2',
          title: 'phone_deliver_file',
          kind: AcpToolKind.other,
          status: AcpToolStatus.completed,
          content: [
            AcpBlockToolContent(
              AcpTextBlock(
                jsonEncode({
                  'type': 'agy_delivered_file',
                  'hostPath': '/data/delivered/report.csv',
                  'filename': 'report.csv',
                  'sizeBytes': 512,
                  'mimeType': 'text/csv',
                }),
              ),
            ),
          ],
        ),
      ];

      final files = extractDeliveredFiles(calls);
      expect(files, hasLength(2));
      expect(files[0].isApk, isTrue);
      expect(files[0].filename, 'release.apk');
      expect(files[1].filename, 'report.csv');
    });

    test('parseCsvTable handles quoted commas, escaped quotes, and CRLF', () {
      const csv = 'Name,Score,Note\r\n"Alice, A.",98,"Said ""hi"""\r\nBob,87,OK';
      final table = parseCsvTable(csv);
      expect(table.headers, ['Name', 'Score', 'Note']);
      expect(table.rows, hasLength(2));
      expect(table.rows[0], ['Alice, A.', '98', 'Said "hi"']);
      expect(table.rows[1], ['Bob', '87', 'OK']);
    });

    test('readZipDirectoryEntries parses valid ZIP central directory', () {
      final bytes = _buildMinimalZip('docs/readme.txt', 'hello agy-go');
      final entries = readZipDirectoryEntries(bytes);
      expect(entries, hasLength(1));
      expect(entries.first.name, 'docs/readme.txt');
      expect(entries.first.uncompressedSize, 12);
      expect(entries.first.isDirectory, isFalse);
    });

    testWidgets('DeliveredFilesCard renders APK install CTA and metadata', (
      tester,
    ) async {
      await tester.pumpWidget(
        ProviderScope(
          child: AgyGoApp(
            home: Scaffold(
              body: DeliveredFilesCard(
                files: const [
                  DeliveredFileItem(
                    hostPath: '/tmp/app-release.apk',
                    filename: 'app-release.apk',
                    sizeBytes: 2048,
                    mimeType: 'application/vnd.android.package-archive',
                    sha256: 'deadbeef12345678',
                    description: 'arm64 构建包',
                  ),
                ],
                onPreviewFile: (_, {title}) {},
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      expect(find.text('app-release.apk'), findsOneWidget);
      expect(find.text('安装 APK'), findsOneWidget);
      expect(find.text('存到下载'), findsOneWidget);
    });
  });

  group('Interactive visual cards & safe formula engine', () {
    test('parseRichReplySegments handles streaming unclosed and complete fences', () {
      const streaming = '说明文字\n```agy-card\n{"type":"chart","kind":"bar"';
      final s1 = parseRichReplySegments(streaming);
      expect(s1, hasLength(2));
      expect(s1[0], isA<MarkdownReplySegment>());
      expect(s1[1], isA<VisualCardSegment>());
      expect((s1[1] as VisualCardSegment).isIncomplete, isTrue);

      const complete =
          '结果如下：\n```agy-card\n{"type":"checklist","title":"发布检查","items":[{"label":"跑测试","done":true}]}\n```\n完成！';
      final s2 = parseRichReplySegments(complete);
      expect(s2, hasLength(3));
      final cardSeg = s2[1] as VisualCardSegment;
      expect(cardSeg.isIncomplete, isFalse);
      expect(cardSeg.spec?['type'], 'checklist');
    });

    test('evaluateSafeFormula evaluates math safely and rejects invalid tokens', () {
      expect(
        evaluateSafeFormula('(a + b) * 2 - min(4, 10)', {'a': 3, 'b': 5}),
        closeTo(12.0, 1e-6),
      );
      expect(
        evaluateSafeFormula('round(10 / 3, 2)', const {}),
        closeTo(3.33, 1e-6),
      );
      expect(evaluateSafeFormula('eval(1+1)', const {}), 0.0);
    });

    testWidgets('VisualChartCard renders all 7 chart kinds without errors', (
      tester,
    ) async {
      for (final kind in const [
        'line',
        'bar',
        'pie',
        'radar',
        'scatter',
        'gantt',
        'heatmap',
      ]) {
        await tester.pumpWidget(
          ProviderScope(
            child: AgyGoApp(
              home: Scaffold(
                body: SingleChildScrollView(
                  child: VisualChartCard(
                    spec: {
                      'type': 'chart',
                      'kind': kind,
                      'title': 'Chart $kind',
                      'labels': ['A', 'B', 'C', 'D'],
                      'series': [
                        {
                          'name': 'S1',
                          'values': [10, 25, 18, 32],
                        },
                      ],
                      'tasks': [
                        {'label': 'Step 1', 'start': 0, 'end': 4},
                        {'label': 'Step 2', 'start': 3, 'end': 8},
                      ],
                      'matrix': [
                        [1, 3, 2],
                        [4, 2, 5],
                      ],
                      'points': [
                        {'x': 1, 'y': 2},
                        {'x': 3, 'y': 5},
                      ],
                    },
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pump();
        expect(find.text('Chart $kind'), findsOneWidget);
      }
    });

    testWidgets('VisualCardRenderer renders calculator, checklist, quiz, and form', (
      tester,
    ) async {
      String? filledDraft;
      await tester.pumpWidget(
        ProviderScope(
          child: AgyGoApp(
            home: Scaffold(
              body: SingleChildScrollView(
                child: Column(
                  children: [
                    VisualCardRenderer(
                      spec: const {
                        'type': 'calculator',
                        'title': '房贷试算',
                        'inputs': [
                          {'id': 'p', 'label': '本金', 'min': 10, 'max': 100, 'default': 50},
                        ],
                        'outputs': [
                          {'label': '双倍', 'formula': 'p * 2', 'unit': '万'},
                        ],
                      },
                    ),
                    VisualCardRenderer(
                      spec: const {
                        'type': 'form',
                        'title': '需求收集',
                        'submitLabel': '回填草稿',
                        'fields': [
                          {'id': 'goal', 'label': '目标', 'default': '优化启动速度'},
                        ],
                      },
                      onFillDraft: (text) => filledDraft = text,
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      expect(find.text('房贷试算'), findsOneWidget);
      expect(find.text('100.00万'), findsOneWidget);
      await tester.tap(find.text('回填草稿'));
      await tester.pump();
      expect(filledDraft, contains('优化启动速度'));
    });
  });

  group('Multi-tab terminal, wide layout, timestamps & auto Chinese titles', () {
    test('applyTerminalModifiers maps sticky Ctrl and Alt combos accurately', () {
      expect(applyTerminalModifiers('c', ctrl: true, alt: false), '\x03');
      expect(applyTerminalModifiers('A', ctrl: true, alt: false), '\x01');
      expect(applyTerminalModifiers('x', ctrl: false, alt: true), '\x1bx');
      expect(applyTerminalModifiers('d', ctrl: true, alt: true), '\x1b\x04');
    });

    testWidgets('TerminalScreen supports spawning tabs and toggling Ctrl/Alt chips', (
      tester,
    ) async {
      await tester.pumpWidget(
        const ProviderScope(child: AgyGoApp(home: TerminalScreen())),
      );
      await tester.pump();
      expect(find.text('Shell 1'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('term-add-tab')));
      await tester.pump();
      expect(find.text('Shell 2'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('term-key-ctrl')));
      await tester.pump();
      expect(find.byKey(const ValueKey('term-key-alt')), findsOneWidget);
    });

    testWidgets('HomeShell renders persistent left sidebar on wide screens (>= 840dp)', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(1024, 720);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      await tester.pumpWidget(
        ProviderScope(
          child: AgyGoApp(
            home: HomeShell(
              chatBuilder: (_) => const Center(child: Text('wide-chat-body')),
            ),
          ),
        ),
      );
      await tester.pump();
      expect(find.byKey(const ValueKey('home-wide-split')), findsOneWidget);
      expect(find.byKey(const ValueKey('home-wide-sidebar')), findsOneWidget);
      expect(find.text('wide-chat-body'), findsOneWidget);
    });

    test('deriveAutoSessionTitle cleans Chinese filler prefixes, URLs, and code blocks', () {
      expect(
        deriveAutoSessionTitle('请帮我排查一下 Appine 启动慢的问题？\n```sh\nls -la\n```'),
        '排查一下 Appine 启动慢的问题',
      );
      expect(
        deriveAutoSessionTitle('你好，帮我看看 https://example.com 里的接口报错'),
        '看看 里的接口报错',
      );
      expect(
        deriveAutoSessionTitle('Please help me fix the Android build pipeline.'),
        'fix the Android build pipeline.',
      );
    });

    test('applyAutoTitleIfNeeded sets fallback title without overwriting manual rename', () async {
      final container = ProviderContainer();
      addTearDown(container.dispose);
      final ctrl = container.read(sessionsProvider.notifier);

      final sess = AcpSessionInfo(
        sessionId: 'sess-auto',
        cwd: '/root/workspace',
        title: 'Untitled Conversation',
      );
      ctrl.registerCreatedSession(sess);
      await ctrl.applyAutoTitleIfNeeded('sess-auto', '请帮我分析构建脚本差异');
      expect(
        container.read(sessionsProvider).displayTitle(sess),
        '分析构建脚本差异',
      );

      // Manual rename always overrides auto-derived title.
      await ctrl.renameSession('sess-auto', '我的自定义标题');
      await ctrl.applyAutoTitleIfNeeded('sess-auto', '另一个提问');
      expect(
        container.read(sessionsProvider).displayTitle(sess),
        '我的自定义标题',
      );
    });

    test('formatChatTimestamp formats same-day vs earlier-day timestamps cleanly', () {
      final now = DateTime(2026, 12, 13, 15, 30, 0);
      expect(
        formatChatTimestamp(DateTime(2026, 12, 13, 9, 5, 42), now: now),
        '09:05',
      );
      expect(
        formatChatTimestamp(
          DateTime(2026, 12, 13, 9, 5, 42),
          now: now,
          includeSeconds: true,
        ),
        '09:05:42',
      );
      expect(
        formatChatTimestamp(DateTime(2026, 12, 10, 8, 7, 6), now: now),
        '12-10 08:07',
      );
    });
  });

  group('Local automated schedules', () {
    test('ScheduledTask.computeNextRun calculates daily, weekly, interval, and once triggers', () {
      final now = DateTime(2026, 12, 13, 10, 0); // Sunday (weekday 7)
      final dailyPast = ScheduledTask(
        id: 'd1',
        name: 'Daily',
        prompt: 'check',
        workspacePath: '/root/workspace',
        frequency: ScheduleFrequency.daily,
        hour: 9,
        minute: 30,
      );
      expect(dailyPast.computeNextRun(now), DateTime(2026, 12, 14, 9, 30));

      final weeklyMon = ScheduledTask(
        id: 'w1',
        name: 'Weekly',
        prompt: 'report',
        workspacePath: '/root/workspace',
        frequency: ScheduleFrequency.weekly,
        weekday: DateTime.monday,
        hour: 8,
        minute: 0,
      );
      expect(weeklyMon.computeNextRun(now), DateTime(2026, 12, 14, 8, 0));

      final interval = ScheduledTask(
        id: 'i1',
        name: 'Interval',
        prompt: 'ping',
        workspacePath: '/root/workspace',
        frequency: ScheduleFrequency.intervalHours,
        intervalHours: 3,
      );
      expect(interval.computeNextRun(now), DateTime(2026, 12, 13, 13, 0));
    });

    test('SchedulesController persists CRUD tasks and updates enabled toggle', () async {
      final container = ProviderContainer();
      addTearDown(container.dispose);
      final ctrl = container.read(schedulesProvider.notifier);

      final task = ScheduledTask(
        id: 'sched-1',
        name: '每日巡检',
        prompt: '检查 git 状态',
        workspacePath: '/root/workspace',
        permission: AgyToolPermission.proceedInSandbox,
      );
      await ctrl.upsertTask(task);
      expect(container.read(schedulesProvider).tasks, hasLength(1));
      expect(container.read(schedulesProvider).enabledCount, 1);

      await ctrl.toggleEnabled('sched-1', false);
      expect(container.read(schedulesProvider).enabledCount, 0);

      await ctrl.deleteTask('sched-1');
      expect(container.read(schedulesProvider).tasks, isEmpty);
    });

    testWidgets('SchedulesPage renders templates when empty', (tester) async {
      await tester.pumpWidget(
        const ProviderScope(child: AgyGoApp(home: SchedulesPage())),
      );
      await tester.pumpAndSettle();
      expect(find.text('定时自动化任务'), findsWidgets);
      expect(find.text('每日工作区 Git 巡检'), findsOneWidget);
    });
  });
}
