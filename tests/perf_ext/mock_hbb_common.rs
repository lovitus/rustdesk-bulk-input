//! Minimal mock `hbb_common` crate providing the subset of `tokio` and `log` APIs
//! used by `overlay/rust/perf_ext/prio_rx.rs` and `idle_reaper.rs` so the real
//! production files compile and run unit tests with zero external dependencies.

pub mod log {
    #[macro_export]
    macro_rules! _noop_log {
        ($($t:tt)*) => {
            let _ = format_args!($($t)*);
        };
    }
    pub use crate::_noop_log as debug;
    pub use crate::_noop_log as info;
    pub use crate::_noop_log as warn;
    pub use crate::_noop_log as error;
}

pub mod libc {
    pub const _SC_PAGESIZE: i32 = 30;
    extern "C" {
        pub fn sysconf(name: i32) -> i64;
    }
}

pub mod tokio {
    pub mod time {
        pub use std::time::{Duration, Instant};

        pub async fn timeout<F: std::future::Future>(
            dur: Duration,
            fut: F,
        ) -> Result<F::Output, ()> {
            use std::pin::Pin;
            use std::task::{Context, Poll, RawWaker, RawWakerVTable, Waker};

            fn noop_waker() -> Waker {
                fn clone(_: *const ()) -> RawWaker {
                    RawWaker::new(std::ptr::null(), &VTABLE)
                }
                fn noop(_: *const ()) {}
                static VTABLE: RawWakerVTable = RawWakerVTable::new(clone, noop, noop, noop);
                unsafe { Waker::from_raw(RawWaker::new(std::ptr::null(), &VTABLE)) }
            }

            let waker = noop_waker();
            let mut cx = Context::from_waker(&waker);
            let mut fut = Box::pin(fut);
            let deadline = Instant::now() + dur;
            loop {
                match Pin::as_mut(&mut fut).poll(&mut cx) {
                    Poll::Ready(v) => return Ok(v),
                    Poll::Pending => {
                        let rem = deadline.saturating_duration_since(Instant::now());
                        if rem.is_zero() {
                            return Err(());
                        }
                        std::thread::sleep(rem.min(Duration::from_millis(1)));
                    }
                }
            }
        }
    }

    pub mod sync {
        pub mod mpsc {
            use std::collections::VecDeque;
            use std::future::Future;
            use std::pin::Pin;
            use std::sync::{Arc, Mutex};
            use std::task::{Context, Poll};

            pub mod error {
                #[derive(Debug, PartialEq, Eq)]
                pub enum TryRecvError {
                    Empty,
                    Disconnected,
                }
            }

            struct Inner<T> {
                buf: VecDeque<T>,
                closed: bool,
            }

            pub struct UnboundedSender<T>(Arc<Mutex<Inner<T>>>);

            impl<T> Clone for UnboundedSender<T> {
                fn clone(&self) -> Self {
                    Self(self.0.clone())
                }
            }

            impl<T> UnboundedSender<T> {
                pub fn send(&self, val: T) -> Result<(), T> {
                    let mut g = self.0.lock().unwrap();
                    if g.closed {
                        return Err(val);
                    }
                    g.buf.push_back(val);
                    Ok(())
                }

                pub fn close(&self) {
                    self.0.lock().unwrap().closed = true;
                }
            }

            pub struct UnboundedReceiver<T>(Arc<Mutex<Inner<T>>>);

            pub fn unbounded_channel<T>() -> (UnboundedSender<T>, UnboundedReceiver<T>) {
                let inner = Arc::new(Mutex::new(Inner {
                    buf: VecDeque::new(),
                    closed: false,
                }));
                (UnboundedSender(inner.clone()), UnboundedReceiver(inner))
            }

            impl<T> UnboundedReceiver<T> {
                pub fn try_recv(&mut self) -> Result<T, error::TryRecvError> {
                    let mut g = self.0.lock().unwrap();
                    if let Some(v) = g.buf.pop_front() {
                        Ok(v)
                    } else if g.closed {
                        Err(error::TryRecvError::Disconnected)
                    } else {
                        Err(error::TryRecvError::Empty)
                    }
                }

                pub fn recv(&mut self) -> RecvFut<'_, T> {
                    RecvFut(self)
                }
            }

            pub struct RecvFut<'a, T>(&'a mut UnboundedReceiver<T>);

            impl<'a, T> Future for RecvFut<'a, T> {
                type Output = Option<T>;

                fn poll(mut self: Pin<&mut Self>, _cx: &mut Context<'_>) -> Poll<Self::Output> {
                    match self.0.try_recv() {
                        Ok(v) => Poll::Ready(Some(v)),
                        Err(error::TryRecvError::Disconnected) => Poll::Ready(None),
                        Err(error::TryRecvError::Empty) => Poll::Pending,
                    }
                }
            }
        }
    }
}
