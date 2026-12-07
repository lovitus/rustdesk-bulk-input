//! Windows active-session latency boost and DXGI input-triggered sleep wakeup.
//!
//! On Windows (while >= 1 active video/client session is running):
//! 1. Raises system timer resolution to 1ms via `timeBeginPeriod(1)` so frame pacing
//!    sleeps do not overshoot to 15.6ms granularity; restores `timeEndPeriod(1)` when
//!    the active session count drops back to 0 so laptops idle normally.
//! 2. Disables Windows 10/11 EcoQoS throttling (`ProcessPowerThrottling`) and Windows 11
//!    background `IGNORE_TIMER_RESOLUTION` while active; restores OS defaults when idle.
//! 3. Provides a debounced Condvar wakeup (`sleep_or_wake`) used ONLY on Windows DXGI
//!    capture sleeps (`!c.is_gdi()`) so clicks, scrolls, and keystrokes interrupt idle
//!    frame sleeps immediately and go straight into `AcquireNextFrame` (zero blind sleep).
//!
//! On non-Windows targets, all helpers compile down to zero-cost no-ops.

use std::time::Duration;

/// RAII guard that keeps Windows timer resolution & non-EcoQoS active across 0 <-> 1
/// session transitions. Zero-sized no-op on non-Windows targets.
pub struct SessionBoostGuard {
    #[cfg(windows)]
    active: bool,
}

impl SessionBoostGuard {
    #[inline]
    pub fn acquire() -> Self {
        #[cfg(windows)]
        {
            if !crate::perf_ext::win_boost_enabled() {
                return Self { active: false };
            }
            win_impl::acquire();
            Self { active: true }
        }
        #[cfg(not(windows))]
        {
            Self {}
        }
    }
}

impl Drop for SessionBoostGuard {
    #[inline]
    fn drop(&mut self) {
        #[cfg(windows)]
        if self.active {
            win_impl::release();
        }
    }
}

/// Notify the Windows DXGI capture loop that a click, wheel, or key event just arrived.
/// Debounced (>= 8ms) so rapid bursts never spin CPU. No-op on non-Windows.
#[inline]
pub fn notify_input_activity() {
    #[cfg(windows)]
    if crate::perf_ext::win_boost_enabled() {
        win_impl::notify_input();
    }
}

/// Sleep up to `dur`, waking early on debounced input activity ONLY on Windows DXGI
/// (`allow_input_wake == true`). Falls back to plain `std::thread::sleep` otherwise.
#[inline]
pub fn sleep_or_wake(dur: Duration, allow_input_wake: bool) {
    #[cfg(windows)]
    if allow_input_wake && crate::perf_ext::win_boost_enabled() {
        win_impl::sleep_or_wake_dxgi(dur);
        return;
    }
    #[cfg(not(windows))]
    let _ = allow_input_wake;
    std::thread::sleep(dur);
}

#[cfg(windows)]
mod win_impl {
    use core::ffi::c_void;
    use std::sync::{Condvar, Mutex, OnceLock};
    use std::time::{Duration, Instant};

    const TIMERR_NOERROR: u32 = 0;
    const PROCESS_POWER_THROTTLING: u32 = 4;
    const PROCESS_POWER_THROTTLING_CURRENT_VERSION: u32 = 1;
    const PROCESS_POWER_THROTTLING_EXECUTION_SPEED: u32 = 0x1;
    const PROCESS_POWER_THROTTLING_IGNORE_TIMER_RESOLUTION: u32 = 0x4;
    const WAKE_DEBOUNCE: Duration = Duration::from_millis(8);

    #[repr(C)]
    struct ProcessPowerThrottlingState {
        version: u32,
        control_mask: u32,
        state_mask: u32,
    }

    #[link(name = "winmm")]
    extern "system" {
        fn timeBeginPeriod(u_period: u32) -> u32;
        fn timeEndPeriod(u_period: u32) -> u32;
    }

    #[link(name = "kernel32")]
    extern "system" {
        fn GetCurrentProcess() -> *mut c_void;
        fn SetProcessInformation(
            h_process: *mut c_void,
            process_information_class: u32,
            process_information: *const c_void,
            process_information_size: u32,
        ) -> i32;
    }

    struct BoostState {
        ref_count: usize,
        timer_armed: bool,
    }

    fn boost_state() -> &'static Mutex<BoostState> {
        static STATE: OnceLock<Mutex<BoostState>> = OnceLock::new();
        STATE.get_or_init(|| {
            Mutex::new(BoostState {
                ref_count: 0,
                timer_armed: false,
            })
        })
    }

    fn set_power_throttling(disable_throttling: bool) {
        unsafe {
            let proc_handle = GetCurrentProcess();
            let size = std::mem::size_of::<ProcessPowerThrottlingState>() as u32;
            if disable_throttling {
                // Try disabling both EcoQoS execution throttling and Win11 background timer
                // resolution ignoring; fall back to EcoQoS-only on older Win10 builds.
                let state_win11 = ProcessPowerThrottlingState {
                    version: PROCESS_POWER_THROTTLING_CURRENT_VERSION,
                    control_mask: PROCESS_POWER_THROTTLING_EXECUTION_SPEED
                        | PROCESS_POWER_THROTTLING_IGNORE_TIMER_RESOLUTION,
                    state_mask: 0,
                };
                let ok = SetProcessInformation(
                    proc_handle,
                    PROCESS_POWER_THROTTLING,
                    (&state_win11 as *const ProcessPowerThrottlingState).cast::<c_void>(),
                    size,
                );
                if ok == 0 {
                    let state_win10 = ProcessPowerThrottlingState {
                        version: PROCESS_POWER_THROTTLING_CURRENT_VERSION,
                        control_mask: PROCESS_POWER_THROTTLING_EXECUTION_SPEED,
                        state_mask: 0,
                    };
                    let _ = SetProcessInformation(
                        proc_handle,
                        PROCESS_POWER_THROTTLING,
                        (&state_win10 as *const ProcessPowerThrottlingState).cast::<c_void>(),
                        size,
                    );
                }
            } else {
                // ControlMask = 0 hands power management back to Windows defaults when idle.
                let restore = ProcessPowerThrottlingState {
                    version: PROCESS_POWER_THROTTLING_CURRENT_VERSION,
                    control_mask: 0,
                    state_mask: 0,
                };
                let _ = SetProcessInformation(
                    proc_handle,
                    PROCESS_POWER_THROTTLING,
                    (&restore as *const ProcessPowerThrottlingState).cast::<c_void>(),
                    size,
                );
            }
        }
    }

    pub fn acquire() {
        let mut st = match boost_state().lock() {
            Ok(g) => g,
            Err(p) => p.into_inner(),
        };
        st.ref_count = st.ref_count.saturating_add(1);
        if st.ref_count == 1 {
            let ok = unsafe { timeBeginPeriod(1) == TIMERR_NOERROR };
            st.timer_armed = ok;
            set_power_throttling(true);
            hbb_common::log::debug!("perf_ext::win_boost: engaged (timer_1ms={})", ok);
        }
    }

    pub fn release() {
        let mut st = match boost_state().lock() {
            Ok(g) => g,
            Err(p) => p.into_inner(),
        };
        if st.ref_count == 0 {
            return;
        }
        st.ref_count -= 1;
        if st.ref_count == 0 {
            if st.timer_armed {
                unsafe {
                    let _ = timeEndPeriod(1);
                }
                st.timer_armed = false;
            }
            set_power_throttling(false);
            hbb_common::log::debug!("perf_ext::win_boost: released (idle power restored)");
        }
    }

    struct InputWakeState {
        generation: u64,
        last_notify: Option<Instant>,
    }

    fn input_wake() -> &'static (Mutex<InputWakeState>, Condvar) {
        static WAKE: OnceLock<(Mutex<InputWakeState>, Condvar)> = OnceLock::new();
        WAKE.get_or_init(|| {
            (
                Mutex::new(InputWakeState {
                    generation: 0,
                    last_notify: None,
                }),
                Condvar::new(),
            )
        })
    }

    pub fn notify_input() {
        let (mtx, cv) = input_wake();
        let mut st = match mtx.lock() {
            Ok(g) => g,
            Err(p) => p.into_inner(),
        };
        let now = Instant::now();
        if let Some(prev) = st.last_notify {
            if now.saturating_duration_since(prev) < WAKE_DEBOUNCE {
                return;
            }
        }
        st.last_notify = Some(now);
        st.generation = st.generation.wrapping_add(1);
        cv.notify_all();
    }

    pub fn sleep_or_wake_dxgi(dur: Duration) {
        if dur.is_zero() {
            return;
        }
        let (mtx, cv) = input_wake();
        let deadline = Instant::now() + dur;
        let mut st = match mtx.lock() {
            Ok(g) => g,
            Err(p) => p.into_inner(),
        };
        let seen_gen = st.generation;
        while st.generation == seen_gen {
            let rem = deadline.saturating_duration_since(Instant::now());
            if rem.is_zero() {
                break;
            }
            let (guard, timeout) = match cv.wait_timeout(st, rem) {
                Ok(pair) => pair,
                Err(p) => p.into_inner(),
            };
            st = guard;
            if timeout.timed_out() {
                break;
            }
        }
    }
}
