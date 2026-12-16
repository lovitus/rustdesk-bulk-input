// Pure Dart (no Flutter deps) so it can be unit-tested in CI.
import 'dart:convert';

/// Normalize a user-entered RustDesk peer ID (strips whitespace).
String normalizePeerId(String raw) => raw.replaceAll(RegExp(r'\s+'), '');

/// Format a display label for a session tab/pill.
String formatSessionLabel({
  required String id,
  String alias = '',
  String hostname = '',
  String username = '',
}) {
  final a = alias.trim();
  if (a.isNotEmpty) return a;
  final h = hostname.trim();
  if (h.isNotEmpty) return h;
  final u = username.trim();
  if (u.isNotEmpty) return '$u ($id)';
  return id;
}

class DesktopQuickPeer {
  final String id;
  final String alias;
  final String hostname;
  final String username;
  final String platform;
  final bool isFavorite;
  final bool isRecent;
  final bool isAddressBook;

  const DesktopQuickPeer({
    required this.id,
    this.alias = '',
    this.hostname = '',
    this.username = '',
    this.platform = '',
    this.isFavorite = false,
    this.isRecent = false,
    this.isAddressBook = false,
  });

  String get displayLabel => formatSessionLabel(
        id: id,
        alias: alias,
        hostname: hostname,
        username: username,
      );

  DesktopQuickPeer merge(DesktopQuickPeer other) => DesktopQuickPeer(
        id: id,
        alias: alias.trim().isNotEmpty ? alias : other.alias,
        hostname: hostname.trim().isNotEmpty ? hostname : other.hostname,
        username: username.trim().isNotEmpty ? username : other.username,
        platform: platform.trim().isNotEmpty ? platform : other.platform,
        isFavorite: isFavorite || other.isFavorite,
        isRecent: isRecent || other.isRecent,
        isAddressBook: isAddressBook || other.isAddressBook,
      );
}

enum QuickPeerCategory { all, favorites, recent, addressBook }

String _strField(Map<dynamic, dynamic> m, String key) {
  final v = m[key];
  return v is String ? v.trim() : '';
}

/// Parse `bind.mainLoadRecentPeersForAb(filter: '')` JSON array into peers.
List<DesktopQuickPeer> parseRecentPeersJson(String raw) {
  if (raw.trim().isEmpty) return const <DesktopQuickPeer>[];
  try {
    final decoded = jsonDecode(raw);
    if (decoded is! List) return const <DesktopQuickPeer>[];
    final out = <DesktopQuickPeer>[];
    for (final item in decoded) {
      if (item is! Map) continue;
      final id = normalizePeerId(_strField(item, 'id'));
      if (id.isEmpty) continue;
      out.add(DesktopQuickPeer(
        id: id,
        alias: _strField(item, 'alias'),
        hostname: _strField(item, 'hostname'),
        username: _strField(item, 'username'),
        platform: _strField(item, 'platform'),
        isRecent: true,
      ));
    }
    return out;
  } catch (_) {
    return const <DesktopQuickPeer>[];
  }
}

/// Parse cached `bind.mainLoadAb()` JSON object into address book peers.
List<DesktopQuickPeer> parseAddressBookPeersJson(String raw) {
  if (raw.trim().isEmpty) return const <DesktopQuickPeer>[];
  try {
    final decoded = jsonDecode(raw);
    if (decoded is! Map) return const <DesktopQuickPeer>[];
    final abEntries = decoded['ab_entries'];
    if (abEntries is! List) return const <DesktopQuickPeer>[];
    final out = <DesktopQuickPeer>[];
    for (final abEntry in abEntries) {
      if (abEntry is! Map) continue;
      final peers = abEntry['peers'];
      if (peers is! List) continue;
      for (final item in peers) {
        if (item is! Map) continue;
        final id = normalizePeerId(_strField(item, 'id'));
        if (id.isEmpty) continue;
        out.add(DesktopQuickPeer(
          id: id,
          alias: _strField(item, 'alias'),
          hostname: _strField(item, 'hostname'),
          username: _strField(item, 'username'),
          platform: _strField(item, 'platform'),
          isAddressBook: true,
        ));
      }
    }
    return out;
  } catch (_) {
    return const <DesktopQuickPeer>[];
  }
}

/// Merge recent, favorite IDs, and address-book peers into a single deduplicated
/// list (preserving favorites first, then recent, then address-book entries).
List<DesktopQuickPeer> mergeQuickConnectPeers({
  required List<DesktopQuickPeer> recent,
  required List<String> favoriteIds,
  required List<DesktopQuickPeer> addressBook,
  Map<String, String> aliasOverrides = const <String, String>{},
}) {
  final favSet = favoriteIds
      .map(normalizePeerId)
      .where((id) => id.isNotEmpty)
      .toSet();
  final byId = <String, DesktopQuickPeer>{};

  void upsert(DesktopQuickPeer p) {
    final existing = byId[p.id];
    byId[p.id] = existing == null ? p : existing.merge(p);
  }

  for (final p in recent) {
    upsert(p);
  }
  for (final p in addressBook) {
    upsert(p);
  }
  for (final favId in favoriteIds) {
    final id = normalizePeerId(favId);
    if (id.isEmpty) continue;
    upsert(DesktopQuickPeer(
      id: id,
      alias: aliasOverrides[id] ?? '',
      isFavorite: true,
    ));
  }

  final favPeers = <DesktopQuickPeer>[];
  final otherPeers = <DesktopQuickPeer>[];
  for (final p in byId.values) {
    final aliasOverride = aliasOverrides[p.id]?.trim() ?? '';
    final effective = DesktopQuickPeer(
      id: p.id,
      alias: p.alias.isNotEmpty ? p.alias : aliasOverride,
      hostname: p.hostname,
      username: p.username,
      platform: p.platform,
      isFavorite: p.isFavorite || favSet.contains(p.id),
      isRecent: p.isRecent,
      isAddressBook: p.isAddressBook,
    );
    if (effective.isFavorite) {
      favPeers.add(effective);
    } else {
      otherPeers.add(effective);
    }
  }
  return List<DesktopQuickPeer>.unmodifiable(<DesktopQuickPeer>[
    ...favPeers,
    ...otherPeers,
  ]);
}

/// Filter quick-connect peers by category and search query (matches ID without
/// spaces, alias, hostname, or username, case-insensitively).
List<DesktopQuickPeer> filterQuickConnectPeers(
  List<DesktopQuickPeer> peers, {
  String query = '',
  QuickPeerCategory category = QuickPeerCategory.all,
}) {
  final q = query.trim().toLowerCase();
  final qCompact = normalizePeerId(q);
  return peers.where((p) {
    switch (category) {
      case QuickPeerCategory.all:
        break;
      case QuickPeerCategory.favorites:
        if (!p.isFavorite) return false;
        break;
      case QuickPeerCategory.recent:
        if (!p.isRecent) return false;
        break;
      case QuickPeerCategory.addressBook:
        if (!p.isAddressBook) return false;
        break;
    }
    if (q.isEmpty) return true;
    return p.id.toLowerCase().contains(qCompact) ||
        p.alias.toLowerCase().contains(q) ||
        p.hostname.toLowerCase().contains(q) ||
        p.username.toLowerCase().contains(q);
  }).toList(growable: false);
}

class SessionEntrySpec {
  final String id;
  final String? password;
  final bool? isSharedPassword;
  final bool? forceRelay;
  final String loginMethod;

  const SessionEntrySpec({
    required this.id,
    this.password,
    this.isSharedPassword,
    this.forceRelay,
    this.loginMethod = '',
  });
}

enum OpenSessionAction { created, switched }

class OpenSessionResult {
  final OpenSessionAction action;
  final int activeIndex;
  final SessionEntrySpec entry;
  const OpenSessionResult({
    required this.action,
    required this.activeIndex,
    required this.entry,
  });
}

/// Pure state machine for tracking multiple live remote sessions, the active
/// session index, MRU (most-recently-used) quick-toggle order, and minimized
/// state (when user returns to HomePage while keeping sessions alive).
class SessionDeckState {
  final List<SessionEntrySpec> _entries = [];
  final List<String> _mruIds = [];
  int _activeIndex = -1;
  bool _minimized = false;

  List<SessionEntrySpec> get entries => List.unmodifiable(_entries);
  int get length => _entries.length;
  bool get isEmpty => _entries.isEmpty;
  bool get isNotEmpty => _entries.isNotEmpty;
  int get activeIndex => _activeIndex;
  bool get minimized => _minimized || _entries.isEmpty;
  bool get hasForegroundSession =>
      !_minimized && _activeIndex >= 0 && _activeIndex < _entries.length;

  SessionEntrySpec? get activeEntry =>
      (_activeIndex >= 0 && _activeIndex < _entries.length)
          ? _entries[_activeIndex]
          : null;

  String? get activeId => activeEntry?.id;

  int indexOfId(String id) {
    final norm = normalizePeerId(id);
    for (var i = 0; i < _entries.length; i++) {
      if (_entries[i].id == norm) return i;
    }
    return -1;
  }

  bool containsId(String id) => indexOfId(id) >= 0;

  /// Open a peer session: if [spec.id] is already open, switch to it without
  /// creating a duplicate connection; otherwise append and activate it.
  OpenSessionResult openOrSwitch(SessionEntrySpec spec) {
    final norm = normalizePeerId(spec.id);
    if (norm.isEmpty) {
      throw ArgumentError.value(spec.id, 'spec.id', 'Peer ID cannot be empty');
    }
    final normalized = SessionEntrySpec(
      id: norm,
      password: spec.password,
      isSharedPassword: spec.isSharedPassword,
      forceRelay: spec.forceRelay,
      loginMethod: spec.loginMethod,
    );
    final existingIdx = indexOfId(norm);
    if (existingIdx >= 0) {
      _activateAt(existingIdx);
      return OpenSessionResult(
        action: OpenSessionAction.switched,
        activeIndex: _activeIndex,
        entry: _entries[_activeIndex],
      );
    }
    _entries.add(normalized);
    _activateAt(_entries.length - 1);
    return OpenSessionResult(
      action: OpenSessionAction.created,
      activeIndex: _activeIndex,
      entry: normalized,
    );
  }

  /// Switch to session at [index] and un-minimize.
  bool switchToIndex(int index) {
    if (index < 0 || index >= _entries.length) return false;
    _activateAt(index);
    return true;
  }

  /// Switch to session by peer [id] and un-minimize.
  bool switchToId(String id) {
    final idx = indexOfId(id);
    if (idx < 0) return false;
    return switchToIndex(idx);
  }

  /// Cycle relative to current active session (+1 = next, -1 = previous).
  bool cycle(int delta) {
    if (_entries.length < 2 || _activeIndex < 0) return false;
    final next = (_activeIndex + delta) % _entries.length;
    final wrapped = next < 0 ? next + _entries.length : next;
    if (wrapped == _activeIndex) return false;
    _activateAt(wrapped);
    return true;
  }

  /// Quick-toggle to the most recently used previous session (Alt+Tab style).
  bool switchToPreviousUsed() {
    if (_entries.length < 2) return false;
    final cur = activeId;
    for (final id in _mruIds) {
      if (id != cur) {
        final idx = indexOfId(id);
        if (idx >= 0) {
          _activateAt(idx);
          return true;
        }
      }
    }
    return cycle(-1);
  }

  /// Minimize session host so HomePage is visible while all sessions stay live.
  void minimize() {
    if (_entries.isEmpty) return;
    _minimized = true;
  }

  /// Restore session host to foreground (activating MRU or last session if needed).
  bool restore({String? id}) {
    if (_entries.isEmpty) return false;
    if (id != null) {
      final idx = indexOfId(id);
      if (idx >= 0) {
        _activateAt(idx);
        return true;
      }
    }
    if (_activeIndex < 0 || _activeIndex >= _entries.length) {
      _activeIndex = _entries.length - 1;
    }
    _activateAt(_activeIndex);
    return true;
  }

  /// Remove a session by [id] (or current active session when [id] is null).
  /// Selects the most recently used remaining session (or adjacent tab) so
  /// closing one session smoothly switches to the next live session.
  SessionEntrySpec? removeById([String? id]) {
    if (_entries.isEmpty) return null;
    final int idx;
    if (id == null || id.isEmpty) {
      idx = (_activeIndex >= 0 && _activeIndex < _entries.length)
          ? _activeIndex
          : _entries.length - 1;
    } else {
      idx = indexOfId(id);
      if (idx < 0) return null;
    }
    final removed = _entries.removeAt(idx);
    _mruIds.remove(removed.id);

    if (_entries.isEmpty) {
      _activeIndex = -1;
      _minimized = false;
      return removed;
    }

    if (idx == _activeIndex) {
      // Prefer MRU session if available, else clamp to adjacent index.
      int nextIdx = -1;
      for (final mruId in _mruIds) {
        nextIdx = indexOfId(mruId);
        if (nextIdx >= 0) break;
      }
      if (nextIdx < 0) {
        nextIdx = idx >= _entries.length ? _entries.length - 1 : idx;
      }
      _activeIndex = nextIdx;
      _touchMru(_entries[_activeIndex].id);
    } else if (idx < _activeIndex) {
      _activeIndex--;
    }
    return removed;
  }

  /// Clear all sessions and return the removed entries in order.
  List<SessionEntrySpec> clearAll() {
    final copy = List<SessionEntrySpec>.from(_entries);
    _entries.clear();
    _mruIds.clear();
    _activeIndex = -1;
    _minimized = false;
    return copy;
  }

  void _activateAt(int index) {
    _activeIndex = index;
    _minimized = false;
    _touchMru(_entries[index].id);
  }

  void _touchMru(String id) {
    _mruIds.remove(id);
    _mruIds.insert(0, id);
  }
}
