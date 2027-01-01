#!/usr/bin/env python3
"""Apply the bulk-input + multi-session quick-switcher patch to an upstream RustDesk checkout.
Every step is anchored and idempotent; exits non-zero on upstream drift."""
import pathlib
import re
import shutil
import sys

up = pathlib.Path(sys.argv[1])
here = pathlib.Path(__file__).resolve().parent.parent / 'overlay'
w = up / 'flutter/lib/mobile/widgets'
for f in (
    'bulk_input.dart',
    'bulk_input_history.dart',
    'bulk_input_logic.dart',
    'mobile_ime_bar.dart',
    'multi_session_logic.dart',
    'multi_session_switcher.dart',
):
    shutil.copy(here / f, w / f)

cw = up / 'flutter/lib/common/widgets'
shutil.copy(here / 'ime_input_logic.dart', cw / 'ime_input_logic.dart')

dw = up / 'flutter/lib/desktop/widgets'
shutil.copy(here / 'desktop_floating_controls.dart', dw / 'desktop_floating_controls.dart')


def read_utf8(path: pathlib.Path) -> str:
    return path.read_text(encoding='utf-8').replace('\r\n', '\n')


def write_utf8(path: pathlib.Path, text: str) -> None:
    path.write_text(text, encoding='utf-8', newline='\n')


ffi_rs = read_utf8(up / 'src/flutter_ffi.rs')
for fn in ('pub fn session_input_string', 'pub fn session_input_key', 'pub fn set_cur_session_id'):
    if fn not in ffi_rs:
        sys.exit('ANCHOR DRIFT: missing ' + fn)


def patch_once(text: str, old: str, new: str, what: str) -> str:
    if new in text:
        return text
    if text.count(old) != 1:
        sys.exit(f'ANCHOR DRIFT: {what} (count={text.count(old)})')
    return text.replace(old, new, 1)


def replace_range_anchored(
    text: str,
    start_anchor: str,
    end_anchor: str,
    transform,
    what: str,
) -> str:
    si = text.find(start_anchor)
    if si < 0:
        sys.exit(f'ANCHOR DRIFT: start of {what}')
    ei = text.find(end_anchor, si)
    if ei < 0:
        sys.exit(f'ANCHOR DRIFT: end of {what}')
    segment = text[si:ei]
    updated = transform(segment)
    return text[:si] + updated + text[ei:]


# ==============================================================================
# 1. Patch flutter/lib/main.dart (wrap HomePage in MobileMultiSessionShell)
# ==============================================================================
main_path = up / 'flutter/lib/main.dart'
ms = read_utf8(main_path)

MAIN_IMP = "import 'mobile/widgets/multi_session_switcher.dart';\n"
if MAIN_IMP not in ms:
    ms = patch_once(
        ms,
        "import 'mobile/pages/home_page.dart';\n",
        "import 'mobile/pages/home_page.dart';\n" + MAIN_IMP,
        'main.dart home_page import',
    )

ms = patch_once(
    ms,
    "                  ? WebHomePage()\n                  : HomePage(),",
    "                  ? WebHomePage()\n                  : MobileMultiSessionShell(home: HomePage()),",
    'main.dart MobileMultiSessionShell',
)
write_utf8(main_path, ms)


# ==============================================================================
# 2. Patch flutter/lib/common.dart (connect, closeConnection, BackButton, Wakelock, msgBox)
# ==============================================================================
common_path = up / 'flutter/lib/common.dart'
cs = read_utf8(common_path)

COMMON_IMP = "import 'mobile/widgets/multi_session_switcher.dart';\n"
if COMMON_IMP not in cs:
    cs = patch_once(
        cs,
        "import 'mobile/pages/remote_page.dart';\n",
        "import 'mobile/pages/remote_page.dart';\n" + COMMON_IMP,
        'common.dart remote_page import',
    )

# 2a. closeConnection({String? id, SessionID? sessionId})
cs = patch_once(
    cs,
    """closeConnection({String? id}) {
  if (isAndroid || isIOS) {
    () async {
      await SystemChrome.setEnabledSystemUIMode(SystemUiMode.manual,
          overlays: SystemUiOverlay.values);
      gFFI.chatModel.hideChatOverlay();
      Navigator.popUntil(globalKey.currentContext!, ModalRoute.withName("/"));
      stateGlobal.isInMainPage = true;
    }();
  }""",
    """closeConnection({String? id, SessionID? sessionId}) {
  if (isAndroid || isIOS) {
    if (MobileSessionManager.instance
        .closeSession(sessionId: sessionId, id: id)) {
      return;
    }
    () async {
      await SystemChrome.setEnabledSystemUIMode(SystemUiMode.manual,
          overlays: SystemUiOverlay.values);
      gFFI.chatModel.hideChatOverlay();
      Navigator.popUntil(globalKey.currentContext!, ModalRoute.withName("/"));
      stateGlobal.isInMainPage = true;
    }();
  }""",
    'common.dart closeConnection',
)

# 2b. OverlayDialogManager BackButtonInterceptor guard for background sessions
cs = patch_once(
    cs,
    """    BackButtonInterceptor.add((stopDefaultButtonEvent, routeInfo) {
      if (backDismiss) {
        close();
      }
      return true;
    }, name: dialogTag);""",
    """    BackButtonInterceptor.add((stopDefaultButtonEvent, routeInfo) {
      if ((isAndroid || isIOS) &&
          !MobileSessionManager.instance
              .shouldInterceptBackForDialogManager(this)) {
        return false;
      }
      if (backDismiss) {
        close();
      }
      return true;
    }, name: dialogTag);""",
    'common.dart BackButtonInterceptor guard',
)

# 2c. msgBox session-scoped closeConnection
cs = patch_once(
    cs,
    """      dialogManager.dismissAll();
      closeConnection();
    }""",
    """      dialogManager.dismissAll();
      closeConnection(sessionId: sessionId);
    }""",
    'common.dart msgBox insecure closeConnection',
)

cs = patch_once(
    cs,
    """      if (!type.contains("custom") && desktopType != DesktopType.portForward) {
        closeConnection();
      }""",
    """      if (!type.contains("custom") && desktopType != DesktopType.portForward) {
        closeConnection(sessionId: sessionId);
      }""",
    'common.dart msgBox submit closeConnection',
)

# 2d. connect() -> MobileSessionManager.openOrSwitchSession on mobile
cs = patch_once(
    cs,
    """      } else {
        Navigator.push(
          context,
          MaterialPageRoute(
            builder: (BuildContext context) => RemotePage(
                id: id,
                loginMethod: loginMethod,
                password: password,
                isSharedPassword: isSharedPassword,
                forceRelay: forceRelay),
          ),
        );
      }""",
    """      } else {
        MobileSessionManager.instance.openOrSwitchSession(
          id: id,
          loginMethod: loginMethod,
          password: password,
          isSharedPassword: isSharedPassword,
          forceRelay: forceRelay,
        );
      }""",
    'common.dart connect RemotePage',
)

# 2e. WakelockManager reference counting on mobile too
cs = patch_once(
    cs,
    """    if (isDesktop) {
      _enabledKeys.add(key);
    }""",
    """    if (isDesktop || isMobile) {
      _enabledKeys.add(key);
    }""",
    'common.dart WakelockManager.enable',
)

cs = patch_once(
    cs,
    """    if (isDesktop) {
      _enabledKeys.remove(key);
      if (_enabledKeys.isNotEmpty) {
        return;
      }
    }""",
    """    if (isDesktop || isMobile) {
      _enabledKeys.remove(key);
      if (_enabledKeys.isNotEmpty) {
        return;
      }
    }""",
    'common.dart WakelockManager.disable',
)
write_utf8(common_path, cs)


# ==============================================================================
# 3. Patch flutter/lib/common/widgets/dialog.dart (pass sessionId to closeConnection)
# ==============================================================================
dlg_path = up / 'flutter/lib/common/widgets/dialog.dart'
ds = read_utf8(dlg_path)

ds = patch_once(
    ds,
    """void clientClose(SessionID sessionId, FFI ffi) async {
  if (allowAskForNoteAtEndOfConnection(ffi, true)) {
    if (await showConnEndAuditDialogCloseCanceled(ffi: ffi)) {
      return;
    }
    closeConnection();
  }""",
    """void clientClose(SessionID sessionId, FFI ffi) async {
  if (allowAskForNoteAtEndOfConnection(ffi, true)) {
    if (await showConnEndAuditDialogCloseCanceled(ffi: ffi)) {
      return;
    }
    closeConnection(sessionId: sessionId);
  }""",
    'dialog.dart clientClose',
)

ds = patch_once(
    ds,
    """void wrongPasswordDialog(SessionID sessionId,
    OverlayDialogManager dialogManager, type, title, text) {
  dialogManager.dismissAll();
  dialogManager.show((setState, close, context) {
    cancel() {
      close();
      closeConnection();
    }""",
    """void wrongPasswordDialog(SessionID sessionId,
    OverlayDialogManager dialogManager, type, title, text) {
  dialogManager.dismissAll();
  dialogManager.show((setState, close, context) {
    cancel() {
      close();
      closeConnection(sessionId: sessionId);
    }""",
    'dialog.dart wrongPasswordDialog',
)

ds = patch_once(
    ds,
    """  dialogManager.dismissAll();
  dialogManager.show((setState, close, context) {
    cancel() {
      close();
      closeConnection();
    }""",
    """  dialogManager.dismissAll();
  dialogManager.show((setState, close, context) {
    cancel() {
      close();
      closeConnection(sessionId: sessionId);
    }""",
    'dialog.dart _connectDialog cancel',
)

ds = patch_once(
    ds,
    """        dialogManager.showLoading(translate('Logging in...'),
            onCancel: closeConnection);""",
    """        dialogManager.showLoading(translate('Logging in...'),
            onCancel: () => closeConnection(sessionId: sessionId));""",
    'dialog.dart _connectDialog loading cancel',
)

ds = patch_once(
    ds,
    """void showWaitAcceptDialog(SessionID sessionId, String type, String title,
    String text, OverlayDialogManager dialogManager) {
  dialogManager.dismissAll();
  dialogManager.show((setState, close, context) {
    onCancel() {
      closeConnection();
    }""",
    """void showWaitAcceptDialog(SessionID sessionId, String type, String title,
    String text, OverlayDialogManager dialogManager) {
  dialogManager.dismissAll();
  dialogManager.show((setState, close, context) {
    onCancel() {
      closeConnection(sessionId: sessionId);
    }""",
    'dialog.dart showWaitAcceptDialog',
)

ds = patch_once(
    ds,
    """void enter2FaDialog(
    SessionID sessionId, OverlayDialogManager dialogManager) async {
  final controller = TextEditingController();
  final RxBool submitReady = false.obs;
  final RxBool trustThisDevice = false.obs;

  dialogManager.dismissAll();
  dialogManager.show((setState, close, context) {
    cancel() {
      close();
      closeConnection();
    }

    submit() {
      gFFI.send2FA(sessionId, controller.text.trim(), trustThisDevice.value);
      close();
      dialogManager.showLoading(translate('Logging in...'),
          onCancel: closeConnection);
    }""",
    """void enter2FaDialog(
    SessionID sessionId, OverlayDialogManager dialogManager) async {
  final controller = TextEditingController();
  final RxBool submitReady = false.obs;
  final RxBool trustThisDevice = false.obs;

  dialogManager.dismissAll();
  dialogManager.show((setState, close, context) {
    cancel() {
      close();
      closeConnection(sessionId: sessionId);
    }

    submit() {
      gFFI.send2FA(sessionId, controller.text.trim(), trustThisDevice.value);
      close();
      dialogManager.showLoading(translate('Logging in...'),
          onCancel: () => closeConnection(sessionId: sessionId));
    }""",
    'dialog.dart enter2FaDialog',
)
write_utf8(dlg_path, ds)


# ==============================================================================
# 4. Patch flutter/lib/models/model.dart (pass sessionId in FfiModel dialogs)
# ==============================================================================
model_path = up / 'flutter/lib/models/model.dart'
mds = read_utf8(model_path)

mds = replace_range_anchored(
    mds,
    '  showMsgBox(SessionID sessionId, String type, String title, String text,',
    '  void showPrivacyFailedDialog(',
    lambda seg: seg.replace(
        'closeConnection();', 'closeConnection(sessionId: sessionId);'
    ).replace(
        'onCancel: closeConnection);',
        'onCancel: () => closeConnection(sessionId: sessionId));',
    ),
    'model.dart FfiModel closeConnection sessionId',
)
write_utf8(model_path, mds)


# ==============================================================================
# 5. Patch flutter/lib/mobile/pages/remote_page.dart (per-session FFI + capsule + bulk)
# ==============================================================================
p = up / 'flutter/lib/mobile/pages/remote_page.dart'
s = read_utf8(p)

for imp in (
    "import 'package:flutter_hbb/mobile/widgets/bulk_input.dart';\n",
    "import 'package:flutter_hbb/mobile/widgets/mobile_ime_bar.dart';\n",
    "import 'package:flutter_hbb/mobile/widgets/multi_session_switcher.dart';\n",
):
    if imp not in s:
        s = patch_once(
            s,
            "import 'package:flutter/material.dart';\n",
            "import 'package:flutter/material.dart';\n" + imp,
            'remote_page.dart import ' + imp.strip(),
        )

# 5a. RemotePage widget constructor & fields: accept optional sessionId & ffi
s = patch_once(
    s,
    """class RemotePage extends StatefulWidget {
  RemotePage(
      {Key? key,
      required this.id,
      this.loginMethod = '',
      this.password,
      this.isSharedPassword,
      this.forceRelay})
      : super(key: key);

  final String id;
  final String loginMethod;
  final String? password;
  final bool? isSharedPassword;
  final bool? forceRelay;

  @override
  State<RemotePage> createState() => _RemotePageState(id);
}""",
    """class RemotePage extends StatefulWidget {
  RemotePage(
      {Key? key,
      required this.id,
      this.sessionId,
      this.ffi,
      this.loginMethod = '',
      this.password,
      this.isSharedPassword,
      this.forceRelay})
      : super(key: key);

  final String id;
  final SessionID? sessionId;
  final FFI? ffi;
  final String loginMethod;
  final String? password;
  final bool? isSharedPassword;
  final bool? forceRelay;

  @override
  State<RemotePage> createState() => _RemotePageState(id, ffi);
}""",
    'remote_page.dart RemotePage constructor',
)

# 5b. _RemotePageState fields, constructor, initState, dispose, lifecycle
s = patch_once(
    s,
    """  InputModel get inputModel => gFFI.inputModel;
  SessionID get sessionId => gFFI.sessionId;

  final TextEditingController _textController =
      TextEditingController(text: initText);

  _RemotePageState(String id) {
    initSharedStates(id);
    gFFI.chatModel.voiceCallStatus.value = VoiceCallStatus.notStarted;
    gFFI.dialogManager.loadMobileActionsOverlayVisible();
  }""",
    """  late final FFI _ffi;
  bool get _isDedicatedSession => !identical(_ffi, gFFI);
  bool get _isForegroundSession =>
      !_isDedicatedSession ||
      MobileSessionManager.instance.isForegroundSession(sessionId);

  InputModel get inputModel => _ffi.inputModel;
  SessionID get sessionId => _ffi.sessionId;

  final TextEditingController _textController =
      TextEditingController(text: initText);

  _RemotePageState(String id, FFI? sessionFfi) {
    _ffi = sessionFfi ?? gFFI;
    initSharedStates(id);
    _ffi.chatModel.voiceCallStatus.value = VoiceCallStatus.notStarted;
    _ffi.dialogManager.loadMobileActionsOverlayVisible();
  }""",
    'remote_page.dart _RemotePageState setup',
)

# Guard global updateEventListener so dedicated sessions do NOT hijack gFFI server events
s = patch_once(
    s,
    "    gFFI.ffiModel.updateEventListener(sessionId, widget.id);\n",
    "    if (!_isDedicatedSession) {\n      gFFI.ffiModel.updateEventListener(sessionId, widget.id);\n    }\n",
    'remote_page.dart updateEventListener guard',
)

# Pass sessionId on loading cancel
s = patch_once(
    s,
    """      gFFI.dialogManager
          .showLoading(translate('Connecting...'), onCancel: closeConnection);""",
    """      _ffi.dialogManager.showLoading(translate('Connecting...'),
          onCancel: () => closeConnection(sessionId: sessionId));""",
    'remote_page.dart Connecting loading cancel',
)

# Guard dispose() so closing one session while another session is foregrounded
# does NOT restore system bars or force-enable Android soft keyboard over the active session!
s = patch_once(
    s,
    """    await gFFI.invokeMethod("enable_soft_keyboard", true);
    _mobileFocusNode.dispose();
    _physicalFocusNode.dispose();
    clearWaylandKeyboardPromptSuppressedForConnection(sessionId.toString());
    _waylandKeyboardGateWorker?.dispose();
    inputModel.keyboardInputAllowed = true;
    await gFFI.close();
    _timer?.cancel();
    _iosKeyboardWorkaroundTimer?.cancel();
    gFFI.dialogManager.dismissAll();
    await SystemChrome.setEnabledSystemUIMode(SystemUiMode.manual,
        overlays: SystemUiOverlay.values);""",
    """    if (!MobileSessionManager.instance.hasForegroundSession) {
      await _ffi.invokeMethod("enable_soft_keyboard", true);
    }
    _mobileFocusNode.dispose();
    _physicalFocusNode.dispose();
    clearWaylandKeyboardPromptSuppressedForConnection(sessionId.toString());
    _waylandKeyboardGateWorker?.dispose();
    inputModel.keyboardInputAllowed = true;
    await _ffi.close();
    _timer?.cancel();
    _iosKeyboardWorkaroundTimer?.cancel();
    _ffi.dialogManager.dismissAll();
    if (!MobileSessionManager.instance.hasForegroundSession) {
      await SystemChrome.setEnabledSystemUIMode(SystemUiMode.manual,
          overlays: SystemUiOverlay.values);
    }""",
    'remote_page.dart dispose multi-session guard',
)

# Guard didChangeAppLifecycleState so only foreground session syncs clipboard
s = patch_once(
    s,
    """  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      trySyncClipboard();
    }
  }""",
    """  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed && _isForegroundSession) {
      trySyncClipboard();
    }
  }""",
    'remote_page.dart didChangeAppLifecycleState guard',
)

# Guard _handleLocalKeyEvent so backgrounded sessions don't receive hardware keystrokes
s = patch_once(
    s,
    """  bool _handleLocalKeyEvent(KeyEvent event) => handleMobileLocalKeyEvent(event,
      remoteFocused: _physicalFocusNode.hasPrimaryFocus, inputModel: inputModel);""",
    """  bool _handleLocalKeyEvent(KeyEvent event) => !_isForegroundSession
      ? false
      : handleMobileLocalKeyEvent(event,
          remoteFocused: _physicalFocusNode.hasPrimaryFocus,
          inputModel: inputModel);""",
    'remote_page.dart _handleLocalKeyEvent guard',
)

# Wrap RemotePage.build in per-session MultiProvider + AnimatedBuilder(_ffi.ffiModel)
# + persistent SessionBlockableOverlay so ImagePaint/CursorPaint/dialogs stay isolated
# per session while setState() and _ffi.ffiModel updates rebuild Scaffold/BottomAppBar/FAB.
if '/*multi_session_providers*/' not in s:
    s = patch_once(
        s,
        """    return WillPopScope(
      onWillPop: () async {
        clientClose(sessionId, gFFI);
        return false;
      },
      child: Scaffold(""",
        """    return MultiProvider(
      /*multi_session_providers*/
      providers: [
        ChangeNotifierProvider.value(value: _ffi.ffiModel),
        ChangeNotifierProvider.value(value: _ffi.imageModel),
        ChangeNotifierProvider.value(value: _ffi.cursorModel),
        ChangeNotifierProvider.value(value: _ffi.canvasModel),
        ChangeNotifierProvider.value(value: _ffi.recordingModel),
      ],
      child: AnimatedBuilder(
        animation: _ffi.ffiModel,
        builder: (context, _) => SessionBlockableOverlay(
          state: _blockableOverlayState,
          underlying: WillPopScope(
            onWillPop: () async {
              clientClose(sessionId, _ffi);
              return false;
            },
            child: Scaffold(""",
        'remote_page.dart MultiProvider + SessionBlockableOverlay open',
    )
    s = patch_once(
        s,
        """                })
              ],
            )),
          )),
    );
  }""",
        """                })
              ],
            )),
          )),
          ),
        ),
      ),
    );
  }""",
        'remote_page.dart MultiProvider + SessionBlockableOverlay close',
    )

# Since BlockableOverlay now wraps the whole page permanently (matching Desktop RemotePage),
# replace emptyOverlay(MyTheme.canvasColor) in bottomNavigationBar with simple Container(color: MyTheme.canvasColor)
# so GlobalKey(_blockableOverlayState.key) is never duplicated or unmounted!
if '/*multi_session_bottom_nav*/' not in s:
    s = patch_once(
        s,
        """          bottomNavigationBar: Obx(() => Stack(
                alignment: Alignment.bottomCenter,
                children: [
                  gFFI.ffiModel.pi.isSet.isTrue &&
                          gFFI.ffiModel.waitForFirstImage.isTrue
                      ? emptyOverlay(MyTheme.canvasColor)
                      : () {
                          gFFI.ffiModel.tryShowAndroidActionsOverlay();
                          return Offstage();
                        }(),
                  _bottomWidget(),
                  gFFI.ffiModel.pi.isSet.isFalse
                      ? emptyOverlay(MyTheme.canvasColor)
                      : Offstage(),
                ],
              )),""",
        """          bottomNavigationBar: Obx(() => Stack(
                /*multi_session_bottom_nav*/
                alignment: Alignment.bottomCenter,
                children: [
                  _ffi.ffiModel.pi.isSet.isTrue &&
                          _ffi.ffiModel.waitForFirstImage.isTrue
                      ? Container(color: MyTheme.canvasColor)
                      : () {
                          _ffi.ffiModel.tryShowAndroidActionsOverlay();
                          return Offstage();
                        }(),
                  _bottomWidget(),
                  _ffi.ffiModel.pi.isSet.isFalse
                      ? Container(color: MyTheme.canvasColor)
                      : Offstage(),
                ],
              )),""",
        'remote_page.dart bottomNavigationBar overlay fix',
    )

# Pass _ffi to KeyHelpTools and showOptions and sendPrompt
s = patch_once(
    s,
    "showOptions(context, widget.id, gFFI.dialogManager);",
    "showOptions(context, widget.id, _ffi.dialogManager, ffi: _ffi);",
    'remote_page.dart showOptions call',
)

if 'ffi: _ffi,\n' not in s:
    kh_re = re.compile(
        r'(^[ \t]*return KeyHelpTools\(\n)([ \t]*)(keyboardIsVisible: keyboardVisibilityController\.isVisible &&\n'
        r'[ \t]*\(_showEdit \|\| chatKeyboardRequested\),\n'
        r'[ \t]*showGestureHelp: _showGestureHelp\);)',
        re.M,
    )
    m_kh = kh_re.search(s)
    if not m_kh:
        sys.exit('ANCHOR DRIFT: remote_page.dart KeyHelpTools call')
    s = (
        s[: m_kh.start()]
        + m_kh.group(1)
        + m_kh.group(2)
        + 'ffi: _ffi,\n'
        + m_kh.group(2)
        + m_kh.group(3)
        + s[m_kh.end() :]
    )

# Replace remaining gFFI -> _ffi inside _RemotePageState
def _rewrite_remote_page_state(seg: str) -> str:
    kept = (
        ('!identical(_ffi, gFFI)', '__KEEP_IDENTICAL_GFFI__'),
        ('sessionFfi ?? gFFI', '__KEEP_SESSION_FALLBACK_GFFI__'),
        ('gFFI.ffiModel.updateEventListener(sessionId, widget.id);', '__KEEP_GLOBAL_LISTENER__'),
    )
    for orig, token in kept:
        seg = seg.replace(orig, token)
    seg = seg.replace('gFFI', '_ffi')
    seg = seg.replace('Provider.of<FfiModel>(context)', '_ffi.ffiModel')
    for orig, token in kept:
        seg = seg.replace(token, orig)
    return seg


s = replace_range_anchored(
    s,
    'class _RemotePageState extends State<RemotePage>',
    'class KeyHelpTools extends StatefulWidget {',
    _rewrite_remote_page_state,
    'remote_page.dart _RemotePageState gFFI -> _ffi',
)

# Patch KeyHelpTools, showOptions, and sendPrompt to use session FFI instead of gFFI
s = patch_once(
    s,
    """class KeyHelpTools extends StatefulWidget {
  final bool keyboardIsVisible;
  final bool showGestureHelp;

  /// need to show by external request, etc [keyboardIsVisible] or [changeTouchMode]
  bool get requestShow => keyboardIsVisible || showGestureHelp;

  KeyHelpTools(
      {required this.keyboardIsVisible, required this.showGestureHelp});""",
    """class KeyHelpTools extends StatefulWidget {
  final FFI? ffi;
  final bool keyboardIsVisible;
  final bool showGestureHelp;

  /// need to show by external request, etc [keyboardIsVisible] or [changeTouchMode]
  bool get requestShow => keyboardIsVisible || showGestureHelp;

  KeyHelpTools(
      {this.ffi,
      required this.keyboardIsVisible,
      required this.showGestureHelp});""",
    'remote_page.dart KeyHelpTools definition',
)

s = patch_once(
    s,
    "  InputModel get inputModel => gFFI.inputModel;",
    "  FFI get _ffi => widget.ffi ?? gFFI;\n  InputModel get inputModel => _ffi.inputModel;",
    'remote_page.dart _KeyHelpToolsState _ffi getter',
)

s = replace_range_anchored(
    s,
    'class _KeyHelpToolsState extends State<KeyHelpTools> {',
    'class ImagePaint extends StatelessWidget {',
    lambda seg: seg.replace('widget.ffi ?? gFFI', '__W_FFI__')
    .replace('gFFI', '_ffi')
    .replace('__W_FFI__', 'widget.ffi ?? gFFI')
    .replace("sendPrompt(isMac, 'VK_C')", "sendPrompt(isMac, 'VK_C', ffi: _ffi)")
    .replace("sendPrompt(isMac, 'VK_V')", "sendPrompt(isMac, 'VK_V', ffi: _ffi)")
    .replace("sendPrompt(isMac, 'VK_S')", "sendPrompt(isMac, 'VK_S', ffi: _ffi)"),
    'remote_page.dart _KeyHelpToolsState gFFI -> _ffi',
)

s = patch_once(
    s,
    """void showOptions(
    BuildContext context, String id, OverlayDialogManager dialogManager) async {""",
    """void showOptions(
    BuildContext context, String id, OverlayDialogManager dialogManager,
    {FFI? ffi}) async {
  final sessionFfi = ffi ?? gFFI;""",
    'remote_page.dart showOptions signature',
)

s = replace_range_anchored(
    s,
    '  final sessionFfi = ffi ?? gFFI;\n',
    'TTextMenu? getVirtualDisplayMenu(FFI ffi, String id) {',
    lambda seg: seg.replace('final sessionFfi = ffi ?? gFFI;', '__S_FFI__')
    .replace('gFFI', 'sessionFfi')
    .replace('__S_FFI__', 'final sessionFfi = ffi ?? gFFI;'),
    'remote_page.dart showOptions body gFFI -> sessionFfi',
)

s = patch_once(
    s,
    """void sendPrompt(bool isMac, String key) {
  final old = isMac ? gFFI.inputModel.command : gFFI.inputModel.ctrl;
  if (isMac) {
    gFFI.inputModel.command = true;
  } else {
    gFFI.inputModel.ctrl = true;
  }
  gFFI.inputModel.inputKey(key);
  if (isMac) {
    gFFI.inputModel.command = old;
  } else {
    gFFI.inputModel.ctrl = old;
  }
}""",
    """void sendPrompt(bool isMac, String key, {FFI? ffi}) {
  final target = (ffi ?? gFFI).inputModel;
  final old = isMac ? target.command : target.ctrl;
  if (isMac) {
    target.command = true;
  } else {
    target.ctrl = true;
  }
  target.inputKey(key);
  if (isMac) {
    target.command = old;
  } else {
    target.ctrl = old;
  }
}""",
    'remote_page.dart sendPrompt',
)

# 5c. Mount BulkInputButton + SessionSwitcherCapsule as top-layer siblings ABOVE
# RawTouchGestureDetectorRegion inside LayoutBuilder + Stack(fit: StackFit.expand)
# so: (1) touch/drag events NEVER compete with CustomTouchGestureRecognizer or
# leak into remote mouse input, (2) they always sit above FloatingWheel /
# FloatingMouse, and (3) viewportSize reflects the exact body height minus bars.
if '/*multi_session_floating_layer*/' not in s:
    body_154 = """                              return Container(
                                color: MyTheme.canvasColor,
                                child: withKeyHelpTools(
                                    inputModel.isPhysicalMouse.value
                                        ? getBodyForMobile()
                                        : RawTouchGestureDetectorRegion(
                                            child: getBodyForMobile(),
                                            ffi: _ffi,
                                          )),
                              );"""
    body_153 = """                              return Container(
                                color: MyTheme.canvasColor,
                                child: inputModel.isPhysicalMouse.value
                                    ? getBodyForMobile()
                                    : RawTouchGestureDetectorRegion(
                                        child: getBodyForMobile(),
                                        ffi: _ffi,
                                      ),
                              );"""
    if body_154 in s:
        target_old = body_154
        inner_child = """withKeyHelpTools(
                                            inputModel.isPhysicalMouse.value
                                                ? getBodyForMobile()
                                                : RawTouchGestureDetectorRegion(
                                                    child: getBodyForMobile(),
                                                    ffi: _ffi,
                                                  ))"""
    elif body_153 in s:
        target_old = body_153
        inner_child = """inputModel.isPhysicalMouse.value
                                            ? getBodyForMobile()
                                            : RawTouchGestureDetectorRegion(
                                                child: getBodyForMobile(),
                                                ffi: _ffi,
                                              )"""
    else:
        sys.exit('ANCHOR DRIFT: remote_page.dart floating layer body')

    s = patch_once(
        s,
        target_old,
        f"""                              return Container(
                                color: MyTheme.canvasColor,
                                child: LayoutBuilder(
                                  /*multi_session_floating_layer*/
                                  builder: (layerCtx, constraints) {{
                                    final vpSize = constraints.biggest;
                                    return Stack(
                                      fit: StackFit.expand,
                                      children: [
                                        Listener(
                                          behavior: HitTestBehavior.translucent,
                                          onPointerDown: (_) =>
                                              _mobileIme.onRemoteCursorMoved(
                                                  _textController),
                                          child: {inner_child},
                                        ),
                                        MobileImeFloatingBar(
                                          controller: _mobileIme,
                                          textController: _textController,
                                          ffi: _ffi,
                                          visible:
                                              _showEdit && !bulkInputActive,
                                        ),
                                        BulkInputButton(
                                          ffi: _ffi,
                                          viewportSize: vpSize,
                                          onAcquireKeyboard: () {{
                                            _timer?.cancel();
                                            _iosKeyboardWorkaroundTimer
                                                ?.cancel();
                                            _mobileIme.resetController(
                                                _textController);
                                            if (_showEdit) {{
                                              setState(() => _showEdit = false);
                                            }}
                                            _mobileFocusNode.unfocus();
                                          }},
                                        ),
                                        SessionSwitcherCapsule(
                                          ffi: _ffi,
                                          viewportSize: vpSize,
                                          onAcquireKeyboard: () {{
                                            _timer?.cancel();
                                            _iosKeyboardWorkaroundTimer
                                                ?.cancel();
                                            _mobileIme.resetController(
                                                _textController);
                                            if (_showEdit) {{
                                              setState(() => _showEdit = false);
                                            }}
                                            _mobileFocusNode.unfocus();
                                          }},
                                        ),
                                      ],
                                    );
                                  }},
                                ),
                              );""",
        'remote_page.dart floating layer above RawTouchGestureDetectorRegion',
    )

# Expose Switch / Home action chips in BlockableOverlay's upperLayer while waiting for
# connection / password / 2FA so the user can always switch back to other live sessions
# or minimize to Home even if a dialog is currently blocking the screen!
if '/*multi_session_connecting_capsule*/' not in s:
    s = patch_once(
        s,
        """        builder: (context, _) => SessionBlockableOverlay(
          state: _blockableOverlayState,
          underlying: WillPopScope(""",
        """        builder: (context, _) => SessionBlockableOverlay(
          state: _blockableOverlayState,
          /*multi_session_connecting_capsule*/
          upperLayerBuilder: (ctx) => Obx(() {
            if (_ffi.ffiModel.waitForFirstImage.isFalse) {
              return const Offstage();
            }
            return Positioned(
              top: 0,
              right: 0,
              child: SafeArea(
                child: Padding(
                  padding: const EdgeInsets.all(10),
                  child: Material(
                    color: Colors.transparent,
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        if (MobileSessionManager.instance.count > 1)
                          Padding(
                            padding: const EdgeInsets.only(right: 8),
                            child: ActionChip(
                              backgroundColor: Colors.black87,
                              avatar: const Icon(Icons.swap_horiz,
                                  color: Colors.lightBlueAccent, size: 16),
                              label: Text(
                                'Switch (${MobileSessionManager.instance.count})',
                                style: const TextStyle(
                                    color: Colors.white, fontSize: 12),
                              ),
                              onPressed: MobileSessionManager
                                  .instance.switchToPreviousUsed,
                            ),
                          ),
                        ActionChip(
                          backgroundColor: Colors.black87,
                          avatar: const Icon(Icons.home_outlined,
                              color: Colors.white70, size: 16),
                          label: const Text(
                            'Home',
                            style:
                                TextStyle(color: Colors.white, fontSize: 12),
                          ),
                          onPressed:
                              MobileSessionManager.instance.minimizeToHome,
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            );
          }),
        underlying: WillPopScope(""",
        'remote_page.dart connecting switcher upperLayer',
    )

# 5d. Keyboard-ownership guards (prevent soft keyboard race when BulkInput or Switcher sheet is open)
G = '/*bulk*/'


def guard(sig: str, line: str) -> None:
    global s
    if G in s.split(sig, 1)[-1][:160]:
        return
    s = patch_once(s, sig + '\n', sig + '\n' + line + ' ' + G + '\n', sig)


guard(
    '  void onSoftKeyboardChanged(bool visible) {',
    '    if (!mounted || !_isForegroundSession || bulkInputActive) return;',
)
guard(
    '  void _openKeyboardUnlocked() {',
    '    if (!mounted || !_isForegroundSession || bulkInputActive) return;',
)
guard(
    'void _disableAndroidSoftKeyboard({bool? isKeyboardVisible}) {',
    '  if (bulkInputActive) return;',
)

gate = (
    '    // Ensure soft keyboard is not active before user confirms.\n'
    '    _showEdit = false;\n'
)
if gate + '    if (bulkInputActive) {' not in s:
    s = patch_once(
        s,
        gate,
        gate
        + '    if (bulkInputActive) {\n      setState(() {});\n      return;\n    }\n',
        'wayland gate',
    )

# 5e. Unified Mobile Live IME engine (replaces `'1' * 1024` length-diff handler)
if 'final MobileImeSessionController _mobileIme' not in s:
    s = patch_once(
        s,
        "  String _value = '';\n",
        "  final MobileImeSessionController _mobileIme =\n"
        "      MobileImeSessionController();\n",
        'mobile remote_page.dart _mobileIme field',
    )

if '/*mobile_live_ime_handler*/' not in s:
    s = replace_range_anchored(
        s,
        '  void _handleIOSSoftKeyboardInput(String newValue) {\n',
        '  void inputChar(String char) {\n',
        lambda _: (
            '  // handle mobile virtual keyboard /*mobile_live_ime_handler*/\n'
            '  void handleSoftKeyboardInput(String newValue) {\n'
            '    if (!inputModel.keyboardInputAllowed) {\n'
            '      return;\n'
            '    }\n'
            '    _mobileIme.handleChanged(_textController, _ffi);\n'
            '  }\n\n'
        ),
        'mobile remote_page.dart handleSoftKeyboardInput',
    )

if '_mobileIme.resetController(_textController);' not in s.split('void _openKeyboardUnlocked()', 1)[-1][:500]:
    s = patch_once(
        s,
        "    // destroy first, so that our _value trick can work\n"
        "    _value = initText;\n"
        "    _textController.text = _value;\n",
        "    // Reset live IME engine cleanly to neutral anchor before showing.\n"
        "    _mobileIme.resetController(_textController);\n",
        'mobile remote_page.dart _openKeyboardUnlocked resetController',
    )

if '/*mobile_ime_hide_reset*/' not in s:
    s = patch_once(
        s,
        "    if (!visible) {\n"
        "      SystemChrome.setEnabledSystemUIMode(SystemUiMode.manual, overlays: []);\n",
        "    if (!visible) {\n"
        "      _mobileIme.resetController(_textController); /*mobile_ime_hide_reset*/\n"
        "      SystemChrome.setEnabledSystemUIMode(SystemUiMode.manual, overlays: []);\n",
        'mobile remote_page.dart onSoftKeyboardChanged hide reset',
    )

if '/*mobile_ime_fab_reset*/' not in s:
    s = patch_once(
        s,
        "                      if (keyboardIsVisible) {\n"
        "                        _showEdit = false;\n",
        "                      if (keyboardIsVisible) {\n"
        "                        _showEdit = false;\n"
        "                        _mobileIme.resetController(_textController); /*mobile_ime_fab_reset*/\n",
        'mobile remote_page.dart FAB hide reset',
    )

if '_mobileIme.handleFallbackKeyEvent(' not in s:
    s = patch_once(
        s,
        "                  : TextFormField(\n"
        "                      textInputAction: TextInputAction.newline,",
        "                  : Focus(\n"
        "                      skipTraversal: true,\n"
        "                      onKeyEvent: (_, e) => _mobileIme.handleFallbackKeyEvent(\n"
        "                          e, _textController, _ffi),\n"
        "                      child: TextFormField(\n"
        "                      textInputAction: TextInputAction.newline,",
        'mobile remote_page.dart wrap hidden TextFormField Focus open',
    )
    s = patch_once(
        s,
        "                      onChanged: handleSoftKeyboardInput,\n"
        "                    ).workaroundFreezeLinuxMint(),",
        "                      onChanged: handleSoftKeyboardInput,\n"
        "                    ).workaroundFreezeLinuxMint()),",
        'mobile remote_page.dart wrap hidden TextFormField Focus close',
    )

write_utf8(p, s)

# ==============================================================================
# 6. Patch flutter/lib/desktop/pages/remote_page.dart (Windows / macOS floating
#    BulkInputButton + Direct Local IME + SessionSwitcherCapsule)
# ==============================================================================
dp = up / 'flutter/lib/desktop/pages/remote_page.dart'
ds_remote = read_utf8(dp)

DESKTOP_IMP = "import '../widgets/desktop_floating_controls.dart';\n"
if DESKTOP_IMP not in ds_remote:
    ds_remote = patch_once(
        ds_remote,
        "import '../widgets/tabbar_widget.dart';\n",
        "import '../widgets/tabbar_widget.dart';\n" + DESKTOP_IMP,
        'desktop remote_page.dart desktop_floating_controls import',
    )

if 'final ValueNotifier<bool> _directImeActive' not in ds_remote:
    ds_remote = patch_once(
        ds_remote,
        '  final FocusNode _rawKeyFocusNode = FocusNode(debugLabel: "rawkeyFocusNode");\n',
        '  final FocusNode _rawKeyFocusNode = FocusNode(debugLabel: "rawkeyFocusNode");\n'
        '  final ValueNotifier<bool> _directImeActive = ValueNotifier<bool>(false);\n'
        '  final ValueNotifier<int> _directImeResetTick = ValueNotifier<int>(0);\n'
        '  final ValueNotifier<int> _directImeFocusTick = ValueNotifier<int>(0);\n',
        'desktop remote_page.dart _directImeActive fields',
    )

if '!_directImeActive.value' not in ds_remote:
    ds_remote = patch_once(
        ds_remote,
        "  bool get _windowsCanFocusRemoteInput =>\n"
        "      _isSelectedTab && _blockableOverlayState.middleBlocked.isFalse;",
        "  bool get _windowsCanFocusRemoteInput =>\n"
        "      _isSelectedTab &&\n"
        "      _blockableOverlayState.middleBlocked.isFalse &&\n"
        "      !_directImeActive.value;",
        'desktop remote_page.dart _windowsCanFocusRemoteInput guard',
    )
    ds_remote = patch_once(
        ds_remote,
        "    final shouldFocus = lifecycleAllowsInput &&\n"
        "        _isMacOSKeyboardContextActive &&\n"
        "        !_macOSInputSuppressed &&\n"
        "        _blockableOverlayState.middleBlocked.isFalse &&",
        "    final shouldFocus = lifecycleAllowsInput &&\n"
        "        _isMacOSKeyboardContextActive &&\n"
        "        !_macOSInputSuppressed &&\n"
        "        !_directImeActive.value &&\n"
        "        _blockableOverlayState.middleBlocked.isFalse &&",
        'desktop remote_page.dart _syncMacOSKeyboardGrab guard',
    )
    ds_remote = patch_once(
        ds_remote,
        "    stateGlobal.isFocused.value = false;\n"
        "    _syncMacOSKeyboardGrab();",
        "    stateGlobal.isFocused.value = false;\n"
        "    if (_directImeActive.value) _directImeResetTick.value++;\n"
        "    _syncMacOSKeyboardGrab();",
        'desktop remote_page.dart onWindowBlur direct IME reset',
    )
    ds_remote = patch_once(
        ds_remote,
        "    _syncMacOSKeyboardGrab(reassert: true, allowInactiveLifecycle: true);\n"
        "  }\n\n"
        "  @override\n"
        "  void onWindowRestore()",
        "    _syncMacOSKeyboardGrab(reassert: true, allowInactiveLifecycle: true);\n"
        "    if (_directImeActive.value &&\n"
        "        _isSelectedTab &&\n"
        "        _blockableOverlayState.middleBlocked.isFalse) {\n"
        "      _directImeFocusTick.value++;\n"
        "    }\n"
        "  }\n\n"
        "  @override\n"
        "  void onWindowRestore()",
        'desktop remote_page.dart onWindowFocus direct IME refocus',
    )
    ds_remote = patch_once(
        ds_remote,
        "    } else {\n"
        "      if (!_rawKeyFocusNode.hasFocus) {\n"
        "        _rawKeyFocusNode.requestFocus();\n"
        "      }\n"
        "      _ffi.inputModel.enterOrLeave(true);\n"
        "    }",
        "    } else if (!_directImeActive.value) {\n"
        "      if (!_rawKeyFocusNode.hasFocus) {\n"
        "        _rawKeyFocusNode.requestFocus();\n"
        "      }\n"
        "      _ffi.inputModel.enterOrLeave(true);\n"
        "    }",
        'desktop remote_page.dart enterView direct IME guard',
    )
    ds_remote = patch_once(
        ds_remote,
        "        if (isMacOS) {\n"
        "          // Regions without matching enter/exit callbacks cannot safely own",
        "        if (_directImeActive.value) {\n"
        "          // Keep rdev::grab paused so mouse clicks work on remote while\n"
        "          // local Direct IME keeps keyboard focus & resets its tail.\n"
        "          _directImeResetTick.value++;\n"
        "          _directImeFocusTick.value++;\n"
        "        } else if (isMacOS) {\n"
        "          // Regions without matching enter/exit callbacks cannot safely own",
        'desktop remote_page.dart onPointerDown direct IME mouse passthrough',
    )

if '_directImeActive.dispose();' not in ds_remote:
    ds_remote = patch_once(
        ds_remote,
        "    _rawKeyFocusNode.dispose();\n",
        "    _rawKeyFocusNode.dispose();\n"
        "    _directImeActive.dispose();\n"
        "    _directImeResetTick.dispose();\n"
        "    _directImeFocusTick.dispose();\n",
        'desktop remote_page.dart dispose direct IME notifiers',
    )

if 'void _setDirectImeActive(bool active)' not in ds_remote:
    ds_remote = patch_once(
        ds_remote,
        """  Widget emptyOverlay() => BlockableOverlay(""",
        """  void _setDirectImeActive(bool active) {
    if (_directImeActive.value == active) return;
    _directImeActive.value = active;
    _directImeResetTick.value++;
    if (active) {
      if (_rawKeyFocusNode.hasFocus) {
        _rawKeyFocusNode.unfocus();
      }
      if (isMacOS) {
        _syncMacOSKeyboardGrab();
      } else {
        _ffi.inputModel.enterOrLeave(false);
      }
      _directImeFocusTick.value++;
    } else {
      if (!mounted || _blockableOverlayState.middleBlocked.isTrue) return;
      if (isMacOS) {
        _macOSLocalFocusLost = false;
        _syncMacOSKeyboardGrab(reassert: true, allowInactiveLifecycle: true);
      } else if (isWindows) {
        if (!_isWindowBlur && _windowsCanFocusRemoteInput) {
          _rawKeyFocusNode.requestFocus();
        }
      } else if (_isSelectedTab) {
        _rawKeyFocusNode.requestFocus();
        _ffi.inputModel.enterOrLeave(true);
      }
    }
  }

  void _beginBulkLocalInput() {
    _directImeResetTick.value++;
    _blockableOverlayState.setMiddleBlocked(true);
    if (_rawKeyFocusNode.hasFocus) {
      _rawKeyFocusNode.unfocus();
    }
    if (isMacOS) {
      _syncMacOSKeyboardGrab();
    } else {
      _ffi.inputModel.enterOrLeave(false);
    }
  }

  void _endBulkLocalInput() {
    _blockableOverlayState.setMiddleBlocked(false);
    if (!mounted) return;
    if (_directImeActive.value) {
      _directImeFocusTick.value++;
      return;
    }
    if (isMacOS) {
      _macOSLocalFocusLost = false;
      _syncMacOSKeyboardGrab(reassert: true, allowInactiveLifecycle: true);
    } else if (isWindows) {
      if (!_isWindowBlur && _windowsCanFocusRemoteInput) {
        _rawKeyFocusNode.requestFocus();
      }
    } else {
      if (_isSelectedTab) {
        _rawKeyFocusNode.requestFocus();
        _ffi.inputModel.enterOrLeave(true);
      }
    }
  }

  Widget emptyOverlay() => BlockableOverlay(""",
        'desktop remote_page.dart _setDirectImeActive/_beginBulkLocalInput/_endBulkLocalInput',
    )

if 'DesktopFloatingOverlayLayer(' not in ds_remote:
    ds_remote = patch_once(
        ds_remote,
        """              _ffi.ffiModel.pi.isSet.isFalse ? emptyOverlay() : Offstage(),
            ],
          ),""",
        """              _ffi.ffiModel.pi.isSet.isFalse ? emptyOverlay() : Offstage(),
              Obx(() => _ffi.inputModel.relativeMouseMode.value
                  ? const Offstage()
                  : DesktopFloatingOverlayLayer(
                      id: widget.id,
                      ffi: _ffi,
                      tabController: widget.tabController,
                      isRemoteFocused: () => _rawKeyFocusNode.hasPrimaryFocus,
                      onBeginLocalInput: _beginBulkLocalInput,
                      onEndLocalInput: _endBulkLocalInput,
                      directImeActive: _directImeActive,
                      onSetDirectImeActive: _setDirectImeActive,
                      directImeResetTick: _directImeResetTick,
                      directImeFocusTick: _directImeFocusTick,
                    )),
            ],
          ),""",
        'desktop remote_page.dart mount DesktopFloatingOverlayLayer',
    )

write_utf8(dp, ds_remote)

# ==============================================================================
# 7. Patch flutter/lib/desktop/pages/remote_tab_page.dart (in-place Quick
#    Connect without activating Main window or exiting macOS fullscreen)
# ==============================================================================
tp = up / 'flutter/lib/desktop/pages/remote_tab_page.dart'
ts = read_utf8(tp)

TAB_DESKTOP_IMP = "import 'package:flutter_hbb/desktop/widgets/desktop_floating_controls.dart';\n"
if TAB_DESKTOP_IMP not in ts:
    ts = patch_once(
        ts,
        "import 'package:flutter_hbb/desktop/widgets/tabbar_widget.dart';\n",
        "import 'package:flutter_hbb/desktop/widgets/tabbar_widget.dart';\n" + TAB_DESKTOP_IMP,
        'remote_tab_page.dart desktop_floating_controls import',
    )

if 'registerDesktopQuickConnectHandler(' not in ts:
    ts = patch_once(
        ts,
        """  @override
  void initState() {
    super.initState();

    if (!_isScreenRectSet) {""",
        """  @override
  void initState() {
    super.initState();
    registerDesktopQuickConnectHandler(tabController, _openPeerTabInPlace);

    if (!_isScreenRectSet) {""",
        'remote_tab_page.dart registerDesktopQuickConnectHandler',
    )

if 'Future<void> _openPeerTabInPlace(' not in ts:
    ts = patch_once(
        ts,
        """  _update_remote_count() =>
      RemoteCountState.find().value = tabController.length;""",
        """  @override
  void dispose() {
    unregisterDesktopQuickConnectHandler(tabController, _openPeerTabInPlace);
    super.dispose();
  }

  Future<void> _openPeerTabInPlace(String rawId) async {
    var id = rawId.trim().replaceAll(' ', '');
    if (id.isEmpty) return;
    final oldId = id;
    try {
      id = await bind.mainHandleRelayId(id: id);
    } catch (_) {}
    final forceRelay = id != oldId ? true : null;
    if (!mounted || id.isEmpty) return;
    if (tabController.jumpToByKey(id)) {
      return;
    }
    ConnectionTypeState.init(id);
    tabController.add(TabInfo(
      key: id,
      label: id,
      selectedIcon: selectedIcon,
      unselectedIcon: unselectedIcon,
      onTabCloseButton: () async {
        if (await desktopTryShowTabAuditDialogCloseCancelled(
          id: id,
          tabController: tabController,
        )) {
          return;
        }
        tabController.closeBy(id);
      },
      page: RemotePage(
        key: ValueKey(id),
        id: id,
        toolbarState: ToolbarState(),
        tabController: tabController,
        forceRelay: forceRelay,
      ),
    ));
    _update_remote_count();
  }

  _update_remote_count() =>
      RemoteCountState.find().value = tabController.length;""",
        'remote_tab_page.dart _openPeerTabInPlace & dispose',
    )

write_utf8(tp, ts)

# ==============================================================================
# 8. Patch src/keyboard/shortcuts.rs (unconditional Primary+Alt+Shift+B toggle
#    for Bulk Input and Primary+Alt+Shift+I toggle for Direct Local IME across
#    remote/local focus without leaking keys to remote)
# ==============================================================================
sp = up / 'src/keyboard/shortcuts.rs'
sr = read_utf8(sp)

sr = patch_once(
    sr,
    '    pub const TOGGLE_VIEW_ONLY: &str          = "toggle_view_only";\n}',
    '    pub const TOGGLE_VIEW_ONLY: &str          = "toggle_view_only";\n'
    '    pub const TOGGLE_BULK_INPUT: &str         = "toggle_bulk_input";\n'
    '    pub const TOGGLE_DIRECT_IME: &str         = "toggle_direct_ime";\n}',
    'shortcuts.rs action_id::TOGGLE_BULK_INPUT/TOGGLE_DIRECT_IME',
)

sr = patch_once(
    sr,
    """pub fn match_event(event: &rdev::Event) -> Option<String> {
    let bindings = current();
    if !bindings.enabled || bindings.pass_through {
        return None;
    }
    // Note: `match_normalized` re-checks both flags below — this short-circuit
    // is just to avoid the `event_to_key_name` + `get_modifiers_state` work
    // in the common bypass case.
    let key_name = event_to_key_name(event)?;
    let (alt, ctrl, shift, command) =
        crate::keyboard::client::get_modifiers_state(false, false, false, false);
    let mods = normalize_modifiers(alt, ctrl, shift, command);
    let action = match_normalized(&key_name, &mods, &bindings)?;""",
    """pub fn match_event(event: &rdev::Event) -> Option<String> {
    let key_name = event_to_key_name(event)?;
    let bindings = current();
    let is_bulk_key = key_name == "b";
    let is_direct_ime_key = key_name == "i";
    if !is_bulk_key && !is_direct_ime_key && (!bindings.enabled || bindings.pass_through) {
        return None;
    }
    let (alt, ctrl, shift, command) =
        crate::keyboard::client::get_modifiers_state(false, false, false, false);
    let mods = normalize_modifiers(alt, ctrl, shift, command);
    let action = if is_bulk_key
        && mods == [Modifier::Primary, Modifier::Alt, Modifier::Shift]
    {
        action_id::TOGGLE_BULK_INPUT
    } else if is_direct_ime_key
        && mods == [Modifier::Primary, Modifier::Alt, Modifier::Shift]
    {
        action_id::TOGGLE_DIRECT_IME
    } else {
        match_normalized(&key_name, &mods, &bindings)?
    };""",
    'shortcuts.rs match_event toggle_bulk_input/toggle_direct_ime',
)

sr = patch_once(
    sr,
    """pub fn runs_on_release(action_id: &str) -> bool {
    // A clipboard consent dialog can consume the trigger release. Web keeps
    // this action on key-down for browser clipboard user activation.
    action_id == action_id::SEND_CLIPBOARD_KEYSTROKES || RELEASE_ACTION_IDS.contains(&action_id)
}""",
    """pub fn runs_on_release(action_id: &str) -> bool {
    // A clipboard consent dialog can consume the trigger release. Web keeps
    // this action on key-down for browser clipboard user activation.
    action_id == action_id::TOGGLE_BULK_INPUT
        || action_id == action_id::TOGGLE_DIRECT_IME
        || action_id == action_id::SEND_CLIPBOARD_KEYSTROKES
        || RELEASE_ACTION_IDS.contains(&action_id)
}""",
    'shortcuts.rs runs_on_release toggle_bulk_input/toggle_direct_ime',
)

write_utf8(sp, sr)

# ==============================================================================
# 9. Apply isolated Rust low-latency / CPU / memory performance overlay patches
# ==============================================================================
from apply_perf import apply_perf_patches

apply_perf_patches(up)

# ==============================================================================
# 10. Apply per-device Privacy Mode, Auto-Lock, persistent failure alert banner,
#     and AI-safe controlled-host privacy input hooks
# ==============================================================================
from apply_privacy import apply_privacy_patches

apply_privacy_patches(up)
print('patched')
