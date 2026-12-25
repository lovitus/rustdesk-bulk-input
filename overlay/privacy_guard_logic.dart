/// Pure-Dart state machine and helpers for per-device Privacy Mode + Auto-Lock
/// configuration and persistent failure/unexpected-exit alerts.
///
/// Kept free of Flutter / FFI imports so it can be unit-tested standalone with
/// `dart test`.

const String kOptionAutoPrivacyMode = 'auto-privacy-mode';
const String kOptionPeerLockAfterSessionEnd = 'lock-after-session-end';

/// Returns true if the remote host platform supports (or may support) privacy
/// mode. Unknown / empty platforms return true so pre-connected address-book
/// entries can be configured before first connect.
bool peerPlatformSupportsPrivacyMode(String platform) {
  final p = platform.trim().toLowerCase();
  if (p.isEmpty) return true;
  if (p.contains('win')) return true;
  if (p.contains('mac') || p.contains('darwin') || p.contains('osx')) {
    return true;
  }
  return false;
}

enum PrivacyAlertLevel {
  none,
  active,
  failed,
  exitedUnexpectedly,
}

enum PrivacyAlertEventType {
  requested,
  succeeded,
  failed,
  exitedUnexpectedly,
  turnedOffByUser,
  timedOut,
  dismissBanner,
  reopenBanner,
}

class PrivacyAlertEvent {
  final PrivacyAlertEventType type;
  final String reason;
  final bool autoTriggered;

  const PrivacyAlertEvent({
    required this.type,
    this.reason = '',
    this.autoTriggered = false,
  });
}

class PrivacyAlertState {
  final PrivacyAlertLevel level;
  final String reason;
  final bool awaitingConfirm;
  final bool dismissed;
  final bool autoRequested;

  const PrivacyAlertState({
    this.level = PrivacyAlertLevel.none,
    this.reason = '',
    this.awaitingConfirm = false,
    this.dismissed = false,
    this.autoRequested = false,
  });

  static const PrivacyAlertState initial = PrivacyAlertState();

  bool get isWarning =>
      level == PrivacyAlertLevel.failed ||
      level == PrivacyAlertLevel.exitedUnexpectedly;

  bool get shouldShowBanner => isWarning && !dismissed;

  /// Capsule warning indicator stays visible even after the top banner is
  /// dismissed, so the user retains passive awareness that the remote screen
  /// is NOT shielded until privacy mode succeeds or is cleanly turned off.
  bool get hasWarningBadge => isWarning;

  bool get isActive => level == PrivacyAlertLevel.active;

  PrivacyAlertState copyWith({
    PrivacyAlertLevel? level,
    String? reason,
    bool? awaitingConfirm,
    bool? dismissed,
    bool? autoRequested,
  }) {
    return PrivacyAlertState(
      level: level ?? this.level,
      reason: reason ?? this.reason,
      awaitingConfirm: awaitingConfirm ?? this.awaitingConfirm,
      dismissed: dismissed ?? this.dismissed,
      autoRequested: autoRequested ?? this.autoRequested,
    );
  }
}

/// Converts raw RustDesk backend privacy-mode error keys/messages into concise,
/// actionable user-facing explanations.
String formatPrivacyFailureReason(String raw) {
  final s = raw.trim();
  if (s.isEmpty || s.toLowerCase() == 'failed') {
    return '未能进入隐私屏（请确认被控端已运行服务并授予权限）';
  }
  if (s == 'no_need_privacy_mode_no_physical_displays_tip') {
    return '被控端无物理显示器（无头主机无需隐私屏）';
  }
  if (s == 'view_only') {
    return '当前为仅查看/无控制权限会话，无法开启隐私屏';
  }
  if (s == 'timeout') {
    return '等待隐私屏确认超时（远端画面可能仍处于可见状态）';
  }
  final lower = s.toLowerCase();
  if (lower == 'peer denied') {
    return '被控端拒绝了隐私屏（请检查主机安全设置中的“启用隐私模式”）';
  }
  if (lower == 'unsupported' || lower == 'not supported') {
    return '被控端不支持隐私屏（Linux/旧版本或未启用支持）';
  }
  if (lower == 'peer exit') {
    return '隐私屏已被被控端主动退出（远端屏幕当前可见！）';
  }
  if (lower == 'turned off') {
    return '隐私屏已意外关闭（可能是显示器热插拔或系统重置，远端屏幕当前可见！）';
  }
  return s;
}

/// Pure state transition reducer for per-session privacy mode alert status.
PrivacyAlertState reducePrivacyAlertState(
  PrivacyAlertState prev,
  PrivacyAlertEvent event,
) {
  switch (event.type) {
    case PrivacyAlertEventType.requested:
      return prev.copyWith(
        awaitingConfirm: true,
        dismissed: false,
        autoRequested: event.autoTriggered,
      );

    case PrivacyAlertEventType.succeeded:
      return PrivacyAlertState(
        level: PrivacyAlertLevel.active,
        reason: '',
        awaitingConfirm: false,
        dismissed: false,
        autoRequested: event.autoTriggered,
      );

    case PrivacyAlertEventType.failed:
      return PrivacyAlertState(
        level: PrivacyAlertLevel.failed,
        reason: formatPrivacyFailureReason(event.reason),
        awaitingConfirm: false,
        dismissed: false,
        autoRequested: event.autoTriggered || prev.autoRequested,
      );

    case PrivacyAlertEventType.exitedUnexpectedly:
      return PrivacyAlertState(
        level: PrivacyAlertLevel.exitedUnexpectedly,
        reason: formatPrivacyFailureReason(event.reason),
        awaitingConfirm: false,
        dismissed: false,
        autoRequested: prev.autoRequested,
      );

    case PrivacyAlertEventType.turnedOffByUser:
      return PrivacyAlertState.initial;

    case PrivacyAlertEventType.timedOut:
      if (!prev.awaitingConfirm) return prev;
      return PrivacyAlertState(
        level: PrivacyAlertLevel.failed,
        reason: formatPrivacyFailureReason('timeout'),
        awaitingConfirm: false,
        dismissed: false,
        autoRequested: prev.autoRequested,
      );

    case PrivacyAlertEventType.dismissBanner:
      if (!prev.isWarning) return prev;
      return prev.copyWith(dismissed: true);

    case PrivacyAlertEventType.reopenBanner:
      if (!prev.isWarning) return prev;
      return prev.copyWith(dismissed: false);
  }
}

/// Maps raw Rust `privacy_mode_alert` event map fields (`status`, `reason`,
/// `auto`) into a typed [PrivacyAlertEvent], or null for unrecognized status.
PrivacyAlertEvent? parsePrivacyAlertRustEvent(Map<String, dynamic> evt) {
  final status = (evt['status'] ?? '').toString().trim();
  final reason = (evt['reason'] ?? '').toString();
  final auto = (evt['auto'] ?? '').toString() == 'true';
  switch (status) {
    case 'requested':
      return PrivacyAlertEvent(
        type: PrivacyAlertEventType.requested,
        autoTriggered: auto,
      );
    case 'succeeded':
      return PrivacyAlertEvent(
        type: PrivacyAlertEventType.succeeded,
        autoTriggered: auto,
      );
    case 'failed':
      return PrivacyAlertEvent(
        type: PrivacyAlertEventType.failed,
        reason: reason,
        autoTriggered: auto,
      );
    case 'exited_unexpectedly':
      return PrivacyAlertEvent(
        type: PrivacyAlertEventType.exitedUnexpectedly,
        reason: reason,
        autoTriggered: auto,
      );
    case 'off':
      return const PrivacyAlertEvent(
        type: PrivacyAlertEventType.turnedOffByUser,
      );
    default:
      return null;
  }
}
