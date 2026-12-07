//! Safe idle RSS self-exit watchdog for service-managed `--server` processes.
//!
//! Replaces manual cron/`pkill -9` restarts by cleanly exiting ONLY when ALL of the
//! following hold simultaneously:
//! 1. Current process is `--server` (`crate::is_server() == true`) — never the GUI.
//! 2. Active connection count has remained 0 continuously for >= `RD_IDLE_MIN_SECS` (default 600s).
//! 3. Current resident memory (RSS) exceeds `RD_IDLE_RSS_MB` (default 300 MiB).
//! 4. An active OS service supervisor is confirmed to auto-respawn `--server`:
//!    - Windows: installed service is running (`--service` respawns on any non-STILL_ACTIVE exit).
//!    - macOS: LaunchDaemon + LaunchAgent installed, `stop-service` is false, and `getppid() == 1`
//!      (`launchd`). Exits with code 75 (`EX_TEMPFAIL`) because upstream `agent.plist` specifies
//!      `KeepAlive: { SuccessfulExit: false }`!
//!    - Linux: systemd `INVOCATION_ID` present (exits with code 75).
//!    (Portable / ad-hoc runs without a supervisor are NEVER exited unless `RD_IDLE_REAPER_FORCE=1`.)

use std::sync::{
    atomic::{AtomicUsize, Ordering},
    Once,
};
use std::time::{Duration, Instant};

static ACTIVE_CONNS: AtomicUsize = AtomicUsize::new(0);

/// RAII guard tracking active incoming connections in `Connection::start`.
pub struct ActiveConnGuard;

impl ActiveConnGuard {
    #[inline]
    pub fn acquire() -> Self {
        ACTIVE_CONNS.fetch_add(1, Ordering::AcqRel);
        Self
    }
}

impl Drop for ActiveConnGuard {
    #[inline]
    fn drop(&mut self) {
        // Saturating decrement in case of unexpected mismatch.
        let mut cur = ACTIVE_CONNS.load(Ordering::Acquire);
        while cur > 0 {
            match ACTIVE_CONNS.compare_exchange_weak(
                cur,
                cur - 1,
                Ordering::AcqRel,
                Ordering::Acquire,
            ) {
                Ok(_) => break,
                Err(next) => cur = next,
            }
        }
    }
}

#[inline]
pub fn active_connection_count() -> usize {
    ACTIVE_CONNS.load(Ordering::Acquire)
}

/// Start the background idle-RSS monitor thread once when running as `--server`.
pub fn start_if_eligible() {
    if !crate::is_server() || !crate::perf_ext::reaper_enabled() {
        return;
    }
    static ONCE: Once = Once::new();
    ONCE.call_once(|| {
        std::thread::Builder::new()
            .name("perf-idle-reaper".to_owned())
            .spawn(reaper_loop)
            .ok();
    });
}

fn reaper_loop() {
    const CHECK_INTERVAL: Duration = Duration::from_secs(30);
    let rss_limit_bytes = crate::perf_ext::idle_rss_mb().saturating_mul(1024 * 1024);
    let min_idle = Duration::from_secs(crate::perf_ext::idle_min_secs());
    let mut idle_since: Option<Instant> = None;
    let mut logged_unsupervised = false;

    hbb_common::log::info!(
        "perf_ext::idle_reaper started (rss_limit={}MiB, min_idle={}s)",
        crate::perf_ext::idle_rss_mb(),
        crate::perf_ext::idle_min_secs()
    );

    loop {
        std::thread::sleep(CHECK_INTERVAL);

        if active_connection_count() > 0 {
            idle_since = None;
            continue;
        }

        let started_idle = *idle_since.get_or_insert_with(Instant::now);
        if started_idle.elapsed() < min_idle {
            continue;
        }

        let Some(rss) = current_rss_bytes() else {
            continue;
        };
        if rss < rss_limit_bytes {
            continue;
        }

        if !crate::perf_ext::reaper_force() && !is_service_managed() {
            if !logged_unsupervised {
                hbb_common::log::info!(
                    "perf_ext::idle_reaper: RSS={}MiB while idle, but no auto-respawn supervisor detected; skipping self-exit",
                    rss / (1024 * 1024)
                );
                logged_unsupervised = true;
            }
            continue;
        }

        // Final double-check immediately before exit to avoid racing a fresh incoming connection.
        if active_connection_count() > 0 {
            idle_since = None;
            continue;
        }

        hbb_common::log::warn!(
            "perf_ext::idle_reaper: idle for {}s with RSS={}MiB >= {}MiB; exiting cleanly for service respawn",
            started_idle.elapsed().as_secs(),
            rss / (1024 * 1024),
            rss_limit_bytes / (1024 * 1024)
        );
        crate::input_service::fix_key_down_timeout_at_exit();

        #[cfg(windows)]
        std::process::exit(0);

        // macOS `agent.plist` sets `KeepAlive: { SuccessfulExit: false }`, so launchd ONLY
        // respawns `--server` on a non-zero exit code (75 = EX_TEMPFAIL). Same for systemd
        // `Restart=on-failure`. Clean `exit(75)` does NOT trigger macOS CrashReporter.
        #[cfg(not(windows))]
        std::process::exit(75);
    }
}

fn is_service_managed() -> bool {
    #[cfg(windows)]
    {
        crate::platform::windows::is_installed_daemon()
            && crate::platform::windows::is_service_running(&crate::get_app_name())
    }
    #[cfg(target_os = "macos")]
    {
        if !crate::platform::macos::is_installed_daemon(false) {
            return false;
        }
        let stop_service = hbb_common::config::option2bool(
            "stop-service",
            &crate::ui_interface::get_option("stop-service"),
        );
        if stop_service {
            return false;
        }
        // Only exit if this `--server` process was actually spawned by launchd (PID 1).
        unsafe { hbb_common::libc::getppid() == 1 }
    }
    #[cfg(target_os = "linux")]
    {
        std::env::var_os("INVOCATION_ID").is_some()
    }
    #[cfg(not(any(windows, target_os = "macos", target_os = "linux")))]
    {
        false
    }
}

/// Returns current process resident set size (RSS) in bytes using frozen OS ABIs.
pub fn current_rss_bytes() -> Option<u64> {
    #[cfg(windows)]
    {
        use core::ffi::c_void;

        #[repr(C)]
        struct ProcessMemoryCounters {
            cb: u32,
            page_fault_count: u32,
            peak_working_set_size: usize,
            working_set_size: usize,
            quota_peak_paged_pool_usage: usize,
            quota_paged_pool_usage: usize,
            quota_peak_non_paged_pool_usage: usize,
            quota_non_paged_pool_usage: usize,
            pagefile_usage: usize,
            peak_pagefile_usage: usize,
        }

        #[link(name = "kernel32")]
        extern "system" {
            fn GetCurrentProcess() -> *mut c_void;
            fn K32GetProcessMemoryInfo(
                process: *mut c_void,
                ppsmem_counters: *mut ProcessMemoryCounters,
                cb: u32,
            ) -> i32;
        }

        let mut counters = ProcessMemoryCounters {
            cb: std::mem::size_of::<ProcessMemoryCounters>() as u32,
            page_fault_count: 0,
            peak_working_set_size: 0,
            working_set_size: 0,
            quota_peak_paged_pool_usage: 0,
            quota_paged_pool_usage: 0,
            quota_peak_non_paged_pool_usage: 0,
            quota_non_paged_pool_usage: 0,
            pagefile_usage: 0,
            peak_pagefile_usage: 0,
        };
        let ok = unsafe {
            K32GetProcessMemoryInfo(
                GetCurrentProcess(),
                &mut counters as *mut ProcessMemoryCounters,
                counters.cb,
            )
        };
        if ok != 0 {
            Some(counters.working_set_size as u64)
        } else {
            None
        }
    }

    #[cfg(target_os = "macos")]
    {
        use core::ffi::c_void;

        // Frozen Darwin <mach/task_info.h> layout (48 bytes = 12 natural_t).
        const MACH_TASK_BASIC_INFO: i32 = 20;
        const KERN_SUCCESS: i32 = 0;

        #[repr(C)]
        struct MachTaskBasicInfo {
            virtual_size: u64,
            resident_size: u64,
            resident_size_max: u64,
            user_time: [i32; 2],
            system_time: [i32; 2],
            policy: i32,
            suspend_count: i32,
        }

        extern "C" {
            static mach_task_self_: u32;
            fn task_info(
                target_task: u32,
                flavor: i32,
                task_info_out: *mut c_void,
                task_info_out_cnt: *mut u32,
            ) -> i32;
        }

        let mut info = MachTaskBasicInfo {
            virtual_size: 0,
            resident_size: 0,
            resident_size_max: 0,
            user_time: [0; 2],
            system_time: [0; 2],
            policy: 0,
            suspend_count: 0,
        };
        let mut count =
            (std::mem::size_of::<MachTaskBasicInfo>() / std::mem::size_of::<u32>()) as u32;
        let kr = unsafe {
            task_info(
                mach_task_self_,
                MACH_TASK_BASIC_INFO,
                (&mut info as *mut MachTaskBasicInfo).cast::<c_void>(),
                &mut count,
            )
        };
        if kr == KERN_SUCCESS {
            Some(info.resident_size)
        } else {
            None
        }
    }

    #[cfg(target_os = "linux")]
    {
        let statm = std::fs::read_to_string("/proc/self/statm").ok()?;
        let rss_pages = statm.split_whitespace().nth(1)?.parse::<u64>().ok()?;
        let page_size = unsafe { hbb_common::libc::sysconf(hbb_common::libc::_SC_PAGESIZE) };
        if page_size > 0 {
            Some(rss_pages.saturating_mul(page_size as u64))
        } else {
            None
        }
    }

    #[cfg(not(any(windows, target_os = "macos", target_os = "linux")))]
    {
        None
    }
}
