import 'package:test/test.dart';
import 'privacy_guard_logic.dart';

void main() {
  group('peerPlatformSupportsPrivacyMode', () {
    test('allows Windows, macOS, and empty/unknown platform', () {
      expect(peerPlatformSupportsPrivacyMode('Windows'), isTrue);
      expect(peerPlatformSupportsPrivacyMode('Mac OS'), isTrue);
      expect(peerPlatformSupportsPrivacyMode('macOS'), isTrue);
      expect(peerPlatformSupportsPrivacyMode('darwin'), isTrue);
      expect(peerPlatformSupportsPrivacyMode(''), isTrue);
    });

    test('disallows Linux, Android, iOS', () {
      expect(peerPlatformSupportsPrivacyMode('Linux'), isFalse);
      expect(peerPlatformSupportsPrivacyMode('Android'), isFalse);
      expect(peerPlatformSupportsPrivacyMode('iOS'), isFalse);
    });
  });

  group('reducePrivacyAlertState', () {
    test('auto request -> succeeded clears warning and marks active', () {
      var s = PrivacyAlertState.initial;
      s = reducePrivacyAlertState(
        s,
        const PrivacyAlertEvent(
          type: PrivacyAlertEventType.requested,
          autoTriggered: true,
        ),
      );
      expect(s.awaitingConfirm, isTrue);
      expect(s.shouldShowBanner, isFalse);

      s = reducePrivacyAlertState(
        s,
        const PrivacyAlertEvent(
          type: PrivacyAlertEventType.succeeded,
          autoTriggered: true,
        ),
      );
      expect(s.isActive, isTrue);
      expect(s.awaitingConfirm, isFalse);
      expect(s.shouldShowBanner, isFalse);
      expect(s.hasWarningBadge, isFalse);
    });

    test('request -> timeout raises persistent failed alert', () {
      var s = reducePrivacyAlertState(
        PrivacyAlertState.initial,
        const PrivacyAlertEvent(
          type: PrivacyAlertEventType.requested,
          autoTriggered: true,
        ),
      );
      s = reducePrivacyAlertState(
        s,
        const PrivacyAlertEvent(type: PrivacyAlertEventType.timedOut),
      );
      expect(s.level, PrivacyAlertLevel.failed);
      expect(s.shouldShowBanner, isTrue);
      expect(s.hasWarningBadge, isTrue);
      expect(s.reason, contains('超时'));
    });

    test('timeout is ignored once succeeded', () {
      var s = reducePrivacyAlertState(
        PrivacyAlertState.initial,
        const PrivacyAlertEvent(type: PrivacyAlertEventType.succeeded),
      );
      s = reducePrivacyAlertState(
        s,
        const PrivacyAlertEvent(type: PrivacyAlertEventType.timedOut),
      );
      expect(s.isActive, isTrue);
      expect(s.isWarning, isFalse);
    });

    test('dismiss hides top banner but preserves capsule warning badge', () {
      var s = reducePrivacyAlertState(
        PrivacyAlertState.initial,
        const PrivacyAlertEvent(
          type: PrivacyAlertEventType.failed,
          reason: 'Peer denied',
        ),
      );
      expect(s.shouldShowBanner, isTrue);
      expect(s.hasWarningBadge, isTrue);
      expect(s.reason, contains('拒绝'));

      s = reducePrivacyAlertState(
        s,
        const PrivacyAlertEvent(type: PrivacyAlertEventType.dismissBanner),
      );
      expect(s.shouldShowBanner, isFalse);
      expect(s.hasWarningBadge, isTrue);

      s = reducePrivacyAlertState(
        s,
        const PrivacyAlertEvent(type: PrivacyAlertEventType.reopenBanner),
      );
      expect(s.shouldShowBanner, isTrue);
    });

    test('active -> unexpected peer exit raises persistent warning', () {
      var s = reducePrivacyAlertState(
        PrivacyAlertState.initial,
        const PrivacyAlertEvent(type: PrivacyAlertEventType.succeeded),
      );
      s = reducePrivacyAlertState(
        s,
        const PrivacyAlertEvent(
          type: PrivacyAlertEventType.exitedUnexpectedly,
          reason: 'Peer exit',
        ),
      );
      expect(s.level, PrivacyAlertLevel.exitedUnexpectedly);
      expect(s.shouldShowBanner, isTrue);
      expect(s.hasWarningBadge, isTrue);
      expect(s.reason, contains('主动退出'));

      // Retry succeeds -> clears alert completely
      s = reducePrivacyAlertState(
        s,
        const PrivacyAlertEvent(type: PrivacyAlertEventType.succeeded),
      );
      expect(s.isActive, isTrue);
      expect(s.shouldShowBanner, isFalse);
      expect(s.hasWarningBadge, isFalse);
    });

    test('clean user turn-off resets to initial without warning', () {
      var s = reducePrivacyAlertState(
        PrivacyAlertState.initial,
        const PrivacyAlertEvent(type: PrivacyAlertEventType.succeeded),
      );
      s = reducePrivacyAlertState(
        s,
        const PrivacyAlertEvent(type: PrivacyAlertEventType.turnedOffByUser),
      );
      expect(s.level, PrivacyAlertLevel.none);
      expect(s.isWarning, isFalse);
    });

    test('preserves specific server diagnostic messages', () {
      expect(
        formatPrivacyFailureReason(
            'Failed to find required file WindowInjection.dll'),
        'Failed to find required file WindowInjection.dll',
      );
      expect(
        formatPrivacyFailureReason(
            'no_need_privacy_mode_no_physical_displays_tip'),
        contains('无物理显示器'),
      );
    });

    test('parsePrivacyAlertRustEvent parses all statuses', () {
      expect(
        parsePrivacyAlertRustEvent({'status': 'requested', 'auto': 'true'})
            ?.type,
        PrivacyAlertEventType.requested,
      );
      expect(
        parsePrivacyAlertRustEvent({'status': 'succeeded', 'auto': 'true'})
            ?.autoTriggered,
        isTrue,
      );
      expect(
        parsePrivacyAlertRustEvent(
                {'status': 'failed', 'reason': 'Peer denied'})
            ?.reason,
        'Peer denied',
      );
      expect(
        parsePrivacyAlertRustEvent(
                {'status': 'exited_unexpectedly', 'reason': 'Turned off'})
            ?.type,
        PrivacyAlertEventType.exitedUnexpectedly,
      );
      expect(
        parsePrivacyAlertRustEvent({'status': 'off'})?.type,
        PrivacyAlertEventType.turnedOffByUser,
      );
      expect(parsePrivacyAlertRustEvent({'status': 'unknown'}), isNull);
    });
  });
}
