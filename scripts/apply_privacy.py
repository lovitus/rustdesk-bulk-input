#!/usr/bin/env python3
"""Anchored, idempotent patcher for:
1. Per-device Privacy Mode & Auto-Lock checkboxes + status badges in Device List
   (Desktop + Android across Recent / Favorites / LAN / Address Book / Group).
2. Zero-FFI-change PeerConfig option bridge & pre-connect file preservation.
3. Persistent high-contrast top red warning banner (with Retry & 8s watchdog)
   and session-switcher capsule badge when privacy mode fails or exits unexpectedly.
4. AI-safe controlled-host privacy input hooks:
   - Windows: allow LLKHF_INJECTED / LLMHF_INJECTED synthetic input (AI tools)
     while still blocking physical keyboard/mouse.
   - macOS: allow user-space synthetic events (kCGEventSourceUnixProcessID != 0)
     while still blocking physical HID hardware (PID == 0).
"""

from pathlib import Path
import shutil
import sys


OVERLAY_DIR = Path(__file__).resolve().parent.parent / 'overlay'


def read_utf8(path: Path) -> str:
    return path.read_text(encoding='utf-8').replace('\r\n', '\n')


def write_utf8(path: Path, text: str) -> None:
    path.write_text(text, encoding='utf-8', newline='\n')


def patch_once(text: str, old: str, new: str, label: str, marker: str = None) -> str:
    check = marker if marker is not None else new
    if check in text:
        return text
    n = text.count(old)
    if n != 1:
        sys.exit(f'[privacy] ANCHOR DRIFT: {label} (count={n})')
    return text.replace(old, new, 1)


def copy_dart_overlays(up: Path) -> None:
    dst = up / 'flutter/lib/common/widgets'
    for fname in ('privacy_guard_logic.dart', 'privacy_guard_widgets.dart'):
        shutil.copy2(OVERLAY_DIR / fname, dst / fname)


def patch_peer_card_dart(up: Path) -> None:
    p = up / 'flutter/lib/common/widgets/peer_card.dart'
    s = read_utf8(p)

    # 1. Imports
    s = patch_once(
        s,
        "import 'package:flutter_hbb/common/widgets/dialog.dart';\n",
        "import 'package:flutter_hbb/common/widgets/dialog.dart';\n"
        "import 'package:flutter_hbb/common/widgets/privacy_guard_logic.dart';\n"
        "import 'package:flutter_hbb/common/widgets/privacy_guard_widgets.dart';\n",
        'peer_card.dart imports',
        marker="import 'package:flutter_hbb/common/widgets/privacy_guard_widgets.dart';",
    )

    # 2. Tile / List / Portrait row security badges
    s = patch_once(
        s,
        """                        Expanded(
                            child: Text(
                          peer.alias.isEmpty ? formatID(peer.id) : peer.alias,
                          overflow: TextOverflow.ellipsis,
                          style: Theme.of(context).textTheme.titleSmall,
                        )),
                      ]).marginOnly(top: isPortrait ? 0 : 2),""",
        """                        Expanded(
                            child: Text(
                          peer.alias.isEmpty ? formatID(peer.id) : peer.alias,
                          overflow: TextOverflow.ellipsis,
                          style: Theme.of(context).textTheme.titleSmall,
                        )),
                        const SizedBox(width: 4),
                        PeerCardSecurityBadges(
                          peerId: peer.id,
                          platform: peer.platform,
                        ),
                      ]).marginOnly(top: isPortrait ? 0 : 2),""",
        'peer_card.dart tile security badges',
        marker='PeerCardSecurityBadges(\n                          peerId: peer.id,\n                          platform: peer.platform,\n                        ),',
    )

    # 3. Grid card security badges (top-left header, offset past password key icon if shown)
    s = patch_once(
        s,
        """        if (_shouldBuildPasswordIcon(peer))
          Positioned(
            top: 4,
            left: 12,
            child: Icon(Icons.key, size: 12, color: Colors.white),
          ),""",
        """        if (_shouldBuildPasswordIcon(peer))
          Positioned(
            top: 4,
            left: 12,
            child: Icon(Icons.key, size: 12, color: Colors.white),
          ),
        Positioned(
          top: 4,
          left: _shouldBuildPasswordIcon(peer) ? 28 : 10,
          child: PeerCardSecurityBadges(
            peerId: peer.id,
            platform: peer.platform,
            onDark: true,
          ),
        ),""",
        'peer_card.dart grid security badges',
        marker='onDark: true,',
    )

    # 4. Connection menu checkboxes (applies to Recent/Fav/LAN/AddressBook/Group on Desktop + Android)
    s = patch_once(
        s,
        """    if (!isWeb) {
      menuItems.add(await _forceAlwaysRelayAction(peer.id));
    }""",
        """    if (!isWeb) {
      menuItems.add(await _forceAlwaysRelayAction(peer.id));
      if (peerPlatformSupportsPrivacyMode(peer.platform)) {
        menuItems.add(await _autoPrivacyModeAction(peer.id));
      }
      menuItems.add(await _lockAfterSessionEndAction(peer.id));
    }""",
        'peer_card.dart _buildConnectionMenuItems',
        marker='_autoPrivacyModeAction(peer.id)',
    )

    # 5. Menu action builders right after _forceAlwaysRelayAction
    s = patch_once(
        s,
        """  @protected
  Future<MenuEntryBase<String>> _forceAlwaysRelayAction(String id) async {
    return MenuEntrySwitch<String>(
      switchType: SwitchType.scheckbox,
      text: translate('Always connect via relay'),
      getter: () async {
        return await _isForceAlwaysRelay(id);
      },
      setter: (bool v) async {
        await bind.mainSetPeerOption(
            id: id,
            key: kOptionForceAlwaysRelay,
            value: bool2option(kOptionForceAlwaysRelay, v));
        showToast(translate('Successful'));
      },
      padding: menuPadding,
      dismissOnClicked: true,
    );
  }""",
        """  @protected
  Future<MenuEntryBase<String>> _forceAlwaysRelayAction(String id) async {
    return MenuEntrySwitch<String>(
      switchType: SwitchType.scheckbox,
      text: translate('Always connect via relay'),
      getter: () async {
        return await _isForceAlwaysRelay(id);
      },
      setter: (bool v) async {
        await bind.mainSetPeerOption(
            id: id,
            key: kOptionForceAlwaysRelay,
            value: bool2option(kOptionForceAlwaysRelay, v));
        showToast(translate('Successful'));
      },
      padding: menuPadding,
      dismissOnClicked: true,
    );
  }

  @protected
  Future<MenuEntryBase<String>> _autoPrivacyModeAction(String id) async {
    return MenuEntrySwitch<String>(
      switchType: SwitchType.scheckbox,
      text: translate('Privacy mode'),
      getter: () async {
        return await PeerSecurityPrefsStore.instance.getAutoPrivacy(id);
      },
      setter: (bool v) async {
        await PeerSecurityPrefsStore.instance.setAutoPrivacy(id, v);
        showToast(translate('Successful'));
      },
      padding: menuPadding,
      dismissOnClicked: true,
    );
  }

  @protected
  Future<MenuEntryBase<String>> _lockAfterSessionEndAction(String id) async {
    return MenuEntrySwitch<String>(
      switchType: SwitchType.scheckbox,
      text: translate('Lock after session end'),
      getter: () async {
        return await PeerSecurityPrefsStore.instance.getLockAfterEnd(id);
      },
      setter: (bool v) async {
        await PeerSecurityPrefsStore.instance.setLockAfterEnd(id, v);
        showToast(translate('Successful'));
      },
      padding: menuPadding,
      dismissOnClicked: true,
    );
  }""",
        'peer_card.dart _autoPrivacyModeAction & _lockAfterSessionEndAction',
        marker='Future<MenuEntryBase<String>> _autoPrivacyModeAction(',
    )

    write_utf8(p, s)


def patch_model_dart(up: Path) -> None:
    p = up / 'flutter/lib/models/model.dart'
    s = read_utf8(p)

    s = patch_once(
        s,
        "import 'package:flutter_hbb/common/widgets/peers_view.dart';\n",
        "import 'package:flutter_hbb/common/widgets/peers_view.dart';\n"
        "import 'package:flutter_hbb/common/widgets/privacy_guard_widgets.dart';\n",
        'model.dart privacy_guard_widgets import',
        marker="import 'package:flutter_hbb/common/widgets/privacy_guard_widgets.dart';",
    )

    s = patch_once(
        s,
        """      } else if (name == 'update_privacy_mode') {
        updatePrivacyMode(evt, sessionId, peerId);""",
        """      } else if (name == 'update_privacy_mode') {
        updatePrivacyMode(evt, sessionId, peerId);
      } else if (name == 'privacy_mode_alert') {
        PrivacyAlertController.instance.handleRustEvent(peerId, evt);""",
        'model.dart privacy_mode_alert event dispatch',
        marker="name == 'privacy_mode_alert'",
    )

    s = patch_once(
        s,
        """  Future<void> close({bool closeSession = true}) async {
    closed = true;""",
        """  Future<void> close({bool closeSession = true}) async {
    closed = true;
    PrivacyAlertController.instance.clear(id);
    PeerSecurityPrefsStore.instance.invalidate(id);""",
        'model.dart FFI.close clear privacy alert',
        marker='PeerSecurityPrefsStore.instance.invalidate(id);',
    )

    write_utf8(p, s)


def patch_mobile_remote_page_dart(up: Path) -> None:
    p = up / 'flutter/lib/mobile/pages/remote_page.dart'
    s = read_utf8(p)

    s = patch_once(
        s,
        "import 'package:flutter_hbb/common/widgets/toolbar.dart';\n",
        "import 'package:flutter_hbb/common/widgets/toolbar.dart';\n"
        "import 'package:flutter_hbb/common/widgets/privacy_guard_widgets.dart';\n",
        'mobile remote_page.dart privacy_guard_widgets import',
        marker="import 'package:flutter_hbb/common/widgets/privacy_guard_widgets.dart';",
    )

    s = patch_once(
        s,
        """                                        SessionSwitcherCapsule(
                                          ffi: _ffi,
                                          viewportSize: vpSize,
                                          onAcquireKeyboard: () {
                                            _timer?.cancel();
                                            _iosKeyboardWorkaroundTimer
                                                ?.cancel();
                                            _mobileIme.resetController(
                                                _textController);
                                            if (_showEdit) {
                                              setState(() => _showEdit = false);
                                            }
                                            _mobileFocusNode.unfocus();
                                          },
                                        ),
                                      ],""",
        """                                        SessionSwitcherCapsule(
                                          ffi: _ffi,
                                          viewportSize: vpSize,
                                          onAcquireKeyboard: () {
                                            _timer?.cancel();
                                            _iosKeyboardWorkaroundTimer
                                                ?.cancel();
                                            _mobileIme.resetController(
                                                _textController);
                                            if (_showEdit) {
                                              setState(() => _showEdit = false);
                                            }
                                            _mobileFocusNode.unfocus();
                                          },
                                        ),
                                        PrivacyModePersistentBanner(
                                          peerId: widget.id,
                                          ffi: _ffi,
                                        ),
                                      ],""",
        'mobile remote_page.dart mount PrivacyModePersistentBanner',
        marker='PrivacyModePersistentBanner(',
    )

    write_utf8(p, s)


def patch_desktop_remote_page_dart(up: Path) -> None:
    p = up / 'flutter/lib/desktop/pages/remote_page.dart'
    s = read_utf8(p)

    s = patch_once(
        s,
        "import '../../common/widgets/toolbar.dart';\n",
        "import '../../common/widgets/toolbar.dart';\n"
        "import '../../common/widgets/privacy_guard_widgets.dart';\n",
        'desktop remote_page.dart privacy_guard_widgets import',
        marker="import '../../common/widgets/privacy_guard_widgets.dart';",
    )

    # Mount PrivacyModePersistentBanner directly in the RemotePage Stack OUTSIDE
    # the relativeMouseMode Offstage gate so security warnings remain visible
    # even during relative mouse mode.
    s = patch_once(
        s,
        """              Obx(() => _ffi.inputModel.relativeMouseMode.value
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
            ],""",
        """              Obx(() => _ffi.inputModel.relativeMouseMode.value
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
              PrivacyModePersistentBanner(
                peerId: widget.id,
                ffi: _ffi,
              ),
            ],""",
        'desktop remote_page.dart mount PrivacyModePersistentBanner',
        marker='PrivacyModePersistentBanner(',
    )

    write_utf8(p, s)


def patch_ui_interface_rs(up: Path) -> None:
    p = up / 'src/ui_interface.rs'
    s = read_utf8(p)

    s = patch_once(
        s,
        """pub fn get_peer_option(id: String, name: String) -> String {
    let c = PeerConfig::load(&id);
    c.options.get(&name).unwrap_or(&"".to_owned()).to_owned()
}""",
        """pub fn get_peer_option(id: String, name: String) -> String {
    let c = PeerConfig::load(&id);
    if name == "lock-after-session-end" {
        return if c.lock_after_session_end.v {
            "Y".to_owned()
        } else {
            "".to_owned()
        };
    }
    if name == "auto-privacy-mode" {
        return match c.options.get(&name).map(|v| v.as_str()) {
            Some("Y") => "Y".to_owned(),
            Some("N") => "".to_owned(),
            _ => {
                if c.privacy_mode.v {
                    "Y".to_owned()
                } else {
                    "".to_owned()
                }
            }
        };
    }
    c.options.get(&name).unwrap_or(&"".to_owned()).to_owned()
}""",
        'ui_interface.rs get_peer_option privacy & lock bridge',
        marker='if name == "auto-privacy-mode" {',
    )

    s = patch_once(
        s,
        """pub fn set_peer_option(id: String, name: String, value: String) {
    let mut c = PeerConfig::load(&id);
    if value.is_empty() {
        c.options.remove(&name);
    } else {
        c.options.insert(name, value);
    }
    c.store(&id);
}""",
        """pub fn set_peer_option(id: String, name: String, value: String) {
    let mut c = PeerConfig::load(&id);
    if name == "lock-after-session-end" {
        c.lock_after_session_end.v = value == "Y";
        c.store(&id);
        return;
    }
    if name == "auto-privacy-mode" {
        if value == "Y" {
            c.options.insert(name, "Y".to_owned());
        } else {
            c.options.insert(name, "N".to_owned());
            c.privacy_mode.v = false;
        }
        c.store(&id);
        return;
    }
    if value.is_empty() {
        c.options.remove(&name);
    } else {
        c.options.insert(name, value);
    }
    c.store(&id);
}""",
        'ui_interface.rs set_peer_option privacy & lock bridge',
        marker='c.lock_after_session_end.v = value == "Y";',
    )

    write_utf8(p, s)


def patch_hbb_config_rs(up: Path) -> None:
    p = up / 'libs/hbb_common/src/config.rs'
    s = read_utf8(p)

    # Preserve pre-configured PeerConfig files (e.g., AddressBook/LAN peers toggled
    # before first connect) while still filtering them out of Recent Peers list.
    s = patch_once(
        s,
        """                let c = PeerConfig::load(&id);
                if c.info.platform.is_empty() {
                    fs::remove_file(p).ok();
                }""",
        """                let c = PeerConfig::load(&id);
                if c.info.platform.is_empty()
                    && c.options.is_empty()
                    && !c.lock_after_session_end.v
                {
                    fs::remove_file(p).ok();
                }""",
        'hbb_common config.rs preserve preconfigured peers',
        marker='&& !c.lock_after_session_end.v',
    )

    write_utf8(p, s)


def patch_ui_session_interface_rs(up: Path) -> None:
    p = up / 'src/ui_session_interface.rs'
    s = read_utf8(p)

    s = patch_once(
        s,
        """    pub fn toggle_privacy_mode(&self, impl_key: String, on: bool) {
        let mut misc = Misc::new();""",
        """    pub fn toggle_privacy_mode(&self, impl_key: String, on: bool) {
        if on {
            self.privacy_mode_alert("requested", "", false);
        }
        let mut misc = Misc::new();""",
        'ui_session_interface.rs toggle_privacy_mode arm watchdog',
        marker='self.privacy_mode_alert("requested", "", false);',
    )

    s = patch_once(
        s,
        "    fn update_privacy_mode(&self);\n",
        "    fn update_privacy_mode(&self);\n"
        "    fn privacy_mode_alert(&self, _status: &str, _reason: &str, _auto_triggered: bool) {}\n",
        'ui_session_interface.rs InvokeUiSession::privacy_mode_alert',
        marker='fn privacy_mode_alert(&self,',
    )

    write_utf8(p, s)


def patch_flutter_rs(up: Path) -> None:
    p = up / 'src/flutter.rs'
    s = read_utf8(p)

    s = patch_once(
        s,
        """    fn update_privacy_mode(&self) {
        self.push_event::<&str>("update_privacy_mode", &[], &[]);
    }""",
        """    fn update_privacy_mode(&self) {
        self.push_event::<&str>("update_privacy_mode", &[], &[]);
    }

    fn privacy_mode_alert(&self, status: &str, reason: &str, auto_triggered: bool) {
        self.push_event(
            "privacy_mode_alert",
            &[
                ("status", status),
                ("reason", reason),
                ("auto", if auto_triggered { "true" } else { "false" }),
            ],
            &[],
        );
    }""",
        'flutter.rs FlutterHandler::privacy_mode_alert',
        marker='self.push_event(\n            "privacy_mode_alert",',
    )

    write_utf8(p, s)


def patch_client_io_loop_rs(up: Path) -> None:
    p = up / 'src/client/io_loop.rs'
    s = read_utf8(p)

    # 1. Add tracking fields to Remote<T> and supported_privacy_mode_impls to ParsedPeerInfo
    s = patch_once(
        s,
        "    trusted_device: crate::trusted_devices::client::Session,\n}",
        "    trusted_device: crate::trusted_devices::client::Session,\n"
        "    privacy_auto_pending: bool,\n"
        "    privacy_was_active: bool,\n}",
        'io_loop.rs Remote fields privacy_auto_pending/privacy_was_active',
        marker='privacy_auto_pending: bool,',
    )

    s = patch_once(
        s,
        "    support_view_camera: bool,\n    support_terminal: bool,\n}",
        "    support_view_camera: bool,\n"
        "    support_terminal: bool,\n"
        "    supported_privacy_mode_impls: Vec<String>,\n}",
        'io_loop.rs ParsedPeerInfo supported_privacy_mode_impls field',
        marker='supported_privacy_mode_impls: Vec<String>,',
    )

    s = patch_once(
        s,
        "            trusted_device: Default::default(),\n        }",
        "            trusted_device: Default::default(),\n"
        "            privacy_auto_pending: false,\n"
        "            privacy_was_active: false,\n        }",
        'io_loop.rs Remote::new init privacy fields',
        marker='privacy_auto_pending: false,',
    )

    # 1b. Parse peer's advertised supported_privacy_mode_impl list in set_peer_info
    #     so auto-privacy sends the concrete default impl_key (e.g.
    #     privacy_mode_impl_exclude_from_capture / privacy_mode_impl_macos) instead
    #     of "", preventing toolbar checkbox desync on Windows 10 2004+ and macOS.
    s = patch_once(
        s,
        """    fn set_peer_info(&mut self, pi: &PeerInfo) {
        self.last_auto_fps = None;
        self.peer_info.platform = pi.platform.clone();""",
        """    fn set_peer_info(&mut self, pi: &PeerInfo) {
        self.last_auto_fps = None;
        self.peer_info.platform = pi.platform.clone();
        self.peer_info.supported_privacy_mode_impls.clear();""",
        'io_loop.rs set_peer_info clear supported_privacy_mode_impls',
        marker='self.peer_info.supported_privacy_mode_impls.clear();',
    )

    s = patch_once(
        s,
        """            self.peer_info.support_view_camera = platform_additions
                .get("support_view_camera")
                .map(|v| v.as_bool())
                .flatten()
                .unwrap_or(false);
        }
    }""",
        """            self.peer_info.support_view_camera = platform_additions
                .get("support_view_camera")
                .map(|v| v.as_bool())
                .flatten()
                .unwrap_or(false);
            self.peer_info.supported_privacy_mode_impls = platform_additions
                .get("supported_privacy_mode_impl")
                .and_then(|v| v.as_array())
                .map(|arr| {
                    arr.iter()
                        .filter_map(|item| {
                            item.as_array()
                                .and_then(|pair| pair.first())
                                .and_then(|k| k.as_str())
                                .map(|s| s.to_string())
                        })
                        .collect()
                })
                .unwrap_or_default();
        }
    }""",
        'io_loop.rs set_peer_info parse supported_privacy_mode_impl',
        marker='self.peer_info.supported_privacy_mode_impls = platform_additions',
    )

    # 2. Update send_toggle_privacy_mode_msg to check per-peer auto-privacy-mode,
    #    validate support/view-only, resolve concrete impl_key, and push alerts.
    s = patch_once(
        s,
        """    async fn send_toggle_privacy_mode_msg(&self, peer: &mut Stream) {
        if self.handler.is_view_camera() {
            return;
        }
        let lc = self.handler.lc.read().unwrap();
        if lc.version >= hbb_common::get_version_number("1.2.4")
            && lc.get_toggle_option("privacy-mode")
        {
            let impl_key = lc.get_option("privacy-mode-impl-key");
            if impl_key == crate::privacy_mode::PRIVACY_MODE_IMPL_WIN_VIRTUAL_DISPLAY
                && !self.peer_info.is_support_virtual_display()
            {
                return;
            }
            let mut misc = Misc::new();
            misc.set_toggle_privacy_mode(TogglePrivacyMode {
                impl_key,
                on: true,
                ..Default::default()
            });
            let mut msg_out = Message::new();
            msg_out.set_misc(misc);
            allow_err!(peer.send(&msg_out).await);
        }
    }""",
        """    async fn send_toggle_privacy_mode_msg(&mut self, peer: &mut Stream) {
        if self.handler.is_view_camera() {
            return;
        }
        self.privacy_auto_pending = false;
        self.privacy_was_active = false;
        let (want_auto, version_ok, supported, view_only, impl_key) = {
            let lc = self.handler.lc.read().unwrap();
            let auto_opt = lc.get_option("auto-privacy-mode");
            let want = match auto_opt.as_str() {
                "Y" => true,
                "N" => false,
                _ => lc.get_toggle_option("privacy-mode"),
            };
            let version_ok = lc.version >= hbb_common::get_version_number("1.2.4");
            let supported = lc.is_privacy_mode_supported();
            let view_only = lc.get_toggle_option("view-only");
            let impl_key = lc.get_option("privacy-mode-impl-key");
            (want, version_ok, supported, view_only, impl_key)
        };
        if !want_auto {
            return;
        }
        if view_only {
            self.handler.privacy_mode_alert("failed", "view_only", true);
            return;
        }
        if !version_ok || !supported {
            self.handler.privacy_mode_alert("failed", "Unsupported", true);
            return;
        }
        let supported_impls = &self.peer_info.supported_privacy_mode_impls;
        let impl_unsupported_vd =
            impl_key == crate::privacy_mode::PRIVACY_MODE_IMPL_WIN_VIRTUAL_DISPLAY
                && !self.peer_info.is_support_virtual_display();
        let effective_impl_key = if !supported_impls.is_empty() {
            if !impl_key.is_empty()
                && !impl_unsupported_vd
                && supported_impls.iter().any(|k| k == &impl_key)
            {
                impl_key
            } else {
                supported_impls[0].clone()
            }
        } else if impl_unsupported_vd {
            String::new()
        } else {
            impl_key
        };
        self.privacy_auto_pending = true;
        self.handler.privacy_mode_alert("requested", "", true);
        let mut misc = Misc::new();
        misc.set_toggle_privacy_mode(TogglePrivacyMode {
            impl_key: effective_impl_key,
            on: true,
            ..Default::default()
        });
        let mut msg_out = Message::new();
        msg_out.set_misc(misc);
        allow_err!(peer.send(&msg_out).await);
    }""",
        'io_loop.rs send_toggle_privacy_mode_msg auto-privacy + alerts',
        marker='let supported_impls = &self.peer_info.supported_privacy_mode_impls;',
    )

    # 3. Update handle_back_msg_privacy_mode to push persistent alert events
    #    instead of blocking OK modals (while keeping PrvOnByOther exit error).
    s = patch_once(
        s,
        """            back_notification::PrivacyModeState::PrvNotSupported => {
                self.handler
                    .msgbox("custom-error", "Privacy mode", "Unsupported", "");
                self.update_privacy_mode(impl_key, false);
            }
            back_notification::PrivacyModeState::PrvOnSucceeded => {
                self.handler
                    .msgbox("custom-nocancel", "Privacy mode", "Enter privacy mode", "");
                self.update_privacy_mode(impl_key, true);
            }
            back_notification::PrivacyModeState::PrvOnFailedDenied => {
                self.handler
                    .msgbox("custom-error", "Privacy mode", "Peer denied", "");
                self.update_privacy_mode(impl_key, false);
            }
            back_notification::PrivacyModeState::PrvOnFailedPlugin
            | back_notification::PrivacyModeState::PrvOnFailed => {
                self.handler.msgbox(
                    "custom-error",
                    "Privacy mode",
                    if details.is_empty() {
                        "Failed"
                    } else {
                        &details
                    },
                    "",
                );
                self.update_privacy_mode(impl_key, false);
            }
            back_notification::PrivacyModeState::PrvOffSucceeded => {
                self.handler
                    .msgbox("custom-nocancel", "Privacy mode", "Exit privacy mode", "");
                self.update_privacy_mode(impl_key, false);
            }
            back_notification::PrivacyModeState::PrvOffByPeer => {
                self.handler
                    .msgbox("custom-error", "Privacy mode", "Peer exit", "");
                self.update_privacy_mode(impl_key, false);
            }
            back_notification::PrivacyModeState::PrvOffFailed => {
                self.handler.msgbox(
                    "custom-error",
                    "Privacy mode",
                    if details.is_empty() {
                        "Failed to turn off"
                    } else {
                        &details
                    },
                    "",
                );
            }
            back_notification::PrivacyModeState::PrvOffUnknown => {
                self.handler
                    .msgbox("custom-error", "Privacy mode", "Turned off", "");
                // log::error!("Privacy mode is turned off with unknown reason");
                self.update_privacy_mode(impl_key, false);
            }""",
        """            back_notification::PrivacyModeState::PrvNotSupported => {
                let was_auto = self.privacy_auto_pending;
                self.privacy_auto_pending = false;
                self.privacy_was_active = false;
                self.handler.privacy_mode_alert(
                    "failed",
                    if details.is_empty() { "Unsupported" } else { &details },
                    was_auto,
                );
                self.update_privacy_mode(impl_key, false);
            }
            back_notification::PrivacyModeState::PrvOnSucceeded => {
                let was_auto = self.privacy_auto_pending;
                self.privacy_auto_pending = false;
                self.privacy_was_active = true;
                self.handler.privacy_mode_alert("succeeded", "", was_auto);
                self.update_privacy_mode(impl_key, true);
            }
            back_notification::PrivacyModeState::PrvOnFailedDenied => {
                let was_auto = self.privacy_auto_pending;
                self.privacy_auto_pending = false;
                self.privacy_was_active = false;
                self.handler.privacy_mode_alert(
                    "failed",
                    if details.is_empty() { "Peer denied" } else { &details },
                    was_auto,
                );
                self.update_privacy_mode(impl_key, false);
            }
            back_notification::PrivacyModeState::PrvOnFailedPlugin
            | back_notification::PrivacyModeState::PrvOnFailed => {
                let was_auto = self.privacy_auto_pending;
                self.privacy_auto_pending = false;
                self.privacy_was_active = false;
                self.handler.privacy_mode_alert(
                    "failed",
                    if details.is_empty() { "Failed" } else { &details },
                    was_auto,
                );
                self.update_privacy_mode(impl_key, false);
            }
            back_notification::PrivacyModeState::PrvOffSucceeded => {
                self.privacy_auto_pending = false;
                self.privacy_was_active = false;
                self.handler.privacy_mode_alert("off", "", false);
                self.update_privacy_mode(impl_key, false);
            }
            back_notification::PrivacyModeState::PrvOffByPeer => {
                self.privacy_auto_pending = false;
                self.privacy_was_active = false;
                self.handler.privacy_mode_alert(
                    "exited_unexpectedly",
                    if details.is_empty() { "Peer exit" } else { &details },
                    false,
                );
                self.update_privacy_mode(impl_key, false);
            }
            back_notification::PrivacyModeState::PrvOffFailed => {
                if !self.privacy_was_active {
                    // Upstream server returns PrvOffFailed("Not supported") when turn_on_privacy yields None.
                    let was_auto = self.privacy_auto_pending;
                    self.privacy_auto_pending = false;
                    self.handler.privacy_mode_alert(
                        "failed",
                        if details.is_empty() { "Failed" } else { &details },
                        was_auto,
                    );
                    self.update_privacy_mode(impl_key, false);
                } else {
                    self.handler.msgbox(
                        "custom-error",
                        "Privacy mode",
                        if details.is_empty() {
                            "Failed to turn off"
                        } else {
                            &details
                        },
                        "",
                    );
                }
            }
            back_notification::PrivacyModeState::PrvOffUnknown => {
                self.privacy_auto_pending = false;
                self.privacy_was_active = false;
                self.handler.privacy_mode_alert(
                    "exited_unexpectedly",
                    if details.is_empty() { "Turned off" } else { &details },
                    false,
                );
                self.update_privacy_mode(impl_key, false);
            }""",
        'io_loop.rs handle_back_msg_privacy_mode persistent alerts',
        marker='self.handler.privacy_mode_alert("succeeded", "", was_auto);',
    )

    write_utf8(p, s)


def patch_server_connection_rs(up: Path) -> None:
    p = up / 'src/server/connection.rs'
    s = read_utf8(p)

    # Mirror upstream macOS #15875 on Windows: tear down privacy mode (ZBID_ABOVELOCK_UX
    # blackout window + low-level input hooks) BEFORE lock_screen().await so LockWorkStation
    # does not race with privacy teardown on clean disconnect / timeout.
    s = patch_once(
        s,
        """            #[cfg(target_os = "macos")]
            privacy_mode::macos::turn_off_before_lock(self.inner.id());
            #[cfg(not(any(target_os = "android", target_os = "ios")))]
            lock_screen().await;""",
        """            #[cfg(target_os = "macos")]
            privacy_mode::macos::turn_off_before_lock(self.inner.id());
            #[cfg(windows)]
            if privacy_mode::get_privacy_mode_conn_id() == Some(self.inner.id()) {
                let _ = Self::turn_off_privacy_to_msg(self.inner.id(), String::new());
            }
            #[cfg(not(any(target_os = "android", target_os = "ios")))]
            lock_screen().await;""",
        'server connection.rs turn off Windows privacy mode before lock_screen',
        marker='if privacy_mode::get_privacy_mode_conn_id() == Some(self.inner.id()) {',
    )

    write_utf8(p, s)


def patch_win_input_rs(up: Path) -> None:
    p = up / 'src/privacy_mode/win_input.rs'
    s = read_utf8(p)

    # Allow software-injected keyboard events (LLKHF_INJECTED | LLKHF_LOWER_IL_INJECTED=0x2)
    # so local AI tools using SendInput/keybd_event keep working while physical keyboards
    # stay blocked. (0x0000_0002 literal avoids missing winapi 0.3 constant.)
    s = patch_once(
        s,
        """    unsafe {
        if (*ks).dwExtraInfo != enigo::ENIGO_INPUT_EXTRA_VALUE {
            // Disable alt key. Alt + Tab will switch windows.""",
        """    unsafe {
        let is_injected = ((*ks).flags & (LLKHF_INJECTED | 0x0000_0002)) != 0;
        if (*ks).dwExtraInfo != enigo::ENIGO_INPUT_EXTRA_VALUE && !is_injected {
            // Disable alt key. Alt + Tab will switch windows.""",
        'win_input.rs keyboard allow LLKHF_INJECTED',
        marker='let is_injected = ((*ks).flags & (LLKHF_INJECTED | 0x0000_0002)) != 0;',
    )

    # Fix upstream PMOUSEHOOKSTRUCT cast -> PMSLLHOOKSTRUCT and allow software-injected
    # mouse events (LLMHF_INJECTED | LLMHF_LOWER_IL_INJECTED=0x2) while still blocking
    # physical mice.
    s = patch_once(
        s,
        """    let ms = l_param as PMOUSEHOOKSTRUCT;
    unsafe {
        if (*ms).dwExtraInfo != enigo::ENIGO_INPUT_EXTRA_VALUE {
            return 1;
        }
    }""",
        """    let ms = l_param as PMSLLHOOKSTRUCT;
    unsafe {
        let is_injected = ((*ms).flags & (LLMHF_INJECTED | 0x0000_0002)) != 0;
        if (*ms).dwExtraInfo != enigo::ENIGO_INPUT_EXTRA_VALUE && !is_injected {
            return 1;
        }
    }""",
        'win_input.rs mouse PMSLLHOOKSTRUCT + allow LLMHF_INJECTED',
        marker='let is_injected = ((*ms).flags & (LLMHF_INJECTED | 0x0000_0002)) != 0;',
    )

    write_utf8(p, s)


def patch_macos_mm(up: Path) -> None:
    p = up / 'src/platform/macos.mm'
    s = read_utf8(p)

    # Allow synthetic input posted by user-space processes (source PID != 0, e.g. local
    # AI/automation tools) while still blocking physical HID hardware input (PID == 0).
    s = patch_once(
        s,
        """    // Allow events explicitly injected by enigo (remote input), identified via custom user data.
    int64_t userData = CGEventGetIntegerValueField(event, kCGEventSourceUserData);
    if (userData == ENIGO_INPUT_EXTRA_VALUE) {
        return event;
    }
    // Block local physical HID input.
    if (CGEventGetIntegerValueField(event, kCGEventSourceStateID) == kCGEventSourceStateHIDSystemState) {
        return NULL;
    }""",
        """    // Allow events explicitly injected by enigo (remote input), identified via custom user data.
    int64_t userData = CGEventGetIntegerValueField(event, kCGEventSourceUserData);
    if (userData == ENIGO_INPUT_EXTRA_VALUE) {
        return event;
    }
    // Allow synthetic events posted by local user-space processes (e.g. AI/automation tools),
    // which carry a non-zero source PID, while still blocking physical HID hardware (PID == 0).
    if (CGEventGetIntegerValueField(event, kCGEventSourceUnixProcessID) != 0) {
        return event;
    }
    // Block local physical HID input.
    if (CGEventGetIntegerValueField(event, kCGEventSourceStateID) == kCGEventSourceStateHIDSystemState) {
        return NULL;
    }""",
        'macos.mm MyEventTapCallback allow synthetic user-space PID != 0',
        marker='kCGEventSourceUnixProcessID',
    )

    write_utf8(p, s)


def apply_privacy_patches(up: Path) -> None:
    copy_dart_overlays(up)
    patch_peer_card_dart(up)
    patch_model_dart(up)
    patch_mobile_remote_page_dart(up)
    patch_desktop_remote_page_dart(up)
    patch_ui_interface_rs(up)
    patch_hbb_config_rs(up)
    patch_ui_session_interface_rs(up)
    patch_flutter_rs(up)
    patch_client_io_loop_rs(up)
    patch_server_connection_rs(up)
    patch_win_input_rs(up)
    patch_macos_mm(up)
