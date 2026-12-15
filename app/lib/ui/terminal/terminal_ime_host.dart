import 'package:flutter/gestures.dart' show kTouchSlop;
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:xterm/xterm.dart';

/// Result of processing a single [TextEditingValue] update from the platform IME.
class TerminalImeUpdate {
  const TerminalImeUpdate({
    required this.composingText,
    required this.insertedText,
    required this.deleted,
    required this.shouldReset,
  });

  /// Active uncommitted IME composition text (e.g. Chinese pinyin), or `null`
  /// when no composition is in progress.
  final String? composingText;

  /// Committed text delta to forward to the terminal (may contain `\n`/`\r`).
  final String insertedText;

  /// Whether a Backspace keypress was detected via sentinel deletion.
  final bool deleted;

  /// Whether the platform [TextInputConnection] should be reset back to
  /// [TerminalImeSession.initialValue].
  final bool shouldReset;
}

/// Pure, platform-agnostic state machine for mobile/desktop IME input into an
/// xterm [Terminal].
///
/// Works around two `xterm` 4.0.0 Android bugs:
/// 1. `TerminalView`'s internal `CustomTextEdit` requests
///    [TextInputAction.newline] (showing `换行` on Chinese/Android IMEs), but
///    `TerminalView.onAction` only checks `action == TextInputAction.done` and
///    silently drops `TextInputAction.newline` and other enter-like actions.
/// 2. `CustomTextEdit` loses or misclassifies characters when an Android IME
///    replaces or inserts around the 2-space delete-detection sentinel, and
///    replays delayed composition commits after out-of-band Enter / keybar taps.
class TerminalImeSession {
  static const String sentinel = '  ';

  static const TextEditingValue initialValue = TextEditingValue(
    text: sentinel,
    selection: TextSelection.collapsed(offset: sentinel.length),
  );

  TextEditingValue _currentValue = initialValue;
  String? _composingText;
  String? _swallowNextEcho;

  TextEditingValue get currentValue => _currentValue;

  String? get composingText => _composingText;

  bool get isComposing => _composingText != null && _composingText!.isNotEmpty;

  /// Returns whether [action] from the soft keyboard should send Enter to the
  /// terminal.
  static bool isEnterAction(TextInputAction action) {
    return switch (action) {
      TextInputAction.done ||
      TextInputAction.newline ||
      TextInputAction.go ||
      TextInputAction.send ||
      TextInputAction.next ||
      TextInputAction.search ||
      TextInputAction.unspecified ||
      TextInputAction.none ||
      TextInputAction.continueAction ||
      TextInputAction.join ||
      TextInputAction.route => true,
      TextInputAction.previous || TextInputAction.emergencyCall => false,
    };
  }

  /// Resets all editing state back to [initialValue].
  void reset() {
    _currentValue = initialValue;
    _composingText = null;
    _swallowNextEcho = null;
  }

  /// Processes an incoming [TextEditingValue] from [TextInputClient.updateEditingValue].
  TerminalImeUpdate handleEditingValue(TextEditingValue value) {
    _currentValue = value;

    if (!value.composing.isCollapsed) {
      final start = value.composing.start.clamp(0, value.text.length);
      final end = value.composing.end.clamp(start, value.text.length);
      final composing = value.text.substring(start, end);
      _composingText = composing.isEmpty ? null : composing;
      return TerminalImeUpdate(
        composingText: _composingText,
        insertedText: '',
        deleted: false,
        shouldReset: false,
      );
    }

    _composingText = null;
    final echo = _swallowNextEcho;
    _swallowNextEcho = null;

    if (value.text == sentinel) {
      return const TerminalImeUpdate(
        composingText: null,
        insertedText: '',
        deleted: false,
        shouldReset: false,
      );
    }

    if (value.text.length < sentinel.length &&
        sentinel.startsWith(value.text)) {
      _currentValue = initialValue;
      return const TerminalImeUpdate(
        composingText: null,
        insertedText: '',
        deleted: true,
        shouldReset: true,
      );
    }

    String delta;
    if (value.text.startsWith(sentinel)) {
      delta = value.text.substring(sentinel.length);
    } else if (value.text.endsWith(sentinel)) {
      delta = value.text.substring(0, value.text.length - sentinel.length);
    } else if (value.text.length >= 2 &&
        value.text.startsWith(' ') &&
        value.text.endsWith(' ')) {
      delta = value.text.substring(1, value.text.length - 1);
    } else {
      delta = value.text;
    }

    if (echo != null && echo.isNotEmpty) {
      if (delta == echo) {
        delta = '';
      } else if (delta.startsWith(echo)) {
        delta = delta.substring(echo.length);
      }
    }

    _currentValue = initialValue;
    return TerminalImeUpdate(
      composingText: null,
      insertedText: delta,
      deleted: false,
      shouldReset: true,
    );
  }

  /// Resolves an active IME composition out-of-band (for example when the user
  /// taps Enter or a shortcut chip before the IME finalizes composing).
  ///
  /// When [commit] is `true`, returns the text to emit to the terminal; when
  /// `false`, discards it. Either way, arms a one-shot guard so a delayed echo
  /// from Android's IME is not typed a second time.
  String resolveComposing({required bool commit}) {
    final pending = _composingText;
    _composingText = null;
    _currentValue = initialValue;
    if (pending == null || pending.isEmpty) {
      return '';
    }
    _swallowNextEcho = pending;
    return commit ? pending : '';
  }
}

/// Dispatches committed text (potentially containing `\r` / `\n`) to [terminal],
/// converting line breaks into proper [TerminalKey.enter] key events.
void dispatchTerminalText(Terminal terminal, String text) {
  if (text.isEmpty) return;
  if (!text.contains('\n') && !text.contains('\r')) {
    terminal.textInput(text);
    return;
  }
  final normalized = text.replaceAll('\r\n', '\n').replaceAll('\r', '\n');
  final parts = normalized.split('\n');
  for (var i = 0; i < parts.length; i++) {
    if (parts[i].isNotEmpty) {
      terminal.textInput(parts[i]);
    }
    if (i + 1 < parts.length) {
      terminal.keyInput(TerminalKey.enter);
    }
  }
}

/// Simple canonical line buffer for non-PTY pipe shells (PRoot / `/system/bin/sh`).
///
/// Pipe-backed shells have no kernel tty line discipline, so sending raw `\x7f`
/// directly to `stdin` corrupts the command line instead of erasing a character.
/// Buffering until newline lets Backspace, `Ctrl+U`, `Ctrl+C`, and multi-line
/// pastes work predictably.
class NonPtyLineBuffer {
  final List<int> _runes = <int>[];

  String get currentLine => String.fromCharCodes(_runes);

  void clear() => _runes.clear();

  /// Processes [data] from [Terminal.onOutput], forwarding completed lines to
  /// [writeStdin] and local echo sequences to [writeEcho].
  void handleInput(
    String data, {
    required void Function(String chunk) writeStdin,
    required void Function(String echo) writeEcho,
    required VoidCallback onSigInt,
    VoidCallback? onEof,
  }) {
    if (data.isEmpty) return;

    if (data == '\x03') {
      _runes.clear();
      onSigInt();
      writeEcho('^C\r\n');
      return;
    }

    if (data == '\x04') {
      if (_runes.isNotEmpty) {
        final flushed = String.fromCharCodes(_runes);
        _runes.clear();
        writeStdin(flushed);
      } else {
        onEof?.call();
      }
      return;
    }

    if (data == '\x15') {
      _eraseAllVisual(writeEcho);
      return;
    }

    if (data == '\x7f' || data == '\b') {
      _popOneRune(writeEcho);
      return;
    }

    if (data == '\r' || data == '\n' || data == '\r\n') {
      final line = '${String.fromCharCodes(_runes)}\n';
      _runes.clear();
      writeStdin(line);
      writeEcho('\r\n');
      return;
    }

    // Forward escape sequences (arrows, Esc) directly without corrupting echo.
    if (data.startsWith('\x1b')) {
      writeStdin(data);
      return;
    }

    final normalized = data.replaceAll('\r\n', '\n').replaceAll('\r', '\n');
    if (normalized.contains('\n')) {
      final lines = normalized.split('\n');
      for (var i = 0; i < lines.length; i++) {
        final seg = lines[i];
        if (seg.isNotEmpty) {
          _appendPrintable(seg, writeEcho);
        }
        if (i + 1 < lines.length) {
          final line = '${String.fromCharCodes(_runes)}\n';
          _runes.clear();
          writeStdin(line);
          writeEcho('\r\n');
        }
      }
      return;
    }

    _appendPrintable(normalized, writeEcho);
  }

  void _appendPrintable(String text, void Function(String echo) writeEcho) {
    final buf = StringBuffer();
    for (final rune in text.runes) {
      if (rune == 0x7f || rune == 0x08) {
        if (buf.isNotEmpty) {
          writeEcho(buf.toString());
          buf.clear();
        }
        _popOneRune(writeEcho);
      } else if (rune >= 32 || rune == 9) {
        _runes.add(rune);
        buf.writeCharCode(rune);
      }
    }
    if (buf.isNotEmpty) {
      writeEcho(buf.toString());
    }
  }

  void _popOneRune(void Function(String echo) writeEcho) {
    if (_runes.isEmpty) return;
    final removed = _runes.removeLast();
    final cols = _isWideRune(removed) ? 2 : 1;
    writeEcho(cols == 2 ? '\b \b\b \b' : '\b \b');
  }

  void _eraseAllVisual(void Function(String echo) writeEcho) {
    while (_runes.isNotEmpty) {
      _popOneRune(writeEcho);
    }
  }

  static bool _isWideRune(int rune) {
    return (rune >= 0x1100 && rune <= 0x115f) ||
        (rune >= 0x2e80 && rune <= 0xa4cf) ||
        (rune >= 0xac00 && rune <= 0xd7a3) ||
        (rune >= 0xf900 && rune <= 0xfaff) ||
        (rune >= 0xfe10 && rune <= 0xfe6f) ||
        (rune >= 0xff00 && rune <= 0xff60) ||
        (rune >= 0xffe0 && rune <= 0xffe6) ||
        (rune >= 0x1f300 && rune <= 0x1faff) ||
        (rune >= 0x20000 && rune <= 0x3fffd);
  }
}

/// Imperative controller for a mounted [TerminalImeView].
class TerminalImeController {
  _TerminalImeViewState? _state;

  void _attach(_TerminalImeViewState state) => _state = state;

  void _detach(_TerminalImeViewState state) {
    if (_state == state) _state = null;
  }

  /// Opens or re-shows the soft keyboard for the bound terminal.
  void requestKeyboard({bool reattachIfHidden = true}) =>
      _state?.requestKeyboard(reattachIfHidden: reattachIfHidden);

  /// Closes the soft keyboard for the bound terminal.
  void closeKeyboard() => _state?.closeKeyboard();

  /// Toggles the soft keyboard visibility for the bound terminal.
  void toggleKeyboard(BuildContext context) => _state?.toggleKeyboard(context);

  /// Commits any in-progress IME composition text to the terminal before an
  /// out-of-band keybar action (such as `Tab`, `↵`, or paste).
  void commitComposing() => _state?.commitComposing();

  /// Discards any in-progress IME composition text before abort keys (`Ctrl+C`,
  /// `Esc`).
  void discardComposing() => _state?.discardComposing();
}

/// Wraps [TerminalView] with an Android-safe [TextInputClient] implementation
/// so soft-keyboard Enter (`TextInputAction.newline` / `done` / `\n` commits),
/// Backspace, and CJK composition work reliably across IMEs.
class TerminalImeView extends StatefulWidget {
  const TerminalImeView({
    super.key,
    required this.terminal,
    required this.controller,
    required this.focusNode,
    required this.scrollController,
    required this.imeController,
    required this.active,
    this.autofocus = false,
    this.readOnly = false,
    this.padding = const EdgeInsets.all(10),
    this.textStyle = const TerminalStyle(),
    this.inputType = TextInputType.emailAddress,
    this.keyboardAppearance = Brightness.dark,
    this.terminalViewKey,
  });

  final Terminal terminal;
  final TerminalController controller;
  final FocusNode focusNode;
  final ScrollController scrollController;
  final TerminalImeController imeController;
  final bool active;
  final bool autofocus;
  final bool readOnly;
  final EdgeInsets padding;
  final TerminalStyle textStyle;
  final TextInputType inputType;
  final Brightness keyboardAppearance;
  final Key? terminalViewKey;

  @override
  State<TerminalImeView> createState() => _TerminalImeViewState();
}

class _TerminalImeViewState extends State<TerminalImeView> with TextInputClient {
  static const Duration _maxTapDuration = Duration(milliseconds: 500);

  final TerminalImeSession _session = TerminalImeSession();
  TextInputConnection? _connection;
  int? _activePointer;
  Offset? _pointerDownPosition;
  DateTime? _pointerDownAt;
  bool _hadSelectionOnPointerDown = false;
  bool _pointerMovedBeyondSlop = false;
  String? _composingPreview;

  bool get _hasInputConnection => _connection != null && _connection!.attached;

  bool get _canConnect => widget.active && !widget.readOnly;

  @override
  void initState() {
    super.initState();
    widget.imeController._attach(this);
    widget.focusNode.addListener(_onFocusChange);
    if (widget.active && widget.autofocus && !widget.readOnly) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || !_canConnect) return;
        requestKeyboard();
      });
    }
  }

  @override
  void didUpdateWidget(covariant TerminalImeView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.imeController != widget.imeController) {
      oldWidget.imeController._detach(this);
      widget.imeController._attach(this);
    }
    if (oldWidget.focusNode != widget.focusNode) {
      oldWidget.focusNode.removeListener(_onFocusChange);
      widget.focusNode.addListener(_onFocusChange);
    }

    if (!_canConnect) {
      _closeInputConnectionIfNeeded();
      if (widget.focusNode.hasFocus) {
        widget.focusNode.unfocus();
      }
    } else if (!oldWidget.active && widget.active) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || !_canConnect) return;
        requestKeyboard(reattachIfHidden: true);
      });
    } else if (oldWidget.readOnly &&
        !widget.readOnly &&
        widget.focusNode.hasFocus) {
      _openInputConnection();
    }
  }

  @override
  void dispose() {
    widget.imeController._detach(this);
    widget.focusNode.removeListener(_onFocusChange);
    _closeInputConnectionIfNeeded();
    super.dispose();
  }

  bool _isSoftKeyboardVisible(BuildContext ctx) {
    final mediaBottom = MediaQuery.maybeViewInsetsOf(ctx)?.bottom ?? 0;
    final viewBottom = View.maybeOf(ctx)?.viewInsets.bottom ?? 0;
    return mediaBottom > 0 || viewBottom > 0;
  }

  void requestKeyboard({bool reattachIfHidden = false}) {
    if (!_canConnect || !mounted) return;
    final keyboardHidden = !_isSoftKeyboardVisible(context);
    if (!widget.focusNode.hasFocus) {
      widget.focusNode.requestFocus();
    }
    _openInputConnection(forceReattach: reattachIfHidden && keyboardHidden);
  }

  void closeKeyboard() {
    _closeInputConnectionIfNeeded();
    SystemChannels.textInput.invokeMethod<void>('TextInput.hide').ignore();
  }

  void toggleKeyboard(BuildContext context) {
    if (!_canConnect || !mounted) return;
    if (_isSoftKeyboardVisible(context)) {
      closeKeyboard();
    } else {
      requestKeyboard(reattachIfHidden: true);
    }
  }

  void commitComposing() {
    final text = _session.resolveComposing(commit: true);
    if (_composingPreview != null && mounted) {
      setState(() => _composingPreview = null);
    } else {
      _composingPreview = null;
    }
    if (text.isEmpty) return;
    _scrollToBottom();
    dispatchTerminalText(widget.terminal, text);
    _syncEditingState();
  }

  void discardComposing() {
    final hadPending = _session.isComposing;
    _session.resolveComposing(commit: false);
    if (_composingPreview != null && mounted) {
      setState(() => _composingPreview = null);
    } else {
      _composingPreview = null;
    }
    if (hadPending) {
      _syncEditingState();
    }
  }

  void _onFocusChange() {
    if (_canConnect && widget.focusNode.hasFocus) {
      widget.focusNode.consumeKeyboardToken();
      _openInputConnection();
    } else if (!widget.focusNode.hasFocus || !_canConnect) {
      _closeInputConnectionIfNeeded();
    }
  }

  void _openInputConnection({bool forceReattach = false}) {
    if (!mounted || !_canConnect) return;
    if (_hasInputConnection) {
      if (!forceReattach) {
        _connection!.show();
        return;
      }
      // On Android (especially HyperOS/HarmonyOS/OneUI), after the user hides
      // the IME via the Back button, FocusNode.hasFocus and _connection.attached
      // often stay true while show() alone is ignored. Re-attaching forces
      // TextInputPlugin.restartInput() + showSoftInput() cleanly.
      commitComposing();
      _connection!.close();
      _connection = null;
    }
    _session.reset();
    final config = TextInputConfiguration(
      viewId: View.maybeOf(context)?.viewId,
      inputType: widget.inputType,
      inputAction: TextInputAction.newline,
      keyboardAppearance: widget.keyboardAppearance,
      autocorrect: false,
      enableSuggestions: false,
      enableIMEPersonalizedLearning: false,
      smartDashesType: SmartDashesType.disabled,
      smartQuotesType: SmartQuotesType.disabled,
    );
    _connection = TextInput.attach(this, config);
    _connection!.show();
    _connection!.setEditingState(TerminalImeSession.initialValue);
  }

  void _closeInputConnectionIfNeeded() {
    if (_connection != null) {
      if (_connection!.attached) {
        _connection!.close();
      }
      _connection = null;
    }
    _session.reset();
    if (_composingPreview != null && mounted) {
      setState(() => _composingPreview = null);
    } else {
      _composingPreview = null;
    }
  }

  void _syncEditingState() {
    if (_hasInputConnection) {
      _connection!.setEditingState(TerminalImeSession.initialValue);
    }
  }

  void _scrollToBottom() {
    if (widget.scrollController.hasClients) {
      widget.scrollController.jumpTo(
        widget.scrollController.position.maxScrollExtent,
      );
    }
  }

  void _resetPointerTracking() {
    _activePointer = null;
    _pointerDownPosition = null;
    _pointerDownAt = null;
    _pointerMovedBeyondSlop = false;
  }

  void _handlePointerDown(PointerDownEvent event) {
    if (_activePointer != null) {
      // Multi-touch gesture (e.g. pinch); suppress tap-to-keyboard.
      _pointerMovedBeyondSlop = true;
      return;
    }
    _activePointer = event.pointer;
    _pointerDownPosition = event.position;
    _pointerDownAt = DateTime.now();
    _hadSelectionOnPointerDown = widget.controller.selection != null;
    _pointerMovedBeyondSlop = false;
  }

  void _handlePointerMove(PointerMoveEvent event) {
    if (event.pointer != _activePointer || _pointerDownPosition == null) return;
    if ((event.position - _pointerDownPosition!).distance > kTouchSlop) {
      _pointerMovedBeyondSlop = true;
    }
  }

  void _handlePointerUp(PointerUpEvent event) {
    if (event.pointer != _activePointer) return;
    final downPos = _pointerDownPosition;
    final downAt = _pointerDownAt;
    final moved = _pointerMovedBeyondSlop;
    final hadSelection = _hadSelectionOnPointerDown;
    _resetPointerTracking();

    if (hadSelection || moved || downPos == null || downAt == null) return;
    if ((event.position - downPos).distance > kTouchSlop) return;
    if (DateTime.now().difference(downAt) > _maxTapDuration) return;
    if (widget.controller.selection != null) return;

    // xterm 4.0.0's TerminalGestureDetector accepts onTapUp but never invokes
    // it, so we re-summon the soft keyboard directly on clean pointer taps.
    requestKeyboard(reattachIfHidden: true);
  }

  void _handlePointerCancel(PointerCancelEvent event) {
    if (event.pointer == _activePointer) {
      _resetPointerTracking();
    }
  }

  KeyEventResult _handleKeyEvent(FocusNode focusNode, KeyEvent event) {
    if (_session.isComposing) {
      return KeyEventResult.skipRemainingHandlers;
    }
    return KeyEventResult.ignored;
  }

  @override
  TextEditingValue? get currentTextEditingValue => _session.currentValue;

  @override
  AutofillScope? get currentAutofillScope => null;

  @override
  void updateEditingValue(TextEditingValue value) {
    if (!_canConnect) return;
    final update = _session.handleEditingValue(value);
    if (_composingPreview != update.composingText && mounted) {
      setState(() => _composingPreview = update.composingText);
    }

    if (update.deleted) {
      _scrollToBottom();
      widget.terminal.keyInput(TerminalKey.backspace);
    } else if (update.insertedText.isNotEmpty) {
      _scrollToBottom();
      dispatchTerminalText(widget.terminal, update.insertedText);
    }

    if (update.shouldReset) {
      _syncEditingState();
    }
  }

  @override
  void performAction(TextInputAction action) {
    if (!_canConnect) return;
    if (!TerminalImeSession.isEnterAction(action)) return;
    commitComposing();
    _scrollToBottom();
    widget.terminal.keyInput(TerminalKey.enter);
  }

  @override
  void updateFloatingCursor(RawFloatingCursorPoint point) {}

  @override
  void showAutocorrectionPromptRect(int start, int end) {}

  @override
  void connectionClosed() {
    _connection = null;
    _session.reset();
    if (_composingPreview != null && mounted) {
      setState(() => _composingPreview = null);
    } else {
      _composingPreview = null;
    }
  }

  @override
  void performPrivateCommand(String action, Map<String, dynamic> data) {}

  @override
  void insertTextPlaceholder(Size size) {}

  @override
  void removeTextPlaceholder() {}

  @override
  void showToolbar() {}

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final composing = _composingPreview;
    return Stack(
      children: [
        Listener(
          behavior: HitTestBehavior.translucent,
          onPointerDown: _handlePointerDown,
          onPointerMove: _handlePointerMove,
          onPointerUp: _handlePointerUp,
          onPointerCancel: _handlePointerCancel,
          child: TerminalView(
            widget.terminal,
            key: widget.terminalViewKey,
            controller: widget.controller,
            focusNode: widget.focusNode,
            scrollController: widget.scrollController,
            autofocus: widget.autofocus && widget.active,
            readOnly: widget.readOnly,
            hardwareKeyboardOnly: true,
            keyboardAppearance: widget.keyboardAppearance,
            padding: widget.padding,
            textStyle: widget.textStyle,
            onKeyEvent: _handleKeyEvent,
          ),
        ),
        if (composing != null && composing.isNotEmpty)
          Positioned(
            left: 10,
            bottom: 8,
            child: IgnorePointer(
              child: Container(
                key: const ValueKey('term-composing-pill'),
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                decoration: BoxDecoration(
                  color: scheme.surfaceContainerHighest.withValues(alpha: 0.92),
                  borderRadius: BorderRadius.circular(6),
                  border: Border.all(
                    color: scheme.primary.withValues(alpha: 0.55),
                  ),
                ),
                child: Text(
                  composing,
                  style: TextStyle(
                    fontFamily: 'JetBrainsMono',
                    fontSize: 12,
                    color: scheme.onSurface,
                    decoration: TextDecoration.underline,
                    decorationColor: scheme.primary,
                  ),
                ),
              ),
            ),
          ),
      ],
    );
  }
}
