import 'package:flutter/material.dart';
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/models/model.dart';
import 'package:flutter_hbb/models/platform_model.dart';

import 'bulk_input_logic.dart';
import 'multi_session_switcher.dart';

/// True while the bulk dialog is open. RustDesk's remote page watches the
/// soft keyboard and, on every change, steals focus back to its hidden input
/// field / disables the native keyboard; that races with our TextField and
/// made the keyboard collapse right after showing. The page checks this flag.
bool bulkInputActive = false;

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
  final Set<SessionID> _sendingSessions = <SessionID>{};
  static final Set<SessionID> _globalSending = <SessionID>{};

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
  }

  @override
  void didUpdateWidget(BulkInputButton oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.ffi.ffiModel, widget.ffi.ffiModel)) {
      oldWidget.ffi.ffiModel.removeListener(_rebuild);
      widget.ffi.ffiModel.addListener(_rebuild);
    }
  }

  @override
  void dispose() {
    _sharedPos.removeListener(_rebuild);
    widget.ffi.ffiModel.removeListener(_rebuild);
    super.dispose();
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

  Future<void> _open() async {
    if (bulkInputActive) return;
    final ffi = widget.ffi;
    final owner = ModalRoute.of(context);
    final navigator = Navigator.of(context, rootNavigator: true);
    // View.of: the Scaffold body's MediaQuery has the keyboard inset removed.
    final kbWasVisible = View.of(context).viewInsets.bottom > 0;
    final c = TextEditingController(text: _draft);
    void saveDraft() => _draft = c.text;
    c.addListener(saveDraft);
    final focus = FocusNode();
    var generation = 0;
    String? error;
    var sendToAll = false;
    var initialShowScheduled = false;
    late final DialogRoute<void> route;

    Future<void> showKeyboard() async {
      if (!route.isCurrent) return;
      final request = ++generation;
      await ffi.invokeMethod('enable_soft_keyboard', true);
      if (request != generation || !route.isCurrent) return;
      // EditableText opens/shows its own text-input connection (focus + IME).
      final st = focus.context?.findAncestorStateOfType<EditableTextState>();
      if (st != null) {
        st.requestKeyboard();
      } else {
        focus.requestFocus();
      }
    }

    route = DialogRoute<void>(
      context: context,
      themes: InheritedTheme.capture(from: context, to: navigator.context),
      builder: (ctx) => StatefulBuilder(builder: (ctx, setS) {
        if (!initialShowScheduled) {
          initialShowScheduled = true;
          WidgetsBinding.instance.addPostFrameCallback((_) => showKeyboard());
        }
        final eligibleAll = MobileSessionManager.instance.activeFfis
            .where(_allowed)
            .toList(growable: false);
        return AlertDialog(
          title: const Text('Bulk input'),
          content: SingleChildScrollView(
            child: Column(mainAxisSize: MainAxisSize.min, children: [
              TextField(
                controller: c,
                focusNode: focus,
                minLines: 6,
                maxLines: 12,
                keyboardType: TextInputType.multiline,
                decoration: const InputDecoration(border: OutlineInputBorder()),
              ),
              if (error != null)
                Padding(
                    padding: const EdgeInsets.only(top: 4),
                    child:
                        Text(error!, style: const TextStyle(color: Colors.red))),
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
                  onPressed: () {
                    ++generation; // cancel any pending show
                    focus.unfocus();
                  },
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
            ]),
          ),
          actions: [
            TextButton(
                onPressed: () => Navigator.pop(ctx),
                child: const Text('Close')),
            TextButton(onPressed: () => c.clear(), child: const Text('Clear')),
            ElevatedButton(
                onPressed: () {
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
                  final t = c.text;
                  c.removeListener(saveDraft);
                  _draft = '';
                  Navigator.pop(ctx);
                  _sendTargets(targets, owner, t);
                },
                child: Text(sendToAll && eligibleAll.length > 1
                    ? 'Send (${eligibleAll.length})'
                    : 'Send')),
          ],
        );
      }),
    );

    bulkInputActive = true;
    try {
      // cancel upstream timers that would re-take focus / hide the keyboard
      widget.onAcquireKeyboard();
      navigator.push<void>(route); // its future may never complete on forced removal
      // controller/focus node are still used by the exit animation until now
      await route.completed;
    } finally {
      ++generation;
      c.dispose();
      focus.dispose();
      bulkInputActive = false;
      final stillForeground =
          MobileSessionManager.instance.isForegroundSession(ffi.sessionId);
      if (!kbWasVisible && stillForeground && _sessionAlive(ffi, owner)) {
        ffi.invokeMethod('enable_soft_keyboard', false);
      }
    }
  }
}
