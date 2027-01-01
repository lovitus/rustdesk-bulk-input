/// Pure-Dart live IME incremental diff engine and Desktop Direct-IME key router.
///
/// Shared by both Mobile (Android / iOS soft keyboard) and Desktop (Windows /
/// macOS Direct Local IME mode). Keeping this module free of Flutter UI imports
/// lets CI run the full edge-case suite directly under `dart test`.

const String kLiveImeAnchor = ' ';
const int kLiveImeMaxCommittedTail = 64;
const int kLiveImeMaxAutoBackspace = 16;
const int kLiveImeChunkMaxCodeUnits = 48;

enum LiveImeOpType {
  backspace,
  text,
  enter,
  space,
  tab,
  hotkeyChar,
  hotkeyKey,
}

class LiveImeOp {
  final LiveImeOpType type;
  final String text;
  final int count;
  final bool shift;

  const LiveImeOp._({
    required this.type,
    this.text = '',
    this.count = 1,
    this.shift = false,
  });

  const LiveImeOp.backspace([int count = 1])
      : this._(type: LiveImeOpType.backspace, count: count);

  const LiveImeOp.text(String value)
      : this._(type: LiveImeOpType.text, text: value);

  const LiveImeOp.enter({bool shift = false})
      : this._(type: LiveImeOpType.enter, shift: shift);

  const LiveImeOp.space() : this._(type: LiveImeOpType.space);

  const LiveImeOp.tab() : this._(type: LiveImeOpType.tab);

  const LiveImeOp.hotkeyChar(String ch)
      : this._(type: LiveImeOpType.hotkeyChar, text: ch);

  const LiveImeOp.hotkeyKey(String vkName)
      : this._(type: LiveImeOpType.hotkeyKey, text: vkName);

  @override
  bool operator ==(Object other) =>
      other is LiveImeOp &&
      other.type == type &&
      other.text == text &&
      other.count == count &&
      other.shift == shift;

  @override
  int get hashCode => Object.hash(type, text, count, shift);

  @override
  String toString() =>
      'LiveImeOp($type, text: "$text", count: $count, shift: $shift)';
}

class LiveImeSnapshot {
  final String text;
  final int selectionOffset;
  final int composingStart;
  final int composingEnd;

  const LiveImeSnapshot({
    required this.text,
    this.selectionOffset = -1,
    this.composingStart = -1,
    this.composingEnd = -1,
  });
}

class LiveImeUpdate {
  final List<LiveImeOp> ops;
  final String composingText;
  final bool needsControllerSync;
  final String syncText;
  final int syncCursorOffset;

  const LiveImeUpdate({
    required this.ops,
    required this.composingText,
    this.needsControllerSync = false,
    this.syncText = '',
    this.syncCursorOffset = 0,
  });
}

class LiveImeEngine {
  final bool useAnchor;
  final int maxCommittedTail;
  final int maxAutoBackspace;

  String _lastCommitted = '';
  String _lastComposing = '';
  bool rawAsciiMode = false;

  LiveImeEngine({
    this.useAnchor = true,
    this.maxCommittedTail = kLiveImeMaxCommittedTail,
    this.maxAutoBackspace = kLiveImeMaxAutoBackspace,
  });

  String get lastCommitted => _lastCommitted;
  String get composingText => _lastComposing;
  bool get isComposing => _lastComposing.isNotEmpty;
  String get initialText => useAnchor ? kLiveImeAnchor : '';
  int get initialCursorOffset => initialText.length;

  /// Clears committed tail and composing state (call whenever the remote cursor
  /// may have moved: canvas tap/click, Enter, navigation key, shortcut, or
  /// session switch).
  LiveImeUpdate reset() {
    _lastCommitted = '';
    _lastComposing = '';
    final t = initialText;
    return LiveImeUpdate(
      ops: const <LiveImeOp>[],
      composingText: '',
      needsControllerSync: true,
      syncText: t,
      syncCursorOffset: t.length,
    );
  }

  /// Processes a new editing value from the local input field and returns the
  /// exact remote operations to dispatch plus any local controller sync needed.
  LiveImeUpdate process(
    LiveImeSnapshot snap, {
    bool hasHotkeyModifier = false,
  }) {
    final text = snap.text;
    String rawBody;
    int compStart = snap.composingStart;
    int compEnd = snap.composingEnd;
    bool anchorStripped = false;

    if (useAnchor) {
      if (text.isEmpty) {
        final oldRunes = _lastCommitted.runes.length;
        final List<LiveImeOp> ops;
        if (oldRunes == 0) {
          // User tapped Backspace on the neutral anchor itself -> remote delete.
          ops = const <LiveImeOp>[LiveImeOp.backspace(1)];
        } else if (oldRunes <= 2) {
          // User deleted the last 1-2 committed chars along with the anchor.
          ops = <LiveImeOp>[LiveImeOp.backspace(oldRunes)];
        } else {
          // Disaster guard: abnormal IME field wipe must not nuke remote text.
          ops = const <LiveImeOp>[];
        }
        _lastCommitted = '';
        _lastComposing = '';
        return LiveImeUpdate(
          ops: ops,
          composingText: '',
          needsControllerSync: true,
          syncText: kLiveImeAnchor,
          syncCursorOffset: kLiveImeAnchor.length,
        );
      }
      if (text.startsWith(kLiveImeAnchor)) {
        rawBody = text.substring(kLiveImeAnchor.length);
        if (compStart >= 0 && compEnd > compStart) {
          compStart = (compStart - kLiveImeAnchor.length).clamp(0, rawBody.length);
          compEnd = (compEnd - kLiveImeAnchor.length).clamp(0, rawBody.length);
        }
      } else {
        // Voice dictation or third-party IME stripped/overwrote the anchor.
        rawBody = text;
        anchorStripped = true;
        if (compStart >= 0 && compEnd > compStart) {
          compStart = compStart.clamp(0, rawBody.length);
          compEnd = compEnd.clamp(0, rawBody.length);
        }
      }
    } else {
      rawBody = text;
      if (compStart >= 0 && compEnd > compStart) {
        compStart = compStart.clamp(0, rawBody.length);
        compEnd = compEnd.clamp(0, rawBody.length);
      }
    }

    var composingValid =
        compStart >= 0 && compEnd > compStart && compEnd <= rawBody.length;
    var composingSlice =
        composingValid ? rawBody.substring(compStart, compEnd) : '';

    // 1. Mobile hotkey modifier bypass (Ctrl / Alt / Cmd active in KeyHelpTools):
    // Even if Gboard puts 'c' inside composing, fire Ctrl+C immediately and
    // reset the buffer instead of holding it in composing.
    if (hasHotkeyModifier) {
      final hotkeyOp = _extractHotkeyOp(rawBody);
      if (hotkeyOp != null) {
        _lastCommitted = '';
        _lastComposing = '';
        final t = initialText;
        return LiveImeUpdate(
          ops: <LiveImeOp>[hotkeyOp],
          composingText: '',
          needsControllerSync: true,
          syncText: t,
          syncCursorOffset: t.length,
        );
      }
    }

    // 2. RAW ASCII pass-through mode (for Vim / SSH terminal / passwords):
    // Do not buffer pure ASCII composing words; emit every keystroke immediately.
    if (rawAsciiMode &&
        composingValid &&
        _isPureAsciiPrintable(composingSlice)) {
      composingValid = false;
      composingSlice = '';
    }

    // 3. Extract effective committed text (handles both end-of-buffer composing
    // and mid-text composing such as typing inside auto-paired "()").
    final effectiveCommitted = composingValid
        ? (rawBody.substring(0, compStart) + rawBody.substring(compEnd))
        : rawBody;

    final oldRunes = _lastCommitted.runes.toList(growable: false);
    final newRunes = effectiveCommitted.runes.toList(growable: false);

    // 4. Disaster guard: sudden full-clear of >2 committed runes with nothing
    // composing is usually an IME engine reset, not a single Backspace press.
    if (!composingValid && newRunes.isEmpty && oldRunes.length > 2) {
      _lastCommitted = '';
      _lastComposing = '';
      final t = initialText;
      return LiveImeUpdate(
        ops: const <LiveImeOp>[],
        composingText: '',
        needsControllerSync: useAnchor,
        syncText: t,
        syncCursorOffset: t.length,
      );
    }

    // 5. Rune-level longest common prefix diff (never splits UTF-16 surrogate
    // pairs and sends 1 VK_BACK per emoji/CJK char).
    var lcp = 0;
    final minLen =
        oldRunes.length < newRunes.length ? oldRunes.length : newRunes.length;
    while (lcp < minLen && oldRunes[lcp] == newRunes[lcp]) {
      lcp++;
    }

    var backspaces = oldRunes.length - lcp;
    var insertText = lcp < newRunes.length
        ? String.fromCharCodes(newRunes.sublist(lcp))
        : '';

    // Cap runaway automatic backspaces from buggy voice/IME full-rewrites.
    if (backspaces > maxAutoBackspace) {
      backspaces = 0;
      insertText = effectiveCommitted == _lastCommitted ? '' : effectiveCommitted;
    }

    final ops = <LiveImeOp>[];
    var shouldResetAfterOps = false;

    if (backspaces > 0) {
      ops.add(LiveImeOp.backspace(backspaces));
    }

    if (insertText.isNotEmpty) {
      if (backspaces == 0 && insertText == ' ') {
        ops.add(const LiveImeOp.space());
      } else if (backspaces == 0 && insertText == '\t') {
        ops.add(const LiveImeOp.tab());
        shouldResetAfterOps = true;
      } else {
        final expanded = _expandControlAndChunks(insertText);
        ops.addAll(expanded.ops);
        if (expanded.hadControlBreak) {
          shouldResetAfterOps = true;
        }
      }
    }

    // 6. Update internal state & decide whether local controller needs sync.
    if (shouldResetAfterOps && !composingValid) {
      _lastCommitted = '';
      _lastComposing = '';
      final t = initialText;
      return LiveImeUpdate(
        ops: ops,
        composingText: '',
        needsControllerSync: true,
        syncText: t,
        syncCursorOffset: t.length,
      );
    }

    _lastCommitted = effectiveCommitted;
    _lastComposing = composingSlice;

    if (!composingValid) {
      if (newRunes.length > maxCommittedTail) {
        final keep = maxCommittedTail ~/ 2;
        final trimmed =
            String.fromCharCodes(newRunes.sublist(newRunes.length - keep));
        _lastCommitted = trimmed;
        final synced = initialText + trimmed;
        return LiveImeUpdate(
          ops: ops,
          composingText: '',
          needsControllerSync: true,
          syncText: synced,
          syncCursorOffset: synced.length,
        );
      }
      if (anchorStripped) {
        final synced = kLiveImeAnchor + _lastCommitted;
        return LiveImeUpdate(
          ops: ops,
          composingText: '',
          needsControllerSync: true,
          syncText: synced,
          syncCursorOffset: synced.length,
        );
      }
    }

    return LiveImeUpdate(
      ops: ops,
      composingText: composingSlice,
    );
  }

  LiveImeOp? _extractHotkeyOp(String rawBody) {
    final oldRunes = _lastCommitted.runes.toList(growable: false);
    final rawRunes = rawBody.runes.toList(growable: false);
    if (rawRunes.length < oldRunes.length) {
      return const LiveImeOp.hotkeyKey('VK_BACK');
    }
    var lcp = 0;
    final minLen =
        oldRunes.length < rawRunes.length ? oldRunes.length : rawRunes.length;
    while (lcp < minLen && oldRunes[lcp] == rawRunes[lcp]) {
      lcp++;
    }
    if (rawRunes.length - lcp != 1) return null;
    final cp = rawRunes[lcp];
    if (cp == 0x0A || cp == 0x0D) {
      return const LiveImeOp.hotkeyKey('VK_RETURN');
    }
    if (cp == 0x09) {
      return const LiveImeOp.hotkeyKey('VK_TAB');
    }
    if (cp == 0x20) {
      return const LiveImeOp.hotkeyKey('VK_SPACE');
    }
    if (cp >= 0x21 && cp <= 0x7E) {
      return LiveImeOp.hotkeyChar(String.fromCharCode(cp).toLowerCase());
    }
    return null;
  }
}

class _ExpandedText {
  final List<LiveImeOp> ops;
  final bool hadControlBreak;
  const _ExpandedText(this.ops, this.hadControlBreak);
}

_ExpandedText _expandControlAndChunks(String raw) {
  final normalized = raw.replaceAll('\r\n', '\n').replaceAll('\r', '\n');
  final ops = <LiveImeOp>[];
  var hadBreak = false;
  final buf = StringBuffer();

  void flushBuf() {
    if (buf.isEmpty) return;
    final s = buf.toString();
    buf.clear();
    for (final chunk in _chunkProtectingSurrogates(s, kLiveImeChunkMaxCodeUnits)) {
      ops.add(LiveImeOp.text(chunk));
    }
  }

  for (var i = 0; i < normalized.length; i++) {
    final cu = normalized.codeUnitAt(i);
    if (cu == 0x0A) {
      flushBuf();
      ops.add(const LiveImeOp.enter());
      hadBreak = true;
    } else if (cu == 0x09) {
      flushBuf();
      ops.add(const LiveImeOp.tab());
      hadBreak = true;
    } else {
      buf.writeCharCode(cu);
    }
  }
  flushBuf();
  return _ExpandedText(ops, hadBreak);
}

List<String> _chunkProtectingSurrogates(String text, int maxChunk) {
  if (text.length <= maxChunk) return <String>[text];
  final chunks = <String>[];
  var i = 0;
  while (i < text.length) {
    var end = i + maxChunk;
    if (end >= text.length) {
      end = text.length;
    } else {
      final last = text.codeUnitAt(end - 1);
      if (last >= 0xD800 && last <= 0xDBFF) {
        end -= 1;
      }
    }
    chunks.add(text.substring(i, end));
    i = end;
  }
  return chunks;
}

bool _isPureAsciiPrintable(String s) {
  if (s.isEmpty) return false;
  for (var i = 0; i < s.length; i++) {
    final cu = s.codeUnitAt(i);
    if (cu < 0x20 || cu > 0x7E) return false;
  }
  return true;
}

// ============================================================================
// Desktop Direct Local IME Key Router (pure Dart, zero Flutter imports)
// ============================================================================

enum DirectImeKeyDisposition {
  /// Leave the event untouched so the local TextField / OS IME handles it.
  ignoreForLocalIme,

  /// Forward the key directly to the remote host via `bind.sessionInputKey`.
  forwardToRemote,

  /// Consume without forwarding (e.g. KeyUp of an already-forwarded shortcut so
  /// the local TextField doesn't react to it).
  consumeOnly,
}

class DirectImeKeyDecision {
  final DirectImeKeyDisposition disposition;
  final String vkName;
  final bool alt;
  final bool ctrl;
  final bool shift;
  final bool command;
  final bool resetTail;

  const DirectImeKeyDecision.ignore()
      : disposition = DirectImeKeyDisposition.ignoreForLocalIme,
        vkName = '',
        alt = false,
        ctrl = false,
        shift = false,
        command = false,
        resetTail = false;

  const DirectImeKeyDecision.consume()
      : disposition = DirectImeKeyDisposition.consumeOnly,
        vkName = '',
        alt = false,
        ctrl = false,
        shift = false,
        command = false,
        resetTail = false;

  const DirectImeKeyDecision.forward({
    required this.vkName,
    this.alt = false,
    this.ctrl = false,
    this.shift = false,
    this.command = false,
    this.resetTail = true,
  }) : disposition = DirectImeKeyDisposition.forwardToRemote;

  @override
  bool operator ==(Object other) =>
      other is DirectImeKeyDecision &&
      other.disposition == disposition &&
      other.vkName == vkName &&
      other.alt == alt &&
      other.ctrl == ctrl &&
      other.shift == shift &&
      other.command == command &&
      other.resetTail == resetTail;

  @override
  int get hashCode =>
      Object.hash(disposition, vkName, alt, ctrl, shift, command, resetTail);

  @override
  String toString() =>
      'DirectImeKeyDecision($disposition, vk=$vkName, ctrl=$ctrl, alt=$alt, shift=$shift, cmd=$command, reset=$resetTail)';
}

const Map<String, String> _kAlwaysForwardNavAndFnKeys = <String, String>{
  'enter': 'VK_RETURN',
  'numpad_enter': 'VK_RETURN',
  'escape': 'VK_ESCAPE',
  'tab': 'VK_TAB',
  'delete': 'VK_DELETE',
  'insert': 'VK_INSERT',
  'arrow_left': 'VK_LEFT',
  'arrow_right': 'VK_RIGHT',
  'arrow_up': 'VK_UP',
  'arrow_down': 'VK_DOWN',
  'home': 'VK_HOME',
  'end': 'VK_END',
  'page_up': 'VK_PRIOR',
  'page_down': 'VK_NEXT',
  'f1': 'VK_F1',
  'f2': 'VK_F2',
  'f3': 'VK_F3',
  'f4': 'VK_F4',
  'f5': 'VK_F5',
  'f6': 'VK_F6',
  'f7': 'VK_F7',
  'f8': 'VK_F8',
  'f9': 'VK_F9',
  'f10': 'VK_F10',
  'f11': 'VK_F11',
  'f12': 'VK_F12',
};

const Map<String, String> _kHotkeyCharToVk = <String, String>{
  'a': 'VK_A',
  'b': 'VK_B',
  'c': 'VK_C',
  'd': 'VK_D',
  'e': 'VK_E',
  'f': 'VK_F',
  'g': 'VK_G',
  'h': 'VK_H',
  'i': 'VK_I',
  'j': 'VK_J',
  'k': 'VK_K',
  'l': 'VK_L',
  'm': 'VK_M',
  'n': 'VK_N',
  'o': 'VK_O',
  'p': 'VK_P',
  'q': 'VK_Q',
  'r': 'VK_R',
  's': 'VK_S',
  't': 'VK_T',
  'u': 'VK_U',
  'v': 'VK_V',
  'w': 'VK_W',
  'x': 'VK_X',
  'y': 'VK_Y',
  'z': 'VK_Z',
  '0': 'VK_0',
  '1': 'VK_1',
  '2': 'VK_2',
  '3': 'VK_3',
  '4': 'VK_4',
  '5': 'VK_5',
  '6': 'VK_6',
  '7': 'VK_7',
  '8': 'VK_8',
  '9': 'VK_9',
  ',': 'VK_COMMA',
  '.': '.',
  '/': 'VK_SLASH',
  ';': 'VK_SEMICOLON',
  "'": 'VK_QUOTE',
  '[': 'VK_LBRACKET',
  ']': 'VK_RBRACKET',
  '\\': 'VK_BACKSLASH',
  '-': 'VK_MINUS',
  '=': 'VK_PLUS',
  '`': '`',
  'space': 'VK_SPACE',
};

const Set<String> _kBareModifierKeyIds = <String>{
  'shift',
  'control',
  'alt',
  'meta',
  'caps_lock',
  'alt_graph',
  'fn',
};

/// Decides how a hardware key event should be handled while Desktop Direct
/// Local IME mode is active.
///
/// [keyId] is a normalized lowercase key token (`enter`, `backspace`, `tab`,
/// `escape`, `arrow_left`, `f1`..`f12`, `space`, `a`..`z`, `0`..`9`, single
/// ASCII punctuation, or bare modifier token like `shift`).
DirectImeKeyDecision routeDesktopDirectImeKey({
  required String keyId,
  required bool isKeyDownOrRepeat,
  required bool isMacOS,
  required bool composingActive,
  required bool textIsEmpty,
  required bool ctrl,
  required bool alt,
  required bool shift,
  required bool command,
  bool altGraph = false,
}) {
  // 1. Bare modifiers (Shift for Chinese/English switch, CapsLock on macOS,
  // etc.) always belong to the OS / local IME.
  if (_kBareModifierKeyIds.contains(keyId)) {
    return const DirectImeKeyDecision.ignore();
  }

  // 2. While local IME is actively composing (pinyin / candidate bar open),
  // every key (Backspace, Enter, Space, 1-9, arrows, Esc, -/=) MUST go to the
  // local IME.
  if (composingActive) {
    return const DirectImeKeyDecision.ignore();
  }

  // 3. Reserve OS IME switchers so users can freely switch local input sources
  // while Direct Local IME mode is active:
  // - Ctrl+Space (macOS & legacy Windows Chinese IME toggle)
  // - Cmd+Space (macOS Spotlight / IME switch)
  // - Win+Space (Windows input language switch)
  if (keyId == 'space' && !alt && !shift && ((ctrl && !command) || (!ctrl && command))) {
    return const DirectImeKeyDecision.ignore();
  }

  // 4. Backspace handling when not composing:
  if (keyId == 'backspace') {
    final hasMod = ctrl || alt || command;
    if (hasMod || textIsEmpty) {
      if (!isKeyDownOrRepeat) return const DirectImeKeyDecision.consume();
      return DirectImeKeyDecision.forward(
        vkName: 'VK_BACK',
        alt: alt,
        ctrl: ctrl,
        shift: shift,
        command: command,
        resetTail: hasMod,
      );
    }
    // Non-empty committed tail + bare Backspace: let local TextField delete
    // 1 character so LiveImeEngine sends VK_BACK and keeps the tail in sync.
    return const DirectImeKeyDecision.ignore();
  }

  // 5. Navigation, Enter (including Shift+Enter), Tab, Escape, Delete, F1-F12:
  final navVk = _kAlwaysForwardNavAndFnKeys[keyId];
  if (navVk != null) {
    if (!isKeyDownOrRepeat) return const DirectImeKeyDecision.consume();
    return DirectImeKeyDecision.forward(
      vkName: navVk,
      alt: alt,
      ctrl: ctrl,
      shift: shift,
      command: command,
      resetTail: true,
    );
  }

  // 6. Hotkey combinations (Ctrl / Alt / Cmd + letter/digit/punctuation),
  // excluding AltGraph on non-macOS layouts which produces printable symbols.
  final isRealHotkey = (ctrl || alt || command) && !altGraph;
  if (isRealHotkey) {
    // Allow Windows Win+H voice typing to stay local on Windows!
    if (!isMacOS && command && !ctrl && !alt && !shift && keyId == 'h') {
      return const DirectImeKeyDecision.ignore();
    }
    final vk = _kHotkeyCharToVk[keyId];
    if (vk != null) {
      if (!isKeyDownOrRepeat) return const DirectImeKeyDecision.consume();
      return DirectImeKeyDecision.forward(
        vkName: vk,
        alt: alt,
        ctrl: ctrl,
        shift: shift,
        command: command,
        resetTail: true,
      );
    }
  }

  // 7. Everything else (plain English letters, Shift+letter, punctuation,
  // AltGr symbols, Chinese IME input) goes to the local TextField / OS IME.
  return const DirectImeKeyDecision.ignore();
}
