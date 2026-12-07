//! Isolated private performance optimization modules for RustDesk.
//!
//! All optimizations are runtime-controllable via environment variables:
//! - `RD_PERF_DISABLE=1`              : Master kill-switch (reverts all perf_ext behavior to upstream)
//! - `RD_PERF_NO_IDLE_PARK=1`         : Disable Condvar idle parking in `ServiceTmpl`
//! - `RD_PERF_NO_COALESCE=1`          : Disable mouse backlog coalescing (client, host, macOS GCD)
//! - `RD_PERF_NO_PRIO=1`              : Disable priority scheduling (control/input vs clipboard/file)
//! - `RD_PERF_NO_POST_SEND_NOTIFY=1`  : Revert `notify_video_frame_fetched` to pre-send
//! - `RD_PERF_NO_WIN_BOOST=1`         : Disable Windows 1ms timer, EcoQoS disable, and DXGI wakeup
//! - `RD_PERF_NO_REAPER=1`            : Disable idle RSS self-exit in service-managed `--server`
//! - `RD_HOVER_COALESCE_MS=<ms>`      : Hover-only pacing window in ms (default 4; 0 = backlog-only;
//!                                      never delays drags or relative gaming mouse)
//! - `RD_IDLE_RSS_MB=<mb>`            : Idle reaper RSS threshold in MiB (default 300, min 128)
//! - `RD_IDLE_MIN_SECS=<secs>`        : Continuous idle time before reaper triggers (default 600, min 60)
//! - `RD_IDLE_REAPER_FORCE=1`         : Allow reaper even without supervisor detection

#![allow(dead_code)]

use std::sync::OnceLock;

pub mod idle_park;
pub mod input_coalesce;
pub mod prio_rx;
pub mod win_boost;
#[cfg(not(any(target_os = "android", target_os = "ios")))]
pub mod idle_reaper;

fn env_is_truthy(name: &str) -> bool {
    match std::env::var(name) {
        Ok(v) => matches!(
            v.trim().to_ascii_lowercase().as_str(),
            "1" | "true" | "yes" | "on"
        ),
        Err(_) => false,
    }
}

fn env_u64(name: &str, default: u64, min: u64, max: u64) -> u64 {
    match std::env::var(name) {
        Ok(v) => match v.trim().parse::<u64>() {
            Ok(n) => n.clamp(min, max),
            Err(_) => default,
        },
        Err(_) => default,
    }
}

#[inline]
pub fn perf_disabled() -> bool {
    static CACHED: OnceLock<bool> = OnceLock::new();
    *CACHED.get_or_init(|| env_is_truthy("RD_PERF_DISABLE"))
}

#[inline]
pub fn idle_park_enabled() -> bool {
    static CACHED: OnceLock<bool> = OnceLock::new();
    *CACHED.get_or_init(|| !perf_disabled() && !env_is_truthy("RD_PERF_NO_IDLE_PARK"))
}

#[inline]
pub fn coalesce_enabled() -> bool {
    static CACHED: OnceLock<bool> = OnceLock::new();
    *CACHED.get_or_init(|| !perf_disabled() && !env_is_truthy("RD_PERF_NO_COALESCE"))
}

#[inline]
pub fn prio_enabled() -> bool {
    static CACHED: OnceLock<bool> = OnceLock::new();
    *CACHED.get_or_init(|| !perf_disabled() && !env_is_truthy("RD_PERF_NO_PRIO"))
}

#[inline]
pub fn post_send_notify_enabled() -> bool {
    static CACHED: OnceLock<bool> = OnceLock::new();
    *CACHED.get_or_init(|| !perf_disabled() && !env_is_truthy("RD_PERF_NO_POST_SEND_NOTIFY"))
}

#[inline]
pub fn win_boost_enabled() -> bool {
    static CACHED: OnceLock<bool> = OnceLock::new();
    *CACHED.get_or_init(|| !perf_disabled() && !env_is_truthy("RD_PERF_NO_WIN_BOOST"))
}

#[inline]
pub fn reaper_enabled() -> bool {
    static CACHED: OnceLock<bool> = OnceLock::new();
    *CACHED.get_or_init(|| !perf_disabled() && !env_is_truthy("RD_PERF_NO_REAPER"))
}

#[inline]
pub fn reaper_force() -> bool {
    static CACHED: OnceLock<bool> = OnceLock::new();
    *CACHED.get_or_init(|| env_is_truthy("RD_IDLE_REAPER_FORCE"))
}

/// Hover-only coalescing window in milliseconds (default 4ms = 250Hz).
/// Set `RD_HOVER_COALESCE_MS=0` for pure backlog-only coalescing.
/// Never applied while mouse buttons are held (dragging/marquee) or in relative gaming mode.
#[inline]
pub fn hover_coalesce_ms() -> u64 {
    static CACHED: OnceLock<u64> = OnceLock::new();
    *CACHED.get_or_init(|| {
        if !coalesce_enabled() {
            return 0;
        }
        env_u64("RD_HOVER_COALESCE_MS", 4, 0, 16)
    })
}

#[inline]
pub fn idle_rss_mb() -> u64 {
    static CACHED: OnceLock<u64> = OnceLock::new();
    *CACHED.get_or_init(|| env_u64("RD_IDLE_RSS_MB", 300, 128, 8192))
}

#[inline]
pub fn idle_min_secs() -> u64 {
    static CACHED: OnceLock<u64> = OnceLock::new();
    *CACHED.get_or_init(|| env_u64("RD_IDLE_MIN_SECS", 600, 60, 86_400))
}
