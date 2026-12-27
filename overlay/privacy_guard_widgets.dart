import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/common/shared_state.dart';
import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/models/model.dart';
import 'package:flutter_hbb/models/platform_model.dart';

import 'privacy_guard_logic.dart';

class PeerSecurityFlags {
  final bool autoPrivacy;
  final bool lockAfterEnd;

  const PeerSecurityFlags({
    this.autoPrivacy = false,
    this.lockAfterEnd = false,
  });

  PeerSecurityFlags copyWith({
    bool? autoPrivacy,
    bool? lockAfterEnd,
  }) {
    return PeerSecurityFlags(
      autoPrivacy: autoPrivacy ?? this.autoPrivacy,
      lockAfterEnd: lockAfterEnd ?? this.lockAfterEnd,
    );
  }
}

/// Per-peer cached store for device-list privacy & auto-lock checkboxes.
/// Reads/writes through RustDesk's existing `mainGetPeerOption` /
/// `mainSetPeerOption` FFI (bridged in `src/ui_interface.rs`, zero FFI schema
/// changes) and notifies visible peer cards immediately upon toggle.
class PeerSecurityPrefsStore extends ChangeNotifier {
  PeerSecurityPrefsStore._();

  static final PeerSecurityPrefsStore instance = PeerSecurityPrefsStore._();

  final Map<String, PeerSecurityFlags> _cache = <String, PeerSecurityFlags>{};
  final Set<String> _inFlight = <String>{};

  @visibleForTesting
  Future<String> Function(String id, String key)? getPeerOptionOverride;

  @visibleForTesting
  Future<void> Function(String id, String key, String value)?
      setPeerOptionOverride;

  PeerSecurityFlags? peek(String peerId) => _cache[peerId];

  void ensureLoaded(String peerId) {
    if (peerId.isEmpty ||
        _cache.containsKey(peerId) ||
        _inFlight.contains(peerId)) {
      return;
    }
    unawaited(load(peerId));
  }

  Future<String> _getOption(String id, String key) async {
    final override = getPeerOptionOverride;
    if (override != null) return override(id, key);
    return bind.mainGetPeerOption(id: id, key: key);
  }

  Future<void> _setOption(String id, String key, String value) async {
    final override = setPeerOptionOverride;
    if (override != null) {
      await override(id, key, value);
      return;
    }
    await bind.mainSetPeerOption(id: id, key: key, value: value);
  }

  Future<PeerSecurityFlags> load(String peerId) async {
    if (peerId.isEmpty) return const PeerSecurityFlags();
    _inFlight.add(peerId);
    try {
      final results = await Future.wait<String>([
        _getOption(peerId, kOptionAutoPrivacyMode),
        _getOption(peerId, kOptionPeerLockAfterSessionEnd),
      ]);
      final flags = PeerSecurityFlags(
        autoPrivacy: results[0] == 'Y',
        lockAfterEnd: results[1] == 'Y',
      );
      final prev = _cache[peerId];
      _cache[peerId] = flags;
      if (prev == null ||
          prev.autoPrivacy != flags.autoPrivacy ||
          prev.lockAfterEnd != flags.lockAfterEnd) {
        notifyListeners();
      }
      return flags;
    } catch (_) {
      return _cache[peerId] ?? const PeerSecurityFlags();
    } finally {
      _inFlight.remove(peerId);
    }
  }

  Future<bool> getAutoPrivacy(String peerId) async {
    final flags = await load(peerId);
    return flags.autoPrivacy;
  }

  Future<bool> getLockAfterEnd(String peerId) async {
    final flags = await load(peerId);
    return flags.lockAfterEnd;
  }

  Future<void> setAutoPrivacy(String peerId, bool enabled) async {
    await _setOption(peerId, kOptionAutoPrivacyMode, enabled ? 'Y' : 'N');
    final cur = _cache[peerId] ?? const PeerSecurityFlags();
    _cache[peerId] = cur.copyWith(autoPrivacy: enabled);
    notifyListeners();
  }

  Future<void> setLockAfterEnd(String peerId, bool enabled) async {
    await _setOption(
        peerId, kOptionPeerLockAfterSessionEnd, enabled ? 'Y' : '');
    final cur = _cache[peerId] ?? const PeerSecurityFlags();
    _cache[peerId] = cur.copyWith(lockAfterEnd: enabled);
    notifyListeners();
  }

  /// Drops cached flags for [peerId] (e.g. after a session closes where the
  /// user may have toggled lock-after-session-end in the in-session toolbar)
  /// so device-list badges reload fresh values.
  void invalidate(String peerId) {
    if (peerId.isEmpty) return;
    _cache.remove(peerId);
    unawaited(load(peerId));
  }

  @visibleForTesting
  void resetForTest() {
    _cache.clear();
    _inFlight.clear();
    getPeerOptionOverride = null;
    setPeerOptionOverride = null;
    notifyListeners();
  }
}

/// Compact indicator badges rendered on device-list cards so users can tell at
/// a glance which hosts have Auto Privacy Screen and/or Auto-Lock enabled (and
/// confirm headless hosts have neither enabled).
class PeerCardSecurityBadges extends StatefulWidget {
  final String peerId;
  final String platform;
  final bool onDark;

  const PeerCardSecurityBadges({
    Key? key,
    required this.peerId,
    required this.platform,
    this.onDark = false,
  }) : super(key: key);

  @override
  State<PeerCardSecurityBadges> createState() => _PeerCardSecurityBadgesState();
}

class _PeerCardSecurityBadgesState extends State<PeerCardSecurityBadges> {
  final PeerSecurityPrefsStore _store = PeerSecurityPrefsStore.instance;

  @override
  void initState() {
    super.initState();
    _store.addListener(_onChanged);
    _store.ensureLoaded(widget.peerId);
  }

  @override
  void didUpdateWidget(PeerCardSecurityBadges oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.peerId != widget.peerId) {
      _store.ensureLoaded(widget.peerId);
    }
  }

  @override
  void dispose() {
    _store.removeListener(_onChanged);
    super.dispose();
  }

  void _onChanged() {
    if (mounted) setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final flags = _store.peek(widget.peerId);
    if (flags == null) return const SizedBox.shrink();
    final showPrivacy =
        flags.autoPrivacy && peerPlatformSupportsPrivacyMode(widget.platform);
    final showLock = flags.lockAfterEnd;
    if (!showPrivacy && !showLock) return const SizedBox.shrink();

    final primary = Theme.of(context).colorScheme.primary;
    final iconColor = widget.onDark ? Colors.white : primary;
    final bgColor = widget.onDark
        ? Colors.black.withOpacity(0.42)
        : primary.withOpacity(0.12);

    Widget badge(IconData icon, String tip) {
      return Tooltip(
        message: tip,
        child: Container(
          padding: const EdgeInsets.all(2),
          decoration: BoxDecoration(
            color: bgColor,
            borderRadius: BorderRadius.circular(4),
          ),
          child: Icon(icon, size: 12, color: iconColor),
        ),
      );
    }

    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (showPrivacy)
          badge(Icons.visibility_off_outlined, '连接时自动开启隐私屏'),
        if (showPrivacy && showLock) const SizedBox(width: 3),
        if (showLock) badge(Icons.lock_outline, '断开后自动锁屏'),
      ],
    );
  }
}

/// Manages per-session privacy mode alert state + confirmation timeout
/// watchdogs across all open tabs/sessions.
class PrivacyAlertController extends ChangeNotifier {
  PrivacyAlertController._();

  static final PrivacyAlertController instance = PrivacyAlertController._();

  static const Duration defaultConfirmTimeout = Duration(seconds: 8);

  final Map<String, PrivacyAlertState> _states = <String, PrivacyAlertState>{};
  final Map<String, Timer> _timers = <String, Timer>{};

  @visibleForTesting
  Duration confirmTimeout = defaultConfirmTimeout;

  @visibleForTesting
  void Function(String msg)? toastOverride;

  PrivacyAlertState stateFor(String peerId) =>
      _states[peerId] ?? PrivacyAlertState.initial;

  bool hasWarningFor(String peerId) => stateFor(peerId).hasWarningBadge;

  bool hasAnyWarning([Iterable<String>? peerIds]) {
    if (peerIds == null) {
      return _states.values.any((s) => s.hasWarningBadge);
    }
    for (final id in peerIds) {
      if (hasWarningFor(id)) return true;
    }
    return false;
  }

  void _emitToast(String msg) {
    final override = toastOverride;
    if (override != null) {
      override(msg);
      return;
    }
    try {
      showToast(msg);
    } catch (_) {}
  }

  void _clearSharedPrivacyState(String peerId) {
    try {
      PrivacyModeState.find(peerId).value = '';
    } catch (_) {}
  }

  void _cancelTimer(String peerId) {
    _timers.remove(peerId)?.cancel();
  }

  void _armTimeout(String peerId) {
    _cancelTimer(peerId);
    _timers[peerId] = Timer(confirmTimeout, () {
      _timers.remove(peerId);
      applyEvent(
        peerId,
        const PrivacyAlertEvent(type: PrivacyAlertEventType.timedOut),
      );
    });
  }

  void applyEvent(String peerId, PrivacyAlertEvent event) {
    if (peerId.isEmpty) return;
    final prev = stateFor(peerId);
    final next = reducePrivacyAlertState(prev, event);
    _states[peerId] = next;

    switch (event.type) {
      case PrivacyAlertEventType.requested:
        // Avoid stale PeerConfig.privacy_mode from a previous session making
        // the toolbar claim privacy mode is ON before the server confirms.
        if (!prev.isActive) {
          _clearSharedPrivacyState(peerId);
        }
        _armTimeout(peerId);
        break;
      case PrivacyAlertEventType.succeeded:
        _cancelTimer(peerId);
        _emitToast('隐私屏已开启');
        break;
      case PrivacyAlertEventType.turnedOffByUser:
        _cancelTimer(peerId);
        _clearSharedPrivacyState(peerId);
        if (prev.isActive) {
          _emitToast('已退出隐私屏');
        }
        break;
      case PrivacyAlertEventType.failed:
      case PrivacyAlertEventType.exitedUnexpectedly:
      case PrivacyAlertEventType.timedOut:
        _cancelTimer(peerId);
        _clearSharedPrivacyState(peerId);
        break;
      case PrivacyAlertEventType.dismissBanner:
      case PrivacyAlertEventType.reopenBanner:
        break;
    }
    notifyListeners();
  }

  void handleRustEvent(String peerId, Map<String, dynamic> evt) {
    final parsed = parsePrivacyAlertRustEvent(evt);
    if (parsed == null) return;
    applyEvent(peerId, parsed);
  }

  void markManualRequest(String peerId) {
    applyEvent(
      peerId,
      const PrivacyAlertEvent(
        type: PrivacyAlertEventType.requested,
        autoTriggered: false,
      ),
    );
  }

  void dismissBanner(String peerId) {
    applyEvent(
      peerId,
      const PrivacyAlertEvent(type: PrivacyAlertEventType.dismissBanner),
    );
  }

  void reopenBanner(String peerId) {
    applyEvent(
      peerId,
      const PrivacyAlertEvent(type: PrivacyAlertEventType.reopenBanner),
    );
  }

  void clear(String peerId) {
    _cancelTimer(peerId);
    if (_states.remove(peerId) != null) {
      notifyListeners();
    }
  }

  @visibleForTesting
  void resetForTest() {
    for (final t in _timers.values) {
      t.cancel();
    }
    _timers.clear();
    _states.clear();
    confirmTimeout = defaultConfirmTimeout;
    toastOverride = null;
    notifyListeners();
  }
}

/// Sends a privacy-mode turn-on retry request for the given session using its
/// preferred Mode 1 implementation (falling back to empty key so the controlled
/// host selects its default implementation).
Future<void> triggerSessionPrivacyRetry(FFI ffi) async {
  final peerId = ffi.id;
  final pi = ffi.ffiModel.pi;
  PrivacyAlertController.instance.markManualRequest(peerId);

  final impls = pi.platformAdditions[kPlatformAdditionsSupportedPrivacyModeImpl]
      as List<dynamic>?;
  if (impls == null) {
    await bind.sessionToggleOption(
      sessionId: ffi.sessionId,
      value: 'privacy-mode',
    );
    return;
  }
  var implKey = '';
  if (impls.isNotEmpty && impls[0] is List && (impls[0] as List).isNotEmpty) {
    implKey = (impls[0] as List)[0].toString();
  }
  await bind.sessionTogglePrivacyMode(
    sessionId: ffi.sessionId,
    implKey: implKey,
    on: true,
  );
}

/// High-contrast persistent top alert bar displayed inside an active remote
/// session whenever requested privacy mode fails to activate, times out, or is
/// unexpectedly exited on the controlled host.
///
/// Does not auto-dismiss and does not block interaction with the remote canvas
/// outside the banner bounds.
class PrivacyModePersistentBanner extends StatefulWidget {
  final String peerId;
  final FFI? ffi;
  final Future<void> Function()? onRetryOverride;

  const PrivacyModePersistentBanner({
    Key? key,
    required this.peerId,
    this.ffi,
    this.onRetryOverride,
  }) : super(key: key);

  @override
  State<PrivacyModePersistentBanner> createState() =>
      _PrivacyModePersistentBannerState();
}

class _PrivacyModePersistentBannerState
    extends State<PrivacyModePersistentBanner> {
  final PrivacyAlertController _ctrl = PrivacyAlertController.instance;

  @override
  void initState() {
    super.initState();
    _ctrl.addListener(_rebuild);
  }

  @override
  void dispose() {
    _ctrl.removeListener(_rebuild);
    super.dispose();
  }

  void _rebuild() {
    if (mounted) setState(() {});
  }

  Future<void> _handleRetry() async {
    final override = widget.onRetryOverride;
    if (override != null) {
      await override();
      return;
    }
    final ffi = widget.ffi;
    if (ffi == null) return;
    try {
      await triggerSessionPrivacyRetry(ffi);
    } catch (e) {
      _ctrl.applyEvent(
        widget.peerId,
        PrivacyAlertEvent(
          type: PrivacyAlertEventType.failed,
          reason: e.toString(),
        ),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final state = _ctrl.stateFor(widget.peerId);
    if (!state.shouldShowBanner) return const SizedBox.shrink();

    final isUnexpectedExit =
        state.level == PrivacyAlertLevel.exitedUnexpectedly;
    final title =
        isUnexpectedExit ? '警告：隐私屏已意外退出（远端屏幕当前可见）' : '警告：隐私屏未生效（远端屏幕当前可见）';

    return Positioned(
      top: isDesktop ? 42 : 0,
      left: 10,
      right: 10,
      child: SafeArea(
        top: !isDesktop,
        bottom: false,
        child: Padding(
          padding: EdgeInsets.only(top: isDesktop ? 0 : 6),
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 680),
              child: Listener(
                behavior: HitTestBehavior.opaque,
                onPointerDown: (_) {},
                child: Material(
                  color: const Color(0xECB71C1C),
                  elevation: 6,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(10),
                    side: BorderSide(
                      color: Colors.redAccent.shade100,
                      width: 1.2,
                    ),
                  ),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 8,
                    ),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.center,
                      children: [
                        const Icon(
                          Icons.warning_amber_rounded,
                          color: Colors.amberAccent,
                          size: 22,
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                title,
                                style: const TextStyle(
                                  color: Colors.white,
                                  fontSize: 12.5,
                                  fontWeight: FontWeight.w700,
                                  height: 1.25,
                                ),
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                              ),
                              if (state.reason.isNotEmpty) ...[
                                const SizedBox(height: 2),
                                Text(
                                  state.reason,
                                  style: const TextStyle(
                                    color: Colors.white70,
                                    fontSize: 11.5,
                                    height: 1.25,
                                  ),
                                  maxLines: 3,
                                  overflow: TextOverflow.ellipsis,
                                ),
                              ],
                            ],
                          ),
                        ),
                        const SizedBox(width: 6),
                        TextButton(
                          onPressed: state.awaitingConfirm ? null : _handleRetry,
                          style: TextButton.styleFrom(
                            foregroundColor: Colors.white,
                            backgroundColor: Colors.white.withOpacity(0.18),
                            padding: const EdgeInsets.symmetric(
                              horizontal: 10,
                              vertical: 4,
                            ),
                            minimumSize: const Size(0, 30),
                            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(6),
                            ),
                          ),
                          child: Text(
                            state.awaitingConfirm ? '重试中…' : '重试',
                            style: const TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ),
                        const SizedBox(width: 4),
                        IconButton(
                          tooltip: '暂时收起横幅（悬浮条仍保留红点提醒）',
                          onPressed: () => _ctrl.dismissBanner(widget.peerId),
                          icon: const Icon(
                            Icons.close,
                            color: Colors.white70,
                            size: 18,
                          ),
                          padding: EdgeInsets.zero,
                          constraints: const BoxConstraints(
                            minWidth: 28,
                            minHeight: 28,
                          ),
                          visualDensity: VisualDensity.compact,
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
