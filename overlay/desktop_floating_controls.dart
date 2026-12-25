import 'dart:async';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/common/widgets/privacy_guard_widgets.dart';
import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/desktop/widgets/tabbar_widget.dart';
import 'package:flutter_hbb/mobile/widgets/bulk_input_history.dart';
import 'package:flutter_hbb/mobile/widgets/bulk_input_logic.dart';
import 'package:flutter_hbb/mobile/widgets/multi_session_logic.dart';
import 'package:flutter_hbb/models/model.dart';
import 'package:flutter_hbb/models/platform_model.dart';
import 'package:flutter_hbb/utils/multi_window_manager.dart';
import 'package:get/get.dart';

const String kToggleBulkInputActionId = 'toggle_bulk_input';

typedef DesktopQuickConnectHandler = Future<void> Function(String peerId);

final Map<DesktopTabController, DesktopQuickConnectHandler>
    _desktopQuickConnectHandlers =
    <DesktopTabController, DesktopQuickConnectHandler>{};

/// Register an in-place quick-connect handler for a Desktop `ConnectionTabPage`
/// so adding a new peer opens a tab directly inside this window without
/// activating the main window or exiting macOS fullscreen.
void registerDesktopQuickConnectHandler(
  DesktopTabController controller,
  DesktopQuickConnectHandler handler,
) {
  _desktopQuickConnectHandlers[controller] = handler;
}

void unregisterDesktopQuickConnectHandler(
  DesktopTabController controller,
  DesktopQuickConnectHandler handler,
) {
  if (identical(_desktopQuickConnectHandlers[controller], handler)) {
    _desktopQuickConnectHandlers.remove(controller);
  }
}

Future<bool> invokeDesktopQuickConnect(
  DesktopTabController? controller,
  String peerId,
) async {
  if (controller == null) return false;
  final handler = _desktopQuickConnectHandlers[controller];
  if (handler == null) return false;
  await handler(peerId);
  return true;
}

@visibleForTesting
Future<List<DesktopQuickPeer>> Function()? desktopQuickPeersLoaderOverride;

/// Top-layer translucent floating controls for Desktop (Windows / macOS)
/// `RemotePage`:
/// - `DesktopBulkInputButton`: multiline text sender using local OS IME and
///   `sessionInputString` / `sessionInputKey`, with recent/pinned history and
///   a cross-focus toggle hotkey (`Ctrl+Alt+Shift+B` / `⌘+⌥+⇧+B`).
/// - `DesktopSessionSwitcherCapsule`: always-visible compact translucent tab
///   switcher (especially useful in macOS fullscreen where the native tab bar
///   hides), with wide 50px `<` / `>` click zones, 1:1 lag-free dragging, and
///   in-place Quick Connect.
///
/// Mounted above `RawKeyFocusScope` / `getBodyForDesktop` with no opaque
/// backdrop, so all mouse/touch events outside the two floating controls pass
/// straight through to the remote canvas and toolbar.
class DesktopFloatingOverlayLayer extends StatelessWidget {
  final String id;
  final FFI ffi;
  final DesktopTabController? tabController;
  final bool Function()? isRemoteFocused;
  final VoidCallback onBeginLocalInput;
  final VoidCallback onEndLocalInput;

  const DesktopFloatingOverlayLayer({
    Key? key,
    required this.id,
    required this.ffi,
    this.tabController,
    this.isRemoteFocused,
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
              isRemoteFocused: isRemoteFocused,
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
            PrivacyModePersistentBanner(
              peerId: id,
              ffi: ffi,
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

bool _isBulkToggleChordPressed(HardwareKeyboard kb) {
  final primary = isMacOS ? kb.isMetaPressed : kb.isControlPressed;
  final extraCtrlOnMac = isMacOS && kb.isControlPressed;
  final extraMetaOnOther = !isMacOS && kb.isMetaPressed;
  final isAltGraph = !isMacOS &&
      kb.logicalKeysPressed.contains(LogicalKeyboardKey.altGraph);
  return primary &&
      kb.isAltPressed &&
      kb.isShiftPressed &&
      !extraCtrlOnMac &&
      !extraMetaOnOther &&
      !isAltGraph;
}

bool _isBulkToggleModifierKey(PhysicalKeyboardKey key) {
  return key == PhysicalKeyboardKey.controlLeft ||
      key == PhysicalKeyboardKey.controlRight ||
      key == PhysicalKeyboardKey.altLeft ||
      key == PhysicalKeyboardKey.altRight ||
      key == PhysicalKeyboardKey.shiftLeft ||
      key == PhysicalKeyboardKey.shiftRight ||
      key == PhysicalKeyboardKey.metaLeft ||
      key == PhysicalKeyboardKey.metaRight;
}

bool _anyBulkToggleKeyStillPressed(HardwareKeyboard kb) {
  final pressed = kb.physicalKeysPressed;
  return pressed.contains(PhysicalKeyboardKey.keyB) ||
      pressed.contains(PhysicalKeyboardKey.controlLeft) ||
      pressed.contains(PhysicalKeyboardKey.controlRight) ||
      pressed.contains(PhysicalKeyboardKey.altLeft) ||
      pressed.contains(PhysicalKeyboardKey.altRight) ||
      pressed.contains(PhysicalKeyboardKey.shiftLeft) ||
      pressed.contains(PhysicalKeyboardKey.shiftRight) ||
      pressed.contains(PhysicalKeyboardKey.metaLeft) ||
      pressed.contains(PhysicalKeyboardKey.metaRight);
}

class DesktopBulkInputButton extends StatefulWidget {
  final FFI ffi;
  final DesktopTabController? tabController;
  final Size? viewportSize;
  final bool Function()? isRemoteFocused;
  final VoidCallback onBeginLocalInput;
  final VoidCallback onEndLocalInput;

  const DesktopBulkInputButton({
    Key? key,
    required this.ffi,
    this.tabController,
    this.viewportSize,
    this.isRemoteFocused,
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
  static const Duration _hotkeySubmitCooldown = Duration(milliseconds: 450);
  static final ValueNotifier<Offset?> _sharedPos = ValueNotifier<Offset?>(null);
  static String _draft = '';
  static BulkNewlineMode _mode = BulkNewlineMode.shiftEnter;
  static bool _showHistory = true;
  static final Set<SessionID> _globalSending = <SessionID>{};
  static bool _dialogOpen = false;
  static _DesktopBulkInputButtonState? _activeDialogOwner;
  static void Function({bool fromHotkey})? _activeSubmitCallback;
  static DateTime? _lastHotkeySubmitAt;
  static final Map<FFI, _DesktopBulkInputButtonState> _shortcutOwners =
      <FFI, _DesktopBulkInputButtonState>{};

  StreamSubscription<bool>? _piSub;
  StreamSubscription<bool>? _firstImgSub;
  int? _activePointer;
  Offset? _downGlobal;
  Offset? _lastGlobal;
  bool _dragging = false;
  bool _pressed = false;
  bool _hovered = false;
  bool _localChordDown = false;

  @override
  void initState() {
    super.initState();
    _sharedPos.addListener(_rebuild);
    _attachFfiListeners(widget.ffi);
    _registerShortcut(widget.ffi);
    HardwareKeyboard.instance.addHandler(_handleLocalBulkShortcut);
  }

  @override
  void didUpdateWidget(DesktopBulkInputButton oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.ffi, widget.ffi)) {
      _detachFfiListeners(oldWidget.ffi);
      _unregisterShortcut(oldWidget.ffi);
      _attachFfiListeners(widget.ffi);
      _registerShortcut(widget.ffi);
    }
  }

  @override
  void dispose() {
    HardwareKeyboard.instance.removeHandler(_handleLocalBulkShortcut);
    _sharedPos.removeListener(_rebuild);
    _detachFfiListeners(widget.ffi);
    _unregisterShortcut(widget.ffi);
    super.dispose();
  }

  void _registerShortcut(FFI ffi) {
    _shortcutOwners[ffi] = this;
    ffi.shortcutModel
        .register(kToggleBulkInputActionId, _handleRemoteToggleShortcut);
  }

  void _unregisterShortcut(FFI ffi) {
    if (identical(_shortcutOwners[ffi], this)) {
      _shortcutOwners.remove(ffi);
      ffi.shortcutModel.unregister(kToggleBulkInputActionId);
    }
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

  bool get _isSelectedTab {
    final ctrl = widget.tabController;
    if (ctrl == null) return true;
    final st = ctrl.state.value;
    final sel = st.selected;
    return sel >= 0 &&
        sel < st.tabs.length &&
        st.tabs[sel].key == widget.ffi.id;
  }

  bool get _inPostSubmitCooldown {
    final last = _lastHotkeySubmitAt;
    if (last == null) return false;
    return DateTime.now().difference(last) < _hotkeySubmitCooldown;
  }

  void _handleRemoteToggleShortcut() {
    if (!mounted) return;
    if (_dialogOpen) {
      if (identical(_activeDialogOwner, this)) {
        _activeSubmitCallback?.call(fromHotkey: true);
      }
      return;
    }
    if (_inPostSubmitCooldown) return;
    if (_DesktopSessionSwitcherCapsuleState._switcherDialogOpen) return;
    if (_visible && _allowed(widget.ffi)) {
      _open();
    }
  }

  bool _handleLocalBulkShortcut(KeyEvent event) {
    if (!mounted) return false;
    final isOwner = _dialogOpen && identical(_activeDialogOwner, this);
    if (!isOwner && !_isSelectedTab) return false;

    if (event is KeyUpEvent) {
      if (event.physicalKey == PhysicalKeyboardKey.keyB && _localChordDown) {
        _localChordDown = false;
        return true;
      }
      if (_localChordDown && _isBulkToggleModifierKey(event.physicalKey)) {
        // macOS AppKit can omit letter KeyUp while Cmd is held; clear latch on
        // modifier release so the next press always works.
        _localChordDown = false;
      }
      return false;
    }

    if (event.physicalKey != PhysicalKeyboardKey.keyB) return false;

    if (event is KeyRepeatEvent) {
      return _localChordDown;
    }

    if (event is! KeyDownEvent) return false;

    if (!_isBulkToggleChordPressed(HardwareKeyboard.instance)) {
      return false;
    }

    if (isOwner) {
      _localChordDown = true;
      _activeSubmitCallback?.call(fromHotkey: true);
      return true;
    }

    if (_dialogOpen || _DesktopSessionSwitcherCapsuleState._switcherDialogOpen) {
      return false;
    }
    if (!_visible || !_allowed(widget.ffi)) return false;

    // When the remote canvas owns focus, let Rust's shortcut matcher consume
    // the chord so remote modifiers are released cleanly before firing
    // `shortcut_triggered("toggle_bulk_input")`.
    if (widget.isRemoteFocused?.call() ?? false) {
      return false;
    }

    if (_inPostSubmitCooldown) {
      _localChordDown = true;
      return true;
    }

    _localChordDown = true;
    _open();
    return true;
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
    final toggleHint = isMacOS ? '⌘⌥⇧B' : 'Ctrl+Alt+Shift+B';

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
            message: 'Bulk input ($toggleHint)',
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

  Future<void> _sendAfterSettle(
    List<FFI> targets,
    String text, {
    required bool fromHotkey,
  }) async {
    await Future.delayed(const Duration(milliseconds: 80));
    if (fromHotkey) {
      // Wait briefly for the user's fingers to lift off Ctrl/Cmd+Alt+Shift+B so
      // local/remote modifiers do not interfere with key-event delivery.
      final deadline = DateTime.now().add(const Duration(milliseconds: 300));
      while (_anyBulkToggleKeyStillPressed(HardwareKeyboard.instance) &&
          DateTime.now().isBefore(deadline)) {
        await Future.delayed(const Duration(milliseconds: 25));
      }
    }
    await _sendTargets(targets, text);
  }

  Widget _buildDesktopHistoryItem(
    BuildContext dlgCtx,
    BulkHistoryEntry entry,
    TextEditingController controller,
    FocusNode focus,
    void Function(VoidCallback) setS,
    VoidCallback clearError,
  ) {
    final theme = Theme.of(dlgCtx);
    final accent = theme.colorScheme.primary;
    final preview = bulkHistoryPreview(entry.text, maxChars: 120);
    return Tooltip(
      message: entry.text.length > 260
          ? '${entry.text.substring(0, 260)}…'
          : entry.text,
      waitDuration: const Duration(milliseconds: 500),
      child: Material(
        color: entry.pinned
            ? accent.withOpacity(0.10)
            : theme.dividerColor.withOpacity(0.06),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(6),
          side: BorderSide(
            color: entry.pinned
                ? accent.withOpacity(0.38)
                : theme.dividerColor.withOpacity(0.24),
            width: 0.75,
          ),
        ),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: () {
            controller.value = TextEditingValue(
              text: entry.text,
              selection: TextSelection.collapsed(offset: entry.text.length),
            );
            clearError();
            focus.requestFocus();
          },
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                Expanded(
                  child: Text(
                    preview,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 12,
                      height: 1.25,
                      fontWeight:
                          entry.pinned ? FontWeight.w600 : FontWeight.normal,
                    ),
                  ),
                ),
                const SizedBox(width: 4),
                InkResponse(
                  radius: 14,
                  onTap: () {
                    BulkInputHistoryStore.instance.togglePin(entry.text);
                    setS(() {});
                  },
                  child: Tooltip(
                    message: entry.pinned ? 'Unpin' : 'Pin to top',
                    child: Padding(
                      padding: const EdgeInsets.all(3),
                      child: Icon(
                        entry.pinned ? Icons.push_pin : Icons.push_pin_outlined,
                        size: 14,
                        color: entry.pinned ? accent : theme.hintColor,
                      ),
                    ),
                  ),
                ),
                InkResponse(
                  radius: 14,
                  onTap: () {
                    BulkInputHistoryStore.instance.remove(entry.text);
                    setS(() {});
                  },
                  child: Tooltip(
                    message: 'Remove',
                    child: Padding(
                      padding: const EdgeInsets.all(3),
                      child: Icon(
                        Icons.close,
                        size: 14,
                        color: theme.hintColor,
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildDesktopHistoryPanel(
    BuildContext dlgCtx,
    List<BulkHistoryEntry> history,
    TextEditingController controller,
    FocusNode focus,
    void Function(VoidCallback) setS,
    VoidCallback clearError, {
    required double maxHeight,
  }) {
    final pinned = history.where((e) => e.pinned).toList(growable: false);
    final recent = history.where((e) => !e.pinned).toList(growable: false);
    final theme = Theme.of(dlgCtx);

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Icon(Icons.history, size: 14, color: theme.hintColor),
            const SizedBox(width: 4),
            Expanded(
              child: Text(
                'History (${history.length})',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                  color: theme.textTheme.bodyMedium?.color,
                ),
              ),
            ),
            if (recent.isNotEmpty)
              Tooltip(
                message: 'Clear unpinned history',
                child: TextButton(
                  style: TextButton.styleFrom(
                    padding: const EdgeInsets.symmetric(horizontal: 6),
                    minimumSize: const Size(0, 24),
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  ),
                  onPressed: () {
                    BulkInputHistoryStore.instance.clearUnpinned();
                    setS(() {});
                  },
                  child: const Text('Clear recent',
                      style: TextStyle(fontSize: 11)),
                ),
              ),
          ],
        ),
        const SizedBox(height: 6),
        ConstrainedBox(
          constraints: BoxConstraints(maxHeight: maxHeight),
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                for (var i = 0; i < pinned.length; i++) ...[
                  if (i > 0) const SizedBox(height: 5),
                  _buildDesktopHistoryItem(
                    dlgCtx,
                    pinned[i],
                    controller,
                    focus,
                    setS,
                    clearError,
                  ),
                ],
                if (pinned.isNotEmpty && recent.isNotEmpty)
                  const Padding(
                    padding: EdgeInsets.symmetric(vertical: 6),
                    child: Divider(height: 1),
                  ),
                for (var i = 0; i < recent.length; i++) ...[
                  if (i > 0) const SizedBox(height: 5),
                  _buildDesktopHistoryItem(
                    dlgCtx,
                    recent[i],
                    controller,
                    focus,
                    setS,
                    clearError,
                  ),
                ],
              ],
            ),
          ),
        ),
      ],
    );
  }

  Future<void> _open() async {
    if (_dialogOpen) return;
    _dialogOpen = true;
    _activeDialogOwner = this;
    final ffi = widget.ffi;
    final c = TextEditingController(text: _draft);
    void saveDraft() => _draft = c.text;
    c.addListener(saveDraft);
    final focus = FocusNode();
    String? error;
    var sendToAll = false;
    final sendShortcutLabel = isMacOS ? '⌘+Enter' : 'Ctrl+Enter';
    final toggleShortcutLabel = isMacOS ? '⌘⌥⇧B' : 'Ctrl+Alt+Shift+B';
    BulkInputHistoryStore.instance.refresh();

    widget.onBeginLocalInput();
    try {
      await ffi.dialogManager.show<void>(
        (setS, close, dlgCtx) {
          final eligibleAll = _eligibleTabFfis();
          final history = BulkInputHistoryStore.instance.entries.value;
          final showPanel = _showHistory && history.isNotEmpty;
          final viewportW = MediaQuery.of(dlgCtx).size.width;
          final sideBySide = showPanel && viewportW >= 760;

          void submit({bool fromHotkey = false}) {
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
            c.clearComposing();
            final text = c.text;
            if (fromHotkey) {
              _lastHotkeySubmitAt = DateTime.now();
            }
            if (text.isEmpty) {
              close();
              return;
            }
            BulkInputHistoryStore.instance.record(text);
            _draft = '';
            close();
            unawaited(_sendAfterSettle(targets, text, fromHotkey: fromHotkey));
          }

          _activeSubmitCallback = submit;

          final editorColumn = Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              CallbackShortcuts(
                bindings: {
                  const SingleActivator(LogicalKeyboardKey.enter,
                      control: true): () => submit(),
                  const SingleActivator(LogicalKeyboardKey.enter, meta: true):
                      () => submit(),
                  const SingleActivator(LogicalKeyboardKey.numpadEnter,
                      control: true): () => submit(),
                  const SingleActivator(LogicalKeyboardKey.numpadEnter,
                      meta: true): () => submit(),
                },
                child: TextField(
                  controller: c,
                  focusNode: focus,
                  autofocus: true,
                  minLines: showPanel && !sideBySide ? 5 : 7,
                  maxLines: showPanel && !sideBySide ? 10 : 14,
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
          );

          void clearError() {
            if (error != null) setS(() => error = null);
          }

          return CustomAlertDialog(
            title: Row(
              children: [
                const Icon(Icons.edit_note, size: 20),
                const SizedBox(width: 8),
                const Text('Bulk input'),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    '$toggleShortcutLabel toggle/send · $sendShortcutLabel send',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.normal,
                      color: Theme.of(dlgCtx).hintColor,
                    ),
                  ),
                ),
                if (history.isNotEmpty)
                  TextButton.icon(
                    style: TextButton.styleFrom(
                      padding: const EdgeInsets.symmetric(horizontal: 8),
                      minimumSize: const Size(0, 28),
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    ),
                    onPressed: () => setS(() => _showHistory = !_showHistory),
                    icon: Icon(
                      _showHistory ? Icons.chevron_right : Icons.history,
                      size: 16,
                    ),
                    label: Text(
                      'History (${history.length})',
                      style: const TextStyle(fontSize: 12),
                    ),
                  ),
              ],
            ),
            contentBoxConstraints:
                BoxConstraints(maxWidth: sideBySide ? 756 : 520),
            onCancel: close,
            content: SizedBox(
              width: sideBySide ? 716 : 480,
              child: sideBySide
                  ? Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Expanded(child: editorColumn),
                        const SizedBox(width: 12),
                        Container(
                          width: 248,
                          padding: const EdgeInsets.only(left: 12),
                          decoration: BoxDecoration(
                            border: Border(
                              left: BorderSide(
                                color: Theme.of(dlgCtx)
                                    .dividerColor
                                    .withOpacity(0.5),
                                width: 0.75,
                              ),
                            ),
                          ),
                          child: _buildDesktopHistoryPanel(
                            dlgCtx,
                            history,
                            c,
                            focus,
                            setS,
                            clearError,
                            maxHeight: 280,
                          ),
                        ),
                      ],
                    )
                  : Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        editorColumn,
                        if (showPanel) ...[
                          const Padding(
                            padding: EdgeInsets.symmetric(vertical: 8),
                            child: Divider(height: 1),
                          ),
                          _buildDesktopHistoryPanel(
                            dlgCtx,
                            history,
                            c,
                            focus,
                            setS,
                            clearError,
                            maxHeight: 160,
                          ),
                        ],
                      ],
                    ),
            ),
            actions: [
              TextButton(onPressed: close, child: const Text('Close')),
              TextButton(
                  onPressed: () => c.clear(), child: const Text('Clear')),
              ElevatedButton(
                  onPressed: () => submit(), child: const Text('Send')),
            ],
          );
        },
        clickMaskDismiss: true,
        backDismiss: true,
      );
    } finally {
      _activeSubmitCallback = null;
      _activeDialogOwner = null;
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
    PrivacyAlertController.instance.addListener(_rebuild);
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
    PrivacyAlertController.instance.removeListener(_rebuild);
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

  Future<List<DesktopQuickPeer>> _loadSavedPeers() async {
    if (desktopQuickPeersLoaderOverride != null) {
      return desktopQuickPeersLoaderOverride!();
    }
    var recent = const <DesktopQuickPeer>[];
    var favIds = const <String>[];
    var abPeers = const <DesktopQuickPeer>[];
    try {
      final rawRecent = await bind.mainLoadRecentPeersForAb(filter: '');
      recent = parseRecentPeersJson(rawRecent);
    } catch (_) {}
    try {
      favIds = await bind.mainGetFav();
    } catch (_) {}
    try {
      final rawAb = await bind.mainLoadAb();
      abPeers = parseAddressBookPeersJson(rawAb);
    } catch (_) {}

    final aliasOverrides = <String, String>{};
    for (final favId in favIds) {
      final norm = normalizePeerId(favId);
      if (norm.isEmpty) continue;
      try {
        final alias = bind.mainGetPeerOptionSync(id: norm, key: 'alias');
        if (alias.trim().isNotEmpty) {
          aliasOverrides[norm] = alias.trim();
        }
      } catch (_) {}
    }

    return mergeQuickConnectPeers(
      recent: recent,
      favoriteIds: favIds,
      addressBook: abPeers,
      aliasOverrides: aliasOverrides,
    );
  }

  IconData _platformIcon(DesktopQuickPeer peer) {
    final p = peer.platform.toLowerCase();
    if (p.contains('mac') || p.contains('darwin')) return Icons.laptop_mac;
    if (p.contains('win')) return Icons.desktop_windows;
    if (p.contains('android') || p.contains('ios')) return Icons.phone_android;
    return Icons.computer;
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
    final hasPrivacyWarn =
        PrivacyAlertController.instance.hasWarningFor(widget.id) ||
            PrivacyAlertController.instance
                .hasAnyWarning(tabs.map((t) => t.key));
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
            color: hasPrivacyWarn
                ? const Color(0xFF7F1D1D).withOpacity(active ? 0.80 : 0.58)
                : Colors.black.withOpacity(bgAlpha),
            elevation: 0,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(radius),
              side: BorderSide(
                color: hasPrivacyWarn
                    ? Colors.redAccent.shade100
                    : Colors.white.withOpacity(borderAlpha),
                width: hasPrivacyWarn ? 1.2 : 0.75,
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
                  if (hasPrivacyWarn)
                    Positioned(
                      top: 3,
                      right: 5,
                      child: IgnorePointer(
                        child: Container(
                          width: 13,
                          height: 13,
                          decoration: const BoxDecoration(
                            color: Color(0xFFD32F2F),
                            shape: BoxShape.circle,
                          ),
                          alignment: Alignment.center,
                          child: const Text(
                            '!',
                            style: TextStyle(
                              color: Colors.white,
                              fontSize: 9,
                              fontWeight: FontWeight.w900,
                              height: 1.0,
                            ),
                          ),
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
    final queryCtrl = TextEditingController();
    final queryFocus = FocusNode();
    var savedPeers = const <DesktopQuickPeer>[];
    var loadingPeers = true;
    var loadStarted = false;
    var dialogClosed = false;
    var category = QuickPeerCategory.all;
    String? connectError;

    widget.onBeginLocalInput();
    try {
      await widget.ffi.dialogManager.show<void>(
        (setS, close, dlgCtx) {
          if (!loadStarted) {
            loadStarted = true;
            unawaited(_loadSavedPeers().then((peers) {
              savedPeers = peers;
              loadingPeers = false;
              if (!dialogClosed) {
                setS(() {});
              }
            }).catchError((_) {
              loadingPeers = false;
              if (!dialogClosed) {
                setS(() {});
              }
            }));
          }

          final tabs = ctrl?.state.value.tabs ?? const <TabInfo>[];
          final selected = tabs.isEmpty
              ? -1
              : ctrl!.state.value.selected.clamp(0, tabs.length - 1);
          final openKeys = <String>{
            for (final t in tabs) normalizePeerId(t.key),
          };
          final canQuickConnectInPlace =
              ctrl != null && _desktopQuickConnectHandlers.containsKey(ctrl);

          void connectPeer(String rawId) {
            final clean = normalizePeerId(rawId);
            if (clean.isEmpty) {
              setS(() => connectError = 'Enter a Peer ID to connect');
              return;
            }
            close();
            if (ctrl != null && ctrl.jumpToByKey(clean)) {
              return;
            }
            unawaited(invokeDesktopQuickConnect(ctrl, clean).then((handled) {
              if (!handled) {
                rustDeskWinManager.call(WindowType.Main, kWindowConnect, {
                  'id': clean,
                  'isFileTransfer': false,
                  'isViewCamera': false,
                  'isTerminal': false,
                  'isTcpTunneling': false,
                  'isRDP': false,
                });
              }
            }));
          }

          final hasFav = savedPeers.any((p) => p.isFavorite);
          final hasRecent = savedPeers.any((p) => p.isRecent);
          final hasAb = savedPeers.any((p) => p.isAddressBook);
          final categoryCount =
              (hasFav ? 1 : 0) + (hasRecent ? 1 : 0) + (hasAb ? 1 : 0);
          final filteredPeers = filterQuickConnectPeers(
            savedPeers,
            query: queryCtrl.text,
            category: category,
          );
          final theme = Theme.of(dlgCtx);

          Widget categoryChip(QuickPeerCategory cat, String label) {
            final isSel = category == cat;
            return ChoiceChip(
              label: Text(label, style: const TextStyle(fontSize: 11.5)),
              selected: isSel,
              visualDensity: VisualDensity.compact,
              materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
              onSelected: (_) => setS(() => category = cat),
            );
          }

          return CustomAlertDialog(
            title: Row(
              children: [
                const Icon(Icons.layers, size: 20),
                const SizedBox(width: 8),
                Expanded(child: Text('Sessions (${tabs.length})')),
                Tooltip(
                  message: 'Open main window',
                  child: IconButton(
                    padding: EdgeInsets.zero,
                    constraints:
                        const BoxConstraints.tightFor(width: 32, height: 32),
                    iconSize: 18,
                    icon: const Icon(Icons.open_in_new),
                    onPressed: () {
                      close();
                      rustDeskWinManager.call(
                        WindowType.Main,
                        kWindowMainWindowOnTop,
                        '',
                      );
                    },
                  ),
                ),
              ],
            ),
            contentBoxConstraints: const BoxConstraints(maxWidth: 480),
            onCancel: close,
            content: SizedBox(
              width: 440,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (tabs.isEmpty)
                    const Padding(
                      padding: EdgeInsets.symmetric(vertical: 8),
                      child: Text('No open tabs in this window.'),
                    )
                  else
                    ConstrainedBox(
                      constraints: const BoxConstraints(maxHeight: 190),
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
                                final hasTabPrivacyWarn =
                                    PrivacyAlertController.instance
                                        .hasWarningFor(tab.key);
                                return ListTile(
                                  dense: true,
                                  visualDensity: VisualDensity.compact,
                                  selected: isCurrent,
                                  leading: CircleAvatar(
                                    radius: 12,
                                    backgroundColor: hasTabPrivacyWarn
                                        ? const Color(0xFFD32F2F)
                                        : (isCurrent
                                            ? MyTheme.accent
                                            : Colors.grey.withOpacity(0.25)),
                                    child: Text(
                                      hasTabPrivacyWarn ? '!' : '${i + 1}',
                                      style: TextStyle(
                                        fontSize: 11,
                                        fontWeight: FontWeight.w700,
                                        color: (hasTabPrivacyWarn || isCurrent)
                                            ? Colors.white
                                            : theme.textTheme.bodyMedium?.color,
                                      ),
                                    ),
                                  ),
                                  title: Row(
                                    children: [
                                      Expanded(
                                        child: Text(
                                          title,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: TextStyle(
                                            fontWeight: isCurrent
                                                ? FontWeight.w700
                                                : FontWeight.w500,
                                          ),
                                        ),
                                      ),
                                      if (hasTabPrivacyWarn) ...[
                                        const SizedBox(width: 6),
                                        Container(
                                          padding: const EdgeInsets.symmetric(
                                              horizontal: 5, vertical: 1),
                                          decoration: BoxDecoration(
                                            color: const Color(0xFFD32F2F),
                                            borderRadius:
                                                BorderRadius.circular(4),
                                          ),
                                          child: const Text(
                                            '隐私屏未生效',
                                            style: TextStyle(
                                              color: Colors.white,
                                              fontSize: 10,
                                              fontWeight: FontWeight.w600,
                                            ),
                                          ),
                                        ),
                                      ],
                                    ],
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
                                    if (hasTabPrivacyWarn) {
                                      PrivacyAlertController.instance
                                          .reopenBanner(tab.key);
                                    }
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
                  const Padding(
                    padding: EdgeInsets.symmetric(vertical: 10),
                    child: Divider(height: 1),
                  ),
                  Row(
                    children: [
                      const Icon(Icons.add_circle_outline, size: 16),
                      const SizedBox(width: 6),
                      const Text(
                        'Quick connect',
                        style: TextStyle(
                            fontSize: 12.5, fontWeight: FontWeight.w600),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          canQuickConnectInPlace
                              ? 'Opens tab here (keeps fullscreen)'
                              : 'Connect in new tab',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 11,
                            color: theme.hintColor,
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  Row(
                    children: [
                      Expanded(
                        child: CallbackShortcuts(
                          bindings: {
                            const SingleActivator(LogicalKeyboardKey.escape):
                                close,
                          },
                          child: TextField(
                            controller: queryCtrl,
                            focusNode: queryFocus,
                            autofocus: true,
                            decoration: const InputDecoration(
                              isDense: true,
                              contentPadding: EdgeInsets.symmetric(
                                  horizontal: 10, vertical: 10),
                              border: OutlineInputBorder(),
                              prefixIcon: Icon(Icons.search, size: 18),
                              hintText: 'Peer ID or filter saved devices...',
                            ),
                            onChanged: (_) {
                              if (connectError != null) connectError = null;
                              setS(() {});
                            },
                            onSubmitted: connectPeer,
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      ElevatedButton(
                        onPressed: () => connectPeer(queryCtrl.text),
                        child: const Text('Connect'),
                      ),
                    ],
                  ),
                  if (connectError != null)
                    Padding(
                      padding: const EdgeInsets.only(top: 4),
                      child: Text(
                        connectError!,
                        style: const TextStyle(color: Colors.red, fontSize: 11.5),
                      ),
                    ),
                  if (categoryCount > 1) ...[
                    const SizedBox(height: 8),
                    Wrap(
                      spacing: 6,
                      runSpacing: 4,
                      children: [
                        categoryChip(QuickPeerCategory.all,
                            'All (${savedPeers.length})'),
                        if (hasFav)
                          categoryChip(QuickPeerCategory.favorites, 'Favorites'),
                        if (hasRecent)
                          categoryChip(QuickPeerCategory.recent, 'Recent'),
                        if (hasAb)
                          categoryChip(
                              QuickPeerCategory.addressBook, 'Address Book'),
                      ],
                    ),
                  ],
                  const SizedBox(height: 8),
                  if (loadingPeers)
                    const Padding(
                      padding: EdgeInsets.symmetric(vertical: 12),
                      child: Center(
                        child: SizedBox(
                          width: 18,
                          height: 18,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        ),
                      ),
                    )
                  else if (filteredPeers.isEmpty)
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 10),
                      child: Text(
                        savedPeers.isEmpty
                            ? 'Enter a Peer ID above and press Enter to connect.'
                            : 'No matching saved devices. Press Connect to dial the ID directly.',
                        style: TextStyle(fontSize: 12, color: theme.hintColor),
                      ),
                    )
                  else
                    ConstrainedBox(
                      constraints: const BoxConstraints(maxHeight: 200),
                      child: SingleChildScrollView(
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            for (var i = 0; i < filteredPeers.length; i++) ...[
                              if (i > 0) const Divider(height: 1),
                              Builder(builder: (_) {
                                final peer = filteredPeers[i];
                                final isOpen = openKeys.contains(peer.id);
                                final title = peer.displayLabel;
                                final subtitle =
                                    title == peer.id ? null : peer.id;
                                return ListTile(
                                  dense: true,
                                  visualDensity: VisualDensity.compact,
                                  contentPadding: const EdgeInsets.symmetric(
                                      horizontal: 6),
                                  leading: Icon(
                                    peer.isFavorite
                                        ? Icons.star
                                        : _platformIcon(peer),
                                    size: 18,
                                    color: peer.isFavorite
                                        ? Colors.amber
                                        : theme.iconTheme.color
                                            ?.withOpacity(0.75),
                                  ),
                                  title: Text(
                                    title,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: const TextStyle(fontSize: 13),
                                  ),
                                  subtitle: subtitle == null
                                      ? null
                                      : Text(
                                          subtitle,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: const TextStyle(fontSize: 11),
                                        ),
                                  trailing: isOpen
                                      ? Container(
                                          padding: const EdgeInsets.symmetric(
                                              horizontal: 6, vertical: 2),
                                          decoration: BoxDecoration(
                                            color: MyTheme.accent
                                                .withOpacity(0.16),
                                            borderRadius:
                                                BorderRadius.circular(4),
                                          ),
                                          child: Text(
                                            'Open',
                                            style: TextStyle(
                                              fontSize: 10.5,
                                              fontWeight: FontWeight.w600,
                                              color: MyTheme.accent,
                                            ),
                                          ),
                                        )
                                      : Icon(
                                          Icons.arrow_forward,
                                          size: 15,
                                          color: theme.hintColor,
                                        ),
                                  onTap: () => connectPeer(peer.id),
                                );
                              }),
                            ],
                          ],
                        ),
                      ),
                    ),
                ],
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
      dialogClosed = true;
      _switcherDialogOpen = false;
      queryCtrl.dispose();
      queryFocus.dispose();
      widget.onEndLocalInput();
    }
  }
}
