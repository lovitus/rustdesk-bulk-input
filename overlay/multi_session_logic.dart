// Pure Dart (no Flutter deps) so it can be unit-tested in CI.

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
