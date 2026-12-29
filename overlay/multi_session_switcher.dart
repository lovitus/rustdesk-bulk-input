import 'dart:async';

import 'package:back_button_interceptor/back_button_interceptor.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/common/widgets/dialog.dart';
import 'package:flutter_hbb/common/widgets/overlay.dart';
import 'package:flutter_hbb/common/widgets/privacy_guard_widgets.dart';
import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/mobile/pages/remote_page.dart';
import 'package:flutter_hbb/models/model.dart';
import 'package:flutter_hbb/models/peer_model.dart';
import 'package:flutter_hbb/models/platform_model.dart';
import 'package:flutter_hbb/models/state_model.dart';
import 'package:get/get.dart';
import 'package:uuid/uuid.dart';

import 'bulk_input.dart';
import 'multi_session_logic.dart';

class ActiveRemoteSession {
  final SessionEntrySpec spec;
  final SessionID sessionId;
  final FFI ffi;
  final GlobalKey pageKey = GlobalKey();
  late final Widget page;

  ActiveRemoteSession({
    required this.spec,
    required this.sessionId,
    required this.ffi,
  }) {
    page = RemotePage(
      key: pageKey,
      id: spec.id,
      sessionId: sessionId,
      ffi: ffi,
      loginMethod: spec.loginMethod,
      password: spec.password,
      isSharedPassword: spec.isSharedPassword,
      forceRelay: spec.forceRelay,
    );
  }

  String get id => spec.id;

  bool get isConnected =>
      !ffi.closed &&
      ffi.ffiModel.pi.isSet.value &&
      !ffi.ffiModel.waitForFirstImage.value;

  String resolveLabel() {
    var alias = '';
    var hostname = '';
    var username = '';

    Peer? findIn(List<Peer> peers) {
      for (final p in peers) {
        if (normalizePeerId(p.id) == id) return p;
      }
      return null;
    }

    final peer = findIn(gFFI.recentPeersModel.peers) ??
        findIn(gFFI.favoritePeersModel.peers) ??
        findIn(gFFI.abModel.peersModel.peers) ??
        findIn(gFFI.lanPeersModel.peers) ??
        findIn(gFFI.groupModel.peersModel.peers);

    if (peer != null) {
      alias = peer.alias;
      hostname = peer.hostname;
      username = peer.username;
    }
    if (alias.isEmpty) {
      alias = bind.mainGetPeerOptionSync(id: id, key: 'alias');
    }
    final pi = ffi.ffiModel.pi;
    if (hostname.isEmpty && pi.hostname.isNotEmpty) {
      hostname = pi.hostname;
    }
    if (username.isEmpty && pi.username.isNotEmpty) {
      username = pi.username;
    }
    return formatSessionLabel(
      id: id,
      alias: alias,
      hostname: hostname,
      username: username,
    );
  }
}

/// Global mobile multi-session manager. Keeps multiple `RemotePage` sessions
/// mounted simultaneously so switching is instantaneous without reconnecting.
class MobileSessionManager extends ChangeNotifier {
  MobileSessionManager._();
  static final MobileSessionManager instance = MobileSessionManager._();

  final SessionDeckState _deck = SessionDeckState();
  final Map<String, ActiveRemoteSession> _byPeerId = {};
  final Map<SessionID, ActiveRemoteSession> _bySessionId = {};

  bool get hasSessions => _deck.isNotEmpty;
  int get count => _deck.length;
  bool get isMinimized => _deck.minimized;
  bool get hasForegroundSession => _deck.hasForegroundSession;
  int get activeIndex => _deck.activeIndex;

  List<ActiveRemoteSession> get sessions => _deck.entries
      .map((e) => _byPeerId[e.id])
      .whereType<ActiveRemoteSession>()
      .toList(growable: false);

  List<FFI> get activeFfis =>
      sessions.map((s) => s.ffi).toList(growable: false);

  ActiveRemoteSession? get activeSession {
    final id = _deck.activeId;
    return id == null ? null : _byPeerId[id];
  }

  bool containsPeer(String id) => _deck.containsId(id);

  bool containsSession(SessionID sessionId) =>
      _bySessionId.containsKey(sessionId);

  bool isForegroundSession(SessionID sessionId) {
    if (!hasForegroundSession) return false;
    return activeSession?.sessionId == sessionId;
  }

  /// Check whether a `OverlayDialogManager`'s BackButtonInterceptor should handle
  /// hardware Back presses right now. Prevents background session dialogs from
  /// hijacking Android Back on HomePage or on another foreground session.
  bool shouldInterceptBackForDialogManager(OverlayDialogManager manager) {
    for (final s in _bySessionId.values) {
      if (identical(s.ffi.dialogManager, manager)) {
        return hasForegroundSession && activeSession?.sessionId == s.sessionId;
      }
    }
    // Non-session dialog manager (e.g. gFFI on HomePage)
    return !hasForegroundSession;
  }

  /// Create a session-scoped `FFI` without triggering `ServerModel`'s mobile
  /// `enable-keyboard = N` reset or leaking its 500ms global poll timer.
  static FFI _createIsolatedSessionFfi(SessionID sessionId) {
    final prevIsTest = isTest;
    String? savedEnableKeyboard;
    if (isMobile) {
      savedEnableKeyboard = bind.mainGetOptionSync(key: kOptionEnableKeyboard);
    }
    isTest = true;
    late final FFI created;
    try {
      created = FFI(sessionId);
    } finally {
      isTest = prevIsTest;
      if (isMobile &&
          savedEnableKeyboard != null &&
          savedEnableKeyboard.isNotEmpty &&
          savedEnableKeyboard != 'N') {
        bind.mainSetOption(
            key: kOptionEnableKeyboard, value: savedEnableKeyboard);
      }
    }
    return created;
  }

  /// Open a remote desktop connection or switch to an already-open session.
  void openOrSwitchSession({
    required String id,
    String loginMethod = '',
    String? password,
    bool? isSharedPassword,
    bool? forceRelay,
  }) {
    final norm = normalizePeerId(id);
    if (norm.isEmpty) return;

    // Pop any pushed sub-routes (e.g. QR scanner, peer settings, or quick-connect dialog)
    // back to HomePage ("/") so the session deck overlay above HomePage is unobstructed.
    final navState = globalKey.currentState;
    if (navState != null && navState.canPop()) {
      navState.popUntil((route) => route.isFirst);
    }

    final prevActive = activeSession;
    final res = _deck.openOrSwitch(SessionEntrySpec(
      id: norm,
      loginMethod: loginMethod,
      password: password,
      isSharedPassword: isSharedPassword,
      forceRelay: forceRelay,
    ));

    if (res.action == OpenSessionAction.created) {
      final sid = const Uuid().v4obj();
      final ffi = _createIsolatedSessionFfi(sid);
      final active = ActiveRemoteSession(
        spec: res.entry,
        sessionId: sid,
        ffi: ffi,
      );
      _byPeerId[norm] = active;
      _bySessionId[sid] = active;
    }

    _onForegroundChanged(previous: prevActive, current: activeSession);
    notifyListeners();
  }

  void switchToIndex(int index) {
    final prev = activeSession;
    if (!_deck.switchToIndex(index)) return;
    _onForegroundChanged(previous: prev, current: activeSession);
    notifyListeners();
  }

  void switchToId(String id) {
    final prev = activeSession;
    if (!_deck.switchToId(id)) return;
    _onForegroundChanged(previous: prev, current: activeSession);
    notifyListeners();
  }

  void cycle(int delta) {
    final prev = activeSession;
    if (!_deck.cycle(delta)) return;
    _onForegroundChanged(previous: prev, current: activeSession);
    notifyListeners();
  }

  void switchToPreviousUsed() {
    final prev = activeSession;
    if (!_deck.switchToPreviousUsed()) return;
    _onForegroundChanged(previous: prev, current: activeSession);
    notifyListeners();
  }

  /// Minimize remote sessions and return to HomePage without disconnecting.
  void minimizeToHome() {
    if (!hasForegroundSession) return;
    final prev = activeSession;
    _deck.minimize();
    _onForegroundChanged(previous: prev, current: null);
    notifyListeners();
  }

  /// Restore minimized session view from HomePage.
  void restoreFromHome({String? id}) {
    final prev = activeSession;
    if (!_deck.restore(id: id)) return;
    _onForegroundChanged(previous: hasForegroundSession ? prev : null, current: activeSession);
    notifyListeners();
  }

  /// Close a specific session (by `sessionId`, `peerId`, or active session if omitted).
  /// Switches cleanly to the next open session, or returns to HomePage if none left.
  bool closeSession({SessionID? sessionId, String? id}) {
    String? targetPeerId = id;
    if ((targetPeerId == null || targetPeerId.isEmpty) && sessionId != null) {
      targetPeerId = _bySessionId[sessionId]?.id;
    }
    if (targetPeerId == null || targetPeerId.isEmpty) {
      // Only fall back to active session when sessionId wasn't pointing to a non-deck session
      if (sessionId != null && !_bySessionId.containsKey(sessionId)) {
        return false;
      }
      targetPeerId = _deck.activeId;
    }
    if (targetPeerId == null || !_deck.containsId(targetPeerId)) {
      return false;
    }

    final prevActive = activeSession;
    final removedSpec = _deck.removeById(targetPeerId);
    if (removedSpec == null) return false;

    final removed = _byPeerId.remove(removedSpec.id);
    if (removed != null) {
      _bySessionId.remove(removed.sessionId);
    }

    final nextActive = hasForegroundSession ? activeSession : null;
    _onForegroundChanged(previous: prevActive, current: nextActive);
    notifyListeners();
    return true;
  }

  /// Close all active sessions at once and return to HomePage.
  void closeAllSessions() {
    if (_deck.isEmpty) return;
    final prevActive = activeSession;
    _deck.clearAll();
    _byPeerId.clear();
    _bySessionId.clear();
    _onForegroundChanged(previous: prevActive, current: null);
    notifyListeners();
  }

  void _onForegroundChanged({
    required ActiveRemoteSession? previous,
    required ActiveRemoteSession? current,
  }) {
    if (previous != null && previous.sessionId != current?.sessionId) {
      // Unfocus / hide any soft keyboard owned by the previous session.
      FocusManager.instance.primaryFocus?.unfocus();
      previous.ffi.chatModel.hideChatWindowOverlay();
    }

    if (current != null) {
      stateGlobal.isInMainPage = false;
      bind.setCurSessionId(sessionId: current.sessionId);
      SystemChrome.setEnabledSystemUIMode(SystemUiMode.manual, overlays: []);
      if (isAndroid && !bulkInputActive) {
        gFFI.invokeMethod('enable_soft_keyboard', false);
      }
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!current.ffi.closed) {
          current.ffi.canvasModel.updateViewStyle();
        }
      });
    } else {
      // Returning to HomePage: MUST re-enable Android window soft keyboard and system bars!
      stateGlobal.isInMainPage = true;
      SystemChrome.setEnabledSystemUIMode(SystemUiMode.manual,
          overlays: SystemUiOverlay.values);
      if (isAndroid) {
        gFFI.invokeMethod('enable_soft_keyboard', true);
      }
    }
  }
}

/// Wraps the mobile `HomePage` so all live remote sessions stay mounted in a
/// stack above `HomePage` (hidden via `Offstage` when inactive or minimized),
/// and renders a floating quick-return bar on `HomePage` while sessions are minimized.
class MobileMultiSessionShell extends StatefulWidget {
  final Widget home;
  const MobileMultiSessionShell({Key? key, required this.home})
      : super(key: key);

  @override
  State<MobileMultiSessionShell> createState() =>
      _MobileMultiSessionShellState();
}

class _MobileMultiSessionShellState extends State<MobileMultiSessionShell> {
  static const String _backInterceptorName = 'mobile_multi_session_shell_back';
  final MobileSessionManager _mgr = MobileSessionManager.instance;

  @override
  void initState() {
    super.initState();
    _mgr.addListener(_onChanged);
    BackButtonInterceptor.add(_onHardwareBack,
        name: _backInterceptorName, zIndex: 1);
  }

  @override
  void dispose() {
    BackButtonInterceptor.removeByName(_backInterceptorName);
    _mgr.removeListener(_onChanged);
    super.dispose();
  }

  void _onChanged() {
    if (mounted) setState(() {});
  }

  bool _onHardwareBack(bool stopDefaultButtonEvent, RouteInfo info) {
    if (stopDefaultButtonEvent) return false;
    if (!_mgr.hasForegroundSession) return false;
    // Let top-level DialogRoutes (e.g. BulkInput dialog, Quick Switcher sheet, PopupMenu) pop naturally!
    final nav = globalKey.currentState;
    if (nav != null && nav.canPop()) {
      return false;
    }
    final cur = _mgr.activeSession;
    if (cur == null) return false;
    clientClose(cur.sessionId, cur.ffi);
    return true;
  }

  @override
  Widget build(BuildContext context) {
    final sessions = _mgr.sessions;
    final hasFg = _mgr.hasForegroundSession;
    final activeIdx = _mgr.activeIndex;

    return Stack(
      children: [
        // Keep HomePage offstage only when a remote session is in the foreground,
        // or keep it visible underneath when minimized / empty.
        Offstage(
          offstage: hasFg,
          child: widget.home,
        ),
        // Minimized active-sessions bar on HomePage for 1-tap return!
        if (!hasFg && sessions.isNotEmpty)
          Positioned(
            left: 12,
            right: 12,
            bottom: kBottomNavigationBarHeight + 12,
            child: _MinimizedSessionsBanner(manager: _mgr),
          ),
        // Mount all live sessions keyed by SessionID so state & video streams never reset.
        for (var i = 0; i < sessions.length; i++)
          Offstage(
            key: ValueKey(sessions[i].sessionId),
            offstage: !hasFg || i != activeIdx,
            child: TickerMode(
              enabled: hasFg && i == activeIdx,
              child: sessions[i].page,
            ),
          ),
      ],
    );
  }
}

class _MinimizedSessionsBanner extends StatelessWidget {
  final MobileSessionManager manager;
  const _MinimizedSessionsBanner({required this.manager});

  @override
  Widget build(BuildContext context) {
    final sessions = manager.sessions;
    return Material(
      elevation: 6,
      color: const Color(0xEE1E2430),
      borderRadius: BorderRadius.circular(14),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                const Icon(Icons.layers, color: Colors.lightBlueAccent, size: 18),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    'Active sessions (${sessions.length}) — tap to resume',
                    style: const TextStyle(
                      color: Colors.white,
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
                InkWell(
                  borderRadius: BorderRadius.circular(8),
                  onTap: manager.closeAllSessions,
                  child: const Padding(
                    padding: EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                    child: Text(
                      'Close all',
                      style: TextStyle(color: Colors.redAccent, fontSize: 12),
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 6),
            SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: Row(
                children: [
                  for (final s in sessions)
                    Padding(
                      padding: const EdgeInsets.only(right: 6),
                      child: InputChip(
                        visualDensity: VisualDensity.compact,
                        backgroundColor: const Color(0xFF2C3545),
                        avatar: Icon(
                          Icons.circle,
                          size: 9,
                          color: s.isConnected
                              ? Colors.greenAccent
                              : Colors.amberAccent,
                        ),
                        label: Text(
                          s.resolveLabel(),
                          style: const TextStyle(
                              color: Colors.white, fontSize: 12),
                        ),
                        onPressed: () => manager.restoreFromHome(id: s.id),
                        deleteIconColor: Colors.white70,
                        onDeleted: () =>
                            manager.closeSession(sessionId: s.sessionId),
                      ),
                    ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Stateful drop-in replacement for upstream `BlockableOverlay` modeled on
/// Flutter's `_WrappingOverlay`. Keeps the exact single-`Overlay` structure and
/// tight sizing of `BlockableOverlay` while calling `markNeedsBuild()` on the
/// underlying `OverlayEntry` in `didUpdateWidget`, so `RemotePage.setState` and
/// `_ffi.ffiModel` updates always rebuild `Scaffold` / `BottomAppBar` /
/// `GestureHelp` / `FloatingActionButton`.
class SessionBlockableOverlay extends StatefulWidget {
  final BlockableOverlayState state;
  final Widget underlying;
  final List<OverlayEntry>? upperLayer;
  final WidgetBuilder? upperLayerBuilder;

  const SessionBlockableOverlay({
    Key? key,
    required this.state,
    required this.underlying,
    this.upperLayer,
    this.upperLayerBuilder,
  }) : super(key: key);

  @override
  State<SessionBlockableOverlay> createState() =>
      _SessionBlockableOverlayState();
}

class _SessionBlockableOverlayState extends State<SessionBlockableOverlay> {
  late final OverlayEntry _underlyingEntry = OverlayEntry(
    canSizeOverlay: true,
    builder: (_) => widget.underlying,
  );

  late final OverlayEntry _middleBlockEntry = OverlayEntry(
    builder: (_) => Obx(
      () => Listener(
        onPointerDown: (_) {
          widget.state.onMiddleBlockedClick?.call();
        },
        child: Container(
          color: widget.state.middleBlocked.value ? Colors.transparent : null,
        ),
      ),
    ),
  );

  late final OverlayEntry? _upperLayerEntry = widget.upperLayerBuilder == null
      ? null
      : OverlayEntry(
          builder: (ctx) =>
              widget.upperLayerBuilder?.call(ctx) ?? const SizedBox.shrink(),
        );

  late final List<OverlayEntry> _initialEntries = [
    _underlyingEntry,
    _middleBlockEntry,
    if (_upperLayerEntry != null) _upperLayerEntry!,
    if (widget.upperLayer != null) ...widget.upperLayer!,
  ];

  @override
  void didUpdateWidget(SessionBlockableOverlay oldWidget) {
    super.didUpdateWidget(oldWidget);
    _underlyingEntry.markNeedsBuild();
    _upperLayerEntry?.markNeedsBuild();
  }

  void _disposeEntry(OverlayEntry entry) {
    if (entry.mounted) {
      entry.remove();
    }
    entry.dispose();
  }

  @override
  void dispose() {
    _disposeEntry(_underlyingEntry);
    _disposeEntry(_middleBlockEntry);
    if (_upperLayerEntry != null) {
      _disposeEntry(_upperLayerEntry!);
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Overlay(
      key: widget.state.key,
      initialEntries: _initialEntries,
    );
  }
}

/// Draggable floating capsule inside `RemotePage` for:
/// - Seeing active session label & total session count (`1/3`)
/// - Swiping left/right on the capsule (or tapping `<` / `>` / quick-swap) to switch instantly
/// - Tapping the capsule to open the full Session Switcher & Quick Connect sheet (Recent / Favorites / Address Book / Direct ID / Minimize to Home)
class SessionSwitcherCapsule extends StatefulWidget {
  final FFI ffi;
  final Size? viewportSize;
  final VoidCallback onAcquireKeyboard;

  const SessionSwitcherCapsule({
    Key? key,
    required this.ffi,
    this.viewportSize,
    required this.onAcquireKeyboard,
  }) : super(key: key);

  @override
  State<SessionSwitcherCapsule> createState() => _SessionSwitcherCapsuleState();
}

class _SessionSwitcherCapsuleState extends State<SessionSwitcherCapsule> {
  static const double _edgeMargin = 4.0;
  static const double _dragSlop = 6.0;
  static const double _edgeZoneW = 50.0;
  static final ValueNotifier<Offset?> _sharedPos = ValueNotifier<Offset?>(null);
  final MobileSessionManager _mgr = MobileSessionManager.instance;

  int? _activePointer;
  Offset? _downGlobal;
  Offset? _lastGlobal;
  bool _dragging = false;
  int _pressedZone = 0; // 0: none, -1: prev, 1: center/sheet, 2: next

  @override
  void initState() {
    super.initState();
    _mgr.addListener(_rebuild);
    _sharedPos.addListener(_rebuild);
    PrivacyAlertController.instance.addListener(_rebuild);
  }

  @override
  void dispose() {
    _mgr.removeListener(_rebuild);
    _sharedPos.removeListener(_rebuild);
    PrivacyAlertController.instance.removeListener(_rebuild);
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
    final size = widget.viewportSize ?? MediaQuery.of(context).size;
    final count = _mgr.count;
    final idx = _mgr.activeIndex;
    final cur = _mgr.activeSession;
    final hasMulti = count > 1;
    final capsuleW = hasMulti ? 164.0 : 132.0;
    final capsuleH = hasMulti ? 38.0 : 36.0;
    final radius = capsuleH / 2;

    final maxX =
        (size.width - capsuleW - _edgeMargin).clamp(_edgeMargin, double.infinity);
    final maxY =
        (size.height - capsuleH - _edgeMargin).clamp(_edgeMargin, double.infinity);
    final defaultPos =
        Offset((size.width - capsuleW - 10.0).clamp(_edgeMargin, maxX), 8.0);
    final rawPos = _sharedPos.value ?? defaultPos;
    final p = Offset(
      rawPos.dx.clamp(_edgeMargin, maxX),
      rawPos.dy.clamp(_edgeMargin, maxY),
    );

    final label = cur?.resolveLabel() ?? widget.ffi.id;
    final hasPrivacyWarn =
        PrivacyAlertController.instance.hasWarningFor(widget.ffi.id) ||
            PrivacyAlertController.instance
                .hasAnyWarning(_mgr.sessions.map((s) => s.id));
    final active = _pressedZone != 0 || _dragging;
    final iconAlpha = active ? 0.95 : 0.74;
    final textAlpha = active ? 0.95 : 0.78;
    const textShadow = [Shadow(color: Colors.black54, blurRadius: 2)];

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
          final dx = e.localPosition.dx;
          final zone = !hasMulti
              ? 1
              : (dx < _edgeZoneW
                  ? -1
                  : (dx >= capsuleW - _edgeZoneW ? 2 : 1));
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
              _openSwitcherSheet(context, focusNew: true);
            } else if (zone == -1) {
              _mgr.cycle(-1);
            } else if (zone == 2) {
              _mgr.cycle(1);
            } else {
              _openSwitcherSheet(context);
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
              ? const Color(0xFF7F1D1D).withOpacity(active ? 0.78 : 0.56)
              : Colors.black.withOpacity(active ? 0.52 : 0.26),
          elevation: 0,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(radius),
            side: BorderSide(
              color: hasPrivacyWarn
                  ? Colors.redAccent.shade100
                  : Colors.white.withOpacity(active ? 0.45 : 0.24),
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
                // Background layer: full-width hostname (+ compact session index)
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
                                '${idx + 1}/$count',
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
                // Foreground layer: overlaid interactive icons / wide 50px edge zones
                IgnorePointer(
                  child: hasMulti
                      ? Row(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            _edgeSwitchZone(
                              icon: Icons.chevron_left,
                              isLeft: true,
                              pressed: !_dragging && _pressedZone == -1,
                              iconAlpha: iconAlpha,
                              shadows: textShadow,
                            ),
                            Expanded(
                              child: ColoredBox(
                                color: (!_dragging && _pressedZone == 1)
                                    ? Colors.white.withOpacity(0.14)
                                    : Colors.transparent,
                              ),
                            ),
                            _edgeSwitchZone(
                              icon: Icons.chevron_right,
                              isLeft: false,
                              pressed: !_dragging && _pressedZone == 2,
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
    );
  }

  Widget _edgeSwitchZone({
    required IconData icon,
    required bool isLeft,
    required bool pressed,
    required double iconAlpha,
    required List<Shadow> shadows,
  }) {
    return SizedBox(
      width: _edgeZoneW,
      child: ColoredBox(
        color: pressed ? Colors.white.withOpacity(0.18) : Colors.transparent,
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

  Future<void> _openSwitcherSheet(BuildContext context,
      {bool focusNew = false}) async {
    if (bulkInputActive) return;
    final navigator = Navigator.of(context, rootNavigator: true);

    // Trigger peer list refreshes so Recent / Favorites / LAN are populated.
    bind.mainLoadRecentPeers();
    bind.mainLoadFavPeers();
    bind.mainLoadLanPeers();

    bulkInputActive = true;
    try {
      widget.onAcquireKeyboard();
      if (isAndroid) {
        try {
          await gFFI.invokeMethod('enable_soft_keyboard', true);
        } catch (_) {}
        unawaited(
          SystemChrome.setEnabledSystemUIMode(
            SystemUiMode.manual,
            overlays: SystemUiOverlay.values,
          ).catchError((_) {}),
        );
      }
      if (!mounted || !navigator.mounted) return;
      await showModalBottomSheet<void>(
        context: navigator.context,
        isScrollControlled: true,
        backgroundColor: const Color(0xFF1A1F29),
        shape: const RoundedRectangleBorder(
          borderRadius: BorderRadius.vertical(top: Radius.circular(18)),
        ),
        builder: (sheetCtx) => _SessionSwitcherSheet(
          initialFocusIdField: focusNew,
        ),
      );
    } finally {
      FocusManager.instance.primaryFocus?.unfocus();
      try {
        await SystemChannels.textInput.invokeMethod<void>('TextInput.hide');
      } catch (_) {}
      final returnToRemote = _mgr.hasForegroundSession && isAndroid;
      if (returnToRemote) {
        try {
          await gFFI.invokeMethod('enable_soft_keyboard', false);
        } catch (_) {}
      }
      bulkInputActive = false;
      if (returnToRemote) {
        unawaited(
          SystemChrome.setEnabledSystemUIMode(SystemUiMode.manual, overlays: [])
              .catchError((_) {}),
        );
      }
    }
  }
}

class _SessionSwitcherSheet extends StatefulWidget {
  final bool initialFocusIdField;
  const _SessionSwitcherSheet({this.initialFocusIdField = false});

  @override
  State<_SessionSwitcherSheet> createState() => _SessionSwitcherSheetState();
}

class _SessionSwitcherSheetState extends State<_SessionSwitcherSheet> {
  final MobileSessionManager _mgr = MobileSessionManager.instance;
  final TextEditingController _idCtrl = TextEditingController();
  final FocusNode _idFocus = FocusNode();
  Timer? _initialFocusTimer;
  int _peerSourceTab = 0; // 0: Recent, 1: Favorites, 2: AddressBook, 3: LAN
  String _filter = '';

  @override
  void initState() {
    super.initState();
    _mgr.addListener(_onUpdate);
    PrivacyAlertController.instance.addListener(_onUpdate);
    gFFI.recentPeersModel.addListener(_onUpdate);
    gFFI.favoritePeersModel.addListener(_onUpdate);
    gFFI.abModel.peersModel.addListener(_onUpdate);
    gFFI.lanPeersModel.addListener(_onUpdate);
    _idCtrl.addListener(() {
      if (mounted) setState(() => _filter = _idCtrl.text.trim().toLowerCase());
    });
    if (widget.initialFocusIdField) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        if (isAndroid) {
          // Wait for bottom-sheet entrance + Android relayoutWindow() from
          // clearFlags(FLAG_ALT_FOCUSABLE_IM) so IMMS does not collapse IME.
          _initialFocusTimer = Timer(const Duration(milliseconds: 220), () {
            _initialFocusTimer = null;
            if (mounted) _idFocus.requestFocus();
          });
        } else {
          _idFocus.requestFocus();
        }
      });
    }
  }

  @override
  void dispose() {
    _initialFocusTimer?.cancel();
    _initialFocusTimer = null;
    _mgr.removeListener(_onUpdate);
    PrivacyAlertController.instance.removeListener(_onUpdate);
    gFFI.recentPeersModel.removeListener(_onUpdate);
    gFFI.favoritePeersModel.removeListener(_onUpdate);
    gFFI.abModel.peersModel.removeListener(_onUpdate);
    gFFI.lanPeersModel.removeListener(_onUpdate);
    _idCtrl.dispose();
    _idFocus.dispose();
    super.dispose();
  }

  void _onUpdate() {
    if (mounted) setState(() {});
  }

  List<Peer> _currentPeers() {
    List<Peer> raw;
    switch (_peerSourceTab) {
      case 1:
        raw = gFFI.favoritePeersModel.peers;
        break;
      case 2:
        raw = gFFI.abModel.peersModel.peers;
        break;
      case 3:
        raw = gFFI.lanPeersModel.peers;
        break;
      case 0:
      default:
        raw = gFFI.recentPeersModel.peers;
        break;
    }
    if (_filter.isEmpty) return raw;
    final cleanFilter = _filter.replaceAll(' ', '');
    return raw.where((p) {
      return p.id.toLowerCase().contains(cleanFilter) ||
          p.alias.toLowerCase().contains(_filter) ||
          p.hostname.toLowerCase().contains(_filter) ||
          p.username.toLowerCase().contains(_filter);
    }).toList(growable: false);
  }

  Future<void> _connectById(String rawId) async {
    final clean = normalizePeerId(rawId);
    if (clean.isEmpty) return;
    Navigator.of(context).pop();
    final handled = await bind.mainHandleRelayId(id: clean);
    final forceRelay = handled != clean;
    _mgr.openOrSwitchSession(id: handled, forceRelay: forceRelay);
  }

  Future<void> _connectPeer(Peer peer) async {
    final clean = normalizePeerId(peer.id);
    if (clean.isEmpty) return;
    String? password;
    bool isSharedPassword = false;
    if (_peerSourceTab == 2 && !gFFI.abModel.current.isPersonal()) {
      if (peer.password.isNotEmpty) {
        password = peer.password;
        isSharedPassword = true;
      } else {
        final abPwd = gFFI.abModel.getdefaultSharedPassword();
        if (abPwd != null && abPwd.isNotEmpty) {
          password = abPwd;
          isSharedPassword = true;
        }
      }
    }
    Navigator.of(context).pop();
    final handled = await bind.mainHandleRelayId(id: clean);
    final forceRelay = handled != clean || peer.forceAlwaysRelay;
    _mgr.openOrSwitchSession(
      id: handled,
      password: password,
      isSharedPassword: isSharedPassword,
      forceRelay: forceRelay,
    );
  }

  @override
  Widget build(BuildContext context) {
    final sessions = _mgr.sessions;
    final activeId = _mgr.activeSession?.id;
    final peers = _currentPeers();
    final bottomInset = MediaQuery.of(context).viewInsets.bottom;
    final maxHeight = MediaQuery.of(context).size.height * 0.82;

    return Padding(
      padding: EdgeInsets.only(bottom: bottomInset),
      child: ConstrainedBox(
        constraints: BoxConstraints(maxHeight: maxHeight),
        child: SafeArea(
          top: false,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              // Drag handle + header actions
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 10, 12, 4),
                child: Row(
                  children: [
                    const Icon(Icons.layers, color: Colors.lightBlueAccent, size: 20),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        'Sessions (${sessions.length})',
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 16,
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                    ),
                    if (sessions.length > 1)
                      TextButton.icon(
                        onPressed: () {
                          Navigator.of(context).pop();
                          _mgr.switchToPreviousUsed();
                        },
                        icon: const Icon(Icons.swap_horiz, size: 16),
                        label: const Text('Last used'),
                      ),
                    TextButton.icon(
                      onPressed: () {
                        Navigator.of(context).pop();
                        _mgr.minimizeToHome();
                      },
                      icon: const Icon(Icons.home_outlined, size: 16),
                      label: const Text('Home'),
                    ),
                  ],
                ),
              ),
              // Active sessions horizontal strip
              if (sessions.isNotEmpty)
                SizedBox(
                  height: 54,
                  child: ListView.separated(
                    padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 4),
                    scrollDirection: Axis.horizontal,
                    itemCount: sessions.length,
                    separatorBuilder: (_, __) => const SizedBox(width: 8),
                    itemBuilder: (ctx, i) {
                      final s = sessions[i];
                      final selected = s.id == activeId;
                      final hasWarn =
                          PrivacyAlertController.instance.hasWarningFor(s.id);
                      return ChoiceChip(
                        selected: selected,
                        selectedColor: hasWarn
                            ? const Color(0xFFD32F2F).withOpacity(0.50)
                            : Colors.blueAccent.withOpacity(0.35),
                        backgroundColor: hasWarn
                            ? const Color(0xFF5F1616)
                            : const Color(0xFF283040),
                        side: BorderSide(
                          color: hasWarn
                              ? Colors.redAccent.shade100
                              : (selected
                                  ? Colors.lightBlueAccent
                                  : Colors.white24),
                        ),
                        label: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            if (hasWarn)
                              const Icon(
                                Icons.warning_amber_rounded,
                                size: 14,
                                color: Colors.amberAccent,
                              )
                            else
                              Icon(
                                Icons.circle,
                                size: 9,
                                color: s.isConnected
                                    ? Colors.greenAccent
                                    : Colors.amberAccent,
                              ),
                            const SizedBox(width: 6),
                            Text(
                              s.resolveLabel(),
                              style: const TextStyle(
                                color: Colors.white,
                                fontSize: 13,
                              ),
                            ),
                            const SizedBox(width: 6),
                            GestureDetector(
                              onTap: () {
                                final lastOne = _mgr.count <= 1;
                                _mgr.closeSession(sessionId: s.sessionId);
                                if (lastOne && Navigator.of(context).canPop()) {
                                  Navigator.of(context).pop();
                                }
                              },
                              child: const Icon(
                                Icons.close,
                                size: 16,
                                color: Colors.white70,
                              ),
                            ),
                          ],
                        ),
                        onSelected: (_) {
                          Navigator.of(context).pop();
                          if (hasWarn) {
                            PrivacyAlertController.instance.reopenBanner(s.id);
                          }
                          _mgr.switchToIndex(i);
                        },
                      );
                    },
                  ),
                ),
              const Divider(color: Colors.white12, height: 12),
              // Quick ID input / search bar
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 4),
                child: Row(
                  children: [
                    Expanded(
                      child: TextField(
                        controller: _idCtrl,
                        focusNode: _idFocus,
                        style: const TextStyle(color: Colors.white, fontSize: 14),
                        textInputAction: TextInputAction.go,
                        onSubmitted: _connectById,
                        decoration: InputDecoration(
                          isDense: true,
                          filled: true,
                          fillColor: const Color(0xFF252C3B),
                          hintText: 'Enter Remote ID or filter peers...',
                          hintStyle: const TextStyle(color: Colors.white54),
                          prefixIcon: const Icon(Icons.search,
                              color: Colors.white60, size: 18),
                          suffixIcon: _idCtrl.text.isEmpty
                              ? null
                              : IconButton(
                                  icon: const Icon(Icons.clear,
                                      color: Colors.white60, size: 16),
                                  onPressed: _idCtrl.clear,
                                ),
                          border: OutlineInputBorder(
                            borderRadius: BorderRadius.circular(10),
                            borderSide: BorderSide.none,
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    ElevatedButton(
                      onPressed: normalizePeerId(_idCtrl.text).isEmpty
                          ? null
                          : () => _connectById(_idCtrl.text),
                      child: const Text('Connect'),
                    ),
                  ],
                ),
              ),
              // Source tabs: Recent / Favorites / Address Book / LAN
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 4),
                child: SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  child: Row(
                    children: [
                      _sourceChip(0, Icons.history, 'Recent'),
                      const SizedBox(width: 6),
                      _sourceChip(1, Icons.star_border, 'Favorites'),
                      const SizedBox(width: 6),
                      _sourceChip(2, Icons.contacts_outlined, 'Address Book'),
                      const SizedBox(width: 6),
                      _sourceChip(3, Icons.lan_outlined, 'LAN'),
                    ],
                  ),
                ),
              ),
              // Peer list
              Flexible(
                child: peers.isEmpty
                    ? Padding(
                        padding: const EdgeInsets.all(24),
                        child: Center(
                          child: Text(
                            _filter.isEmpty
                                ? 'No peers in this list yet'
                                : 'No matching peers — tap Connect to dial ID directly',
                            style: const TextStyle(
                                color: Colors.white54, fontSize: 13),
                            textAlign: TextAlign.center,
                          ),
                        ),
                      )
                    : ListView.builder(
                        shrinkWrap: true,
                        padding: const EdgeInsets.fromLTRB(10, 0, 10, 12),
                        itemCount: peers.length,
                        itemBuilder: (ctx, i) {
                          final p = peers[i];
                          final normId = normalizePeerId(p.id);
                          final alreadyOpen = _mgr.containsPeer(normId);
                          final title = formatSessionLabel(
                            id: p.id,
                            alias: p.alias,
                            hostname: p.hostname,
                            username: p.username,
                          );
                          final subtitleParts = <String>[
                            if (title != p.id) p.id,
                            if (p.hostname.isNotEmpty && title != p.hostname)
                              p.hostname,
                            if (p.platform.isNotEmpty) p.platform,
                          ];
                          return ListTile(
                            dense: true,
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(10),
                            ),
                            leading: Icon(
                              Icons.circle,
                              size: 10,
                              color: alreadyOpen
                                  ? Colors.lightBlueAccent
                                  : (p.online
                                      ? Colors.greenAccent
                                      : Colors.white38),
                            ),
                            title: Text(
                              title,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                color: Colors.white,
                                fontWeight: FontWeight.w500,
                              ),
                            ),
                            subtitle: subtitleParts.isEmpty
                                ? null
                                : Text(
                                    subtitleParts.join(' · '),
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: const TextStyle(
                                        color: Colors.white54, fontSize: 12),
                                  ),
                            trailing: Container(
                              padding: const EdgeInsets.symmetric(
                                  horizontal: 8, vertical: 4),
                              decoration: BoxDecoration(
                                color: alreadyOpen
                                    ? Colors.blueAccent.withOpacity(0.25)
                                    : Colors.white10,
                                borderRadius: BorderRadius.circular(8),
                              ),
                              child: Text(
                                alreadyOpen ? 'Switch' : 'Connect',
                                style: TextStyle(
                                  color: alreadyOpen
                                      ? Colors.lightBlueAccent
                                      : Colors.white70,
                                  fontSize: 12,
                                ),
                              ),
                            ),
                            onTap: () => _connectPeer(p),
                          );
                        },
                      ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _sourceChip(int index, IconData icon, String label) {
    final selected = _peerSourceTab == index;
    return ChoiceChip(
      visualDensity: VisualDensity.compact,
      selected: selected,
      selectedColor: Colors.blueAccent.withOpacity(0.35),
      backgroundColor: const Color(0xFF252C3B),
      label: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon,
              size: 14,
              color: selected ? Colors.lightBlueAccent : Colors.white70),
          const SizedBox(width: 4),
          Text(
            label,
            style: TextStyle(
              color: selected ? Colors.white : Colors.white70,
              fontSize: 12,
            ),
          ),
        ],
      ),
      onSelected: (_) => setState(() => _peerSourceTab = index),
    );
  }
}
