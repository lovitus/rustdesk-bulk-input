import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_hbb/models/platform_model.dart';

import 'bulk_input_logic.dart';

/// Shared persistent store for recent & pinned Bulk Input history across
/// Android and Desktop (Windows / macOS) windows.
///
/// Persists to RustDesk's `LocalConfig` flutter options (`bulk-input-history`)
/// and degrades gracefully to in-memory storage in headless unit/widget tests.
class BulkInputHistoryStore {
  BulkInputHistoryStore._();

  static const String storageKey = 'bulk-input-history';
  static final BulkInputHistoryStore instance = BulkInputHistoryStore._();

  final ValueNotifier<List<BulkHistoryEntry>> entries =
      ValueNotifier<List<BulkHistoryEntry>>(const <BulkHistoryEntry>[]);

  bool _loaded = false;

  @visibleForTesting
  String Function(String key)? readOptionOverride;

  @visibleForTesting
  Future<void> Function(String key, String value)? writeOptionOverride;

  /// Reload from persistent local config (safe to call on dialog open so
  /// separate desktop windows stay in sync).
  List<BulkHistoryEntry> refresh() {
    String? raw;
    try {
      raw = readOptionOverride != null
          ? readOptionOverride!(storageKey)
          : bind.getLocalFlutterOption(k: storageKey);
    } catch (_) {
      raw = null;
    }
    if (raw != null) {
      if (raw.isNotEmpty || !_loaded) {
        final decoded = decodeBulkHistory(raw);
        if (!listEquals(entries.value, decoded)) {
          entries.value = decoded;
        }
      }
      _loaded = true;
    } else if (!_loaded) {
      _loaded = true;
    }
    return entries.value;
  }

  void record(String text) {
    if (!_loaded) refresh();
    final next = recordBulkHistory(entries.value, text);
    _commit(next);
  }

  void togglePin(String text) {
    if (!_loaded) refresh();
    final next = togglePinBulkHistory(entries.value, text);
    _commit(next);
  }

  void remove(String text) {
    if (!_loaded) refresh();
    final next = removeBulkHistory(entries.value, text);
    _commit(next);
  }

  void clearUnpinned() {
    if (!_loaded) refresh();
    final next = clearUnpinnedBulkHistory(entries.value);
    _commit(next);
  }

  void _commit(List<BulkHistoryEntry> next) {
    entries.value = next;
    final encoded = encodeBulkHistory(next);
    try {
      if (writeOptionOverride != null) {
        unawaited(writeOptionOverride!(storageKey, encoded));
      } else {
        unawaited(bind.setLocalFlutterOption(k: storageKey, v: encoded));
      }
    } catch (_) {
      // Headless tests without native FFI keep in-memory state cleanly.
    }
  }

  @visibleForTesting
  void resetForTest({
    List<BulkHistoryEntry> initial = const <BulkHistoryEntry>[],
    String Function(String key)? readOption,
    Future<void> Function(String key, String value)? writeOption,
  }) {
    readOptionOverride = readOption;
    writeOptionOverride = writeOption;
    entries.value = List<BulkHistoryEntry>.unmodifiable(initial);
    _loaded = readOption == null;
  }
}
