//! Isolated TCP low-latency socket tuning for RustDesk private builds.
//!
//! Applies `TCP_NOTSENT_LOWAT` on macOS, Android, and Linux to cap unsent kernel
//! TCP send-queue buildup without constraining `SO_SNDBUF` / BDP auto-tuning.
//! Windows and iOS are intentional no-ops (Windows AFD auto-tunes dynamically and
//! static `SO_SNDBUF` caps harm throughput/BDP).

use crate::tokio::net::TcpStream;
use std::sync::OnceLock;

const DEFAULT_NOTSENT_LOWAT: u32 = 65_536;
const MIN_NOTSENT_LOWAT: u32 = 32_768;
const MAX_NOTSENT_LOWAT: u32 = 262_144;

fn env_is_truthy(name: &str) -> bool {
    match std::env::var(name) {
        Ok(v) => matches!(
            v.trim().to_ascii_lowercase().as_str(),
            "1" | "true" | "yes" | "on"
        ),
        Err(_) => false,
    }
}

/// Returns `Some(bytes)` when `TCP_NOTSENT_LOWAT` should be applied, or `None` if disabled.
pub fn notsent_lowat_bytes() -> Option<u32> {
    static CACHED: OnceLock<Option<u32>> = OnceLock::new();
    *CACHED.get_or_init(|| {
        if env_is_truthy("RD_PERF_DISABLE") {
            return None;
        }
        match std::env::var("RD_NOTSENT_LOWAT") {
            Ok(raw) => match raw.trim().parse::<u32>() {
                Ok(0) => None,
                Ok(v) => Some(v.clamp(MIN_NOTSENT_LOWAT, MAX_NOTSENT_LOWAT)),
                Err(_) => Some(DEFAULT_NOTSENT_LOWAT),
            },
            Err(_) => Some(DEFAULT_NOTSENT_LOWAT),
        }
    })
}

/// Apply low-latency TCP socket tuning on platforms that support `TCP_NOTSENT_LOWAT`.
#[inline]
pub fn tune_tcp_stream(stream: &TcpStream) {
    #[cfg(any(target_os = "macos", target_os = "android", target_os = "linux"))]
    {
        let Some(lowat) = notsent_lowat_bytes() else {
            return;
        };
        apply_notsent_lowat(stream, lowat);
    }
    #[cfg(not(any(target_os = "macos", target_os = "android", target_os = "linux")))]
    {
        let _ = stream;
    }
}

#[cfg(any(target_os = "macos", target_os = "android", target_os = "linux"))]
fn apply_notsent_lowat(stream: &TcpStream, lowat: u32) {
    use crate::libc;
    use std::os::unix::io::AsRawFd;

    // ABI-frozen socket option numbers (avoids libc crate feature/version gaps across NDK/macOS):
    // - Linux / Android: <linux/tcp.h> #define TCP_NOTSENT_LOWAT 25
    // - macOS / Darwin:  <netinet/tcp.h> #define TCP_NOTSENT_LOWAT 0x201
    #[cfg(any(target_os = "linux", target_os = "android"))]
    const TCP_NOTSENT_LOWAT_OPT: libc::c_int = 25;
    #[cfg(target_os = "macos")]
    const TCP_NOTSENT_LOWAT_OPT: libc::c_int = 0x201;

    let fd = stream.as_raw_fd();
    let val: libc::c_uint = lowat as libc::c_uint;
    let ret = unsafe {
        libc::setsockopt(
            fd,
            libc::IPPROTO_TCP,
            TCP_NOTSENT_LOWAT_OPT,
            (&val as *const libc::c_uint).cast::<libc::c_void>(),
            std::mem::size_of::<libc::c_uint>() as libc::socklen_t,
        )
    };
    if ret != 0 {
        let err = std::io::Error::last_os_error();
        crate::log::debug!(
            "perf_ext_net: setsockopt(TCP_NOTSENT_LOWAT={}) failed (non-fatal): {}",
            lowat,
            err
        );
    }
}
