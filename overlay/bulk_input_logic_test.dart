import 'package:test/test.dart';
import 'bulk_input_logic.dart';

void main() {
  test('newlines become explicit ops, never inside text', () {
    final ops = planBulkInput('a\r\nb\n\nc');
    expect(ops, [
      const BulkOp.text('a'),
      const BulkOp.newline(),
      const BulkOp.text('b'),
      const BulkOp.newline(),
      const BulkOp.newline(),
      const BulkOp.text('c'),
    ]);
  });
  test('chunking keeps surrogate pairs', () {
    final s = '😀' * 150;
    final ops = planBulkInput(s, maxChunk: 201);
    expect(ops.map((o) => o.text).join(), s);
    for (final o in ops) {
      expect(o.text.codeUnitAt(o.text.length - 1) & 0xFC00, isNot(0xD800));
    }
  });
  test('maxChunk < 2 rejected', () {
    expect(() => planBulkInput('😀', maxChunk: 1), throwsRangeError);
  });
  test('empty input', () => expect(planBulkInput(''), isEmpty));

  group('bulk history', () {
    test('records up to 10 most recent unpinned items and deduplicates', () {
      var h = const <BulkHistoryEntry>[];
      for (var i = 1; i <= 12; i++) {
        h = recordBulkHistory(h, 'msg $i');
      }
      expect(h.length, 10);
      expect(h.first.text, 'msg 12');
      expect(h.last.text, 'msg 3');

      // Re-sending an existing unpinned entry moves it to the top without duplicating.
      h = recordBulkHistory(h, 'msg 5');
      expect(h.length, 10);
      expect(h.first.text, 'msg 5');
      expect(h.where((e) => e.text == 'msg 5').length, 1);
    });

    test('skips blank sends while preserving indentation of non-blank text', () {
      var h = recordBulkHistory(const [], '   \n\t  ');
      expect(h, isEmpty);
      h = recordBulkHistory(h, '  indented\n  line2  ');
      expect(h, [const BulkHistoryEntry(text: '  indented\n  line2  ')]);
    });

    test('pin moves entry to top and survives >10 new recent sends', () {
      var h = const <BulkHistoryEntry>[];
      h = recordBulkHistory(h, 'a');
      h = recordBulkHistory(h, 'b');
      h = recordBulkHistory(h, 'c');

      // Pin 'a' -> pinned first
      h = togglePinBulkHistory(h, 'a');
      expect(h.map((e) => '${e.pinned ? "*" : ""}${e.text}').toList(),
          ['*a', 'c', 'b']);

      // Pin 'b' -> newly pinned goes to top of pinned group
      h = togglePinBulkHistory(h, 'b');
      expect(h.map((e) => '${e.pinned ? "*" : ""}${e.text}').toList(),
          ['*b', '*a', 'c']);

      // Re-sending pinned 'a' keeps it pinned without creating a recent duplicate
      h = recordBulkHistory(h, 'a');
      expect(h.where((e) => e.text == 'a').length, 1);
      expect(h.firstWhere((e) => e.text == 'a').pinned, isTrue);

      // Sending 12 more distinct messages trims recent to 10 while keeping both pinned items
      for (var i = 1; i <= 12; i++) {
        h = recordBulkHistory(h, 'new $i');
      }
      expect(h.where((e) => e.pinned).map((e) => e.text).toList(), ['b', 'a']);
      expect(h.where((e) => !e.pinned).length, 10);
      expect(h.length, 12);

      // Unpinning 'b' moves it to the top of recent (trimming oldest recent)
      h = togglePinBulkHistory(h, 'b');
      expect(h.where((e) => e.pinned).map((e) => e.text).toList(), ['a']);
      expect(h.where((e) => !e.pinned).first.text, 'b');
      expect(h.where((e) => !e.pinned).length, 10);
    });

    test('remove and clearUnpinned behave as expected', () {
      var h = const <BulkHistoryEntry>[];
      h = recordBulkHistory(h, 'keep-me');
      h = recordBulkHistory(h, 'drop-1');
      h = recordBulkHistory(h, 'drop-2');
      h = togglePinBulkHistory(h, 'keep-me');

      h = removeBulkHistory(h, 'drop-1');
      expect(h.map((e) => e.text).toList(), ['keep-me', 'drop-2']);

      h = clearUnpinnedBulkHistory(h);
      expect(h, [const BulkHistoryEntry(text: 'keep-me', pinned: true)]);
    });

    test('encode/decode round-trip and malformed JSON resilience', () {
      final orig = [
        const BulkHistoryEntry(text: 'ssh prod\nls -la', pinned: true),
        const BulkHistoryEntry(text: '你好世界', pinned: false),
      ];
      final raw = encodeBulkHistory(orig);
      expect(decodeBulkHistory(raw), orig);
      expect(decodeBulkHistory(''), isEmpty);
      expect(decodeBulkHistory('{not valid json'), isEmpty);
      expect(decodeBulkHistory('[{"t":""},{"bad":1},{"t":"ok"}]'),
          [const BulkHistoryEntry(text: 'ok')]);
    });

    test('bulkHistoryPreview formats newlines and protects surrogate pairs', () {
      expect(bulkHistoryPreview('line1\r\nline2\nline3'), 'line1 ↵ line2 ↵ line3');
      final emoji = '😀' * 10;
      final preview = bulkHistoryPreview(emoji, maxChars: 5);
      // 5 code units splits the 3rd emoji, so preview backs off to 4 code units + ellipsis
      expect(preview, '😀😀…');
    });
  });
}
