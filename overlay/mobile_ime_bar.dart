import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/common/widgets/ime_input_logic.dart';
import 'package:flutter_hbb/models/model.dart';
import 'package:flutter_hbb/models/platform_model.dart';

/// Stateful bridge between RustDesk's mobile hidden `TextFormField` and
/// [LiveImeEngine].
///
/// Replaces RustDesk's fragile `'1' * 1024` length-diff logic with:
/// - Neutral single-space anchor (clean word boundary for CJK / English / voice)
/// - Full composing isolation (fixes Android `ni -> 你好` drops and
///   `zhongguo -> 中国` corruption)
/// - Continuous mixed CJK/English prefix commits and voice dictation revisions
/// - Hotkey-modifier bypass when `Ctrl`/`Alt`/`Cmd` is active in `KeyHelpTools`
/// - Strict FIFO async dispatch + Android synthetic KeyEvent double-fire dedup
class MobileImeSessionController extends ChangeNotifier {
  final LiveImeEngine _engine = LiveImeEngine(useAnchor: true);

  bool _syncingController = false;
  String _lastNotifiedComposing = '';
  Future<void> _sendChain = Future<void>.value();
  DateTime? _lastBackspaceSentAt;
  DateTime? _lastEnterSentAt;

  String get composingText => _engine.composingText;
  bool get isComposing => _engine.isComposing;
  bool get rawAsciiMode => _engine.rawAsciiMode;

  void _syncController(
    TextEditingController controller,
    String text,
    int cursorOffset,
  ) {
    final offset = cursorOffset.clamp(0, text.length);
    _syncingController = true;
    try {
      controller.value = TextEditingValue(
        text: text,
        selection: TextSelection.collapsed(offset: offset),
        composing: TextRange.empty,
      );
    } finally {
      _syncingController = false;
    }
  }

  /// Resets the engine and sets [controller] to the clean neutral anchor.
  void resetController(TextEditingController controller) {
    final u = _engine.reset();
    _syncController(controller, u.syncText, u.syncCursorOffset);
    _notifyIfChanged(force: true);
  }

  /// Called when the user interacts with the remote canvas or sends a key from
  /// `KeyHelpTools` that may move the remote cursor.
  void onRemoteCursorMoved(TextEditingController controller) {
    if (_engine.lastCommitted.isEmpty &&
        !_engine.isComposing &&
        controller.text == kLiveImeAnchor) {
      return;
    }
    resetController(controller);
  }

  void toggleRawAsciiMode(TextEditingController controller) {
    _engine.rawAsciiMode = !_engine.rawAsciiMode;
    // Reset cleanly when toggling so stale composing doesn't linger.
    final u = _engine.reset();
    _syncController(controller, u.syncText, u.syncCursorOffset);
    notifyListeners();
  }

  void clearComposing(TextEditingController controller) {
    resetController(controller);
  }

  /// Flushes any active composing text cleanly (e.g. Gboard underlined English
  /// or voice dictation), then sends `Shift+Enter` and resets the anchor.
  void sendShiftEnter(TextEditingController controller, FFI ffi) {
    if (ffi.closed || !ffi.inputModel.keyboardInputAllowed) return;
    final v = controller.value;
    if (v.isComposingRangeValid) {
      final flushSnap = LiveImeSnapshot(
        text: v.text,
        selectionOffset: v.selection.baseOffset,
        composingStart: -1,
        composingEnd: -1,
      );
      final flushUpdate = _engine.process(flushSnap);
      if (flushUpdate.ops.isNotEmpty) {
        _enqueueOps(ffi, flushUpdate.ops);
      }
    }
    _lastEnterSentAt = DateTime.now();
    _enqueueOps(ffi, const <LiveImeOp>[LiveImeOp.enter(shift: true)]);
    resetController(controller);
  }

  /// Main entry point called from the mobile hidden `TextFormField.onChanged`.
  void handleChanged(TextEditingController controller, FFI ffi) {
    if (_syncingController) return;
    if (ffi.closed || !ffi.inputModel.keyboardInputAllowed) return;

    final v = controller.value;
    final im = ffi.inputModel;
    final hasHotkeyModifier = im.ctrl || im.alt || im.command;

    final snap = LiveImeSnapshot(
      text: v.text,
      selectionOffset: v.selection.baseOffset,
      composingStart: v.composing.start,
      composingEnd: v.composing.end,
    );

    final update = _engine.process(
      snap,
      hasHotkeyModifier: hasHotkeyModifier,
    );

    if (update.needsControllerSync) {
      _syncController(controller, update.syncText, update.syncCursorOffset);
    }

    if (update.ops.isNotEmpty) {
      for (final op in update.ops) {
        if (op.type == LiveImeOpType.backspace ||
            (op.type == LiveImeOpType.hotkeyKey && op.text == 'VK_BACK')) {
          _lastBackspaceSentAt = DateTime.now();
        } else if (op.type == LiveImeOpType.enter ||
            (op.type == LiveImeOpType.hotkeyKey && op.text == 'VK_RETURN')) {
          _lastEnterSentAt = DateTime.now();
        }
      }
      _enqueueOps(ffi, update.ops);
    }

    _notifyIfChanged();
  }

  /// Deduplicates Android CJK soft-keyboard synthetic `Backspace`/`Enter`
  /// `KeyEvent`s that bubble past `TextFormField` toward `RawKeyFocusScope`.
  KeyEventResult handleFallbackKeyEvent(
    KeyEvent e,
    TextEditingController controller,
    FFI ffi,
  ) {
    if (!isAndroid) return KeyEventResult.ignored;
    // Real physical Bluetooth/USB keyboards have normal USB HID usages
    // (`usbHidUsage >> 20 == 0`). Only guard soft-keyboard synthetic events.
    final isSoftSynthetic = (e.physicalKey.usbHidUsage >> 20) != 0;
    if (!isSoftSynthetic) return KeyEventResult.ignored;

    final key = e.logicalKey;
    final isBack = key == LogicalKeyboardKey.backspace;
    final isEnter = key == LogicalKeyboardKey.enter ||
        key == LogicalKeyboardKey.numpadEnter;
    if (!isBack && !isEnter) return KeyEventResult.ignored;

    // Never leak soft-keyboard Backspace/Enter to remote while composing.
    if (_engine.isComposing) return KeyEventResult.handled;

    // Consume KeyUp of soft-keyboard Backspace/Enter cleanly.
    if (e is KeyUpEvent) return KeyEventResult.handled;

    final now = DateTime.now();
    if (isBack) {
      if (_lastBackspaceSentAt != null &&
          now.difference(_lastBackspaceSentAt!) <
              const Duration(milliseconds: 90)) {
        return KeyEventResult.handled;
      }
      _lastBackspaceSentAt = now;
      if (!ffi.closed && ffi.inputModel.keyboardInputAllowed) {
        final im = ffi.inputModel;
        final hasMod = im.ctrl || im.alt || im.command;
        _enqueueOps(
          ffi,
          <LiveImeOp>[
            hasMod
                ? const LiveImeOp.hotkeyKey('VK_BACK')
                : const LiveImeOp.backspace(1),
          ],
        );
      }
      resetController(controller);
      return KeyEventResult.handled;
    }

    if (isEnter) {
      if (_lastEnterSentAt != null &&
          now.difference(_lastEnterSentAt!) <
              const Duration(milliseconds: 90)) {
        return KeyEventResult.handled;
      }
      _lastEnterSentAt = now;
      if (!ffi.closed && ffi.inputModel.keyboardInputAllowed) {
        final im = ffi.inputModel;
        final hasMod = im.ctrl || im.alt || im.command;
        _enqueueOps(
          ffi,
          <LiveImeOp>[
            hasMod
                ? const LiveImeOp.hotkeyKey('VK_RETURN')
                : LiveImeOp.enter(shift: im.shift),
          ],
        );
      }
      resetController(controller);
      return KeyEventResult.handled;
    }

    return KeyEventResult.ignored;
  }

  void _enqueueOps(FFI ffi, List<LiveImeOp> ops) {
    final copied = List<LiveImeOp>.of(ops, growable: false);
    _sendChain = _sendChain.then((_) async {
      for (final op in copied) {
        if (ffi.closed || !ffi.inputModel.keyboardInputAllowed) return;
        await _dispatchOp(ffi, op);
      }
    }).catchError((_) {});
  }

  Future<void> _dispatchOp(FFI ffi, LiveImeOp op) async {
    final sid = ffi.sessionId;
    final im = ffi.inputModel;
    switch (op.type) {
      case LiveImeOpType.backspace:
        for (var i = 0; i < op.count; i++) {
          if (ffi.closed || !im.keyboardInputAllowed) return;
          await bind.sessionInputKey(
            sessionId: sid,
            name: 'VK_BACK',
            down: false,
            press: true,
            alt: false,
            ctrl: false,
            shift: false,
            command: false,
          );
        }
        break;
      case LiveImeOpType.text:
        if (op.text.isEmpty) return;
        await bind.sessionInputString(sessionId: sid, value: op.text);
        break;
      case LiveImeOpType.space:
        await bind.sessionInputKey(
          sessionId: sid,
          name: 'VK_SPACE',
          down: false,
          press: true,
          alt: false,
          ctrl: false,
          shift: im.shift,
          command: false,
        );
        break;
      case LiveImeOpType.enter:
        await bind.sessionInputKey(
          sessionId: sid,
          name: 'VK_RETURN',
          down: false,
          press: true,
          alt: false,
          ctrl: false,
          shift: op.shift || im.shift,
          command: false,
        );
        break;
      case LiveImeOpType.tab:
        await bind.sessionInputKey(
          sessionId: sid,
          name: 'VK_TAB',
          down: false,
          press: true,
          alt: false,
          ctrl: false,
          shift: im.shift,
          command: false,
        );
        break;
      case LiveImeOpType.hotkeyChar:
      case LiveImeOpType.hotkeyKey:
        await bind.sessionInputKey(
          sessionId: sid,
          name: op.text,
          down: false,
          press: true,
          alt: im.alt,
          ctrl: im.ctrl,
          shift: im.shift,
          command: im.command,
        );
        break;
    }
  }

  void _notifyIfChanged({bool force = false}) {
    final comp = _engine.composingText;
    if (force || comp != _lastNotifiedComposing) {
      _lastNotifiedComposing = comp;
      notifyListeners();
    }
  }
}

/// Ultra-slim (~30px) translucent IME control & composing preview bar rendered
/// directly above the mobile soft keyboard (clear of both top `KeyHelpTools`
/// and the bottom-right FAB).
class MobileImeFloatingBar extends StatelessWidget {
  final MobileImeSessionController controller;
  final TextEditingController textController;
  final FFI ffi;
  final bool visible;

  const MobileImeFloatingBar({
    Key? key,
    required this.controller,
    required this.textController,
    required this.ffi,
    required this.visible,
  }) : super(key: key);

  @override
  Widget build(BuildContext context) {
    if (!visible) {
      return const Positioned(left: 0, bottom: 0, child: SizedBox.shrink());
    }
    return Positioned(
      left: 8,
      right: 72,
      bottom: 4,
      child: AnimatedBuilder(
        animation: controller,
        builder: (ctx, _) {
          final composing = controller.composingText;
          final raw = controller.rawAsciiMode;
          return Material(
            color: Colors.transparent,
            child: Container(
              height: 30,
              padding: const EdgeInsets.symmetric(horizontal: 8),
              decoration: BoxDecoration(
                color: Colors.black.withOpacity(composing.isNotEmpty ? 0.72 : 0.48),
                borderRadius: BorderRadius.circular(15),
                border: Border.all(
                  color: composing.isNotEmpty
                      ? Colors.lightBlueAccent.withOpacity(0.65)
                      : Colors.white.withOpacity(0.22),
                  width: 0.75,
                ),
              ),
              child: Row(
                children: [
                  if (composing.isNotEmpty) ...[
                    Container(
                      width: 6,
                      height: 6,
                      margin: const EdgeInsets.only(right: 6),
                      decoration: const BoxDecoration(
                        color: Colors.lightBlueAccent,
                        shape: BoxShape.circle,
                      ),
                    ),
                    Expanded(
                      child: Text(
                        composing,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 12.5,
                          fontWeight: FontWeight.w500,
                          height: 1.1,
                        ),
                      ),
                    ),
                    GestureDetector(
                      behavior: HitTestBehavior.opaque,
                      onTap: () => controller.clearComposing(textController),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 4),
                        child: Icon(
                          Icons.close,
                          size: 14,
                          color: Colors.white.withOpacity(0.75),
                        ),
                      ),
                    ),
                  ] else ...[
                    Expanded(
                      child: Text(
                        raw ? 'RAW 逐键直通' : 'IME 中文/语音',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          color: raw
                              ? Colors.amberAccent.withOpacity(0.92)
                              : Colors.white.withOpacity(0.68),
                          fontSize: 11.5,
                          fontWeight: FontWeight.w500,
                        ),
                      ),
                    ),
                  ],
                  const SizedBox(width: 4),
                  _BarPillButton(
                    label: raw ? 'RAW' : 'IME',
                    active: raw,
                    activeColor: Colors.amberAccent,
                    onTap: () => controller.toggleRawAsciiMode(textController),
                  ),
                  const SizedBox(width: 4),
                  _BarPillButton(
                    label: '⇧↵',
                    active: false,
                    activeColor: Colors.lightBlueAccent,
                    onTap: () => controller.sendShiftEnter(textController, ffi),
                  ),
                ],
              ),
            ),
          );
        },
      ),
    );
  }
}

class _BarPillButton extends StatelessWidget {
  final String label;
  final bool active;
  final Color activeColor;
  final VoidCallback onTap;

  const _BarPillButton({
    required this.label,
    required this.active,
    required this.activeColor,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: onTap,
      child: Container(
        height: 22,
        padding: const EdgeInsets.symmetric(horizontal: 7),
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: active
              ? activeColor.withOpacity(0.24)
              : Colors.white.withOpacity(0.12),
          borderRadius: BorderRadius.circular(11),
          border: Border.all(
            color: active
                ? activeColor.withOpacity(0.75)
                : Colors.white.withOpacity(0.24),
            width: 0.75,
          ),
        ),
        child: Text(
          label,
          style: TextStyle(
            color: active ? activeColor : Colors.white.withOpacity(0.92),
            fontSize: 11,
            fontWeight: FontWeight.w600,
            height: 1.0,
          ),
        ),
      ),
    );
  }
}
