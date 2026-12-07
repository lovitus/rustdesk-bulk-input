//! Standalone edition-2018 test harness verifying `overlay/rust/hbb_common/perf_ext_net.rs`
//! verbatim against a real loopback TCP socket (checking `getsockopt(TCP_NOTSENT_LOWAT)`).

#![allow(dead_code)]

pub mod log {
    #[macro_export]
    macro_rules! _net_noop_log {
        ($($t:tt)*) => {
            let _ = format_args!($($t)*);
        };
    }
    pub use crate::_net_noop_log as debug;
}

pub mod tokio {
    pub mod net {
        pub use std::net::TcpStream;
    }
}

#[allow(non_camel_case_types)]
pub mod libc {
    pub use std::os::raw::{c_int, c_uint, c_void};
    pub type socklen_t = u32;
    pub const IPPROTO_TCP: c_int = 6;
    extern "C" {
        pub fn setsockopt(
            socket: c_int,
            level: c_int,
            name: c_int,
            value: *const c_void,
            option_len: socklen_t,
        ) -> c_int;
        pub fn getsockopt(
            socket: c_int,
            level: c_int,
            name: c_int,
            value: *mut c_void,
            option_len: *mut socklen_t,
        ) -> c_int;
    }
}

#[path = "../../overlay/rust/hbb_common/perf_ext_net.rs"]
mod perf_ext_net;

#[test]
fn tune_tcp_stream_applies_tcp_notsent_lowat_64k() {
    use std::net::{TcpListener, TcpStream};
    use std::os::unix::io::AsRawFd;

    let listener = TcpListener::bind("127.0.0.1:0").expect("bind loopback");
    let addr = listener.local_addr().unwrap();
    let client = TcpStream::connect(addr).expect("connect loopback");
    let (_server, _) = listener.accept().expect("accept loopback");

    assert_eq!(perf_ext_net::notsent_lowat_bytes(), Some(65_536));
    perf_ext_net::tune_tcp_stream(&client);

    #[cfg(target_os = "linux")]
    {
        const TCP_NOTSENT_LOWAT: libc::c_int = 25;
        let mut got: libc::c_uint = 0;
        let mut len: libc::socklen_t = std::mem::size_of::<libc::c_uint>() as libc::socklen_t;
        let rc = unsafe {
            libc::getsockopt(
                client.as_raw_fd(),
                libc::IPPROTO_TCP,
                TCP_NOTSENT_LOWAT,
                (&mut got as *mut libc::c_uint).cast::<libc::c_void>(),
                &mut len,
            )
        };
        assert_eq!(rc, 0, "getsockopt(TCP_NOTSENT_LOWAT) should succeed");
        assert_eq!(got, 65_536, "kernel TCP_NOTSENT_LOWAT must equal 65536");
    }
}
