import 'dart:async';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/desktop/widgets/tabbar_widget.dart';
import 'package:flutter_hbb/mobile/widgets/bulk_input_logic.dart';
import 'package:flutter_hbb/mobile/widgets/multi_session_logic.dart';
import 'package:flutter_hbb/models/model.dart';
import 'package:flutter_hbb/models/platform_model.dart';
import 'package:flutter_hbb/utils/multi_window_manager.dart';
import 'package:get/get.dart';

/// Top-layer translucent floating controls for Desktop (Windows / macOS)
/// `RemotePage`:
/// - `DesktopBulkInputButton`: multiline text sender using local OS IME and
///   `sessionInputString` / `sessionInputKey` (bypasses cross-OS IME / shortcut
///   friction and supports broadcasting to all connected tabs).
/// - `DesktopSessionSwitcherCapsule`: always-visible compact translucent tab
///   switcher (especially useful in macOS fullscreen where the native tab bar
///   hides), with wide 50px `<` / `>` click zones and 1:1 lag-free dragging.
///
/// Mounted above `RawKeyFocusScope` / `getBodyForDesktop` with no opaque
/// backdrop, so all mouse/touch events outside the two floating controls pass
/// straight through to the remote canvas and toolbar.
class DesktopFloatingOverlayLayer extends StatelessWidget {
  final String id;
  final FFI ffi;
  final DesktopTabController? tabController;
  final VoidCallback onBeginLocalInput;
  final VoidCallback onEndLocalInput;

  const DesktopFloatingOverlayLayer({
    Key? key,
    required this.id,
    required this.ffi,
    this.tabController,
    required this.onBeginLocalInput,
    required this.onEndLocalInput,
  }) : super(key: key);

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final vpSize = constraints.biggest;
        return Stack(
          children: [
            DesktopBulkInputButton(
              ffi: ffi,
              tabController: tabController,
              viewportSize: vpSize,
              onBeginLocalInput: onBeginLocalInput,
              onEndLocalInput: onEndLocalInput,
            ),
            DesktopSessionSwitcherCapsule(
              id: id,
              ffi: ffi,
              tabController: tabController,
              viewportSize: vpSize,
              onBeginLocalInput: onBeginLocalInput,
              onEndLocalInput: onEndLocalInput,
            ),
          ],
        );
      },
    );
  }
}

FFI? _findTabFfi(String peerId, FFI fallback) {
  if (fallback.id == peerId) return fallback;
  if (Get.isRegistered<FFI>(tag: peerId)) {
    try {
      return Get.find<FFI>(tag: peerId);
    } catch (_) {}
  }
  return null;
}

String _resolveDesktopSessionLabel(String peerId, FFI? ffi) {
  var alias = '';
  try {
    alias = bind.mainGetPeerOptionSync(id: peerId, key: 'alias');
  } catch (_) {}
  final hostname = ffi?.ffiModel.pi.hostname ?? '';
  final username = ffi?.ffiModel.pi.username ?? '';
  return formatSessionLabel(
    id: peerId,
    alias: alias,
    hostname: hostname,
    username: username,
  );
}

bool _isPrimaryPointerDown(PointerDownEvent e) {
  if (e.kind == PointerDeviceKind.mouse) {
    return (e.buttons & kPrimaryMouseButton) != 0;
  }
  return true;
}

class DesktopBulkInputButton extends StatefulWidget {
  final FFI ffi;
  final DesktopTabController? tabController;
  final Size? viewportSize;
  final VoidCallback onBeginLocalInput;
  final VoidCallback onEndLocalInput;

  const DesktopBulkInputButton({
    Key? key,
    required this.ffi,
    this.tabController,
    this.viewportSize,
    required this.onBeginLocalInput,
    required this.onEndLocalInput,
  }) : super(key: key);

  @override
  State<DesktopBulkInputButton> createState() => _DesktopBulkInputButtonState();
}

class _DesktopBulkInputButtonState extends State<DesktopBulkInputButton> {
  static const double _btnSize = 44.0;
  static const double _edgeMargin = 6.0;
  static const double _dragSlop = 6.0;
  static final ValueNotifier<Offset?> _sharedPos = ValueNotifier<Offset?>(null);
  static String _draft = '';
  static BulkNewlineMode _mode = BulkNewlineMode.shiftEnter;
  static final Set<SessionID> _globalSending = <SessionID>{};
  static bool _dialogOpen = false;

  StreamSubscription<bool>? _piSub;
  StreamSubscription<bool>? _firstImgSub;
  int? _activePointer;
  Offset? _downGlobal;
  Offset? _lastGlobal;
  bool _dragging = false;
  bool _pressed = false;
  bool _hovered = false;

  @override
  void initState() {
    super.initState();
    _sharedPos.addListener(_rebuild);
    _attachFfiListeners(widget.ffi);
  }

  @override
  void didUpdateWidget(DesktopBulkInputButton oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.ffi, widget.ffi)) {
      _detachFfiListeners(oldWidget.ffi);
      _attachFfiListeners(widget.ffi);
    }
  }

  @override
  void dispose() {
    _sharedPos.removeListener(_rebuild);
    _detachFfiListeners(widget.ffi);
    super.dispose();
  }

  void _attachFfiListeners(FFI ffi) {
    ffi.ffiModel.addListener(_rebuild);
    _piSub = ffi.ffiModel.pi.isSet.listen((_) => _rebuild());
    _firstImgSub = ffi.ffiModel.waitForFirstImage.listen((_) => _rebuild());
  }

  void _detachFfiListeners(FFI ffi) {
    ffi.ffiModel.removeListener(_rebuild);
    _piSub?.cancel();
    _piSub = null;
    _firstImgSub?.cancel();
    _firstImgSub = null;
  }

  void _rebuild() {
    if (mounted) setState(() {});
  }

  bool get _visible =>
      widget.ffi.ffiModel.keyboard &&
      widget.ffi.ffiModel.pi.isSet.isTrue &&
      widget.ffi.ffiModel.waitForFirstImage.isFalse;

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
    if (!_visible) {
      return const Positioned(left: 0, top: 0, child: SizedBox.shrink());
    }
    final size = widget.viewportSize ?? MediaQuery.of(context).size;
    final maxX =
        (size.width - _btnSize - _edgeMargin).clamp(_edgeMargin, double.infinity);
    final maxY =
        (size.height - _btnSize - _edgeMargin).clamp(_edgeMargin, double.infinity);
    final defaultPos = Offset(
      (size.width - _btnSize - 12.0).clamp(_edgeMargin, maxX),
      56.0.clamp(_edgeMargin, maxY),
    );
    final raw = _sharedPos.value ?? defaultPos;
    final p = Offset(
      raw.dx.clamp(_edgeMargin, maxX),
      raw.dy.clamp(_edgeMargin, maxY),
    );
    final active = _pressed || _dragging;
    final bgAlpha = active ? 0.54 : (_hovered ? 0.40 : 0.26);
    final borderAlpha = active ? 0.48 : (_hovered ? 0.36 : 0.24);
    final iconAlpha = active ? 0.96 : (_hovered ? 0.90 : 0.78);

    return Positioned(
      left: p.dx,
      top: p.dy,
      child: MouseRegion(
        cursor:
            _dragging ? SystemMouseCursors.grabbing : SystemMouseCursors.click,
        onEnter: (_) {
          if (!_hovered) setState(() => _hovered = true);
        },
        onExit: (_) {
          if (_hovered) setState(() => _hovered = false);
        },
        child: Listener(
          behavior: HitTestBehavior.opaque,
          onPointerDown: (e) {
            if (_activePointer != null || !_isPrimaryPointerDown(e)) return;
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
            message: 'Bulk input (local IME)',
            child: SizedBox(
              width: _btnSize,
              height: _btnSize,
              child: DecoratedBox(
                decoration: BoxDecoration(
                  color: Colors.black.withOpacity(bgAlpha),
                  shape: BoxShape.circle,
                  border: Border.all(
                    color: Colors.white.withOpacity(borderAlpha),
                    width: 0.75,
                  ),
                ),
                child: Center(
                  child: Icon(
                    Icons.edit_note,
                    size: 22,
                    color: Colors.white.withOpacity(iconAlpha),
                    shadows: const [
                      Shadow(color: Colors.black54, blurRadius: 2),
                    ],
                  ),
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

  List<FFI> _eligibleTabFfis() {
    final tabs = widget.tabController?.state.value.tabs;
    if (tabs == null || tabs.isEmpty) {
      return _allowed(widget.ffi) ? <FFI>[widget.ffi] : const <FFI>[];
    }
    final result = <FFI>[];
    final seen = <SessionID>{};
    for (final tab in tabs) {
      final f = _findTabFfi(tab.key, widget.ffi);
      if (f != null && _allowed(f) && seen.add(f.sessionId)) {
        result.add(f);
      }
    }
    if (result.isEmpty && _allowed(widget.ffi)) {
      result.add(widget.ffi);
    }
    return result;
  }

  Future<void> _sendToOne(
    FFI ffi,
    List<BulkOp> ops,
    BulkNewlineMode mode,
  ) async {
    final sid = ffi.sessionId;
    if (_globalSending.contains(sid) || !_allowed(ffi)) return;
    _globalSending.add(sid);
    try {
      for (final op in ops) {
        if (!_allowed(ffi)) return;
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
            command: false,
          );
        }
        await Future.delayed(const Duration(milliseconds: 25));
      }
    } finally {
      _globalSending.remove(sid);
    }
  }

  Future<void> _sendTargets(List<FFI> targets, String text) async {
    final mode = _mode;
    final ops = planBulkInput(text);
    if (ops.isEmpty) return;
    await Future.wait(targets.map((t) => _sendToOne(t, ops, mode)));
  }

  Future<void> _open() async {
    if (_dialogOpen) return;
    _dialogOpen = true;
    final ffi = widget.ffi;
    final c = TextEditingController(text: _draft);
    void saveDraft() => _draft = c.text;
    c.addListener(saveDraft);
    final focus = FocusNode();
    String? error;
    var sendToAll = false;
    final shortcutLabel = isMacOS ? '⌘+Enter' : 'Ctrl+Enter';

    widget.onBeginLocalInput();
    try {
      await ffi.dialogManager.show<void>(
        (setS, close, dlgCtx) {
          final eligibleAll = _eligibleTabFfis();

          void submit() {
            final targets =
                sendToAll && eligibleAll.length > 1 ? eligibleAll : <FFI>[ffi];
            if (targets.any((t) => _globalSending.contains(t.sessionId))) {
              setS(() => error = 'Previous send still running');
              return;
            }
            if (!targets.any(_allowed)) {
              setS(() => error = 'Keyboard input disabled');
              return;
            }
            final text = c.text;
            if (text.isEmpty) {
              close();
              return;
            }
            _draft = '';
            close();
            // Send shortly after dialog closes and remote input settles.
            Future.delayed(
              const Duration(milliseconds: 80),
              () => _sendTargets(targets, text),
            );
          }

          return CustomAlertDialog(
            title: Row(
              children: [
                const Icon(Icons.edit_note, size: 20),
                const SizedBox(width: 8),
                const Expanded(child: Text('Bulk input')),
                Text(
                  '$shortcutLabel to send',
                  style: TextStyle(
                    fontSize: 11,
                    fontWeight: FontWeight.normal,
                    color: Theme.of(dlgCtx).hintColor,
                  ),
                ),
              ],
            ),
            contentBoxConstraints: const BoxConstraints(maxWidth: 520),
            onCancel: close,
            content: SizedBox(
              width: 480,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  CallbackShortcuts(
                    bindings: {
                      const SingleActivator(LogicalKeyboardKey.enter,
                          control: true): submit,
                      const SingleActivator(LogicalKeyboardKey.enter,
                          meta: true): submit,
                      const SingleActivator(LogicalKeyboardKey.numpadEnter,
                          control: true): submit,
                      const SingleActivator(LogicalKeyboardKey.numpadEnter,
                          meta: true): submit,
                    },
                    child: TextField(
                      controller: c,
                      focusNode: focus,
                      autofocus: true,
                      minLines: 6,
                      maxLines: 14,
                      keyboardType: TextInputType.multiline,
                      decoration: const InputDecoration(
                        border: OutlineInputBorder(),
                        hintText:
                            'Type or paste using local OS IME (sent via key-event channel)...',
                      ),
                    ),
                  ),
                  if (error != null)
                    Padding(
                      padding: const EdgeInsets.only(top: 6),
                      child: Text(
                        error!,
                        style: const TextStyle(color: Colors.red, fontSize: 12),
                      ),
                    ),
                  const SizedBox(height: 8),
                  DropdownButton<BulkNewlineMode>(
                    isExpanded: true,
                    value: _mode,
                    items: const [
                      DropdownMenuItem(
                        value: BulkNewlineMode.shiftEnter,
                        child: Text('Newline = Shift+Enter (safe)'),
                      ),
                      DropdownMenuItem(
                        value: BulkNewlineMode.enter,
                        child: Text('Newline = Enter (may execute)'),
                      ),
                      DropdownMenuItem(
                        value: BulkNewlineMode.space,
                        child: Text('Newline = space'),
                      ),
                    ],
                    onChanged: (v) => setS(() => _mode = v ?? _mode),
                  ),
                  if (eligibleAll.length > 1)
                    CheckboxListTile(
                      contentPadding: EdgeInsets.zero,
                      dense: true,
                      controlAffinity: ListTileControlAffinity.leading,
                      value: sendToAll,
                      onChanged: (v) => setS(() => sendToAll = v ?? false),
                      title: Text(
                        'Broadcast to all ${eligibleAll.length} connected tabs',
                        style: const TextStyle(fontSize: 13),
                      ),
                    ),
                ],
              ),
            ),
            actions: [
              TextButton(onPressed: close, child: const Text('Close')),
              TextButton(
                  onPressed: () => c.clear(), child: const Text('Clear')),
              ElevatedButton(onPressed: submit, child: const Text('Send')),
            ],
          );
        },
        clickMaskDismiss: true,
        backDismiss: true,
      );
    } finally {
      _dialogOpen = false;
      c.removeListener(saveDraft);
      c.dispose();
      focus.dispose();
      widget.onEndLocalInput();
    }
  }
}

class DesktopSessionSwitcherCapsule extends StatefulWidget {
  final String id;
  final FFI ffi;
  final DesktopTabController? tabController;
  final Size? viewportSize;
  final VoidCallback onBeginLocalInput;
  final VoidCallback onEndLocalInput;

  const DesktopSessionSwitcherCapsule({
    Key? key,
    required this.id,
    required this.ffi,
    this.tabController,
    this.viewportSize,
    required this.onBeginLocalInput,
    required this.onEndLocalInput,
  }) : super(key: key);

  @override
  State<DesktopSessionSwitcherCapsule> createState() =>
      _DesktopSessionSwitcherCapsuleState();
}

class _DesktopSessionSwitcherCapsuleState
    extends State<DesktopSessionSwitcherCapsule> {
  static const double _edgeMargin = 6.0;
  static const double _dragSlop = 6.0;
  static const double _edgeZoneW = 50.0;
  static final ValueNotifier<Offset?> _sharedPos = ValueNotifier<Offset?>(null);
  static bool _switcherDialogOpen = false;

  StreamSubscription<DesktopTabState>? _tabSub;
  int? _activePointer;
  Offset? _downGlobal;
  Offset? _lastGlobal;
  bool _dragging = false;
  int _pressedZone = 0; // 0: none, -1: prev, 1: center/list, 2: next
  int _hoverZone = 0;

  @override
  void initState() {
    super.initState();
    _sharedPos.addListener(_rebuild);
    widget.ffi.ffiModel.addListener(_rebuild);
    _tabSub = widget.tabController?.state.listen((_) => _rebuild());
  }

  @override
  void didUpdateWidget(DesktopSessionSwitcherCapsule oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.ffi.ffiModel, widget.ffi.ffiModel)) {
      oldWidget.ffi.ffiModel.removeListener(_rebuild);
      widget.ffi.ffiModel.addListener(_rebuild);
    }
    if (!identical(oldWidget.tabController, widget.tabController)) {
      _tabSub?.cancel();
      _tabSub = widget.tabController?.state.listen((_) => _rebuild());
    }
  }

  @override
  void dispose() {
    _sharedPos.removeListener(_rebuild);
    widget.ffi.ffiModel.removeListener(_rebuild);
    _tabSub?.cancel();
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

  void _cycle(int delta) {
    final ctrl = widget.tabController;
    if (ctrl == null) return;
    final tabs = ctrl.state.value.tabs;
    if (tabs.length < 2) return;
    final cur = ctrl.state.value.selected.clamp(0, tabs.length - 1);
    final next = (cur + delta) % tabs.length;
    ctrl.jumpTo(next < 0 ? next + tabs.length : next);
  }

  int _zoneForDx(double dx, bool hasMulti, double capsuleW) {
    if (!hasMulti) return 1;
    if (dx < _edgeZoneW) return -1;
    if (dx >= capsuleW - _edgeZoneW) return 2;
    return 1;
  }

  @override
  Widget build(BuildContext context) {
    final size = widget.viewportSize ?? MediaQuery.of(context).size;
    final ctrl = widget.tabController;
    final tabs = ctrl?.state.value.tabs ?? const <TabInfo>[];
    final count = tabs.length;
    final hasMulti = count > 1;
    final selectedIdx =
        hasMulti ? ctrl!.state.value.selected.clamp(0, count - 1) : 0;

    final capsuleW = hasMulti ? 164.0 : 132.0;
    final capsuleH = hasMulti ? 38.0 : 36.0;
    final radius = capsuleH / 2;

    final maxX =
        (size.width - capsuleW - _edgeMargin).clamp(_edgeMargin, double.infinity);
    final maxY =
        (size.height - capsuleH - _edgeMargin).clamp(_edgeMargin, double.infinity);
    final defaultPos =
        Offset((size.width - capsuleW - 12.0).clamp(_edgeMargin, maxX), 10.0);
    final rawPos = _sharedPos.value ?? defaultPos;
    final p = Offset(
      rawPos.dx.clamp(_edgeMargin, maxX),
      rawPos.dy.clamp(_edgeMargin, maxY),
    );

    final label = _resolveDesktopSessionLabel(widget.id, widget.ffi);
    final active = _pressedZone != 0 || _dragging;
    final hovered = _hoverZone != 0;
    final bgAlpha = active ? 0.54 : (hovered ? 0.40 : 0.26);
    final borderAlpha = active ? 0.48 : (hovered ? 0.36 : 0.24);
    final iconAlpha = active ? 0.95 : (hovered ? 0.88 : 0.74);
    final textAlpha = active ? 0.95 : (hovered ? 0.90 : 0.78);
    const textShadow = [Shadow(color: Colors.black54, blurRadius: 2)];

    return Positioned(
      left: p.dx,
      top: p.dy,
      child: MouseRegion(
        cursor:
            _dragging ? SystemMouseCursors.grabbing : SystemMouseCursors.click,
        onHover: (e) {
          final z = _zoneForDx(e.localPosition.dx, hasMulti, capsuleW);
          if (z != _hoverZone) setState(() => _hoverZone = z);
        },
        onExit: (_) {
          if (_hoverZone != 0) setState(() => _hoverZone = 0);
        },
        child: Listener(
          behavior: HitTestBehavior.opaque,
          onPointerDown: (e) {
            if (_activePointer != null || !_isPrimaryPointerDown(e)) return;
            _activePointer = e.pointer;
            _downGlobal = e.position;
            _lastGlobal = e.position;
            _dragging = false;
            final zone = _zoneForDx(e.localPosition.dx, hasMulti, capsuleW);
            setState(() => _pressedZone = zone);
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
            final zone = _pressedZone;
            _activePointer = null;
            _downGlobal = null;
            _lastGlobal = null;
            _dragging = false;
            if (_pressedZone != 0) setState(() => _pressedZone = 0);
            if (!wasDragging) {
              if (!hasMulti) {
                _openSwitcherDialog();
              } else if (zone == -1) {
                _cycle(-1);
              } else if (zone == 2) {
                _cycle(1);
              } else {
                _openSwitcherDialog();
              }
            }
          },
          onPointerCancel: (e) {
            if (e.pointer != _activePointer) return;
            _activePointer = null;
            _downGlobal = null;
            _lastGlobal = null;
            _dragging = false;
            if (_pressedZone != 0) setState(() => _pressedZone = 0);
          },
          child: Material(
            color: Colors.black.withOpacity(bgAlpha),
            elevation: 0,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(radius),
              side: BorderSide(
                color: Colors.white.withOpacity(borderAlpha),
                width: 0.75,
              ),
            ),
            clipBehavior: Clip.antiAlias,
            child: SizedBox(
              width: capsuleW,
              height: capsuleH,
              child: Stack(
                fit: StackFit.expand,
                children: [
                  // Background layer: full-width hostname (+ compact tab counter)
                  IgnorePointer(
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 10),
                      child: Column(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          if (hasMulti)
                            Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Icon(
                                  Icons.layers,
                                  color: Colors.lightBlueAccent
                                      .withOpacity(active ? 0.96 : 0.80),
                                  size: 10,
                                  shadows: textShadow,
                                ),
                                const SizedBox(width: 3),
                                Text(
                                  '${selectedIdx + 1}/$count',
                                  style: TextStyle(
                                    color: Colors.lightBlueAccent
                                        .withOpacity(active ? 0.96 : 0.80),
                                    fontSize: 9.5,
                                    fontWeight: FontWeight.w700,
                                    height: 1.05,
                                    shadows: textShadow,
                                  ),
                                ),
                                Text(
                                  ' · +',
                                  style: TextStyle(
                                    color: Colors.white
                                        .withOpacity(active ? 0.80 : 0.55),
                                    fontSize: 9.5,
                                    fontWeight: FontWeight.w600,
                                    height: 1.05,
                                    shadows: textShadow,
                                  ),
                                ),
                              ],
                            ),
                          Text(
                            label,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            textAlign: TextAlign.center,
                            style: TextStyle(
                              color: Colors.white.withOpacity(textAlpha),
                              fontSize: 12,
                              fontWeight: FontWeight.w600,
                              height: 1.15,
                              shadows: textShadow,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                  // Foreground layer: overlaid interactive icons / wide 50px zones
                  IgnorePointer(
                    child: hasMulti
                        ? Row(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              _edgeSwitchZone(
                                icon: Icons.chevron_left,
                                isLeft: true,
                                pressed: !_dragging && _pressedZone == -1,
                                hovered: !_dragging && _hoverZone == -1,
                                iconAlpha: iconAlpha,
                                shadows: textShadow,
                              ),
                              Expanded(
                                child: ColoredBox(
                                  color: (!_dragging && _pressedZone == 1)
                                      ? Colors.white.withOpacity(0.16)
                                      : ((!_dragging && _hoverZone == 1)
                                          ? Colors.white.withOpacity(0.08)
                                          : Colors.transparent),
                                ),
                              ),
                              _edgeSwitchZone(
                                icon: Icons.chevron_right,
                                isLeft: false,
                                pressed: !_dragging && _pressedZone == 2,
                                hovered: !_dragging && _hoverZone == 2,
                                iconAlpha: iconAlpha,
                                shadows: textShadow,
                              ),
                            ],
                          )
                        : Padding(
                            padding: const EdgeInsets.symmetric(horizontal: 7),
                            child: Row(
                              mainAxisAlignment: MainAxisAlignment.spaceBetween,
                              children: [
                                Icon(
                                  Icons.devices,
                                  color: Colors.lightBlueAccent
                                      .withOpacity(active ? 0.96 : 0.78),
                                  size: 14,
                                  shadows: textShadow,
                                ),
                                Icon(
                                  Icons.add,
                                  color: Colors.white.withOpacity(iconAlpha),
                                  size: 17,
                                  shadows: textShadow,
                                ),
                              ],
                            ),
                          ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _edgeSwitchZone({
    required IconData icon,
    required bool isLeft,
    required bool pressed,
    required bool hovered,
    required double iconAlpha,
    required List<Shadow> shadows,
  }) {
    final tint = pressed
        ? Colors.white.withOpacity(0.20)
        : (hovered ? Colors.white.withOpacity(0.10) : Colors.transparent);
    return SizedBox(
      width: _edgeZoneW,
      child: ColoredBox(
        color: tint,
        child: Align(
          alignment: isLeft ? Alignment.centerLeft : Alignment.centerRight,
          child: Padding(
            padding: EdgeInsets.only(
              left: isLeft ? 4 : 0,
              right: isLeft ? 0 : 4,
            ),
            child: Icon(
              icon,
              color: Colors.white.withOpacity(iconAlpha),
              size: 19,
              shadows: shadows,
            ),
          ),
        ),
      ),
    );
  }

  Future<void> _openSwitcherDialog() async {
    if (_switcherDialogOpen) return;
    _switcherDialogOpen = true;
    final ctrl = widget.tabController;
    widget.onBeginLocalInput();
    try {
      await widget.ffi.dialogManager.show<void>(
        (setS, close, dlgCtx) {
          final tabs = ctrl?.state.value.tabs ?? const <TabInfo>[];
          final selected =
              tabs.isEmpty ? -1 : ctrl!.state.value.selected.clamp(0, tabs.length - 1);

          return CustomAlertDialog(
            title: Row(
              children: [
                const Icon(Icons.layers, size: 20),
                const SizedBox(width: 8),
                Expanded(child: Text('Sessions (${tabs.length})')),
                TextButton.icon(
                  onPressed: () {
                    close();
                    rustDeskWinManager.call(
                      WindowType.Main,
                      kWindowMainWindowOnTop,
                      '',
                    );
                  },
                  icon: const Icon(Icons.add, size: 16),
                  label: const Text('New connection'),
                ),
              ],
            ),
            contentBoxConstraints: const BoxConstraints(maxWidth: 420),
            onCancel: close,
            content: SizedBox(
              width: 380,
              child: tabs.isEmpty
                  ? const Padding(
                      padding: EdgeInsets.symmetric(vertical: 12),
                      child: Text('No other tabs in this window.'),
                    )
                  : ConstrainedBox(
                      constraints: const BoxConstraints(maxHeight: 340),
                      child: SingleChildScrollView(
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            for (var i = 0; i < tabs.length; i++) ...[
                              if (i > 0) const Divider(height: 1),
                              Builder(builder: (_) {
                                final tab = tabs[i];
                                final isCurrent = i == selected;
                                final tabFfi =
                                    _findTabFfi(tab.key, widget.ffi);
                                final title = _resolveDesktopSessionLabel(
                                    tab.key, tabFfi);
                                final subtitle =
                                    title == tab.key ? null : tab.key;
                                return ListTile(
                                  dense: true,
                                  selected: isCurrent,
                                  leading: CircleAvatar(
                                    radius: 12,
                                    backgroundColor: isCurrent
                                        ? MyTheme.accent
                                        : Colors.grey.withOpacity(0.25),
                                    child: Text(
                                      '${i + 1}',
                                      style: TextStyle(
                                        fontSize: 11,
                                        fontWeight: FontWeight.w700,
                                        color: isCurrent
                                            ? Colors.white
                                            : Theme.of(dlgCtx)
                                                .textTheme
                                                .bodyMedium
                                                ?.color,
                                      ),
                                    ),
                                  ),
                                  title: Text(
                                    title,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontWeight: isCurrent
                                          ? FontWeight.w700
                                          : FontWeight.w500,
                                    ),
                                  ),
                                  subtitle: subtitle == null
                                      ? null
                                      : Text(
                                          subtitle,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: const TextStyle(fontSize: 11),
                                        ),
                                  trailing: IconButton(
                                    icon: const Icon(Icons.close, size: 16),
                                    tooltip: 'Close session',
                                    onPressed: () {
                                      close();
                                      if (tab.onTabCloseButton != null) {
                                        tab.onTabCloseButton!();
                                      } else {
                                        ctrl?.closeBy(tab.key);
                                      }
                                    },
                                  ),
                                  onTap: () {
                                    close();
                                    if (!isCurrent) {
                                      ctrl?.jumpTo(i);
                                    }
                                  },
                                );
                              }),
                            ],
                          ],
                        ),
                      ),
                    ),
            ),
            actions: [
              TextButton(onPressed: close, child: const Text('Close')),
            ],
          );
        },
        clickMaskDismiss: true,
        backDismiss: true,
      );
    } finally {
      _switcherDialogOpen = false;
      widget.onEndLocalInput();
    }
  }
}
