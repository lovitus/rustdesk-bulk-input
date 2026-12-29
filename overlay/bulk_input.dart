import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/models/model.dart';
import 'package:flutter_hbb/models/platform_model.dart';

import 'bulk_input_history.dart';
import 'bulk_input_logic.dart';
import 'multi_session_switcher.dart';

/// True while the bulk dialog is open. RustDesk's remote page watches the
/// soft keyboard and, on every change, steals focus back to its hidden input
/// field / disables the native keyboard; that races with our TextField and
/// made the keyboard collapse right after showing. The page checks this flag.
bool bulkInputActive = false;

const String _kToggleBulkInputActionId = 'toggle_bulk_input';

/// Floating button + multiline dialog. Text goes through the remote key-event
/// channel (KeyEvent.seq) and never touches the system clipboard.
class BulkInputButton extends StatefulWidget {
  final FFI ffi;
  final Size? viewportSize;
  final VoidCallback onAcquireKeyboard;
  const BulkInputButton({
    Key? key,
    required this.ffi,
    this.viewportSize,
    required this.onAcquireKeyboard,
  }) : super(key: key);
  @override
  State<BulkInputButton> createState() => _BulkInputButtonState();
}

class _BulkInputButtonState extends State<BulkInputButton> {
  static const double _btnSize = 44.0;
  static const double _edgeMargin = 4.0;
  static const double _dragSlop = 6.0;
  static final ValueNotifier<Offset?> _sharedPos = ValueNotifier<Offset?>(null);
  static String _draft = '';
  static BulkNewlineMode _mode = BulkNewlineMode.shiftEnter;
  static bool _historyExpanded = false;
  final Set<SessionID> _sendingSessions = <SessionID>{};
  static final Set<SessionID> _globalSending = <SessionID>{};
  static final Map<FFI, _BulkInputButtonState> _shortcutOwners =
      <FFI, _BulkInputButtonState>{};
  static VoidCallback? _activeSubmitCallback;

  int? _activePointer;
  Offset? _downGlobal;
  Offset? _lastGlobal;
  bool _dragging = false;
  bool _pressed = false;

  @override
  void initState() {
    super.initState();
    _sharedPos.addListener(_rebuild);
    widget.ffi.ffiModel.addListener(_rebuild);
    _registerShortcut(widget.ffi);
  }

  @override
  void didUpdateWidget(BulkInputButton oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.ffi.ffiModel, widget.ffi.ffiModel)) {
      oldWidget.ffi.ffiModel.removeListener(_rebuild);
      widget.ffi.ffiModel.addListener(_rebuild);
    }
    if (!identical(oldWidget.ffi, widget.ffi)) {
      _unregisterShortcut(oldWidget.ffi);
      _registerShortcut(widget.ffi);
    }
  }

  @override
  void dispose() {
    _sharedPos.removeListener(_rebuild);
    widget.ffi.ffiModel.removeListener(_rebuild);
    _unregisterShortcut(widget.ffi);
    super.dispose();
  }

  void _registerShortcut(FFI ffi) {
    _shortcutOwners[ffi] = this;
    ffi.shortcutModel
        .register(_kToggleBulkInputActionId, _handleShortcutToggle);
  }

  void _unregisterShortcut(FFI ffi) {
    if (identical(_shortcutOwners[ffi], this)) {
      _shortcutOwners.remove(ffi);
      ffi.shortcutModel.unregister(_kToggleBulkInputActionId);
    }
  }

  void _handleShortcutToggle() {
    if (!mounted) return;
    if (bulkInputActive) {
      _activeSubmitCallback?.call();
      return;
    }
    if (_allowed(widget.ffi)) {
      _open();
    }
  }

  void _rebuild() {
    if (mounted) setState(() {});
  }

  void _applyDelta(Offset delta, double maxX, double maxY, Offset defaultPos) {
    final raw = _sharedPos.value ?? defaultPos;
    final baseX = raw.dx.clamp(_edgeMargin, maxX);
    final baseY = raw.dy.clamp(_edgeMargin, maxY);
    _sharedPos.value = Offset(
      (baseX + delta.dx).clamp(_edgeMargin, maxX),
      (baseY + delta.dy).clamp(_edgeMargin, maxY),
    );
  }

  @override
  Widget build(BuildContext context) {
    if (!widget.ffi.ffiModel.keyboard) {
      return const Positioned(left: 0, top: 0, child: SizedBox.shrink());
    }
    final size = widget.viewportSize ?? MediaQuery.of(context).size;
    final maxX =
        (size.width - _btnSize - _edgeMargin).clamp(_edgeMargin, double.infinity);
    final maxY =
        (size.height - _btnSize - _edgeMargin).clamp(_edgeMargin, double.infinity);
    // Fixed initial Y keeps the button clear of both the top-right switcher
    // capsule and the right-center scroll wheel without viewport-height jitter.
    final defaultPos = Offset(
      (size.width - _btnSize - 10.0).clamp(_edgeMargin, maxX),
      56.0.clamp(_edgeMargin, maxY),
    );
    final raw = _sharedPos.value ?? defaultPos;
    final p = Offset(
      raw.dx.clamp(_edgeMargin, maxX),
      raw.dy.clamp(_edgeMargin, maxY),
    );
    final active = _pressed || _dragging;

    return Positioned(
      left: p.dx,
      top: p.dy,
      child: Listener(
        behavior: HitTestBehavior.opaque,
        onPointerDown: (e) {
          if (_activePointer != null) return;
          _activePointer = e.pointer;
          _downGlobal = e.position;
          _lastGlobal = e.position;
          _dragging = false;
          setState(() => _pressed = true);
        },
        onPointerMove: (e) {
          if (e.pointer != _activePointer) return;
          if (!_dragging) {
            if ((e.position - _downGlobal!).distance < _dragSlop) return;
            _dragging = true;
            _applyDelta(e.position - _downGlobal!, maxX, maxY, defaultPos);
            _lastGlobal = e.position;
          } else {
            _applyDelta(e.position - _lastGlobal!, maxX, maxY, defaultPos);
            _lastGlobal = e.position;
          }
        },
        onPointerUp: (e) {
          if (e.pointer != _activePointer) return;
          final wasDragging = _dragging;
          _activePointer = null;
          _downGlobal = null;
          _lastGlobal = null;
          _dragging = false;
          if (_pressed) setState(() => _pressed = false);
          if (!wasDragging) _open();
        },
        onPointerCancel: (e) {
          if (e.pointer != _activePointer) return;
          _activePointer = null;
          _downGlobal = null;
          _lastGlobal = null;
          _dragging = false;
          if (_pressed) setState(() => _pressed = false);
        },
        child: Tooltip(
          message: 'Bulk input',
          child: SizedBox(
            width: _btnSize,
            height: _btnSize,
            child: DecoratedBox(
              decoration: BoxDecoration(
                color: Colors.black.withOpacity(active ? 0.52 : 0.26),
                shape: BoxShape.circle,
                border: Border.all(
                  color: Colors.white.withOpacity(active ? 0.45 : 0.24),
                  width: 0.75,
                ),
              ),
              child: Center(
                child: Icon(
                  Icons.edit_note,
                  size: 22,
                  color: Colors.white.withOpacity(active ? 0.96 : 0.78),
                  shadows: const [
                    Shadow(color: Colors.black54, blurRadius: 2),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  static bool _allowed(FFI ffi) =>
      !ffi.closed &&
      ffi.ffiModel.keyboard &&
      !ffi.inputModel.isViewOnly &&
      ffi.inputModel.keyboardInputAllowed;

  static bool _sessionAlive(FFI ffi, ModalRoute<dynamic>? owner) {
    if (ffi.closed) return false;
    if (MobileSessionManager.instance.containsSession(ffi.sessionId)) {
      return true;
    }
    return owner?.isActive != false;
  }

  Future<void> _sendToOne(
    FFI ffi,
    ModalRoute<dynamic>? owner,
    List<BulkOp> ops,
    BulkNewlineMode mode,
  ) async {
    final sid = ffi.sessionId;
    if (_globalSending.contains(sid) ||
        !_allowed(ffi) ||
        !_sessionAlive(ffi, owner)) {
      return;
    }
    _globalSending.add(sid);
    _sendingSessions.add(sid);
    try {
      for (final op in ops) {
        if (!_allowed(ffi) || !_sessionAlive(ffi, owner)) return;
        if (!op.newline) {
          await bind.sessionInputString(sessionId: sid, value: op.text);
          await Future.delayed(const Duration(milliseconds: 15));
          continue;
        }
        if (mode == BulkNewlineMode.space) {
          await bind.sessionInputString(sessionId: sid, value: ' ');
        } else {
          await bind.sessionInputKey(
              sessionId: sid,
              name: 'VK_RETURN',
              down: false,
              press: true,
              alt: false,
              ctrl: false,
              shift: mode == BulkNewlineMode.shiftEnter,
              command: false);
        }
        await Future.delayed(const Duration(milliseconds: 25));
      }
    } finally {
      _sendingSessions.remove(sid);
      _globalSending.remove(sid);
    }
  }

  Future<void> _sendTargets(
    List<FFI> targets,
    ModalRoute<dynamic>? owner,
    String text,
  ) async {
    final mode = _mode;
    final ops = planBulkInput(text);
    if (ops.isEmpty) return;
    await Future.wait(
      targets.map((t) => _sendToOne(t, owner, ops, mode)),
    );
  }

  Widget _buildMobileHistoryRow(
    BuildContext ctx,
    BulkHistoryEntry entry,
    TextEditingController controller,
    void Function(VoidCallback) setS,
    VoidCallback clearError,
  ) {
    final theme = Theme.of(ctx);
    final accent = theme.colorScheme.primary;
    final preview = bulkHistoryPreview(entry.text, maxChars: 120);
    return InkWell(
      borderRadius: BorderRadius.circular(6),
      onTap: () {
        controller.value = TextEditingValue(
          text: entry.text,
          selection: TextSelection.collapsed(offset: entry.text.length),
        );
        clearError();
      },
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
        decoration: BoxDecoration(
          color: entry.pinned
              ? accent.withOpacity(0.10)
              : theme.dividerColor.withOpacity(0.06),
          borderRadius: BorderRadius.circular(6),
          border: Border.all(
            color: entry.pinned
                ? accent.withOpacity(0.35)
                : theme.dividerColor.withOpacity(0.25),
            width: 0.75,
          ),
        ),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.center,
          children: [
            Expanded(
              child: Text(
                preview,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 12.5,
                  height: 1.25,
                  fontWeight:
                      entry.pinned ? FontWeight.w600 : FontWeight.normal,
                ),
              ),
            ),
            const SizedBox(width: 4),
            IconButton(
              padding: EdgeInsets.zero,
              constraints: const BoxConstraints.tightFor(width: 28, height: 28),
              iconSize: 16,
              tooltip: entry.pinned ? 'Unpin' : 'Pin to top',
              icon: Icon(
                entry.pinned ? Icons.push_pin : Icons.push_pin_outlined,
                color: entry.pinned ? accent : theme.hintColor,
              ),
              onPressed: () {
                BulkInputHistoryStore.instance.togglePin(entry.text);
                setS(() {});
              },
            ),
            IconButton(
              padding: EdgeInsets.zero,
              constraints: const BoxConstraints.tightFor(width: 28, height: 28),
              iconSize: 16,
              tooltip: 'Remove',
              icon: Icon(Icons.close, color: theme.hintColor),
              onPressed: () {
                BulkInputHistoryStore.instance.remove(entry.text);
                setS(() {});
              },
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _open() async {
    if (bulkInputActive) return;
    final ffi = widget.ffi;
    final owner = ModalRoute.of(context);
    final navigator = Navigator.of(context, rootNavigator: true);
    final c = TextEditingController(text: _draft);
    void saveDraft() => _draft = c.text;
    c.addListener(saveDraft);
    final focus = FocusNode();
    var generation = 0;
    var disposed = false;
    var imeWindowEnabled = false;
    Timer? initialShowTimer;
    String? error;
    var sendToAll = false;
    var initialShowScheduled = false;
    BulkInputHistoryStore.instance.refresh();
    late final DialogRoute<void> route;

    Future<void> showKeyboard({bool allowForceEnable = true}) async {
      if (disposed || !route.isCurrent) return;
      final request = ++generation;
      if (allowForceEnable && (!imeWindowEnabled || !isAndroid)) {
        var clearedAndroidFlag = false;
        try {
          await ffi.invokeMethod('enable_soft_keyboard', true);
          if (isAndroid) {
            imeWindowEnabled = true;
            clearedAndroidFlag = true;
          }
        } catch (_) {}
        if (clearedAndroidFlag) {
          // Let Android ViewRootImpl.relayoutWindow() commit the flag change
          // before TextInput.show fires.
          await Future<void>.delayed(const Duration(milliseconds: 80));
        }
      }
      if (disposed || request != generation || !route.isCurrent) return;
      // EditableText opens/shows its own text-input connection (focus + IME).
      final st = focus.context?.findAncestorStateOfType<EditableTextState>();
      if (st != null) {
        st.requestKeyboard();
      } else {
        focus.requestFocus();
      }
    }

    Future<void> hideKeyboardNow({bool disableWindowIme = false}) async {
      initialShowTimer?.cancel();
      initialShowTimer = null;
      ++generation; // cancel any pending showKeyboard()
      if (!disposed) {
        focus.unfocus();
      }
      FocusManager.instance.primaryFocus?.unfocus();
      try {
        await SystemChannels.textInput.invokeMethod<void>('TextInput.hide');
      } catch (_) {}
      if (disableWindowIme && isAndroid) {
        imeWindowEnabled = false;
        try {
          await ffi.invokeMethod('enable_soft_keyboard', false);
        } catch (_) {}
      }
    }

    route = DialogRoute<void>(
      context: context,
      themes: InheritedTheme.capture(from: context, to: navigator.context),
      builder: (ctx) => StatefulBuilder(builder: (ctx, setS) {
        if (!initialShowScheduled) {
          initialShowScheduled = true;
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (disposed || !route.isCurrent) return;
            if (isAndroid) {
              // Wait for DialogRoute's 150ms fade-in + Android's async
              // ViewRootImpl.relayoutWindow() from clearFlags(FLAG_ALT_FOCUSABLE_IM)
              // to complete so IMMS does not immediately collapse the IME.
              final expectedGen = generation;
              initialShowTimer?.cancel();
              initialShowTimer = Timer(const Duration(milliseconds: 200), () {
                initialShowTimer = null;
                if (disposed ||
                    generation != expectedGen ||
                    !route.isCurrent) {
                  return;
                }
                unawaited(showKeyboard(allowForceEnable: false));
              });
            } else {
              unawaited(showKeyboard());
            }
          });
        }
        final eligibleAll = MobileSessionManager.instance.activeFfis
            .where(_allowed)
            .toList(growable: false);
        final history = BulkInputHistoryStore.instance.entries.value;
        final pinned = history.where((e) => e.pinned).toList(growable: false);
        final recent = history.where((e) => !e.pinned).toList(growable: false);
        final lastSent = recent.isNotEmpty
            ? recent.first
            : (pinned.isNotEmpty ? pinned.first : null);

        void submit() {
          final targets = sendToAll && eligibleAll.length > 1
              ? eligibleAll
              : <FFI>[ffi];
          if (targets.any((t) => _globalSending.contains(t.sessionId))) {
            setS(() => error = 'Previous send still running');
            return;
          }
          if (targets.isEmpty ||
              !targets.every(_allowed) ||
              !_sessionAlive(ffi, owner)) {
            setS(() => error = 'Keyboard input not allowed');
            return;
          }
          c.clearComposing();
          final t = c.text;
          if (t.isEmpty) {
            Navigator.pop(ctx);
            return;
          }
          BulkInputHistoryStore.instance.record(t);
          c.removeListener(saveDraft);
          _draft = '';
          Navigator.pop(ctx);
          _sendTargets(targets, owner, t);
        }

        _activeSubmitCallback = submit;

        return AlertDialog(
          title: const Text('Bulk input'),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                TextField(
                  controller: c,
                  focusNode: focus,
                  minLines: _historyExpanded && history.isNotEmpty ? 4 : 6,
                  maxLines: _historyExpanded && history.isNotEmpty ? 8 : 12,
                  keyboardType: TextInputType.multiline,
                  decoration:
                      const InputDecoration(border: OutlineInputBorder()),
                ),
                if (error != null)
                  Padding(
                      padding: const EdgeInsets.only(top: 4),
                      child: Text(error!,
                          style: const TextStyle(color: Colors.red))),
                const SizedBox(height: 4),
                Row(children: [
                  IconButton(
                    icon: const Icon(Icons.keyboard),
                    tooltip: 'Show keyboard',
                    onPressed: showKeyboard,
                  ),
                  IconButton(
                    icon: const Icon(Icons.keyboard_hide),
                    tooltip: 'Hide keyboard',
                    onPressed: () => hideKeyboardNow(),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                      child: DropdownButton<BulkNewlineMode>(
                    isExpanded: true,
                    value: _mode,
                    items: const [
                      DropdownMenuItem(
                          value: BulkNewlineMode.shiftEnter,
                          child: Text('Newline = Shift+Enter (safe)')),
                      DropdownMenuItem(
                          value: BulkNewlineMode.enter,
                          child: Text('Newline = Enter (may execute)')),
                      DropdownMenuItem(
                          value: BulkNewlineMode.space,
                          child: Text('Newline = space')),
                    ],
                    onChanged: (v) => setS(() => _mode = v ?? _mode),
                  )),
                ]),
                if (history.isNotEmpty) ...[
                  const SizedBox(height: 4),
                  Row(
                    children: [
                      Expanded(
                        child: InkWell(
                          borderRadius: BorderRadius.circular(6),
                          onTap: () =>
                              setS(() => _historyExpanded = !_historyExpanded),
                          child: Padding(
                            padding: const EdgeInsets.symmetric(
                                horizontal: 4, vertical: 4),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                const Icon(Icons.history, size: 16),
                                const SizedBox(width: 4),
                                Flexible(
                                  child: Text(
                                    'History (${history.length})',
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: const TextStyle(
                                      fontSize: 12.5,
                                      fontWeight: FontWeight.w600,
                                    ),
                                  ),
                                ),
                                Icon(
                                  _historyExpanded
                                      ? Icons.expand_less
                                      : Icons.expand_more,
                                  size: 18,
                                ),
                              ],
                            ),
                          ),
                        ),
                      ),
                      const SizedBox(width: 4),
                      if (!_historyExpanded && lastSent != null)
                        TextButton.icon(
                          style: TextButton.styleFrom(
                            padding: const EdgeInsets.symmetric(horizontal: 8),
                            minimumSize: const Size(0, 28),
                            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                          ),
                          icon: const Icon(Icons.replay, size: 14),
                          label: const Text('Last',
                              style: TextStyle(fontSize: 12)),
                          onPressed: () {
                            c.value = TextEditingValue(
                              text: lastSent.text,
                              selection: TextSelection.collapsed(
                                  offset: lastSent.text.length),
                            );
                            if (error != null) setS(() => error = null);
                          },
                        ),
                      if (_historyExpanded && recent.isNotEmpty)
                        Tooltip(
                          message: 'Clear unpinned history',
                          child: TextButton(
                            style: TextButton.styleFrom(
                              padding:
                                  const EdgeInsets.symmetric(horizontal: 8),
                              minimumSize: const Size(0, 28),
                              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                            ),
                            onPressed: () {
                              BulkInputHistoryStore.instance.clearUnpinned();
                              setS(() {});
                            },
                            child: const Text('Clear',
                                style: TextStyle(fontSize: 12)),
                          ),
                        ),
                    ],
                  ),
                  if (_historyExpanded)
                    Padding(
                      padding: const EdgeInsets.only(top: 4),
                      child: ConstrainedBox(
                        constraints: const BoxConstraints(maxHeight: 185),
                        child: SingleChildScrollView(
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              for (var i = 0; i < pinned.length; i++) ...[
                                if (i > 0) const SizedBox(height: 5),
                                _buildMobileHistoryRow(
                                  ctx,
                                  pinned[i],
                                  c,
                                  setS,
                                  () {
                                    if (error != null) setS(() => error = null);
                                  },
                                ),
                              ],
                              if (pinned.isNotEmpty && recent.isNotEmpty)
                                const Padding(
                                  padding: EdgeInsets.symmetric(vertical: 6),
                                  child: Divider(height: 1),
                                ),
                              for (var i = 0; i < recent.length; i++) ...[
                                if (i > 0) const SizedBox(height: 5),
                                _buildMobileHistoryRow(
                                  ctx,
                                  recent[i],
                                  c,
                                  setS,
                                  () {
                                    if (error != null) setS(() => error = null);
                                  },
                                ),
                              ],
                            ],
                          ),
                        ),
                      ),
                    ),
                ],
                if (eligibleAll.length > 1)
                  CheckboxListTile(
                    contentPadding: EdgeInsets.zero,
                    dense: true,
                    controlAffinity: ListTileControlAffinity.leading,
                    value: sendToAll,
                    onChanged: (v) => setS(() => sendToAll = v ?? false),
                    title: Text(
                      'Broadcast to all ${eligibleAll.length} connected devices',
                      style: const TextStyle(fontSize: 13),
                    ),
                  ),
              ],
            ),
          ),
          actions: [
            TextButton(
                onPressed: () => Navigator.pop(ctx),
                child: const Text('Close')),
            TextButton(onPressed: () => c.clear(), child: const Text('Clear')),
            ElevatedButton(
                onPressed: submit,
                child: Text(sendToAll && eligibleAll.length > 1
                    ? 'Send (${eligibleAll.length})'
                    : 'Send')),
          ],
        );
      }),
    );

    bulkInputActive = true;
    var pushed = false;
    try {
      // Cancel upstream timers and tear down RemotePage's hidden soft-keyboard
      // TextFormField BEFORE enabling IME / pushing the dialog.
      widget.onAcquireKeyboard();
      if (isAndroid) {
        // Clear FLAG_ALT_FOCUSABLE_IM and restore system bars BEFORE pushing
        // the DialogRoute so Android's async ViewRootImpl.relayoutWindow()
        // finishes during the dialog's entrance transition instead of colliding
        // with TextInput.show and collapsing the keyboard right after open.
        try {
          await ffi.invokeMethod('enable_soft_keyboard', true);
          imeWindowEnabled = true;
        } catch (_) {}
        unawaited(
          SystemChrome.setEnabledSystemUIMode(
            SystemUiMode.manual,
            overlays: SystemUiOverlay.values,
          ).catchError((_) {}),
        );
      }
      if (!mounted || !_sessionAlive(ffi, owner)) {
        return;
      }
      pushed = true;
      navigator.push<void>(route); // its future may never complete on forced removal
      // Trigger keyboard collapse immediately as soon as the dialog starts
      // dismissing (including tapping the blank scrim outside the dialog),
      // instead of waiting for the exit animation or leaving Android IME open.
      unawaited(route.popped.whenComplete(() {
        final stillForeground =
            MobileSessionManager.instance.isForegroundSession(ffi.sessionId);
        unawaited(hideKeyboardNow(
          disableWindowIme: stillForeground && _sessionAlive(ffi, owner),
        ));
      }));
      // controller/focus node are still used by the exit animation until now
      await route.completed;
    } finally {
      initialShowTimer?.cancel();
      initialShowTimer = null;
      _activeSubmitCallback = null;
      ++generation;
      final stillForeground =
          MobileSessionManager.instance.isForegroundSession(ffi.sessionId);
      final returnToRemote = stillForeground && _sessionAlive(ffi, owner);
      if (pushed || imeWindowEnabled) {
        await hideKeyboardNow(disableWindowIme: returnToRemote);
      }
      disposed = true;
      c.removeListener(saveDraft);
      c.dispose();
      focus.dispose();
      bulkInputActive = false;
      if (returnToRemote && isAndroid) {
        unawaited(
          SystemChrome.setEnabledSystemUIMode(SystemUiMode.manual, overlays: [])
              .catchError((_) {}),
        );
      }
    }
  }
}
