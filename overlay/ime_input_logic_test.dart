import 'package:test/test.dart';

import 'ime_input_logic.dart';

void main() {
  group('LiveImeEngine (mobile anchored mode)', () {
    test('pure English without composing emits each keystroke immediately', () {
      final eng = LiveImeEngine(useAnchor: true);
      final u1 = eng.process(const LiveImeSnapshot(text: ' h'));
      expect(u1.ops, [const LiveImeOp.text('h')]);
      expect(u1.composingText, '');

      final u2 = eng.process(const LiveImeSnapshot(text: ' hi'));
      expect(u2.ops, [const LiveImeOp.text('i')]);

      final u3 = eng.process(const LiveImeSnapshot(text: ' hi '));
      expect(u3.ops, [const LiveImeOp.space()]);
    });

    test('Chinese Pinyin equal-length commit (ni -> 你好) does not drop text', () {
      final eng = LiveImeEngine(useAnchor: true);
      // Typing 'n', 'i' while composing: nothing sent to remote yet!
      final c1 = eng.process(const LiveImeSnapshot(
        text: ' n',
        composingStart: 1,
        composingEnd: 2,
      ));
      expect(c1.ops, isEmpty);
      expect(c1.composingText, 'n');

      final c2 = eng.process(const LiveImeSnapshot(
        text: ' ni',
        composingStart: 1,
        composingEnd: 3,
      ));
      expect(c2.ops, isEmpty);
      expect(c2.composingText, 'ni');

      // Candidate selected: '你好' (same length 2 as 'ni')
      final commit = eng.process(const LiveImeSnapshot(text: ' 你好'));
      expect(commit.ops, [const LiveImeOp.text('你好')]);
      expect(commit.composingText, '');
    });

    test('Chinese Pinyin shorter commit (zhongguo -> 中国) sends exact phrase with zero spurious backspaces', () {
      final eng = LiveImeEngine(useAnchor: true);
      final c = eng.process(const LiveImeSnapshot(
        text: ' zhongguo',
        composingStart: 1,
        composingEnd: 9,
      ));
      expect(c.ops, isEmpty);
      expect(c.composingText, 'zhongguo');

      final commit = eng.process(const LiveImeSnapshot(text: ' 中国'));
      expect(commit.ops, [const LiveImeOp.text('中国')]);
      expect(commit.composingText, '');
    });

    test('canceling composing via Backspace does NOT send remote backspace; next Backspace on anchor DOES', () {
      final eng = LiveImeEngine(useAnchor: true);
      eng.process(const LiveImeSnapshot(
        text: ' ni',
        composingStart: 1,
        composingEnd: 3,
      ));
      // User backspaces all pinyin back to anchor ' '
      final cancel = eng.process(const LiveImeSnapshot(text: ' '));
      expect(cancel.ops, isEmpty);

      // Next Backspace deletes the anchor itself -> sends 1 remote VK_BACK and re-anchors
      final del = eng.process(const LiveImeSnapshot(text: ''));
      expect(del.ops, [const LiveImeOp.backspace(1)]);
      expect(del.needsControllerSync, isTrue);
      expect(del.syncText, kLiveImeAnchor);
      expect(del.syncCursorOffset, 1);
    });

    test('continuous mixed Chinese/English sentence commits prefix while tail is still composing', () {
      final eng = LiveImeEngine(useAnchor: true);
      // '用Rust' committed while 'xie' is still composing
      final u1 = eng.process(const LiveImeSnapshot(
        text: ' 用Rustxie',
        composingStart: 6,
        composingEnd: 9,
      ));
      expect(u1.ops, [const LiveImeOp.text('用Rust')]);
      expect(u1.composingText, 'xie');

      // Now user finishes '写hello_world'
      final u2 = eng.process(const LiveImeSnapshot(
        text: ' 用Rust写hello_world',
      ));
      expect(u2.ops, [const LiveImeOp.text('写hello_world')]);
      expect(u2.composingText, '');
    });

    test('pressing Enter in Pinyin to commit raw English sends English WITHOUT spurious Enter', () {
      final eng = LiveImeEngine(useAnchor: true);
      eng.process(const LiveImeSnapshot(
        text: ' git status',
        composingStart: 1,
        composingEnd: 11,
      ));
      // IME commits 'git status' without '\n'
      final commit = eng.process(const LiveImeSnapshot(text: ' git status'));
      expect(commit.ops, [const LiveImeOp.text('git status')]);
      expect(commit.needsControllerSync, isFalse);

      // Second Enter actually inserts '\n' -> explicit VK_RETURN + anchor reset
      final enter = eng.process(const LiveImeSnapshot(text: ' git status\n'));
      expect(enter.ops, [const LiveImeOp.enter()]);
      expect(enter.needsControllerSync, isTrue);
      expect(enter.syncText, kLiveImeAnchor);
    });

    test('paired punctuation () with mid-text composing and commit yields exact (你)', () {
      final eng = LiveImeEngine(useAnchor: true);
      final open = eng.process(const LiveImeSnapshot(text: ' ()'));
      expect(open.ops, [const LiveImeOp.text('()')]);

      // IME puts caret between '(' and ')' and starts composing 'ni'
      final midComp = eng.process(const LiveImeSnapshot(
        text: ' (ni)',
        composingStart: 2,
        composingEnd: 4,
      ));
      expect(midComp.ops, isEmpty);
      expect(midComp.composingText, 'ni');

      // Candidate '你' commits -> deletes ')' (1 backspace) and emits '你)'
      final midCommit = eng.process(const LiveImeSnapshot(text: ' (你)'));
      expect(midCommit.ops, [
        const LiveImeOp.backspace(1),
        const LiveImeOp.text('你)'),
      ]);
    });

    test('voice dictation streaming + post-commit punctuation revision + manual typing mix', () {
      final eng = LiveImeEngine(useAnchor: true);
      // Streaming partial voice recognition in composing
      final v1 = eng.process(const LiveImeSnapshot(
        text: ' 今天去',
        composingStart: 1,
        composingEnd: 4,
      ));
      expect(v1.ops, isEmpty);
      expect(v1.composingText, '今天去');

      // Voice commits sentence
      final v2 = eng.process(const LiveImeSnapshot(text: ' 今天去开会'));
      expect(v2.ops, [const LiveImeOp.text('今天去开会')]);

      // Voice auto-revises homophone & adds punctuation: '今天去开会' -> '今天去开了会。'
      final v3 = eng.process(const LiveImeSnapshot(text: ' 今天去开了会。'));
      expect(v3.ops, [
        const LiveImeOp.backspace(1),
        const LiveImeOp.text('了会。'),
      ]);

      // User manually deletes '。' and appends English ' OK'
      final m1 = eng.process(const LiveImeSnapshot(text: ' 今天去开了会'));
      expect(m1.ops, [const LiveImeOp.backspace(1)]);

      final m2 = eng.process(const LiveImeSnapshot(text: ' 今天去开了会 OK'));
      expect(m2.ops, [const LiveImeOp.text(' OK')]);
    });

    test('voice dictation stripping leading anchor recovers and re-anchors cleanly', () {
      final eng = LiveImeEngine(useAnchor: true);
      final u1 = eng.process(const LiveImeSnapshot(text: '你好世界'));
      expect(u1.ops, [const LiveImeOp.text('你好世界')]);
      expect(u1.needsControllerSync, isTrue);
      expect(u1.syncText, ' 你好世界');
      expect(u1.syncCursorOffset, 5);
    });

    test('emoji surrogate pair backspace sends exactly 1 VK_BACK (not 2)', () {
      final eng = LiveImeEngine(useAnchor: true);
      final u1 = eng.process(const LiveImeSnapshot(text: ' 你好😀'));
      expect(u1.ops, [const LiveImeOp.text('你好😀')]);

      final u2 = eng.process(const LiveImeSnapshot(text: ' 你好'));
      expect(u2.ops, [const LiveImeOp.backspace(1)]);
    });

    test('disaster guard prevents wiping remote text on abnormal IME full-clear', () {
      final eng = LiveImeEngine(useAnchor: true);
      eng.process(const LiveImeSnapshot(text: ' 这是一段已经发到远端的重要代码'));

      // Buggy IME wipes entire field at once
      final wipe = eng.process(const LiveImeSnapshot(text: ''));
      expect(wipe.ops, isEmpty);
      expect(wipe.needsControllerSync, isTrue);
      expect(wipe.syncText, kLiveImeAnchor);
    });

    test('hotkey modifier bypasses Android composing so Ctrl+C fires immediately', () {
      final eng = LiveImeEngine(useAnchor: true);
      final u = eng.process(
        const LiveImeSnapshot(
          text: ' c',
          composingStart: 1,
          composingEnd: 2,
        ),
        hasHotkeyModifier: true,
      );
      expect(u.ops, [const LiveImeOp.hotkeyChar('c')]);
      expect(u.needsControllerSync, isTrue);
      expect(u.syncText, kLiveImeAnchor);
    });

    test('RAW ASCII mode emits pure ASCII composing immediately for Vim/terminal', () {
      final eng = LiveImeEngine(useAnchor: true)..rawAsciiMode = true;
      final u1 = eng.process(const LiveImeSnapshot(
        text: ' j',
        composingStart: 1,
        composingEnd: 2,
      ));
      expect(u1.ops, [const LiveImeOp.text('j')]);
      expect(u1.composingText, '');

      final u2 = eng.process(const LiveImeSnapshot(
        text: ' jj',
        composingStart: 1,
        composingEnd: 3,
      ));
      expect(u2.ops, [const LiveImeOp.text('j')]);
    });

    test('multiline paste splits CRLF/LF into explicit Enter ops and resets anchor', () {
      final eng = LiveImeEngine(useAnchor: true);
      final u = eng.process(const LiveImeSnapshot(text: ' line1\r\nline2\n'));
      expect(u.ops, [
        const LiveImeOp.text('line1'),
        const LiveImeOp.enter(),
        const LiveImeOp.text('line2'),
        const LiveImeOp.enter(),
      ]);
      expect(u.needsControllerSync, isTrue);
      expect(u.syncText, kLiveImeAnchor);
    });

    test('rolling committed tail trims cleanly past maxCommittedTail without losing state', () {
      final eng = LiveImeEngine(useAnchor: true, maxCommittedTail: 8);
      final u = eng.process(const LiveImeSnapshot(text: ' 1234567890'));
      expect(u.ops, [const LiveImeOp.text('1234567890')]);
      expect(u.needsControllerSync, isTrue);
      expect(u.syncText, ' 7890');
      expect(eng.lastCommitted, '7890');
    });
  });

  group('LiveImeEngine (desktop unanchored mode)', () {
    test('starts cleanly empty, commits Chinese, resets cleanly on Enter', () {
      final eng = LiveImeEngine(useAnchor: false);
      expect(eng.initialText, '');

      final comp = eng.process(const LiveImeSnapshot(
        text: 'ceshi',
        composingStart: 0,
        composingEnd: 5,
      ));
      expect(comp.ops, isEmpty);
      expect(comp.composingText, 'ceshi');

      final commit = eng.process(const LiveImeSnapshot(text: '测试'));
      expect(commit.ops, [const LiveImeOp.text('测试')]);
      expect(commit.needsControllerSync, isFalse);

      final reset = eng.reset();
      expect(reset.syncText, '');
      expect(eng.lastCommitted, '');
    });
  });

  group('routeDesktopDirectImeKey', () {
    test('defers all keys to local IME while composing is active', () {
      for (final key in ['backspace', 'enter', 'space', 'arrow_down', 'escape', '1']) {
        final d = routeDesktopDirectImeKey(
          keyId: key,
          isKeyDownOrRepeat: true,
          isMacOS: false,
          composingActive: true,
          textIsEmpty: false,
          ctrl: false,
          alt: false,
          shift: false,
          command: false,
        );
        expect(d.disposition, DirectImeKeyDisposition.ignoreForLocalIme,
            reason: 'key=$key must stay with local IME while composing');
      }
    });

    test('forwards Enter and Shift+Enter to remote when not composing', () {
      final enter = routeDesktopDirectImeKey(
        keyId: 'enter',
        isKeyDownOrRepeat: true,
        isMacOS: true,
        composingActive: false,
        textIsEmpty: false,
        ctrl: false,
        alt: false,
        shift: false,
        command: false,
      );
      expect(
        enter,
        const DirectImeKeyDecision.forward(vkName: 'VK_RETURN', resetTail: true),
      );

      final shiftEnter = routeDesktopDirectImeKey(
        keyId: 'enter',
        isKeyDownOrRepeat: true,
        isMacOS: true,
        composingActive: false,
        textIsEmpty: false,
        ctrl: false,
        alt: false,
        shift: true,
        command: false,
      );
      expect(
        shiftEnter,
        const DirectImeKeyDecision.forward(
          vkName: 'VK_RETURN',
          shift: true,
          resetTail: true,
        ),
      );
    });

    test('forwards Ctrl+C and Cmd+V hotkeys to remote when not composing, consumes KeyUp', () {
      final ctrlC = routeDesktopDirectImeKey(
        keyId: 'c',
        isKeyDownOrRepeat: true,
        isMacOS: false,
        composingActive: false,
        textIsEmpty: false,
        ctrl: true,
        alt: false,
        shift: false,
        command: false,
      );
      expect(
        ctrlC,
        const DirectImeKeyDecision.forward(
          vkName: 'VK_C',
          ctrl: true,
          resetTail: true,
        ),
      );

      final ctrlCUp = routeDesktopDirectImeKey(
        keyId: 'c',
        isKeyDownOrRepeat: false,
        isMacOS: false,
        composingActive: false,
        textIsEmpty: false,
        ctrl: true,
        alt: false,
        shift: false,
        command: false,
      );
      expect(ctrlCUp, const DirectImeKeyDecision.consume());

      final cmdV = routeDesktopDirectImeKey(
        keyId: 'v',
        isKeyDownOrRepeat: true,
        isMacOS: true,
        composingActive: false,
        textIsEmpty: true,
        ctrl: false,
        alt: false,
        shift: false,
        command: true,
      );
      expect(
        cmdV,
        const DirectImeKeyDecision.forward(
          vkName: 'VK_V',
          command: true,
          resetTail: true,
        ),
      );
    });

    test('leaves OS IME switchers (Ctrl+Space, Cmd+Space, Win+Space, Win+H, bare Shift) to OS', () {
      for (final d in [
        routeDesktopDirectImeKey(
          keyId: 'space',
          isKeyDownOrRepeat: true,
          isMacOS: true,
          composingActive: false,
          textIsEmpty: true,
          ctrl: true,
          alt: false,
          shift: false,
          command: false,
        ),
        routeDesktopDirectImeKey(
          keyId: 'space',
          isKeyDownOrRepeat: true,
          isMacOS: true,
          composingActive: false,
          textIsEmpty: true,
          ctrl: false,
          alt: false,
          shift: false,
          command: true,
        ),
        routeDesktopDirectImeKey(
          keyId: 'h',
          isKeyDownOrRepeat: true,
          isMacOS: false,
          composingActive: false,
          textIsEmpty: true,
          ctrl: false,
          alt: false,
          shift: false,
          command: true,
        ),
        routeDesktopDirectImeKey(
          keyId: 'shift',
          isKeyDownOrRepeat: true,
          isMacOS: false,
          composingActive: false,
          textIsEmpty: true,
          ctrl: false,
          alt: false,
          shift: true,
          command: false,
        ),
      ]) {
        expect(d.disposition, DirectImeKeyDisposition.ignoreForLocalIme);
      }
    });

    test('handles Backspace smartly: empty -> forward, non-empty -> local tail sync, Ctrl+Backspace -> forward', () {
      final emptyBs = routeDesktopDirectImeKey(
        keyId: 'backspace',
        isKeyDownOrRepeat: true,
        isMacOS: false,
        composingActive: false,
        textIsEmpty: true,
        ctrl: false,
        alt: false,
        shift: false,
        command: false,
      );
      expect(
        emptyBs,
        const DirectImeKeyDecision.forward(vkName: 'VK_BACK', resetTail: false),
      );

      final nonEmptyBs = routeDesktopDirectImeKey(
        keyId: 'backspace',
        isKeyDownOrRepeat: true,
        isMacOS: false,
        composingActive: false,
        textIsEmpty: false,
        ctrl: false,
        alt: false,
        shift: false,
        command: false,
      );
      expect(nonEmptyBs.disposition, DirectImeKeyDisposition.ignoreForLocalIme);

      final ctrlBs = routeDesktopDirectImeKey(
        keyId: 'backspace',
        isKeyDownOrRepeat: true,
        isMacOS: false,
        composingActive: false,
        textIsEmpty: false,
        ctrl: true,
        alt: false,
        shift: false,
        command: false,
      );
      expect(
        ctrlBs,
        const DirectImeKeyDecision.forward(
          vkName: 'VK_BACK',
          ctrl: true,
          resetTail: true,
        ),
      );
    });

    test('leaves AltGraph printable combinations to local TextField', () {
      final altGrE = routeDesktopDirectImeKey(
        keyId: 'e',
        isKeyDownOrRepeat: true,
        isMacOS: false,
        composingActive: false,
        textIsEmpty: true,
        ctrl: true,
        alt: true,
        shift: false,
        command: false,
        altGraph: true,
      );
      expect(altGrE.disposition, DirectImeKeyDisposition.ignoreForLocalIme);
    });
  });
}
