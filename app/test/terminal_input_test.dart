import 'package:agy_go/app.dart';
import 'package:agy_go/ui/terminal/terminal_ime_host.dart';
import 'package:agy_go/ui/terminal/terminal_screen.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:xterm/xterm.dart';

void main() {
  group('TerminalImeSession', () {
    test('treats Android newline and all submit-like IME actions as Enter', () {
      for (final action in const [
        TextInputAction.newline,
        TextInputAction.done,
        TextInputAction.go,
        TextInputAction.send,
        TextInputAction.next,
        TextInputAction.search,
        TextInputAction.unspecified,
        TextInputAction.none,
        TextInputAction.continueAction,
        TextInputAction.join,
        TextInputAction.route,
      ]) {
        expect(
          TerminalImeSession.isEnterAction(action),
          isTrue,
          reason: '$action should send Enter in a terminal',
        );
      }
      expect(TerminalImeSession.isEnterAction(TextInputAction.previous), isFalse);
    });

    test('extracts ASCII, spaces, CJK replacement, and Backspace cleanly', () {
      final session = TerminalImeSession();

      // Normal append after 2-space sentinel
      final r1 = session.handleEditingValue(
        const TextEditingValue(
          text: '  ls',
          selection: TextSelection.collapsed(offset: 4),
        ),
      );
      expect(r1.insertedText, 'ls');
      expect(r1.deleted, isFalse);
      expect(r1.shouldReset, isTrue);

      // Single space typed after 2-space sentinel -> 3 spaces
      final rSpace = session.handleEditingValue(
        const TextEditingValue(
          text: '   ',
          selection: TextSelection.collapsed(offset: 3),
        ),
      );
      expect(rSpace.insertedText, ' ');
      expect(rSpace.deleted, isFalse);

      // Backspace shrinks sentinel from 2 spaces to 1, and rapid backspace to 0
      final rDel1 = session.handleEditingValue(
        const TextEditingValue(
          text: ' ',
          selection: TextSelection.collapsed(offset: 1),
        ),
      );
      expect(rDel1.deleted, isTrue);
      expect(rDel1.insertedText, isEmpty);
      expect(rDel1.shouldReset, isTrue);

      final rDel2 = session.handleEditingValue(
        const TextEditingValue(
          text: '',
          selection: TextSelection.collapsed(offset: 0),
        ),
      );
      expect(rDel2.deleted, isTrue);
      expect(rDel2.insertedText, isEmpty);

      // IME replacing sentinel with a 1-char CJK commit must NOT look like Backspace
      final rCjk = session.handleEditingValue(
        const TextEditingValue(
          text: '你',
          selection: TextSelection.collapsed(offset: 1),
        ),
      );
      expect(rCjk.deleted, isFalse);
      expect(rCjk.insertedText, '你');

      // IME inserting before sentinel or between sentinel spaces
      final rPrefix = session.handleEditingValue(
        const TextEditingValue(
          text: 'a  ',
          selection: TextSelection.collapsed(offset: 1),
        ),
      );
      expect(rPrefix.insertedText, 'a');

      final rMid = session.handleEditingValue(
        const TextEditingValue(
          text: ' x ',
          selection: TextSelection.collapsed(offset: 2),
        ),
      );
      expect(rMid.insertedText, 'x');
    });

    test('handles CJK composing, cancellation, and one-shot delayed echo guard', () {
      final session = TerminalImeSession();

      // Start composing pinyin
      final c1 = session.handleEditingValue(
        const TextEditingValue(
          text: '  ni',
          selection: TextSelection.collapsed(offset: 4),
          composing: TextRange(start: 2, end: 4),
        ),
      );
      expect(c1.composingText, 'ni');
      expect(c1.insertedText, isEmpty);
      expect(c1.shouldReset, isFalse);
      expect(session.isComposing, isTrue);

      // Cancel composing back to sentinel -> must NOT trigger Backspace
      final cancel = session.handleEditingValue(TerminalImeSession.initialValue);
      expect(cancel.composingText, isNull);
      expect(cancel.deleted, isFalse);
      expect(cancel.insertedText, isEmpty);
      expect(session.isComposing, isFalse);

      // Compose again and commit out-of-band (e.g. user tapped Enter/Tab)
      session.handleEditingValue(
        const TextEditingValue(
          text: '  pwd',
          selection: TextSelection.collapsed(offset: 5),
          composing: TextRange(start: 2, end: 5),
        ),
      );
      final committed = session.resolveComposing(commit: true);
      expect(committed, 'pwd');
      expect(session.isComposing, isFalse);

      // Platform IME's delayed flush of the same word must be swallowed once
      final delayedEcho = session.handleEditingValue(
        const TextEditingValue(
          text: '  pwd',
          selection: TextSelection.collapsed(offset: 5),
        ),
      );
      expect(delayedEcho.insertedText, isEmpty);

      // Typing the same word again afterwards must pass through normally
      final secondTime = session.handleEditingValue(
        const TextEditingValue(
          text: '  pwd',
          selection: TextSelection.collapsed(offset: 5),
        ),
      );
      expect(secondTime.insertedText, 'pwd');
    });

    test('discardComposing drops pending text and swallows delayed echo', () {
      final session = TerminalImeSession();
      session.handleEditingValue(
        const TextEditingValue(
          text: '  abc',
          selection: TextSelection.collapsed(offset: 5),
          composing: TextRange(start: 2, end: 5),
        ),
      );
      expect(session.resolveComposing(commit: false), isEmpty);

      final delayed = session.handleEditingValue(
        const TextEditingValue(
          text: '  abc',
          selection: TextSelection.collapsed(offset: 5),
        ),
      );
      expect(delayed.insertedText, isEmpty);
    });
  });

  group('dispatchTerminalText', () {
    test('converts newline commits into TerminalKey.enter carriage returns', () {
      final outputs = <String>[];
      final terminal = Terminal(onOutput: outputs.add);

      dispatchTerminalText(terminal, '\n');
      dispatchTerminalText(terminal, 'ls\n');
      dispatchTerminalText(terminal, 'echo 1\r\necho 2\r');

      expect(outputs, ['\r', 'ls', '\r', 'echo 1', '\r', 'echo 2', '\r']);
    });
  });

  group('NonPtyLineBuffer', () {
    test('buffers input, applies Backspace cleanly without leaking DEL, and flushes on Enter', () {
      final buf = NonPtyLineBuffer();
      final stdinChunks = <String>[];
      final echoes = <String>[];
      var sigints = 0;

      void feed(String s) {
        buf.handleInput(
          s,
          writeStdin: stdinChunks.add,
          writeEcho: echoes.add,
          onSigInt: () => sigints++,
        );
      }

      feed('l');
      feed('s');
      feed('x');
      feed('\x7f'); // erase 'x'
      expect(buf.currentLine, 'ls');
      expect(stdinChunks, isEmpty);

      feed('\r');
      expect(stdinChunks, ['ls\n']);
      expect(buf.currentLine, isEmpty);
      expect(echoes.join(), 'lsx\b \b\r\n');

      // Wide CJK character erase uses 2 columns
      echoes.clear();
      feed('你');
      feed('\x7f');
      expect(buf.currentLine, isEmpty);
      expect(echoes.join(), '你\b \b\b \b');

      // Multi-line paste flushes completed lines and keeps trailing segment
      stdinChunks.clear();
      feed('echo a\r\necho b\necho c');
      expect(stdinChunks, ['echo a\n', 'echo b\n']);
      expect(buf.currentLine, 'echo c');

      // Ctrl+C clears current line and triggers SIGINT
      feed('\x03');
      expect(sigints, 1);
      expect(buf.currentLine, isEmpty);
    });
  });

  group('TerminalImeView widget integration', () {
    testWidgets(
      'Android soft keyboard newline, done, \\n commit, Backspace, and composing all work',
      (tester) async {
        final outputs = <String>[];
        final terminal = Terminal(onOutput: outputs.add);
        final controller = TerminalController();
        final focusNode = FocusNode();
        final scrollController = ScrollController();
        final imeController = TerminalImeController();
        addTearDown(() {
          controller.dispose();
          focusNode.dispose();
          scrollController.dispose();
        });

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: SizedBox(
                width: 360,
                height: 300,
                child: TerminalImeView(
                  terminal: terminal,
                  controller: controller,
                  focusNode: focusNode,
                  scrollController: scrollController,
                  imeController: imeController,
                  active: true,
                  autofocus: true,
                ),
              ),
            ),
          ),
        );
        await tester.pump();

        expect(tester.testTextInput.isVisible, isTrue);

        // 1. User types "ls" and taps Android's "换行" (TextInputAction.newline)
        tester.testTextInput.updateEditingValue(
          const TextEditingValue(
            text: '  ls',
            selection: TextSelection.collapsed(offset: 4),
          ),
        );
        await tester.testTextInput.receiveAction(TextInputAction.newline);
        await tester.pump();
        expect(outputs, ['ls', '\r']);
        outputs.clear();

        // 2. Done & Send actions also trigger Enter
        await tester.testTextInput.receiveAction(TextInputAction.done);
        await tester.testTextInput.receiveAction(TextInputAction.send);
        await tester.pump();
        expect(outputs, ['\r', '\r']);
        outputs.clear();

        // 3. IME committing '\n' via updateEditingValue triggers Enter
        tester.testTextInput.updateEditingValue(
          const TextEditingValue(
            text: '  \n',
            selection: TextSelection.collapsed(offset: 3),
          ),
        );
        await tester.pump();
        expect(outputs, ['\r']);
        outputs.clear();

        // 4. Android soft keyboard Backspace shrinks 2-space sentinel
        tester.testTextInput.updateEditingValue(
          const TextEditingValue(
            text: ' ',
            selection: TextSelection.collapsed(offset: 1),
          ),
        );
        await tester.pump();
        expect(outputs, ['\x7f']);
        outputs.clear();

        // 5. Active composing shows preview pill, Enter commits once, delayed echo swallowed
        tester.testTextInput.updateEditingValue(
          const TextEditingValue(
            text: '  whoami',
            selection: TextSelection.collapsed(offset: 8),
            composing: TextRange(start: 2, end: 8),
          ),
        );
        await tester.pump();
        expect(find.byKey(const ValueKey('term-composing-pill')), findsOneWidget);
        expect(outputs, isEmpty);

        await tester.testTextInput.receiveAction(TextInputAction.newline);
        await tester.pump();
        expect(find.byKey(const ValueKey('term-composing-pill')), findsNothing);
        expect(outputs, ['whoami', '\r']);

        // Delayed echo from IME after out-of-band commit must be ignored
        tester.testTextInput.updateEditingValue(
          const TextEditingValue(
            text: '  whoami',
            selection: TextSelection.collapsed(offset: 8),
          ),
        );
        await tester.pump();
        expect(outputs, ['whoami', '\r']);
      },
    );

    testWidgets('TerminalScreen renders quick Enter chip and supports multi-tab IME focus', (
      tester,
    ) async {
      await tester.pumpWidget(
        const ProviderScope(child: AgyGoApp(home: TerminalScreen())),
      );
      await tester.pump();

      expect(find.byKey(const ValueKey('term-key-keyboard')), findsOneWidget);
      expect(find.byKey(const ValueKey('term-key-enter')), findsOneWidget);
      expect(tester.testTextInput.isVisible, isTrue);

      // Pressing Enter via Android IME newline action does not crash and keeps IME open
      await tester.testTextInput.receiveAction(TextInputAction.newline);
      await tester.pump();
      expect(tester.testTextInput.isVisible, isTrue);

      // Tapping quick Enter chip works cleanly
      await tester.tap(find.byKey(const ValueKey('term-key-enter')));
      await tester.pump();

      // Spawning a second tab transfers active IME focus cleanly
      await tester.tap(find.byKey(const ValueKey('term-add-tab')));
      await tester.pump();
      expect(find.text('Shell 2'), findsOneWidget);
      expect(tester.testTextInput.isVisible, isTrue);
    });

    testWidgets(
      'tapping TerminalImeView re-opens soft keyboard after dismiss and ignores drags',
      (tester) async {
        final outputs = <String>[];
        final terminal = Terminal(onOutput: outputs.add);
        final controller = TerminalController();
        final focusNode = FocusNode();
        final scrollController = ScrollController();
        final imeController = TerminalImeController();
        addTearDown(() {
          controller.dispose();
          focusNode.dispose();
          scrollController.dispose();
        });

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: SizedBox(
                width: 360,
                height: 300,
                child: TerminalImeView(
                  terminal: terminal,
                  controller: controller,
                  focusNode: focusNode,
                  scrollController: scrollController,
                  imeController: imeController,
                  active: true,
                  autofocus: true,
                ),
              ),
            ),
          ),
        );
        await tester.pump();
        expect(tester.testTextInput.isVisible, isTrue);
        expect(focusNode.hasFocus, isTrue);

        // Simulate Android Back dismissing the soft keyboard while FocusNode
        // stays focused and TextInputConnection stays attached.
        tester.testTextInput.hide();
        await tester.pump();
        expect(tester.testTextInput.isVisible, isFalse);

        // Dragging to scroll should NOT spuriously summon the keyboard.
        await tester.drag(
          find.byType(TerminalImeView),
          const Offset(0, -80),
        );
        await tester.pump();
        expect(tester.testTextInput.isVisible, isFalse);

        // A clean tap anywhere on the terminal MUST re-attach & show the keyboard.
        await tester.tap(find.byType(TerminalImeView));
        await tester.pump();
        expect(tester.testTextInput.isVisible, isTrue);

        // Typing after re-summon still reaches the terminal cleanly.
        tester.testTextInput.updateEditingValue(
          const TextEditingValue(
            text: '  pwd',
            selection: TextSelection.collapsed(offset: 5),
          ),
        );
        await tester.testTextInput.receiveAction(TextInputAction.newline);
        await tester.pump();
        expect(outputs, ['pwd', '\r']);

        // Dismiss again and verify keyboard toggle button re-opens it.
        tester.testTextInput.hide();
        await tester.pump();
        expect(tester.testTextInput.isVisible, isFalse);
        final ctx = tester.element(find.byType(TerminalImeView));
        imeController.toggleKeyboard(ctx);
        await tester.pump(const Duration(milliseconds: 350));
        expect(tester.testTextInput.isVisible, isTrue);
      },
    );

    testWidgets(
      'toggleKeyboard hides keyboard when viewInsets reports keyboard visible',
      (tester) async {
        final terminal = Terminal();
        final controller = TerminalController();
        final focusNode = FocusNode();
        final scrollController = ScrollController();
        final imeController = TerminalImeController();
        addTearDown(() {
          controller.dispose();
          focusNode.dispose();
          scrollController.dispose();
        });

        await tester.pumpWidget(
          MaterialApp(
            home: MediaQuery(
              data: const MediaQueryData(
                size: Size(360, 640),
                viewInsets: EdgeInsets.only(bottom: 280),
              ),
              child: Scaffold(
                resizeToAvoidBottomInset: false,
                body: SizedBox(
                  width: 360,
                  height: 300,
                  child: TerminalImeView(
                    terminal: terminal,
                    controller: controller,
                    focusNode: focusNode,
                    scrollController: scrollController,
                    imeController: imeController,
                    active: true,
                    autofocus: true,
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pump();
        expect(tester.testTextInput.isVisible, isTrue);

        final ctx = tester.element(find.byType(TerminalImeView));
        imeController.toggleKeyboard(ctx);
        await tester.pump();
        expect(tester.testTextInput.isVisible, isFalse);
      },
    );
  });
}
