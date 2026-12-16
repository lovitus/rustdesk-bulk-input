import 'package:test/test.dart';
import 'multi_session_logic.dart';

void main() {
  test('normalizePeerId strips spaces and formatting', () {
    expect(normalizePeerId(' 123 456 789 '), '123456789');
    expect(normalizePeerId('peer_01'), 'peer_01');
  });

  test('formatSessionLabel prefers alias > hostname > username > id', () {
    expect(
      formatSessionLabel(
          id: '100', alias: 'Prod DB', hostname: 'db01', username: 'root'),
      'Prod DB',
    );
    expect(
      formatSessionLabel(id: '100', hostname: 'db01', username: 'root'),
      'db01',
    );
    expect(
      formatSessionLabel(id: '100', username: 'root'),
      'root (100)',
    );
    expect(formatSessionLabel(id: '100'), '100');
  });

  test('openOrSwitch deduplicates existing peer ID and un-minimizes', () {
    final deck = SessionDeckState();
    final r1 = deck.openOrSwitch(const SessionEntrySpec(id: '111 222'));
    expect(r1.action, OpenSessionAction.created);
    expect(deck.length, 1);
    expect(deck.activeId, '111222');
    expect(deck.hasForegroundSession, isTrue);

    final r2 = deck.openOrSwitch(const SessionEntrySpec(id: '333 444'));
    expect(r2.action, OpenSessionAction.created);
    expect(deck.length, 2);
    expect(deck.activeId, '333444');

    deck.minimize();
    expect(deck.minimized, isTrue);
    expect(deck.hasForegroundSession, isFalse);

    // Re-connecting to 111222 switches to index 0 and restores foreground
    final r3 = deck.openOrSwitch(const SessionEntrySpec(id: '111222'));
    expect(r3.action, OpenSessionAction.switched);
    expect(r3.activeIndex, 0);
    expect(deck.length, 2);
    expect(deck.activeId, '111222');
    expect(deck.hasForegroundSession, isTrue);
  });

  test('cycle and MRU quick-toggle work across 3 sessions', () {
    final deck = SessionDeckState();
    deck.openOrSwitch(const SessionEntrySpec(id: 'A'));
    deck.openOrSwitch(const SessionEntrySpec(id: 'B'));
    deck.openOrSwitch(const SessionEntrySpec(id: 'C'));
    expect(deck.activeId, 'C');

    // Toggle back to B (previous MRU)
    expect(deck.switchToPreviousUsed(), isTrue);
    expect(deck.activeId, 'B');
    // Toggle again goes back to C
    expect(deck.switchToPreviousUsed(), isTrue);
    expect(deck.activeId, 'C');

    // Cycle next wraps C -> A -> B
    expect(deck.cycle(1), isTrue);
    expect(deck.activeId, 'A');
    expect(deck.cycle(-1), isTrue);
    expect(deck.activeId, 'C');
  });

  test('removeById selects MRU when closing active and adjusts index for background', () {
    final deck = SessionDeckState();
    deck.openOrSwitch(const SessionEntrySpec(id: 'A'));
    deck.openOrSwitch(const SessionEntrySpec(id: 'B'));
    deck.openOrSwitch(const SessionEntrySpec(id: 'C'));
    // Switch to A so MRU order is A, C, B
    deck.switchToId('A');
    expect(deck.activeId, 'A');

    // Remove active A -> should activate MRU C
    final removedA = deck.removeById();
    expect(removedA?.id, 'A');
    expect(deck.length, 2);
    expect(deck.activeId, 'C');

    // Remove background B (before C in list) -> active stays C (now index 0)
    final removedB = deck.removeById('B');
    expect(removedB?.id, 'B');
    expect(deck.length, 1);
    expect(deck.activeIndex, 0);
    expect(deck.activeId, 'C');

    // Remove last session -> empty
    deck.removeById('C');
    expect(deck.isEmpty, isTrue);
    expect(deck.activeIndex, -1);
    expect(deck.hasForegroundSession, isFalse);
  });

  group('desktop quick-connect peers', () {
    test('parses recent and address book JSON and merges with favorites', () {
      final recent = parseRecentPeersJson('''
        [
          {"id": "111 222 333", "hostname": "win-dev", "username": "alice", "platform": "Windows", "alias": ""},
          {"id": "444555666", "hostname": "mac-mini", "username": "bob", "platform": "macOS", "alias": "Office Mac"}
        ]
      ''');
      final ab = parseAddressBookPeersJson('''
        {
          "access_token": "tok",
          "ab_entries": [
            {
              "name": "Personal",
              "peers": [
                {"id": "111222333", "alias": "Win Workstation", "hostname": "win-dev", "platform": "Windows"},
                {"id": "777888999", "alias": "Linux Build", "hostname": "ci-01", "platform": "Linux"}
              ]
            }
          ]
        }
      ''');
      final merged = mergeQuickConnectPeers(
        recent: recent,
        favoriteIds: const ['444 555 666', '999000111'],
        addressBook: ab,
        aliasOverrides: const {'999000111': 'Home NAS'},
      );

      // Favorites appear first (444555666 + 999000111), then non-favorites (111222333 + 777888999)
      expect(merged.map((p) => p.id).toList(),
          ['444555666', '999000111', '111222333', '777888999']);
      // 111222333 merged alias from address book while retaining isRecent
      final win = merged.firstWhere((p) => p.id == '111222333');
      expect(win.displayLabel, 'Win Workstation');
      expect(win.isRecent, isTrue);
      expect(win.isAddressBook, isTrue);
      expect(win.isFavorite, isFalse);

      final nas = merged.firstWhere((p) => p.id == '999000111');
      expect(nas.displayLabel, 'Home NAS');
      expect(nas.isFavorite, isTrue);

      // Filtering by category and query (including spaced ID and case-insensitive alias)
      expect(
        filterQuickConnectPeers(merged, category: QuickPeerCategory.favorites)
            .map((p) => p.id)
            .toList(),
        ['444555666', '999000111'],
      );
      expect(
        filterQuickConnectPeers(merged, query: '111 222')
            .map((p) => p.id)
            .toList(),
        ['111222333'],
      );
      expect(
        filterQuickConnectPeers(merged, query: 'OFFICE')
            .map((p) => p.id)
            .toList(),
        ['444555666'],
      );
      expect(
        filterQuickConnectPeers(merged,
                query: 'ci-01', category: QuickPeerCategory.addressBook)
            .map((p) => p.id)
            .toList(),
        ['777888999'],
      );
    });

    test('handles malformed or empty peer JSON gracefully', () {
      expect(parseRecentPeersJson(''), isEmpty);
      expect(parseRecentPeersJson('{bad'), isEmpty);
      expect(parseAddressBookPeersJson(''), isEmpty);
      expect(parseAddressBookPeersJson('[]'), isEmpty);
    });
  });
}
