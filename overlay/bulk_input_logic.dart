// Pure Dart (no Flutter deps) so it can be unit-tested in CI.
import 'dart:convert';

enum BulkNewlineMode { shiftEnter, enter, space }

const int kBulkHistoryMaxRecent = 10;
const int kBulkHistoryMaxPinned = 50;
const int kBulkHistoryMaxEntryLength = 32768;

class BulkOp {
  final bool newline;
  final String text;
  const BulkOp.text(this.text) : newline = false;
  const BulkOp.newline()
      : newline = true,
        text = '';
  @override
  bool operator ==(Object o) =>
      o is BulkOp && o.newline == newline && o.text == text;
  @override
  int get hashCode => Object.hash(newline, text);
  @override
  String toString() => newline ? 'NL' : 'T($text)';
}

/// Split [input] into text chunks and explicit newline ops. Text never
/// contains '\n', so the remote never turns it into a bare Enter.
List<BulkOp> planBulkInput(String input, {int maxChunk = 200}) {
  if (maxChunk < 2) {
    throw RangeError.range(maxChunk, 2, null, 'maxChunk');
  }
  final lines =
      input.replaceAll('\r\n', '\n').replaceAll('\r', '\n').split('\n');
  final ops = <BulkOp>[];
  for (var i = 0; i < lines.length; i++) {
    final s = lines[i];
    for (var j = 0; j < s.length;) {
      var end = j + maxChunk > s.length ? s.length : j + maxChunk;
      // never split a UTF-16 surrogate pair
      if (end < s.length && (s.codeUnitAt(end - 1) & 0xFC00) == 0xD800) {
        end--;
      }
      ops.add(BulkOp.text(s.substring(j, end)));
      j = end;
    }
    if (i < lines.length - 1) ops.add(const BulkOp.newline());
  }
  return ops;
}

class BulkHistoryEntry {
  final String text;
  final bool pinned;

  const BulkHistoryEntry({required this.text, this.pinned = false});

  BulkHistoryEntry copyWith({String? text, bool? pinned}) => BulkHistoryEntry(
        text: text ?? this.text,
        pinned: pinned ?? this.pinned,
      );

  Map<String, dynamic> toJson() => <String, dynamic>{
        't': text,
        if (pinned) 'p': true,
      };

  static BulkHistoryEntry? fromJson(dynamic raw) {
    if (raw is! Map) return null;
    final text = raw['t'];
    if (text is! String || text.trim().isEmpty) return null;
    return BulkHistoryEntry(text: text, pinned: raw['p'] == true);
  }

  @override
  bool operator ==(Object other) =>
      other is BulkHistoryEntry &&
      other.text == text &&
      other.pinned == pinned;

  @override
  int get hashCode => Object.hash(text, pinned);

  @override
  String toString() => pinned ? 'Pin($text)' : 'Hist($text)';
}

List<BulkHistoryEntry> _normalizeBulkHistory(
  Iterable<BulkHistoryEntry> entries, {
  int maxRecent = kBulkHistoryMaxRecent,
  int maxPinned = kBulkHistoryMaxPinned,
}) {
  final seen = <String>{};
  final pinned = <BulkHistoryEntry>[];
  final recent = <BulkHistoryEntry>[];
  for (final e in entries) {
    if (e.text.trim().isEmpty) continue;
    if (e.text.length > kBulkHistoryMaxEntryLength) continue;
    if (!seen.add(e.text)) continue;
    if (e.pinned) {
      if (pinned.length < maxPinned) pinned.add(e);
    } else {
      if (recent.length < maxRecent) recent.add(e);
    }
  }
  return List<BulkHistoryEntry>.unmodifiable(<BulkHistoryEntry>[
    ...pinned,
    ...recent,
  ]);
}

/// Record a newly sent text into bulk-input history.
///
/// - Preserves exact text (including leading/trailing whitespace & newlines),
///   skipping whitespace-only sends or oversized payloads.
/// - If an identical pinned entry already exists, it stays pinned in place.
/// - Otherwise inserts/moves the entry to the top of the recent (unpinned)
///   section and trims unpinned entries to [maxRecent] (default 10).
List<BulkHistoryEntry> recordBulkHistory(
  List<BulkHistoryEntry> current,
  String text, {
  int maxRecent = kBulkHistoryMaxRecent,
  int maxPinned = kBulkHistoryMaxPinned,
}) {
  if (text.trim().isEmpty || text.length > kBulkHistoryMaxEntryLength) {
    return _normalizeBulkHistory(
      current,
      maxRecent: maxRecent,
      maxPinned: maxPinned,
    );
  }
  final pinned = <BulkHistoryEntry>[];
  final recent = <BulkHistoryEntry>[];
  var alreadyPinned = false;
  for (final e in current) {
    if (e.pinned) {
      if (e.text == text) alreadyPinned = true;
      pinned.add(e);
    } else if (e.text != text) {
      recent.add(e);
    }
  }
  if (!alreadyPinned) {
    recent.insert(0, BulkHistoryEntry(text: text, pinned: false));
  }
  return _normalizeBulkHistory(
    <BulkHistoryEntry>[...pinned, ...recent],
    maxRecent: maxRecent,
    maxPinned: maxPinned,
  );
}

/// Toggle pin status for [text].
///
/// - Pinning moves the entry to the top of the pinned section.
/// - Unpinning moves the entry to the top of the recent section (subject to
///   [maxRecent]).
List<BulkHistoryEntry> togglePinBulkHistory(
  List<BulkHistoryEntry> current,
  String text, {
  int maxRecent = kBulkHistoryMaxRecent,
  int maxPinned = kBulkHistoryMaxPinned,
}) {
  BulkHistoryEntry? target;
  final pinned = <BulkHistoryEntry>[];
  final recent = <BulkHistoryEntry>[];
  for (final e in current) {
    if (e.text == text && target == null) {
      target = e;
      continue;
    }
    if (e.pinned) {
      pinned.add(e);
    } else {
      recent.add(e);
    }
  }
  if (target == null) {
    return _normalizeBulkHistory(
      current,
      maxRecent: maxRecent,
      maxPinned: maxPinned,
    );
  }
  if (target.pinned) {
    recent.insert(0, target.copyWith(pinned: false));
  } else {
    pinned.insert(0, target.copyWith(pinned: true));
  }
  return _normalizeBulkHistory(
    <BulkHistoryEntry>[...pinned, ...recent],
    maxRecent: maxRecent,
    maxPinned: maxPinned,
  );
}

List<BulkHistoryEntry> removeBulkHistory(
  List<BulkHistoryEntry> current,
  String text, {
  int maxRecent = kBulkHistoryMaxRecent,
  int maxPinned = kBulkHistoryMaxPinned,
}) {
  return _normalizeBulkHistory(
    current.where((e) => e.text != text),
    maxRecent: maxRecent,
    maxPinned: maxPinned,
  );
}

List<BulkHistoryEntry> clearUnpinnedBulkHistory(
  List<BulkHistoryEntry> current, {
  int maxPinned = kBulkHistoryMaxPinned,
}) {
  return _normalizeBulkHistory(
    current.where((e) => e.pinned),
    maxRecent: kBulkHistoryMaxRecent,
    maxPinned: maxPinned,
  );
}

String encodeBulkHistory(List<BulkHistoryEntry> entries) {
  return jsonEncode(entries.map((e) => e.toJson()).toList(growable: false));
}

List<BulkHistoryEntry> decodeBulkHistory(
  String raw, {
  int maxRecent = kBulkHistoryMaxRecent,
  int maxPinned = kBulkHistoryMaxPinned,
}) {
  if (raw.trim().isEmpty) return const <BulkHistoryEntry>[];
  try {
    final decoded = jsonDecode(raw);
    if (decoded is! List) return const <BulkHistoryEntry>[];
    final items = <BulkHistoryEntry>[];
    for (final item in decoded) {
      final parsed = BulkHistoryEntry.fromJson(item);
      if (parsed != null) items.add(parsed);
    }
    return _normalizeBulkHistory(
      items,
      maxRecent: maxRecent,
      maxPinned: maxPinned,
    );
  } catch (_) {
    return const <BulkHistoryEntry>[];
  }
}

/// Format a compact single/two-line preview of a history entry with explicit
/// newline markers (`↵`) and surrogate-pair-safe truncation.
String bulkHistoryPreview(String text, {int maxChars = 120}) {
  final normalized = text
      .replaceAll('\r\n', '\n')
      .replaceAll('\r', '\n')
      .replaceAll('\n', ' ↵ ')
      .replaceAll(RegExp(r'\s+'), ' ')
      .trim();
  if (normalized.length <= maxChars) return normalized;
  var end = maxChars;
  if (end > 0 && (normalized.codeUnitAt(end - 1) & 0xFC00) == 0xD800) {
    end--;
  }
  return '${normalized.substring(0, end)}…';
}
