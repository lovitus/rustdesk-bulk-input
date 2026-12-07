# rustdesk-bulk-input
Not a fork. Nightly workflow resolves the latest upstream RustDesk release, reads its toolchain versions, applies `scripts/apply.py` (+ isolated Rust perf overlay `scripts/apply_perf.py`), runs Dart + Rust unit tests, `flutter analyze`, and AOT verification, and publishes signed Android APK (`com.carriez.flutter_hbb.bulk`, coexists with official RustDesk), Windows x64 portable `.exe`/`.zip`, and macOS Apple Silicon `.dmg`. Anchor drift upstream fails the build instead of shipping a broken patch.

## Features
- **Bulk text input (`overlay/bulk_input.dart`, `overlay/desktop_floating_controls.dart`)**: Draggable floating button on mobile and desktop remote pages opening a multiline input dialog. Sends text via the remote key-event channel (`sessionInputString` / `sessionInputKey`) without touching the system clipboard, with configurable newline handling (`Shift+Enter`, `Enter`, or space) and optional one-click broadcast across all connected devices.
- **Multi-device live sessions & instant switcher (`overlay/multi_session_switcher.dart`)**:
  - Keeps multiple outgoing remote desktop sessions simultaneously connected in memory (per-session `FFI` + `SessionID`) for zero-reconnect switching.
  - Draggable floating session capsule (`SessionSwitcherCapsule`) on mobile & desktop remote pages: tap `<` / `>` to cycle, double-tap to toggle the last-used device, or tap `+` / capsule to open the quick-switcher & quick-connect sheet.
- **Low-latency, CPU & memory performance overlay (`overlay/rust/perf_ext/`, `overlay/rust/hbb_common/perf_ext_net.rs`)**:
  - **100% wire-compatible** with stock RustDesk peers (zero `.proto`, `flutter_ffi.rs`, or `Cargo.toml` edits).
  - **Drag & gaming safe mouse coalescing**: backlog-coalesces queued absolute moves to latest `(x, y)` and losslessly sums relative 3D/FPS deltas `(dx, dy)` across client, host `handle_input`, and macOS single-in-flight GCD FIFO; strict barriers flush exact cursor position before every `DOWN`/`UP`/`WHEEL`/`Key`; zero timer delay during drags or relative gaming mode; 4ms (250Hz) hover-only pacing.
  - **Control-plane priority & true backpressure**: prioritizes input/cursor/audio/control over clipboard & file bulk transfers (8:1 anti-starvation); moves `notify_video_frame_fetched` post-send for real TCP backpressure; applies `TCP_NOTSENT_LOWAT=64KB` on macOS/Android/Linux (leaving Windows AFD auto-tuning untouched).
  - **Idle CPU & Windows latency polish**: Condvar-parks idle `ServiceTmpl` threads (0 wakeups/s when disconnected; 60Hz active cursor polling); Windows active-session `timeBeginPeriod(1)` + EcoQoS disable + DXGI click/key wakeup (restored when idle); disables high-latency software libaom AV1 by default (prefers HW H.265/H.264 or VP9/VP8).
  - **Supervisor-verified idle RSS reaper**: cleanly recycles service-managed `--server` processes after continuous idle >= 10 min and RSS >= 300 MiB (Windows `--service` and macOS `launchd` `KeepAlive`; never exits GUI or portable runs).
  - Runtime escape hatches: `RD_PERF_DISABLE=1`, `RD_PERF_NO_IDLE_PARK=1`, `RD_PERF_NO_COALESCE=1`, `RD_PERF_NO_PRIO=1`, `RD_PERF_NO_POST_SEND_NOTIFY=1`, `RD_PERF_NO_WIN_BOOST=1`, `RD_PERF_NO_REAPER=1`, `RD_ALLOW_SW_AV1=1`, `RD_HOVER_COALESCE_MS`, `RD_NOTSENT_LOWAT`, `RD_IDLE_RSS_MB`, `RD_IDLE_MIN_SECS`.
  - Rollback & detachment guide: see [`docs/PERF_OVERLAY_ROLLBACK.md`](docs/PERF_OVERLAY_ROLLBACK.md).

Bump `PATCH_REV` after changing the overlay to force a rebuild.
