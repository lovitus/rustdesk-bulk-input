# rustdesk-bulk-input
Not a fork. Nightly workflow resolves the latest upstream RustDesk release, reads its toolchain versions, applies `scripts/apply.py`, runs unit tests + `flutter analyze` + AOT verification, signs and publishes an Android APK (`com.carriez.flutter_hbb.bulk`, coexists with official RustDesk). Anchor drift upstream fails the build instead of shipping a broken patch.

## Features
- **Bulk text input (`overlay/bulk_input.dart`)**: Draggable floating button on the mobile remote page opening a multiline input dialog. Sends text via the remote key-event channel (`sessionInputString` / `sessionInputKey`) without touching the system clipboard, with configurable newline handling (`Shift+Enter`, `Enter`, or space) and optional one-click broadcast across all connected devices.
- **Multi-device live sessions & instant switcher (`overlay/multi_session_switcher.dart`)**:
  - Keeps multiple outgoing remote desktop sessions simultaneously connected in memory (per-session `FFI` + `SessionID`) for zero-reconnect switching.
  - Draggable floating session capsule (`SessionSwitcherCapsule`) on the remote page: tap `<` / `>` to cycle, double-tap to toggle the last-used device, or tap `+` / capsule to open the quick-switcher & quick-connect sheet (Recent, Favorites, Address Book, LAN, or direct Remote ID input).
  - Supports minimizing back to `HomePage` without disconnecting active sessions, with a floating active-sessions banner on `HomePage` to resume or close sessions in one tap.

Bump `PATCH_REV` after changing the overlay to force a rebuild.
